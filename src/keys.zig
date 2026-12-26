//! Merges two versions of a file with named values (D13).
//!
//! Goes down the trees of the three versions only where both sides changed something, and
//! copies all other text as it is. So comments, order and spacing stay. At the end it reads its
//! own result, which has to say what the merge decided.

const std = @import("std");
const json = @import("json.zig");
const lists = @import("lists.zig");
const steps = @import("steps.zig");
const tables = @import("tables.zig");
const toml = @import("toml.zig");
const tree = @import("tree.zig");
const yaml = @import("yaml.zig");
const Allocator = std.mem.Allocator;
const Document = tree.Document;
const Entry = tree.Entry;
const Hash = tree.Hash;
const Node = tree.Node;

pub const command = "merge-keys";
pub const Format = enum { json, toml, yaml };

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
        .toml => toml.read(&reader),
        .yaml => yaml.read(&reader),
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
    /// Set for the merge of a table with a header (TOML)
    table: ?struct { name: []const u8, broken: *const NameSet } = null,
    /// Whether both sides deleted the same entry
    has_deleted_twice: bool = false,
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

    fn notesIn(self: *const Merger, side: Side, span: Span) Hash {
        return self.documents.get(side).notesIn(span.from, span.to);
    }

    fn sameValue(self: *const Merger, side_a: Side, a: *const Node, side_b: Side, b: *const Node) bool {
        return a.value == b.value and
            self.notesIn(side_a, .{ .from = a.start, .to = a.end }) == self.notesIn(side_b, .{ .from = b.start, .to = b.end });
    }

    fn sameEntry(self: *const Merger, side_a: Side, a: *const Entry, side_b: Side, b: *const Entry) bool {
        return self.documents.get(side_a).sumOf(a) == self.documents.get(side_b).sumOf(b);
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
        if (self.out.items.len == 0 and from > 0 and span.to < text.len) {
            // What comes first now does not need the empty lines that were before it
            const start = text.len - std.mem.trimStart(u8, text[from..], " \t\n").len;
            if (std.mem.findScalarLast(u8, text[from..@min(start, span.to)], '\n')) |line| from += line + 1;
        }
        while (std.mem.findScalarPos(u8, text[0..span.to], from, '\n')) |end| {
            try self.put(text[from .. end + 1]);
            from = end + 1;
            // The span can end before the line does. Spaces alone can be a line of a text in YAML
            const spaces = text.len - from - std.mem.trimStart(u8, text[from..], " ").len;
            const is_empty = from == text.len or text[from] == '\n' or text[from] == '\r';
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
        if (node.entries.len > 0 and node.kind == .list and node.entries[0].is_section) try self.startTable(side, &node.entries[0]);
        try self.copy(side, .{ .from = node.start, .to = node.end }, shifts.get(side));
        return node.value;
    }

    /// Copy the white space and comments before an entry. When it was first in its container and
    /// is not any more, or had a line of its own only there, the space is that of a neighbour.
    fn copyLead(self: *Merger, side: Side, entry: *const Entry, place: Place) Error!void {
        const span: Span = .{ .from = entry.start, .to = entry.key };
        const text = self.textOf(side, span);
        if (place.containers) |containers| if (containers.get(place.layout).style != .commas) {
            return self.copyLineLead(side, entry, place, containers);
        } else if (isSpace(text)) {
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

    /// The same for an entry with lines of its own. Its comments stay, whatever comes before them.
    fn copyLineLead(self: *Merger, side: Side, entry: *const Entry, place: Place, containers: Nodes) Error!void {
        // A list of tables starts with the space before its first item
        if (entry.is_section and entry.value.kind == .list) return;
        const span: Span = .{ .from = entry.start, .to = entry.key };
        const shift = place.shifts.get(side);
        const layout = containers.get(place.layout);
        if (entry.is_section and layout.kind == .list and place.is_first) {
            try self.startTable(side, entry);
            return self.copy(side, span, shift);
        }
        const space = self.lineSpace(side, entry);
        const was_first = entry.start == containers.get(side).open;
        if (!place.is_first and !was_first) return self.copy(side, span, shift);
        var from = place.layout;
        var neighbour = if (place.is_first) self.lineSpace(from, &layout.entries[0]) else self.findSpace(from, layout.entries, entry.is_section);
        if (neighbour == null and !place.is_first) {
            from = if (from == .own) .their else .own;
            neighbour = self.findSpace(from, containers.get(from).entries, entry.is_section);
        }
        const is_same = place.is_first and was_first and self.hasLine(side, space) and self.hasLine(from, neighbour);
        if (is_same or (neighbour == null and self.hasLine(side, space))) return self.copy(side, span, shift);

        const column = @as(isize, @intCast(layout.column orelse 0)) + place.shifts.get(place.layout);
        if (layout.style == .columns) {
            // It has to start at the column of the others, and the comments of a neighbour need not
            const text = if (neighbour) |known| self.textOf(from, known) else "\n";
            try self.put(text[0..if (std.mem.findScalarLast(u8, text, '\n')) |line| line + 1 else 0]);
            const line = if (std.mem.findScalarLast(u8, self.out.items, '\n')) |end| end + 1 else 0;
            try self.out.appendNTimes(self.arena, ' ', @as(usize, @intCast(@max(0, column))) -| (self.out.items.len - line));
        } else if (neighbour) |known| {
            try self.copy(from, known, place.shifts.get(from));
        } else if (!place.is_first) {
            try self.put(if (entry.is_section) "\n\n" else "\n");
            if (!entry.is_section) try self.out.appendNTimes(self.arena, ' ', @intCast(@max(0, column)));
        }
        try self.copy(side, .{ .from = if (space) |known| known.to else entry.start, .to = entry.key }, shift);
    }

    /// Put an empty line before a table that was the first thing in its file and is not any more.
    fn startTable(self: *Merger, side: Side, item: *const Entry) Error!void {
        if (self.out.items.len > 0 and !self.hasLine(side, self.lineSpace(side, item))) try self.put("\n\n");
    }

    /// The least white space that an entry has before it which is not the first one
    fn findSpace(self: *const Merger, side: Side, entries: []const Entry, is_section: bool) ?Span {
        var found: ?Span = null;
        for (entries[@min(1, entries.len)..]) |*entry| {
            if (entry.is_section != is_section) continue;
            const space = self.lineSpace(side, entry) orelse continue;
            if (found == null or space.to - space.from < found.?.to - found.?.from) found = space;
        }
        return found;
    }

    /// The white space before an entry and its comments
    fn lineSpace(self: *const Merger, side: Side, entry: *const Entry) ?Span {
        // In a list of tables the first item has it
        if (entry.is_section and entry.value.kind == .list) return if (entry.value.entries.len > 0) self.lineSpace(side, &entry.value.entries[0]) else null;
        const text = self.textOf(side, .{ .from = entry.start, .to = entry.key });
        return .{ .from = entry.start, .to = entry.start + text.len - std.mem.trimStart(u8, text, " \t\r\n").len };
    }

    fn hasLine(self: *const Merger, side: Side, space: ?Span) bool {
        return std.mem.findScalar(u8, self.textOf(side, space orelse return false), '\n') != null;
    }

    /// The white space before the first entry of a container or before the others, without
    /// comments and empty lines
    fn spaceIn(self: *const Merger, side: Side, node: *const Node, is_first: bool) ?Span {
        const entry = node.entries[if (is_first or self.hasLines(side, node).?) 0 else if (node.entries.len > 1) 1 else return null];
        const text = self.textOf(side, .{ .from = entry.start, .to = entry.key });
        if (std.mem.findScalarLast(u8, text, '\n')) |line| return .{ .from = entry.start + line, .to = entry.key };
        return .{ .from = entry.start + std.mem.trimEnd(u8, text, " \t").len, .to = entry.key };
    }

    /// Whether the first entry has a line of its own. Null when there is none.
    fn hasLines(self: *const Merger, side: Side, node: *const Node) ?bool {
        if (node.entries.len == 0) return null;
        // In YAML it can be in the line of a dash
        if (node.style == .columns) return self.hasLine(side, self.lineSpace(side, &node.entries[0]));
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
        const shift = place.shifts.get(side);
        try self.copyLead(side, entry, place);
        try self.copy(side, .{ .from = entry.key, .to = entry.value.start }, shift);
        const value = try self.copyValue(side, &entry.value, place.shifts);
        try self.copy(side, .{ .from = entry.value.end, .to = entry.stop }, shift);
        if (place.has_comma) try self.put(",");
        try self.copy(side, .{ .from = entry.rest, .to = entry.end }, shift);
        return value;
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
        const start = self.out.items.len;
        const value = try self.mergeValue(.{ .base = &base.value, .own = &own.value, .their = &their.value }, place.shifts);
        try self.mergeNotes(.{
            .base = .{ .from = base.value.end, .to = base.stop },
            .own = .{ .from = own.value.end, .to = own.stop },
            .their = .{ .from = their.value.end, .to = their.stop },
        }, place.shifts);
        if (place.has_comma) try self.put(",");
        const after: Three(Span) = .{
            .base = .{ .from = base.rest, .to = base.end },
            .own = .{ .from = own.rest, .to = own.end },
            .their = .{ .from = their.rest, .to = their.end },
        };
        // In YAML, a comment after the lines of a map or a text would be one of its last line, or a
        // part of the text. It goes to the line of the key.
        const made = std.mem.trimStart(u8, self.out.items[start..], " ");
        if (place.containers != null and made.len > 0 and std.mem.findScalar(u8, "\n|>", made[0]) != null) {
            const side = self.pickNotes(after) orelse try self.clashInComment();
            const line = std.mem.findScalarPos(u8, self.out.items, start, '\n') orelse self.out.items.len;
            try self.out.insertSlice(self.arena, line, self.textOf(side, after.get(side)));
        } else try self.mergeNotes(after, place.shifts);
        return value;
    }

    fn mergeNotes(self: *Merger, spans: Three(Span), shifts: Shifts) Error!void {
        const side = self.pickNotes(spans) orelse try self.clashInComment();
        try self.copy(side, spans.get(side), shifts.get(side));
    }

    fn mergeValue(self: *Merger, versions: Nodes, shifts: Shifts) Error!Hash {
        const own, const their = .{ versions.own, versions.their };
        // Two maps in the place of null are like two new ones
        const is_new = versions.base.value == tree.no_value and own.kind == .map and their.kind == .map;
        const base = if (is_new) &nothing.value else versions.base;
        const nodes: Nodes = .{ .base = base, .own = own, .their = their };
        // Some of the changes in a table can be among those that do not fit
        const is_whole = if (self.table) |table| table.broken.count() == 0 else true;
        // In YAML a value can have no text, like what is not there
        if (is_whole and base.value != nothing.value.value) if (self.pickText(.{
            .base = .{ .from = base.start, .to = base.end },
            .own = .{ .from = own.start, .to = own.end },
            .their = .{ .from = their.start, .to = their.end },
        })) |side| return self.copyValue(side, nodes.get(side), shifts);
        var why: ?[]const u8 = null;
        // In YAML it has brackets when it is empty
        const is_alike = own.style == their.style or own.entries.len == 0 or their.entries.len == 0;
        if (base.kind == own.kind and own.kind == their.kind and is_alike) switch (own.kind) {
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

        fn get(self: Slot, side: Side) ?*const Entry {
            return switch (side) {
                inline else => |known| @field(self, @tagName(known)),
            };
        }

        /// The key, and nothing for an item of a list
        fn name(self: Slot) []const u8 {
            return (self.own orelse self.their orelse self.base.?).name;
        }
    };
    const Slots = std.StringArrayHashMapUnmanaged(Slot);
    const NameSet = std.StringHashMapUnmanaged(void);
    const From = enum { own, their, both };
    const Kept = struct { index: usize, from: From, is_section: bool };

    /// In the place of the common start when both sides added an entry. So two new maps with the
    /// same key are merged as well. No value is the same as this one, not even an empty map.
    const nothing: Entry = .{
        .start = 0,
        .key = 0,
        .value = .{ .kind = .map, .start = 0, .open = 0, .close = 0, .end = 0, .value = 0 },
        .stop = 0,
        .rest = 0,
        .end = 0,
    };
    const no_items = (tree.Sum{ .kind = .list }).end();

    fn mergeEntries(self: *Merger, nodes: Nodes, names: lists.Names, above: Shifts) Error!Hash {
        const is_map = nodes.own.kind == .map;
        // Those of the start come first, so their place here says their order there
        var slots: Slots = .empty;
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
        const order = try self.weave(&slots, frame, names, nodes.base.entries.len);

        // Names in a table are known by the table around it, and here is where it comes from
        const table = self.table;
        self.table = null;
        var clashing: NameSet = .empty;
        if (is_map and table == null) try self.findClashes(nodes, &clashing);
        const broken = if (table) |known| known.broken else &clashing;
        var kept: std.ArrayList(Kept) = .empty;
        for (order) |index| {
            const name, const slot = .{ slots.keys()[index], slots.values()[index] };
            try self.path.append(self.arena, try self.stepTo(nodes, names, name, slot));
            defer _ = self.path.pop();
            const is_broken = broken.count() > 0 and isBroken(broken, if (table) |known| try std.mem.concat(self.arena, u8, &.{ known.name, ".", name }) else name);
            const from: From = if (!is_broken) try self.pickEntry(slot) orelse continue else if (slot.own != null) .own else continue;
            const entry = if (from == .their) slot.their.? else slot.own.?;
            try kept.append(self.arena, .{ .index = index, .from = from, .is_section = entry.is_section });
        }
        try self.checkIds(nodes, names, &slots, kept.items);
        // In TOML, a key after the header of the next table belongs to that one
        std.mem.sort(Kept, kept.items, {}, struct {
            fn isBefore(_: void, a: Kept, b: Kept) bool {
                return !a.is_section and b.is_section;
            }
        }.isBefore);

        // Both sides can have moved the lines of the whole map
        const layout = self.pickLook(nodes, hasLines);
        const style = nodes.get(layout).style;
        var shifts = above;
        if (nodes.own.column) |own_column| if (nodes.their.column) |their_column| {
            const columns: Shifts = .{ .own = @intCast(own_column), .their = @intCast(their_column) };
            const column = columns.get(layout) + above.get(layout);
            shifts = .{ .own = column - columns.own, .their = column - columns.their };
        };
        // In YAML a map or list without entries needs brackets
        const is_empty = style == .columns and kept.items.len == 0;
        const is_whole = self.path.items.len == 0;
        if (is_empty and !is_whole) try self.put(if (is_map) " {}" else " []");
        const open: Three(Span) = .{
            .base = .{ .from = nodes.base.start, .to = nodes.base.open },
            .own = .{ .from = nodes.own.start, .to = nodes.own.open },
            .their = .{ .from = nodes.their.start, .to = nodes.their.open },
        };
        const has_one_style = nodes.own.style == nodes.their.style;
        if (has_one_style) try self.mergeNotes(open, above) else try self.copy(layout, open.get(layout), above.get(layout));
        if (is_empty and is_whole) {
            if (self.out.items.len > 0) try self.put("\n");
            try self.put(if (is_map) "{}" else "[]");
        }
        var sum: tree.Sum = .{ .kind = nodes.own.kind };
        const has_commas = style == .commas;
        const ends_with_comma = nodes.get(self.pickLook(nodes, endsWithComma)).ends_with_comma;
        for (kept.items, 0..) |each, index| {
            const name, const slot = .{ slots.keys()[each.index], slots.values()[each.index] };
            try self.path.append(self.arena, try self.stepTo(nodes, names, name, slot));
            defer _ = self.path.pop();
            const place: Place = .{
                .containers = nodes,
                .layout = layout,
                .is_first = index == 0,
                .has_comma = has_commas and (index + 1 < kept.items.len or ends_with_comma),
                .shifts = shifts,
            };
            self.table = if (each.is_section and is_map) .{ .name = name, .broken = broken } else null;
            defer self.table = null;
            const value = switch (each.from) {
                .own => try self.copyEntry(.own, slot.own.?, place),
                .their => try self.copyEntry(.their, slot.their.?, place),
                .both => try self.mergeEntry(.{ .base = slot.base orelse &nothing, .own = slot.own.?, .their = slot.their.? }, place),
            };
            // A list of tables with headers is not there without any
            if (!each.is_section or value != no_items) sum.add(if (is_map) name else "", value);
        }
        const close: Three(Span) = .{
            .base = .{ .from = nodes.base.close, .to = nodes.base.end },
            .own = .{ .from = nodes.own.close, .to = nodes.own.end },
            .their = .{ .from = nodes.their.close, .to = nodes.their.end },
        };
        if (!has_one_style) {
            try self.copy(layout, close.get(layout), shifts.get(layout));
        } else if (!has_commas) {
            try self.mergeNotes(close, shifts);
        } else if (kept.items.len == 0 and self.isEmpty(.own, close.own) and self.isEmpty(.their, close.their)) {
            // Without entries, only a comment needs lines
            try self.copy(.own, .{ .from = close.own.to - 1, .to = close.own.to }, above.own);
        } else if (self.isEmpty(.own, close.own) and self.isEmpty(.their, close.their)) {
            try self.copy(layout, close.get(layout), above.get(layout));
        } else try self.mergeNotes(close, above);
        return tree.withMarks(sum.end(), try self.mergeMarks(nodes));
    }

    /// Report two items with the same id, which can be there when a side gave ids to other items.
    fn checkIds(self: *Merger, nodes: Nodes, names: lists.Names, slots: *const Slots, kept: []const Kept) Error!void {
        for (names.given_anew) |ids| {
            var seen: NameSet = .empty;
            for (kept) |each| {
                const slot = slots.values()[each.index];
                const own = if (slot.own) |entry| ids.own[entry - nodes.own.entries.ptr] else "";
                const their = if (slot.their) |entry| ids.their[entry - nodes.their.entries.ptr] else "";
                const is_same = if (slot.base) |entry| std.mem.eql(u8, ids.base[entry - nodes.base.entries.ptr], own) else false;
                const id = if (each.from == .their or (each.from == .both and is_same)) their else own;
                if ((try seen.getOrPut(self.arena, id)).found_existing) return self.clash("two items would have {s}", .{id});
            }
        }
    }

    /// The anchor and the tag that a map or list gets
    fn mergeMarks(self: *Merger, nodes: Nodes) Error!Hash {
        const base, const own, const their = .{ nodes.base.marks, nodes.own.marks, nodes.their.marks };
        if (own == their or their == base) return own;
        if (own == base) return their;
        try self.clash("both sides changed the anchor or the tag", .{});
        return own;
    }

    /// Add the names of all tables whose changes do not fit together. What the view has there stays.
    fn findClashes(self: *Merger, nodes: Nodes, clashing: *NameSet) Error!void {
        const documents = .{ self.documents.base, self.documents.own, self.documents.their };
        for (try tables.findClashes(self.arena, documents, .{ nodes.base, nodes.own, nodes.their })) |each| {
            try clashing.put(self.arena, each.name, {});
            try self.path.append(self.arena, .{ .name = each.name, .is_item = false });
            defer _ = self.path.pop();
            const own, const their = .{ each.own, each.their };
            if (own.what == .nothing or their.what == .nothing) {
                try self.clash("{s} in {s}, {s} in {s}", .{ if (own.what == .nothing) "deleted" else "changed", self.labels[1], if (their.what == .nothing) "deleted" else "changed", self.labels[2] });
            } else if (own.isTable() and their.isTable()) {
                try self.clash("both sides made it a table", .{});
            } else try self.clash("{s} in {s}, {s} in {s}", .{ try self.describe(.own, own), self.labels[1], try self.describe(.their, their), self.labels[2] });
        }
    }

    fn describe(self: *Merger, side: Side, cell: tables.Cell) Error![]const u8 {
        return switch (cell.what) {
            .nothing, .space, .table => "a table",
            .list => "a list of tables",
            .value => self.quote(side, &cell.entry.?.value),
        };
    }

    /// The side that an entry comes from, or null when it goes.
    fn pickEntry(self: *Merger, slot: Slot) Error!?From {
        const own_label, const their_label = .{ self.labels[1], self.labels[2] };
        if (slot.own) |own| if (slot.their) |their| {
            if (own.is_section == their.is_section and (!own.is_section or own.value.kind == their.value.kind)) return .both;
            // A table with a header, a list of these and an inline one have no parts in common, but
            // only one side has changed it
            return if (self.sameEntry(.own, own, .base, slot.base orelse return .own)) .their else .own;
        };
        if (slot.own) |own| {
            if (self.sameEntry(.own, own, .base, slot.base orelse return .own)) return null;
            try self.clash("changed in {s}, deleted in {s}", .{ own_label, their_label });
            return .own;
        }
        const their = slot.their orelse {
            self.has_deleted_twice = true;
            return null;
        };
        if (!self.sameEntry(.their, their, .base, slot.base orelse return .their)) try self.clash("deleted in {s}, changed in {s}", .{ own_label, their_label });
        return null;
    }

    fn isBroken(broken: *const NameSet, name: []const u8) bool {
        var names: tree.NamesAbove = .{ .name = name };
        while (names.next()) |above| if (broken.contains(above)) return true;
        return broken.contains(name);
    }

    /// What to call an entry in a message. Items are counted in the view, if it has them.
    fn stepTo(self: *Merger, nodes: Nodes, names: lists.Names, name: []const u8, slot: Slot) Error!Step {
        if (nodes.own.kind == .map) return .{ .name = name, .is_item = false };
        if (names.are_ids) return .{ .name = try tree.nameOf(self.arena, &.{name}), .is_item = true };
        const entries, const entry = if (slot.own) |own| .{ nodes.own.entries, own } else if (slot.their) |their| .{ nodes.their.entries, their } else .{ nodes.base.entries, slot.base.? };
        return .{ .name = try std.fmt.allocPrint(self.arena, "{d}", .{entry - entries.ptr}), .is_item = true };
    }

    /// Whether nothing is between the last entry and the bracket.
    fn isEmpty(self: *const Merger, side: Side, close: Span) bool {
        return isSpace(self.textOf(side, .{ .from = close.from, .to = close.to - 1 }));
    }

    /// The entries that both sides have, in the order of one
    fn orderOf(self: *Merger, slots: *const Slots, names: []const []const u8) Error![]const usize {
        var order: std.ArrayList(usize) = .empty;
        for (names) |name| {
            const index = slots.getIndex(name).?;
            if (slots.values()[index].own != null and slots.values()[index].their != null) try order.append(self.arena, index);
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

    /// The order of all entries, also of those that somebody deleted. The entries of the start
    /// come as in `frame`. New ones come in the place of those that their side deleted there, or
    /// else after the one before them. At one place, those of `frame` are first. But names such as
    /// `a.b` and `a.c` stay next to each other.
    fn weave(self: *Merger, slots: *const Slots, frame: Side, names: lists.Names, of_base: usize) Error![]const usize {
        const frame_names, const other_names = if (frame == .own) .{ names.own, names.their } else .{ names.their, names.own };
        const end = slots.count();
        const next = try self.arena.alloc(?usize, end + 1);
        @memset(next, null);
        const replaced = try self.arena.alloc(?usize, end + 1);
        @memset(replaced, null);
        const chain: Chain = .{ .slots = slots, .next = next, .replaced = replaced };

        var last = end;
        for (0..frame_names.len + 1) |n| {
            const kept = if (n == 0) end else slots.getIndex(frame_names[n - 1]).?;
            if (kept != end and kept >= of_base) continue;
            // What the frame deleted stays after the one before it
            var index = if (kept == end) 0 else kept;
            while (index < of_base and (index == kept or slots.values()[index].get(frame) == null)) : (index += 1) {
                next[last] = index;
                last = index;
            }
        }
        next[last] = end;
        try chain.add(self.arena, frame, frame_names, true);
        try chain.add(self.arena, if (frame == .own) .their else .own, other_names, false);

        var order: std.ArrayList(usize) = .empty;
        var at = next[end].?;
        while (at != end) : (at = next[at].?) try order.append(self.arena, at);
        return order.items;
    }

    /// Entries in an order that is not finished yet
    const Chain = struct {
        slots: *const Slots,
        /// The next entry for each one. The last one leads to the end, and that to the first.
        next: []?usize,
        /// For a new entry, the one of the start in whose place it is
        replaced: []?usize,

        /// Add the new entries of a side.
        fn add(self: Chain, arena: Allocator, side: Side, names: []const []const u8, is_frame: bool) Error!void {
            const all, const end = .{ self.slots.values(), self.slots.count() };
            var before = end;
            var from: usize = 0;
            while (true) {
                // The new ones after `before`, up to one that is here already
                const to = for (names[from..], from..) |name, n| {
                    if (self.next[self.slots.getIndex(name).?] != null) break n;
                } else names.len;
                // and what the side deleted there
                var deleted: std.ArrayList(usize) = .empty;
                var at = self.next[before].?;
                while (at != end and all[at].get(side) == null) : (at = self.next[at].?) {
                    if (all[at].base != null) try deleted.append(arena, at);
                }
                var last = before;
                for (names[from..to], 0..) |name, n| {
                    const index = self.slots.getIndex(name).?;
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
                if (to == names.len) return;
                before = self.slots.getIndex(names[to]).?;
                from = to + 1;
            }
        }

        /// The entry to put a new one of the other side after, from `before` on.
        fn findPlace(self: Chain, before: usize, new: usize, other: Side) usize {
            const all, const end = .{ self.slots.values(), self.slots.count() };
            // After the new ones that are here, or after those of them whose names are more like it
            const shared = self.sharedParts(before, new);
            var most = shared;
            var place = before;
            var at = self.next[before].?;
            while (at != end and all[at].base == null) : (at = self.next[at].?) {
                // Not past one that comes later on the other side. Its entries are in one array.
                if (all[at].get(other)) |known| if (@intFromPtr(known) > @intFromPtr(all[new].get(other).?)) break;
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

        /// How many parts the keys of two entries have in common at the start
        fn sharedParts(self: Chain, a: usize, b: usize) usize {
            const all = self.slots.values();
            return if (a == all.len or b == all.len) 0 else tree.sharedParts(all[a].name(), all[b].name());
        }
    };

    // --- conflicts ---

    /// Note that both sides changed the value that the path leads to.
    fn clash(self: *Merger, comptime format: []const u8, values: anytype) Error!void {
        self.conflicts += 1;
        if (self.conflicts > max_said) return;
        for (self.path.items, 0..) |step, index| {
            if (step.is_item) try self.said.append(self.arena, '[') else if (index > 0) try self.said.append(self.arena, '.');
            try self.said.appendSlice(self.arena, step.name);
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
        const text = std.mem.trim(u8, self.textOf(side, .{ .from = node.start, .to = node.end }), " \n");
        if (text.len == 0) return "nothing";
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
            // Each side can have left it at another entry in the place of the old one
            const extra = if (self.has_deleted_twice) count.base else 0;
            if (self.conflicts == 0 and (made_new < @min(one, own + their) or made_new > @max(one, own + their + extra))) return false;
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
