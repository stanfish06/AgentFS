//! What two states become together that both started from the same one.
//!
//! A file has three parts: its place, its content and its attributes. Each part that only
//! one side changed is taken from that side. Then everything has to fit together: a folder
//! with something in it exists, no name is used twice and no folder is inside itself.
//! Where the two sides cannot both have their way, `own` keeps its part and the file is
//! reported as a clash.

const std = @import("std");
const linux = std.os.linux;
const changes = @import("changes.zig");
const sys = @import("sys.zig");

const Allocator = std.mem.Allocator;

pub const Error = changes.Error;

pub const Side = enum {
    own,
    their,

    pub fn state(self: Side) State {
        return if (self == .own) .own else .their;
    }
};

pub const Reason = enum {
    /// Both changed the content
    content,
    /// Both changed owner, permissions or extended attributes
    attributes,
    /// Both moved it, to different places
    moved,
    /// One side deleted it and the other changed or moved it
    deleted_by_own,
    deleted_by_their,
    /// Another file has the name it would get
    name_taken,
    /// Each side moved one folder into the other
    circle,
};

pub const Place = struct {
    folder: *Item,
    name: []const u8,

    pub fn eql(a: Place, b: Place) bool {
        return a.folder.real() == b.folder.real() and std.mem.eql(u8, a.name, b.name);
    }
};

const Parts = struct { content: bool = false, attributes: bool = false };

/// A file or folder that one of the sides changed, or a folder on the way to one.
pub const Item = struct {
    kind: changes.Kind = .folder,
    /// Place in each state. Null when it does not exist there, and for the top folder.
    base: ?Place = null,
    own: ?Place = null,
    their: ?Place = null,
    result: ?Place = null,
    /// Place in a view that is being brought to the result
    now: ?Place = null,
    own_changed: Parts = .{},
    their_changed: Parts = .{},
    /// Where the result takes the parts from
    content: Side = .own,
    attributes: Side = .own,
    clash: std.EnumSet(Reason) = .empty,

    /// What the folder held in the first state, and what it holds in the result
    base_names: Names = .empty,
    names: Names = .empty,
    /// New in `their` and left out of the result
    left_out: bool = false,
    /// Both sides made this folder or file, and the other item stands for it
    same_as: ?*Item = null,
    /// Name of the file with its new content, until that takes its place
    fresh: ?[:0]const u8 = null,
    walked: usize = 0,

    const Names = std.StringHashMapUnmanaged(*Item);

    pub fn real(self: *Item) *Item {
        var item = self;
        while (item.same_as) |other| item = other;
        return item;
    }

    pub fn placeIn(self: *const Item, state: State) ?Place {
        return switch (state) {
            inline else => |tag| @field(self, @tagName(tag)),
        };
    }

    fn isMovedBy(self: *const Item, side: Side) bool {
        return !self.placeIn(side.state()).?.eql(self.base.?);
    }

    /// Whether the result has another content or other attributes than one side. The parts
    /// that both sides changed count as different, also when they hold the same.
    pub fn differsFrom(self: *const Item, side: Side) Parts {
        return .{
            .content = self.kind != .folder and self.content != side and (self.own_changed.content or self.their_changed.content),
            .attributes = self.attributes != side and (self.own_changed.attributes or self.their_changed.attributes),
        };
    }
};

pub const State = enum { base, own, their, result, now };

/// The files of each state. Null when it is only known from the log.
pub const Files = struct { base: ?linux.fd_t = null, own: ?linux.fd_t = null, their: ?linux.fd_t = null };

