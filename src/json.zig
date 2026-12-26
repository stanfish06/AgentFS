//! Reads JSON for `keys.zig`. Comments and a comma after the last entry are fine, as in the
//! settings of many programs.

const std = @import("std");
const tree = @import("tree.zig");
const Error = tree.Error;
const Reader = tree.Reader;

pub fn read(reader: *Reader) Error!tree.Entry {
    if (reader.starts("\u{feff}")) reader.at = 3;
    try reader.skip(@This());
    const key = reader.at;
    const value = try readValue(reader);
    try reader.skip(@This());
    if (reader.at < reader.text.len) return error.Unreadable;
    return .{ .start = 0, .key = key, .value = value, .stop = value.end, .rest = value.end, .end = reader.at };
}

/// Returns whether the comment goes to the end of its line, or null when there is none.
pub fn readComment(reader: *Reader) Error!?bool {
    if (reader.starts("//")) {
        reader.toLineEnd();
        return true;
    }
    if (!reader.starts("/*")) return null;
    const end = std.mem.findPos(u8, reader.text, reader.at + 2, "*/") orelse return error.Unreadable;
    reader.at = end + 2;
    return false;
}

pub fn readKey(reader: *Reader) Error![]const u8 {
    const name = try readString(reader);
    try reader.skip(@This());
    if (reader.peek() != ':') return error.Unreadable;
    reader.at += 1;
    try reader.skip(@This());
    return tree.nameOf(reader.arena, &.{name});
}

pub fn readValue(reader: *Reader) Error!tree.Node {
    const start = reader.at;
    switch (reader.peek()) {
        '{', '[' => return reader.readContainer(@This()),
        '"' => {
            const text = try readString(reader);
            return .scalar(start, reader.at, tree.hashOf('s', &.{text}));
        },
        else => {
            // Numbers and the like, which are not looked at further
            while (std.ascii.isAlphanumeric(reader.peek()) or std.mem.findScalar(u8, "+-.", reader.peek()) != null) reader.at += 1;
            if (reader.at == start) return error.Unreadable;
            return .scalar(start, reader.at, tree.hashOf('n', &.{reader.text[start..reader.at]}));
        },
    }
}

/// Read a string and return what it stands for.
fn readString(reader: *Reader) Error![]const u8 {
    const start = reader.at;
    if (reader.peek() != '"') return error.Unreadable;
    reader.at += 1;
    while (reader.peek() != '"') {
        if (reader.peek() < ' ') return error.Unreadable;
        reader.at += if (reader.peek() == '\\') 2 else 1;
        if (reader.at >= reader.text.len) return error.Unreadable;
    }
    reader.at += 1;
    const quoted = reader.text[start..reader.at];
    if (std.mem.findScalar(u8, quoted, '\\') == null) return quoted[1 .. quoted.len - 1];
    return std.json.parseFromSliceLeaky([]const u8, reader.arena, quoted, .{}) catch |err| {
        reader.at = start;
        return if (err == error.OutOfMemory) error.OutOfMemory else error.Unreadable;
    };
}

