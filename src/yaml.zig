//! Reads YAML for `keys.zig`.
//!
//! In a map or list without brackets each entry has lines of its own, and all of them start at one
//! column. The value of such an entry begins right after the colon or the dash, so that another
//! kind of value can take its place.
//!
//! What programs read in different ways is unreadable here. So are files with several documents or
//! directives, and keys after a question mark.

const std = @import("std");
const tree = @import("tree.zig");
const Error = tree.Error;
const Hash = tree.Hash;
const Reader = tree.Reader;

pub fn read(reader: *Reader) Error!tree.Entry {
    try findOddBytes(reader);
    const end = reader.text.len;
    var yaml: Yaml = .{};
    if (reader.starts("\u{feff}")) reader.at = 3;
    var open = reader.at;
    try reader.skip(&yaml);
    if (reader.starts("---") and isMarker(reader)) {
        reader.at += 3;
        open = try yaml.readLineEnd(reader);
        try reader.skip(&yaml);
    }
    const key = reader.at;
    if (key == end) return .{ .start = 0, .key = 0, .value = .scalar(0, 0, no_value), .stop = 0, .rest = 0, .end = end };
    if (isMarker(reader) or reader.peek() == '%') return error.Unreadable;
    if (!isDash(reader) and !isKey(reader)) {
        var value = try yaml.readInline(reader, 1);
        try yaml.readToEnd(reader, value.end);
        value.start = 0;
        return .{ .start = 0, .key = 0, .value = value, .stop = value.end, .rest = value.end, .end = end };
    }
    const column = if (key == open) 0 else try findColumn(reader);
    // No comment after the last entry is one of the map or list, as with brackets
    const value = try yaml.readEntries(reader, 0, reader.leadOf(open, key), column, std.math.maxInt(usize));
    try yaml.readToEnd(reader, value.end);
    return .{ .start = 0, .key = 0, .value = value, .stop = value.end, .rest = value.end, .end = end };
}

const no_value = tree.no_value;

