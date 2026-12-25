//! The change log of a view: a file per checkpoint in `log/VIEW`, named by its number.
//! The first line holds the facts of the checkpoint and each further line one change.
//! It is made after the checkpoint, from the two snapshots, and outlives them.

const std = @import("std");
const linux = std.os.linux;
const changes = @import("changes.zig");
const sys = @import("sys.zig");

const Allocator = std.mem.Allocator;

pub const Error = changes.Error;

/// The request that took a checkpoint
pub const Op = enum { checkpoint, branch, discard, rebase, merge };

pub const Counts = struct { added: usize = 0, changed: usize = 0, moved: usize = 0, deleted: usize = 0 };

pub const Header = struct {
    /// State that the changes start from. Null for the first one of a workspace.
    from: ?[]const u8 = null,
    /// Checkpoint of the parent that the view was made from, or took in with its last rebase
    base: ?[]const u8 = null,
    /// Number of the checkpoint of this view right after that rebase
    start: ?u64 = null,
    created_ms: u64,
    op: Op,
    /// Who did it, as the application names them
    by: []const u8,
    note: []const u8,
    /// The checkpoint that a rebase or merge took in
    with: ?[]const u8 = null,
    /// Null when the state before is not known
    files: ?Counts = null,
};

pub const Entry = struct { header: Header, changes: []const changes.Change };

/// What to read of an entry
pub const Part = enum { header, all };

/// The lists that a checkpoint can have
pub const List = enum {
    /// What changed since the state before it
    step,
    /// After a rebase, how the view differs from the parent's checkpoint it took in
    own,

    fn name(self: List, buffer: *Name, number: u64) [:0]const u8 {
        return switch (self) {
            .step => buffer.init("{d}", number),
            .own => buffer.init(".own-{d}", number),
        };
    }
};

pub fn count(found: []const changes.Change) Counts {
    var counts: Counts = .{};
    for (found) |change| switch (change.change) {
        inline else => |kind| @field(counts, @tagName(kind)) += 1,
    };
    return counts;
}

const Name = struct {
    buffer: [32]u8 = undefined,

    fn init(self: *Name, comptime format: []const u8, number: u64) [:0]const u8 {
        return std.fmt.bufPrintSentinel(&self.buffer, format, .{number}, 0) catch unreachable;
    }
};

/// Write an entry of a checkpoint. It appears complete or not at all.
pub fn write(gpa: Allocator, folder: linux.fd_t, list: List, number: u64, entry: Entry) Error!void {
    var text: std.Io.Writer.Allocating = .init(gpa);
    defer text.deinit();
    const options: std.json.Stringify.Options = .{ .emit_null_optional_fields = false };
    std.json.Stringify.value(entry.header, options, &text.writer) catch return error.OutOfMemory;
    for (entry.changes) |change| {
        text.writer.writeByte('\n') catch return error.OutOfMemory;
        std.json.Stringify.value(change, options, &text.writer) catch return error.OutOfMemory;
    }
    text.writer.writeByte('\n') catch return error.OutOfMemory;

    var temporary: Name = .{};
    var final: Name = .{};
    const name = temporary.init(".new-{d}", number);
    const flags: linux.O = .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true, .CLOEXEC = true };
    const fd: linux.fd_t = @intCast(try sys.check(linux.openat(folder, name, flags, 0o600)));
    defer sys.close(fd);
    try sys.writeAll(fd, text.written());
    try sys.replace(folder, name, folder, list.name(&final, number));
}

/// Read the facts, and the changes if asked. Null when there is no entry yet, or only a
/// part of one after a power loss.
pub fn read(arena: Allocator, folder: linux.fd_t, list: List, number: u64, part: Part) Error!?Entry {
    var name: Name = .{};
    const fd = sys.openFile(folder, list.name(&name, number)) catch |err|
        return if (err == error.NotFound) null else err;
    defer sys.close(fd);
    const size = (try sys.stat(fd, "")).size;
    // The facts fit in here: `note` and `by` are limited
    const text = try arena.alloc(u8, if (part == .header) @min(size, 16 * 1024) else size);
    var lines = std.mem.splitScalar(u8, text[0..try sys.readAll(fd, text)], '\n');
    const header = std.json.parseFromSliceLeaky(Header, arena, lines.first(), options_in) catch return null;
    if (part == .header) return .{ .header = header, .changes = &.{} };
    var found: std.ArrayList(changes.Change) = .empty;
    while (lines.next()) |line| {
        if (line.len == 0) break;
        const change = std.json.parseFromSliceLeaky(changes.Change, arena, line, options_in) catch |err|
            return if (err == error.OutOfMemory) error.OutOfMemory else null;
        try found.append(arena, change);
    }
    const counts = header.files orelse Counts{};
    if (found.items.len != counts.added + counts.changed + counts.moved + counts.deleted) return null;
    return .{ .header = header, .changes = found.items };
}

const options_in: std.json.ParseOptions = .{ .ignore_unknown_fields = true };

pub fn exists(folder: linux.fd_t, number: u64) Error!bool {
    var name: Name = .{};
    _ = sys.stat(folder, name.init("{d}", number)) catch |err| return if (err == error.NotFound) false else err;
    return true;
}

/// Wait until an entry is on disk, before a checkpoint it was made from is deleted.
pub fn keep(folder: linux.fd_t, list: List, number: u64) Error!void {
    var name: Name = .{};
    const fd = sys.openFile(folder, list.name(&name, number)) catch |err| return if (err == error.NotFound) {} else err;
    defer sys.close(fd);
    _ = try sys.check(linux.fsync(fd));
}

test "an entry comes back as it was" {
    var scratch: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer scratch.deinit();
    const arena = scratch.allocator();
    const root = try sys.openDir("/tmp");
    defer sys.close(root);
    const name = try std.fmt.allocPrintSentinel(arena, "agentfs-log-{d}", .{linux.getpid()}, 0);
    try sys.makeDir(root, name);
    defer sys.deleteFolder(root, name) catch {};
    const folder = try sys.openDirAt(root, name);
    defer sys.close(folder);

    const list = [_]changes.Change{
        .{ .path = "a \"b\"\n", .change = .added },
        // Not UTF-8
        .{ .path = "caf\xe9", .change = .moved, .was = "\xff/old", .content = true },
        .{ .path = "docs", .change = .deleted, .kind = .folder },
    };
    const header: Header = .{ .from = "main@1", .created_ms = 5, .op = .branch, .by = "agent 1", .note = "x\ny", .files = count(&list) };
    try write(arena, folder, .step, 7, .{ .header = header, .changes = &list });
    try std.testing.expectEqual(null, try read(arena, folder, .own, 7, .all));
    const back = (try read(arena, folder, .step, 7, .all)).?;
    try std.testing.expectEqualDeep(header, back.header);
    try std.testing.expectEqualDeep(@as([]const changes.Change, &list), back.changes);
    try std.testing.expectEqual(null, try read(arena, folder, .step, 8, .all));

    // What a power loss can leave
    const fd: linux.fd_t = @intCast(try sys.check(linux.openat(folder, "7", .{ .ACCMODE = .RDWR }, 0)));
    defer sys.close(fd);
    _ = try sys.check(linux.ftruncate(fd, @intCast((try sys.stat(fd, "")).size - 30)));
    try std.testing.expectEqual(null, try read(arena, folder, .step, 7, .all));
    _ = try sys.check(linux.ftruncate(fd, 0));
    try std.testing.expectEqual(null, try read(arena, folder, .step, 7, .header));
}
