//! Puts the result of a merge into a view while its sandboxes stand still.
//!
//! `prepare` makes everything new in a folder of its own: when that fills the disk, nothing in
//! the view has changed yet. `write` takes out the files that move or go, and after that every
//! place is free for what belongs there. A file with new content is a new file, so a program
//! that has the old one open keeps it, as after `git pull`.

const std = @import("std");
const linux = std.os.linux;
const btrfs = @import("btrfs.zig");
const merging = @import("merge.zig");
const store = @import("store.zig");
const sys = @import("sys.zig");

const Allocator = std.mem.Allocator;
const Error = store.Error;
const Item = merging.Item;
const Merge = merging.Merge;
const Place = merging.Place;

/// Build folders that lost their place. They leave the view at once, because a subvolume
/// can move to another one, and are deleted when the sandboxes run again.
pub const Bin = struct {
    arena: Allocator,
    folder: linux.fd_t,
    /// Start of the names in `folder`
    name: []const u8,
    names: std.ArrayList([:0]const u8) = .empty,

    fn take(self: *Bin, holder: linux.fd_t, name: [:0]const u8) Error!void {
        for (0..1000) |number| {
            const new = try std.fmt.allocPrintSentinel(self.arena, "{s}-{d}", .{ self.name, number }, 0);
            try self.names.ensureUnusedCapacity(self.arena, 1);
            // Taken when a crash came before the bin was emptied
            sys.move(holder, name, self.folder, new) catch |err| if (err == error.AlreadyExists) continue else return err;
            return self.names.appendAssumeCapacity(new);
        }
        return error.AlreadyExists;
    }

    pub fn empty(self: *Bin) void {
        for (self.names.items) |name| btrfs.deleteTreeAt(self.arena, self.folder, name) catch |err| store.logLeftover(name, err);
        self.names.clearRetainingCapacity();
    }
};

