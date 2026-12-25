//! Pauses the sandboxes of a view through the cgroup v2 freezer.
//!
//! The daemon notes what it froze in an attribute of the view's history folder before
//! it freezes, so that the next start can thaw sandboxes after a crash.

const std = @import("std");
const linux = std.os.linux;
const sys = @import("sys.zig");

const Allocator = std.mem.Allocator;

/// Newline separated cgroup folders of the sandboxes that work in a view
pub const sandboxes_attribute = "trusted.agentfs.sandboxes";
const frozen_attribute = "trusted.agentfs.frozen";

/// A process stuck in a disk or network wait can keep its sandbox from freezing
const freeze_timeout_ms = 2000;
const attribute_size = 8 * 1024;

pub const Error = sys.Error || Allocator.Error || error{ InvalidCgroup, FreezeTimeout, TooManySandboxes };

pub const Freezer = struct {
    io: std.Io,
    gpa: Allocator,
    mutex: std.Io.Mutex = .init,
    /// Sandboxes frozen now. Two views can share one, so count the pauses.
    held: std.StringHashMapUnmanaged(Held) = .empty,

    const Held = struct {
        pauses: usize,
        /// False when somebody else, such as docker pause, had frozen it before
        ours: bool,
        /// Open cgroup.freeze, so that thawing cannot fail for lack of descriptors
        control: linux.fd_t,
    };

    /// Freeze every sandbox of a view. Always call `end` on the result.
    pub fn begin(self: *Freezer, arena: Allocator, history: linux.fd_t) Error!Pause {
        var pause: Pause = .{ .freezer = self, .history = history, .cgroups = try readSandboxes(arena, history) };
        if (pause.cgroups.len == 0) return pause;
        errdefer _ = pause.end();
        var note: std.ArrayList(u8) = .empty;
        {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            // Every entry gets its count first: `end` undoes all of them
            for (try arena.dupe([:0]const u8, pause.cgroups)) |cgroup| {
                if (self.held.getPtr(cgroup)) |held| {
                    held.pauses += 1;
                } else {
                    // A cgroup that no longer exists has no processes left to pause
                    const control = openControl(cgroup) catch |err| if (isGone(err)) continue else return err;
                    errdefer sys.close(control);
                    const ours = !try isMarkedFrozen(control);
                    const key = try self.gpa.dupe(u8, cgroup);
                    errdefer self.gpa.free(key);
                    try self.held.put(self.gpa, key, .{ .pauses = 1, .ours = ours, .control = control });
                }
                pause.cgroups[pause.counted] = cgroup;
                pause.counted += 1;
                if (self.held.get(cgroup).?.ours) {
                    try note.appendSlice(arena, cgroup);
                    try note.append(arena, '\n');
                }
            }
        }
        pause.cgroups = pause.cgroups[0..pause.counted];
        // btrfs can make this wait for a commit, so do it before anything stands still
        // and without the lock that a thaw needs
        try sys.setAttribute(history, frozen_attribute, note.items);
        pause.started = sys.now();
        {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            for (pause.cgroups) |cgroup| {
                const held = self.held.get(cgroup).?;
                if (held.ours) try setFrozen(held.control, true);
            }
        }
        const deadline = pause.started + freeze_timeout_ms * std.time.ns_per_ms;
        for (pause.cgroups) |cgroup| try waitFrozen(cgroup, deadline);
        return pause;
    }

    /// Thaw what a daemon that died, or a request that could not go back, left frozen.
    pub fn recover(self: *Freezer, arena: Allocator, history: linux.fd_t) Error!void {
        const frozen = try readList(arena, history, frozen_attribute);
        if (frozen.len == 0) return;
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        for (frozen) |cgroup| {
            if (self.held.getPtr(cgroup)) |held| {
                // Another view that shares it is being saved now, and thaws it after that
                held.ours = true;
                continue;
            }
            const control = openControl(cgroup) catch |err| if (isGone(err)) continue else return err;
            defer sys.close(control);
            try setFrozen(control, false);
            std.log.info("thawed {s}", .{cgroup});
        }
        try sys.setAttribute(history, frozen_attribute, "");
    }

    fn drop(self: *Freezer, cgroup: []const u8) void {
        const removed = self.held.fetchRemove(cgroup).?;
        sys.close(removed.value.control);
        self.gpa.free(removed.key);
    }

    fn release(self: *Freezer, pause: *Pause) u64 {
        var thawed = true;
        {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            for (pause.cgroups[0..pause.counted]) |cgroup| {
                const held = self.held.getPtr(cgroup).?;
                held.pauses -= 1;
                if (held.pauses > 0) continue;
                if (held.ours) setFrozen(held.control, false) catch |err| {
                    // The entry stays, so the next pause of this sandbox tries again
                    std.log.err("cannot thaw {s}: {t}", .{ cgroup, err });
                    thawed = false;
                    continue;
                };
                self.drop(cgroup);
            }
        }
        const paused = if (pause.started == 0) 0 else sys.now() - pause.started;
        // Keep the note after a failure, so the next start tries again
        if (thawed) sys.setAttribute(pause.history, frozen_attribute, "") catch |err|
            std.log.err("cannot clear the note of frozen sandboxes: {t}", .{err});
        return paused;
    }
};