test "merge" {
    const keys = @import("keys.zig");
    const package =
        \\{
        \\  "name": "app",
        \\  "scripts": { "build": "tsc" },
        \\  "dependencies": {
        \\    "effect": "3.0.0",
        \\    "react": "19.0.0"
        \\  },
        \\  "files": ["dist"]
        \\}
        \\
    ;
    for ([_]keys.Case{
        // Both add the last entry
        .{
            .base = package,
            .own =
            \\{
            \\  "name": "app",
            \\  "scripts": { "build": "tsc", "test": "vitest" },
            \\  "dependencies": {
            \\    "effect": "3.0.0",
            \\    "react": "19.0.0",
            \\    "xstate": "5.0.0"
            \\  },
            \\  "files": ["dist", "src"]
            \\}
            \\
            ,
            .their =
            \\{
            \\  "name": "app",
            \\  "scripts": { "build": "tsc -b" },
            \\  "dependencies": {
            \\    "effect": "3.1.0",
            \\    "react": "19.0.0",
            \\    "zustand": "5.0.0"
            \\  },
            \\  "files": ["bin", "dist"]
            \\}
            \\
            ,
            .result =
            \\{
            \\  "name": "app",
            \\  "scripts": { "build": "tsc -b", "test": "vitest" },
            \\  "dependencies": {
            \\    "effect": "3.1.0",
            \\    "react": "19.0.0",
            \\    "xstate": "5.0.0",
            \\    "zustand": "5.0.0"
            \\  },
            \\  "files": ["bin", "dist", "src"]
            \\}
            \\
            ,
        },
        // One deletes the last entry, the other one adds another after it
        .{ .base = "{\n  \"a\": 1,\n  \"b\": 2\n}\n", .own = "{\n  \"a\": 1\n}\n", .their = "{\n  \"a\": 1,\n  \"b\": 2,\n  \"c\": 3\n}\n", .result = "{\n  \"a\": 1,\n  \"c\": 3\n}\n" },
        // Two new maps with one key
        .{ .base = "{}", .own = "{\"a\": {\"x\": 1}}", .their = "{\"a\": {\"y\": 2}}", .result = "{\"a\": {\"x\": 1, \"y\": 2}}" },
        .{ .base = "{}", .own = "{\"a\": {}}", .their = "{\"a\": {\"y\": 2}}", .result = "{\"a\": {\"y\": 2}}" },
        .{ .base = "{}", .own = "{\"a\": {}}", .their = "{\"a\": 2}", .result = "{\"a\": {}}", .says = "a: {} in own, 2 in their\n" },
        .{ .base = "{\"a\": null}", .own = "{\"a\": {\"x\": 1}}", .their = "{\"a\": {\"y\": 2}}", .result = "{\"a\": {\"x\": 1, \"y\": 2}}" },
        .{ .base = "{\"a\": null}", .own = "{\"a\": {}}", .their = "{\"a\": 2}", .result = "{\"a\": {}}", .says = "a: {} in own, 2 in their\n" },
        // Another way to write the same
        .{ .base = "{\"a\": \"é\", \"b\": 1}", .own = "{\"a\": \"\\u00e9\", \"b\": 1}", .their = "{\"a\": \"e\", \"b\": 1}", .result = "{\"a\": \"e\", \"b\": 1}" },
        // Items with an id, in another order
        .{
            .base = "[{\"id\": 1, \"n\": 1}, {\"id\": 2, \"n\": 1}]",
            .own = "[{\"id\": 2, \"n\": 1}, {\"id\": 1, \"n\": 1}]",
            .their = "[{\"id\": 1, \"n\": 5}, {\"id\": 2, \"n\": 1}]",
            .result = "[{\"id\": 2, \"n\": 1}, {\"id\": 1, \"n\": 5}]",
        },
        // One side puts an item in and numbers all of them again
        .{
            .base = "{\"l\": [{\"id\": 1, \"t\": \"a\"}, {\"id\": 2, \"t\": \"b\"}, {\"id\": 3, \"t\": \"c\"}]}",
            .own = "{\"l\": [{\"id\": 1, \"t\": \"new\"}, {\"id\": 2, \"t\": \"a\"}, {\"id\": 3, \"t\": \"b\"}, {\"id\": 4, \"t\": \"c\"}]}",
            .their = "{\"l\": [{\"id\": 1, \"t\": \"a\"}, {\"id\": 2, \"t\": \"b\"}, {\"id\": 3, \"t\": \"c\"}, {\"id\": 9, \"t\": \"d\"}]}",
            .result = "{\"l\": [{\"id\": 1, \"t\": \"new\"}, {\"id\": 2, \"t\": \"a\"}, {\"id\": 3, \"t\": \"b\"}, {\"id\": 4, \"t\": \"c\"}, {\"id\": 9, \"t\": \"d\"}]}",
        },
        // and the other side changes one
        .{
            .base = "{\"l\": [{\"id\": 1, \"t\": \"a\"}, {\"id\": 2, \"t\": \"b\"}, {\"id\": 3, \"t\": \"c\"}]}",
            .own = "{\"l\": [{\"id\": 1, \"t\": \"a\"}, {\"id\": 2, \"t\": \"new\"}, {\"id\": 3, \"t\": \"b\"}, {\"id\": 4, \"t\": \"c\"}]}",
            .their = "{\"l\": [{\"id\": 1, \"t\": \"a\"}, {\"id\": 2, \"t\": \"b\", \"ok\": true}, {\"id\": 3, \"t\": \"c\"}]}",
            .result = "{\"l\": [{\"id\": 1, \"t\": \"a\"}, {\"id\": 2, \"t\": \"new\"}, {\"id\": 3, \"t\": \"b\"}, {\"id\": 4, \"t\": \"c\"}]}",
            .says = "l: id=2 became id=3 in own, and their changed id=2\n",
        },
        // or adds one with a number that is used now
        .{
            .base = "{\"l\": [{\"id\": 1, \"t\": \"a\"}, {\"id\": 2, \"t\": \"b\"}, {\"id\": 3, \"t\": \"c\"}]}",
            .own = "{\"l\": [{\"id\": 1, \"t\": \"new\"}, {\"id\": 2, \"t\": \"a\"}, {\"id\": 3, \"t\": \"b\"}, {\"id\": 4, \"t\": \"c\"}]}",
            .their = "{\"l\": [{\"id\": 1, \"t\": \"a\"}, {\"id\": 2, \"t\": \"b\"}, {\"id\": 3, \"t\": \"c\"}, {\"id\": 4, \"t\": \"d\"}]}",
            .result = "{\"l\": [{\"id\": 1, \"t\": \"new\"}, {\"id\": 2, \"t\": \"a\"}, {\"id\": 3, \"t\": \"b\"}, {\"id\": 4, \"t\": \"c\"}]}",
            .says = "l: id=3 became id=4 in own, and their added id=4\n",
        },
        // The same value under a new id is another item
        .{
            .base = "{\"l\": [{\"id\": 1, \"t\": \"x\"}, {\"id\": 2, \"t\": \"y\"}]}",
            .own = "{\"l\": [{\"id\": 2, \"t\": \"y\"}, {\"id\": 3, \"t\": \"x\"}]}",
            .their = "{\"l\": [{\"id\": 1, \"t\": \"z\"}, {\"id\": 2, \"t\": \"y\"}]}",
            .result = "{\"l\": [{\"id\": 2, \"t\": \"y\"}, {\"id\": 3, \"t\": \"x\"}]}",
            .says = "l[id=1]: deleted in own, changed in their\n",
        },
        .{ .base = "{\"a b\": {\"c\": [1, 2]}}", .own = "{\"a b\": {\"c\": [1, 3]}}", .their = "{\"a b\": {\"c\": [1, 4]}}", .result = "{\"a b\": {\"c\": [1, 3]}}", .says = "\"a b\".c[1]: 3 in own, 4 in their\n" },
        .{ .base = "{\"a\": 1, \"b\": 2}", .own = "{\"b\": 2}", .their = "{\"a\": 5, \"b\": 6}", .result = "{\"b\": 6}", .says = "a: deleted in own, changed in their\n" },
        .{ .base = "[1, 2]", .own = "[2, 1]", .their = "[1, 2, 3]", .result = "[2, 3, 1]" },
        // New entries come where the old ones were that they replace
        .{
            .base = "[{\"run\": 1}, {\"run\": 2}, {\"run\": 3}, {\"run\": 4}]",
            .own = "[{\"run\": 1}, {\"run\": 20}, {\"run\": 3}, {\"run\": 4}]",
            .their = "[{\"run\": 10}, {\"run\": 2}, {\"run\": 30}, {\"run\": 4}]",
            .result = "[{\"run\": 10}, {\"run\": 20}, {\"run\": 30}, {\"run\": 4}]",
        },
        // Both change the same item, whose only key leads to all else
        .{
            .base = "[{\"job\": {\"n\": 1, \"a\": 1, \"b\": 1}}, {\"job\": {\"n\": 2, \"a\": 1}}]",
            .own = "[{\"job\": {\"n\": 1, \"a\": 5, \"b\": 1}}, {\"job\": {\"n\": 2, \"a\": 1}}]",
            .their = "[{\"job\": {\"n\": 1, \"a\": 1, \"b\": 6}}, {\"job\": {\"n\": 2, \"a\": 1}}]",
            .result = "[{\"job\": {\"n\": 1, \"a\": 5, \"b\": 6}}, {\"job\": {\"n\": 2, \"a\": 1}}]",
        },
        // Both change the same item, and one adds another one after it
        .{
            .base = "[{\"a\": 1, \"b\": 1, \"c\": 1}]",
            .own = "[{\"a\": 1, \"b\": 5, \"c\": 1}, {\"d\": 1}]",
            .their = "[{\"a\": 1, \"b\": 1, \"c\": 6}]",
            .result = "[{\"a\": 1, \"b\": 5, \"c\": 6}, {\"d\": 1}]",
        },
        // Either of the new items can be the old one
        .{
            .base = "[{\"a\": 1, \"b\": 1, \"c\": 1}]",
            .own = "[{\"a\": 1, \"b\": 5, \"c\": 1}, {\"a\": 1, \"b\": 7, \"c\": 1}]",
            .their = "[{\"a\": 1, \"b\": 1, \"c\": 6}]",
            .says = "[0]: deleted in own, changed in their\n",
        },
        // Both delete the first item, and one replaces another one
        .{ .base = "[{\"a\": 1}, {\"b\": 1}, {\"c\": 1}]", .own = "[{\"b\": 1}, {\"d\": 1}]", .their = "[{\"c\": 1}]", .result = "[{\"d\": 1}]" },
        .{ .base = "{\"a\": 1, \"b\": 2, \"c\": 3}", .own = "{\"a\": 1, \"b\": 2, \"b2\": 2, \"c\": 3}", .their = "{\"a\": 1, \"new b\": 2, \"c\": 3}", .result = "{\"a\": 1, \"new b\": 2, \"b2\": 2, \"c\": 3}" },
        // Both leave the comment at another item
        .{ .base = "[\n// x\n{\"id\": 1}]", .own = "[\n// x\n{\"id\": 2}]", .their = "[\n// x\n{\"id\": 3}]", .result = "[\n// x\n{\"id\": 2},\n// x\n{\"id\": 3}]" },
        .{ .base = "[1, 2]", .own = "[3, 1, 2]", .their = "[1, 2, 3]", .result = "[3, 1, 2]", .says = "both sides added the same item at different places\n" },
        // A key that is there twice has no clear value
        .{ .base = "{\n\"a\": 1}", .own = "{\n\"a\": 1, \"a\": 2}", .their = "{\n\"a\": 3}", .says = "merged by lines, because line 2 of own is not JSON that this can read\n" },
    }) |case| try keys.expectMerge(.json, case);
}
