//! Error mapping and path helpers shared by the system call wrappers.

const std = @import("std");
const linux = std.os.linux;

pub const Error = error{
    NotPermitted,
    NotFound,
    AlreadyExists,
    Busy,
    InvalidArgument,
    /// The path is not on btrfs, or the kernel lacks the call
    Unsupported,
    /// Source and destination are on different file systems
    CrossDevice,
    NoSpace,
    NameTooLong,
    ReadOnly,
    NotDirectory,
    NotEmpty,
    /// A symbolic link where none is allowed
    SymbolicLink,
    /// The object behind an open file is gone, such as a removed cgroup
    Gone,
    Unexpected,
};

/// Turn a raw system call result into a value or an error.
pub fn check(rc: usize) Error!usize {
    return switch (linux.errno(rc)) {
        .SUCCESS => rc,
        .PERM, .ACCES => error.NotPermitted,
        .NOENT => error.NotFound,
        .EXIST => error.AlreadyExists,
        .BUSY, .TXTBSY => error.Busy,
        .INVAL => error.InvalidArgument,
        .NOTTY, .OPNOTSUPP, .NOSYS => error.Unsupported,
        .XDEV => error.CrossDevice,
        .NOSPC, .DQUOT => error.NoSpace,
        .NAMETOOLONG => error.NameTooLong,
        .ROFS => error.ReadOnly,
        .NOTDIR => error.NotDirectory,
        .NOTEMPTY => error.NotEmpty,
        .LOOP => error.SymbolicLink,
        .NODEV => error.Gone,
        else => |e| {
            std.log.err("unexpected errno {t}", .{e});
            return error.Unexpected;
        },
    };
}

pub fn openDir(path: [:0]const u8) Error!linux.fd_t {
    const flags: linux.O = .{ .DIRECTORY = true, .CLOEXEC = true };
    return @intCast(try check(linux.openat(linux.AT.FDCWD, path, flags, 0)));
}

pub fn close(fd: linux.fd_t) void {
    _ = linux.close(fd);
}

/// Open a folder by its name in `parent`.
pub fn openDirAt(parent: linux.fd_t, name: [:0]const u8) Error!linux.fd_t {
    const flags: linux.O = .{ .DIRECTORY = true, .NOFOLLOW = true, .CLOEXEC = true };
    return @intCast(try check(linux.openat(parent, name, flags, 0)));
}

/// struct open_how from linux/openat2.h
const OpenHow = extern struct { flags: u64, mode: u64 = 0, resolve: u64 };
const resolve_no_magiclinks: u64 = 0x02;
const resolve_no_symlinks: u64 = 0x04;
const resolve_beneath: u64 = 0x08;

/// Open a folder below `root` without following any symbolic link. Use this for
/// every path inside a view, because the programs in a sandbox control what is there.
pub fn openBeneath(root: linux.fd_t, path: [:0]const u8) Error!linux.fd_t {
    const flags: linux.O = .{ .DIRECTORY = true, .NOFOLLOW = true, .CLOEXEC = true };
    const how: OpenHow = .{
        .flags = @as(u32, @bitCast(flags)),
        .resolve = resolve_beneath | resolve_no_symlinks | resolve_no_magiclinks,
    };
    var attempts: usize = 0;
    while (true) : (attempts += 1) {
        const rc = linux.syscall4(
            .openat2,
            @as(usize, @bitCast(@as(isize, root))),
            @intFromPtr(path.ptr),
            @intFromPtr(&how),
            @sizeOf(OpenHow),
        );
        // The kernel gives EAGAIN when a rename elsewhere made the check unsure
        if (linux.errno(rc) == .AGAIN and attempts < 100) continue;
        return @intCast(try check(rc));
    }
}

pub const Stat = struct { inode: u64, uid: linux.uid_t, gid: linux.gid_t, is_dir: bool };

/// Stat `name` in `parent` without following it. An empty name means `parent` itself.
pub fn stat(parent: linux.fd_t, name: [:0]const u8) Error!Stat {
    var out: linux.Statx = undefined;
    const flags = linux.AT.SYMLINK_NOFOLLOW | linux.AT.EMPTY_PATH;
    const mask: linux.STATX = .{ .TYPE = true, .INO = true, .UID = true, .GID = true };
    _ = try check(linux.statx(parent, name, flags, mask, &out));
    return .{
        .inode = out.ino,
        .uid = out.uid,
        .gid = out.gid,
        .is_dir = out.mode & linux.S.IFMT == linux.S.IFDIR,
    };
}

