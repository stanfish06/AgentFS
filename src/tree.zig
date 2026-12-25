//! A text with named values as a tree (D13). Each value knows where it is in the text, so
//! `keys.zig` can copy the parts that it does not change.
//!
//! `json.zig` and its like read one format each, with the `Reader` from here.

const std = @import("std");
const Allocator = std.mem.Allocator;

/// `Unreadable`: the parser does not know something in the text.
pub const Error = error{ Unreadable, TooLarge } || Allocator.Error;

pub const Document = struct {
    text: []const u8,
    /// The whole text. Its value is the outermost one.
    whole: Entry,
    /// In the order of the text
    comments: []const Comment,
};

pub const Comment = struct {
    start: usize,
    end: usize,
    /// Everything up to the end of the line belongs to it
    fills_line: bool,
};

pub const Node = struct {
    kind: Kind,
    start: usize,
    /// The entries are between these two, with their white space and comments.
    open: usize,
    close: usize,
    end: usize,
    /// The same for two values that mean the same, whatever their text looks like
    value: Hash,
    entries: []const Entry = &.{},
    /// Whether a comma comes after the last entry too
    ends_with_comma: bool = false,
    /// Column of the first entry, when it has a line of its own
    column: ?usize = null,

    pub const Kind = enum { scalar, map, list };

    pub fn scalar(start: usize, end: usize, value: Hash) Node {
        return .{ .kind = .scalar, .start = start, .open = end, .close = end, .end = end, .value = value };
    }
};

/// A value with its key and all text up to the next entry. A comma can come between `stop` and
/// `rest`.
pub const Entry = struct {
    /// The key without quotes and the like. Nothing in a list.
    name: []const u8 = "",
    /// White space and comments start here
    start: usize,
    key: usize,
    value: Node,
    stop: usize,
    rest: usize,
    /// After a comment on the same line
    end: usize,
};

// --- comparing ---

pub const Hash = u128;
const SipHash = std.crypto.auth.siphash.SipHash128(1, 3);

/// `kind` keeps values apart that have the same text, such as `1` and `"1"`.
pub fn hashOf(kind: u8, parts: []const []const u8) Hash {
    var hash: SipHash = .init(&@as([16]u8, @splat(0)));
    hash.update(&.{kind});
    for (parts) |part| {
        hash.update(std.mem.asBytes(&@as(u64, part.len)));
        hash.update(part);
    }
    return hash.finalInt();
}

/// The hash of a map or a list. The order counts only in a list.
pub const Sum = struct {
    kind: Node.Kind,
    count: u64 = 0,
    total: Hash = 0,

    pub fn add(self: *Sum, name: []const u8, value: Hash) void {
        if (self.kind == .map) {
            self.total +%= hashOf('e', &.{ name, std.mem.asBytes(&value) });
        } else {
            self.total = hashOf('i', &.{ std.mem.asBytes(&self.total), std.mem.asBytes(&value) });
        }
        self.count += 1;
    }

    pub fn end(self: *const Sum) Hash {
        return hashOf(@tagName(self.kind)[0], &.{ std.mem.asBytes(&self.count), std.mem.asBytes(&self.total) });
    }
};

// --- reading ---

