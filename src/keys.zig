//! Merges two versions of a file with named values (D13).
//!
//! Goes down the trees of the three versions only where both sides changed something, and
//! copies all other text as it is. So comments, order and spacing stay. At the end it reads its
//! own result, which has to say what the merge decided.

const std = @import("std");
const json = @import("json.zig");
const lists = @import("lists.zig");
const steps = @import("steps.zig");
const tree = @import("tree.zig");
const Allocator = std.mem.Allocator;
const Document = tree.Document;
const Entry = tree.Entry;
const Hash = tree.Hash;
const Node = tree.Node;

pub const command = "merge-keys";
pub const Format = enum { json };

const has_conflicts = 1;
/// Bytes in a version. More is merged by lines.
const max_size = 16 << 20;

/// The arguments are the format, the files with the common start and the two versions, and what
/// to call these three. The second file gets the result. With a conflict, it has the value of
/// the first version there.
pub fn run(init: std.process.Init, arguments: []const [:0]const u8) !u8 {
    if (arguments.len != 4 and arguments.len != 7) return error.Usage;
    const format = std.meta.stringToEnum(Format, arguments[0]) orelse return error.Usage;
    const arena = init.arena.allocator();
    const files = arguments[1..4];
    var labels: [3][]const u8 = .{ files[0], files[1], files[2] };
    if (arguments.len == 7) for (arguments[4..], &labels) |argument, *label| {
        label.* = argument;
    };

    var memory: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
    defer memory.deinit();
    var said: std.Io.Writer.Allocating = .init(arena);
    const result = mergeFiles(init.io, memory.allocator(), format, files, labels, &said.writer) catch |err| switch (err) {
        error.StreamTooLong, error.TooLarge, error.OutOfMemory => result: {
            // git needs some of it
            _ = memory.reset(.free_all);
            try said.writer.writeAll("merged by lines, because the file is too large\n");
            break :result .unreadable;
        },
        else => return err,
    };
    var buffer: [4096]u8 = undefined;
    var stdout: std.Io.File.Writer = .init(.stdout(), init.io, &buffer);
    try stdout.interface.writeAll(said.written());
    try stdout.interface.flush();
    switch (result) {
        .unreadable => {
            var child = try std.process.spawn(init.io, .{
                .argv = try steps.fillIn(arena, steps.by_lines.run, .{ .files = .{ files[0], files[1], files[2] }, .path = files[1], .labels = labels }),
                .stdin = .ignore,
            });
            return switch (try child.wait(init.io)) {
                .exited => |code| code,
                else => has_conflicts,
            };
        },
        inline .merged, .conflict => |text, kind| {
            try std.Io.Dir.cwd().writeFile(init.io, .{ .sub_path = files[1], .data = text });
            return if (kind == .merged) 0 else has_conflicts;
        },
    }
}

fn mergeFiles(io: std.Io, arena: Allocator, format: Format, files: []const [:0]const u8, labels: [3][]const u8, out: *std.Io.Writer) !Result {
    var texts: [3][]const u8 = undefined;
    for (files, &texts) |path, *text| text.* = try std.Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(max_size));
    return merge(arena, format, texts, labels, out);
}

pub const Result = union(enum) {
    merged: []const u8,
    /// With the value of the first version where both changed it
    conflict: []const u8,
    /// It has to be merged by lines
    unreadable,
};