pub const Writer = struct {
    arena: Allocator,
    merge: *Merge,
    /// The view, and which side of the merge its files are now
    view: linux.fd_t,
    side: merging.Side,
    build: []const [:0]const u8,
    bin: *Bin,

    /// A folder in the view for what is new, and for what has no place at the moment
    stage: Item = undefined,
    stage_name: ?[:0]const u8 = null,
    stage_folder: linux.fd_t = -1,
    staged: usize = 0,

    /// Make what the view does not have yet. After an error, `clear` leaves it as it was.
    pub fn prepare(self: *Writer) Error!void {
        const name = try self.makeStage();
        self.stage_name = name;
        self.stage = .{ .now = .{ .folder = self.merge.root, .name = name } };
        self.stage_folder = try sys.openDirAt(self.view, name);
        for (self.merge.items.items) |item| try self.make(item);
        try self.rehearse();
    }

    /// After an error, the view can be anything between the old and the new state.
    pub fn write(self: *Writer) Error!void {
        for (self.build) |path| try self.makeWay(path);
        for (self.merge.items.items) |item| try self.takeOut(item);
        for (self.merge.items.items) |item| try self.putIn(item);
        for (self.merge.items.items) |item| try self.change(item);
        try self.clear();
    }

    pub fn clear(self: *Writer) Error!void {
        if (self.stage_name) |name| try sys.deleteFolder(self.view, name);
        self.stage_name = null;
    }

    pub fn close(self: *Writer) void {
        if (self.stage_folder >= 0) sys.close(self.stage_folder);
        self.stage_folder = -1;
    }

    fn makeStage(self: *Writer) Error![:0]const u8 {
        next: for (0..1000) |number| {
            const name = try std.fmt.allocPrintSentinel(self.arena, ".agentfs-{d}", .{number}, 0);
            // Keep clear of a file that gets this name
            for (self.merge.items.items) |item| if (item.result) |place| {
                if (place.folder.real() == self.merge.root and std.mem.eql(u8, place.name, name)) continue :next;
            };
            sys.makeDir(self.view, name) catch |err| if (err == error.AlreadyExists) continue else return err;
            return name;
        }
        return error.AlreadyExists;
    }

    fn nextName(self: *Writer) Error![:0]const u8 {
        defer self.staged += 1;
        return std.fmt.allocPrintSentinel(self.arena, "{d}", .{self.staged}, 0);
    }

    /// Move something over a name in another folder. For no other step does btrfs want more
    /// free space, so on a full disk this fails, and not a step that changes the view.
    fn rehearse(self: *Writer) Error!void {
        const other, const name = .{ try self.nextName(), try self.nextName() };
        try sys.makeDir(self.stage_folder, other);
        try sys.makeDir(self.stage_folder, name);
        const folder = try sys.openDirAt(self.stage_folder, other);
        defer sys.close(folder);
        try sys.makeDir(folder, name);
        try sys.replace(self.stage_folder, name, folder, name);
    }

    // --- the steps ---

    /// Make a new file, or one with new content.
    fn make(self: *Writer, item: *Item) Error!void {
        item.now, item.fresh = .{ item.placeIn(self.side.state()), null };
        if (item == self.merge.root or item.same_as != null or item.result == null) return;
        const is_new = item.now == null;
        if (!is_new and !item.differsFrom(self.side).content) return;
        const name = try self.nextName();
        const content = try (if (item.kind == .folder) self.merge.openAttributes(item) else self.merge.openContent(item)) orelse return error.CorruptMetadata;
        defer content.close();
        const attributes = try self.merge.openAttributes(item) orelse return error.CorruptMetadata;
        defer attributes.close();
        const gpa = self.merge.gpa;
        try sys.copy(gpa, content.folder, content.name, self.stage_folder, name);
        try sys.copyAttributes(gpa, attributes.folder, attributes.name, self.stage_folder, name);
        if (item.part == .state) if (try self.merge.oldestTime(item)) |time| try sys.setTime(self.stage_folder, name, time);
        if (is_new) item.now = .{ .folder = &self.stage, .name = name } else item.fresh = name;
    }

    /// Throw out a build folder that would move, or is where something else belongs.
    fn makeWay(self: *Writer, path: [:0]const u8) Error!void {
        const kind = try store.buildFolderKind(self.view, path);
        if (kind == .none or kind == .stub) return;
        for (self.merge.items.items) |item| {
            if (item == self.merge.root or item.same_as != null) continue;
            if (item.isWhere(self.side)) continue;
            if (item.placeIn(self.side.state()) != null and holds(try self.merge.pathIn(item, self.side.state()), path)) break;
            if (item.result != null and holds(try self.merge.pathIn(item, .result), path)) break;
        } else return;
        const holder = try store.openHolder(self.view, path) orelse return;
        defer sys.close(holder);
        if (kind == .subvolume) return self.bin.take(holder, store.nameOf(path));
        try sys.move(holder, store.nameOf(path), self.stage_folder, try self.nextName());
    }

    /// Whether `path` is `folder` or something in it.
    fn holds(folder: []const u8, path: []const u8) bool {
        return std.mem.startsWith(u8, path, folder) and (path.len == folder.len or path[folder.len] == '/');
    }

    fn takeOut(self: *Writer, item: *Item) Error!void {
        if (item.same_as != null) return;
        const before = item.placeIn(self.side.state()) orelse return;
        if (item.result != null) {
            if (item.isWhere(self.side)) return;
        } else {
            // It goes together with its folder
            const folder = before.folder.real();
            if (folder != self.merge.root and folder.result == null) return;
        }
        try self.move(item, .{ .folder = &self.stage, .name = try self.nextName() });
    }

    fn putIn(self: *Writer, item: *Item) Error!void {
        const place = item.result orelse return;
        if (item.same_as != null or item.now.?.eql(place)) return;
        try self.move(item, place);
        if (item.placeIn(self.side.state()) == null or item.fresh != null) return;
        // Build tools compare times. With its old time, a file that takes the place of
        // another one would count as built already.
        const path = try self.merge.pathIn(item, .result);
        const at = try Merge.openIn(self.arena, self.view, try self.merge.pathIn(item, .now));
        defer at.close();
        if (item.kind != .folder) return sys.touch(at.folder, at.name);
        if (try self.wasUsed(path)) try touchAll(self.merge.gpa, at.folder, at.name);
    }

    fn move(self: *Writer, item: *Item, place: Place) Error!void {
        const from = try Merge.openIn(self.arena, self.view, try self.merge.pathIn(item, .now));
        defer from.close();
        item.now = place;
        const to = try Merge.openIn(self.arena, self.view, try self.merge.pathIn(item, .now));
        defer to.close();
        try sys.move(from.folder, from.name, to.folder, to.name);
    }

    /// Whether the view had something at this path before.
    fn wasUsed(self: *Writer, path: [:0]const u8) Error!bool {
        const files = (if (self.side == .own) self.merge.files.own else self.merge.files.their) orelse return true;
        const at = Merge.openIn(self.arena, files, path) catch |err| switch (err) {
            error.NotFound, error.NotDirectory, error.SymbolicLink => return false,
            else => return err,
        };
        defer at.close();
        _ = sys.stat(at.folder, at.name) catch |err| return if (err == error.NotFound) false else err;
        return true;
    }

    fn change(self: *Writer, item: *Item) Error!void {
        if (item != self.merge.root and (item.now == null or item.result == null or item.same_as != null)) return;
        if (item.fresh == null and (item != self.merge.root and item.placeIn(self.side.state()) == null)) return;
        if (item.fresh == null and !item.differsFrom(self.side).attributes) return;
        const at = try Merge.openIn(self.arena, self.view, try self.merge.pathIn(item, .now));
        defer at.close();
        if (item.fresh) |name| return sys.replace(self.stage_folder, name, at.folder, at.name);
        const attributes = try self.merge.open(item, item.attributes.state()) orelse return error.CorruptMetadata;
        defer attributes.close();
        try sys.copyAttributes(self.merge.gpa, attributes.folder, attributes.name, at.folder, at.name);
    }
};

