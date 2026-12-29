//! The agentfs program: `agentfs serve` is the daemon, every other command is a client.

const std = @import("std");
const linux = std.os.linux;
const agentfs = @import("root.zig");

pub const std_options: std.Options = .{ .log_level = .info };

const default_socket = "/run/agentfs.sock";

const usage =
    \\agentfs serve --store FOLDER [--socket PATH] [--owner UID]
    \\    Run as root on Btrfs or reflink-enabled XFS. UID may connect as well.
    \\
    \\agentfs [--socket PATH] COMMAND
    \\    create WORKSPACE [--uid N] [--gid N] [--build PATH]...
    \\    rules WORKSPACE [JSON]
    \\    workspaces
    \\    views WORKSPACE
    \\    checkpoints WORKSPACE VIEW
    \\    log WORKSPACE VIEW [--last N]
    \\    diff WORKSPACE VIEW|CHECKPOINT [VIEW|CHECKPOINT]
    \\    checkpoint WORKSPACE VIEW [NOTE] [--by NAME]
    \\    branch WORKSPACE FROM_VIEW NEW_VIEW [--by NAME]
    \\    rebase WORKSPACE VIEW [NEW_PARENT] [--by NAME]
    \\    merge WORKSPACE VIEW [NOTE] [--by NAME] [--strict yes]
    \\    conflicts WORKSPACE VIEW
    \\    resolve WORKSPACE VIEW [PATH]
    \\    restore WORKSPACE CHECKPOINT NEW_VIEW
    \\    discard WORKSPACE VIEW [--by NAME] [--force yes]
    \\    forget WORKSPACE CHECKPOINT
    \\    attach WORKSPACE VIEW CGROUP
    \\    detach WORKSPACE VIEW CGROUP
    \\
    \\The socket is /run/agentfs.sock unless --socket or AGENTFS_SOCKET says otherwise.
    \\
;

/// Names of the positional arguments, as fields of the request
fn fieldsOf(op: agentfs.server.Op) struct { names: []const []const u8, required: usize } {
    return switch (op) {
        .workspaces => .{ .names = &.{}, .required = 0 },
        .create, .views => .{ .names = &.{"workspace"}, .required = 1 },
        .rules => .{ .names = &.{ "workspace", "rules" }, .required = 1 },
        .checkpoints, .log, .conflicts, .discard => .{ .names = &.{ "workspace", "view" }, .required = 2 },
        .checkpoint, .merge => .{ .names = &.{ "workspace", "view", "note" }, .required = 2 },
        .diff => .{ .names = &.{ "workspace", "view", "with" }, .required = 2 },
        .branch => .{ .names = &.{ "workspace", "from", "view" }, .required = 3 },
        .rebase => .{ .names = &.{ "workspace", "view", "onto" }, .required = 2 },
        .resolve => .{ .names = &.{ "workspace", "view", "path" }, .required = 2 },
        .restore => .{ .names = &.{ "workspace", "checkpoint", "view" }, .required = 3 },
        .forget => .{ .names = &.{ "workspace", "checkpoint" }, .required = 2 },
        .attach, .detach => .{ .names = &.{ "workspace", "view", "cgroup" }, .required = 3 },
    };
}

const Arguments = struct {
    positional: []const [:0]const u8,
    options: []const Option,

    const Option = struct { name: []const u8, value: [:0]const u8 };

    fn parse(arena: std.mem.Allocator, args: []const [:0]const u8) !Arguments {
        var positional: std.ArrayList([:0]const u8) = .empty;
        var options: std.ArrayList(Option) = .empty;
        var index: usize = 0;
        while (index < args.len) : (index += 1) {
            if (!std.mem.startsWith(u8, args[index], "--")) {
                try positional.append(arena, args[index]);
                continue;
            }
            if (index + 1 == args.len) return error.Usage;
            try options.append(arena, .{ .name = args[index][2..], .value = args[index + 1] });
            index += 1;
        }
        return .{ .positional = positional.items, .options = options.items };
    }

    fn allow(self: Arguments, names: []const []const u8) !void {
        for (self.options) |option| {
            for (names) |name| {
                if (std.mem.eql(u8, name, option.name)) break;
            } else return error.Usage;
        }
    }

    fn get(self: Arguments, name: []const u8) ?[:0]const u8 {
        for (self.options) |option| if (std.mem.eql(u8, name, option.name)) return option.value;
        return null;
    }

    fn getNumber(self: Arguments, name: []const u8) !?u32 {
        const text = self.get(name) orelse return null;
        return std.fmt.parseInt(u32, text, 10) catch error.Usage;
    }
};

fn serve(init: std.process.Init, args: Arguments, socket: [:0]const u8) !void {
    try args.allow(&.{ "store", "socket", "owner" });
    if (args.positional.len != 1) return error.Usage;
    const folder = args.get("store") orelse return error.Usage;
    // Answers contain paths below it, and clients can run in another folder
    if (folder[0] != '/') return error.Usage;
    const owner = try args.getNumber("owner");
    if (linux.geteuid() != 0) {
        std.log.err("the daemon needs root", .{});
        return error.NotPermitted;
    }
    const arena = init.arena.allocator();
    var store = agentfs.store.Store.open(init.io, std.heap.smp_allocator, arena, folder) catch |err| {
        if (err == error.Busy) std.log.err("another daemon uses {s}", .{folder});
        if (err == error.Unsupported) std.log.err("store {s} needs Btrfs or reflink-enabled XFS", .{folder});
        return err;
    };
    var server: agentfs.server.Server = .{
        .io = init.io,
        .store = &store,
        .listener = try agentfs.server.listen(socket, owner),
    };
    std.log.info("serving {s} ({t}) on {s}", .{ folder, store.filesystem, socket });
    try server.serve();
    _ = linux.unlink(socket);
    std.log.info("stopped", .{});
}

