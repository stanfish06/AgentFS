//! btrfs subvolumes and snapshots through ioctls on the parent directory.
//! The functions ending in At take the parent as an open folder and a name in it.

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

/// struct btrfs_ioctl_get_subvol_rootref_args
const RootrefArgs = extern struct {
    min_treeid: u64 = 0,
    rootref: [255]extern struct { treeid: u64, dirid: u64 } = undefined,
    num_items: u8 = 0,
    alignment: [7]u8 = @splat(0),
};

/// struct btrfs_ioctl_ino_lookup_args
const InoLookupArgs = extern struct {
    treeid: u64 = 0,
    objectid: u64,
    name: [4080]u8 = @splat(0),
};

/// The first fields of struct btrfs_ioctl_get_subvol_info_args
const SubvolInfoArgs = extern struct {
    treeid: u64 = 0,
    name: [256]u8 = @splat(0),
    parent_id: u64 = 0,
    dirid: u64 = 0,
    generation: u64 = 0,
    flags: u64 = 0,
    uuid: Uuid = undefined,
    parent_uuid: Uuid = undefined,
    rest: [22]u64 = undefined,
};
pub const Uuid = [16]u8;

/// struct btrfs_ioctl_send_args
const SendArgs = extern struct {
    send_fd: i64,
    clone_sources_count: u64,
    clone_sources: u64,
    parent_root: u64,
    flags: u64,
    version: u32 = 0,
    reserved: [28]u8 = @splat(0),
};
const send_no_file_data: u64 = 1;

/// struct btrfs_ioctl_ino_path_args
const InoPathArgs = extern struct {
    inum: u64,
    size: u64 = max_paths_size,
    reserved: [4]u64 = @splat(0),
    fspath: u64,
};

/// struct btrfs_data_container, with the most the kernel fills for a request of paths
const Paths = extern struct {
    bytes_left: u32 = 0,
    bytes_missing: u32 = 0,
    elem_cnt: u32 = 0,
    elem_missed: u32 = 0,
    /// Offsets of the paths, counted from the start of this array
    val: [(max_paths_size - 16) / 8]u64 = undefined,
};
const max_paths_size = 4096;

/// _IOC(direction, magic, nr, sizeof(T)) from asm-generic/ioctl.h
fn ioctlRequest(direction: enum(u32) { write = 1, read = 2, both = 3 }, nr: u8, comptime T: type) u32 {
    return (@backingInt(direction) << 30) | (@as(u32, @sizeOf(T)) << 16) | (magic << 8) | nr;
}

fn writeRequest(nr: u8, comptime T: type) u32 {
    return ioctlRequest(.write, nr, T);
}

const snap_destroy = writeRequest(15, VolArgs);
const snap_create_v2 = writeRequest(23, VolArgsV2);
const subvol_create_v2 = writeRequest(24, VolArgsV2);
const subvol_getflags = ioctlRequest(.read, 25, u64);
const subvol_setflags = writeRequest(26, u64);
const ino_lookup = ioctlRequest(.both, 18, InoLookupArgs);
const ino_paths = ioctlRequest(.both, 35, InoPathArgs);
const send = writeRequest(38, SendArgs);
const get_subvol_info = ioctlRequest(.read, 60, SubvolInfoArgs);
const get_subvol_rootref = ioctlRequest(.both, 61, RootrefArgs);

/// Inode number of the root folder of every subvolume
pub const root_inode = 256;
/// Inode number of the empty folder that a snapshot has in the place of a nested subvolume
pub const stub_inode = 2;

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
    try createSubvolumeAt(parent, target.name);
}

pub fn createSubvolumeAt(parent: linux.fd_t, name: []const u8) sys.Error!void {
    var args: VolArgsV2 = .{};
    try setName(&args.name, name);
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
    try snapshotAt(source_fd, parent, target.name, access);
}

/// The new snapshot appears in one step and is on disk when the call returns.
pub fn snapshotAt(source: linux.fd_t, parent: linux.fd_t, name: []const u8, access: Access) sys.Error!void {
    var args: VolArgsV2 = .{
        .fd = source,
        .flags = if (access == .read_only) readonly_flag else 0,
    };
    try setName(&args.name, name);
    try call(parent, snap_create_v2, &args);
}

/// Delete a subvolume. btrfs frees its space in the background.
/// Without root the volume needs the mount option user_subvol_rm_allowed.
pub fn deleteSubvolume(path: []const u8) sys.Error!void {
    var buffer: [linux.PATH_MAX]u8 = undefined;
    const target = try sys.Split.init(path, &buffer);
    const parent = try sys.openDir(target.parent);
    defer sys.close(parent);
    try deleteSubvolumeAt(parent, target.name);
}

pub fn deleteSubvolumeAt(parent: linux.fd_t, name: []const u8) sys.Error!void {
    var args: VolArgs = .{};
    try setName(&args.name, name);
    try call(parent, snap_destroy, &args);
}

