//! Git repositories in a view (D12).
//!
//! The references, the index and the objects in a `.git` folder only fit together as a whole.
//! When both sides of a rebase changed a repository, git merges it. It works on copies, like
//! any merge program: `layOut` makes them for `git.zig`, and `readBack` finds out what git
//! changed.

const std = @import("std");
const linux = std.os.linux;
const changes = @import("changes.zig");
const merging = @import("merge.zig");
const runner = @import("runner.zig");
const steps = @import("steps.zig");
const store = @import("store.zig");
const sys = @import("sys.zig");

const Allocator = std.mem.Allocator;
const Error = store.Error;
const Outcome = merging.Outcome;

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
    /// HEAD, the index and the like of a linked worktree
    worktree,
    /// Hooks, lists of patterns and files of other tools
    other,
};

pub fn partOf(path: []const u8) Part {
    const first = path[0 .. std.mem.findScalar(u8, path, '/') orelse path.len];
    const name = std.fs.path.basename(path);
    if (std.mem.endsWith(u8, name, lock_end) or std.mem.eql(u8, path, "gc.pid")) return .running;
    if (std.mem.eql(u8, path, "info/refs")) return .derived;
    if (std.mem.eql(u8, first, "worktrees")) return .worktree;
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

/// Delete the locks of git commands that were at work when a view was copied. In the new one
/// nobody holds them. This looks at the repository at the top and at its submodules.
pub fn dropLocks(arena: Allocator, view: linux.fd_t) Error!void {
    if (!try isIn(view, ".git")) return;
    const repo = try sys.openDirAt(view, ".git");
    defer sys.close(repo);
    try walk(arena, repo, {}, dropLock);
}

fn dropLock(_: void, folder: linux.fd_t, name: [:0]const u8, path: [:0]const u8) Error!bool {
    if ((try sys.stat(folder, name)).is_dir) {
        // Git takes no lock for a single object. Folders of other tools can be large.
        if (name.len == 2 and std.mem.endsWith(u8, std.fs.path.dirname(path) orelse "", "objects")) return false;
        return partOf(path) != .other or std.mem.eql(u8, path, "info") or std.mem.startsWith(u8, path, "modules");
    }
    if (partOf(path) == .running or std.mem.eql(u8, name, "gc.pid")) try sys.deleteFile(folder, name);
    return false;
}

// --- for git ---

/// Where the three states have it. The first one can lack it.
pub const Paths = struct { base: ?[:0]const u8, own: [:0]const u8, their: [:0]const u8 };

/// What `git.zig` has to know, as JSON in the file `task`
pub const Task = struct {
    /// The last common checkpoint, the view, and the checkpoint of its parent that is merged
    base: []const u8,
    own: []const u8,
    their: []const u8,
    /// Of the repository, in the view
    path: []const u8,
    /// The side that deleted objects, when it was only one. They are in `dropped` then.
    dropped_by: ?merging.Side,
    /// Only bring the references of the parent, under names of their own
    by_hand: bool,
    rules: []const steps.Rule,
};
pub const task_name = "task";
/// A file that git.zig makes when the result needs what is in `dropped`
pub const needs_name = "needs-dropped";

/// The files of the project that HEAD is about after the merge, as JSON in `committed`
pub const Committed = struct {
    /// Its setting `core.worktree`
    worktree: ?[]const u8 = null,
    /// Whether git looks at the permission to run a file
    has_modes: bool = true,
    files: []const File,

    /// The versions are null where the file does not exist.
    pub const File = struct {
        path: []const u8,
        own: ?Version,
        their: ?Version,
        result: ?Version,
        /// Name in `copies` of a result whose content neither side has
        copy: ?usize,
        /// Whether the last common commit and the two versions lead to this result: only one
        /// side changed the file
        is_expected: bool,
    };
    /// As `git ls-tree` prints it
    pub const Version = struct {
        mode: []const u8,
        id: []const u8,

        pub fn kind(self: Version) changes.Kind {
            if (std.mem.startsWith(u8, self.mode, "100")) return .file;
            return if (std.mem.eql(u8, self.mode, "120000")) .link else .other;
        }

        pub fn canRun(self: Version) bool {
            return std.mem.eql(u8, self.mode, "100755");
        }
    };
};
pub const committed_name = "committed";
pub const max_committed = 32 << 20;
pub const copies_name = "copies";

/// The folder in the view with the files of the repository in `path`, or null when it has none,
/// like `project.git`. `worktree` is the setting `core.worktree`, which a submodule has.
pub fn projectOf(arena: Allocator, path: []const u8, worktree: ?[]const u8) Allocator.Error!?[]const u8 {
    if (worktree) |folder| return (try std.fs.path.resolvePosix(arena, &.{ "/", path, folder }))[1..];
    return if (std.mem.eql(u8, std.fs.path.basename(path), ".git")) std.fs.path.dirname(path) orelse "" else null;
}

/// Copy what git needs of the three states into `folder`. It has them in `base`, `own` and
/// `their`, and the objects of both sides together in `objects`. Returns why it cannot, when a
/// repository has something in it that git would not make.
pub fn layOut(arena: Allocator, gpa: Allocator, folder: linux.fd_t, files: merging.Files, paths: Paths, dropped: []const []const u8, task: Task) Error!?[]const u8 {
    var copier: Copier = .{ .arena = arena, .gpa = gpa, .to = folder };
    if (task.dropped_by != null) for (dropped) |path| try copier.dropped.put(arena, path, {});
    for ([_][:0]const u8{ "objects", "dropped", "base", "own", "their" }) |name| try copier.makeFolder(name);
    inline for (.{ "base", "own", "their" }, .{ task.base, task.own, task.their }) |version, state| {
        const path: ?[:0]const u8 = @field(paths, version);
        if (path != null and @field(files, version) != null) {
            const from = try sys.openBeneath(@field(files, version).?, path.?);
            defer sys.close(from);
            copier.version = version;
            walk(arena, from, &copier, Copier.copy) catch |err| switch (err) {
                error.OutOfMemory, error.NoSpace => return err,
                else => return try std.fmt.allocPrint(arena, "cannot read {s} in {s}: {t}", .{ copier.path, state, err }),
            };
        }
    }
    try store.writeFile(folder, task_name, try store.toJson(arena, task));
    try copier.giveAway(task_name);
    return null;
}

const Copier = struct {
    arena: Allocator,
    gpa: Allocator,
    to: linux.fd_t,
    dropped: std.StringHashMapUnmanaged(void) = .empty,
    version: []const u8 = "",
    /// What it looked at last
    path: []const u8 = "",

    fn copy(self: *Copier, from: linux.fd_t, name: [:0]const u8, path: [:0]const u8) Error!bool {
        self.path = path;
        // Objects of both sides come together
        const start = switch (partOf(path)) {
            .state, .worktree => self.version,
            .object => if (std.mem.eql(u8, self.version, "base")) return false else if (self.dropped.contains(path)) "dropped" else "",
            .derived, .running, .other => return false,
        };
        const is_object = partOf(path) == .object;
        const target = try joined(self.arena, start, path);
        switch ((try sys.stat(from, name)).mode & linux.S.IFMT) {
            linux.S.IFDIR => {
                try self.makeFolder(target);
                if (is_object and self.dropped.size > 0) try self.makeFolder(try joined(self.arena, "dropped", path));
                return true;
            },
            linux.S.IFREG => {
                // It can be unfinished, or the other side has the same
                if (is_object and (std.mem.startsWith(u8, name, "tmp_") or !try store.isGone(self.to, target))) return false;
                try sys.copy(self.gpa, from, name, self.to, target);
                try self.giveAway(target);
            },
            // git would follow it to a file of the host
            linux.S.IFLNK => return error.SymbolicLink,
            else => {},
        }
        return false;
    }

    fn makeFolder(self: *Copier, path: [:0]const u8) Error!void {
        sys.makeDir(self.to, path) catch |err| return if (err == error.AlreadyExists) {} else err;
        try self.giveAway(path);
    }

    fn giveAway(self: *Copier, path: [:0]const u8) Error!void {
        _ = try sys.check(linux.fchownat(self.to, path, runner.nobody, runner.nobody, linux.AT.SYMLINK_NOFOLLOW));
    }
};

/// Find out what git changed in `own`, which is in `path` in `folder` now. What is gone comes
/// first, because something of another kind can be in its place.
pub fn readBack(arena: Allocator, gpa: Allocator, folder: linux.fd_t, path: [:0]const u8, files: merging.Files, paths: Paths) Error![]const Outcome.Made {
    const made = try sys.openBeneath(folder, path);
    defer sys.close(made);
    const own = try sys.openBeneath(files.own.?, paths.own);
    defer sys.close(own);
    const their = try sys.openBeneath(files.their.?, paths.their);
    defer sys.close(their);
    var reader: Reader = .{ .arena = arena, .gpa = gpa, .folder = folder, .path = path, .made = made, .own = own, .their = their, .owner = try sys.stat(own, "") };
    try walk(arena, own, &reader, Reader.findDeleted);
    try walk(arena, made, &reader, Reader.findMade);
    return reader.found.items;
}

const Reader = struct {
    arena: Allocator,
    gpa: Allocator,
    folder: linux.fd_t,
    path: []const u8,
    made: linux.fd_t,
    own: linux.fd_t,
    their: linux.fd_t,
    owner: sys.Stat,
    found: std.ArrayList(Outcome.Made) = .empty,

    fn findDeleted(self: *Reader, folder: linux.fd_t, name: [:0]const u8, path: [:0]const u8) Error!bool {
        if (partOf(path) != .state) return false;
        const kind = try kindOf(folder, name) orelse return false;
        if (try self.kindIn(self.made, path) != kind) try self.found.append(self.arena, .{ .path = path, .kind = kind, .change = .deleted });
        return kind == .folder;
    }

    fn findMade(self: *Reader, folder: linux.fd_t, name: [:0]const u8, path: [:0]const u8) Error!bool {
        const part = partOf(path);
        if ((part != .state and part != .object) or std.mem.startsWith(u8, name, "tmp_obj_")) return false;
        const kind = try kindOf(folder, name) orelse return false;
        const is_there = try self.kindIn(self.own, path) == kind;
        if (is_there and (kind == .folder or part == .object or try self.isSame(folder, name, self.own, path))) return kind == .folder;
        const is_same = kind == .file and try self.kindIn(self.their, path) == .file and try self.isSame(folder, name, self.their, path);
        try self.found.append(self.arena, .{
            .path = path,
            .kind = kind,
            .change = if (is_there) .changed else .added,
            .step = .{
                .files = self.folder,
                .path = try joined(self.arena, self.path, path),
                .is_merged = true,
                .same_as = if (is_same) .their else null,
            },
        });
        _ = try sys.check(linux.fchownat(folder, name, self.owner.uid, self.owner.gid, linux.AT.SYMLINK_NOFOLLOW));
        return kind == .folder;
    }

    fn isSame(self: *Reader, folder: linux.fd_t, name: [:0]const u8, state: linux.fd_t, path: [:0]const u8) Error!bool {
        const other = try merging.Merge.openIn(self.arena, state, path);
        defer other.close();
        return sys.sameContent(self.gpa, folder, name, other.folder, other.name);
    }

    fn kindIn(self: *Reader, state: linux.fd_t, path: [:0]const u8) Error!?changes.Kind {
        const at = merging.Merge.openIn(self.arena, state, path) catch |err| return if (isAbsence(err)) null else err;
        defer at.close();
        return kindOf(at.folder, at.name);
    }

    /// Null when git would not make it.
    fn kindOf(folder: linux.fd_t, name: [:0]const u8) Error!?changes.Kind {
        const found = sys.stat(folder, name) catch |err| return if (err == error.NotFound) null else err;
        const kind = changes.kindOf(found.mode);
        return if (kind == .file or kind == .folder) kind else null;
    }
};

/// Whether a file is as a commit has it. Without a version, it must not exist.
pub fn isCommitted(arena: Allocator, gpa: Allocator, state: linux.fd_t, path: [:0]const u8, version: ?Committed.Version, has_modes: bool) merging.Error!bool {
    const at = merging.Merge.openIn(arena, state, path) catch |err| return if (isAbsence(err)) version == null else err;
    defer at.close();
    const found = sys.stat(at.folder, at.name) catch |err| return if (isAbsence(err)) version == null else err;
    const wanted = version orelse return false;
    if (changes.kindOf(found.mode) != wanted.kind()) return false;
    if (wanted.kind() == .file and has_modes and wanted.canRun() != (found.mode & 0o100 != 0)) return false;
    return switch (wanted.id.len) {
        40 => hasHash(std.crypto.hash.Sha1, gpa, at, found.size, wanted),
        64 => hasHash(std.crypto.hash.sha2.Sha256, gpa, at, found.size, wanted),
        else => false,
    };
}

fn isAbsence(err: Error) bool {
    return switch (err) {
        error.NotFound, error.NotDirectory, error.SymbolicLink, error.CrossDevice => true,
        else => false,
    };
}

fn hasHash(comptime Hash: type, gpa: Allocator, at: merging.Merge.Opened, size: u64, wanted: Committed.Version) merging.Error!bool {
    const buffer = try gpa.alloc(u8, 256 * 1024);
    defer gpa.free(buffer);
    var hash: Hash = .init(.{});
    hash.update(std.fmt.bufPrint(buffer, "blob {d}\x00", .{size}) catch unreachable);
    if (wanted.kind() == .link) {
        hash.update(buffer[0..try sys.check(linux.readlinkat(at.folder, at.name, buffer.ptr, buffer.len))]);
    } else {
        const fd = try sys.openFile(at.folder, at.name);
        defer sys.close(fd);
        while (true) {
            const got = try sys.readAll(fd, buffer);
            hash.update(buffer[0..got]);
            if (got < buffer.len) break;
        }
    }
    return std.mem.eql(u8, &std.fmt.bytesToHex(hash.finalResult(), .lower), wanted.id);
}

test projectOf {
    var scratch: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer scratch.deinit();
    const cases = [_]struct { []const u8, ?[]const u8, ?[]const u8 }{
        .{ ".git", null, "" },
        .{ "a/b/.git", null, "a/b" },
        .{ "a/remote.git", null, null },
        .{ "a/.git/modules/lib/x", "../../../../vendor/x", "a/vendor/x" },
        .{ ".git/modules/x", "../../../../../../x", "x" },
    };
    for (cases) |case| try std.testing.expectEqualDeep(case[2], try projectOf(scratch.allocator(), case[0], case[1]));
}

test partOf {
    const cases = [_]struct { Part, []const []const u8 }{
        .{ .state, &.{ "HEAD", "refs", "refs/heads/objects", "refs/heads/tmp_x", "packed-refs", "logs/HEAD", "index", "sharedindex.1f", "config", "FETCH_HEAD", "BISECT_LOG", "rebase-merge/done" } },
        .{ .object, &.{ "objects", "objects/ab/cdef", "objects/pack/pack-1.idx", "objects/pack/tmp_pack_x" } },
        .{ .derived, &.{ "objects/info/commit-graph", "objects/info/commit-graphs/graph-1.graph", "objects/pack/multi-pack-index", "info/refs" } },
        .{ .running, &.{ "index.lock", "refs/heads/main.lock", "objects/maintenance.lock", "gc.pid", "worktrees/x/index.lock" } },
        .{ .worktree, &.{ "worktrees", "worktrees/x/HEAD", "worktrees/x/index" } },
        .{ .other, &.{ "", "hooks/pre-commit", "info/exclude", "objects/info/alternates", "lfs/objects/ab/cd", "modules/x/HEAD", "ai/log" } },
    };
    for (cases) |case| for (case[1]) |path| try std.testing.expectEqual(case[0], partOf(path));
}