pub const Merge = struct {
    arena: Allocator,
    gpa: Allocator,
    files: Files,
    root: *Item,
    items: std.ArrayList(*Item) = .empty,
    /// Items that still have to get their place in the result
    waiting: std.ArrayList(*Item) = .empty,
    walks: usize = 0,
    /// The result needs a folder that one side deleted
    revived: bool = false,

    pub fn init(arena: Allocator, gpa: Allocator, own: *const changes.Delta, their: *const changes.Delta, files: Files) Error!Merge {
        const root = try arena.create(Item);
        root.* = .{};
        var self: Merge = .{ .arena = arena, .gpa = gpa, .files = files, .root = root };
        try self.items.append(arena, root);
        try self.collect(own, .own);
        try self.collect(their, .their);
        for (self.items.items) |item| try self.decide(item);
        try self.waiting.appendSlice(arena, self.items.items);
        while (true) {
            while (self.waiting.pop()) |item| try self.put(item);
            if (!try self.breakCircle()) break;
        }
        return self;
    }

    // --- the three states ---

    fn collect(self: *Merge, delta: *const changes.Delta, side: Side) Error!void {
        var items: std.AutoHashMapUnmanaged(*const changes.Node, *Item) = .empty;
        try items.put(self.arena, delta.root, self.root);
        noteChanges(self.root, delta.root, side);
        for (delta.nodes.items) |node| {
            const item = if (node.old) |place| try self.at(items.get(place.folder).?, place.name) else try self.add();
            if (node.kind) |kind| item.kind = kind;
            noteChanges(item, node, side);
            try items.put(self.arena, node, item);
        }
        for (delta.nodes.items) |node| {
            const item = items.get(node).?;
            const place: ?Place = if (node.new) |new| .{ .folder = items.get(new.folder).?, .name = new.name } else null;
            if (side == .own) item.own = place else item.their = place;
        }
    }

    fn noteChanges(item: *Item, node: *const changes.Node, side: Side) void {
        const parts: Parts = .{ .content = node.content, .attributes = node.attributes };
        if (side == .own) item.own_changed = parts else item.their_changed = parts;
    }

    fn add(self: *Merge) Error!*Item {
        const item = try self.arena.create(Item);
        item.* = .{};
        try self.items.append(self.arena, item);
        return item;
    }

    /// What had this name in the first state. Until a side says otherwise it is still there.
    fn at(self: *Merge, folder: *Item, name: []const u8) Error!*Item {
        const entry = try folder.base_names.getOrPut(self.arena, name);
        if (!entry.found_existing) {
            const item = try self.add();
            const place: Place = .{ .folder = folder, .name = name };
            item.base, item.own, item.their = .{ place, place, place };
            entry.value_ptr.* = item;
        }
        return entry.value_ptr.*;
    }

    // --- one file ---

    fn decide(self: *Merge, item: *Item) Error!void {
        if (item == self.root) return self.decideParts(item);
        if (item.base == null) {
            const side: Side = if (item.own != null) .own else .their;
            item.result = item.own orelse item.their;
            item.content, item.attributes = .{ side, side };
            return;
        }
        if (item.own == null or item.their == null) {
            item.result = null;
            if (item.own != null and try self.isNeeded(item, .own, item.own_changed)) {
                item.clash.insert(.deleted_by_their);
                item.result = item.own;
            } else if (item.their != null and try self.isNeeded(item, .their, item.their_changed)) {
                item.clash.insert(.deleted_by_own);
            }
            return;
        }
        item.result = item.own;
        if (item.isMovedBy(.their)) {
            if (!item.isMovedBy(.own)) item.result = item.their else if (!item.own.?.eql(item.their.?)) item.clash.insert(.moved);
        }
        try self.decideParts(item);
    }

    fn decideParts(self: *Merge, item: *Item) Error!void {
        if (item.their_changed.content and item.kind != .folder) {
            if (!item.own_changed.content or try self.isSame(item, .base, .own, sys.sameContent)) {
                item.content = .their;
            } else if (!try self.isSame(item, .own, .their, sys.sameContent) and !try self.isSame(item, .base, .their, sys.sameContent)) {
                item.clash.insert(.content);
            }
        }
        if (item.their_changed.attributes) {
            if (!item.own_changed.attributes or try self.isSame(item, .base, .own, sys.sameAttributes)) {
                item.attributes = .their;
            } else if (!try self.isSame(item, .own, .their, sys.sameAttributes) and !try self.isSame(item, .base, .their, sys.sameAttributes)) {
                item.clash.insert(.attributes);
            }
        }
    }

    /// Whether one side did something to a file that the other side deleted.
    fn isNeeded(self: *Merge, item: *Item, comptime side: Side, changed: Parts) Error!bool {
        if (item.isMovedBy(side)) return true;
        return changed.content and !try self.isSame(item, .base, if (side == .own) .own else .their, sys.sameContent);
    }

    /// The lists also name a file that was written again as it was, so look before a clash.
    fn isSame(self: *Merge, item: *Item, a: State, b: State, compare: @TypeOf(sys.sameContent)) Error!bool {
        const one = try self.open(item, a) orelse return false;
        defer one.close();
        const two = try self.open(item, b) orelse return false;
        defer two.close();
        return compare(self.gpa, one.folder, one.name, two.folder, two.name);
    }

    pub const Opened = struct {
        folder: linux.fd_t,
        name: [:0]const u8,

        pub fn close(self: Opened) void {
            sys.close(self.folder);
        }
    };

    /// Open the folder that holds an item. Null when the state has no such file.
    pub fn open(self: *Merge, item: *Item, state: State) Error!?Opened {
        const files = switch (state) {
            .base => self.files.base,
            .own => self.files.own,
            .their => self.files.their,
            .result, .now => unreachable,
        } orelse return null;
        if (item != self.root and item.placeIn(state) == null) return null;
        return try openIn(self.arena, files, try self.pathIn(item, state));
    }

    pub fn openIn(arena: Allocator, files: linux.fd_t, path: [:0]const u8) Error!Opened {
        const slash = std.mem.findScalarLast(u8, path, '/') orelse
            return .{ .folder = try sys.openBeneath(files, "."), .name = path };
        return .{
            .folder = try sys.openBeneath(files, try arena.dupeSentinel(u8, path[0..slash], 0)),
            .name = path[slash + 1 ..],
        };
    }

    // --- all together ---

    fn put(self: *Merge, item: *Item) Error!void {
        const place = item.result orelse return;
        const folder = place.folder.real();
        if (folder.left_out) return self.refuse(item, .name_taken);
        if (folder != self.root and folder.result == null) {
            // Deleted by one side, but the other put something into it
            const side: Side = if (folder.own != null) .own else .their;
            folder.result = if (side == .own) folder.own else folder.their;
            folder.content, folder.attributes = .{ side, side };
            self.revived = true;
            try self.waiting.append(self.arena, folder);
        }
        const entry = try folder.names.getOrPut(self.arena, place.name);
        if (!entry.found_existing) {
            entry.value_ptr.* = item;
            return;
        }
        const other = entry.value_ptr.*;
        if (other == item) return;
        const holder, const late = if (isOwnPlace(item)) .{ item, other } else .{ other, item };
        entry.value_ptr.* = holder;
        if (holder.base == null and late.base == null and holder.kind == late.kind) {
            try self.unite(holder, late);
        } else {
            try self.refuse(late, .name_taken);
        }
    }

    fn isOwnPlace(item: *const Item) bool {
        return if (item.own) |own| own.eql(item.result.?) else false;
    }

    /// Both sides made a file or folder of this name.
    fn unite(self: *Merge, item: *Item, late: *Item) Error!void {
        late.same_as = item;
        late.result = null;
        item.their = late.their;
        item.own_changed, item.their_changed = .{ .{ .content = true, .attributes = true }, .{ .content = true, .attributes = true } };
        try self.decideParts(item);
        try self.releaseNames(late);
    }

    /// Leave an item where `own` has it, or leave it out when `own` does not have it.
    fn refuse(self: *Merge, item: *Item, reason: Reason) Error!void {
        const place = item.result.?;
        const names = &place.folder.real().names;
        if (names.get(place.name) == item) _ = names.remove(place.name);
        item.result = item.own;
        if (item.own != null) {
            item.clash.insert(reason);
            try self.waiting.append(self.arena, item);
            return;
        }
        // What is in a new folder is reported with the folder
        if (!place.folder.real().left_out) item.clash.insert(reason);
        item.left_out = true;
        try self.releaseNames(item);
    }

    /// What was placed in this folder needs another place.
    fn releaseNames(self: *Merge, folder: *Item) Error!void {
        var names = folder.names.valueIterator();
        while (names.next()) |item| try self.waiting.append(self.arena, item.*);
        folder.names = .empty;
    }

    /// Look for a folder that ended up inside itself and undo what `their` did to it.
    fn breakCircle(self: *Merge) Error!bool {
        const before = self.walks;
        for (self.items.items) |start| {
            if (start.result == null) continue;
            self.walks += 1;
            var item = start;
            while (item != self.root and item.walked <= before) : (item = item.result.?.folder.real()) item.walked = self.walks;
            if (item == self.root or item.walked != self.walks) continue;
            // Back at a folder of this walk. Each side alone has no circle, so `their` moved
            // at least one of these folders that `own` has as well.
            const first = item;
            var moved: std.ArrayList(*Item) = .empty;
            while (true) {
                if (item.own != null and !isOwnPlace(item)) try moved.append(self.arena, item);
                item = item.result.?.folder.real();
                if (item == first) break;
            }
            for (moved.items) |each| try self.refuse(each, .circle);
            return true;
        }
        return false;
    }

    // --- what came out ---

    /// Make the state of one side the result, whatever the other one did.
    pub fn takeAll(self: *Merge, side: Side) void {
        for (self.items.items) |item| {
            item.result = item.placeIn(side.state());
            item.content, item.attributes = .{ side, side };
        }
    }

    /// What turns one side into the result, sorted by path.
    pub fn changesFrom(self: *const Merge, side: Side) Error![]const changes.Change {
        var found: std.ArrayList(changes.Change) = .empty;
        for (self.items.items) |item| {
            if (item.same_as != null) continue;
            const before = item.placeIn(side.state());
            const parts = item.differsFrom(side);
            var change: changes.Change = .{ .path = undefined, .change = .changed, .kind = item.kind };
            if (before != null and item.result != null) {
                if (!before.?.eql(item.result.?)) change.change = .moved;
            } else if (item != self.root) {
                if (before == null and item.result == null) continue;
                change.change = if (before == null) .added else .deleted;
            }
            change.path = try self.pathIn(item, if (change.change == .deleted) side.state() else .result);
            if (change.change == .changed or change.change == .moved) {
                change.content, change.attributes = .{ parts.content, parts.attributes };
                if (change.change == .changed and !parts.content and !parts.attributes) continue;
                const was = try self.pathIn(item, side.state());
                if (!std.mem.eql(u8, was, change.path)) change.was = was;
            }
            try found.append(self.arena, change);
        }
        std.mem.sort(changes.Change, found.items, {}, struct {
            fn before(_: void, a: changes.Change, b: changes.Change) bool {
                return std.mem.lessThan(u8, a.path, b.path);
            }
        }.before);
        return found.items;
    }

    pub fn pathIn(self: *const Merge, item: *const Item, state: State) Error![:0]const u8 {
        var length: usize = 0;
        var place = item.placeIn(state);
        if (place == null) return ".";
        while (place) |here| : (place = here.folder.real().placeIn(state)) length += here.name.len + 1;
        const path = try self.arena.allocSentinel(u8, length - 1, 0);
        var end = path.len;
        place = item.placeIn(state);
        while (place) |here| : (place = here.folder.real().placeIn(state)) {
            end -= here.name.len;
            @memcpy(path[end..][0..here.name.len], here.name);
            if (end == 0) break;
            end -= 1;
            path[end] = '/';
        }
        return path;
    }

    /// The files on which the sides do not agree, by path.
    pub fn clashes(self: *const Merge) Error![]const Clash {
        var found: std.ArrayList(Clash) = .empty;
        for (self.items.items) |item| {
            if (item.clash.eql(.empty)) continue;
            var reasons: std.ArrayList(Reason) = .empty;
            var each = item.clash.iterator();
            while (each.next()) |reason| try reasons.append(self.arena, reason);
            try found.append(self.arena, .{
                .reasons = reasons.items,
                .kind = item.kind,
                .base = if (item.base != null or item == self.root) try self.pathIn(item, .base) else null,
                .own = if (item.own != null or item == self.root) try self.pathIn(item, .own) else null,
                .their = if (item.their != null or item == self.root) try self.pathIn(item, .their) else null,
            });
        }
        std.mem.sort(Clash, found.items, {}, struct {
            fn before(_: void, a: Clash, b: Clash) bool {
                return std.mem.lessThan(u8, a.path(), b.path());
            }
        }.before);
        return found.items;
    }
};

