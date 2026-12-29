//! A snapshot on XFS is a private tree of reflinked files. The caller must stop
//! writers until the walk finishes. Only a completed tree gets the requested name.

const std = @import("std");
const linux = std.os.linux;
const sys = @import("sys.zig");

const Allocator = std.mem.Allocator;
const Error = sys.Error || Allocator.Error;
const origin = "trusted.agentfs.origin";

/// Reject an XFS volume formatted without reflink before accepting work. The two
/// probe files have no directory entries and disappear even if the daemon dies.
pub fn requireReflink(folder: linux.fd_t) sys.Error!void {
    const flags: linux.O = .{ .ACCMODE = .RDWR, .TMPFILE = true, .DIRECTORY = true, .CLOEXEC = true };
    const source: linux.fd_t = @intCast(try sys.check(linux.openat(folder, ".", flags, 0o600)));
    defer sys.close(source);
    const dest: linux.fd_t = @intCast(try sys.check(linux.openat(folder, ".", flags, 0o600)));
    defer sys.close(dest);
    try sys.writeAll(source, "x");
    _ = try sys.check(linux.ioctl(dest, sys.ficlone, @intCast(source)));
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
    /// Checkpoint or writable view, with the identities needed for change tracking.
    retained,
    /// A scratch copy for a diff or rollback, never published as a checkpoint.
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
    try sys.makeDir(parent, temporary);
    errdefer sys.deleteFolder(parent, temporary) catch |err| std.log.err("cannot remove {s}: {t}", .{ temporary, err });

    const dest = try sys.openDirAt(parent, temporary);
    defer sys.close(dest);
    try cloneTree(source, dest, exclude, purpose);
    // A directory fsync alone does not cover descendants or the changes to the
    // live view made by a merge. Complete both before the checkpoint can appear.
    if (purpose != .temporary) _ = try sys.check(linux.syncfs(dest));
    try sys.rename(parent, temporary, name);
    if (purpose != .temporary) try sys.syncDir(parent);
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

test "a different filesystem is rejected before creating a staging folder" {
    const source = try sys.openDir("/proc");
    defer sys.close(source);
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try std.testing.expectError(error.Unsupported, snapshotAt(source, tmp.dir.handle, "copy", &.{}, .retained));
    var it = tmp.dir.iterate();
    try std.testing.expectEqual(null, try it.next(std.testing.io));
}
