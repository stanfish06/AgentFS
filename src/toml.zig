//! Reads TOML for `keys.zig`.
//!
//! A table under a header is a map whose entries have lines of their own. It is an entry of the
//! whole file, or of the item of `[[a]]` that it belongs to, and its name is all of the path.
//! So `[a]` and `[a.b]` are two entries next to each other, as in the text.

const std = @import("std");
const tree = @import("tree.zig");
const Allocator = std.mem.Allocator;
const Error = tree.Error;
const Reader = tree.Reader;

pub fn read(reader: *Reader) Error!tree.Entry {
    if (reader.starts("\u{feff}")) reader.at = 3;
    var toml: Toml = .{ .top = try Table.make(reader.arena, .header) };
    toml.table = toml.top;
    try toml.open.append(reader.arena, .{ .kind = .map, .path = &.{}, .lead = 0, .key = 0, .from = reader.at });
    while (true) {
        try reader.skip(&toml);
        const last = toml.open.lastPtr().?;
        const key = reader.at;
        if (key == reader.text.len) break;
        if (toml.open.items.len == 1 and last.entries.items.len == 0) last.from = reader.leadOf(last.from, key);
        if (reader.peek() == '[') {
            try toml.readHeader(reader);
            continue;
        }
        const name = try toml.readKey(reader);
        const value = try toml.readValue(reader);
        reader.at = value.end;
        const end = try toml.readLineEnd(reader);
        try last.entries.append(reader.arena, .{ .name = name, .start = last.end(), .key = key, .value = value, .stop = value.end, .rest = value.end, .end = end });
    }
    // Comments at the end belong to the last table
    var end = toml.open.last().?.end();
    if (reader.comments.last()) |comment| end = @max(end, comment.end);
    while (toml.open.items.len > 1) try toml.close(reader, end);
    const all = toml.open.items[0];
    const value = try reader.finish(.map, .{ 0, all.from, all.end(), reader.text.len }, all.entries.items);
    return .{ .start = 0, .key = 0, .value = withLines(value), .stop = value.end, .rest = value.end, .end = value.end };
}

fn withLines(node: tree.Node) tree.Node {
    var changed = node;
    changed.style = .lines;
    return changed;
}

/// A table or a list of tables whose entries are still being read
const Open = struct {
    kind: tree.Node.Kind,
    path: []const []const u8,
    name: []const u8 = "",
    is_item: bool = false,
    lead: usize,
    key: usize,
    /// The entries start here
    from: usize,
    entries: std.ArrayList(tree.Entry) = .empty,

    fn end(self: *const Open) usize {
        return if (self.entries.last()) |entry| entry.end else self.from;
    }

    /// Whether the header of another table can be in it
    fn isAround(self: *const Open, path: []const []const u8) bool {
        const is_scope = self.is_item or self.path.len == 0;
        return is_scope and self.path.len < path.len and isPath(self.path, path[0..self.path.len]);
    }
};

