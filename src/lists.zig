//! Finds out which items of a list are the same in three versions (D13). Items have no keys, so
//! this gives them names, and `keys.zig` merges a list like a map.

const std = @import("std");
const ordering = @import("order.zig");
const tree = @import("tree.zig");
const Allocator = std.mem.Allocator;
const Entry = tree.Entry;
const Hash = tree.Hash;
const Side = ordering.Side;
const Three = ordering.Three;

pub const Names = struct {
    base: []const []const u8,
    own: []const []const u8,
    their: []const []const u8,
    /// The key that they are from, such as `id` for `id=7`
    key: ?[]const u8 = null,
};

pub const Version = struct { document: *const tree.Document, items: []const Entry };

/// Keys that tell the items of a list apart, when each item has one and no two have the same
pub const identities = [_][]const u8{ "id", "uuid", "key", "name" };

pub const Result = union(enum) {
    names: Names,
    /// Why the lists do not fit together
    clash: []const u8,
    renumbered: Renumbered,
};

/// An item has another id in one side, and the other side did something with one of the two.
pub const Renumbered = struct {
    side: Side,
    old: []const u8,
    new: []const u8,
    touched: []const u8,
    what: []const u8,

    pub fn describe(self: Renumbered, arena: Allocator, labels: [3][]const u8) Allocator.Error![]const u8 {
        const side, const other = if (self.side == .own) .{ labels[1], labels[2] } else .{ labels[2], labels[1] };
        return std.fmt.allocPrint(arena, "{s} became {s} in {s}, and {s} {s} {s}", .{ self.old, self.new, side, other, self.what, self.touched });
    }
};

/// Name the items by the first one of `keys` that tells them apart, or else by what is in them.
pub fn nameItems(arena: Allocator, keys: []const []const u8, versions: Three(Version)) Allocator.Error!Result {
    for (keys) |key| {
        const names: Names = .{
            .base = try namesBy(arena, key, versions.base) orelse continue,
            .own = try namesBy(arena, key, versions.own) orelse continue,
            .their = try namesBy(arena, key, versions.their) orelse continue,
            .key = key,
        };
        return if (try findRenumbered(arena, key, names, versions)) |item| .{ .renumbered = item } else .{ .names = names };
    }
    return byContent(arena, versions.base.items, versions.own.items, versions.their.items);
}

/// Find an item that has another number in one side, when the other side changed something under
/// one of these numbers. A side that puts an item in can number all of them again. Such an item
/// has the same other values as before.
fn findRenumbered(arena: Allocator, key: []const u8, names: Names, versions: Three(Version)) Allocator.Error!?Renumbered {
    const ids: Three([]const []const u8) = .{ .base = names.base, .own = names.own, .their = names.their };
    var sums: Three(std.StringHashMapUnmanaged(Hash)) = .{ .base = .empty, .own = .empty, .their = .empty };
    inline for (.{ "base", "own", "their" }) |side| {
        const version = @field(versions, side);
        for (@field(ids, side), version.items) |id, *item| try @field(sums, side).put(arena, id, version.document.sumOf(item));
    }
    const old_places = try placesOfRests(arena, key, versions.base.items);
    for ([_][2]Side{ .{ .own, .their }, .{ .their, .own } }) |sides| {
        const side, const other = sides;
        const new_places = try placesOfRests(arena, key, versions.get(side).items);
        for (old_places.keys(), old_places.values()) |rest, old| {
            const from, const to = .{ old orelse continue, (new_places.get(rest) orelse continue) orelse continue };
            const both = [_][]const u8{ ids.base[from], ids.get(side)[to] };
            const was_used = sums.get(side).contains(both[0]) or sums.base.contains(both[1]);
            if (!was_used or !isOtherNumber(both[0], both[1])) continue;
            if (sums.get(other).get(both[1]) == sums.get(side).get(both[1])) continue;
            for (both) |id| {
                const before, const after = .{ sums.base.get(id), sums.get(other).get(id) };
                if (before == after) continue;
                return .{ .side = side, .old = both[0], .new = both[1], .touched = id, .what = if (before == null) "added" else if (after == null) "deleted" else "changed" };
            }
        }
    }
    return null;
}