const Yaml = struct {
    /// The names after `&` so far
    anchors: std.StringHashMapUnmanaged(void) = .empty,
    /// Where `skip` started last, and where it stopped
    skipped: ?[2]usize = null,

    // --- what `Reader` calls in brackets ---

    pub fn readComment(_: *Yaml, reader: *Reader) Error!?bool {
        if (reader.peek() != '#' or (reader.at > 0 and !isBlank(reader.text, reader.at - 1))) return null;
        reader.toLineEnd();
        return true;
    }

    /// Read a key and its colon.
    pub fn readKey(self: *Yaml, reader: *Reader) Error![]const u8 {
        const name = try readName(reader, true);
        reader.at += 1;
        try reader.skip(self);
        return name;
    }

    pub fn readValue(self: *Yaml, reader: *Reader) Error!tree.Node {
        const start = reader.at;
        const marks = reader.text[start..try self.readMarks(reader)];
        const from = reader.at;
        switch (reader.peek()) {
            '[', '{', '"', '\'', '*' => return withMarks(try self.readInline(reader, 0), start, marks),
            else => {
                if (!startsPlain(reader, true)) return error.Unreadable;
                reader.at = findPlainEnd(reader.text, from, true);
                return withMarks(.scalar(from, reader.at, try hashOfPlain(reader.text[from..reader.at])), start, marks);
            },
        }
    }

    // --- entries with lines of their own ---

    /// Go over spaces, comments and empty lines. Many levels can end at one place, and each of
    /// them looks for what comes next.
    fn skip(self: *Yaml, reader: *Reader) Error!void {
        const from = reader.at;
        if (self.skipped) |last| if (last[0] == from) {
            reader.at = last[1];
            return;
        };
        try reader.skip(self);
        self.skipped = .{ from, reader.at };
    }

    /// Read the map or list whose first key or dash is here, at `column`. Its text begins at
    /// `start`, and that of its first entry at `open`. Comments after the last entry are its own
    /// when they are at `min` or further to the right.
    fn readEntries(self: *Yaml, reader: *Reader, start: usize, open: usize, column: usize, min: usize) Error!tree.Node {
        if (reader.depth == Reader.max_depth) return error.Unreadable;
        reader.depth += 1;
        defer reader.depth -= 1;
        const is_list = isDash(reader);
        var entries: std.ArrayList(tree.Entry) = .empty;
        var lead = open;
        while (true) {
            const key = reader.at;
            if (isDash(reader) != is_list) return error.Unreadable;
            const name = if (is_list) "" else try readName(reader, false);
            reader.at += 1;
            const value = try self.readBlock(reader, column, is_list);
            reader.at = value.end;
            const end = try self.readLineEnd(reader);
            try entries.append(reader.arena, .{ .name = name, .start = lead, .key = key, .value = value, .stop = value.end, .rest = value.end, .end = end });
            lead = end;
            try self.skip(reader);
            if (reader.at == reader.text.len or isMarker(reader)) break;
            const next = try findColumn(reader);
            if (next < column or (is_list and next == column and !isDash(reader))) break;
            if (next > column) return error.Unreadable;
        }

        var end = lead;
        var after = reader.comments.items.len;
        while (after > 0 and reader.comments.items[after - 1].start >= lead) after -= 1;
        for (reader.comments.items[after..]) |comment| {
            if ((Reader.columnOf(reader.text, comment.start) orelse break) < min) break;
            end = comment.end;
        }
        var node = try reader.finish(if (is_list) .list else .map, .{ start, open, lead, end }, entries.items);
        node.style = .columns;
        node.column = column;
        return node;
    }

    /// Read what comes after a colon or a dash. `column` is that of the key or the dash.
    fn readBlock(self: *Yaml, reader: *Reader, column: usize, is_item: bool) Error!tree.Node {
        const start = reader.at;
        skipBlanks(reader);
        const first = reader.at;
        const last = try self.readMarks(reader);
        const marks = reader.text[first..last];
        if (!isBlank(reader.text, reader.at) and reader.peek() != '#') {
            if (is_item and (isDash(reader) or isKey(reader))) {
                // A mark would be one of the first key
                if (marks.len > 0) return error.Unreadable;
                return self.readEntries(reader, start, start, column + 1 + reader.at - start, column + 1);
            }
            const is_text = reader.peek() == '|' or reader.peek() == '>';
            return withMarks(if (is_text) try self.readText(reader, column) else try self.readInline(reader, column + 1), start, marks);
        }

        // It is on the next lines, or there is none
        const nothing: tree.Node = .scalar(start, if (marks.len > 0) last else start, no_value);
        reader.at = nothing.end;
        // A comment after a dash is about the first entry
        if (!is_item) try reader.skipLineComments(self);
        const open = reader.at;
        try self.skip(reader);
        if (reader.at == reader.text.len or isMarker(reader)) return withMarks(nothing, start, marks);
        const next = try findColumn(reader);
        const is_list = isDash(reader);
        if (next < column or (next == column and (is_item or !is_list))) return withMarks(nothing, start, marks);
        const has_entries = is_list or isKey(reader);
        return withMarks(if (has_entries) try self.readEntries(reader, start, open, next, column + 1) else try self.readInline(reader, column + 1), start, marks);
    }

    /// Go over comments and empty lines after the last value.
    fn readToEnd(self: *Yaml, reader: *Reader, from: usize) Error!void {
        reader.at = from;
        try reader.skip(self);
        if (reader.at < reader.text.len) return error.Unreadable;
    }

    /// Go over a comment to the end of the line. Returns the end of the comment.
    fn readLineEnd(self: *Yaml, reader: *Reader) Error!usize {
        try reader.skipLineComments(self);
        const end = reader.at;
        while (reader.peek() == ' ' or reader.peek() == '\t') reader.at += 1;
        if (reader.at < reader.text.len and reader.peek() != '\n') return error.Unreadable;
        return end;
    }

    // --- values ---

    /// Read a value that is not a map or list with lines of its own. When its text goes on in the
    /// next lines, it is there at the column `min` or further to the right.
    fn readInline(self: *Yaml, reader: *Reader, min: usize) Error!tree.Node {
        const start = reader.at;
        const value = switch (reader.peek()) {
            '[', '{' => return reader.readContainer(self),
            '"', '\'' => tree.hashOf('s', &.{try readQuoted(reader)}),
            '*' => alias: {
                reader.at += 1;
                const name = readWord(reader);
                if (!self.anchors.contains(name)) return error.Unreadable;
                break :alias tree.hashOf('*', &.{name});
            },
            else => try hashOfPlain(try readPlain(reader, min)),
        };
        return .scalar(start, reader.at, value);
    }

    /// Go over an anchor and a tag, and the spaces after them. Returns the end of the last one.
    fn readMarks(self: *Yaml, reader: *Reader) Error!usize {
        var end = reader.at;
        var has_anchor = false;
        var has_tag = false;
        while (true) {
            const start = reader.at;
            const is_known = switch (reader.peek()) {
                '&' => &has_anchor,
                '!' => &has_tag,
                // An alias has the marks of what it stands for
                '*' => return if (has_anchor or has_tag) error.Unreadable else end,
                else => return end,
            };
            if (is_known.*) return error.Unreadable;
            is_known.* = true;
            if (is_known == &has_anchor) {
                reader.at += 1;
                const name = readWord(reader);
                // With two of a name, the order says which one an alias means
                if (name.len == 0 or (try self.anchors.getOrPut(reader.arena, name)).found_existing) return error.Unreadable;
            } else while (!isBlank(reader.text, reader.at)) : (reader.at += 1) {}
            end = reader.at;
            if (!isBlank(reader.text, end) or std.mem.findAny(u8, reader.text[start..end], ",[]{}") != null) return error.Unreadable;
            skipBlanks(reader);
        }
    }

    /// Read a text after `|` or `>`. `column` is that of the key or dash it belongs to.
    fn readText(self: *Yaml, reader: *Reader, column: usize) Error!tree.Node {
        const start = reader.at;
        const is_folded = reader.peek() == '>';
        reader.at += 1;
        var ending: u8 = 0;
        var indent: ?usize = null;
        for (0..2) |_| switch (reader.peek()) {
            '+', '-' => |sign| if (ending == 0) {
                ending = sign;
                reader.at += 1;
            },
            '1'...'9' => |digit| if (indent == null) {
                indent = column + digit - '0';
                reader.at += 1;
            },
            else => {},
        };
        var end = try self.readLineEnd(reader);

        const all = reader.text;
        var text: std.ArrayList(u8) = .empty;
        // Empty lines count when text comes after them
        var empty_lines: usize = 0;
        var most_spaces: usize = 0;
        while (reader.at + 1 < all.len) {
            const from = reader.at + 1;
            const line = all[from .. std.mem.findScalarPos(u8, all, from, '\n') orelse all.len];
            const spaces = line.len - std.mem.trimStart(u8, line, " ").len;
            if (spaces == line.len and spaces <= (indent orelse spaces)) {
                most_spaces = @max(most_spaces, spaces);
                empty_lines += 1;
                if (ending == '+') end = from + line.len;
            } else {
                if (indent == null and spaces > column) {
                    if (most_spaces > spaces) return error.Unreadable;
                    indent = spaces;
                }
                if (indent == null or spaces < indent.?) break;
                try text.appendNTimes(reader.arena, '\n', empty_lines);
                empty_lines = 0;
                try text.appendSlice(reader.arena, line[indent.?..]);
                end = from + line.len;
                if (end < all.len) try text.append(reader.arena, '\n');
            }
            reader.at = from + line.len;
        }
        if (ending == '+') try text.appendNTimes(reader.arena, '\n', empty_lines);
        if (ending == '-' and std.mem.endsWith(u8, text.items, "\n")) text.items.len -= 1;
        // How the lines of a folded text are joined does not matter for comparing it
        return .scalar(start, end, tree.hashOf(if (is_folded) 'f' else 's', &.{text.items}));
    }
};