const Toml = struct {
    open: std.ArrayList(Open) = .empty,
    /// The tables of the whole file, and the one that gets the next key
    top: *Table,
    table: *Table = undefined,

    // --- what `Reader` calls ---

    pub fn readComment(_: *Toml, reader: *Reader) Error!?bool {
        if (reader.peek() != '#') return null;
        reader.toLineEnd();
        return true;
    }

    /// Read a key and the equals sign.
    pub fn readKey(self: *Toml, reader: *Reader) Error![]const u8 {
        const start = reader.at;
        const parts = try readParts(reader);
        if (reader.peek() != '=') return error.Unreadable;
        self.table.define(reader.arena, parts) catch |err| {
            reader.at = start;
            return err;
        };
        reader.at += 1;
        skipSpaces(reader);
        return tree.nameOf(reader.arena, parts);
    }

    pub fn readValue(self: *Toml, reader: *Reader) Error!tree.Node {
        const start = reader.at;
        switch (reader.peek()) {
            '[' => return reader.readContainer(self),
            '{' => {
                const outer = self.table;
                defer self.table = outer;
                self.table = try Table.make(reader.arena, .header);
                return reader.readContainer(self);
            },
            '"', '\'' => {
                const text = try readString(reader);
                return .scalar(start, reader.at, tree.hashOf('s', &.{text}));
            },
            else => {
                readWord(reader);
                // A date and its time can have a space between them
                const is_date = reader.at - start == 10 and reader.text[start + 4] == '-';
                if (is_date and reader.at + 1 < reader.text.len and reader.peek() == ' ' and std.ascii.isDigit(reader.text[reader.at + 1])) {
                    reader.at += 1;
                    readWord(reader);
                }
                const word = reader.text[start..reader.at];
                if (!isWord(word)) {
                    reader.at = start;
                    return error.Unreadable;
                }
                return .scalar(start, reader.at, tree.hashOf('n', &.{word}));
            },
        }
    }

    // --- tables ---

    /// Read `[a.b]` or `[[a.b]]` and open its table.
    fn readHeader(self: *Toml, reader: *Reader) Error!void {
        const arena = reader.arena;
        const key = reader.at;
        const lead = reader.leadOf(self.open.last().?.end(), key);
        const is_item = reader.starts("[[");
        reader.at += if (is_item) 2 else 1;
        skipSpaces(reader);
        const path = try readParts(reader);
        if (!reader.starts(if (is_item) "]]" else "]")) return error.Unreadable;
        reader.at += if (is_item) 2 else 1;
        const from = try self.readLineEnd(reader);

        errdefer reader.at = key;
        self.table, const of_item = try self.top.enter(arena, path, is_item);
        while (true) {
            const last = self.open.lastPtr().?;
            if (last.isAround(path) or (is_item and last.kind == .list and isPath(last.path, path))) break;
            try self.close(reader, lead);
        }
        const goes_on = self.open.last().?.kind == .list;
        const around = self.open.items[self.open.items.len - @as(usize, if (goes_on) 2 else 1)];
        // It can belong to an item further up, with other tables in between
        if (around.path.len != of_item or self.open.items.len >= Reader.max_depth) return error.Unreadable;
        const name = try tree.nameOf(arena, path[around.path.len..]);
        if (is_item and !goes_on) try self.open.append(arena, .{ .kind = .list, .path = path, .name = name, .lead = lead, .key = lead, .from = lead });
        try self.open.append(arena, .{ .kind = .map, .path = path, .name = if (is_item) "" else name, .is_item = is_item, .lead = lead, .key = key, .from = from });
    }

    /// Close the last open table or list. It has all text up to `end`.
    fn close(self: *Toml, reader: *Reader, end: usize) Error!void {
        const last = self.open.pop().?;
        const value = try reader.finish(last.kind, .{ last.from, last.from, last.end(), end }, last.entries.items);
        try self.open.lastPtr().?.entries.append(reader.arena, .{
            .name = last.name,
            .is_section = true,
            .start = last.lead,
            .key = last.key,
            .value = withLines(value),
            .stop = end,
            .rest = end,
            .end = end,
        });
    }

    /// Go over a comment to the end of the line. Returns the end of the comment.
    fn readLineEnd(self: *Toml, reader: *Reader) Error!usize {
        try reader.skipLineComments(self);
        const end = reader.at;
        skipSpaces(reader);
        if (reader.at < reader.text.len and reader.peek() != '\n' and reader.peek() != '\r') return error.Unreadable;
        return end;
    }
};

/// What a name stands for, to find names that are there twice
const Table = struct {
    kind: Kind,
    inside: std.StringHashMapUnmanaged(*Table) = .empty,
    /// The last item of a list of tables
    last: ?*Table = null,

    const Kind = enum {
        /// Only named as a part of a longer header
        implied,
        header,
        /// Made by a key such as `a.b`
        dotted,
        items,
        value,
    };

    fn make(arena: Allocator, kind: Kind) Error!*Table {
        const table = try arena.create(Table);
        table.* = .{ .kind = kind };
        return table;
    }

    /// Note a key. The parts before the last one are tables that only such keys make.
    fn define(self: *Table, arena: Allocator, parts: []const []const u8) Error!void {
        var table = self;
        for (parts, 1..) |part, count| {
            const known = try table.inside.getOrPut(arena, part);
            const is_last = count == parts.len;
            if (!known.found_existing) known.value_ptr.* = try make(arena, if (is_last) .value else .dotted);
            table = known.value_ptr.*;
            if (known.found_existing and (is_last or table.kind != .dotted)) return error.Unreadable;
        }
    }

    /// Note a header. Returns its table, and how many parts of the path lead to the item that it
    /// belongs to.
    fn enter(self: *Table, arena: Allocator, path: []const []const u8, is_item: bool) Error!struct { *Table, usize } {
        var table = self;
        var of_item: usize = 0;
        for (path[0 .. path.len - 1], 1..) |part, count| {
            const known = try table.inside.getOrPut(arena, part);
            if (!known.found_existing) known.value_ptr.* = try make(arena, .implied);
            table = known.value_ptr.*;
            if (table.kind == .value) return error.Unreadable;
            if (table.last) |item| {
                table = item;
                of_item = count;
            }
        }
        const known = try table.inside.getOrPut(arena, path[path.len - 1]);
        if (!known.found_existing) known.value_ptr.* = try make(arena, if (is_item) .items else .implied);
        table = known.value_ptr.*;
        if (table.kind != if (is_item) Kind.items else Kind.implied) return error.Unreadable;
        if (!is_item) {
            table.kind = .header;
            return .{ table, of_item };
        }
        table.last = try make(arena, .header);
        return .{ table.last.?, of_item };
    }
};

