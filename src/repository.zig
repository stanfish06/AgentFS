//! Git repositories in a view (D12).
//!
//! The references, the index and the objects in a `.git` folder only fit together as a whole.

const std = @import("std");
const linux = std.os.linux;
const sys = @import("sys.zig");

/// What a file in a repository is for git
pub const Part = enum {
    /// References, HEAD, the index, the settings and notes about unfinished work
    state,
    /// Never changes, and its name says what is in it
    object,
    /// Made from the objects to find them faster
    derived,
    /// Hooks, lists of patterns and files of other tools
    other,
};

pub fn partOf(path: []const u8) Part {
    const first = path[0 .. std.mem.findScalar(u8, path, '/') orelse path.len];
    const name = std.fs.path.basename(path);
    if (std.mem.eql(u8, path, "info/refs")) return .derived;
    if (std.mem.eql(u8, first, "objects")) {
        if (std.mem.startsWith(u8, name, "multi-pack-index")) return .derived;
        if (!std.mem.startsWith(u8, path, "objects/info/")) return .object;
        return if (std.mem.endsWith(u8, name, "alternates")) .other else .derived;
    }
    for ([_][]const u8{
        "HEAD",         "refs",     "packed-refs", "reftable",   "logs",         "index",
        "config",       "shallow",  "sequencer",   "gc.log",     "MERGE_MSG",    "MERGE_MODE",
        "rebase-merge", "MERGE_RR", "SQUASH_MSG",  "AUTO_MERGE", "rebase-apply",
    }) |known| if (std.mem.eql(u8, first, known)) return .state;
    for ([_][]const u8{ "BISECT_", "sharedindex." }) |start| if (std.mem.startsWith(u8, first, start)) return .state;
    for ([_][]const u8{ "_HEAD", "_EDITMSG" }) |end| if (std.mem.endsWith(u8, first, end)) return .state;
    return .other;
}

/// Whether a folder is a repository.
pub fn isIn(parent: linux.fd_t, name: [:0]const u8) sys.Error!bool {
    const folder = sys.openDirAt(parent, name) catch |err| switch (err) {
        error.NotFound, error.NotDirectory, error.SymbolicLink => return false,
        else => return err,
    };
    defer sys.close(folder);
    for ([_][:0]const u8{ "HEAD", "objects" }) |part| {
        _ = sys.stat(folder, part) catch |err| return if (err == error.NotFound) false else err;
    }
    return true;
}

test partOf {
    const cases = [_]struct { Part, []const []const u8 }{
        .{ .state, &.{ "HEAD", "refs", "refs/heads/objects", "refs/heads/tmp_x", "packed-refs", "logs/HEAD", "index", "sharedindex.1f", "config", "FETCH_HEAD", "BISECT_LOG", "rebase-merge/done" } },
        .{ .object, &.{ "objects", "objects/ab/cdef", "objects/pack/pack-1.idx", "objects/pack/tmp_pack_x" } },
        .{ .derived, &.{ "objects/info/commit-graph", "objects/info/commit-graphs/graph-1.graph", "objects/pack/multi-pack-index", "info/refs" } },
        .{ .other, &.{ "", "hooks/pre-commit", "info/exclude", "objects/info/alternates", "lfs/objects/ab/cd", "modules/x/HEAD", "ai/log" } },
    };
    for (cases) |case| for (case[1]) |path| try std.testing.expectEqual(case[0], partOf(path));
}