/// The value with its anchor and tag. Its text begins at `start`.
fn withMarks(node: tree.Node, start: usize, marks: []const u8) tree.Node {
    var whole = node;
    whole.start = start;
    if (marks.len > 0) whole.marks = tree.hashOf('m', &.{marks});
    whole.value = tree.withMarks(node.value, whole.marks);
    return whole;
}

/// A word without quotes can be a number, a time, true, or nothing. Then it is not the same as in
/// quotes. Which ones are depends on the program.
fn hashOfPlain(text: []const u8) Error!Hash {
    // Some programs cannot read it
    if (std.mem.findScalar(u8, text, '\t') != null) return error.Unreadable;
    if (std.mem.eql(u8, text, "~") or std.ascii.eqlIgnoreCase(text, "null")) return no_value;
    const is_text = switch (text[0]) {
        '0'...'9', '+', '-', '.', '=', '<' => false,
        else => for ([_][]const u8{ "true", "false", "yes", "no", "on", "off", "y", "n" }) |word| {
            if (std.ascii.eqlIgnoreCase(text, word)) break false;
        } else true,
    };
    return tree.hashOf(if (is_text) 's' else 'n', &.{text});
}

// --- what is here ---

/// Some programs take these for the end of a line, and others do not.
fn findOddBytes(reader: *Reader) Error!void {
    for (reader.text, 0..) |byte, at| {
        const is_odd = switch (byte) {
            '\t', '\n' => false,
            0...8, 11...31, 127 => true,
            0xc2 => std.mem.startsWith(u8, reader.text[at..], "\u{85}"),
            0xe2 => std.mem.startsWith(u8, reader.text[at..], "\u{2028}") or std.mem.startsWith(u8, reader.text[at..], "\u{2029}"),
            else => false,
        };
        if (is_odd) {
            reader.at = at;
            return error.Unreadable;
        }
    }
}

