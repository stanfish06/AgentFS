//! Overlay and bind mounts. Overlays use fsopen/fsconfig, so each lower layer is
//! its own call and no option string can exceed the 4 KiB limit of mount(2).

const std = @import("std");
const linux = std.os.linux;
const sys = @import("sys.zig");

pub const Overlay = struct {
    /// Read-only layers, top one first
    lowers: []const [:0]const u8,
    /// Writable layer and its work folder; null mounts the view read-only
    upper: ?Upper = null,
    /// Keep overlay metadata in user.* attributes, needed without real root
    userxattr: bool = false,

    pub const Upper = struct { dir: [:0]const u8, work: [:0]const u8 };
};

fn setString(fs: linux.fd_t, key: [:0]const u8, value: [:0]const u8) sys.Error!void {
    _ = try sys.check(linux.fsconfig(fs, .SET_STRING, key, value, 0));
}

/// Mount an overlay at `target`.
pub fn overlay(options: Overlay, target: [:0]const u8) sys.Error!void {
    const fs: linux.fd_t = @intCast(try sys.check(linux.fsopen("overlay", .{ .CLOEXEC = true })));
    defer sys.close(fs);

    if (options.userxattr) _ = try sys.check(linux.fsconfig(fs, .SET_FLAG, "userxattr", null, 0));
    for (options.lowers) |lower| try setString(fs, "lowerdir+", lower);
    if (options.upper) |upper| {
        try setString(fs, "upperdir", upper.dir);
        try setString(fs, "workdir", upper.work);
    }
    _ = try sys.check(linux.fsconfig(fs, .CREATE, null, null, 0));

    const attributes: linux.MOUNT_ATTR = @bitCast(@as(u32, 0));
    const mounted: linux.fd_t = @intCast(try sys.check(linux.fsmount(fs, .{ .CLOEXEC = true }, attributes)));
    defer sys.close(mounted);

    var flags: linux.MOVE_MOUNT = @bitCast(@as(u32, 0));
    flags.F_EMPTY_PATH = true;
    _ = try sys.check(linux.move_mount(mounted, "", linux.AT.FDCWD, target, flags));
}

/// Show `source`, with the mounts below it, at `target` as well.
pub fn bind(source: [:0]const u8, target: [:0]const u8) sys.Error!void {
    _ = try sys.check(linux.mount(source, target, null, linux.MS.BIND | linux.MS.REC, 0));
}

pub fn unmount(target: [:0]const u8) sys.Error!void {
    _ = try sys.check(linux.umount2(target, linux.UMOUNT_NOFOLLOW));
}

test "mounting without layers is refused" {
    // Unprivileged callers fail at fsopen, root fails when the overlay is created
    if (overlay(.{ .lowers = &.{} }, "/nonexistent")) |_| return error.TestUnexpectedResult else |_| {}
}
