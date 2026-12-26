//! Finds one order for the entries of three versions (D13). They can be the keys of a map, the
//! items of a list, or the rows and columns of a table.

const std = @import("std");
const tree = @import("tree.zig");
const Allocator = std.mem.Allocator;

pub const Side = enum { base, own, their };

/// Something of the common start and of the two versions
pub fn Three(comptime T: type) type {
    return struct {
        base: T,
        own: T,
        their: T,

        pub fn get(self: @This(), side: Side) T {
            return switch (side) {
                inline else => |known| @field(self, @tagName(known)),
            };
        }
    };
}

/// The place of an entry in each version that has it
pub const Places = Three(?usize);

pub const Order = struct {
    /// Under the name of each entry
    places: std.StringArrayHashMapUnmanaged(Places),
    /// Indexes into `places`, also of entries that somebody deleted
    all: []const usize,
    /// For a new entry, the one of the start in whose place it is
    replaced: []const ?usize,
    /// Whether both sides changed the order. Then it is that of the view.
    is_clash: bool,
};

/// Find the order of the view, or that of the other side when only that one changed it. Entries
/// with the same name are the same one, and no version has two of them. With `has_parts`, names
/// such as `a.b` and `a.c` stay next to each other.
pub fn find(arena: Allocator, names: Three([]const []const u8), has_parts: bool) Allocator.Error!Order {
    // Those of the start come first, so their index says their order there
    var known: std.StringArrayHashMapUnmanaged(Places) = .empty;
    var indexes: Three([]const usize) = undefined;
    inline for (.{ "base", "own", "their" }) |side| {
        const all = try arena.alloc(usize, @field(names, side).len);
        for (@field(names, side), all, 0..) |name, *index, place| {
            const entry = try known.getOrPutValue(arena, name, .{ .base = null, .own = null, .their = null });
            @field(entry.value_ptr, side) = place;
            index.* = entry.index;
        }
        @field(indexes, side) = all;
    }

    const places, const of_base = .{ known.values(), names.base.len };
    const own_order, const their_order = .{ try inBoth(arena, places, indexes.own), try inBoth(arena, places, indexes.their) };
    const is_own_new, const is_their_new = .{ isNew(own_order, of_base), isNew(their_order, of_base) };
    const frame: Side = if (is_their_new and !is_own_new) .their else .own;
    const chain: Chain = .{
        .places = places,
        .names = if (has_parts) known.keys() else null,
        .next = try arena.alloc(?usize, places.len + 1),
        .replaced = try arena.alloc(?usize, places.len + 1),
    };
    return .{
        .places = known,
        .all = try chain.weave(arena, frame, indexes),
        .replaced = chain.replaced,
        .is_clash = is_own_new == is_their_new and !std.mem.eql(usize, own_order, their_order),
    };
}

/// The entries that both sides have, in the order of one
fn inBoth(arena: Allocator, places: []const Places, indexes: []const usize) Allocator.Error![]const usize {
    var order: std.ArrayList(usize) = try .initCapacity(arena, indexes.len);
    for (indexes) |index| if (places[index].own != null and places[index].their != null) order.appendAssumeCapacity(index);
    return order.items;
}

/// Whether the first entries, which are those of the start, are in another order.
fn isNew(order: []const usize, of_base: usize) bool {
    var last: usize = 0;
    for (order) |index| if (index < of_base) {
        if (index < last) return true;
        last = index;
    };
    return false;
}

