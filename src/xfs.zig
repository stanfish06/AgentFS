//! A snapshot on XFS is a private tree of reflinked files. The caller must stop
//! writers until the walk finishes. Only a completed tree gets the requested name.

const std = @import("std");
const linux = std.os.linux;
const sys = @import("sys.zig");

const Allocator = std.mem.Allocator;
const Error = sys.Error || Allocator.Error;
const origin = "trusted.agentfs.origin";

/// Read the format flags without allocating any blocks. Even a completely
/// full store must reopen so that the caller can forget a checkpoint.
pub fn requireReflink(folder: linux.fd_t) sys.Error!void {
    // xfs/xfs_fs.h defines XFS_IOC_FSGEOMETRY_V4, with the u32 flags field
    // at byte 92 of xfs_fsop_geom_v4. The XFS UAPI ships with xfsprogs.
    var geometry: [112]u8 align(8) = undefined;
    const get_geometry = linux.IOCTL.IOR('X', 124, @TypeOf(geometry));
    const reflink = 1 << 20; // XFS_FSOP_GEOM_FLAGS_REFLINK
    _ = try sys.check(linux.ioctl(folder, get_geometry, @intFromPtr(&geometry)));
    if (std.mem.bytesToValue(u32, geometry[92..96]) & reflink == 0) return error.Unsupported;
}

const keep_size = 0x01;
const punch_hole = 0x02;

/// Even a same-directory rename can fail on full XFS. Set aside a single MiB
/// per store beyond EOF in its empty lock file for retiring a checkpoint.
pub fn reserve(lock: linux.fd_t, action: enum { hold, release }) sys.Error!void {
    const file = try sys.stat(lock, "");
    if (file.mode & linux.S.IFMT != linux.S.IFREG or file.links != 1 or file.size != 0) return error.InvalidArgument;
    const flags: u32 = if (action == .hold) keep_size else keep_size | punch_hole;
    _ = try sys.check(linux.fallocate(lock, flags, 0, 1024 * 1024));
}

const get_flags = linux.IOCTL.IOR('f', 1, c_long);
const set_flags = linux.IOCTL.IOW('f', 2, c_long);
const immutable: u32 = 0x10;
const append_only: u32 = 0x20;

fn clearDeletionFlags(fd: linux.fd_t) sys.Error!void {
    var flags: u32 = undefined;
    _ = try sys.check(linux.ioctl(fd, get_flags, @intFromPtr(&flags)));
    if (flags & (immutable | append_only) == 0) return;
    flags &= ~(immutable | append_only);
    _ = try sys.check(linux.ioctl(fd, set_flags, @intFromPtr(&flags)));
}

/// Only a retired view or build folder may lose immutable flags. All links
/// to a file must be inside this tree, so nothing outside it is changed.
pub fn deleteRetired(arena: Allocator, parent: linux.fd_t, name: [:0]const u8) Error!void {
    std.debug.assert(std.mem.startsWith(u8, name, ".old-"));
    if (sys.deleteFolder(parent, name)) |_| return else |err| if (err != error.NotPermitted) return err;

    const root = try sys.openBeneath(parent, name);
    defer sys.close(root);
    const mount = (try sys.stat(root, "")).mount_id;
    var links: std.AutoHashMapUnmanaged(u64, u32) = .empty;
    var pending: std.ArrayList([:0]const u8) = .empty;
    try pending.append(arena, ".");
    while (pending.pop()) |path| {
        const folder = try sys.openBeneath(root, path);
        defer sys.close(folder);
        try clearDeletionFlags(folder);
        for (try sys.list(arena, folder)) |entry| {
            const info = try sys.stat(folder, entry.name);
            if (info.mount_id != mount) return error.CrossDevice;
            if (info.is_dir) {
                try pending.append(arena, try relative(arena, path, entry.name));
                continue;
            }
            if (info.mode & linux.S.IFMT != linux.S.IFREG) continue;
            if (info.links > 1) {
                const count = try links.getOrPutValue(arena, info.inode, 0);
                count.value_ptr.* += 1;
                if (count.value_ptr.* != info.links) continue;
            }
            const file = try sys.openFile(folder, entry.name);
            defer sys.close(file);
            const found = try sys.stat(file, "");
            if (found.inode != info.inode or found.mount_id != mount or found.links != info.links) return error.Busy;
            try clearDeletionFlags(file);
        }
    }
    try sys.deleteFolder(parent, name);
}