pub const Pause = struct {
    freezer: *Freezer,
    history: linux.fd_t,
    cgroups: [][:0]const u8,
    counted: usize = 0,
    started: u64 = 0,

    /// Let the sandboxes run again. Returns how many nanoseconds they stood still.
    pub fn end(self: *Pause) u64 {
        defer self.* = .{ .freezer = self.freezer, .history = self.history, .cgroups = &.{} };
        return if (self.cgroups.len > 0) self.freezer.release(self) else 0;
    }

    /// Leave the sandboxes and the note as a crash would. `recover` lets them go on.
    pub fn leave(self: *Pause) void {
        const freezer = self.freezer;
        freezer.mutex.lockUncancelable(freezer.io);
        defer freezer.mutex.unlock(freezer.io);
        for (self.cgroups[0..self.counted]) |cgroup| {
            const held = freezer.held.getPtr(cgroup).?;
            held.pauses -= 1;
            // Another view that shares the sandbox must not thaw it either
            held.ours = false;
            if (held.pauses == 0) freezer.drop(cgroup);
        }
        self.cgroups = &.{};
    }
};

pub fn readSandboxes(arena: Allocator, history: linux.fd_t) Error![][:0]const u8 {
    return readList(arena, history, sandboxes_attribute);
}

/// Replace the sandbox list of a view. Leaves out cgroups that no longer exist.
pub fn writeSandboxes(arena: Allocator, history: linux.fd_t, cgroups: []const [:0]const u8) Error!void {
    var text: std.ArrayList(u8) = .empty;
    for (cgroups) |cgroup| {
        if (!try exists(cgroup)) continue;
        try text.appendSlice(arena, cgroup);
        try text.append(arena, '\n');
    }
    if (text.items.len > attribute_size) return error.TooManySandboxes;
    try sys.setAttribute(history, sandboxes_attribute, text.items);
}

/// Refuse a path that is no cgroup, or one that would freeze this daemon.
pub fn checkCgroup(arena: Allocator, cgroup: [:0]const u8) Error!void {
    const mount = "/sys/fs/cgroup/";
    if (!std.mem.startsWith(u8, cgroup, mount)) return error.InvalidCgroup;
    if (std.mem.findScalar(u8, cgroup, '\n') != null) return error.InvalidCgroup;
    var parts = std.mem.splitScalar(u8, cgroup[mount.len..], '/');
    while (parts.next()) |part| {
        if (part.len == 0 or part[0] == '.') return error.InvalidCgroup;
    }
    if (!try exists(cgroup)) return error.InvalidCgroup;

    var buffer: [4096]u8 = undefined;
    const own = try readFile("/proc/self/cgroup", &buffer);
    const line = std.mem.trimEnd(u8, own, "\n");
    const start = std.mem.find(u8, line, "0::/") orelse return error.InvalidCgroup;
    const ours = try std.fmt.allocPrint(arena, "{s}{s}/", .{ mount, line[start + "0::/".len ..] });
    if (std.mem.startsWith(u8, ours, try std.fmt.allocPrint(arena, "{s}/", .{cgroup}))) return error.InvalidCgroup;
}

