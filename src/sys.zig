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
