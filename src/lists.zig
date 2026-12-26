//! Finds out which items of a list are the same in three versions (D13). Items have no keys, so
//! this gives them names, and `keys.zig` merges a list like a map.

const std = @import("std");
const tree = @import("tree.zig");
const Allocator = std.mem.Allocator;
const Entry = tree.Entry;
const Hash = tree.Hash;

pub const Names = struct {
    base: []const []const u8,
    own: []const []const u8,
    their: []const []const u8,
    /// Whether they are from the items, such as `id=7`
    are_ids: bool = false,
    /// The same by ids that a side gave to other items. No two items of the result may have one.
    given_anew: []const Names = &.{},
};

pub const Version = struct { text: []const u8, items: []const Entry };

/// Keys that tell the items of a list apart, when each item has one and no two have the same
const identities = [_][]const u8{ "id", "uuid", "key", "name" };

pub const Result = union(enum) {
    names: Names,
    /// Why the lists do not fit together
    clash: []const u8,
};

pub fn nameItems(arena: Allocator, base: Version, own: Version, their: Version) Allocator.Error!Result {
    var items: [3][]const Entry = .{ base.items, own.items, their.items };
    // What a side can be matched by when the other one has numbered its items again
    var known: [2]?Names = @splat(null);
    var given_anew: std.ArrayList(Names) = .empty;
    var result: Result = for (identities) |key| {
        const names: Names = .{
            .base = try namesBy(arena, key, base) orelse continue,
            .own = try namesBy(arena, key, own) orelse continue,
            .their = try namesBy(arena, key, their) orelse continue,
            .are_ids = true,
        };
        const start = try valuesWithout(arena, key, items[0]);
        const are_known: [2]bool = .{
            !try hasOtherIds(arena, names.base, start, names.own, try valuesWithout(arena, key, items[1])),
            !try hasOtherIds(arena, names.base, start, names.their, try valuesWithout(arena, key, items[2])),
        };
        if (are_known[0] and are_known[1]) break .{ .names = names };
        try given_anew.append(arena, names);
        for (&items) |*version| version.* = try without(arena, key, version.*);
        for (&known, are_known, items[1..], [_][]const []const u8{ names.own, names.their }) |*side, is_known, version, ids| {
            if (side.* == null and is_known and try areLike(arena, names.base, items[0], ids, version)) side.* = names;
        }
    } else try byContent(arena, items, known);
    if (result == .names) result.names.given_anew = given_anew.items;
    return result;
}

fn namesBy(arena: Allocator, key: []const u8, version: Version) Allocator.Error!?[]const []const u8 {
    var known: std.StringArrayHashMapUnmanaged(void) = .empty;
    for (version.items) |item| {
        const value = for (item.value.entries) |entry| {
            if (std.mem.eql(u8, entry.name, key)) break entry.value;
        } else return null;
        if (item.value.kind != .map or value.kind != .scalar or value.start == value.end) return null;
        const text = std.mem.trim(u8, std.mem.trim(u8, version.text[value.start..value.end], " \n"), "\"'");
        const name = try std.fmt.allocPrint(arena, "{s}={s}", .{ key, text });
        if ((try known.getOrPut(arena, name)).found_existing) return null;
    }
    return known.keys();
}

/// Whether a version gave ids to other items, for example new numbers to all after a new one.
/// Then an item that is there once in both has another id. One with nothing but an id can be any.
fn hasOtherIds(arena: Allocator, base_ids: []const []const u8, base: []const Hash, ids: []const []const u8, other: []const Hash) Allocator.Error!bool {
    const Places = struct { in_base: ?usize = null, in_other: ?usize = null, is_twice: bool = false };
    var known: std.AutoArrayHashMapUnmanaged(Hash, Places) = .empty;
    for (base, 0..) |value, index| {
        const places = (try known.getOrPutValue(arena, value, .{})).value_ptr;
        places.is_twice = places.is_twice or places.in_base != null;
        places.in_base = index;
    }
    for (other, 0..) |value, index| {
        const places = known.getPtr(value) orelse continue;
        places.is_twice = places.is_twice or places.in_other != null;
        places.in_other = index;
    }
    _ = known.swapRemove((tree.Sum{ .kind = .map }).end());
    for (known.values()) |places| {
        const index = places.in_other orelse continue;
        if (!places.is_twice and !std.mem.eql(u8, base_ids[places.in_base.?], ids[index])) return true;
    }
    return false;
}

/// Whether each item is like the one that has its id in the start.
fn areLike(arena: Allocator, base_ids: []const []const u8, base: []const Entry, ids: []const []const u8, other: []const Entry) Allocator.Error!bool {
    var places: std.StringHashMapUnmanaged(usize) = .empty;
    for (base_ids, 0..) |id, index| try places.put(arena, id, index);
    for (ids, other) |id, item| if (places.get(id)) |index| {
        if (!try isLike(arena, &base[index].value, &item.value)) return false;
    };
    return true;
}