pub const Clash = struct {
    reasons: []const Reason,
    kind: changes.Kind,
    /// Path in each of the three states. Null where it does not exist.
    base: ?[]const u8,
    own: ?[]const u8,
    their: ?[]const u8,

    fn path(self: Clash) []const u8 {
        return self.own orelse self.their orelse self.base.?;
    }
};

// --- tests ---

const Change = changes.Change;

const Expected = struct { clash: []const Clash = &.{}, revived: bool = false };

/// Without files, everything that both sides changed counts as different.
fn expectMerge(own: []const Change, their: []const Change, result: []const [2][]const u8, expected: Expected) !void {
    var scratch: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer scratch.deinit();
    const arena = scratch.allocator();
    var ours: changes.Delta = try .parse(arena, own);
    var theirs: changes.Delta = try .parse(arena, their);
    var merge: Merge = try .init(arena, std.testing.allocator, &ours, &theirs, .{});
    try std.testing.expectEqualDeep(expected.clash, try merge.clashes());
    try std.testing.expectEqual(expected.revived, merge.revived);
    for (result) |pair| {
        const from, const to = pair;
        const item = for (merge.items.items) |item| {
            const before = try merge.pathIn(item, if (item.base != null) .base else if (item.own != null) .own else .their);
            if (item.same_as == null and std.mem.eql(u8, before, from)) break item;
        } else return error.TestUnexpectedResult;
        try std.testing.expectEqualStrings(to, if (item.result != null) try merge.pathIn(item, .result) else "gone");
    }

    // From the base to the result, the way over each side has to lead to the same paths
    try ours.then(&try .parse(arena, try merge.changesFrom(.own)));
    try theirs.then(&try .parse(arena, try merge.changesFrom(.their)));
    var over: [2]std.ArrayList([2][]const u8) = @splat(.empty);
    for ([_]changes.Delta{ ours, theirs }, &over) |delta, *paths| for (try delta.list()) |change| {
        if (change.change != .changed) try paths.append(arena, .{ change.was orelse @tagName(change.change), change.path });
    };
    try std.testing.expectEqualDeep(over[0].items, over[1].items);
    merge.takeAll(.their);
    try std.testing.expectEqual(0, (try merge.changesFrom(.their)).len);
}