/// Set the time of every file in a folder to now.
fn touchAll(gpa: Allocator, parent: linux.fd_t, name: [:0]const u8) Error!void {
    var scratch: std.heap.ArenaAllocator = .init(gpa);
    defer scratch.deinit();
    const arena = scratch.allocator();
    const top = try sys.openDirAt(parent, name);
    defer sys.close(top);
    var pending: std.ArrayList([:0]const u8) = .empty;
    try pending.append(arena, ".");
    while (pending.pop()) |path| {
        const folder = try sys.openBeneath(top, path);
        defer sys.close(folder);
        for (try sys.list(arena, folder)) |entry| {
            const found = try sys.stat(folder, entry.name);
            if (!found.is_dir) {
                try sys.touch(folder, entry.name);
            } else if (found.inode != btrfs.root_inode or try sys.filesystem(top) == .xfs) {
                try pending.append(arena, try std.fmt.allocPrintSentinel(arena, "{s}/{s}", .{ path, entry.name }, 0));
            }
        }
    }
}

// --- tests ---

const Files = []const [2][]const u8;

fn makeFiles(folder: std.Io.Dir, files: Files) !void {
    for (files) |file| {
        const path, const text = file;
        if (std.fs.path.dirname(path)) |parent| try folder.createDirPath(std.testing.io, parent);
        try folder.writeFile(std.testing.io, .{ .sub_path = path, .data = text });
    }
}

fn expectFiles(folder: std.Io.Dir, files: Files) !void {
    const gpa = std.testing.allocator;
    var walker = try folder.walk(gpa);
    defer walker.deinit();
    var found: usize = 0;
    while (try walker.next(std.testing.io)) |entry| {
        if (entry.kind == .directory) continue;
        found += 1;
        const text = for (files) |file| {
            if (std.mem.eql(u8, file[0], entry.path)) break file[1];
        } else return error.TestUnexpectedResult;
        const written = try folder.readFileAlloc(std.testing.io, entry.path, gpa, .unlimited);
        defer gpa.free(written);
        try std.testing.expectEqualStrings(text, written);
    }
    try std.testing.expectEqual(files.len, found);
}

test Writer {
    const changes = @import("changes.zig");
    const io = std.testing.io;
    var scratch: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer scratch.deinit();
    const arena = scratch.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const old: Files = &.{ .{ "a", "one" }, .{ "b", "two" }, .{ "docs/x", "x" }, .{ "docs/y", "y" }, .{ "gone", "" }, .{ "keep", "mine" }, .{ "own", "mine" } };
    const their: Files = &.{ .{ "a", "two" }, .{ "b", "one" }, .{ "new/papers/x", "x" }, .{ "new/papers/y", "Y" }, .{ "new/z", "z" }, .{ "keep", "" } };
    const view = try tmp.dir.createDirPathOpen(io, "view", .{ .open_options = .{ .iterate = true } });
    defer view.close(io);
    try makeFiles(view, old);
    const parent = try tmp.dir.createDirPathOpen(io, "parent", .{});
    defer parent.close(io);
    try makeFiles(parent, their);
    const own_changes: changes.Delta = try .parse(arena, &.{
        .{ .path = "keep", .change = .changed, .content = true },
        .{ .path = "own", .change = .added },
    });
    const their_changes: changes.Delta = try .parse(arena, &.{
        .{ .path = "a", .change = .moved, .was = "b" },
        .{ .path = "b", .change = .moved, .was = "a" },
        .{ .path = "gone", .change = .deleted },
        .{ .path = "new", .change = .added, .kind = .folder },
        .{ .path = "new/papers", .change = .moved, .was = "docs", .kind = .folder },
        .{ .path = "new/papers/y", .change = .changed, .was = "docs/y", .content = true },
        .{ .path = "new/z", .change = .added },
    });
    const files: merging.Files = .{ .own = view.handle, .their = parent.handle };
    var merge: Merge = try .init(arena, std.testing.allocator, &own_changes, &their_changes, files);
    try merge.combine();
    var bin: Bin = .{ .arena = arena, .folder = tmp.dir.handle, .name = "old" };
    const open_file = try view.openFile(io, "docs/y", .{});
    defer open_file.close(io);

    var writer: Writer = .{ .arena = arena, .merge = &merge, .view = view.handle, .side = .own, .build = &.{}, .bin = &bin };
    defer writer.close();
    // Until `write`, everything can be taken back
    try writer.prepare();
    try writer.clear();
    try expectFiles(view, old);
    writer.close();
    try writer.prepare();
    try writer.write();
    try expectFiles(view, &.{ .{ "a", "two" }, .{ "b", "one" }, .{ "new/papers/x", "x" }, .{ "new/papers/y", "Y" }, .{ "new/z", "z" }, .{ "keep", "mine" }, .{ "own", "mine" } });
    var text: [1]u8 = undefined;
    _ = try open_file.readPositionalAll(io, &text, 0);
    try std.testing.expectEqualStrings("y", &text);
}
