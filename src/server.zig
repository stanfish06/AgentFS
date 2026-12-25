//! Serves the store on a Unix socket. A request is one line of JSON and so is its answer.
//! Every connection has a thread of its own and is answered in order.

const std = @import("std");
const linux = std.os.linux;
const conflicts = @import("conflicts.zig");
const diff = @import("diff.zig");
const rebase = @import("rebase.zig");
const steps = @import("steps.zig");
const store = @import("store.zig");
const sys = @import("sys.zig");

const max_line = 64 * 1024;
const max_connections = 256;

/// The fields of all requests. Which ones an operation needs is checked in `run`.
const Request = struct {
    op: Op,
    workspace: ?[]const u8 = null,
    view: ?[]const u8 = null,
    from: ?[]const u8 = null,
    checkpoint: ?[]const u8 = null,
    note: []const u8 = "",
    by: []const u8 = "",
    last: ?u32 = null,
    with: ?[]const u8 = null,
    onto: ?[]const u8 = null,
    path: ?[]const u8 = null,
    strict: bool = false,
    cgroup: ?[]const u8 = null,
    build: ?[]const []const u8 = null,
    rules: ?[]const steps.Rule = null,
    uid: ?u32 = null,
    gid: ?u32 = null,
    force: bool = false,
};

pub const Op = enum {
    create,
    rules,
    workspaces,
    views,
    checkpoints,
    log,
    diff,
    checkpoint,
    branch,
    rebase,
    merge,
    conflicts,
    resolve,
    restore,
    discard,
    forget,
    attach,
    detach,
};

const Error = store.Error || error{ MissingField, WriteFailed };