fn readList(arena: Allocator, history: linux.fd_t, attribute: [:0]const u8) Error![][:0]const u8 {
    var buffer: [2 * attribute_size]u8 = undefined;
    const text = try sys.getAttribute(history, attribute, &buffer) orelse return &.{};
    var found: std.ArrayList([:0]const u8) = .empty;
    var lines = std.mem.tokenizeScalar(u8, text, '\n');
    while (lines.next()) |line| try found.append(arena, try arena.dupeSentinel(u8, line, 0));
    return found.items;
}

fn controlFile(buffer: *[linux.PATH_MAX]u8, cgroup: []const u8, name: []const u8) Error![:0]const u8 {
    return std.fmt.bufPrintSentinel(buffer, "{s}/{s}", .{ cgroup, name }, 0) catch error.NameTooLong;
}

fn isGone(err: Error) bool {
    return err == error.NotFound or err == error.Gone;
}

fn exists(cgroup: []const u8) Error!bool {
    var path: [linux.PATH_MAX]u8 = undefined;
    _ = sys.stat(linux.AT.FDCWD, try controlFile(&path, cgroup, "cgroup.freeze")) catch |err|
        return if (isGone(err)) false else err;
    return true;
}

fn readFile(path: [:0]const u8, buffer: []u8) sys.Error![]const u8 {
    const fd: linux.fd_t = @intCast(try sys.check(linux.openat(linux.AT.FDCWD, path, .{ .CLOEXEC = true }, 0)));
    defer sys.close(fd);
    return buffer[0..try sys.check(linux.read(fd, buffer.ptr, buffer.len))];
}

fn openControl(cgroup: []const u8) Error!linux.fd_t {
    var path: [linux.PATH_MAX]u8 = undefined;
    const file = try controlFile(&path, cgroup, "cgroup.freeze");
    const flags: linux.O = .{ .ACCMODE = .RDWR, .CLOEXEC = true };
    return @intCast(try sys.check(linux.openat(linux.AT.FDCWD, file, flags, 0)));
}

fn isMarkedFrozen(control: linux.fd_t) Error!bool {
    var buffer: [16]u8 = undefined;
    const filled = sys.check(linux.pread(control, &buffer, buffer.len, 0)) catch |err|
        return if (isGone(err)) false else err;
    return filled > 0 and buffer[0] == '1';
}

fn setFrozen(control: linux.fd_t, frozen: bool) Error!void {
    _ = sys.check(linux.pwrite(control, if (frozen) "1" else "0", 1, 0)) catch |err|
        return if (isGone(err)) {} else err;
}

fn waitFrozen(cgroup: []const u8, deadline: u64) Error!void {
    var path: [linux.PATH_MAX]u8 = undefined;
    const file = try controlFile(&path, cgroup, "cgroup.events");
    const rc = sys.check(linux.openat(linux.AT.FDCWD, file, .{ .CLOEXEC = true }, 0)) catch |err|
        return if (isGone(err)) {} else err;
    const fd: linux.fd_t = @intCast(rc);
    defer sys.close(fd);
    while (true) {
        var buffer: [256]u8 = undefined;
        const filled = sys.check(linux.pread(fd, &buffer, buffer.len, 0)) catch |err|
            return if (isGone(err)) {} else err;
        if (std.mem.find(u8, buffer[0..filled], "frozen 1") != null) return;
        const now = sys.now();
        if (now >= deadline) return error.FreezeTimeout;
        // The kernel signals a change of cgroup.events as POLLPRI
        var polled = [_]linux.pollfd{.{ .fd = fd, .events = linux.POLL.PRI, .revents = 0 }};
        const left: i32 = @intCast((deadline - now) / std.time.ns_per_ms + 1);
        _ = linux.poll(&polled, 1, left);
    }
}

test checkCgroup {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    for ([_][:0]const u8{ "/tmp", "/sys/fs/cgroup/", "/sys/fs/cgroup/../x", "/sys/fs/cgroup/a//b", "/sys/fs/cgroup/none" }) |path| {
        try std.testing.expectError(error.InvalidCgroup, checkCgroup(arena.allocator(), path));
    }
}
