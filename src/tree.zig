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

    /// Sum over the comments in a part of the text
    pub fn notesIn(self: *const Document, from: usize, to: usize) Hash {
        const first = std.sort.lowerBound(Comment, self.comments, from, struct {
            fn order(wanted: usize, comment: Comment) std.math.Order {
                return std.math.order(wanted, comment.start);
            }
        }.order);
        var sum: Hash = 0;
        for (self.comments[first..]) |comment| {
            if (comment.start >= to) break;
            sum +%= hashOf('c', &.{std.mem.trim(u8, self.text[comment.start..comment.end], &std.ascii.whitespace)});
        }
        return sum;
    }

    /// The same for two entries with the same value and comments
    pub fn sumOf(self: *const Document, entry: *const Entry) Hash {
        return entry.value.value +% self.notesIn(entry.start, entry.end);
    }
};

pub const Comment = struct {
    start: usize,
    end: usize,
    /// Everything up to the end of the line belongs to it
    fills_line: bool,
};

pub const Node = struct {
    kind: Kind,
    style: Style = .commas,
    start: usize,
    /// The entries are between these two, with their white space and comments.
    open: usize,
    close: usize,
    end: usize,
    /// The same for two values that mean the same, whatever their text looks like
    value: Hash,
    /// Of an anchor and a tag (YAML). They are a part of `value`.
    marks: Hash = 0,
    entries: []const Entry = &.{},
    /// Whether a comma comes after the last entry too
    ends_with_comma: bool = false,
    /// Column of the first entry, when it has a line of its own
    column: ?usize = null,

    pub const Kind = enum { scalar, map, list };

    /// How the entries of a map or list are kept apart
    pub const Style = enum {
        /// They are in brackets, with commas between them.
        commas,
        /// Each one has lines of its own, up to the next header (TOML).
        lines,
        /// Each one has lines of its own, and all start at the same column (YAML).
        columns,
    };

    pub fn scalar(start: usize, end: usize, value: Hash) Node {
        return .{ .kind = .scalar, .start = start, .open = end, .close = end, .end = end, .value = value };
    }
};

/// A value with its key and all text up to the next entry. A comma can come between `stop` and
/// `rest`.
pub const Entry = struct {
    /// The key as `nameOf` writes it. Nothing in a list.
    name: []const u8 = "",
    /// Whether it has a header (TOML). Then it comes after all entries that have none.
    is_section: bool = false,
    /// White space and comments start here
    start: usize,
    key: usize,
    value: Node,
    stop: usize,
    rest: usize,
    /// After a comment on the same line
    end: usize,
};

/// One way to write a key of several parts, such as `tool."a b".c`.
pub fn nameOf(arena: Allocator, parts: []const []const u8) Allocator.Error![]const u8 {
    var name: std.ArrayList(u8) = .empty;
    for (parts, 0..) |part, index| {
        const is_simple = for (part) |letter| {
            if (letter <= ' ' or letter == '.' or letter == '"' or letter == 127) break false;
        } else part.len > 0;
        if (index > 0) try name.append(arena, '.');
        if (is_simple) try name.appendSlice(arena, part) else try name.print(arena, "{f}", .{std.json.fmt(part, .{})});
    }
    return name.items;
}

/// The names above such a key, for example `a` and `a.b` for `a.b.c`
pub const NamesAbove = struct {
    name: []const u8,
    at: usize = 0,

    pub fn next(self: *NamesAbove) ?[]const u8 {
        if (self.name.len == 0) return null;
        const end = partEnd(self.name, self.at);
        if (end == self.name.len) return null;
        self.at = end + 1;
        return self.name[0..end];
    }
};

/// How many parts two names have in common at their start
pub fn sharedParts(a: []const u8, b: []const u8) usize {
    var count: usize = 0;
    var at: usize = 0;
    while (at < a.len and at < b.len) : (count += 1) {
        const end = partEnd(a, at);
        if (end != partEnd(b, at) or !std.mem.eql(u8, a[at..end], b[at..end])) break;
        at = end + 1;
    }
    return count;
}