test "each part comes from the side that changed it" {
    try expectMerge(
        &.{ .{ .path = "src/b", .change = .moved, .was = "src/a" }, .{ .path = "new", .change = .added } },
        &.{ .{ .path = ".", .change = .changed, .kind = .folder, .attributes = true }, .{ .path = "source", .change = .moved, .was = "src", .kind = .folder }, .{ .path = "source/a", .change = .changed, .was = "src/a", .content = true }, .{ .path = "old", .change = .deleted } },
        &.{ .{ "src", "source" }, .{ "src/a", "source/b" }, .{ "new", "new" }, .{ "old", "gone" } },
        .{},
    );
}

test "what both sides touch is a clash" {
    try expectMerge(
        &.{ .{ .path = "a", .change = .changed, .content = true }, .{ .path = "b", .change = .deleted }, .{ .path = "c1", .change = .moved, .was = "c" }, .{ .path = "d", .change = .changed, .content = true } },
        &.{ .{ .path = "a", .change = .changed, .content = true }, .{ .path = "b", .change = .changed, .content = true }, .{ .path = "c2", .change = .moved, .was = "c" }, .{ .path = "d", .change = .deleted } },
        &.{ .{ "a", "a" }, .{ "b", "gone" }, .{ "c", "c1" }, .{ "d", "d" } },
        .{ .clash = &.{
            .{ .reasons = &.{.content}, .kind = .file, .base = "a", .own = "a", .their = "a" },
            .{ .reasons = &.{.deleted_by_own}, .kind = .file, .base = "b", .own = null, .their = "b" },
            .{ .reasons = &.{.moved}, .kind = .file, .base = "c", .own = "c1", .their = "c2" },
            .{ .reasons = &.{.deleted_by_their}, .kind = .file, .base = "d", .own = "d", .their = null },
        } },
    );
}

