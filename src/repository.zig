//! Git repositories in a view (D12).
//!
//! The references, the index and the objects in a `.git` folder only fit together as a whole.

const std = @import("std");
const linux = std.os.linux;
const merging = @import("merge.zig");
const store = @import("store.zig");
const sys = @import("sys.zig");

const Allocator = std.mem.Allocator;
const Error = store.Error;

/// What a file in a repository is for git
pub const Part = enum {
    /// References, HEAD, the index, the settings and notes about unfinished work
    state,
    /// Never changes, and its name says what is in it
    object,
    /// Made from the objects to find them faster
    derived,
    /// There while a git command runs
    running,
    /// Hooks, lists of patterns and files of other tools
    other,
};

pub fn partOf(path: []const u8) Part {
    const first = path[0 .. std.mem.findScalar(u8, path, '/') orelse path.len];
    const name = std.fs.path.basename(path);
    if (std.mem.endsWith(u8, name, lock_end) or std.mem.eql(u8, path, "gc.pid")) return .running;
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

/// There while a merge, a rebase or the like waits for somebody to go on
pub const unfinished = [_][]const u8{
    "MERGE_HEAD", "CHERRY_PICK_HEAD", "REVERT_HEAD", "BISECT_LOG", "rebase-merge", "rebase-apply",
};

pub fn isUnfinished(path: []const u8) bool {
    return for (unfinished) |name| {
        if (std.mem.eql(u8, path, name)) break true;
    } else false;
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

/// Show everything in a repository to `visit`, each folder before what is in it. It returns
/// whether to look into a folder. Agents decide how deep that goes, so this takes no stack.
fn walk(
    arena: Allocator,
    repo: linux.fd_t,
    context: anytype,
    comptime visit: fn (@TypeOf(context), linux.fd_t, [:0]const u8, [:0]const u8) Error!bool,
) Error!void {
    var pending: std.ArrayList([:0]const u8) = .empty;
    try pending.append(arena, "");
    while (pending.pop()) |path| {
        const folder = try sys.openBeneath(repo, if (path.len == 0) "." else path);
        defer sys.close(folder);
        for (try sys.list(arena, folder)) |entry| {
            const inner = try joined(arena, path, entry.name);
            if (try visit(context, folder, entry.name, inner)) try pending.append(arena, inner);
        }
    }
}

fn joined(arena: Allocator, folder: []const u8, name: [:0]const u8) Allocator.Error![:0]const u8 {
    return if (folder.len == 0) name else std.fmt.allocPrintSentinel(arena, "{s}/{s}", .{ folder, name }, 0);
}

// --- locks ---

/// The name of every lock ends with this.
const lock_end = ".lock";

/// Fail when a git command is about to change the repository `folder` in the files of one side.
/// It would write over the result. A command that was killed leaves its lock behind.
pub fn checkLock(
    arena: Allocator,
    merge: *merging.Merge,
    folder: *merging.Item,
    side: merging.Side,
    view: []const u8,
    trouble: *store.Trouble,
) Error!void {
    const holder = try merge.open(folder, side.state()) orelse return;
    defer holder.close();
    const repo = try sys.openDirAt(holder.folder, holder.name);
    defer sys.close(repo);
    var lock: ?[]const u8 = null;
    try walk(arena, repo, &lock, findLock);
    trouble.* = .{ .view = view, .path = try joined(arena, try merge.pathIn(folder, side.state()), try arena.dupeSentinel(u8, lock orelse return, 0)) };
    return error.GitBusy;
}

fn findLock(lock: *?[]const u8, folder: linux.fd_t, name: [:0]const u8, path: [:0]const u8) Error!bool {
    // Others are about packing objects, which does not change what is in them
    if (std.mem.endsWith(u8, path, lock_end) and partOf(path[0 .. path.len - lock_end.len]) == .state) lock.* = path;
    for ([_][]const u8{ "refs", "reftable" }) |start| {
        if (std.mem.startsWith(u8, path, start)) return (try sys.stat(folder, name)).is_dir;
    }
    return false;
}

test partOf {
    const cases = [_]struct { Part, []const []const u8 }{
        .{ .state, &.{ "HEAD", "refs", "refs/heads/objects", "refs/heads/tmp_x", "packed-refs", "logs/HEAD", "index", "sharedindex.1f", "config", "FETCH_HEAD", "BISECT_LOG", "rebase-merge/done" } },
        .{ .object, &.{ "objects", "objects/ab/cdef", "objects/pack/pack-1.idx", "objects/pack/tmp_pack_x" } },
        .{ .derived, &.{ "objects/info/commit-graph", "objects/info/commit-graphs/graph-1.graph", "objects/pack/multi-pack-index", "info/refs" } },
        .{ .running, &.{ "index.lock", "refs/heads/main.lock", "objects/maintenance.lock", "gc.pid", "worktrees/x/index.lock" } },
        .{ .other, &.{ "", "hooks/pre-commit", "info/exclude", "objects/info/alternates", "lfs/objects/ab/cd", "modules/x/HEAD", "ai/log" } },
    };
    for (cases) |case| for (case[1]) |path| try std.testing.expectEqual(case[0], partOf(path));
}
