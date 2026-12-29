//! Runs one kernel operation and prints how long it took in nanoseconds, so the
//! benchmark measures the call and not the start of a process.

const std = @import("std");
const linux = std.os.linux;
const agentfs = @import("agentfs");
const small_files = @import("small_files.zig");

const usage =
    \\bench-driver create PATH
    \\bench-driver snapshot SOURCE DEST ro|rw
    \\bench-driver reflink SOURCE DEST [EXCLUDE ...]
    \\bench-driver delete PATH
    \\bench-driver access PATH ro|rw
    \\bench-driver overlay TARGET UPPER WORK LOWER...    top layer first
    \\bench-driver bind SOURCE TARGET
    \\bench-driver unmount TARGET
    \\bench-driver small-files COUNT SIZE FOLDER...       one thread per folder
    \\
;

fn now() u64 {
    var ts: linux.timespec = undefined;
    _ = linux.clock_gettime(.MONOTONIC, &ts);
    return @as(u64, @intCast(ts.sec)) * std.time.ns_per_s + @as(u64, @intCast(ts.nsec));
}

fn parseAccess(text: []const u8) !agentfs.btrfs.Access {
    if (std.mem.eql(u8, text, "ro")) return .read_only;
    if (std.mem.eql(u8, text, "rw")) return .writable;
    return error.Usage;
}

fn run(command: []const u8, args: []const [:0]const u8) !void {
    const Command = enum { create, snapshot, reflink, delete, access, overlay, bind, unmount };
    const parsed = std.meta.stringToEnum(Command, command) orelse return error.Usage;
    const wanted: usize = switch (parsed) {
        .create, .delete, .unmount => 1,
        .access, .bind, .reflink => 2,
        .snapshot => 3,
        .overlay => 4,
    };
    if (args.len < wanted or (parsed != .overlay and parsed != .reflink and args.len > wanted)) return error.Usage;
    switch (parsed) {
        .create => try agentfs.btrfs.createSubvolume(args[0]),
        .snapshot => try agentfs.btrfs.snapshot(args[0], args[1], try parseAccess(args[2])),
        .reflink => try agentfs.xfs.snapshot(args[0], args[1], args[2..]),
        .delete => try agentfs.btrfs.deleteSubvolume(args[0]),
        .access => try agentfs.btrfs.setAccess(args[0], try parseAccess(args[1])),
        .overlay => try agentfs.mount.overlay(.{
            .upper = .{ .dir = args[1], .work = args[2] },
            .lowers = args[3..],
            .userxattr = true,
        }, args[0]),
        .bind => try agentfs.mount.bind(args[0], args[1]),
        .unmount => try agentfs.mount.unmount(args[0]),
    }
}

fn report(command: []const u8, err: anyerror) u8 {
    if (err == error.Usage) {
        std.debug.print("{s}", .{usage});
        return 2;
    }
    std.debug.print("{s}: {t}\n", .{ command, err });
    return 1;
}

/// Print one line per phase: its name and the nanoseconds it took.
fn runSmallFiles(init: std.process.Init, args: []const [:0]const u8) !void {
    if (args.len < 3) return error.Usage;
    const count = std.fmt.parseInt(usize, args[0], 10) catch return error.Usage;
    const size = std.fmt.parseInt(usize, args[1], 10) catch return error.Usage;
    var buffer: [256]u8 = undefined;
    var stdout: std.Io.File.Writer = .init(.stdout(), init.io, &buffer);
    for (std.enums.values(small_files.Phase)) |phase| {
        const start = now();
        try small_files.runPhase(init.arena.allocator(), phase, args[2..], count, size);
        try stdout.interface.print("{t} {d}\n", .{ phase, now() - start });
    }
    try stdout.interface.flush();
}

pub fn main(init: std.process.Init) !u8 {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len < 2) {
        std.debug.print("{s}", .{usage});
        return 2;
    }
    if (std.mem.eql(u8, args[1], "small-files")) {
        runSmallFiles(init, args[2..]) catch |err| return report(args[1], err);
        return 0;
    }
    const start = now();
    run(args[1], args[2..]) catch |err| return report(args[1], err);
    const elapsed = now() - start;
    var buffer: [32]u8 = undefined;
    var stdout: std.Io.File.Writer = .init(.stdout(), init.io, &buffer);
    try stdout.interface.print("{d}\n", .{elapsed});
    try stdout.interface.flush();
    return 0;
}