/// ID of the subvolume that `fd` is in.
pub fn treeOf(fd: linux.fd_t) sys.Error!u64 {
    var args: InoLookupArgs = .{ .objectid = root_inode };
    try call(fd, ino_lookup, &args);
    return args.treeid;
}

/// The UUID of a subvolume, and that of the one it is a snapshot of. Zeros when it is none.
pub const Origin = struct { uuid: Uuid, source: Uuid };

pub fn originOf(subvolume: linux.fd_t) sys.Error!Origin {
    var info: SubvolInfoArgs = .{};
    try call(subvolume, get_subvol_info, &info);
    return .{ .uuid = info.uuid, .source = info.parent_uuid };
}

/// Write to `pipe` the steps that turn the subvolume with the ID `old` into `new`, without
/// the content of files. Both are read-only. The answer is only right when both are states
/// of the same subvolume: btrfs tells files apart by inode number. Needs root.
pub fn sendSteps(new: linux.fd_t, old: u64, pipe: linux.fd_t) sys.Error!void {
    const args: SendArgs = .{
        .send_fd = pipe,
        .clone_sources_count = 1,
        .clone_sources = @intFromPtr(&old),
        .parent_root = old,
        .flags = send_no_file_data,
    };
    try call(new, send, &args);
}

/// The paths of an inode in the subvolume of `fd`. Leaves out what does not fit in 4 KiB.
/// Needs root.
pub fn namesOf(arena: std.mem.Allocator, fd: linux.fd_t, inode: u64) (sys.Error || std.mem.Allocator.Error)![]const []const u8 {
    const paths = try arena.create(Paths);
    paths.* = .{};
    var args: InoPathArgs = .{ .inum = inode, .fspath = @intFromPtr(paths) };
    try call(fd, ino_paths, &args);
    const names = try arena.alloc([]const u8, paths.elem_cnt);
    const text: [*]const u8 = @ptrCast(&paths.val);
    for (names, paths.val[0..names.len]) |*name, offset| name.* = std.mem.span(@as([*:0]const u8, @ptrCast(text + offset)));
    return names;
}

/// Goes through the IDs of the subvolumes directly nested in one.
pub const Children = struct {
    subvolume: linux.fd_t,
    args: RootrefArgs = .{},
    position: usize = 0,
    more: bool = true,

    pub fn next(self: *Children) sys.Error!?u64 {
        while (self.position == self.args.num_items) {
            if (!self.more) return null;
            const rc = linux.ioctl(self.subvolume, get_subvol_rootref, @intFromPtr(&self.args));
            // EOVERFLOW: the buffer is full and min_treeid is set for the next call
            self.more = linux.errno(rc) == .OVERFLOW;
            if (!self.more) _ = try sys.check(rc);
            self.position = 0;
        }
        defer self.position += 1;
        return self.args.rootref[self.position].treeid;
    }
};

/// struct file_handle with the btrfs file ID (struct btrfs_fid without a parent)
const Handle = extern struct {
    handle_bytes: u32 = 20,
    handle_type: i32 = 0x4d,
    // Split in halves, because the kernel's struct has no padding before it
    inode: [2]u32,
    tree: [2]u32,
    generation: u32 = 0,
};

/// Open the root folder of a subvolume by its ID, wherever it is. Needs root.
pub fn openTree(volume: linux.fd_t, tree: u64) sys.Error!linux.fd_t {
    return openInode(volume, tree, root_inode);
}

fn openInode(volume: linux.fd_t, tree: u64, inode: u64) sys.Error!linux.fd_t {
    const handle: Handle = .{ .inode = @bitCast(inode), .tree = @bitCast(tree) };
    const flags: linux.O = .{ .DIRECTORY = true, .CLOEXEC = true };
    const rc = linux.syscall3(
        .open_by_handle_at,
        @as(usize, @bitCast(@as(isize, volume))),
        @intFromPtr(&handle),
        @as(u32, @bitCast(flags)),
    );
    return @intCast(try sys.check(rc));
}

/// Delete a subvolume that sits anywhere below another one. The kernel can also delete by
/// ID, but refuses when the whole path is longer than PATH_MAX.
fn deleteTree(volume: linux.fd_t, tree: u64) sys.Error!void {
    var info: SubvolInfoArgs = .{};
    {
        const fd = try openTree(volume, tree);
        defer sys.close(fd);
        try call(fd, get_subvol_info, &info);
    }
    const folder = try openInode(volume, info.parent_id, info.dirid);
    defer sys.close(folder);
    try deleteSubvolumeAt(folder, std.mem.span(@as([*:0]const u8, @ptrCast(&info.name))));
}