test "a deleted folder stays when the other side put something into it" {
    const deleted: []const Change = &.{ .{ .path = "docs", .change = .deleted, .kind = .folder }, .{ .path = "docs/a", .change = .deleted } };
    const added: []const Change = &.{.{ .path = "docs/b", .change = .added }};
    const result: []const [2][]const u8 = &.{ .{ "docs", "docs" }, .{ "docs/a", "gone" }, .{ "docs/b", "docs/b" } };
    try expectMerge(deleted, added, result, .{ .revived = true });
    try expectMerge(added, deleted, result, .{ .revived = true });
}

test "both sides make the same folder" {
    const folder: Change = .{ .path = "docs", .change = .added, .kind = .folder };
    try expectMerge(
        &.{ folder, .{ .path = "docs/a", .change = .added } },
        &.{ folder, .{ .path = "docs/b", .change = .added }, .{ .path = "docs/c", .change = .moved, .was = "c" } },
        &.{ .{ "docs/a", "docs/a" }, .{ "docs/b", "docs/b" }, .{ "c", "docs/c" } },
        // Their attributes cannot be compared here
        .{ .clash = &.{.{ .reasons = &.{.attributes}, .kind = .folder, .base = null, .own = "docs", .their = "docs" }} },
    );
}

test "a name can only be used once" {
    // The new folder is left out with what is new in it. What was moved into it stays.
    try expectMerge(
        &.{.{ .path = "docs", .change = .added }},
        &.{ .{ .path = "docs", .change = .added, .kind = .folder }, .{ .path = "docs/a", .change = .added }, .{ .path = "docs/b", .change = .moved, .was = "b" } },
        &.{ .{ "docs", "docs" }, .{ "docs/a", "gone" }, .{ "b", "b" } },
        .{ .clash = &.{
            .{ .reasons = &.{.name_taken}, .kind = .file, .base = "b", .own = "b", .their = "docs/b" },
            .{ .reasons = &.{.name_taken}, .kind = .folder, .base = null, .own = null, .their = "docs" },
        } },
    );
}

test "folders moved into each other" {
    try expectMerge(
        &.{.{ .path = "b/a", .change = .moved, .was = "a", .kind = .folder }},
        &.{ .{ .path = "a/new", .change = .added, .kind = .folder }, .{ .path = "a/new/b", .change = .moved, .was = "b", .kind = .folder } },
        &.{ .{ "a", "b/a" }, .{ "b", "b" }, .{ "a/new", "b/a/new" } },
        .{ .clash = &.{.{ .reasons = &.{.circle}, .kind = .folder, .base = "b", .own = "b", .their = "a/new/b" }} },
    );
}