/// Where each item is, by its values without the key. Null when two have the same.
fn placesOfRests(arena: Allocator, key: []const u8, items: []const Entry) Allocator.Error!std.AutoArrayHashMapUnmanaged(Hash, ?usize) {
    var places: std.AutoArrayHashMapUnmanaged(Hash, ?usize) = .empty;
    for (items, 0..) |item, index| {
        var sum: tree.Sum = .{ .kind = .map };
        for (item.value.entries) |entry| if (!std.mem.eql(u8, entry.name, key)) sum.add(entry.name, entry.value.value);
        // One with nothing but an id can be any
        if (sum.count == 0) continue;
        const known = try places.getOrPut(arena, sum.end());
        known.value_ptr.* = if (known.found_existing) null else index;
    }
    return places;
}

/// Whether two ids differ only in their digits, such as `task-9` and `task-10`.
fn isOtherNumber(a: []const u8, b: []const u8) bool {
    if (std.mem.eql(u8, a, b)) return false;
    var rest = b;
    for (a) |letter| if (!std.ascii.isDigit(letter)) {
        rest = std.mem.trimStart(u8, rest, "0123456789");
        if (rest.len == 0 or rest[0] != letter) return false;
        rest = rest[1..];
    };
    return std.mem.trimStart(u8, rest, "0123456789").len == 0;
}

fn namesBy(arena: Allocator, key: []const u8, version: Version) Allocator.Error!?[]const []const u8 {
    var known: std.StringArrayHashMapUnmanaged(void) = .empty;
    for (version.items) |item| {
        const value = for (item.value.entries) |entry| {
            if (std.mem.eql(u8, entry.name, key)) break entry.value;
        } else return null;
        if (item.value.kind != .map or value.kind != .scalar or value.start == value.end) return null;
        // A side can have put it in quotes
        const text = std.mem.trim(u8, version.document.text[value.start..value.end], " \n\"'");
        const name = try std.fmt.allocPrint(arena, "{s}={s}", .{ key, text });
        if ((try known.getOrPut(arena, name)).found_existing) return null;
    }
    return known.keys();
}

/// Take items with the same value as the same item, and items that changed in their place.
fn byContent(arena: Allocator, base: []const Entry, own: []const Entry, their: []const Entry) Allocator.Error!Result {
    const of_own: Matches = try .init(arena, base, own);
    const of_their: Matches = try .init(arena, base, their);
    const is_common = try arena.alloc(bool, base.len);
    for (is_common, of_own.is_anchor, of_their.is_anchor) |*common, a, b| common.* = a and b;
    const own_places = try of_own.findPlaces(arena, is_common);
    const their_places = try of_their.findPlaces(arena, is_common);

    // What one side added and the other one put in the place of an old item is new in both
    const own_new = try findNew(arena, base, own, of_own, own_places);
    for (their, their_places, 0..) |item, place, index| {
        if (!of_their.isNew(base, their, index)) continue;
        const same = own_new.get(.{ .place = place, .value = item.value.value }) orelse continue;
        for (same.items) |other| {
            if (of_own.in_base[other] == of_their.in_base[index]) continue;
            of_own.part(other);
            of_their.part(index);
        }
    }

    const base_names = try numbered(arena, "", base.len);
    const own_names = try numbered(arena, "own ", own.len);
    const their_names = try numbered(arena, "their ", their.len);
    for ([_][][]const u8{ own_names, their_names }, [_]Matches{ of_own, of_their }) |all, matches| {
        for (all, matches.in_base) |*name, known| if (known) |index| {
            name.* = base_names[index];
        };
    }
    // The same item at the same place is there once
    for (their_names, their, their_places, of_their.in_base) |*name, item, place, known| if (known == null) {
        const same = own_new.getPtr(.{ .place = place, .value = item.value.value }) orelse continue;
        while (same.items.len > 0) {
            const other = same.orderedRemove(0);
            if (of_own.in_base[other] != null) continue;
            name.* = own_names[other];
            break;
        }
    };

    // What both deleted, both have to replace by the same
    var own_new_here = newFrom(own_names, of_own, 0);
    var their_new_here = newFrom(their_names, of_their, 0);
    var is_checked = false;
    for (of_own.in_other, of_their.in_other) |a, b| {
        if (a) |index| own_new_here = newFrom(own_names, of_own, index + 1);
        if (b) |index| their_new_here = newFrom(their_names, of_their, index + 1);
        defer is_checked = a == null and b == null;
        if (a != null or b != null or is_checked) continue;
        const is_same = own_new_here.len == their_new_here.len and for (own_new_here, their_new_here) |x, y| {
            if (!std.mem.eql(u8, x, y)) break false;
        } else true;
        if (!is_same) return .{ .clash = "both sides replaced the same items" };
    }
    const names: Names = .{ .base = base_names, .own = own_names, .their = their_names };
    if (try hasTwins(arena, base, own, their, of_own, of_their, names)) return .{ .clash = "both sides added the same item at different places" };
    return .{ .names = names };
}

