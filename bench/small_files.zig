//! Small file load: one thread per folder argument creates, stats, reads and deletes files.

const std = @import("std");
const linux = std.os.linux;
const agentfs = @import("agentfs");
const check = agentfs.sys.check;

pub const Phase = enum { create, stat, read, delete };

const Job = struct {
    dir: [:0]const u8,
    thread: usize,
    count: usize,
    size: usize,
    phase: Phase,
    failed: bool = false,

    fn run(job: *Job) void {
        job.work() catch |err| {
            std.debug.print("small-files {t} in {s}: {t}\n", .{ job.phase, job.dir, err });
            job.failed = true;
        };
    }

    fn work(job: *Job) !void {
        var folder_buffer: [linux.PATH_MAX]u8 = undefined;
        const folder = try std.fmt.bufPrintSentinel(&folder_buffer, "{s}/load-{d}", .{ job.dir, job.thread }, 0);
        if (job.phase == .create) _ = try check(linux.mkdirat(linux.AT.FDCWD, folder, 0o755));
        const dir = try agentfs.sys.openDir(folder);
        defer agentfs.sys.close(dir);
        var data: [64 * 1024]u8 = @splat('x');
        const bytes = data[0..job.size];
        for (0..job.count) |number| {
            var name_buffer: [32]u8 = undefined;
            const name = try std.fmt.bufPrintSentinel(&name_buffer, "f{d}", .{number}, 0);
            switch (job.phase) {
                // Write a temporary file, then rename it, as editors and compilers do
                .create => {
                    const flags: linux.O = .{ .ACCMODE = .WRONLY, .CREAT = true, .CLOEXEC = true };
                    const fd: linux.fd_t = @intCast(try check(linux.openat(dir, "tmp", flags, 0o644)));
                    defer agentfs.sys.close(fd);
                    _ = try check(linux.write(fd, bytes.ptr, bytes.len));
                    _ = try check(linux.renameat2(dir, "tmp", dir, name, .{}));
                },
                .stat => {
                    var info: linux.Statx = undefined;
                    _ = try check(linux.statx(dir, name, 0, .{ .SIZE = true, .MTIME = true }, &info));
                },
                .read => {
                    const fd: linux.fd_t = @intCast(try check(linux.openat(dir, name, .{ .CLOEXEC = true }, 0)));
                    defer agentfs.sys.close(fd);
                    _ = try check(linux.read(fd, bytes.ptr, bytes.len));
                },
                .delete => _ = try check(linux.unlinkat(dir, name, 0)),
            }
        }
        if (job.phase == .delete) _ = try check(linux.unlinkat(linux.AT.FDCWD, folder, linux.AT.REMOVEDIR));
    }
};

/// Run one phase in every folder at once. The caller times it.
pub fn runPhase(arena: std.mem.Allocator, phase: Phase, dirs: []const [:0]const u8, count: usize, size: usize) !void {
    if (size == 0 or size > 64 * 1024) return error.InvalidArgument;
    const jobs = try arena.alloc(Job, dirs.len);
    const threads = try arena.alloc(std.Thread, dirs.len);
    for (jobs, dirs, 0..) |*job, dir, thread| {
        job.* = .{ .dir = dir, .thread = thread, .count = count, .size = size, .phase = phase };
    }
    for (threads, jobs) |*thread, *job| thread.* = try std.Thread.spawn(.{}, Job.run, .{job});
    for (threads) |thread| thread.join();
    for (jobs) |job| if (job.failed) return error.Unexpected;
}