/// Delete a subvolume with everything nested in it. Goes by ID, because a program in a
/// sandbox can nest deeper than any path or stack reaches, and can make parts read-only.
pub fn deleteTreeAt(arena: std.mem.Allocator, parent: linux.fd_t, name: [:0]const u8) !void {
    if (deleteSubvolumeAt(parent, name)) |_| return else |err| {
        if (err != error.NotEmpty and err != error.ReadOnly) return err;
    }
    var pending: std.ArrayList(u64) = .empty;
    {
        const fd = try sys.openDirAt(parent, name);
        defer sys.close(fd);
        if ((try sys.stat(fd, "")).inode != root_inode) return error.InvalidArgument;
        try pending.append(arena, try treeOf(fd));
    }
    while (pending.getLastOrNull()) |tree| {
        const count = pending.items.len;
        {
            const fd = try openTree(parent, tree);
            defer sys.close(fd);
            var children: Children = .{ .subvolume = fd };
            while (try children.next()) |child| try pending.append(arena, child);
            // Its children can only be deleted while it is writable
            if (pending.items.len > count and try getAccess(fd) == .read_only) try setAccessOf(fd, .writable);
        }
        if (pending.items.len > count) continue;
        try deleteTree(parent, tree);
        _ = pending.pop();
    }
}

pub fn setAccess(path: [:0]const u8, access: Access) sys.Error!void {
    const fd = try sys.openDir(path);
    defer sys.close(fd);
    try setAccessOf(fd, access);
}

pub fn setAccessOf(subvolume: linux.fd_t, access: Access) sys.Error!void {
    var flags: u64 = if (access == .read_only) readonly_flag else 0;
    try call(subvolume, subvol_setflags, &flags);
}

pub fn getAccess(subvolume: linux.fd_t) sys.Error!Access {
    var flags: u64 = 0;
    try call(subvolume, subvol_getflags, &flags);
    return if (flags & readonly_flag != 0) .read_only else .writable;
}

test "layouts and request numbers match linux/btrfs.h" {
    const c = @import("kernel_headers");
    try std.testing.expectEqual(@sizeOf(c.struct_btrfs_ioctl_vol_args), @sizeOf(VolArgs));
    try std.testing.expectEqual(@sizeOf(c.struct_btrfs_ioctl_vol_args_v2), @sizeOf(VolArgsV2));
    try std.testing.expectEqual(@offsetOf(c.struct_btrfs_ioctl_vol_args_v2, "flags"), @offsetOf(VolArgsV2, "flags"));
    try std.testing.expectEqual(@as(u64, @intCast(c.BTRFS_SUBVOL_RDONLY)), readonly_flag);
    try std.testing.expectEqual(@sizeOf(c.struct_btrfs_ioctl_get_subvol_info_args), @sizeOf(SubvolInfoArgs));
    inline for (.{ "name", "parent_id", "dirid", "uuid", "parent_uuid" }) |field| {
        try std.testing.expectEqual(@offsetOf(c.struct_btrfs_ioctl_get_subvol_info_args, field), @offsetOf(SubvolInfoArgs, field));
    }
    try std.testing.expectEqual(28, @sizeOf(Handle));
    try std.testing.expectEqual(@sizeOf(c.struct_btrfs_ioctl_get_subvol_rootref_args), @sizeOf(RootrefArgs));
    try std.testing.expectEqual(@offsetOf(c.struct_btrfs_ioctl_get_subvol_rootref_args, "num_items"), @offsetOf(RootrefArgs, "num_items"));
    try std.testing.expectEqual(@sizeOf(c.struct_btrfs_ioctl_ino_lookup_args), @sizeOf(InoLookupArgs));
    try std.testing.expectEqual(@sizeOf(c.struct_btrfs_ioctl_send_args), @sizeOf(SendArgs));
    try std.testing.expectEqual(@offsetOf(c.struct_btrfs_ioctl_send_args, "flags"), @offsetOf(SendArgs, "flags"));
    try std.testing.expectEqual(@as(u64, @intCast(c.BTRFS_SEND_FLAG_NO_FILE_DATA)), send_no_file_data);
    try std.testing.expectEqual(@sizeOf(c.struct_btrfs_ioctl_ino_path_args), @sizeOf(InoPathArgs));
    try std.testing.expectEqual(@offsetOf(c.struct_btrfs_ioctl_ino_path_args, "fspath"), @offsetOf(InoPathArgs, "fspath"));
    try std.testing.expectEqual(@sizeOf(c.struct_btrfs_data_container), @offsetOf(Paths, "val"));
    // _IOW macros do not translate, so compare with values printed by a C program
    try std.testing.expectEqual(@as(u32, 0x5000940f), snap_destroy);
    try std.testing.expectEqual(@as(u32, 0x50009417), snap_create_v2);
    try std.testing.expectEqual(@as(u32, 0x50009418), subvol_create_v2);
    try std.testing.expectEqual(@as(u32, 0x4008941a), subvol_setflags);
    try std.testing.expectEqual(@as(u32, 0x80089419), subvol_getflags);
    try std.testing.expectEqual(@as(u32, 0xd0009412), ino_lookup);
    try std.testing.expectEqual(@as(u32, 0xc0389423), ino_paths);
    try std.testing.expectEqual(@as(u32, 0x40489426), send);
    try std.testing.expectEqual(@as(u32, 0xd000943d), get_subvol_rootref);
    try std.testing.expectEqual(@as(u32, 0x81f8943c), get_subvol_info);
}