/// Goes through a text for a parser. The formats differ in how a comment starts, and in their
/// keys and values.
pub const Reader = struct {
    arena: Allocator,
    text: []const u8,
    /// Where it is, and after `Unreadable` what it does not know
    at: usize = 0,
    comments: std.ArrayList(Comment) = .empty,
    depth: usize = 0,
    count: usize = 0,

    /// Files from agents must not end the program with a full stack or without memory.
    const max_depth = 200;
    const max_entries = 500_000;

    pub fn peek(self: *const Reader) u8 {
        return if (self.at < self.text.len) self.text[self.at] else 0;
    }

    pub fn starts(self: *const Reader, with: []const u8) bool {
        return std.mem.startsWith(u8, self.text[self.at..], with);
    }

    /// Go over spaces and comments, also on the next lines.
    pub fn skip(self: *Reader, format: anytype) Error!void {
        while (self.at < self.text.len) switch (self.text[self.at]) {
            ' ', '\t', '\r', '\n' => self.at += 1,
            else => if (!try self.skipComment(format)) return,
        };
    }

    fn skipComment(self: *Reader, format: anytype) Error!bool {
        const start = self.at;
        const fills_line = try format.readComment(self) orelse return false;
        // Reading can come here twice
        const is_new = if (self.comments.last()) |last| last.start < start else true;
        if (is_new) try self.comments.append(self.arena, .{ .start = start, .end = self.at, .fills_line = fills_line });
        return true;
    }

    /// Go to the end of this line, without what ends it.
    pub fn toLineEnd(self: *Reader) void {
        self.at = std.mem.findScalarPos(u8, self.text, self.at, '\n') orelse self.text.len;
        if (self.at > 0 and self.text[self.at - 1] == '\r') self.at -= 1;
    }

    /// Go over comments at the end of this line. They are about what comes before them.
    fn skipLineComments(self: *Reader, format: anytype) Error!void {
        const start = self.at;
        const known = self.comments.items.len;
        var end = start;
        while (true) {
            while (self.peek() == ' ' or self.peek() == '\t') self.at += 1;
            if (!try self.skipComment(format)) break;
            end = self.at;
        }
        self.at = switch (self.peek()) {
            0, '\r', '\n', '}', ']' => end,
            else => start: {
                // They are about the next entry in this line
                self.comments.items.len = known;
                break :start start;
            },
        };
    }

    /// Read the map or list that begins here with a bracket. `format` reads keys and values.
    pub fn readContainer(self: *Reader, format: anytype) Error!Node {
        if (self.depth == max_depth) return error.Unreadable;
        self.depth += 1;
        defer self.depth -= 1;
        const start = self.at;
        const kind: Node.Kind = if (self.peek() == '{') .map else .list;
        const bracket: u8 = if (kind == .map) '}' else ']';
        self.at += 1;
        const open = self.at;
        var entries: std.ArrayList(Entry) = .empty;
        var has_comma = true;
        while (true) {
            const lead = self.at;
            try self.skip(format);
            if (self.peek() == bracket) break;
            if (!has_comma or self.at == self.text.len) return error.Unreadable;
            const key = self.at;
            const name = if (kind == .map) try format.readKey(self) else "";
            const value = try format.readValue(self);
            self.at = value.end;
            try self.skip(format);
            has_comma = self.peek() == ',';
            const stop = if (has_comma) self.at else value.end;
            self.at = stop + @intFromBool(has_comma);
            const rest = self.at;
            try self.skipLineComments(format);
            try entries.append(self.arena, .{ .name = name, .start = lead, .key = key, .value = value, .stop = stop, .rest = rest, .end = self.at });
        }
        const close = if (entries.items.len > 0) entries.last().?.end else open;
        self.at += 1;
        return self.finish(kind, .{ start, open, close, self.at }, entries.items, has_comma and entries.items.len > 0);
    }

    pub fn finish(self: *Reader, kind: Node.Kind, places: [4]usize, entries: []const Entry, ends_with_comma: bool) Error!Node {
        self.count += entries.len;
        if (self.count > max_entries) return error.TooLarge;
        var sum: Sum = .{ .kind = kind };
        for (entries) |entry| sum.add(entry.name, entry.value.value);
        if (kind == .map) {
            var names: std.StringHashMapUnmanaged(void) = .empty;
            try names.ensureTotalCapacity(self.arena, @intCast(entries.len));
            // Two values for one key can mean anything
            for (entries) |entry| if ((names.getOrPutAssumeCapacity(entry.name)).found_existing) {
                self.at = entry.key;
                return error.Unreadable;
            };
        }
        return .{
            .kind = kind,
            .start = places[0],
            .open = places[1],
            .close = places[2],
            .end = places[3],
            .value = sum.end(),
            .entries = entries,
            .ends_with_comma = ends_with_comma,
            .column = if (entries.len > 0) columnOf(self.text, entries[0].key) else null,
        };
    }

    /// Null when something else than spaces is before it in its line.
    fn columnOf(text: []const u8, at: usize) ?usize {
        const line = if (std.mem.findScalarLast(u8, text[0..at], '\n')) |end| end + 1 else 0;
        return if (std.mem.trimStart(u8, text[line..at], " ").len == 0) at - line else null;
    }
};