/// Merge the texts `base`, `own` and `their`. Says to `out` where both sides changed the same,
/// or why a text is unreadable.
pub fn merge(arena: Allocator, format: Format, versions: [3][]const u8, labels: [3][]const u8, out: *std.Io.Writer) !Result {
    // One side can have changed all line ends
    var texts: [3][]const u8 = undefined;
    var has_returns: [3]bool = undefined;
    for (versions, &texts, &has_returns) |version, *text, *has| {
        const returns = std.mem.countScalar(u8, version, '\r');
        has.* = returns > 0 and returns == std.mem.countScalar(u8, version, '\n') and returns == std.mem.count(u8, version, "\r\n");
        text.* = if (has.*) try std.mem.replaceOwned(u8, arena, version, "\r\n", "\n") else version;
    }
    const result = try mergeTexts(arena, format, texts, labels, out);
    if (!has_returns[if (has_returns[1] == has_returns[0]) 2 else 1]) return result;
    return switch (result) {
        .unreadable => .unreadable,
        inline .merged, .conflict => |text, kind| @unionInit(Result, @tagName(kind), try std.mem.replaceOwned(u8, arena, text, "\n", "\r\n")),
    };
}

fn mergeTexts(arena: Allocator, format: Format, texts: [3][]const u8, labels: [3][]const u8, out: *std.Io.Writer) !Result {
    var documents: [3]Document = undefined;
    for (texts, &documents, labels) |text, *document, label| {
        var place: usize = 0;
        document.* = read(arena, format, text, &place) catch |err| switch (err) {
            error.OutOfMemory, error.TooLarge => |other| return other,
            error.Unreadable => {
                const line = 1 + std.mem.countScalar(u8, text[0..place], '\n');
                const name = try std.ascii.allocUpperString(arena, @tagName(format));
                try out.print("merged by lines, because line {d} of {s} is not {s} that this can read\n", .{ line, label, name });
                return .unreadable;
            },
        };
    }
    var merger: Merger = .{
        .arena = arena,
        .documents = .{ .base = &documents[0], .own = &documents[1], .their = &documents[2] },
        .labels = labels,
    };
    const value = try merger.mergeEntry(
        .{ .base = &documents[0].whole, .own = &documents[1].whole, .their = &documents[2].whole },
        .{ .is_first = true, .has_comma = false },
    );
    const is_right = try merger.check(format, value);
    if (is_right and merger.conflicts == 0) return .{ .merged = merger.out.items };
    try out.writeAll(merger.said.items);
    if (merger.conflicts > Merger.max_said) try out.print("and {d} more\n", .{merger.conflicts - Merger.max_said});
    if (is_right) return .{ .conflict = merger.out.items };
    try out.writeAll("The merged file would not have the values of both versions.\n");
    return .{ .conflict = texts[1] };
}

fn read(arena: Allocator, format: Format, text: []const u8, place: *usize) tree.Error!Document {
    var reader: tree.Reader = .{ .arena = arena, .text = text };
    errdefer place.* = @min(reader.at, text.len);
    const whole = try switch (format) {
        .json => json.read(&reader),
    };
    return .{ .text = text, .whole = whole, .comments = reader.comments.items };
}

const Side = enum { base, own, their };

fn Three(comptime T: type) type {
    return struct {
        base: T,
        own: T,
        their: T,

        fn get(self: @This(), side: Side) T {
            return switch (side) {
                inline else => |known| @field(self, @tagName(known)),
            };
        }
    };
}
const Nodes = Three(*const Node);
const Span = struct { from: usize, to: usize };