/// A clone has a fresh inode. Keep the original opaque file identifier in a
/// trusted attribute across snapshots, branches and restores. Never open by handle.
pub const Identity = struct {
    const capacity = 128;
    buffer: [@sizeOf(linux.file_handle) + capacity]u8 align(@alignOf(linux.file_handle)) = @splat(0),

    pub fn read(self: *Identity, folder: linux.fd_t, name: [:0]const u8) sys.Error!?[]const u8 {
        var path: sys.ProcPath = .{};
        const result = linux.lgetxattr(try path.init(folder, name), origin, &self.buffer, self.buffer.len);
        if (linux.errno(result) == .NODATA) return null;
        const size = try sys.check(result);
        if (size <= @sizeOf(linux.file_handle)) return error.InvalidArgument;
        return self.buffer[0..size];
    }

    fn remember(folder: linux.fd_t, target: linux.fd_t, name: [:0]const u8) sys.Error!void {
        var id: Identity = .{};
        if (try id.read(target, name) != null) return;
        const handle: *linux.file_handle = @ptrCast(&id.buffer);
        handle.* = .{ .handle_bytes = capacity, .handle_type = 0, .f_handle = .{} };
        var mount: i32 = undefined;
        _ = try sys.check(linux.name_to_handle_at(folder, name, handle, &mount, linux.AT.HANDLE_FID));
        var path: sys.ProcPath = .{};
        const size = @sizeOf(linux.file_handle) + handle.handle_bytes;
        _ = try sys.check(linux.lsetxattr(try path.init(target, name), origin, &id.buffer, size, 0));
    }
};

/// The benchmark also clones ordinary XFS directories such as an overlay upper.
pub fn snapshot(source: [:0]const u8, dest: [:0]const u8, exclude: []const [:0]const u8) Error!void {
    var buffer: [linux.PATH_MAX]u8 = undefined;
    const target = try sys.Split.init(dest, &buffer);
    const folder = try sys.openDir(source);
    defer sys.close(folder);
    const parent = try sys.openDir(target.parent);
    defer sys.close(parent);
    const name = try std.heap.smp_allocator.dupeSentinel(u8, target.name, 0);
    defer std.heap.smp_allocator.free(name);
    try snapshotAt(folder, parent, name, exclude, .benchmark);
}

pub const Purpose = enum {
    /// Checkpoint. The caller serializes the final directory fsync through Store.sync.
    retained,
    /// A scratch copy or a writable view that will be synced at publication.
    temporary,
    /// Measure the underlying reflink operation without AgentFS book-keeping.
    benchmark,
};

pub fn snapshotAt(source: linux.fd_t, parent: linux.fd_t, name: [:0]const u8, exclude: []const [:0]const u8, purpose: Purpose) Error!void {
    if (try sys.filesystem(source) != .xfs or try sys.filesystem(parent) != .xfs) return error.Unsupported;
    var nonce: u64 = undefined;
    if (try sys.check(linux.getrandom(std.mem.asBytes(&nonce), @sizeOf(u64), 0)) != @sizeOf(u64)) return error.Unexpected;
    var buffer: [48]u8 = undefined;
    const temporary = std.fmt.bufPrintSentinel(&buffer, ".copy-{x}", .{nonce}, 0) catch unreachable;
    for (0..2) |attempt| {
        try sys.makeDir(parent, temporary);
        errdefer sys.deleteFolder(parent, temporary) catch |err| std.log.err("cannot remove {s}: {t}", .{ temporary, err });
        const dest = try sys.openDirAt(parent, temporary);
        defer sys.close(dest);
        cloneTree(source, dest, exclude, purpose) catch |err| {
            // A short-lived Git lock can disappear between readdir and the
            // metadata copy. Restart the entire walk once, never skip a path.
            if (err != error.NotFound or attempt != 0) return err;
            try sys.deleteFolder(parent, temporary);
            continue;
        };
        // A directory fsync alone does not cover descendants or the changes to the
        // live view made by a merge. Complete both before the checkpoint can appear.
        if (purpose != .temporary) _ = try sys.check(linux.syncfs(dest));
        try sys.rename(parent, temporary, name);
        break;
    }
    if (purpose == .benchmark) try sys.syncDir(parent);
}

fn relative(arena: Allocator, folder: [:0]const u8, name: [:0]const u8) Allocator.Error![:0]const u8 {
    if (std.mem.eql(u8, folder, ".")) return arena.dupeSentinel(u8, name, 0);
    return std.fmt.allocPrintSentinel(arena, "{s}/{s}", .{ folder, name }, 0);
}