const At = struct { place: usize, value: Hash };

/// The items of a version that the start does not have, by place and value
fn findNew(arena: Allocator, base: []const Entry, items: []const Entry, matches: Matches, places: []const usize) Allocator.Error!std.AutoHashMapUnmanaged(At, std.ArrayList(usize)) {
    var found: std.AutoHashMapUnmanaged(At, std.ArrayList(usize)) = .empty;
    for (items, places, 0..) |item, place, index| {
        if (!matches.isNew(base, items, index)) continue;
        const same = try found.getOrPutValue(arena, .{ .place = place, .value = item.value.value }, .empty);
        try same.value_ptr.append(arena, index);
    }
    return found;
}

fn numbered(arena: Allocator, start: []const u8, count: usize) Allocator.Error![][]const u8 {
    const names = try arena.alloc([]const u8, count);
    for (names, 0..) |*name, index| name.* = try std.fmt.allocPrint(arena, "{s}{d}", .{ start, index });
    return names;
}

/// The names of the new items from one on, up to the next that is not new.
fn newFrom(names: []const []const u8, matches: Matches, start: usize) []const []const u8 {
    const end = for (matches.in_base[start..], start..) |known, index| {
        if (known != null) break index;
    } else names.len;
    return names[start..end];
}

/// Whether an item would be there twice that no version has twice.
fn hasTwins(arena: Allocator, base: []const Entry, own: []const Entry, their: []const Entry, of_own: Matches, of_their: Matches, names: Names) Allocator.Error!bool {
    const Twin = struct { own: usize = 0, their: usize = 0, name: []const u8 = "" };
    var twins: std.AutoHashMapUnmanaged(Hash, Twin) = .empty;
    for (own, names.own, 0..) |item, name, index| {
        const twin = try twins.getOrPutValue(arena, item.value.value, .{});
        twin.value_ptr.own += 1;
        if (of_own.isNew(base, own, index)) twin.value_ptr.name = name;
    }
    for (their) |item| if (twins.getPtr(item.value.value)) |twin| {
        twin.their += 1;
    };
    for (their, names.their, 0..) |item, name, index| {
        if (!of_their.isNew(base, their, index)) continue;
        const twin = twins.get(item.value.value) orelse continue;
        if (twin.own == 1 and twin.their == 1 and twin.name.len > 0 and !std.mem.eql(u8, twin.name, name)) return true;
    }
    return false;
}