fn isPath(a: []const []const u8, b: []const []const u8) bool {
    if (a.len != b.len) return false;
    return for (a, b) |x, y| {
        if (!std.mem.eql(u8, x, y)) break false;
    } else true;
}

// --- keys and values ---

fn skipSpaces(reader: *Reader) void {
    while (reader.peek() == ' ' or reader.peek() == '\t') reader.at += 1;
}

/// Read a key such as `a."b c".d`, and the spaces after it.
fn readParts(reader: *Reader) Error![]const []const u8 {
    var parts: std.ArrayList([]const u8) = .empty;
    while (true) {
        const start = reader.at;
        if (reader.peek() == '"' or reader.peek() == '\'') {
            if (reader.starts("\"\"\"") or reader.starts("'''")) return error.Unreadable;
            try parts.append(reader.arena, try readString(reader));
        } else {
            while (std.ascii.isAlphanumeric(reader.peek()) or reader.peek() == '_' or reader.peek() == '-') reader.at += 1;
            if (reader.at == start) return error.Unreadable;
            try parts.append(reader.arena, reader.text[start..reader.at]);
        }
        skipSpaces(reader);
        if (parts.items.len > Reader.max_depth) return error.Unreadable;
        if (reader.peek() != '.') return parts.items;
        reader.at += 1;
        skipSpaces(reader);
    }
}

fn readWord(reader: *Reader) void {
    while (std.ascii.isAlphanumeric(reader.peek()) or (reader.peek() != 0 and std.mem.findScalar(u8, "+-._:", reader.peek()) != null)) reader.at += 1;
}

/// Whether it looks like a number, a time, true or false.
fn isWord(word: []const u8) bool {
    const number = if (word.len > 0 and (word[0] == '+' or word[0] == '-')) word[1..] else word;
    if (number.len > 0 and std.ascii.isDigit(number[0])) return true;
    return for ([_][]const u8{ "true", "false" }) |known| {
        if (std.mem.eql(u8, word, known)) break true;
    } else for ([_][]const u8{ "inf", "nan" }) |known| {
        if (std.mem.eql(u8, number, known)) break true;
    } else false;
}

/// Read a string and return what it stands for.
fn readString(reader: *Reader) Error![]const u8 {
    const start = reader.at;
    errdefer reader.at = start;
    const quote = reader.peek();
    const has_lines = reader.starts(&.{ quote, quote, quote });
    reader.at += if (has_lines) 3 else 1;
    // A line end right after the quotes does not count
    if (has_lines and reader.peek() == '\n') reader.at += 1;
    var text: std.ArrayList(u8) = .empty;
    while (reader.at < reader.text.len) {
        const letter = reader.peek();
        if (letter == quote) {
            var count: usize = 1;
            // Up to two quotes before the last three belong to the text
            while (has_lines and count < 5 and reader.at + count < reader.text.len and reader.text[reader.at + count] == quote) count += 1;
            reader.at += count;
            const is_end = !has_lines or count >= 3;
            try text.appendNTimes(reader.arena, quote, if (!has_lines) 0 else if (is_end) count - 3 else count);
            if (is_end) return text.items;
        } else if (letter == '\\' and quote == '"') {
            // At the end of a line it joins it with the next one that has text
            const rest = std.mem.trimStart(u8, reader.text[reader.at + 1 ..], " \t");
            if (has_lines and rest.len > 0 and rest[0] == '\n') {
                reader.at = reader.text.len - std.mem.trimStart(u8, rest, " \t\r\n").len;
            } else try reader.readEscape(&text, "btnfre\"\\xuU");
        } else {
            if (letter == '\n' and !has_lines) break;
            try text.append(reader.arena, letter);
            reader.at += 1;
        }
    }
    return error.Unreadable;
}

