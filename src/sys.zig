//! Error mapping and path helpers shared by the system call wrappers.

const std = @import("std");
const linux = std.os.linux;

pub const Error = error{
    NotPermitted,
    NotFound,
    AlreadyExists,
    Busy,
    InvalidArgument,
    /// The filesystem or kernel lacks the requested operation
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

pub const Filesystem = enum(usize) { btrfs = 0x9123683e, xfs = 0x58465342 };

/// struct statfs for the two 64-bit Linux targets. Only the magic is needed.
const StatFs = extern struct { magic: usize, rest: [14]usize };

pub fn filesystem(fd: linux.fd_t) Error!Filesystem {
    var details: StatFs = undefined;
    _ = try check(linux.syscall2(.fstatfs, @intCast(fd), @intFromPtr(&details)));
    return switch (details.magic) {
        @backingInt(Filesystem.btrfs) => .btrfs,
        @backingInt(Filesystem.xfs) => .xfs,
        else => error.Unsupported,
    };
}

test "filesystem detection and reflink match the Linux ABI" {
    const c = @import("kernel_headers");
    try std.testing.expectEqual(@sizeOf(c.struct_statfs), @sizeOf(StatFs));
    try std.testing.expectEqual(@offsetOf(c.struct_statfs, "f_type"), @offsetOf(StatFs, "magic"));
    try std.testing.expectEqual(@as(usize, c.BTRFS_SUPER_MAGIC), @backingInt(Filesystem.btrfs));
    try std.testing.expectEqual(@as(usize, c.XFS_SUPER_MAGIC), @backingInt(Filesystem.xfs));
    try std.testing.expectEqual(@as(u32, c.FICLONE), ficlone);
}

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
const resolve_no_xdev: u64 = 0x01;
const resolve_no_magiclinks: u64 = 0x02;
const resolve_no_symlinks: u64 = 0x04;
const resolve_beneath: u64 = 0x08;

test "openat2 path restrictions match the Linux ABI" {
    const c = @import("kernel_headers");
    try std.testing.expectEqual(@sizeOf(c.struct_open_how), @sizeOf(OpenHow));
    try std.testing.expectEqual(@offsetOf(c.struct_open_how, "resolve"), @offsetOf(OpenHow, "resolve"));
    try std.testing.expectEqual(@as(u64, c.RESOLVE_NO_XDEV), resolve_no_xdev);
    try std.testing.expectEqual(@as(u64, c.RESOLVE_NO_MAGICLINKS), resolve_no_magiclinks);
    try std.testing.expectEqual(@as(u64, c.RESOLVE_NO_SYMLINKS), resolve_no_symlinks);
    try std.testing.expectEqual(@as(u64, c.RESOLVE_BENEATH), resolve_beneath);
}

/// Keep paths inside the view, even when an ancestor is a bind mount on the
/// same device. This matters before snapshotting, when creating build folders.
pub fn openBeneath(root: linux.fd_t, path: [:0]const u8) Error!linux.fd_t {
    const flags: linux.O = .{ .DIRECTORY = true, .NOFOLLOW = true, .CLOEXEC = true };
    const how: OpenHow = .{
        .flags = @as(u32, @bitCast(flags)),
        .resolve = resolve_beneath | resolve_no_symlinks | resolve_no_magiclinks | resolve_no_xdev,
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

pub const Stat = struct {
    inode: u64,
    mount_id: u64,
    uid: linux.uid_t,
    gid: linux.gid_t,
    /// Type and permissions
    mode: u16,
    size: u64,
    links: u32,
    /// Number of a device file, as `mknodat` takes it
    device: u32,
    /// When the content last changed
    time: linux.timespec,
    is_dir: bool,
};

/// Stat `name` in `parent` without following it. An empty name means `parent` itself.
pub fn stat(parent: linux.fd_t, name: [:0]const u8) Error!Stat {
    var out: linux.Statx = undefined;
    const flags = linux.AT.SYMLINK_NOFOLLOW | linux.AT.EMPTY_PATH;
    const mask: linux.STATX = .{
        .TYPE = true,
        .MODE = true,
        .INO = true,
        .UID = true,
        .GID = true,
        .SIZE = true,
        .NLINK = true,
        .MTIME = true,
        .MNT_ID = true,
    };
    _ = try check(linux.statx(parent, name, flags, mask, &out));
    return .{
        .inode = out.ino,
        .mount_id = out.mnt_id,
        .uid = out.uid,
        .gid = out.gid,
        .mode = out.mode,
        .size = out.size,
        .links = out.nlink,
        // new_encode_dev() of the kernel
        .device = (out.rdev_minor & 0xff) | (out.rdev_major << 8) | ((out.rdev_minor & ~@as(u32, 0xff)) << 12),
        .time = .{ .sec = out.mtime.sec, .nsec = out.mtime.nsec },
        .is_dir = out.mode & linux.S.IFMT == linux.S.IFDIR,
    };
}

pub fn makeDir(parent: linux.fd_t, name: [:0]const u8) Error!void {
    _ = try check(linux.mkdirat(parent, name, 0o700));
}

/// Delete anything but a folder.
pub fn deleteFile(parent: linux.fd_t, name: [:0]const u8) Error!void {
    _ = try check(linux.unlinkat(parent, name, 0));
}

/// Remove an empty folder.
pub fn removeDir(parent: linux.fd_t, name: [:0]const u8) Error!void {
    _ = try check(linux.unlinkat(parent, name, linux.AT.REMOVEDIR));
}

/// Rename within one folder. Fails when `new` exists.
pub fn rename(parent: linux.fd_t, old: [:0]const u8, new: [:0]const u8) Error!void {
    try move(parent, old, parent, new);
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

/// Path of a file in an open folder, for calls that take no folder. The file itself can be
/// of any type, and a link is not followed by the calls that start with "l".
pub const ProcPath = struct {
    buffer: [linux.NAME_MAX + 32]u8 = undefined,

    pub fn init(self: *ProcPath, folder: linux.fd_t, name: [:0]const u8) Error![:0]const u8 {
        return std.fmt.bufPrintSentinel(&self.buffer, "/proc/self/fd/{d}/{s}", .{ folder, name }, 0) catch error.NameTooLong;
    }
};

/// Only a snapshot copies the daemon's trusted attributes. A merge must leave them alone.
fn listAttributes(arena: std.mem.Allocator, folder: linux.fd_t, name: [:0]const u8, trusted: bool) (Error || std.mem.Allocator.Error)![]const [:0]const u8 {
    var path: ProcPath = .{};
    // XATTR_LIST_MAX
    const buffer = try arena.alloc(u8, 64 * 1024);
    const filled = try check(linux.llistxattr(try path.init(folder, name), buffer.ptr, buffer.len));
    var names: std.ArrayList([:0]const u8) = .empty;
    var at: usize = 0;
    while (at < filled) {
        const attribute = std.mem.span(@as([*:0]const u8, @ptrCast(buffer[at..].ptr)));
        at += attribute.len + 1;
        if (trusted or !std.mem.startsWith(u8, attribute, "trusted.")) try names.append(arena, attribute);
    }
    return names.items;
}

pub fn attributeOf(arena: std.mem.Allocator, folder: linux.fd_t, name: [:0]const u8, attribute: [:0]const u8) (Error || std.mem.Allocator.Error)!?[]const u8 {
    var path: ProcPath = .{};
    // XATTR_SIZE_MAX
    const buffer = try arena.alloc(u8, 64 * 1024);
    const rc = linux.lgetxattr(try path.init(folder, name), attribute, buffer.ptr, buffer.len);
    if (linux.errno(rc) == .NODATA) return null;
    return buffer[0..try check(rc)];
}

/// Whether two files have the same owner, permissions and extended attributes.
pub fn sameAttributes(gpa: std.mem.Allocator, folder_a: linux.fd_t, a: [:0]const u8, folder_b: linux.fd_t, b: [:0]const u8) (Error || std.mem.Allocator.Error)!bool {
    const x = try stat(folder_a, a);
    const y = try stat(folder_b, b);
    if (x.mode != y.mode or x.uid != y.uid or x.gid != y.gid) return false;
    var scratch: std.heap.ArenaAllocator = .init(gpa);
    defer scratch.deinit();
    const arena = scratch.allocator();
    const names = try listAttributes(arena, folder_a, a, false);
    if (names.len != (try listAttributes(arena, folder_b, b, false)).len) return false;
    for (names) |name| {
        const value = try attributeOf(arena, folder_a, a, name) orelse return false;
        const other = try attributeOf(arena, folder_b, b, name) orelse return false;
        if (!std.mem.eql(u8, value, other)) return false;
    }
    return true;
}

/// Open a regular file for reading. The caller has checked the type.
pub fn openFile(folder: linux.fd_t, name: [:0]const u8) Error!linux.fd_t {
    const flags: linux.O = .{ .NOFOLLOW = true, .NONBLOCK = true, .CLOEXEC = true };
    return @intCast(try check(linux.openat(folder, name, flags, 0)));
}

/// Whether two files are of the same type and hold the same.
pub fn sameContent(gpa: std.mem.Allocator, folder_a: linux.fd_t, a: [:0]const u8, folder_b: linux.fd_t, b: [:0]const u8) (Error || std.mem.Allocator.Error)!bool {
    const x = try stat(folder_a, a);
    const y = try stat(folder_b, b);
    if (x.mode & linux.S.IFMT != y.mode & linux.S.IFMT) return false;
    switch (x.mode & linux.S.IFMT) {
        linux.S.IFLNK => {
            var targets: [2][linux.PATH_MAX]u8 = undefined;
            const one = try check(linux.readlinkat(folder_a, a, &targets[0], linux.PATH_MAX));
            const two = try check(linux.readlinkat(folder_b, b, &targets[1], linux.PATH_MAX));
            return std.mem.eql(u8, targets[0][0..one], targets[1][0..two]);
        },
        linux.S.IFREG => {},
        else => return x.device == y.device,
    }
    if (x.size != y.size) return false;
    const one = try openFile(folder_a, a);
    defer close(one);
    const two = try openFile(folder_b, b);
    defer close(two);
    const buffer = try gpa.alloc(u8, 2 * 256 * 1024);
    defer gpa.free(buffer);
    const half = buffer.len / 2;
    while (true) {
        const got = try readAll(one, buffer[0..half]);
        if (got != try readAll(two, buffer[half..])) return false;
        if (!std.mem.eql(u8, buffer[0..got], buffer[half..][0..got])) return false;
        if (got < half) return true;
    }
}

pub const ficlone: u32 = 0x40049409;

/// Make `b` the same as `a`, without its attributes. A file shares its data on disk with
/// the original, and a folder stays empty.
pub fn copy(gpa: std.mem.Allocator, folder_a: linux.fd_t, a: [:0]const u8, folder_b: linux.fd_t, b: [:0]const u8) (Error || std.mem.Allocator.Error)!void {
    return copyEntry(gpa, folder_a, a, folder_b, b, try stat(folder_a, a), .allow_copy);
}

/// A snapshot must fail if clone support is missing. A merge may copy the bytes instead.
pub fn copyEntry(gpa: std.mem.Allocator, folder_a: linux.fd_t, a: [:0]const u8, folder_b: linux.fd_t, b: [:0]const u8, found: Stat, mode: enum { reflink, allow_copy }) (Error || std.mem.Allocator.Error)!void {
    switch (found.mode & linux.S.IFMT) {
        linux.S.IFDIR => return makeDir(folder_b, b),
        linux.S.IFLNK => {
            var target: [linux.PATH_MAX]u8 = undefined;
            const length = try check(linux.readlinkat(folder_a, a, &target, target.len - 1));
            target[length] = 0;
            _ = try check(linux.symlinkat(target[0..length :0], folder_b, b));
            return;
        },
        linux.S.IFREG => {},
        else => {
            _ = try check(linux.mknodat(folder_b, b, found.mode, found.device));
            return;
        },
    }
    const from = try openFile(folder_a, a);
    defer close(from);
    const flags: linux.O = .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true, .CLOEXEC = true };
    const to: linux.fd_t = @intCast(try check(linux.openat(folder_b, b, flags, 0o600)));
    defer close(to);
    _ = check(linux.ioctl(to, ficlone, @intCast(from))) catch |err| switch (err) {
        // btrfs shares no data between a file with checksums and one without (chattr +C)
        error.InvalidArgument, error.Unsupported, error.CrossDevice => return if (mode == .reflink) err else copyData(gpa, from, to),
        else => return err,
    };
}

fn copyData(gpa: std.mem.Allocator, from: linux.fd_t, to: linux.fd_t) (Error || std.mem.Allocator.Error)!void {
    const buffer = try gpa.alloc(u8, 256 * 1024);
    defer gpa.free(buffer);
    while (true) {
        const got = try readAll(from, buffer);
        try writeAll(to, buffer[0..got]);
        if (got < buffer.len) return;
    }
}

/// Give `b` the owner, permissions and extended attributes of `a`.
pub fn copyAttributes(gpa: std.mem.Allocator, folder_a: linux.fd_t, a: [:0]const u8, folder_b: linux.fd_t, b: [:0]const u8) (Error || std.mem.Allocator.Error)!void {
    return copyEntryAttributes(gpa, folder_a, a, folder_b, b, try stat(folder_a, a), false);
}

pub fn copyEntryAttributes(gpa: std.mem.Allocator, folder_a: linux.fd_t, a: [:0]const u8, folder_b: linux.fd_t, b: [:0]const u8, from: Stat, trusted: bool) (Error || std.mem.Allocator.Error)!void {
    _ = try check(linux.fchownat(folder_b, b, from.uid, from.gid, linux.AT.SYMLINK_NOFOLLOW));
    // A new owner clears some permissions, so they come second. A link has none.
    if (from.mode & linux.S.IFMT != linux.S.IFLNK) {
        _ = try check(linux.fchmodat2(folder_b, b, from.mode & 0o7777, linux.AT.SYMLINK_NOFOLLOW));
    }
    var scratch: std.heap.ArenaAllocator = .init(gpa);
    defer scratch.deinit();
    const arena = scratch.allocator();
    var path: ProcPath = .{};
    const target = try path.init(folder_b, b);
    const names = try listAttributes(arena, folder_a, a, trusted);
    for (try listAttributes(arena, folder_b, b, trusted)) |old| {
        for (names) |name| {
            if (std.mem.eql(u8, name, old)) break;
        } else _ = try check(linux.lremovexattr(target, old));
    }
    for (names) |name| {
        const value = try attributeOf(arena, folder_a, a, name) orelse continue;
        _ = try check(linux.lsetxattr(target, name, value.ptr, value.len, 0));
    }
}

/// Set the time of the last change to now.
pub fn touch(folder: linux.fd_t, name: [:0]const u8) Error!void {
    _ = try check(linux.utimensat(folder, name, null, linux.AT.SYMLINK_NOFOLLOW));
}

pub fn setTime(folder: linux.fd_t, name: [:0]const u8, time: linux.timespec) Error!void {
    _ = try check(linux.utimensat(folder, name, &.{ time, time }, linux.AT.SYMLINK_NOFOLLOW));
}

/// Move a file or folder to a name that nothing has.
pub fn move(from: linux.fd_t, old: [:0]const u8, to: linux.fd_t, new: [:0]const u8) Error!void {
    _ = try check(linux.renameat2(from, old, to, new, .{ .NOREPLACE = true }));
}

/// Move a file over another one.
pub fn replace(from: linux.fd_t, old: [:0]const u8, to: linux.fd_t, new: [:0]const u8) Error!void {
    _ = try check(linux.renameat(from, old, to, new));
}

pub fn writeAll(fd: linux.fd_t, bytes: []const u8) Error!void {
    var done: usize = 0;
    while (done < bytes.len) done += try check(linux.write(fd, bytes[done..].ptr, bytes.len - done));
}

/// Read until the buffer is full or the file ends.
pub fn readAll(fd: linux.fd_t, buffer: []u8) Error!usize {
    var filled: usize = 0;
    while (filled < buffer.len) {
        const count = try check(linux.read(fd, buffer[filled..].ptr, buffer.len - filled));
        if (count == 0) break;
        filled += count;
    }
    return filled;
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
                    try deleteFile(current, entry);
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

test copy {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const folder = tmp.dir.handle;
    // More than one buffer, for a disk that cannot share the data
    const text = try gpa.alloc(u8, 300 * 1024);
    defer gpa.free(text);
    for (text, 0..) |*byte, index| byte.* = @truncate(index / 7);
    try tmp.dir.writeFile(io, .{ .sub_path = "file", .data = text });
    _ = try check(linux.fchmodat(folder, "file", 0o4751));
    var path: ProcPath = .{};
    _ = try check(linux.lsetxattr(try path.init(folder, "file"), "user.note", "x", 1, 0));
    _ = try check(linux.symlinkat("file", folder, "link"));
    _ = try check(linux.mknodat(folder, "pipe", linux.S.IFIFO | 0o640, 0));
    try makeDir(folder, "folder");

    inline for (.{ "file", "link", "pipe", "folder" }) |name| {
        try copy(gpa, folder, name, folder, "copy of " ++ name);
        try copyAttributes(gpa, folder, name, folder, "copy of " ++ name);
        const old, const new = .{ try stat(folder, name), try stat(folder, "copy of " ++ name) };
        try std.testing.expectEqual(old.mode, new.mode);
        if (!old.is_dir) try std.testing.expectEqual(old.size, new.size);
    }
    const copied = try tmp.dir.readFileAlloc(io, "copy of file", gpa, .unlimited);
    defer gpa.free(copied);
    try std.testing.expectEqualStrings(text, copied);
    const new = try openFile(folder, "copy of file");
    defer close(new);
    var value: [8]u8 = undefined;
    try std.testing.expectEqualStrings("x", (try getAttribute(new, "user.note", &value)).?);
    // What only the copy has goes away
    try copyAttributes(gpa, folder, "folder", folder, "copy of file");
    try std.testing.expectEqual(null, try getAttribute(new, "user.note", &value));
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