/// Whether a space or the end of the line is there
fn isBlank(text: []const u8, at: usize) bool {
    return at >= text.len or text[at] == ' ' or text[at] == '\t' or text[at] == '\n';
}

fn skipBlanks(reader: *Reader) void {
    while (reader.peek() == ' ') reader.at += 1;
}

/// Whether a document starts or ends here
fn isMarker(reader: *const Reader) bool {
    const is_start = reader.at == 0 or reader.text[reader.at - 1] == '\n';
    return is_start and (reader.starts("---") or reader.starts("...")) and isBlank(reader.text, reader.at + 3);
}

fn isDash(reader: *const Reader) bool {
    return reader.peek() == '-' and isBlank(reader.text, reader.at + 1);
}

/// The column of the first thing in a line
fn findColumn(reader: *const Reader) Error!usize {
    return Reader.columnOf(reader.text, reader.at) orelse error.Unreadable;
}

/// Whether a key and its colon are here, in one line
fn isKey(reader: *const Reader) bool {
    const text = reader.text;
    const quote = reader.peek();
    if (quote != '"' and quote != '\'') return startsPlain(reader, false) and at: {
        const end = findPlainEnd(text, reader.at, false);
        const colon = end + text[end..].len - std.mem.trimStart(u8, text[end..], " \t").len;
        break :at colon < text.len and text[colon] == ':';
    };
    var at = reader.at + 1;
    while (at < text.len and text[at] != '\n') : (at += 1) {
        const is_escape = if (quote == '"') text[at] == '\\' else text[at] == quote and at + 1 < text.len and text[at + 1] == quote;
        if (is_escape) at += 1 else if (text[at] == quote) break;
    } else return false;
    at += 1;
    while (at < text.len and text[at] == ' ') at += 1;
    return at < text.len and text[at] == ':' and isBlank(text, at + 1);
}

/// Whether a text without quotes can start here
fn startsPlain(reader: *const Reader, in_brackets: bool) bool {
    return !isMarker(reader) and switch (reader.peek()) {
        0, ' ', '\t', '\n', ',', '[', ']', '{', '}', '#', '&', '*', '!', '|', '>', '\'', '"', '%', '@', '`' => false,
        '-' => !isPlainEnd(reader.text, reader.at + 1, in_brackets),
        // In brackets, some programs take it for a key without a value
        '?', ':' => !in_brackets and !isBlank(reader.text, reader.at + 1),
        else => true,
    };
}

fn isPlainEnd(text: []const u8, at: usize, in_brackets: bool) bool {
    return isBlank(text, at) or (in_brackets and std.mem.findScalar(u8, ",[]{}", text[at]) != null);
}

/// Where a text without quotes ends in its line, without the spaces before that
fn findPlainEnd(text: []const u8, start: usize, in_brackets: bool) usize {
    var at = start;
    while (at < text.len) : (at += 1) switch (text[at]) {
        '\n' => break,
        ':' => if (isPlainEnd(text, at + 1, in_brackets)) break,
        '#' => if (at > start and isBlank(text, at - 1)) break,
        ',', '[', ']', '{', '}' => if (in_brackets) break,
        else => {},
    };
    return start + std.mem.trimEnd(u8, text[start..at], " \t").len;
}

// --- texts ---