fn valuesWithout(arena: Allocator, key: []const u8, items: []const Entry) Allocator.Error![]const Hash {
    const values = try arena.alloc(Hash, items.len);
    for (values, items) |*value, item| {
        var sum: tree.Sum = .{ .kind = .map };
        for (item.value.entries) |entry| if (!std.mem.eql(u8, entry.name, key)) sum.add(entry.name, entry.value.value);
        value.* = sum.end();
    }
    return values;
}

/// The items as if they did not have the key
fn without(arena: Allocator, key: []const u8, items: []const Entry) Allocator.Error![]const Entry {
    const rests = try arena.dupe(Entry, items);
    for (rests, try valuesWithout(arena, key, items)) |*rest, value| {
        var entries: std.ArrayList(Entry) = try .initCapacity(arena, rest.value.entries.len);
        for (rest.value.entries) |entry| if (!std.mem.eql(u8, entry.name, key)) entries.appendAssumeCapacity(entry);
        rest.value.entries = entries.items;
        rest.value.value = value;
    }
    return rests;
}

/// Take items with the same value as the same item, and items that changed in their place. The
/// items of a side in `known` are matched by their ids.
fn byContent(arena: Allocator, items: [3][]const Entry, known_names: [2]?Names) Allocator.Error!Result {
    const base, const own, const their = items;
    const of_own: Matches = if (known_names[0]) |ids| try .byIds(arena, ids.base, ids.own) else try .init(arena, base, own);
    const of_their: Matches = if (known_names[1]) |ids| try .byIds(arena, ids.base, ids.their) else try .init(arena, base, their);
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
        const self = try bySame(arena, try valuesOf(arena, base), try valuesOf(arena, other));
        try self.findChanged(arena, base, other);
        return self;
    }

    fn byIds(arena: Allocator, base: []const []const u8, other: []const []const u8) Allocator.Error!Matches {
        var ids: [2][]Hash = undefined;
        for (&ids, [_][]const []const u8{ base, other }) |*hashes, names| {
            hashes.* = try arena.alloc(Hash, names.len);
            for (hashes.*, names) |*hash, name| hash.* = tree.hashOf('s', &.{name});
        }
        return bySame(arena, ids[0], ids[1]);
    }

    fn bySame(arena: Allocator, base: []const Hash, other: []const Hash) Allocator.Error!Matches {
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
        return self;
    }

    fn valuesOf(arena: Allocator, items: []const Entry) Allocator.Error![]const Hash {
        const values = try arena.alloc(Hash, items.len);
        for (values, items) |*value, item| value.* = item.value.value;
        return values;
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
    fn findCommon(self: *const Matches, arena: Allocator, all_a: []const Hash, all_b: []const Hash) Allocator.Error!void {
        var start: usize = 0;
        while (start < @min(all_a.len, all_b.len) and all_a[start] == all_b[start]) : (start += 1) self.anchor(start, start);
        var end: usize = 0;
        while (end < @min(all_a.len, all_b.len) - start and all_a[all_a.len - 1 - end] == all_b[all_b.len - 1 - end]) : (end += 1) {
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
                while (x.* < a.len and x.* + d - 2 * i < b.len and a[x.*] == b[x.* + d - 2 * i]) x.* += 1;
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

    fn findMoved(self: *const Matches, arena: Allocator, base: []const Hash, other: []const Hash) Allocator.Error!void {
        var left: std.AutoHashMapUnmanaged(Hash, std.ArrayList(usize)) = .empty;
        for (other, self.in_base, 0..) |value, known, index| if (known == null) {
            const places = try left.getOrPutValue(arena, value, .empty);
            try places.value_ptr.append(arena, index);
        };
        for (base, self.in_other, 0..) |value, known, index| if (known == null) {
            const places = left.getPtr(value) orelse continue;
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
        const a = try arena.alloc(Hash, random.uintLessThan(usize, 12));
        const b = try arena.alloc(Hash, random.uintLessThan(usize, 12));
        const kinds = random.intRangeAtMost(Hash, 1, 8);
        for ([_][]Hash{ a, b }) |values| for (values) |*value| {
            value.* = random.uintLessThan(Hash, kinds);
        };
        var lengths: [13][13]usize = @splat(@splat(0));
        for (a, 0..) |x, i| for (b, 0..) |y, j| {
            lengths[i + 1][j + 1] = if (x == y) lengths[i][j] + 1 else @max(lengths[i][j + 1], lengths[i + 1][j]);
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
            try std.testing.expect(j >= next and x == b[j]);
            next = j + 1;
            count += 1;
        };
        try std.testing.expectEqual(lengths[a.len][b.len], count);
    }
}