/// Where the part of a name ends that begins at `from`. A part in quotes can have dots.
pub fn partEnd(name: []const u8, from: usize) usize {
    var at = from;
    if (at < name.len and name[at] == '"') {
        at += 1;
        while (name[at] != '"') at += if (name[at] == '\\') 2 else 1;
    }
    return std.mem.findScalarPos(u8, name, at, '.') orelse name.len;
}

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

/// The hash of null
pub const no_value = hashOf('n', &.{"null"});

/// The hash of a value with an anchor or a tag
pub fn withMarks(value: Hash, marks: Hash) Hash {
    return if (marks == 0) value else hashOf('m', &.{ std.mem.asBytes(&marks), std.mem.asBytes(&value) });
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
    pub const max_depth = 200;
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
    pub fn skipLineComments(self: *Reader, format: anytype) Error!void {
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

    /// Where the text before a key begins that is about it. Comments with an empty line after
    /// them are about what comes before.
    pub fn leadOf(self: *const Reader, from: usize, key: usize) usize {
        var below = key;
        var count = self.comments.items.len;
        while (count > 0 and self.comments.items[count - 1].start >= from) : (count -= 1) {
            const comment = self.comments.items[count - 1];
            if (std.mem.countScalar(u8, self.text[comment.end..below], '\n') > 1) return comment.end;
            below = comment.start;
        }
        return from;
    }

    /// Read an escape such as `\n` or `\u00e9`, and add what it stands for to `out`. `known` has
    /// the letters that can follow the backslash.
    pub fn readEscape(self: *Reader, out: *std.ArrayList(u8), known: []const u8) Error!void {
        const letter = if (self.at + 1 < self.text.len) self.text[self.at + 1] else 0;
        if (letter == 0 or std.mem.findScalar(u8, known, letter) == null) return error.Unreadable;
        self.at += 2;
        const digits = self.text[self.at..@min(self.text.len, self.at + @as(usize, switch (letter) {
            'x' => 2,
            'u' => 4,
            'U' => 8,
            else => 0,
        }))];
        var code: u32 = switch (letter) {
            '0', 'x', 'u', 'U' => 0,
            'a' => 7,
            'b' => 8,
            't' => 9,
            'n' => 10,
            'v' => 11,
            'f' => 12,
            'r' => 13,
            'e' => 27,
            'N' => 0x85,
            '_' => 0xa0,
            'L' => 0x2028,
            'P' => 0x2029,
            else => letter,
        };
        for (digits) |digit| code = code *% 16 + (std.fmt.charToDigit(digit, 16) catch return error.Unreadable);
        self.at += digits.len;
        var bytes: [4]u8 = undefined;
        const count = std.unicode.utf8Encode(std.math.cast(u21, code) orelse return error.Unreadable, &bytes) catch return error.Unreadable;
        try out.appendSlice(self.arena, bytes[0..count]);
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
        var node = try self.finish(kind, .{ start, open, close, self.at }, entries.items);
        node.ends_with_comma = has_comma and entries.items.len > 0;
        return node;
    }

    /// Put the entries of a map or list together. `places` are its start, `open`, `close` and end.
    pub fn finish(self: *Reader, kind: Node.Kind, places: [4]usize, entries: []const Entry) Error!Node {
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
            .column = if (entries.len > 0) columnOf(self.text, entries[0].key) else null,
        };
    }

    /// Null when something else than spaces is before it in its line. Looks at no more than
    /// these, because a whole file can be one line.
    pub fn columnOf(text: []const u8, at: usize) ?usize {
        const line = std.mem.trimEnd(u8, text[0..at], " ").len;
        return if (line == 0 or text[line - 1] == '\n') at - line else null;
    }
};