/// Read a key up to its colon.
fn readName(reader: *Reader, in_brackets: bool) Error![]const u8 {
    const start = reader.at;
    var name: []const u8 = undefined;
    if (reader.peek() == '"' or reader.peek() == '\'') {
        name = try readQuoted(reader);
    } else {
        if (!startsPlain(reader, in_brackets)) return error.Unreadable;
        reader.at = findPlainEnd(reader.text, start, in_brackets);
        name = reader.text[start..reader.at];
    }
    skipBlanks(reader);
    // Programs look for the colon in the same line, and not too far away
    const text = reader.text[start..reader.at];
    if (reader.peek() != ':' or text.len > 1000 or std.mem.findAny(u8, text, "\t\n") != null) return error.Unreadable;
    return tree.nameOf(reader.arena, &.{name});
}

fn readWord(reader: *Reader) []const u8 {
    const start = reader.at;
    while (std.ascii.isAlphanumeric(reader.peek()) or reader.peek() == '_' or reader.peek() == '-') reader.at += 1;
    return reader.text[start..reader.at];
}

/// Read a text without quotes, which can go on in the next lines.
fn readPlain(reader: *Reader, min: usize) Error![]const u8 {
    if (!startsPlain(reader, false)) return error.Unreadable;
    const all = reader.text;
    const start = reader.at;
    reader.at = findPlainEnd(all, start, false);
    if (findNextLine(reader, min) == null) return all[start..reader.at];
    var text: std.ArrayList(u8) = .empty;
    try text.appendSlice(reader.arena, all[start..reader.at]);
    while (findNextLine(reader, min)) |next| {
        try joinLines(reader, &text, next);
        reader.at = findPlainEnd(all, next, false);
        try text.appendSlice(reader.arena, all[next..reader.at]);
        if (reader.at == next) return error.Unreadable;
    }
    return text.items;
}

/// Where the text of a value goes on after this line
fn findNextLine(reader: *const Reader, min: usize) ?usize {
    const text = reader.text;
    const next = text.len - std.mem.trimStart(u8, text[reader.at..], " \n").len;
    if (next == text.len or text[next] == '#') return null;
    return if (std.mem.findScalar(u8, text[reader.at..next], '\n') != null and (Reader.columnOf(text, next) orelse 0) >= min) next else null;
}

/// Add what the line ends up to `next` stand for, and go there. One is a space.
fn joinLines(reader: *Reader, text: *std.ArrayList(u8), next: usize) Error!void {
    const count = std.mem.countScalar(u8, reader.text[reader.at..next], '\n');
    if (count == 1) try text.append(reader.arena, ' ') else try text.appendNTimes(reader.arena, '\n', count - 1);
    reader.at = next;
}

/// Read a text in quotes and return what it stands for.
fn readQuoted(reader: *Reader) Error![]const u8 {
    const all = reader.text;
    const start = reader.at;
    errdefer reader.at = start;
    const quote = reader.peek();
    reader.at += 1;
    var text: std.ArrayList(u8) = .empty;
    // Spaces from here on are not part of the text when the line ends after them
    var kept: usize = 0;
    while (reader.at < all.len) switch (reader.peek()) {
        '\n' => {
            text.items.len = @max(kept, std.mem.trimEnd(u8, text.items, " \t").len);
            try joinLines(reader, &text, all.len - std.mem.trimStart(u8, all[reader.at..], " \t\n").len);
            if (isMarker(reader)) return error.Unreadable;
        },
        '\\' => {
            if (quote == '\'') {
                try text.append(reader.arena, '\\');
                reader.at += 1;
            } else if (reader.at + 1 < all.len and all[reader.at + 1] == '\n') {
                // It joins the lines without a space
                const next = all.len - std.mem.trimStart(u8, all[reader.at + 1 ..], " \t\n").len;
                try text.appendNTimes(reader.arena, '\n', std.mem.countScalar(u8, all[reader.at..next], '\n') - 1);
                reader.at = next;
                if (isMarker(reader)) return error.Unreadable;
            } else try reader.readEscape(&text, "0abt\tnvfre \"/\\N_LPxuU");
            kept = text.items.len;
        },
        else => |letter| {
            reader.at += 1;
            if (letter == quote) {
                if (quote == '"' or reader.peek() != quote) return text.items;
                reader.at += 1;
            }
            try text.append(reader.arena, letter);
        },
    };
    return error.Unreadable;
}