/// Which items of the common start a version still has
const Matches = struct {
    /// For each item of the start its place in the version
    in_other: []?usize,
    /// For each item of the version its place in the start
    in_base: []?usize,
    /// Items of the start with the same value and order in both
    is_anchor: []bool,

    fn init(arena: Allocator, base: []const Entry, other: []const Entry) Allocator.Error!Matches {
        const self: Matches = .{
            .in_other = try arena.alloc(?usize, base.len),
            .in_base = try arena.alloc(?usize, other.len),
            .is_anchor = try arena.alloc(bool, base.len),
        };
        @memset(self.in_other, null);
        @memset(self.in_base, null);
        @memset(self.is_anchor, false);
        try self.findCommon(arena, base, other);
        try self.findMoved(arena, base, other);
        try self.findChanged(arena, base, other);
        return self;
    }

    /// For each item of the version, the number of items of the start up to the last common one
    /// before it
    fn findPlaces(self: *const Matches, arena: Allocator, is_common: []const bool) Allocator.Error![]const usize {
        const places = try arena.alloc(usize, self.in_base.len);
        var place: usize = 0;
        for (places, self.in_base) |*each, known| {
            if (known) |index| if (is_common[index]) {
                place = index + 1;
            };
            each.* = place;
        }
        return places;
    }

    /// Whether the start has no such item, or one with another value.
    fn isNew(self: *const Matches, base: []const Entry, other: []const Entry, index: usize) bool {
        const known = self.in_base[index] orelse return true;
        return base[known].value.value != other[index].value.value;
    }

    /// Take an item as new that seemed to be a new version of another one.
    fn part(self: *const Matches, index: usize) void {
        const known = self.in_base[index] orelse return;
        self.in_base[index] = null;
        self.in_other[known] = null;
    }

    fn pair(self: *const Matches, a: usize, b: usize) void {
        self.in_other[a] = b;
        self.in_base[b] = a;
    }

    fn anchor(self: *const Matches, a: usize, b: usize) void {
        self.pair(a, b);
        self.is_anchor[a] = true;
    }

    /// New and deleted items up to which it finds out what two lists have in common
    const max_changes = 2000;
    /// Bytes to read at most for the pairs of maps and lists that it compares in a list
    const max_compared = 10_000_000;

    /// Find the longest list of items that both have in this order, with the algorithm in
    /// E. Myers, "An O(ND) Difference Algorithm and Its Variations" (1986). When there are more
    /// changes, only the start and the end are taken as common.
    fn findCommon(self: *const Matches, arena: Allocator, all_a: []const Entry, all_b: []const Entry) Allocator.Error!void {
        var start: usize = 0;
        while (start < @min(all_a.len, all_b.len) and same(all_a[start], all_b[start])) : (start += 1) self.anchor(start, start);
        var end: usize = 0;
        while (end < @min(all_a.len, all_b.len) - start and same(all_a[all_a.len - 1 - end], all_b[all_b.len - 1 - end])) : (end += 1) {
            self.anchor(all_a.len - 1 - end, all_b.len - 1 - end);
        }
        const a, const b = .{ all_a[start .. all_a.len - end], all_b[start .. all_b.len - end] };

        // `rows[d][i]` is how many items of `a` one gets past with `d` changes, when `i` of
        // these delete an item. The place in `b` follows from that.
        var rows: std.ArrayList([]usize) = .empty;
        defer while (rows.pop()) |row| arena.free(row);
        var i = search: while (rows.items.len <= max_changes) {
            const d = rows.items.len;
            const row = try arena.alloc(usize, d + 1);
            try rows.append(arena, row);
            for (row, 0..) |*x, i| {
                x.* = if (d == 0) 0 else enter(rows.items[d - 1], i)[0];
                while (x.* < a.len and x.* + d - 2 * i < b.len and same(a[x.*], b[x.* + d - 2 * i])) x.* += 1;
                if (x.* == a.len and x.* + d - 2 * i == b.len) break :search i;
            }
        } else return;

        // Go the same way back
        var x = a.len;
        var d = rows.items.len - 1;
        while (true) : (d -= 1) {
            const entered, const from = if (d == 0) .{ 0, 0 } else enter(rows.items[d - 1], i);
            while (x > entered) {
                x -= 1;
                self.anchor(start + x, start + x + d - 2 * i);
            }
            if (d == 0) return;
            x, i = .{ rows.items[d - 1][from], from };
        }
    }

    /// The best way to come to `rows[d][i]` from the row before, by one new or deleted item.
    fn enter(before: []const usize, i: usize) struct { usize, usize } {
        if (i == 0 or (i < before.len and before[i - 1] < before[i])) return .{ before[i], i };
        return .{ before[i - 1] + 1, i - 1 };
    }

    fn same(a: Entry, b: Entry) bool {
        return a.value.value == b.value.value;
    }

    fn findMoved(self: *const Matches, arena: Allocator, base: []const Entry, other: []const Entry) Allocator.Error!void {
        var left: std.AutoHashMapUnmanaged(Hash, std.ArrayList(usize)) = .empty;
        for (other, self.in_base, 0..) |item, known, index| if (known == null) {
            const places = try left.getOrPutValue(arena, item.value.value, .empty);
            try places.value_ptr.append(arena, index);
        };
        for (base, self.in_other, 0..) |item, known, index| if (known == null) {
            const places = left.getPtr(item.value.value) orelse continue;
            if (places.items.len > 0) self.pair(index, places.orderedRemove(0));
        };
    }

    /// Between two anchors, as many items as before are the old ones with new values. When there
    /// are more or fewer, `findLike` looks for them.
    fn findChanged(self: *const Matches, arena: Allocator, base: []const Entry, other: []const Entry) Allocator.Error!void {
        var from_a: usize = 0;
        var from_b: usize = 0;
        var left: usize = max_compared;
        while (from_a < base.len or from_b < other.len) {
            var a = from_a;
            while (a < base.len and !self.is_anchor[a]) a += 1;
            const b = if (a < base.len) self.in_other[a].? else other.len;
            const old, const new = .{ self.in_other[from_a..a], self.in_base[from_b..b] };
            if (countNew(old) == countNew(new)) {
                var j = from_b;
                for (from_a..a) |i| {
                    if (self.in_other[i] != null) continue;
                    while (self.in_base[j] != null) j += 1;
                    if (try isLike(arena, &base[i].value, &other[j].value)) self.pair(i, j);
                    j += 1;
                }
            }
            if (countNew(old) > 0 and countNew(new) > 0) {
                // Each one is compared with all others
                const size = new.len * (base[a - 1].end -| base[from_a].start) + old.len * (other[b - 1].end -| other[from_b].start);
                if (size <= left) {
                    left -= size;
                    try self.findLike(arena, base[0..a], other[0..b], from_a, from_b);
                }
            }
            from_a, from_b = .{ a + 1, b + 1 };
        }
    }

    /// Pair a map or list from `from_a` on with one from `from_b` on, if both are like no other one.
    fn findLike(self: *const Matches, arena: Allocator, base: []const Entry, other: []const Entry, from_a: usize, from_b: usize) Allocator.Error!void {
        const Like = struct { count: usize = 0, index: usize = 0 };
        const of_base = try arena.alloc(Like, base.len - from_a);
        const of_other = try arena.alloc(Like, other.len - from_b);
        @memset(of_base, .{});
        @memset(of_other, .{});
        for (base[from_a..], self.in_other[from_a..base.len], of_base) |*old, old_known, *a| {
            if (old_known != null or old.value.kind == .scalar) continue;
            for (other[from_b..], self.in_base[from_b..other.len], of_other, from_b..) |*new, new_known, *b, index| {
                if (new_known != null or !try isLike(arena, &old.value, &new.value)) continue;
                a.* = .{ .count = a.count + 1, .index = index };
                b.count += 1;
            }
        }
        // They have to be in the same order as the pairs around them
        var next = from_b;
        for (from_a..base.len, of_base) |index, like| {
            if (self.in_other[index]) |known| {
                if (known >= next and known < other.len) next = known + 1;
                continue;
            }
            if (like.count != 1 or like.index < next or of_other[like.index - from_b].count != 1) continue;
            const has_later = for (self.in_base[next..like.index]) |known| {
                if (known != null and known.? > index and known.? < base.len) break true;
            } else false;
            if (has_later) continue;
            self.pair(index, like.index);
            next = like.index + 1;
        }
    }

    fn countNew(places: []const ?usize) usize {
        var count: usize = 0;
        for (places) |known| count += @intFromBool(known == null);
        return count;
    }
};