test "merge" {
    const keys = @import("keys.zig");
    for ([_]keys.Case{
        // Both add a dependency and a table
        .{
            .base =
            \\# The manifest
            \\
            \\[package]
            \\name = "app" # as in the shop
            \\version = "0.1.0"
            \\
            \\[dependencies]
            \\anyhow = "1.0"
            \\serde = { version = "1.0", features = ["derive"] }
            \\
            \\[profile.release]
            \\lto = true
            \\
            ,
            .own =
            \\# The manifest
            \\
            \\[package]
            \\name = "app" # as in the shop
            \\version = "0.2.0"
            \\
            \\[dependencies]
            \\anyhow = "1.0"
            \\serde = { version = "1.0", features = ["derive"] }
            \\tokio = "1.0"
            \\
            \\[dev-dependencies]
            \\insta = "1.0"
            \\
            \\[profile.release]
            \\lto = true
            \\
            ,
            .their =
            \\# The manifest
            \\
            \\[package]
            \\name = "app" # as in the shop
            \\version = "0.1.0"
            \\edition = "2024"
            \\
            \\[dependencies]
            \\anyhow = "1.0"
            \\serde = { version = "1.0", features = ["derive", "rc"] }
            \\# For the log
            \\tracing = "0.1"
            \\
            \\[features]
            \\color = []
            \\
            \\[profile.release]
            \\lto = "thin"
            \\
            ,
            .result =
            \\# The manifest
            \\
            \\[package]
            \\name = "app" # as in the shop
            \\version = "0.2.0"
            \\edition = "2024"
            \\
            \\[dependencies]
            \\anyhow = "1.0"
            \\serde = { version = "1.0", features = ["derive", "rc"] }
            \\tokio = "1.0"
            \\# For the log
            \\tracing = "0.1"
            \\
            \\[dev-dependencies]
            \\insta = "1.0"
            \\
            \\[features]
            \\color = []
            \\
            \\[profile.release]
            \\lto = "thin"
            \\
            ,
        },
        // A table above one that is there
        .{
            .base =
            \\[a.b]
            \\x = 1
            \\
            ,
            .own =
            \\[a]
            \\y = 1
            \\
            \\[a.b]
            \\x = 1
            \\
            ,
            .their =
            \\[a.b]
            \\x = 2
            \\
            ,
            .result =
            \\[a]
            \\y = 1
            \\
            \\[a.b]
            \\x = 2
            \\
            ,
        },
        // A new key goes before the next header, and a new table to those with the same start
        .{
            .base =
            \\a = 1
            \\
            \\[t.u]
            \\x = 1
            \\
            ,
            .own =
            \\a = 1
            \\
            \\[s]
            \\y = 1
            \\
            \\[t.u]
            \\x = 1
            \\
            \\[v]
            \\
            ,
            .their =
            \\a = 1
            \\b = 2
            \\
            \\[t.u]
            \\x = 1
            \\
            \\[t.w]
            \\x = 1
            \\
            ,
            .result =
            \\a = 1
            \\b = 2
            \\
            \\[s]
            \\y = 1
            \\
            \\[t.u]
            \\x = 1
            \\
            \\[t.w]
            \\x = 1
            \\
            \\[v]
            \\
            ,
        },
        // One side deletes a table with all below it
        .{
            .base =
            \\[a]
            \\x = 1
            \\
            \\[z]
            \\
            ,
            .own =
            \\[z]
            \\
            ,
            .their =
            \\[a]
            \\x = 1
            \\
            \\[a.b]
            \\y = 1
            \\
            \\[z]
            \\
            ,
            .result =
            \\[z]
            \\
            ,
            .says = "a: deleted in own, changed in their\n",
        },
        // One side deletes the first table
        .{
            .base =
            \\[a]
            \\x = 1
            \\
            \\# About b
            \\[b]
            \\y = 1
            \\
            ,
            .own =
            \\[a]
            \\x = 1
            \\
            \\# About b
            \\[b]
            \\y = 2
            \\
            ,
            .their =
            \\# About b
            \\[b]
            \\y = 1
            \\
            ,
            .result =
            \\# About b
            \\[b]
            \\y = 2
            \\
            ,
        },
        // A comment with an empty line after it belongs to the table above
        .{
            .base =
            \\[a]
            \\x = 1
            \\# y = 2
            \\
            \\[b]
            \\z = 1
            \\
            ,
            .own =
            \\[a]
            \\x = 1
            \\# y = 2
            \\
            \\[c]
            \\z = 1
            \\
            \\[b]
            \\z = 1
            \\
            ,
            .their =
            \\[a]
            \\x = 1
            \\# y = 2
            \\
            \\[d]
            \\z = 1
            \\
            \\[b]
            \\z = 1
            \\
            ,
            .result =
            \\[a]
            \\x = 1
            \\# y = 2
            \\
            \\[c]
            \\z = 1
            \\
            \\[d]
            \\z = 1
            \\
            \\[b]
            \\z = 1
            \\
            ,
        },
        // Lists of tables
        .{
            .base =
            \\[[package]]
            \\name = "a"
            \\version = "1"
            \\
            \\[[package]]
            \\name = "c"
            \\version = "1"
            \\
            ,
            .own =
            \\[[package]]
            \\name = "a"
            \\version = "2"
            \\
            \\[[package]]
            \\name = "b"
            \\version = "1"
            \\
            \\[[package]]
            \\name = "c"
            \\version = "1"
            \\
            ,
            .their =
            \\[[package]]
            \\name = "0"
            \\version = "1"
            \\
            \\[package.source]
            \\url = "x"
            \\
            \\[[package]]
            \\name = "a"
            \\version = "1"
            \\
            \\[[package]]
            \\name = "c"
            \\version = "3"
            \\
            ,
            .result =
            \\[[package]]
            \\name = "0"
            \\version = "1"
            \\
            \\[package.source]
            \\url = "x"
            \\
            \\[[package]]
            \\name = "a"
            \\version = "2"
            \\
            \\[[package]]
            \\name = "b"
            \\version = "1"
            \\
            \\[[package]]
            \\name = "c"
            \\version = "3"
            \\
            ,
        },
        // Both sides delete another item, and nothing is left
        .{
            .base =
            \\[a]
            \\
            \\[[b]]
            \\x = 1
            \\
            \\[[b]]
            \\y = 2
            \\
            \\[c]
            \\
            ,
            .own =
            \\[a]
            \\
            \\[[b]]
            \\x = 1
            \\
            \\[c]
            \\
            ,
            .their =
            \\[a]
            \\
            \\[[b]]
            \\y = 2
            \\
            \\[c]
            \\
            ,
            .result =
            \\[a]
            \\
            \\[c]
            \\
            ,
        },
        // An inline table becomes one with a header
        .{
            .base =
            \\a = { x = 1 }
            \\
            ,
            .own =
            \\[a]
            \\x = 1
            \\y = 2
            \\
            ,
            .their =
            \\a = { x = 5 }
            \\
            ,
            .result =
            \\[a]
            \\x = 1
            \\y = 2
            \\
            ,
            .says = "a: a table in own, { x = 5 } in their\n",
        },
        // The same in another way
        .{
            .base =
            \\a = "é"
            \\b = 'x\y'
            \\c = """
            \\  one \
            \\  two"""
            \\d = 1979-05-27 07:32:00Z
            \\
            ,
            .own =
            \\a = "\u00e9"
            \\b = "x\\y"
            \\c = "  one two"
            \\d = 1979-05-27 07:32:00Z
            \\
            ,
            .their =
            \\a = "e"
            \\b = "z"
            \\c = "three"
            \\d = 1979-05-28
            \\
            ,
            .result =
            \\a = "e"
            \\b = "z"
            \\c = "three"
            \\d = 1979-05-28
            \\
            ,
        },
        // A table is there twice
        .{
            .base =
            \\[a]
            \\x = 1
            \\
            ,
            .own =
            \\[a]
            \\x = 1
            \\[a]
            \\y = 1
            \\
            ,
            .their =
            \\[a]
            \\x = 2
            \\
            ,
            .says = "merged by lines, because line 3 of own is not TOML that this can read\n",
        },
        // The last table belongs to an item further up
        .{
            .base =
            \\[[a]]
            \\x = 1
            \\
            ,
            .own =
            \\[[a]]
            \\x = 1
            \\[b]
            \\[a.c]
            \\y = 1
            \\
            ,
            .their =
            \\[[a]]
            \\x = 2
            \\
            ,
            .says = "merged by lines, because line 4 of own is not TOML that this can read\n",
        },
    }) |case| try keys.expectMerge(.toml, case);
}
