//! Runs merge programs for the daemon (D13), as `agentfs run-steps` in a folder with copies.
//!
//! The programs read files that agents wrote. So they are the user nobody, have no network
//! and see only their own processes. They can write to this folder, which is `/tmp/work`
//! for them, and to the rest of /tmp, which starts empty. When this program ends, the
//! kernel ends all that they started.

const std = @import("std");
const linux = std.os.linux;
const sys = @import("sys.zig");

pub const command = "run-steps";
/// Argument of the command when a job needs `own_program`
pub const with_program = "with-program";
/// The user and group nobody
pub const nobody = 65534;
/// The file with the list of jobs
pub const jobs_name = "jobs";

/// Where the programs find the folder. Its real path leads through folders that only root
/// can enter, and git for one wants to look at the path it is in.
const work = "/tmp/work";
/// This program, for jobs that the daemon does itself
pub const own_program = "/tmp/agentfs";

const max_at_once = 8;
/// For all jobs together
const max_seconds = 120;
const limits = [_]struct { linux.rlimit_resource, u64 }{
    .{ .CORE, 0 },
    // Bytes in one file, and of memory
    .{ .FSIZE, 4 << 30 },
    .{ .DATA, 4 << 30 },
    .{ .NPROC, 4096 },
};

/// A program to run in the folder `N`, where N is the place of the job in the list. What it
/// prints goes to `N.out`.
pub const Job = struct { run: []const []const u8, seconds: u32 };

/// How a job ended, one line of JSON on the standard output for each
pub const Result = struct {
    job: usize,
    /// Exit code. Null when the program did not start or did not end by itself.
    code: ?u8 = null,
    /// The reason for that
    failure: []const u8 = "",
};

pub fn run(init: std.process.Init, arguments: []const [:0]const u8) !u8 {
    if (try isolate(arguments.len > 0)) |code| return code;
    const arena = init.arena.allocator();
    const text = try std.Io.Dir.cwd().readFileAlloc(init.io, jobs_name, arena, .unlimited);
    var environ: std.process.Environ.Map = .init(arena);
    if (init.environ_map.get("PATH")) |value| try environ.put("PATH", value);
    for ([_][2][]const u8{
        .{ "HOME", "/tmp" },
        .{ "LC_ALL", "C.UTF-8" },
        // The settings of the host, and of a repository around the store, are not for this
        .{ "GIT_CONFIG_NOSYSTEM", "1" },
        .{ "GIT_CONFIG_GLOBAL", "/dev/null" },
        .{ "GIT_CEILING_DIRECTORIES", work },
    }) |pair| try environ.put(pair[0], pair[1]);

    var runner: Runner = .{
        .io = init.io,
        .jobs = try std.json.parseFromSliceLeaky([]const Job, arena, text, .{}),
        .environ = &environ,
        .end = sys.now() + max_seconds * std.time.ns_per_s,
    };
    var threads: std.ArrayList(std.Thread) = .empty;
    for (1..@min(runner.jobs.len, max_at_once, std.Thread.getCpuCount() catch 1)) |_| {
        // Fewer at once is all right as well
        try threads.append(arena, std.Thread.spawn(.{}, Runner.work, .{&runner}) catch break);
    }
    runner.work();
    for (threads.items) |thread| thread.join();
    return 0;
}

/// Go on as a process without rights. The process from before only waits for it, and gets
/// its exit code here.
fn isolate(needs_program: bool) !?u8 {
    // Threads of the daemon block some signals, and that is inherited
    _ = try sys.check(linux.sigprocmask(linux.SIG.SETMASK, &linux.sigemptyset(), null));
    try dieWithParent();
    const program: linux.fd_t = @intCast(try sys.check(linux.open("/proc/self/exe", .{ .CLOEXEC = true }, 0)));
    _ = try sys.check(linux.unshare(linux.CLONE.NEWNS | linux.CLONE.NEWNET | linux.CLONE.NEWIPC | linux.CLONE.NEWPID));
    const pid: linux.pid_t = @intCast(try sys.check(linux.fork()));
    if (pid != 0) {
        var status: i32 = 0;
        while (linux.errno(linux.waitpid(pid, &status, 0)) == .INTR) {}
        const ended: u32 = @bitCast(status);
        return if (linux.W.IFEXITED(ended)) linux.W.EXITSTATUS(ended) else 1;
    }
    // Or the next mount would show up outside as well
    _ = try sys.check(linux.mount(null, "/", null, linux.MS.REC | linux.MS.PRIVATE, 0));
    try setMounts("/", linux.AT.RECURSIVE, .{ .set = read_only });
    const options = "size=1g,mode=1777";
    _ = try sys.check(linux.mount("tmpfs", "/tmp", "tmpfs", linux.MS.NOSUID | linux.MS.NODEV, @intFromPtr(options)));
    _ = try sys.check(linux.mount("proc", "/proc", "proc", linux.MS.NOSUID | linux.MS.NODEV | linux.MS.NOEXEC, 0));
    _ = linux.syscall1(.umask, 0o022);
    _ = try sys.check(linux.mkdir(work, 0o755));
    _ = try sys.check(linux.mount(".", work, null, linux.MS.BIND, 0));
    try setMounts(work, 0, .{ .clear = read_only });
    // It takes longer than most merges of one file
    if (needs_program) try copyProgram(program);
    _ = try sys.check(linux.chdir(work));
    for (limits) |limit| _ = try sys.check(linux.setrlimit(limit[0], &.{ .cur = limit[1], .max = limit[1] }));
    _ = try sys.check(linux.setgroups(0, &[_]linux.gid_t{}));
    _ = try sys.check(linux.setresgid(nobody, nobody, nobody));
    _ = try sys.check(linux.setresuid(nobody, nobody, nobody));
    _ = try sys.check(linux.prctl(@backingInt(linux.PR.SET_NO_NEW_PRIVS), 1, 0, 0, 0));
    // The change of the user cleared it
    try dieWithParent();
    return null;
}