/// Whether one can be a new version of the other. At least half of a map or list stays.
fn isLike(arena: Allocator, a: *const tree.Node, b: *const tree.Node) Allocator.Error!bool {
    return a.kind == b.kind and (a.kind == .scalar or try likeness(arena, a, b) >= 0.5);
}

/// How much of a value is in another one, from 0 to 1. Each entry of a map or list counts the
/// same, and one that changed counts for the part of it that stays.
fn likeness(arena: Allocator, a: *const tree.Node, b: *const tree.Node) Allocator.Error!f64 {
    if (a.value == b.value) return 1;
    if (a.kind != b.kind or a.entries.len == 0 or b.entries.len == 0) return 0;
    var sum: f64 = 0;
    if (a.kind == .map) {
        var others: std.StringHashMapUnmanaged(*const tree.Node) = .empty;
        defer others.deinit(arena);
        for (b.entries) |*entry| try others.put(arena, entry.name, &entry.value);
        for (a.entries) |*entry| if (others.get(entry.name)) |other| {
            sum += try likeness(arena, &entry.value, other);
        };
    } else {
        // Items that did not change can be anywhere, and the others are compared in turn
        var counts: std.AutoHashMapUnmanaged(Hash, usize) = .empty;
        defer counts.deinit(arena);
        for (b.entries) |entry| (try counts.getOrPutValue(arena, entry.value.value, 0)).value_ptr.* += 1;
        var changed: std.ArrayList(*const tree.Node) = .empty;
        defer changed.deinit(arena);
        for (a.entries) |*entry| {
            const count = counts.getPtr(entry.value.value);
            if (count != null and count.?.* > 0) {
                count.?.* -= 1;
                sum += 1;
            } else try changed.append(arena, &entry.value);
        }
        var next: usize = 0;
        for (b.entries) |*entry| if (next < changed.items.len) {
            const count = counts.getPtr(entry.value.value).?;
            if (count.* == 0) continue;
            count.* -= 1;
            sum += try likeness(arena, changed.items[next], &entry.value);
            next += 1;
        };
    }
    return sum / @as(f64, @floatFromInt(@max(a.entries.len, b.entries.len)));
}