pub const Server = struct {
    io: std.Io,
    store: *store.Store,
    listener: linux.fd_t,
    connections: std.atomic.Value(usize) = .init(0),
    /// Held shared by each running request and exclusively by the shutdown
    running: std.Io.RwLock = .init,

    /// Accept connections until SIGTERM or SIGINT, then let running requests finish.
    pub fn serve(self: *Server) !void {
        // Each connection and each running request needs a few descriptors
        var limit: linux.rlimit = undefined;
        if (linux.errno(linux.getrlimit(.NOFILE, &limit)) == .SUCCESS) {
            limit.cur = limit.max;
            _ = linux.setrlimit(.NOFILE, &limit);
        }

        // Threads inherit the mask, so the signals only arrive here
        var signals = linux.sigemptyset();
        linux.sigaddset(&signals, .TERM);
        linux.sigaddset(&signals, .INT);
        _ = try sys.check(linux.sigprocmask(linux.SIG.BLOCK, &signals, null));
        const stop: linux.fd_t = @intCast(try sys.check(linux.signalfd(-1, &signals, linux.SFD.CLOEXEC)));
        defer sys.close(stop);

        while (true) {
            var polled = [_]linux.pollfd{
                .{ .fd = stop, .events = linux.POLL.IN, .revents = 0 },
                .{ .fd = self.listener, .events = linux.POLL.IN, .revents = 0 },
            };
            _ = linux.poll(&polled, polled.len, -1);
            if (polled[0].revents != 0) break;
            if (polled[1].revents == 0) continue;
            const rc = linux.accept4(self.listener, null, null, linux.SOCK.CLOEXEC);
            const connection: linux.fd_t = @intCast(sys.check(rc) catch {
                // Out of descriptors or memory. The listener stays readable, so do not spin.
                _ = linux.poll(polled[0..1], 1, 50);
                continue;
            });
            // A client that never reads its answer may not hold up a shutdown for long
            const patience: linux.timeval = .{ .sec = 5, .usec = 0 };
            _ = linux.setsockopt(connection, linux.SOL.SOCKET, linux.SO.SNDTIMEO, @ptrCast(&patience), @sizeOf(linux.timeval));
            if (self.connections.fetchAdd(1, .monotonic) >= max_connections) {
                self.hangUp(connection);
                continue;
            }
            const thread = std.Thread.spawn(.{ .stack_size = 1024 * 1024 }, handle, .{ self, connection }) catch {
                self.hangUp(connection);
                continue;
            };
            thread.detach();
        }
        // Never released: no request starts between here and the end of the process
        self.running.lockUncancelable(self.io);
    }

    fn hangUp(self: *Server, connection: linux.fd_t) void {
        sys.close(connection);
        _ = self.connections.fetchSub(1, .monotonic);
    }

    fn handle(self: *Server, connection: linux.fd_t) void {
        defer self.hangUp(connection);
        var arena: std.heap.ArenaAllocator = .init(std.heap.smp_allocator);
        defer arena.deinit();
        const buffer = std.heap.smp_allocator.alloc(u8, max_line) catch return;
        defer std.heap.smp_allocator.free(buffer);
        var filled: usize = 0;
        while (true) {
            while (std.mem.findScalar(u8, buffer[0..filled], '\n')) |end| {
                _ = arena.reset(.{ .retain_with_limit = 1024 * 1024 });
                self.answer(connection, arena.allocator(), buffer[0..end]) catch return;
                std.mem.copyForwards(u8, buffer, buffer[end + 1 .. filled]);
                filled -= end + 1;
            }
            if (filled == buffer.len) {
                // There is no way to find the start of the next request
                send(connection, "{\"ok\":false,\"error\":\"RequestTooLong\"}\n") catch return;
                _ = linux.shutdown(connection, linux.SHUT.WR);
                // Closing with unread input would discard the answer, so read the rest
                while (true) {
                    if ((sys.check(linux.read(connection, buffer.ptr, buffer.len)) catch return) == 0) return;
                }
            }
            const count = sys.check(linux.read(connection, buffer[filled..].ptr, buffer.len - filled)) catch return;
            if (count == 0) return;
            filled += count;
        }
    }

    fn answer(self: *Server, connection: linux.fd_t, arena: std.mem.Allocator, line: []const u8) !void {
        // A shutdown also waits until the answer is sent
        self.running.lockSharedUncancelable(self.io);
        defer self.running.unlockShared(self.io);
        const request = std.json.parseFromSliceLeaky(Request, arena, line, .{}) catch
            return send(connection, "{\"ok\":false,\"error\":\"InvalidRequest\"}\n");
        try send(connection, try self.respond(arena, request));
        if (request.op == .discard) return;
        // A long list of changes takes seconds, so the answer went first
        for (try self.savedBy(arena, request)) |view| self.store.catchUp(arena, request.workspace.?, view) catch |err|
            std.log.warn("log of {s}: {t}", .{ view, err });
    }

    /// The views that a request takes checkpoints of.
    fn savedBy(self: *Server, arena: std.mem.Allocator, request: Request) ![]const []const u8 {
        const workspace = request.workspace orelse return &.{};
        const view = switch (request.op) {
            .checkpoint, .rebase, .merge, .discard => request.view,
            .branch => request.from,
            else => null,
        } orelse return &.{};
        store.checkName(view) catch return &.{};
        var views: std.ArrayList([]const u8) = .empty;
        try views.append(arena, view);
        if (request.op == .merge) {
            const ws = self.store.openWorkspace(arena, workspace) catch return views.items;
            defer ws.close();
            const parent = self.store.parentOf(arena, ws, try arena.dupeSentinel(u8, view, 0)) catch return views.items;
            try views.append(arena, parent);
        }
        return views.items;
    }

    fn respond(self: *Server, arena: std.mem.Allocator, request: Request) ![]const u8 {
        var out: std.Io.Writer.Allocating = .init(arena);
        self.run(arena, request, &out.writer) catch |err| {
            if (err == error.WriteFailed) return err;
            std.log.warn("{t} {s}: {t}", .{ request.op, request.workspace orelse "", err });
            if (err != error.NestedSubvolume) {
                try writeError(&out.writer, @errorName(err));
                return out.written();
            }
            // Say which folders, so an agent can move their files and delete them
            const Stray = struct { view: ?[]const u8 = null, folders: []const []const u8 = &.{} };
            const stray: Stray = for (try self.savedBy(arena, request)) |view| {
                const folders = self.store.strayFolders(arena, request.workspace.?, view) catch continue;
                if (folders.len > 0) break .{ .view = view, .folders = folders };
            } else .{};
            try std.json.Stringify.value(.{ .ok = false, .@"error" = @errorName(err), .view = stray.view, .folders = stray.folders }, .{}, &out.writer);
            try out.writer.writeByte('\n');
        };
        return out.written();
    }

    /// Nothing is written before the operation has succeeded.
    fn run(self: *Server, arena: std.mem.Allocator, request: Request, out: *std.Io.Writer) Error!void {
        const s = self.store;
        if (request.op == .workspaces) return writeResult(out, try s.listWorkspaces(arena));
        const workspace = try need(request.workspace);
        switch (request.op) {
            .workspaces => unreachable,
            .create => try writeResult(out, try s.create(arena, workspace, .{
                .build = request.build orelse &.{},
                .uid = request.uid orelse 0,
                .gid = request.gid orelse 0,
            })),
            .rules => try writeResult(out, try s.rules(arena, workspace, request.rules)),
            .views => try writeResult(out, try s.listViews(arena, workspace)),
            .checkpoints => try writeResult(out, try s.listCheckpoints(arena, workspace, try need(request.view))),
            .log => try writeResult(out, try s.readLog(arena, workspace, try need(request.view), request.last)),
            .diff => try writeResult(out, try diff.diff(s, arena, workspace, try need(request.view), request.with)),
            .checkpoint => try writeResult(out, try s.checkpoint(arena, workspace, try need(request.view), .{
                .by = request.by,
                .note = request.note,
            })),
            .branch => try writeResult(out, try s.branch(arena, workspace, try need(request.from), try need(request.view), request.by)),
            .rebase => try writeResult(out, try rebase.rebase(s, arena, workspace, try need(request.view), request.onto, request.by)),
            .merge => try writeResult(out, try rebase.merge(s, arena, workspace, try need(request.view), .{
                .by = request.by,
                .note = request.note,
                .strict = request.strict,
            })),
            .conflicts => try writeResult(out, try conflicts.read(s, arena, workspace, try need(request.view))),
            .resolve => try writeResult(out, try conflicts.resolve(s, arena, workspace, try need(request.view), request.path)),
            .restore => try writeResult(out, try s.restore(arena, workspace, try need(request.checkpoint), try need(request.view))),
            .discard => try writeResult(out, try s.discard(arena, workspace, try need(request.view), request.by, request.force)),
            .forget => try writeResult(out, try s.forget(arena, workspace, try need(request.checkpoint))),
            .attach => try writeResult(out, try s.attach(arena, workspace, try need(request.view), try need(request.cgroup))),
            .detach => try writeResult(out, try s.detach(arena, workspace, try need(request.view), try need(request.cgroup))),
        }
    }
};