pub fn makeDir(parent: linux.fd_t, name: [:0]const u8) Error!void {
    _ = try check(linux.mkdirat(parent, name, 0o700));
}

/// Remove an empty folder.
pub fn removeDir(parent: linux.fd_t, name: [:0]const u8) Error!void {
    _ = try check(linux.unlinkat(parent, name, linux.AT.REMOVEDIR));
}

/// Rename within one folder. Fails when `new` exists.
pub fn rename(parent: linux.fd_t, old: [:0]const u8, new: [:0]const u8) Error!void {
    _ = try check(linux.renameat2(parent, old, parent, new, .{ .NOREPLACE = true }));
}

pub fn changeOwner(fd: linux.fd_t, uid: linux.uid_t, gid: linux.gid_t) Error!void {
    _ = try check(linux.fchown(fd, uid, gid));
}

/// Read an extended attribute into `buffer`. Null when it is not set.
pub fn getAttribute(fd: linux.fd_t, name: [:0]const u8, buffer: []u8) Error!?[]const u8 {
    const rc = linux.fgetxattr(fd, name, buffer.ptr, buffer.len);
    if (linux.errno(rc) == .NODATA) return null;
    return buffer[0..try check(rc)];
}

pub fn setAttribute(fd: linux.fd_t, name: [:0]const u8, value: []const u8) Error!void {
    _ = try check(linux.fsetxattr(fd, name, value.ptr, value.len, 0));
}

pub const Entry = struct { name: [:0]const u8, inode: u64 };

/// List a folder. For a nested subvolume the inode is the ID of its tree.
pub fn list(arena: std.mem.Allocator, dir: linux.fd_t) (Error || std.mem.Allocator.Error)![]Entry {
    // A file description of its own, so the read position is not shared
    const fd = try openDirAt(dir, ".");
    defer close(fd);
    var entries: std.ArrayList(Entry) = .empty;
    var buffer: [32 * 1024]u8 align(@alignOf(linux.dirent64)) = undefined;
    while (true) {
        const filled = try check(linux.getdents64(fd, &buffer, buffer.len));
        if (filled == 0) return entries.items;
        var offset: usize = 0;
        while (offset < filled) {
            const item: *align(1) linux.dirent64 = @ptrCast(&buffer[offset]);
            offset += item.reclen;
            const name = std.mem.span(@as([*:0]const u8, @ptrCast(&item.name)));
            if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) continue;
            try entries.append(arena, .{ .name = try arena.dupeSentinel(u8, name, 0), .inode = item.ino });
        }
    }
}

/// Delete an ordinary folder with its content. Nobody else may change it meanwhile.
/// Walks with one open folder and goes back up through "..", so depth costs nothing.
pub fn deleteFolder(parent: linux.fd_t, name: [:0]const u8) Error!void {
    var current = try openDirAt(parent, name);
    defer close(current);
    var depth: usize = 0;
    var buffer: [32 * 1024]u8 align(@alignOf(linux.dirent64)) = undefined;
    walk: while (true) {
        // Read from the start again: everything seen before is deleted by now
        const listing = try openDirAt(current, ".");
        defer close(listing);
        var empty = true;
        while (true) {
            const filled = try check(linux.getdents64(listing, &buffer, buffer.len));
            if (filled == 0) break;
            var offset: usize = 0;
            while (offset < filled) {
                const item: *align(1) linux.dirent64 = @ptrCast(&buffer[offset]);
                offset += item.reclen;
                const entry = std.mem.span(@as([*:0]const u8, @ptrCast(&item.name)));
                if (std.mem.eql(u8, entry, ".") or std.mem.eql(u8, entry, "..")) continue;
                empty = false;
                if (item.type != linux.DT.DIR) {
                    _ = try check(linux.unlinkat(current, entry, 0));
                    continue;
                }
                if (removeDir(current, entry)) |_| continue else |err| if (err != error.NotEmpty) return err;
                const below = try openDirAt(current, entry);
                close(current);
                current = below;
                depth += 1;
                continue :walk;
            }
        }
        if (!empty) continue;
        if (depth == 0) break;
        const above: linux.fd_t = @intCast(try check(linux.openat(current, "..", .{ .DIRECTORY = true, .CLOEXEC = true }, 0)));
        close(current);
        current = above;
        depth -= 1;
    }
    try removeDir(parent, name);
}