const Merger = struct {
    arena: Allocator,
    documents: Three(*const Document),
    labels: [3][]const u8,
    out: std.ArrayList(u8) = .empty,
    /// The text so far ends in a comment that goes on up to the end of the line.
    is_in_comment: bool = false,
    /// What leads to the value it is at
    path: std.ArrayList(Step) = .empty,
    conflicts: usize = 0,
    said: std.ArrayList(u8) = .empty,

    const max_said = 20;

    const Step = struct { name: []const u8, is_item: bool };

    /// Where an entry goes
    const Place = struct {
        /// The containers that it is from, and null for the whole text
        containers: ?Nodes = null,
        /// The side that says whether each entry has a line of its own
        layout: Side = .own,
        is_first: bool,
        has_comma: bool,
        shifts: Shifts = .{},
    };
    /// How many columns to the right the lines of a side go
    const Shifts = struct {
        own: isize = 0,
        their: isize = 0,

        fn get(self: Shifts, side: Side) isize {
            return if (side == .their) self.their else self.own;
        }
    };

    // --- what to take ---

    fn textOf(self: *const Merger, side: Side, span: Span) []const u8 {
        return self.documents.get(side).text[span.from..span.to];
    }

    /// Sum over the comments in a part of a text
    fn notesIn(self: *const Merger, side: Side, span: Span) Hash {
        const document = self.documents.get(side);
        const first = std.sort.lowerBound(tree.Comment, document.comments, span.from, struct {
            fn order(from: usize, comment: tree.Comment) std.math.Order {
                return std.math.order(from, comment.start);
            }
        }.order);
        var sum: Hash = 0;
        for (document.comments[first..]) |comment| {
            if (comment.start >= span.to) break;
            sum +%= tree.hashOf('c', &.{std.mem.trim(u8, document.text[comment.start..comment.end], &std.ascii.whitespace)});
        }
        return sum;
    }

    /// The side whose text counts, when no more than one changed it.
    fn pickText(self: *const Merger, spans: Three(Span)) ?Side {
        const base, const own, const their = .{ self.textOf(.base, spans.base), self.textOf(.own, spans.own), self.textOf(.their, spans.their) };
        if (std.mem.eql(u8, own, their) or std.mem.eql(u8, their, base)) return .own;
        return if (std.mem.eql(u8, own, base)) .their else null;
    }

    /// The same for text without values. When both changed how it looks, only comments count.
    fn pickNotes(self: *const Merger, spans: Three(Span)) ?Side {
        if (self.pickText(spans)) |side| return side;
        const base, const own, const their = .{ self.notesIn(.base, spans.base), self.notesIn(.own, spans.own), self.notesIn(.their, spans.their) };
        if (their == base or their == own) return .own;
        return if (own == base) .their else null;
    }

    fn sameValue(self: *const Merger, side_a: Side, a: *const Node, side_b: Side, b: *const Node) bool {
        return a.value == b.value and
            self.notesIn(side_a, .{ .from = a.start, .to = a.end }) == self.notesIn(side_b, .{ .from = b.start, .to = b.end });
    }

    fn sameEntry(self: *const Merger, side_a: Side, a: *const Entry, side_b: Side, b: *const Entry) bool {
        return a.value.value == b.value.value and
            self.notesIn(side_a, .{ .from = a.start, .to = a.end }) == self.notesIn(side_b, .{ .from = b.start, .to = b.end });
    }

    // --- the result ---

    fn put(self: *Merger, text: []const u8) Error!void {
        if (text.len == 0) return;
        if (self.is_in_comment and text[0] != '\n' and text[0] != '\r') try self.out.append(self.arena, '\n');
        self.is_in_comment = false;
        try self.out.appendSlice(self.arena, text);
    }

    /// Copy a part of a text, and move the lines that start in it.
    fn copy(self: *Merger, side: Side, span: Span, shift: isize) Error!void {
        const text = self.documents.get(side).text;
        var from = span.from;
        while (std.mem.findScalarPos(u8, text[0..span.to], from, '\n')) |end| {
            try self.put(text[from .. end + 1]);
            from = end + 1;
            // The span can end before the line does
            const spaces = text.len - from - std.mem.trimStart(u8, text[from..], " ").len;
            const is_empty = from + spaces == text.len or text[from + spaces] == '\n' or text[from + spaces] == '\r';
            if (shift > 0 and !is_empty) {
                try self.out.appendNTimes(self.arena, ' ', @intCast(shift));
            } else if (shift < 0) from += @min(spaces, span.to - from, @as(usize, @intCast(-shift)));
        }
        try self.put(text[from..span.to]);
        const comments = self.documents.get(side).comments;
        const after = std.sort.lowerBound(tree.Comment, comments, span.to, struct {
            fn order(to: usize, comment: tree.Comment) std.math.Order {
                return std.math.order(to, comment.start);
            }
        }.order);
        if (after == 0 or comments[after - 1].start < span.from) return;
        self.is_in_comment = comments[after - 1].fills_line and comments[after - 1].end == span.to;
    }

    fn copyValue(self: *Merger, side: Side, node: *const Node, shifts: Shifts) Error!Hash {
        try self.copy(side, .{ .from = node.start, .to = node.end }, shifts.get(side));
        return node.value;
    }

    /// Copy the white space and comments before an entry. When it was first in its container and
    /// is not any more, or had a line of its own only there, the space is that of a neighbour.
    fn copyLead(self: *Merger, side: Side, entry: *const Entry, place: Place) Error!void {
        const span: Span = .{ .from = entry.start, .to = entry.key };
        const text = self.textOf(side, span);
        if (place.containers) |containers| if (isSpace(text)) {
            const from = place.layout;
            const has_lines = self.hasLines(from, containers.get(from)).?;
            const was_first = entry.start == containers.get(side).open;
            if (was_first != place.is_first or has_lines != (std.mem.findScalar(u8, text, '\n') != null)) {
                const lead = self.spaceIn(from, containers.get(from), place.is_first) orelse return self.put(" ");
                return self.copy(from, lead, place.shifts.get(from));
            }
        };
        try self.copy(side, span, place.shifts.get(side));
    }

    /// The white space before the first entry of a container or before the others, without
    /// comments and empty lines
    fn spaceIn(self: *const Merger, side: Side, node: *const Node, is_first: bool) ?Span {
        const entry = node.entries[if (is_first or self.hasLines(side, node).?) 0 else if (node.entries.len > 1) 1 else return null];
        const text = self.textOf(side, .{ .from = entry.start, .to = entry.key });
        if (std.mem.findScalarLast(u8, text, '\n')) |line| return .{ .from = entry.start + line, .to = entry.key };
        return .{ .from = entry.start + std.mem.trimEnd(u8, text, " \t").len, .to = entry.key };
    }

    /// Whether the entries have lines of their own. Null when there are none.
    fn hasLines(self: *const Merger, side: Side, node: *const Node) ?bool {
        if (node.entries.len == 0) return null;
        const lead: Span = .{ .from = node.entries[0].start, .to = node.entries[0].key };
        return std.mem.findScalar(u8, self.textOf(side, lead), '\n') != null;
    }

    fn endsWithComma(_: *const Merger, _: Side, node: *const Node) ?bool {
        return if (node.entries.len == 0) null else node.ends_with_comma;
    }

    /// The side whose look of a container counts. That is the other side when only that one
    /// changed it, or when the view has no entries there.
    fn pickLook(self: *const Merger, nodes: Nodes, look: fn (*const Merger, Side, *const Node) ?bool) Side {
        const own = look(self, .own, nodes.own) orelse return .their;
        const their = look(self, .their, nodes.their) orelse return .own;
        return if (own != their and look(self, .base, nodes.base) == own) .their else .own;
    }

    fn isSpace(text: []const u8) bool {
        return std.mem.trim(u8, text, " \t\r\n").len == 0;
    }

    fn copyEntry(self: *Merger, side: Side, entry: *const Entry, place: Place) Error!Hash {
        try self.copyLead(side, entry, place);
        try self.copy(side, .{ .from = entry.key, .to = entry.stop }, place.shifts.get(side));
        if (place.has_comma) try self.put(",");
        try self.copy(side, .{ .from = entry.rest, .to = entry.end }, place.shifts.get(side));
        return entry.value.value;
    }

    // --- the merge ---

    /// Merge an entry that all three versions have. Returns the hash of its new value.
    fn mergeEntry(self: *Merger, entries: Three(*const Entry), place: Place) Error!Hash {
        const base, const own, const their = .{ entries.base, entries.own, entries.their };
        const lead = self.pickNotes(.{
            .base = .{ .from = base.start, .to = base.key },
            .own = .{ .from = own.start, .to = own.key },
            .their = .{ .from = their.start, .to = their.key },
        }) orelse try self.clashInComment();
        try self.copyLead(lead, entries.get(lead), place);
        try self.mergeNotes(.{
            .base = .{ .from = base.key, .to = base.value.start },
            .own = .{ .from = own.key, .to = own.value.start },
            .their = .{ .from = their.key, .to = their.value.start },
        }, place.shifts);
        const value = try self.mergeValue(.{ .base = &base.value, .own = &own.value, .their = &their.value }, place.shifts);
        try self.mergeNotes(.{
            .base = .{ .from = base.value.end, .to = base.stop },
            .own = .{ .from = own.value.end, .to = own.stop },
            .their = .{ .from = their.value.end, .to = their.stop },
        }, place.shifts);
        if (place.has_comma) try self.put(",");
        try self.mergeNotes(.{
            .base = .{ .from = base.rest, .to = base.end },
            .own = .{ .from = own.rest, .to = own.end },
            .their = .{ .from = their.rest, .to = their.end },
        }, place.shifts);
        return value;
    }

    fn mergeNotes(self: *Merger, spans: Three(Span), shifts: Shifts) Error!void {
        const side = self.pickNotes(spans) orelse try self.clashInComment();
        try self.copy(side, spans.get(side), shifts.get(side));
    }

    fn mergeValue(self: *Merger, nodes: Nodes, shifts: Shifts) Error!Hash {
        const base, const own, const their = .{ nodes.base, nodes.own, nodes.their };
        if (self.pickText(.{
            .base = .{ .from = base.start, .to = base.end },
            .own = .{ .from = own.start, .to = own.end },
            .their = .{ .from = their.start, .to = their.end },
        })) |side| return self.copyValue(side, nodes.get(side), shifts);
        var why: ?[]const u8 = null;
        if (base.kind == own.kind and own.kind == their.kind) switch (own.kind) {
            .map => return self.mergeEntries(nodes, .{
                .base = try self.keysOf(base),
                .own = try self.keysOf(own),
                .their = try self.keysOf(their),
            }, shifts),
            .list => switch (try lists.nameItems(self.arena, self.itemsOf(.base, base), self.itemsOf(.own, own), self.itemsOf(.their, their))) {
                .names => |names| return self.mergeEntries(nodes, names, shifts),
                .clash => |reason| why = reason,
            },
            .scalar => {},
        };
        // One side can have changed only how it looks
        if (self.sameValue(.their, their, .base, base) or self.sameValue(.own, own, .their, their)) return self.copyValue(.own, own, shifts);
        if (self.sameValue(.own, own, .base, base)) return self.copyValue(.their, their, shifts);
        if (why) |reason| {
            try self.clash("{s}", .{reason});
        } else try self.clash("{s} in {s}, {s} in {s}", .{ try self.quote(.own, own), self.labels[1], try self.quote(.their, their), self.labels[2] });
        return self.copyValue(.own, own, shifts);
    }

    fn keysOf(self: *Merger, node: *const Node) Error![]const []const u8 {
        const names = try self.arena.alloc([]const u8, node.entries.len);
        for (names, node.entries) |*name, entry| name.* = entry.name;
        return names;
    }

    fn itemsOf(self: *Merger, side: Side, node: *const Node) lists.Version {
        return .{ .text = self.documents.get(side).text, .items = node.entries };
    }

    /// An entry in the three versions
    const Slot = struct {
        base: ?*const Entry = null,
        own: ?*const Entry = null,
        their: ?*const Entry = null,

        fn has(self: Slot, side: Side) bool {
            return switch (side) {
                inline else => |known| @field(self, @tagName(known)) != null,
            };
        }
    };

    /// In the place of the common start when both sides added an entry. So two new maps with the
    /// same key are merged as well.
    const nothing: Entry = .{
        .start = 0,
        .key = 0,
        .value = .{ .kind = .map, .start = 0, .open = 0, .close = 0, .end = 0, .value = (tree.Sum{ .kind = .map }).end() },
        .stop = 0,
        .rest = 0,
        .end = 0,
    };

    fn mergeEntries(self: *Merger, nodes: Nodes, names: lists.Names, above: Shifts) Error!Hash {
        const is_map = nodes.own.kind == .map;
        // Those of the start come first, so their place here says their order there
        var slots: std.StringArrayHashMapUnmanaged(Slot) = .empty;
        inline for (.{ "base", "own", "their" }) |side| {
            for (@field(names, side), @field(nodes, side).entries) |name, *entry| {
                const slot = try slots.getOrPutValue(self.arena, name, .{});
                @field(slot.value_ptr, side) = entry;
            }
        }

        // The order is that of the view, unless only the other side changed it
        const own_order, const their_order = .{ try self.orderOf(&slots, names.own), try self.orderOf(&slots, names.their) };
        const is_own_new, const is_their_new = .{ isNewOrder(own_order, nodes.base.entries.len), isNewOrder(their_order, nodes.base.entries.len) };
        if (!is_map and is_own_new == is_their_new and !std.mem.eql(usize, own_order, their_order)) try self.clash("both sides changed the order", .{});
        const frame: Side = if (is_their_new and !is_own_new) .their else .own;
        const order = try self.weave(&slots, frame, names);

        const Kept = struct { index: usize, from: enum { own, their, both } };
        var kept: std.ArrayList(Kept) = .empty;
        for (order) |index| {
            const slot = slots.values()[index];
            try self.path.append(self.arena, try self.stepTo(nodes, names, slots.keys()[index], slot));
            defer _ = self.path.pop();
            if (slot.own != null and slot.their != null) {
                try kept.append(self.arena, .{ .index = index, .from = .both });
            } else if (slot.own) |own| {
                const is_deleted = if (slot.base) |base| self.sameEntry(.own, own, .base, base) else false;
                if (slot.base != null and !is_deleted) try self.clash("changed in {s}, deleted in {s}", .{ self.labels[1], self.labels[2] });
                if (!is_deleted) try kept.append(self.arena, .{ .index = index, .from = .own });
            } else if (slot.their) |their| {
                if (slot.base) |base| {
                    if (!self.sameEntry(.their, their, .base, base)) try self.clash("deleted in {s}, changed in {s}", .{ self.labels[1], self.labels[2] });
                } else try kept.append(self.arena, .{ .index = index, .from = .their });
            }
        }

        // Both sides can have moved the lines of the whole map
        var shifts = above;
        if (nodes.own.column != null and nodes.their.column != null) {
            shifts.their = @as(isize, @intCast(nodes.own.column.?)) + above.own - @as(isize, @intCast(nodes.their.column.?));
        }
        try self.mergeNotes(.{
            .base = .{ .from = nodes.base.start, .to = nodes.base.open },
            .own = .{ .from = nodes.own.start, .to = nodes.own.open },
            .their = .{ .from = nodes.their.start, .to = nodes.their.open },
        }, above);
        var sum: tree.Sum = .{ .kind = nodes.own.kind };
        const layout = self.pickLook(nodes, hasLines);
        const ends_with_comma = nodes.get(self.pickLook(nodes, endsWithComma)).ends_with_comma;
        for (kept.items, 0..) |each, index| {
            const name, const slot = .{ slots.keys()[each.index], slots.values()[each.index] };
            try self.path.append(self.arena, try self.stepTo(nodes, names, name, slot));
            defer _ = self.path.pop();
            const place: Place = .{
                .containers = nodes,
                .layout = layout,
                .is_first = index == 0,
                .has_comma = index + 1 < kept.items.len or ends_with_comma,
                .shifts = shifts,
            };
            sum.add(if (is_map) name else "", switch (each.from) {
                .own => try self.copyEntry(.own, slot.own.?, place),
                .their => try self.copyEntry(.their, slot.their.?, place),
                .both => try self.mergeEntry(.{ .base = slot.base orelse &nothing, .own = slot.own.?, .their = slot.their.? }, place),
            });
        }
        const close: Three(Span) = .{
            .base = .{ .from = nodes.base.close, .to = nodes.base.end },
            .own = .{ .from = nodes.own.close, .to = nodes.own.end },
            .their = .{ .from = nodes.their.close, .to = nodes.their.end },
        };
        // Without entries, only a comment needs lines
        if (kept.items.len == 0 and self.isEmpty(.own, close.own) and self.isEmpty(.their, close.their)) {
            try self.copy(.own, .{ .from = close.own.to - 1, .to = close.own.to }, above.own);
        } else if (self.isEmpty(.own, close.own) and self.isEmpty(.their, close.their)) {
            try self.copy(layout, close.get(layout), above.get(layout));
        } else try self.mergeNotes(close, above);
        return sum.end();
    }

    /// What to call an entry in a message. Items are counted in the view, if it has them.
    fn stepTo(self: *Merger, nodes: Nodes, names: lists.Names, name: []const u8, slot: Slot) Error!Step {
        if (nodes.own.kind == .map) return .{ .name = name, .is_item = false };
        if (names.are_ids) return .{ .name = name, .is_item = true };
        const entries, const entry = if (slot.own) |own| .{ nodes.own.entries, own } else if (slot.their) |their| .{ nodes.their.entries, their } else .{ nodes.base.entries, slot.base.? };
        return .{ .name = try std.fmt.allocPrint(self.arena, "{d}", .{entry - entries.ptr}), .is_item = true };
    }

    /// Whether nothing is between the last entry and the bracket.
    fn isEmpty(self: *const Merger, side: Side, close: Span) bool {
        return isSpace(self.textOf(side, .{ .from = close.from, .to = close.to - 1 }));
    }

    /// The entries that both sides have, in the order of one
    fn orderOf(self: *Merger, slots: *const std.StringArrayHashMapUnmanaged(Slot), names: []const []const u8) Error![]const usize {
        var order: std.ArrayList(usize) = .empty;
        for (names) |name| {
            const index = slots.getIndex(name).?;
            if (slots.values()[index].has(.own) and slots.values()[index].has(.their)) try order.append(self.arena, index);
        }
        return order.items;
    }

    /// Whether the first entries, which are those of the start, are in another order.
    fn isNewOrder(order: []const usize, of_base: usize) bool {
        var last: usize = 0;
        for (order) |index| if (index < of_base) {
            if (index < last) return true;
            last = index;
        };
        return false;
    }

    /// Put the entries of the other side between those of `frame`, each after the one that is
    /// before it there. What is new in `frame` at the same place comes first.
    fn weave(self: *Merger, slots: *const std.StringArrayHashMapUnmanaged(Slot), frame: Side, names: lists.Names) Error![]const usize {
        const other: Side = if (frame == .own) .their else .own;
        // The next entry for each one. The last one leads to the end, and that to the first.
        const end = slots.count();
        const next = try self.arena.alloc(?usize, end + 1);
        @memset(next, null);
        var last = end;
        for (if (frame == .own) names.own else names.their) |name| {
            const index = slots.getIndex(name).?;
            next[last] = index;
            last = index;
        }
        next[last] = end;
        last = end;
        for (if (frame == .own) names.their else names.own) |name| {
            const index = slots.getIndex(name).?;
            if (next[index] == null) {
                while (next[last].? != end and !slots.values()[next[last].?].has(.base) and !slots.values()[next[last].?].has(other)) last = next[last].?;
                next[index] = next[last];
                next[last] = index;
            }
            last = index;
        }
        var order: std.ArrayList(usize) = .empty;
        var at = next[end].?;
        while (at != end) : (at = next[at].?) try order.append(self.arena, at);
        return order.items;
    }

    // --- conflicts ---

    /// Note that both sides changed the value that the path leads to.
    fn clash(self: *Merger, comptime format: []const u8, values: anytype) Error!void {
        self.conflicts += 1;
        if (self.conflicts > max_said) return;
        for (self.path.items, 0..) |step, index| {
            const is_simple = for (step.name) |letter| {
                if (letter <= ' ' or letter == '.' or letter == '"' or letter == 127) break false;
            } else step.name.len > 0;
            if (step.is_item) try self.said.append(self.arena, '[') else if (index > 0) try self.said.append(self.arena, '.');
            if (is_simple) try self.said.appendSlice(self.arena, step.name) else try self.said.print(self.arena, "{f}", .{std.json.fmt(step.name, .{})});
            if (step.is_item) try self.said.append(self.arena, ']');
        }
        try self.said.print(self.arena, "{s}" ++ format ++ "\n", .{if (self.path.items.len > 0) ": " else ""} ++ values);
    }

    fn clashInComment(self: *Merger) Error!Side {
        try self.clash("both sides changed the comment", .{});
        return .own;
    }

    /// The text of a value when it is short
    fn quote(self: *Merger, side: Side, node: *const Node) Error![]const u8 {
        const text = self.textOf(side, .{ .from = node.start, .to = node.end });
        return if (text.len <= 60 and std.mem.findScalar(u8, text, '\n') == null) text else "a longer value";
    }

    // --- the check ---

    /// Read the result and compare it with what the merge decided.
    fn check(self: *Merger, format: Format, value: Hash) Error!bool {
        var place: usize = 0;
        const made = read(self.arena, format, self.out.items, &place) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else false;
        if (made.whole.value.value != value) return false;
        // Each comment that a side added or deleted is there or gone, whatever its place is
        const Counts = struct { base: i64 = 0, own: i64 = 0, their: i64 = 0, made: i64 = 0 };
        var counts: std.AutoHashMapUnmanaged(Hash, Counts) = .empty;
        inline for (.{ "base", "own", "their", "made" }) |name| {
            const document = if (comptime std.mem.eql(u8, name, "made")) &made else @field(self.documents, name);
            for (document.comments) |comment| {
                const text = std.mem.trim(u8, document.text[comment.start..comment.end], &std.ascii.whitespace);
                @field((try counts.getOrPutValue(self.arena, tree.hashOf('c', &.{text}), .{})).value_ptr, name) += 1;
            }
        }
        var all = counts.valueIterator();
        while (all.next()) |count| {
            const own, const their, const made_new = .{ count.own - count.base, count.their - count.base, count.made - count.base };
            // Both can have done the same
            const is_same_way = own * their > 0;
            const one = if (!is_same_way) own + their else if (own > 0) @max(own, their) else @min(own, their);
            if (self.conflicts == 0 and (made_new < @min(one, own + their) or made_new > @max(one, own + their))) return false;
        }
        return true;
    }
};
const Error = Allocator.Error;

// --- tests ---

/// A merge with its result, and what it says about a conflict
pub const Case = struct { base: []const u8, own: []const u8, their: []const u8, result: ?[]const u8 = null, says: []const u8 = "" };

pub fn expectMerge(format: Format, case: Case) !void {
    var memory: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    var said: std.Io.Writer.Allocating = .init(arena);
    const result = try merge(arena, format, .{ case.base, case.own, case.their }, .{ "base", "own", "their" }, &said.writer);
    try std.testing.expectEqualStrings(case.says, said.written());
    switch (result) {
        .merged => |text| {
            try std.testing.expectEqualStrings("", case.says);
            try std.testing.expectEqualStrings(case.result.?, text);
        },
        .conflict => |text| if (case.result) |expected| try std.testing.expectEqualStrings(expected, text),
        .unreadable => try std.testing.expectEqual(null, case.result),
    }
}