/// Send one request and print the answer. Returns the exit code.
fn call(init: std.process.Init, args: Arguments, socket: [:0]const u8) !u8 {
    const op = std.meta.stringToEnum(agentfs.server.Op, args.positional[0]) orelse return error.Usage;
    try args.allow(switch (op) {
        .create => &.{ "socket", "uid", "gid", "build" },
        .log => &.{ "socket", "last" },
        .checkpoint, .branch, .rebase => &.{ "socket", "by" },
        .discard => &.{ "socket", "by", "force" },
        .merge => &.{ "socket", "by", "strict" },
        else => &.{"socket"},
    });
    const values = args.positional[1..];
    const fields = fieldsOf(op);
    if (values.len < fields.required or values.len > fields.names.len) return error.Usage;

    const arena = init.arena.allocator();
    var request: std.Io.Writer.Allocating = .init(arena);
    var json: std.json.Stringify = .{ .writer = &request.writer };
    try json.beginObject();
    try json.objectField("op");
    try json.write(op);
    for (values, fields.names[0..values.len]) |value, name| {
        try json.objectField(name);
        if (std.mem.eql(u8, name, "rules")) {
            // A list, and not a text
            try json.write(std.json.parseFromSliceLeaky(std.json.Value, arena, value, .{}) catch return error.Usage);
        } else try json.write(@as([]const u8, value));
    }
    if (args.get("by")) |by| {
        try json.objectField("by");
        try json.write(@as([]const u8, by));
    }
    for ([_][]const u8{ "uid", "gid", "last" }) |name| if (try args.getNumber(name)) |number| {
        try json.objectField(name);
        try json.write(number);
    };
    for ([_][]const u8{ "force", "strict" }) |name| if (args.get(name)) |answer| {
        if (!std.mem.eql(u8, answer, "yes")) return error.Usage;
        try json.objectField(name);
        try json.write(true);
    };
    if (args.get("build") != null) {
        try json.objectField("build");
        try json.beginArray();
        for (args.options) |option| {
            if (std.mem.eql(u8, option.name, "build")) try json.write(@as([]const u8, option.value));
        }
        try json.endArray();
    }
    try json.endObject();
    try request.writer.writeByte('\n');

    const fd = agentfs.server.connect(socket) catch |err| {
        std.log.err("cannot reach the daemon at {s}: {t}", .{ socket, err });
        return 1;
    };
    defer agentfs.sys.close(fd);
    try agentfs.server.send(fd, request.written());
    var answer: std.ArrayList(u8) = .empty;
    while (std.mem.findScalar(u8, answer.items, '\n') == null) {
        try answer.ensureUnusedCapacity(arena, 4096);
        const free = answer.unusedCapacitySlice();
        const count = try agentfs.sys.check(linux.read(fd, free.ptr, free.len));
        if (count == 0) {
            std.log.err("the daemon closed the connection", .{});
            return 1;
        }
        answer.items.len += count;
    }
    var buffer: [4096]u8 = undefined;
    // A shell can share one redirected log between several commands.
    var stdout: std.Io.File.Writer = .initStreaming(.stdout(), init.io, &buffer);
    try stdout.interface.writeAll(answer.items);
    try stdout.interface.flush();
    return if (std.mem.startsWith(u8, answer.items, "{\"ok\":true")) 0 else 1;
}

fn run(init: std.process.Init) !u8 {
    const arena = init.arena.allocator();
    const words = (try init.minimal.args.toSlice(arena))[1..];
    // The daemon starts these
    if (words.len > 0) {
        if (std.mem.eql(u8, words[0], agentfs.runner.command)) return agentfs.runner.run(init, words[1..]);
        if (std.mem.eql(u8, words[0], agentfs.git.merge_command)) return agentfs.git.run(init);
        if (std.mem.eql(u8, words[0], agentfs.git.content_command)) return agentfs.git.mergeContent(init, words[1..]);
        if (std.mem.eql(u8, words[0], agentfs.keys.command)) return agentfs.keys.run(init, words[1..]);
    }
    const args = try Arguments.parse(arena, words);
    if (args.positional.len == 0) return error.Usage;
    const socket = args.get("socket") orelse
        if (init.environ_map.get("AGENTFS_SOCKET")) |path| try arena.dupeSentinel(u8, path, 0) else default_socket;
    if (!std.mem.eql(u8, args.positional[0], "serve")) return call(init, args, socket);
    try serve(init, args, socket);
    return 0;
}

pub fn main(init: std.process.Init) u8 {
    return run(init) catch |err| {
        if (err == error.Usage) {
            std.debug.print("{s}", .{usage});
            return 2;
        }
        std.log.err("{t}", .{err});
        return 1;
    };
}