test "findCommon finds the longest common list" {
    var memory: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    var prng: std.Random.DefaultPrng = .init(1);
    const random = prng.random();
    for (0..3000) |_| {
        _ = memory.reset(.retain_capacity);
        const a = try arena.alloc(Entry, random.uintLessThan(usize, 12));
        const b = try arena.alloc(Entry, random.uintLessThan(usize, 12));
        const kinds = random.intRangeAtMost(Hash, 1, 8);
        for ([_][]Entry{ a, b }) |items| for (items) |*item| {
            item.* = .{ .start = 0, .key = 0, .value = .scalar(0, 0, random.uintLessThan(Hash, kinds)), .stop = 0, .rest = 0, .end = 0 };
        };
        var lengths: [13][13]usize = @splat(@splat(0));
        for (a, 0..) |x, i| for (b, 0..) |y, j| {
            lengths[i + 1][j + 1] = if (Matches.same(x, y)) lengths[i][j] + 1 else @max(lengths[i][j + 1], lengths[i + 1][j]);
        };

        const matches: Matches = .{
            .in_other = try arena.alloc(?usize, a.len),
            .in_base = try arena.alloc(?usize, b.len),
            .is_anchor = try arena.alloc(bool, a.len),
        };
        @memset(matches.in_other, null);
        @memset(matches.in_base, null);
        @memset(matches.is_anchor, false);
        try matches.findCommon(arena, a, b);
        var count: usize = 0;
        var next: usize = 0;
        for (a, matches.in_other) |x, known| if (known) |j| {
            try std.testing.expect(j >= next and Matches.same(x, b[j]));
            next = j + 1;
            count += 1;
        };
        try std.testing.expectEqual(lengths[a.len][b.len], count);
    }
}