/// Current path of an open folder. Only for messages: it can change at any time.
pub fn pathOf(arena: std.mem.Allocator, fd: linux.fd_t) (Error || std.mem.Allocator.Error)![]const u8 {
    var link: [32]u8 = undefined;
    var target: [linux.PATH_MAX]u8 = undefined;
    const name = std.fmt.bufPrintSentinel(&link, "/proc/self/fd/{d}", .{fd}, 0) catch unreachable;
    const length = try check(linux.readlinkat(linux.AT.FDCWD, name, &target, target.len));
    return arena.dupe(u8, target[0..length]);
}

/// Wait until the names in a folder are on disk. Before Linux 7.5 the call can return too
/// early on btrfs while another one for the same folder runs (kernel commit 1dc49a72e437).
pub fn syncDir(dir: linux.fd_t) Error!void {
    _ = try check(linux.fsync(dir));
}

/// Nanoseconds of the monotonic clock.
pub fn now() u64 {
    return readClock(.MONOTONIC);
}

/// Milliseconds since 1970.
pub fn wallClock() u64 {
    return readClock(.REALTIME) / std.time.ns_per_ms;
}

fn readClock(clock: linux.clockid_t) u64 {
    var ts: linux.timespec = undefined;
    _ = linux.clock_gettime(clock, &ts);
    return @as(u64, @intCast(ts.sec)) * std.time.ns_per_s + @as(u64, @intCast(ts.nsec));
}

/// Split "/a/b/c" into its parent directory and last component.
pub const Split = struct {
    parent: [:0]const u8,
    name: []const u8,

    pub fn init(path: []const u8, buffer: *[linux.PATH_MAX]u8) Error!Split {
        const trimmed = std.mem.trimEnd(u8, path, "/");
        const name = std.fs.path.basename(trimmed);
        if (name.len == 0) return error.InvalidArgument;
        const parent = std.fs.path.dirname(trimmed) orelse ".";
        if (parent.len >= buffer.len) return error.NameTooLong;
        @memcpy(buffer[0..parent.len], parent);
        buffer[parent.len] = 0;
        return .{ .parent = buffer[0..parent.len :0], .name = name };
    }
};

test Split {
    var buffer: [linux.PATH_MAX]u8 = undefined;
    const abs = try Split.init("/store/views/a/", &buffer);
    try std.testing.expectEqualStrings("/store/views", abs.parent);
    try std.testing.expectEqualStrings("a", abs.name);
    const rel = try Split.init("a", &buffer);
    try std.testing.expectEqualStrings(".", rel.parent);
    try std.testing.expectError(error.InvalidArgument, Split.init("/", &buffer));
}

test "openBeneath refuses to leave the root" {
    const root = try openDir("/proc/self");
    defer close(root);
    try std.testing.expectError(error.CrossDevice, openBeneath(root, "../"));
    // /proc/self/cwd is a link
    try std.testing.expectError(error.NotDirectory, openBeneath(root, "cwd"));
    try std.testing.expectError(error.SymbolicLink, openBeneath(root, "cwd/."));
    close(try openBeneath(root, "task"));
}

test deleteFolder {
    const root = try openDir("/tmp");
    defer close(root);
    var buffer: [64]u8 = undefined;
    const name = try std.fmt.bufPrintSentinel(&buffer, "agentfs-test-{d}", .{linux.getpid()}, 0);
    try makeDir(root, name);
    // Deeper than any path reaches, with a file and a link to elsewhere on each level
    var current = try openDirAt(root, name);
    for (0..5000) |_| {
        const file = try check(linux.openat(current, "file", .{ .ACCMODE = .WRONLY, .CREAT = true }, 0o600));
        close(@intCast(file));
        _ = try check(linux.symlinkat("/tmp", current, "link"));
        try makeDir(current, "below");
        const below = try openDirAt(current, "below");
        close(current);
        current = below;
    }
    close(current);
    try deleteFolder(root, name);
    try std.testing.expectError(error.NotFound, stat(root, name));
}
