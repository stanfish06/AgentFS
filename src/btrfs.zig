//! btrfs subvolumes and snapshots through ioctls on the parent directory.

const std = @import("std");
const linux = std.os.linux;
const sys = @import("sys.zig");

const magic = 0x94;
const readonly_flag: u64 = 1 << 1;

/// struct btrfs_ioctl_vol_args
const VolArgs = extern struct {
    fd: i64 = 0,
    name: [4088]u8 = @splat(0),
};

/// struct btrfs_ioctl_vol_args_v2
const VolArgsV2 = extern struct {
    fd: i64 = 0,
    transid: u64 = 0,
    flags: u64 = 0,
    unused: [4]u64 = @splat(0),
    name: [4040]u8 = @splat(0),
};

/// _IOW(magic, nr, T) from asm-generic/ioctl.h
fn writeRequest(nr: u8, comptime T: type) u32 {
    return (1 << 30) | (@as(u32, @sizeOf(T)) << 16) | (magic << 8) | nr;
}

const snap_destroy = writeRequest(15, VolArgs);
const snap_create_v2 = writeRequest(23, VolArgsV2);
const subvol_create_v2 = writeRequest(24, VolArgsV2);
const subvol_setflags = writeRequest(26, u64);

fn setName(buffer: []u8, name: []const u8) sys.Error!void {
    // The kernel accepts names up to BTRFS_SUBVOL_NAME_MAX; NAME_MAX is the real limit
    if (name.len > linux.NAME_MAX) return error.NameTooLong;
    @memcpy(buffer[0..name.len], name);
}

fn call(fd: linux.fd_t, request: u32, args: anytype) sys.Error!void {
    _ = try sys.check(linux.ioctl(fd, request, @intFromPtr(args)));
}

/// Create an empty subvolume at `path`.
pub fn createSubvolume(path: []const u8) sys.Error!void {
    var buffer: [linux.PATH_MAX]u8 = undefined;
    const target = try sys.Split.init(path, &buffer);
    const parent = try sys.openDir(target.parent);
    defer sys.close(parent);
    var args: VolArgsV2 = .{};
    try setName(&args.name, target.name);
    try call(parent, subvol_create_v2, &args);
}

pub const Access = enum { writable, read_only };

/// Snapshot the subvolume at `source` to the new path `dest`.
/// The kernel flushes written data of `source` first. Nested subvolumes are left out.
pub fn snapshot(source: [:0]const u8, dest: []const u8, access: Access) sys.Error!void {
    var buffer: [linux.PATH_MAX]u8 = undefined;
    const target = try sys.Split.init(dest, &buffer);
    const source_fd = try sys.openDir(source);
    defer sys.close(source_fd);
    const parent = try sys.openDir(target.parent);
    defer sys.close(parent);
    var args: VolArgsV2 = .{
        .fd = source_fd,
        .flags = if (access == .read_only) readonly_flag else 0,
    };
    try setName(&args.name, target.name);
    try call(parent, snap_create_v2, &args);
}

/// Delete a subvolume. btrfs frees its space in the background.
/// Without root the volume needs the mount option user_subvol_rm_allowed.
pub fn deleteSubvolume(path: []const u8) sys.Error!void {
    var buffer: [linux.PATH_MAX]u8 = undefined;
    const target = try sys.Split.init(path, &buffer);
    const parent = try sys.openDir(target.parent);
    defer sys.close(parent);
    var args: VolArgs = .{};
    try setName(&args.name, target.name);
    try call(parent, snap_destroy, &args);
}

pub fn setAccess(path: [:0]const u8, access: Access) sys.Error!void {
    const fd = try sys.openDir(path);
    defer sys.close(fd);
    var flags: u64 = if (access == .read_only) readonly_flag else 0;
    try call(fd, subvol_setflags, &flags);
}

test "layouts and request numbers match linux/btrfs.h" {
    const c = @import("kernel_headers");
    try std.testing.expectEqual(@sizeOf(c.struct_btrfs_ioctl_vol_args), @sizeOf(VolArgs));
    try std.testing.expectEqual(@sizeOf(c.struct_btrfs_ioctl_vol_args_v2), @sizeOf(VolArgsV2));
    try std.testing.expectEqual(@offsetOf(c.struct_btrfs_ioctl_vol_args_v2, "flags"), @offsetOf(VolArgsV2, "flags"));
    try std.testing.expectEqual(@as(u64, @intCast(c.BTRFS_SUBVOL_RDONLY)), readonly_flag);
    // _IOW macros do not translate, so compare with values printed by a C program
    try std.testing.expectEqual(@as(u32, 0x5000940f), snap_destroy);
    try std.testing.expectEqual(@as(u32, 0x50009417), snap_create_v2);
    try std.testing.expectEqual(@as(u32, 0x50009418), subvol_create_v2);
    try std.testing.expectEqual(@as(u32, 0x4008941a), subvol_setflags);
}