test "merge" {
    const keys = @import("keys.zig");
    for ([_]keys.Case{
        // Both add a step. Most steps have no name
        .{
            .base =
            \\on: push
            \\jobs:
            \\  test:
            \\    runs-on: ubuntu-latest
            \\    steps:
            \\      - uses: actions/checkout@v4
            \\      # Tests
            \\      - run: |
            \\          make build
            \\
            \\          make test
            \\
            ,
            .own =
            \\on: push
            \\jobs:
            \\  test:
            \\    runs-on: ubuntu-latest
            \\    steps:
            \\      - uses: actions/checkout@v4
            \\      # Tests
            \\      - run: |
            \\          make build
            \\
            \\          make test
            \\      - run: make lint # fast
            \\
            ,
            .their =
            \\on: [push, pull_request]
            \\jobs:
            \\  test:
            \\    runs-on: ubuntu-latest
            \\    steps:
            \\      - uses: actions/checkout@v4
            \\      - uses: actions/setup-go@v5
            \\        with:
            \\          go-version: "1.26"
            \\      # Tests
            \\      - run: |
            \\          make build
            \\
            \\          make test
            \\
            \\  docs:
            \\    runs-on: ubuntu-latest
            \\
            ,
            .result =
            \\on: [push, pull_request]
            \\jobs:
            \\  test:
            \\    runs-on: ubuntu-latest
            \\    steps:
            \\      - uses: actions/checkout@v4
            \\      - uses: actions/setup-go@v5
            \\        with:
            \\          go-version: "1.26"
            \\      # Tests
            \\      - run: |
            \\          make build
            \\
            \\          make test
            \\      - run: make lint # fast
            \\
            \\  docs:
            \\    runs-on: ubuntu-latest
            \\
            ,
        },
        // A list can start at the column of its key
        .{
            .base =
            \\x-base: &base
            \\  restart: always
            \\services:
            \\  web:
            \\    <<: *base
            \\    ports:
            \\    - "80:80"
            \\volumes:
            \\  data:
            \\
            ,
            .own =
            \\x-base: &base
            \\  restart: always
            \\  init: true
            \\services:
            \\  web:
            \\    <<: *base
            \\    ports:
            \\    - "80:80"
            \\    - "443:443"
            \\volumes:
            \\  data:
            \\  logs:
            \\
            ,
            .their =
            \\x-base: &base
            \\  restart: unless-stopped
            \\services:
            \\  web:
            \\    <<: *base
            \\    environment:
            \\      A: 1
            \\    ports:
            \\    - "80:80"
            \\volumes:
            \\  data:
            \\
            ,
            .result =
            \\x-base: &base
            \\  restart: unless-stopped
            \\  init: true
            \\services:
            \\  web:
            \\    <<: *base
            \\    environment:
            \\      A: 1
            \\    ports:
            \\    - "80:80"
            \\    - "443:443"
            \\volumes:
            \\  data:
            \\  logs:
            \\
            ,
        },
        // The first key of an item is in the line of the dash
        .{ .base = "- a: 1\n  b: 2\n  c: 3\n- z: 1\n", .own = "- b: 2\n  c: 3\n- z: 1\n", .their = "- a: 1\n  b: 2\n  c: 4\n- z: 1\n", .result = "- b: 2\n  c: 4\n- z: 1\n" },
        .{ .base = "- a: 1\n  b: 2\n  c: 3\n", .own = "- a: 5\n  b: 2\n  c: 3\n", .their = "-\n  # note\n  x: 1\n  a: 1\n  b: 2\n  c: 3\n", .result = "-\n  # note\n  x: 1\n  a: 5\n  b: 2\n  c: 3\n" },
        // Lists in lists
        .{ .base = "- - 1\n  - 2\n- - 3\n", .own = "- - 1\n  - 2\n  - 4\n- - 3\n", .their = "- - 0\n  - 1\n  - 2\n- - 3\n- - 5\n", .result = "- - 0\n  - 1\n  - 2\n  - 4\n- - 3\n- - 5\n" },
        // Every version has its own columns
        .{ .base = "a:\n  b: 1\n  c: 2\n", .own = "a:\n  b: 1\n  c: 3\n", .their = "a:\n      b: 1\n      d:\n          e: |\n            x\n              y\n      c: 2\n", .result = "a:\n  b: 1\n  d:\n      e: |\n        x\n          y\n  c: 3\n" },
        // Only with brackets can a map be empty
        .{ .base = "a:\n  b: 1\n  c: 2\nd: 1\n", .own = "a:\n  b: 1\nd: 1\n", .their = "a:\n  c: 2\nd: 1\n", .result = "a: {}\nd: 1\n" },
        .{ .base = "a: 1\nb: 1\n", .own = "a: 1\n", .their = "b: 1\n", .result = "{}\n" },
        .{ .base = "a: {}\nd: 1\n", .own = "a:\n  b: 1 # one\nd: 1\n", .their = "a:\n  c: 2\nd: 1\n", .result = "a:\n  b: 1 # one\n  c: 2\nd: 1\n" },
        // What stands before the first entry and after the last one
        .{ .base = "---\n\na: 1\nb: 1\n# end\n", .own = "---\n\na: 2\nb: 1\n# end\n", .their = "---\n\na: 1\nb: 2\n# the end\n", .result = "---\n\na: 2\nb: 2\n# the end\n" },
        .{ .base = "a: 1\n\nb: 1\nc: 1\n", .own = "\nb: 1\nc: 1\n", .their = "a: 1\n\nb: 1\nc: 2\n", .result = "\nb: 1\nc: 2\n" },
        // A comment stays in the line of the key
        .{ .base = "a: 1\nb: 1\n", .own = "a: 1 # why\nb: 1\n", .their = "a:\n  - 1\n  - 2\nb: 1\n", .result = "a: # why\n  - 1\n  - 2\nb: 1\n" },
        // Tags and anchors
        .{ .base = "a: !Ref x\nb: !Sub\n  - c\n", .own = "a: !Ref y\nb: !Sub\n  - c\n", .their = "a: !Ref x\nb: !Sub\n  - c\n  - d\n", .result = "a: !Ref y\nb: !Sub\n  - c\n  - d\n" },
        .{ .base = "a: &x\n  b: 1\n", .own = "a: &y\n  b: 1\n", .their = "a: &z\n  b: 2\n", .says = "a: both sides changed the anchor or the tag\n" },
        // Nothing has the anchor of `*x` any more
        .{ .base = "a: &x 1\nb: 1\n", .own = "b: 1\n", .their = "a: &x 1\nb: *x\n", .says = "The merged file would not have the values of both versions.\n" },
        // The same text in other ways
        .{ .base = "a: b c\nd: 1\n", .own = "a:\n  b\n  c\nd: 1\n", .their = "a: 'e'\nd: 2\n", .result = "a: 'e'\nd: 2\n" },
        .{ .base = "a: \"b\\nc\\n\"\nd: 1\n", .own = "a: |\n  b\n  c\nd: 1\n", .their = "a: |-\n  b\n  c\nd: 1\n", .result = "a: |-\n  b\n  c\nd: 1\n" },
        // A key without a value
        .{ .base = "on:\n  push:\n  pull_request:\n", .own = "on:\n  push:\n    branches: [main]\n  pull_request:\n", .their = "on:\n  push:\n    tags: [\"v*\"]\n  pull_request:\n", .result = "on:\n  push:\n    branches: [main]\n    tags: [\"v*\"]\n  pull_request:\n" },
        .{ .base = "a: 1\n", .own = "a: 1\nk:\n", .their = "a: 1\nk: 2\n", .result = "a: 1\nk:\n", .says = "k: nothing in own, 2 in their\n" },
        // Without quotes it can be something else than a text
        .{ .base = "a: \"no\"\nb: 1\n", .own = "a: no\nb: 1\n", .their = "a: 'no'\nb: 2\n", .result = "a: no\nb: 2\n" },
        .{ .base = "a:\n  b: 1\n  c:\n", .own = "a:\n  b: 2\n  c: 1\n", .their = "a:\n  b: 3\n  c: |\n    x\n", .result = "a:\n  b: 2\n  c: 1\n", .says = "a.b: 2 in own, 3 in their\na.c: 1 in own, a longer value in their\n" },
        // Two documents, and a key that needs more than one line
        .{ .base = "a: 1\n---\na: 2\n", .own = "a: 1\n", .their = "a: 1\n", .says = "merged by lines, because line 2 of base is not YAML that this can read\n" },
        .{ .base = "a: 1\n", .own = "a: 1\n? b\n: 2\n", .their = "a: 2\n", .says = "merged by lines, because line 2 of own is not YAML that this can read\n" },
    }) |case| try keys.expectMerge(.yaml, case);
}
