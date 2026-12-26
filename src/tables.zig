//! Compares the tables of a TOML file in three versions (D13).
//!
//! The text has `[a]` and `[a.b]` next to each other, and `b` can be a key of `[a]` as well. But
//! whoever deletes `a` means all of it. So this puts all names into one tree, and finds the places
//! where the changes of both sides do not fit together.

const std = @import("std");
const tree = @import("tree.zig");
const Allocator = std.mem.Allocator;
const Entry = tree.Entry;
const Hash = tree.Hash;

/// What a version has under a name
pub const Cell = struct {
    what: What = .nothing,
    /// For a value and a list of tables
    entry: ?*const Entry = null,
    /// Of all that is there and below, with the comments
    sum: Hash = 0,

    pub const What = enum {
        nothing,
        /// Only other names are below it. It goes with the last one of these.
        space,
        /// With a header
        table,
        list,
        value,
    };

    pub fn isTable(self: Cell) bool {
        return self.what == .table or self.what == .space;
    }

    fn isSame(self: Cell, other: Cell) bool {
        return self.what == other.what and self.sum == other.sum;
    }
};

/// A place that both sides changed, and not only something below it
pub const Clash = struct { name: []const u8, own: Cell, their: Cell };

/// Find the clashes between the entries of the whole file, or of an item in a list of tables.
/// Two different values for a key are not among them.
pub fn findClashes(arena: Allocator, documents: [3]*const tree.Document, nodes: [3]*const tree.Node) Allocator.Error![]const Clash {
    const has_tables = for (nodes) |node| {
        const has = for (node.entries) |entry| {
            if (entry.is_section or tree.partEnd(entry.name, 0) < entry.name.len) break true;
        } else false;
        if (has) break true;
    } else false;
    if (!has_tables) return &.{};

    var top: Spot = .{};
    for (documents, nodes, 0..) |document, node, side| for (node.entries) |*entry| {
        const spot = try top.find(arena, side, entry.name);
        if (!entry.is_section or entry.value.kind != .map) {
            spot.cells[side] = .{ .what = if (entry.is_section) .list else .value, .entry = entry, .sum = document.sumOf(entry) };
            continue;
        }
        const notes = document.notesIn(entry.start, entry.value.start) +% document.notesIn(entry.value.close, entry.end);
        spot.cells[side] = .{ .what = .table, .sum = notes };
        for (entry.value.entries) |*inner| {
            const below = try spot.find(arena, side, inner.name);
            below.cells[side] = .{ .what = .value, .entry = inner, .sum = document.sumOf(inner) };
        }
    };
    top.addUp();
    var name: std.ArrayList(u8) = .empty;
    var clashes: std.ArrayList(Clash) = .empty;
    try top.compare(arena, &name, &clashes);
    return clashes.items;
}

const Spot = struct {
    /// For the common start and the two sides
    cells: [3]Cell = @splat(.{}),
    below: std.StringArrayHashMapUnmanaged(*Spot) = .empty,

    fn find(self: *Spot, arena: Allocator, side: usize, name: []const u8) Allocator.Error!*Spot {
        var spot = self;
        var at: usize = 0;
        while (true) {
            const end = tree.partEnd(name, at);
            const known = try spot.below.getOrPut(arena, name[at..end]);
            if (!known.found_existing) {
                known.value_ptr.* = try arena.create(Spot);
                known.value_ptr.*.* = .{};
            }
            spot = known.value_ptr.*;
            if (end == name.len) return spot;
            if (spot.cells[side].what == .nothing) spot.cells[side].what = .space;
            at = end + 1;
        }
    }

    fn addUp(self: *Spot) void {
        for (self.below.keys(), self.below.values()) |part, spot| {
            spot.addUp();
            for (&self.cells, spot.cells) |*cell, inner| if (inner.what != .nothing) {
                cell.sum +%= tree.hashOf(@backingInt(inner.what), &.{ part, std.mem.asBytes(&inner.sum) });
            };
        }
    }

    fn compare(self: *const Spot, arena: Allocator, name: *std.ArrayList(u8), clashes: *std.ArrayList(Clash)) Allocator.Error!void {
        for (self.below.keys(), self.below.values()) |part, spot| {
            const base, const own, const their = spot.cells;
            if (own.isSame(their) or their.isSame(base) or own.isSame(base)) continue;
            const length = name.items.len;
            defer name.shrinkRetainingCapacity(length);
            if (length > 0) try name.append(arena, '.');
            try name.appendSlice(arena, part);

            const is_deleted = own.what == .nothing or their.what == .nothing;
            const has_other_tables = if (is_deleted) base.what == .space and (own.isTable() or their.isTable()) else own.isTable() and their.isTable() and (base.isTable() or base.what == .nothing);
            // The merge of the entries finds what is left
            const is_in_entry = if (is_deleted) base.entry != null and (own.what == base.what or their.what == base.what) else own.what == their.what and !own.isTable();
            if (has_other_tables) {
                try spot.compare(arena, name, clashes);
            } else if (!is_in_entry) try clashes.append(arena, .{ .name = try arena.dupe(u8, name.items), .own = own, .their = their });
        }
    }
};