/// Walk iteratively so a sandbox cannot exhaust the daemon thread's stack.
fn cloneTree(source: linux.fd_t, dest: linux.fd_t, exclude: []const [:0]const u8, purpose: Purpose) Error!void {
    var life: std.heap.ArenaAllocator = .init(std.heap.smp_allocator);
    defer life.deinit();
    const arena = life.allocator();
    var listings: std.heap.ArenaAllocator = .init(std.heap.smp_allocator);
    defer listings.deinit();
    var scratch: std.heap.ArenaAllocator = .init(std.heap.smp_allocator);
    defer scratch.deinit();
    const mount = (try sys.stat(source, "")).mount_id;
    const staging_inode = (try sys.stat(dest, "")).inode;
    var links: std.AutoHashMapUnmanaged(u64, [:0]const u8) = .empty;
    var pending: std.ArrayList([:0]const u8) = .empty;
    try pending.append(arena, ".");
    while (pending.pop()) |path| {
        const from = try sys.openBeneath(source, path);
        defer sys.close(from);
        const to = try sys.openBeneath(dest, path);
        defer sys.close(to);
        _ = listings.reset(.{ .retain_with_limit = 1024 * 1024 });
        next: for (try sys.list(listings.allocator(), from)) |entry| {
            const info = try sys.stat(from, entry.name);
            if (info.mount_id != mount) return error.CrossDevice;
            if (info.is_dir) {
                // Reject cloning a directory into itself.
                if (info.inode == staging_inode) return error.InvalidArgument;
                const child = try relative(arena, path, entry.name);
                for (exclude) |skip| if (std.mem.eql(u8, child, skip)) continue :next;
                try sys.makeDir(to, entry.name);
                try pending.append(arena, child);
                continue;
            }
            if (info.links > 1) {
                const first = try links.getOrPut(arena, info.inode);
                if (first.found_existing) {
                    _ = try sys.check(linux.linkat(dest, first.value_ptr.*, to, entry.name, 0));
                    continue;
                }
                first.value_ptr.* = try relative(arena, path, entry.name);
            }
            try sys.copyEntry(scratch.allocator(), from, entry.name, to, entry.name, info, .reflink);
            try finishEntry(&scratch, from, to, entry.name, info, purpose);
        }
        // Creating entries changes the folder's mtime.
        try finishEntry(&scratch, from, to, ".", try sys.stat(from, ""), purpose);
    }
}

fn finishEntry(scratch: *std.heap.ArenaAllocator, from: linux.fd_t, to: linux.fd_t, name: [:0]const u8, info: sys.Stat, purpose: Purpose) Error!void {
    defer _ = scratch.reset(.{ .retain_with_limit = 1024 * 1024 });
    try sys.copyEntryAttributes(scratch.allocator(), from, name, to, name, info, true);
    if (purpose != .benchmark) try Identity.remember(from, to, name);
    try sys.setTime(to, name, info.time);
}

test "Linux file identifiers have the expected prefix" {
    try std.testing.expectEqual(8, @sizeOf(linux.file_handle));
    try std.testing.expectEqual(8, @offsetOf(linux.file_handle, "f_handle"));
}

test "XFS reserve and retirement flags match the Linux ABI" {
    const c = @import("kernel_headers");
    try std.testing.expectEqual(@as(u32, c.FALLOC_FL_KEEP_SIZE), keep_size);
    try std.testing.expectEqual(@as(u32, c.FALLOC_FL_PUNCH_HOLE), punch_hole);
    try std.testing.expectEqual(@as(u32, c.FS_IOC_GETFLAGS), get_flags);
    try std.testing.expectEqual(@as(u32, c.FS_IOC_SETFLAGS), set_flags);
    try std.testing.expectEqual(@as(u32, c.FS_IMMUTABLE_FL), immutable);
    try std.testing.expectEqual(@as(u32, c.FS_APPEND_FL), append_only);
}

test "a different filesystem is rejected before creating a staging folder" {
    const source = try sys.openDir("/proc");
    defer sys.close(source);
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try std.testing.expectError(error.Unsupported, snapshotAt(source, tmp.dir.handle, "copy", &.{}, .retained));
    var it = tmp.dir.iterate();
    try std.testing.expectEqual(null, try it.next(std.testing.io));
}