/// Entries in an order that is not finished yet
const Chain = struct {
    places: []const Places,
    /// When parts of them count
    names: ?[]const []const u8,
    /// The next entry for each one. The last one leads to the end, and that to the first.
    next: []?usize,
    /// As in `Order`
    replaced: []?usize,

    /// The entries of the start come as in `frame`. New ones come in the place of those that
    /// their side deleted there, or else after the one before them. At one place, those of
    /// `frame` are first.
    fn weave(self: Chain, arena: Allocator, frame: Side, indexes: Three([]const usize)) Allocator.Error![]const usize {
        const end, const of_base = .{ self.places.len, indexes.base.len };
        @memset(self.next, null);
        @memset(self.replaced, null);
        const of_frame = indexes.get(frame);
        var last = end;
        for (0..of_frame.len + 1) |n| {
            const kept = if (n == 0) end else of_frame[n - 1];
            if (kept != end and kept >= of_base) continue;
            // What the frame deleted stays after the one before it
            var index = if (kept == end) 0 else kept;
            while (index < of_base and (index == kept or self.places[index].get(frame) == null)) : (index += 1) {
                self.next[last] = index;
                last = index;
            }
        }
        self.next[last] = end;
        try self.add(arena, frame, of_frame, true);
        const other: Side = if (frame == .own) .their else .own;
        try self.add(arena, other, indexes.get(other), false);

        var order: std.ArrayList(usize) = try .initCapacity(arena, end);
        var at = self.next[end].?;
        while (at != end) : (at = self.next[at].?) order.appendAssumeCapacity(at);
        return order.items;
    }

    /// Add the new entries of a side.
    fn add(self: Chain, arena: Allocator, side: Side, indexes: []const usize, is_frame: bool) Allocator.Error!void {
        const end = self.places.len;
        var before = end;
        var from: usize = 0;
        var deleted: std.ArrayList(usize) = .empty;
        while (true) {
            // The new ones after `before`, up to one that is here already
            const to = for (indexes[from..], from..) |index, n| {
                if (self.next[index] != null) break n;
            } else indexes.len;
            // and what the side deleted there
            deleted.clearRetainingCapacity();
            var at = self.next[before].?;
            while (at != end and self.places[at].get(side) == null) : (at = self.next[at].?) {
                if (self.places[at].base != null) try deleted.append(arena, at);
            }
            var last = before;
            for (indexes[from..to], 0..) |index, n| {
                // One for one when they are as many, or else all in the place of the last
                const old = if (deleted.items.len == to - from) deleted.items[n] else deleted.getLastOrNull();
                const spot = old orelse before;
                const is_same_spot = n > 0 and self.replaced[last] == old;
                const start = if (is_same_spot or self.sharedParts(last, index) > self.sharedParts(spot, index)) last else spot;
                self.replaced[index] = old;
                const place = if (is_frame) start else self.findPlace(start, index, side);
                self.next[index] = self.next[place];
                self.next[place] = index;
                last = index;
            }
            if (to == indexes.len) return;
            before = indexes[to];
            from = to + 1;
        }
    }

    /// The entry to put a new one of the other side after, from `before` on.
    fn findPlace(self: Chain, before: usize, new: usize, other: Side) usize {
        const end = self.places.len;
        // After the new ones that are here, or after those of them whose names are more like it
        const shared = self.sharedParts(before, new);
        var most = shared;
        var place = before;
        var at = self.next[before].?;
        while (at != end and self.places[at].base == null) : (at = self.next[at].?) {
            // Not past one that comes later on the other side
            if (self.places[at].get(other)) |known| if (known > self.places[new].get(other).?) break;
            // What follows an old entry also follows what is in its place
            if (self.replaced[new] != null and self.replaced[at] != self.replaced[new]) break;
            const with_new = self.sharedParts(new, at);
            if (with_new >= most or (most == shared and self.sharedParts(before, at) >= shared)) place = at;
            most = @max(most, with_new);
        }
        // Not between two whose names are more like each other
        while (place != end and self.next[place].? != end) : (place = self.next[place].?) {
            if (self.sharedParts(place, self.next[place].?) <= self.sharedParts(place, new)) break;
        }
        return place;
    }

    /// How many parts the names of two entries have in common at the start
    fn sharedParts(self: Chain, a: usize, b: usize) usize {
        const names = self.names orelse return 0;
        return if (a == names.len or b == names.len) 0 else tree.sharedParts(names[a], names[b]);
    }
};