/// `struct mount_attr` of linux/mount.h
const MountAttributes = extern struct { set: u64 = 0, clear: u64 = 0, propagation: u64 = 0, userns_fd: u64 = 0 };
const read_only = 0x1;

fn setMounts(path: [:0]const u8, flags: u32, attributes: MountAttributes) !void {
    _ = try sys.check(linux.syscall5(.mount_setattr, @as(usize, @bitCast(@as(isize, linux.AT.FDCWD))), @intFromPtr(path.ptr), flags, @intFromPtr(&attributes), @sizeOf(MountAttributes)));
}

/// An upgrade can have deleted the file of the running daemon, and such a file cannot be mounted.
fn copyProgram(program: linux.fd_t) !void {
    const copy: linux.fd_t = @intCast(try sys.check(linux.open(own_program, .{ .ACCMODE = .WRONLY, .CREAT = true, .CLOEXEC = true }, 0o755)));
    defer sys.close(copy);
    while (try sys.check(linux.sendfile(copy, program, null, 1 << 30)) > 0) {}
}

/// So the programs do not outlive the daemon.
fn dieWithParent() !void {
    _ = try sys.check(linux.prctl(@backingInt(linux.PR.SET_PDEATHSIG), @backingInt(linux.SIG.KILL), 0, 0, 0));
}

const Runner = struct {
    io: std.Io,
    jobs: []const Job,
    environ: *const std.process.Environ.Map,
    /// When all jobs have to be done
    end: u64,
    next: std.atomic.Value(usize) = .init(0),

    fn work(self: *Runner) void {
        while (true) {
            const index = self.next.fetchAdd(1, .monotonic);
            if (index >= self.jobs.len) return;
            var buffer: [512]u8 = undefined;
            const result = self.runJob(index, &buffer) catch |err| Result{ .job = index, .failure = @errorName(err) };
            // In one piece, because the threads share the output
            var line: [2048]u8 = undefined;
            var out: std.Io.Writer = .fixed(&line);
            std.json.Stringify.value(result, .{}, &out) catch continue;
            out.writeByte('\n') catch continue;
            sys.writeAll(linux.STDOUT_FILENO, out.buffered()) catch return;
        }
    }

    fn runJob(self: *Runner, index: usize, buffer: []u8) !Result {
        const job = self.jobs[index];
        const left = (self.end -| sys.now()) / std.time.ns_per_ms;
        if (left == 0) return .{ .job = index, .failure = "no time was left" };
        var names: [2][32]u8 = undefined;
        const folder = try std.Io.Dir.cwd().openDir(self.io, try std.fmt.bufPrint(&names[0], "{d}", .{index}), .{});
        defer folder.close(self.io);
        const out = try std.Io.Dir.cwd().createFile(self.io, try std.fmt.bufPrint(&names[1], "{d}.out", .{index}), .{});
        defer out.close(self.io);
        var child = std.process.spawn(self.io, .{
            .argv = job.run,
            .cwd = .{ .dir = folder },
            .environ_map = self.environ,
            .stdin = .ignore,
            .stdout = .{ .file = out },
            .stderr = .{ .file = out },
            .pgid = 0,
        }) catch |err| {
            const name = job.run[0][0..@min(job.run[0].len, 200)];
            return .{ .job = index, .failure = try std.fmt.bufPrint(buffer, "cannot start {s}: {t}", .{ name, err }) };
        };
        const pid = child.id.?;
        const waiting: linux.fd_t = @intCast(try sys.check(linux.pidfd_open(pid, 0)));
        defer sys.close(waiting);
        var polled = [_]linux.pollfd{.{ .fd = waiting, .events = linux.POLL.IN, .revents = 0 }};
        const limit = @min(@as(u64, job.seconds) * std.time.ms_per_s, left);
        const is_late = linux.poll(&polled, polled.len, @intCast(limit)) == 0;
        if (is_late) _ = linux.kill(-pid, .KILL);
        const term = try child.wait(self.io);
        if (is_late) return .{ .job = index, .failure = try std.fmt.bufPrint(buffer, "stopped after {d} s", .{limit / std.time.ms_per_s}) };
        return switch (term) {
            .exited => |code| .{ .job = index, .code = code },
            else => .{ .job = index, .failure = try std.fmt.bufPrint(buffer, "{f}", .{term}) },
        };
    }
};

test "layouts match linux/mount.h" {
    const c = @import("kernel_headers");
    try std.testing.expectEqual(@sizeOf(c.struct_mount_attr), @sizeOf(MountAttributes));
    try std.testing.expectEqual(@offsetOf(c.struct_mount_attr, "attr_clr"), @offsetOf(MountAttributes, "clear"));
    try std.testing.expectEqual(@as(u64, @intCast(c.MOUNT_ATTR_RDONLY)), read_only);
}