fn need(field: ?[]const u8) Error![]const u8 {
    return field orelse error.MissingField;
}

fn writeResult(out: *std.Io.Writer, result: anytype) Error!void {
    if (@TypeOf(result) == void) return out.writeAll("{\"ok\":true}\n");
    try out.writeAll("{\"ok\":true,\"result\":");
    try std.json.Stringify.value(result, .{}, out);
    try out.writeAll("}\n");
}

fn writeError(out: *std.Io.Writer, name: []const u8) !void {
    try out.print("{{\"ok\":false,\"error\":\"{s}\"}}\n", .{name});
}

pub fn send(fd: linux.fd_t, bytes: []const u8) sys.Error!void {
    var done: usize = 0;
    while (done < bytes.len) {
        const rc = linux.sendto(fd, bytes[done..].ptr, bytes.len - done, linux.MSG.NOSIGNAL, null, 0);
        done += try sys.check(rc);
    }
}

fn address(path: []const u8) sys.Error!linux.sockaddr.un {
    var result: linux.sockaddr.un = .{ .path = @splat(0) };
    if (path.len >= result.path.len) return error.NameTooLong;
    @memcpy(result.path[0..path.len], path);
    return result;
}

fn newSocket() sys.Error!linux.fd_t {
    return @intCast(try sys.check(linux.socket(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0)));
}

/// Listen on `path`. Only root and `owner` can connect. The store lock already rules
/// out a second daemon, so an existing socket is a leftover.
pub fn listen(path: [:0]const u8, owner: ?linux.uid_t) sys.Error!linux.fd_t {
    const fd = try newSocket();
    errdefer sys.close(fd);
    _ = linux.unlink(path);
    const name = try address(path);
    const old_mask = linux.syscall1(.umask, 0o177);
    const bound = linux.bind(fd, @ptrCast(&name), @sizeOf(linux.sockaddr.un));
    _ = linux.syscall1(.umask, old_mask);
    _ = try sys.check(bound);
    if (owner) |uid| {
        const keep_group = std.math.maxInt(linux.gid_t);
        _ = try sys.check(linux.fchownat(linux.AT.FDCWD, path, uid, keep_group, linux.AT.SYMLINK_NOFOLLOW));
    }
    _ = try sys.check(linux.listen(fd, 128));
    return fd;
}

pub fn connect(path: [:0]const u8) sys.Error!linux.fd_t {
    const fd = try newSocket();
    errdefer sys.close(fd);
    const name = try address(path);
    _ = try sys.check(linux.connect(fd, &name, @sizeOf(linux.sockaddr.un)));
    return fd;
}
