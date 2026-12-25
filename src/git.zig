//! Merges two versions of a git repository (D12), as `agentfs merge-git` in a folder that
//! `repository.layOut` filled.
//!
//! `runner.zig` starts it without rights, because agents wrote what it reads. It brings `own`
//! to the merged state with git's commands and a configuration of its own: the one of the
//! repository can name programs to run.
//!
//! The files of the workspace are merged one by one elsewhere, and get the changes of both
//! sides. So HEAD has to end at a commit that contains the commits of both. Otherwise git
//! would show the work of one side as undone.

const std = @import("std");
const linux = std.os.linux;
const changes = @import("changes.zig");
const repository = @import("repository.zig");
const runner = @import("runner.zig");
const steps = @import("steps.zig");
const sys = @import("sys.zig");

const Allocator = std.mem.Allocator;

pub const merge_command = "merge-git";
/// git calls it for every file that two commits both changed
pub const content_command = "merge-content";
pub const max_seconds = 60;

/// Exit codes of `merge-git`, beside 0. With this one, somebody has to go on in the view.
const has_conflicts = 1;
/// The view or its parent is in the middle of a merge or the like. Nothing was changed.
pub const unfinished = 2;
pub const unfinished_in_parent = 3;
/// git could not do it, and there is no result.
pub const failed = 4;
/// The same because of a full disk
pub const no_space = 5;

/// Where the files of the repository are in the view, for `merge-content`
const project_key = "AGENTFS_PROJECT";
/// Names in one message
const max_names = 10;

const stash = "refs/stash";
/// Holds the commits that did not come together. So no merge takes one from its last reference.
const kept = "refs/agentfs/";
/// Start of the value of a reference that names another one
const link = "ref: ";
/// For objects that nobody needs. Other commands must not find them: git does not write an
/// object that it finds somewhere, and the repository would lack it.
const scratch = "scratch";

pub fn run(init: std.process.Init) !u8 {
    const arena = init.arena.allocator();
    var merger: Merger = .{
        .io = init.io,
        .arena = arena,
        .environ = init.environ_map,
        .task = try readTask(init),
        .here = try std.process.currentPathAlloc(init.io, arena),
    };
    return merger.merge() catch |err| {
        // Whatever git had to say is there already
        if (err != error.GitFailed) merger.say("{t} in {s}", .{ err, merger.at });
        if (merger.task.by_hand) merger.say("HEAD of {s} is {s}.", .{ merger.task.their, merger.their.head.commit orelse "unknown" });
        merger.tryToWrite() catch |other| if (other == error.NoSpaceLeft or other == error.DiskQuota) return no_space;
        return failed;
    };
}

/// Merge a file as a rebase would. The arguments are the files with the common start and the
/// two versions, and the path in the repository. The second file gets the result.
pub fn mergeContent(init: std.process.Init, arguments: []const [:0]const u8) !u8 {
    const arena = init.arena.allocator();
    const path = try std.fs.path.join(arena, &.{ init.environ_map.get(project_key) orelse "", arguments[3] });
    const rule = steps.findRule((try readTask(init)).rules, path) orelse for (arguments[0..3]) |name| {
        if (!try steps.isText(linux.AT.FDCWD, name)) return has_conflicts;
    } else steps.standardRule(path);
    if (rule.run.len == 0) return has_conflicts;
    var child = try std.process.spawn(init.io, .{
        .argv = try steps.fillIn(arena, rule.run, .{
            .files = .{ arguments[0], arguments[1], arguments[2] },
            .path = path,
            .labels = .{ "base", "own", "their" },
        }),
        .stdin = .ignore,
        // The output is for git
        .stdout = .{ .file = .stderr() },
    });
    return switch (try child.wait(init.io)) {
        .exited => |code| if (code == 0) 0 else has_conflicts,
        else => has_conflicts,
    };
}

fn readTask(init: std.process.Init) !repository.Task {
    const text = try std.Io.Dir.cwd().readFileAlloc(init.io, repository.task_name, init.arena.allocator(), .unlimited);
    return std.json.parseFromSliceLeaky(repository.Task, init.arena.allocator(), text, .{});
}

const Head = struct {
    /// Null when HEAD names a commit by itself
    branch: ?[]const u8 = null,
    /// Null when the branch has no commit yet
    commit: ?[]const u8 = null,

    fn eql(a: Head, b: Head) bool {
        return same(a.branch, b.branch) and same(a.commit, b.commit);
    }
};

/// The keys of a configuration file. One can have several values, and one without a value
/// is true.
const Settings = std.StringArrayHashMapUnmanaged(std.ArrayList([]const u8));

const References = std.StringArrayHashMapUnmanaged([]const u8);

const State = struct {
    settings: Settings = .empty,
    /// The commit or other object of each reference, or `link` and another reference
    references: References = .empty,
    head: Head = .{},
    /// What is in the index, as a tree. Null when some files wait to be merged.
    index: ?[]const u8 = null,
    /// What says that a merge or the like is not finished
    unfinished: ?[]const u8 = null,
    /// The folders of the linked worktrees, by the branch that is checked out there
    worktrees: std.StringArrayHashMapUnmanaged([]const u8) = .empty,
};

/// What git made of two commits
const Combined = struct {
    tree: []const u8,
    /// The versions of the files that it could not merge, as lines for `git update-index`
    conflicts: []const []const u8 = &.{},
};

const Merger = struct {
    io: std.Io,
    arena: Allocator,
    environ: *std.process.Environ.Map,
    task: repository.Task,
    here: []const u8,
    /// The state that git looks at, for messages
    at: []const u8 = "",

    base: State = .{},
    own: State = .{},
    their: State = .{},
    /// What HEAD becomes
    head: Head = .{},
    /// A commit of the parent that does not merge into HEAD, and how far git came
    open: ?struct { commit: []const u8, files: Combined } = null,
    /// New values of references. Null deletes one.
    updates: std.StringArrayHashMapUnmanaged(?[]const u8) = .empty,
    is_complete: bool = true,

    fn merge(self: *Merger) !u8 {
        const cwd = std.Io.Dir.cwd();
        for ([_][]const u8{ scratch, "own/objects", "own/info" }) |path| try cwd.createDirPath(self.io, path);
        // It counts before the attributes that the project itself sets
        try cwd.writeFile(self.io, .{ .sub_path = "own/info/attributes", .data = "* merge=agentfs\n" });
        try self.environ.put("GIT_NO_LAZY_FETCH", "1");
        try self.useObjects("own/objects", self.task.dropped_by != null);
        inline for (.{ "their", "base", "own" }) |version| {
            self.at = @field(self.task, version);
            // Git reads no configuration that comes from a sandbox
            @field(self, version).settings = try self.replaceSettings(version);
            try self.read(version, &@field(self, version));
        }

        const project = try repository.projectOf(self.arena, self.task.path, lastOf(self.own.settings, "core.worktree"));
        try self.environ.put(project_key, project orelse "");
        self.head = self.own.head;
        if (self.task.by_hand) return self.mergeByHand();
        if (self.their.unfinished) |reason| {
            self.say("{s}", .{reason});
            return unfinished_in_parent;
        }
        if (self.own.unfinished) |reason| if (!self.their.head.eql(self.base.head) or !same(self.their.index, self.base.index)) {
            self.say("{s}", .{reason});
            return unfinished;
        };
        try self.setIdentity();
        try self.mergeShallow();
        try self.mergeHead();
        try self.listFiles();
        try self.mergeReferences();
        try self.checkWorktrees();
        try self.writeReferences();
        try self.mergeIndex();
        try self.mergeStash();
        try self.checkObjects();
        try self.mergeSettings();
        return if (self.is_complete) 0 else has_conflicts;
    }

    // --- git ---

    const Ended = struct { code: u8, text: []const u8 };

    fn git(self: *Merger, version: []const u8, arguments: []const []const u8, input: []const u8) !Ended {
        const cwd = std.Io.Dir.cwd();
        try cwd.writeFile(self.io, .{ .sub_path = "input", .data = input });
        const in = try cwd.openFile(self.io, "input", .{});
        defer in.close(self.io);
        const out = try cwd.createFile(self.io, "output", .{});
        defer out.close(self.io);
        const errors = try cwd.createFile(self.io, "errors", .{});
        defer errors.close(self.io);
        const start = try std.fmt.allocPrint(self.arena, "--git-dir={s}/{s}", .{ self.here, version });
        var child = std.process.spawn(self.io, .{
            .argv = try std.mem.concat(self.arena, []const u8, &.{ &.{ "git", start }, arguments }),
            .environ_map = self.environ,
            .stdin = .{ .file = in },
            .stdout = .{ .file = out },
            .stderr = .{ .file = errors },
        }) catch |err| {
            self.say("cannot start git: {t}", .{err});
            return error.GitFailed;
        };
        const term = try child.wait(self.io);
        if (term != .exited) return error.GitCrashed;
        return .{ .code = term.exited, .text = try cwd.readFileAlloc(self.io, "output", self.arena, .unlimited) };
    }

    /// Run a command that has to work. Returns its output without the last line end.
    fn need(self: *Merger, version: []const u8, arguments: []const []const u8, input: []const u8) ![]const u8 {
        const ended = try self.git(version, arguments, input);
        if (ended.code == 0) return std.mem.trimEnd(u8, ended.text, "\n");
        return self.fail(arguments[0]);
    }

    /// Tell what went wrong in the last command.
    fn fail(self: *Merger, command: []const u8) error{GitFailed} {
        self.say("git {s} in {s}: {s}", .{ command, self.at, self.lastErrors() catch "no memory" });
        return error.GitFailed;
    }

    /// Run a command that can say no with the exit code 1. Then this is null.
    fn ask(self: *Merger, version: []const u8, arguments: []const []const u8) !?[]const u8 {
        const ended = try self.git(version, arguments, "");
        return switch (ended.code) {
            0 => std.mem.trimEnd(u8, ended.text, "\n"),
            1 => null,
            else => self.fail(arguments[0]),
        };
    }

    fn lastErrors(self: *Merger) ![]const u8 {
        return std.mem.trimEnd(u8, try std.Io.Dir.cwd().readFileAlloc(self.io, "errors", self.arena, .unlimited), "\n");
    }

    /// Find out whether the disk is full. git does not always say so when it cannot write.
    fn tryToWrite(self: *Merger) !void {
        const cwd = std.Io.Dir.cwd();
        try cwd.createDirPath(self.io, "trial");
        // btrfs keeps small files with their names, and has other space for large ones
        for (0..1000) |number| try cwd.writeFile(self.io, .{ .sub_path = try std.fmt.allocPrint(self.arena, "trial/{d}", .{number}), .data = &@as([1500]u8, @splat('x')) });
        const large = try self.arena.alloc(u8, 16 << 20);
        @memset(large, 'x');
        try cwd.writeFile(self.io, .{ .sub_path = "trial/large", .data = large });
    }

    /// Tell the reader of the conflict. The daemon takes what this program prints.
    fn say(self: *Merger, comptime format: []const u8, values: anytype) void {
        const line = std.fmt.allocPrint(self.arena, format ++ "\n", values) catch return;
        sys.writeAll(linux.STDOUT_FILENO, line) catch {};
    }

    /// Say where git writes objects, and whether it finds those that one side deleted.
    fn useObjects(self: *Merger, folder: []const u8, with_dropped: bool) !void {
        const here = self.here;
        try self.environ.put("GIT_OBJECT_DIRECTORY", try std.fs.path.join(self.arena, &.{ here, folder }));
        const dropped = if (with_dropped) try std.fmt.allocPrint(self.arena, ":{s}/dropped/objects", .{here}) else "";
        try self.environ.put("GIT_ALTERNATE_OBJECT_DIRECTORIES", try std.fmt.allocPrint(self.arena, "{s}/objects{s}", .{ here, dropped }));
    }

    fn exists(self: *Merger, version: []const u8, name: []const u8) !bool {
        const path = try std.fs.path.join(self.arena, &.{ version, name });
        std.Io.Dir.cwd().access(self.io, path, .{}) catch |err| return if (err == error.FileNotFound) false else err;
        return true;
    }

    // --- the three states ---

    fn read(self: *Merger, version: []const u8, state: *State) !void {
        // Both sides can have made the repository
        const is_there = try self.exists(version, "HEAD");
        if (is_there) {
            var lines = std.mem.tokenizeScalar(u8, try self.need(version, &.{ "for-each-ref", "--format=%(objectname) %(refname) %(symref)" }, ""), '\n');
            while (lines.next()) |line| {
                var parts = std.mem.splitScalar(u8, line, ' ');
                const object, const name, const target = .{ parts.next().?, parts.next().?, parts.next().? };
                const value = if (target.len > 0) try std.mem.concat(self.arena, u8, &.{ link, target }) else object;
                try state.references.put(self.arena, name, value);
            }
            state.head = .{
                .branch = try self.ask(version, &.{ "symbolic-ref", "-q", "HEAD" }),
                .commit = try self.ask(version, &.{ "rev-parse", "-q", "--verify", "HEAD" }),
            };
        }
        state.index = try self.treeOfIndex(version, scratch);
        if (state.index == null) state.unfinished = "Some files in the index still have to be merged.";
        for (repository.unfinished) |name| {
            if (try self.exists(version, name)) state.unfinished = try std.fmt.allocPrint(self.arena, "There is a {s}.", .{name});
        }
        if (!try self.exists(version, "worktrees")) return;
        var folder: []const u8 = "";
        var lines = std.mem.tokenizeScalar(u8, try self.need(version, &.{ "worktree", "list", "--porcelain", "-z" }, ""), 0);
        while (lines.next()) |line| {
            if (std.mem.startsWith(u8, line, "worktree ")) {
                folder = line["worktree ".len..];
                // It can be noted as seen from the repository
                if (std.mem.startsWith(u8, folder, self.here)) folder = std.mem.trimStart(u8, folder[self.here.len..], "/");
            }
            if (std.mem.startsWith(u8, line, "branch ")) try state.worktrees.put(self.arena, line["branch ".len..], folder);
        }
    }

    /// Null when some files wait to be merged.
    fn treeOfIndex(self: *Merger, version: []const u8, objects: []const u8) !?[]const u8 {
        // git adds something to an index that it makes a tree of, so it gets a copy
        const cwd = std.Io.Dir.cwd();
        cwd.deleteFile(self.io, "index") catch |err| if (err != error.FileNotFound) return err;
        const is_there = try self.exists(version, "HEAD");
        if (is_there and try self.exists(version, "index")) {
            const data = try cwd.readFileAlloc(self.io, try std.fs.path.join(self.arena, &.{ version, "index" }), self.arena, .unlimited);
            try cwd.writeFile(self.io, .{ .sub_path = "index", .data = data });
        }
        try self.environ.put("GIT_INDEX_FILE", try std.fs.path.join(self.arena, &.{ self.here, "index" }));
        defer _ = self.environ.swapRemove("GIT_INDEX_FILE");
        try self.useObjects(objects, self.task.dropped_by != null);
        defer self.useObjects("own/objects", self.task.dropped_by != null) catch unreachable;
        const place = if (is_there) version else "own";
        if ((try self.need(place, &.{ "ls-files", "--unmerged" }, "")).len > 0) return null;
        return try self.need(place, &.{ "write-tree", "--missing-ok" }, "");
    }

    /// Put the configuration of a version aside. In its place comes one that says no more than
    /// git needs to read the files.
    fn replaceSettings(self: *Merger, version: []const u8) !Settings {
        const cwd = std.Io.Dir.cwd();
        const path = try std.fs.path.join(self.arena, &.{ version, "config" });
        const aside = try std.fmt.allocPrint(self.arena, "{s}.config", .{version});
        cwd.rename(path, cwd, aside, self.io) catch |err| if (err == error.FileNotFound) try cwd.writeFile(self.io, .{ .sub_path = aside, .data = "" }) else return err;

        var settings: Settings = .empty;
        var entries = std.mem.tokenizeScalar(u8, try self.need("none", &.{ "config", "--file", aside, "--list", "-z" }, ""), 0);
        while (entries.next()) |entry| {
            const end = std.mem.findScalar(u8, entry, '\n');
            const known = try settings.getOrPutValue(self.arena, entry[0 .. end orelse entry.len], .empty);
            try known.value_ptr.append(self.arena, if (end) |at| entry[at + 1 ..] else "true");
        }

        var text: std.Io.Writer.Allocating = .init(self.arena);
        try text.writer.print(
            \\[core]
            \\bare = true
            \\fsync = none
            \\[merge "agentfs"]
            \\name = agentfs
            \\driver = {s} {s} %O %A %B %P
            \\recursive = text
            \\[merge]
            \\directoryRenames = true
            \\
        , .{ runner.own_program, content_command });
        if (!isSet(settings, "core.bare", false) and !settings.contains("core.logallrefupdates")) try text.writer.writeAll("[core]\nlogallrefupdates = true\n");
        for (settings.keys(), settings.values()) |key, values| {
            const is_wanted = for ([_][]const u8{ "core.repositoryformatversion", "core.logallrefupdates", "core.sharedrepository" }) |name| {
                if (std.mem.eql(u8, key, name)) break true;
            } else std.mem.startsWith(u8, key, "extensions.") and !std.mem.eql(u8, key, "extensions.worktreeconfig");
            if (!is_wanted) continue;
            const value = values.getLast();
            for (key) |letter| if (!std.ascii.isAlphanumeric(letter) and letter != '.') return error.UnknownSetting;
            for (value) |letter| if (!std.ascii.isAlphanumeric(letter) and std.mem.findScalar(u8, "-_./", letter) == null) return error.UnknownSetting;
            const dot = std.mem.findScalar(u8, key, '.').?;
            try text.writer.print("[{s}]\n{s} = {s}\n", .{ key[0..dot], key[dot + 1 ..], value });
        }
        if (try self.exists(version, "HEAD")) try cwd.writeFile(self.io, .{ .sub_path = path, .data = text.written() });
        return settings;
    }

    /// Commits get the name that git used in the view before.
    fn setIdentity(self: *Merger) !void {
        const name = lastOf(self.own.settings, "user.name");
        const email = lastOf(self.own.settings, "user.email");
        for ([_][]const []const u8{
            &.{ "log", "-g", "-1", "--format=%gn%n%ge", "HEAD", "--" },
            &.{ "log", "-1", "--format=%cn%n%ce", "HEAD", "--" },
        }) |command| {
            const known: Ended = if (name != null and email != null) .{ .code = 0, .text = "" } else try self.git("own", command, "");
            // There is no commit yet
            if (known.code != 0) continue;
            var lines = std.mem.splitScalar(u8, known.text, '\n');
            try self.useIdentity(name orelse lines.next() orelse "", email orelse lines.next() orelse "");
            // Not every name can be in a commit
            if ((try self.git("own", &.{ "var", "GIT_COMMITTER_IDENT" }, "")).code == 0) return;
        }
        try self.useIdentity("agentfs", "agentfs@localhost");
    }

    fn useIdentity(self: *Merger, name: []const u8, email: []const u8) !void {
        for ([_][]const u8{ "GIT_AUTHOR_NAME", "GIT_COMMITTER_NAME" }) |key| try self.environ.put(key, name);
        for ([_][]const u8{ "GIT_AUTHOR_EMAIL", "GIT_COMMITTER_EMAIL" }) |key| try self.environ.put(key, email);
    }

    // --- commits ---

    /// Null when one of them is no commit.
    fn isAncestor(self: *Merger, old: []const u8, new: []const u8) !?bool {
        return switch ((try self.git("own", &.{ "merge-base", "--is-ancestor", old, new }, "")).code) {
            0 => true,
            1 => false,
            else => null,
        };
    }

    /// Without a commit, there are no files yet.
    fn treeOf(self: *Merger, wanted: ?[]const u8) ![]const u8 {
        const id = wanted orelse return self.need("own", &.{ "hash-object", "-t", "tree", "--stdin" }, "");
        return self.need("own", &.{ "rev-parse", "--verify", try std.mem.concat(self.arena, u8, &.{ id, "^{tree}" }) }, "");
    }

    fn commit(self: *Merger, tree: []const u8, parents: []const []const u8, message: []const u8) ![]const u8 {
        var arguments: std.ArrayList([]const u8) = .empty;
        try arguments.appendSlice(self.arena, &.{ "commit-tree", tree, "-m", message });
        for (parents) |parent| try arguments.appendSlice(self.arena, &.{ "-p", parent });
        return self.need("own", arguments.items, "");
    }

    fn combine(self: *Merger, own: []const u8, their: []const u8) !Combined {
        const ended = try self.git("own", &.{ "merge-tree", "--write-tree", "-z", "--no-messages", "--allow-unrelated-histories", own, their }, "");
        if (ended.code > 1) return self.fail("merge-tree");
        var parts = std.mem.tokenizeScalar(u8, ended.text, 0);
        const tree = parts.next() orelse return error.UnexpectedOutput;
        var conflicts: std.ArrayList([]const u8) = .empty;
        while (parts.next()) |entry| try conflicts.append(self.arena, entry);
        return .{ .tree = tree, .conflicts = conflicts.items };
    }

    const Joined = union(enum) { commit: []const u8, conflict: Combined, no_commits };

    /// Find or make a commit that contains two others.
    fn join(self: *Merger, own: []const u8, their: []const u8, their_name: ?[]const u8, own_name: ?[]const u8) !Joined {
        if (try self.isAncestor(their, own) orelse return .no_commits) return .{ .commit = own };
        if (try self.isAncestor(own, their) orelse return .no_commits) return .{ .commit = their };
        const combined = try self.combine(own, their);
        if (combined.conflicts.len > 0) return .{ .conflict = combined };
        return .{ .commit = try self.commit(combined.tree, &.{ own, their }, try self.messageFor(their, their_name, own_name)) };
    }

    /// Like the message of `git pull`
    fn messageFor(self: *Merger, their: []const u8, their_name: ?[]const u8, own_name: ?[]const u8) ![]const u8 {
        const is_other = own_name != null and !same(own_name, their_name);
        return std.fmt.allocPrint(self.arena, "Merge {s} '{s}' of {s}{s}{s}", .{
            if (their_name == null) "commit" else "branch",
            short(their_name orelse their),
            self.task.their,
            if (is_other) " into " else "",
            if (is_other) short(own_name.?) else "",
        });
    }

    /// The files of both sides have the content of both commits. So whoever moved HEAD away
    /// from the common start has a part in the new one.
    fn mergeHead(self: *Merger) !void {
        const own, const their = .{ self.own.head, self.their.head };
        if (their.commit == null or their.eql(self.base.head)) return;
        if (own.eql(self.base.head)) {
            self.head = their;
            return;
        }
        const mine = own.commit orelse {
            // Every commit goes on from a branch that has none yet. Under another name, the
            // branch has nothing to do with the others.
            if (same(own.branch, their.branch)) self.head = their;
            return;
        };
        switch (try self.join(mine, their.commit.?, their.branch, own.branch)) {
            .commit => |new| self.head.commit = new,
            .conflict => |files| self.open = .{ .commit = their.commit.?, .files = files },
            .no_commits => return self.fail("merge-base"),
        }
        const open = self.open orelse return;
        self.is_complete = false;
        const message = try self.messageFor(open.commit, their.branch, own.branch);
        for ([_][2][]const u8{
            .{ "own/MERGE_HEAD", open.commit },
            .{ "own/MERGE_MSG", message },
        }) |file| try std.Io.Dir.cwd().writeFile(self.io, .{ .sub_path = file[0], .data = try std.mem.concat(self.arena, u8, &.{ file[1], "\n" }) });
        try std.Io.Dir.cwd().writeFile(self.io, .{ .sub_path = "own/MERGE_MODE", .data = "" });
        self.say("The commits of {s} do not merge into HEAD without help. As after `git merge`, put these files in order, add them and commit: {s}", .{ self.task.their, try self.namesIn(open.files) });
    }

    fn namesIn(self: *Merger, combined: Combined) ![]const u8 {
        var names: std.StringArrayHashMapUnmanaged(void) = .empty;
        for (combined.conflicts) |entry| try names.put(self.arena, pathOf(entry), {});
        const shown = try std.mem.join(self.arena, ", ", names.keys()[0..@min(names.count(), max_names)]);
        return if (names.count() <= max_names) shown else std.fmt.allocPrint(self.arena, "{s} and {d} more", .{ shown, names.count() - max_names });
    }

    // --- files ---

    /// A file in a commit. Null when it is not there.
    const Blob = ?repository.Committed.Version;
    const Changed = std.StringArrayHashMapUnmanaged([2]Blob);

    fn sameBlob(a: Blob, b: Blob) bool {
        if (a == null or b == null) return a == null and b == null;
        return std.mem.eql(u8, a.?.id, b.?.id) and std.mem.eql(u8, a.?.mode, b.?.mode);
    }

    /// Whether a path has the same kind of file wherever there is one, and what the daemon can
    /// look at: no submodule.
    fn areAlike(versions: [3]Blob) bool {
        var kind: ?changes.Kind = null;
        for (versions) |version| if (version) |blob| {
            if (blob.kind() == .other or (kind orelse blob.kind()) != blob.kind()) return false;
            kind = blob.kind();
        };
        return kind != null;
    }

    fn changesBetween(self: *Merger, old: []const u8, new: []const u8) !Changed {
        var found: Changed = .empty;
        var parts = std.mem.tokenizeScalar(u8, try self.need("own", &.{ "diff-tree", "-r", "-z", "--raw", "--no-renames", old, new }, ""), 0);
        while (parts.next()) |line| {
            const path = parts.next() orelse return error.UnexpectedOutput;
            // ":100644 100755 ID ID M"
            var fields = std.mem.splitScalar(u8, line[1..], ' ');
            const modes = .{ fields.next().?, fields.next().? };
            const ids = .{ fields.next().?, fields.next().? };
            var versions: [2]Blob = @splat(null);
            inline for (0..2) |side| {
                if (!std.mem.eql(u8, modes[side], "000000")) versions[side] = .{ .mode = modes[side], .id = ids[side] };
            }
            try found.put(self.arena, path, versions);
        }
        return found;
    }

    /// List the files that differ between the commits of the two sides, or from the new one. The
    /// daemon merges the files of the two views from their last common checkpoint, which can give
    /// something else than git: one side can have thrown away what the other one committed, or
    /// both pulled the same commits. A file that both sides had committed gets what is in the
    /// new commit.
    fn listFiles(self: *Merger) !void {
        const own = self.own.head.commit orelse return;
        const their = self.their.head.commit orelse return;
        if (std.mem.eql(u8, own, their) or isSet(self.own.settings, "core.bare", false)) return;
        const to_new = try self.changesBetween(own, try self.newTree());
        const to_their = try self.changesBetween(own, their);
        const from_base = try self.changesBetween(try self.treeOf(self.base.head.commit), own);
        var skipped: std.StringHashMapUnmanaged(void) = .empty;
        if (self.open) |open| for (open.files.conflicts) |entry| try skipped.put(self.arena, pathOf(entry), {});

        var files: std.ArrayList(repository.Committed.File) = .empty;
        var wanted: std.ArrayList(u8) = .empty;
        var count: usize = 0;
        // The daemon merges the expected ones like this anyway, so they come last
        for ([_]bool{ false, true }) |is_expected| for ([_]Changed{ to_new, to_their }, 0..) |changed, round| {
            for (changed.keys(), changed.values()) |path, versions| {
                if ((round == 1 and to_new.contains(path)) or skipped.contains(path)) continue;
                const one = versions[0];
                const two = if (to_their.get(path)) |change| change[1] else one;
                const result = if (to_new.get(path)) |change| change[1] else one;
                const start = if (from_base.get(path)) |change| change[0] else one;
                if (is_expected != if (sameBlob(two, start)) sameBlob(result, one) else sameBlob(one, start) and sameBlob(result, two)) continue;
                if (!areAlike(.{ one, two, result })) continue;
                const is_new = result != null and !hasContent(one, result.?) and !hasContent(two, result.?);
                try files.append(self.arena, .{
                    .path = path,
                    .own = one,
                    .their = two,
                    .result = result,
                    .copy = if (is_new) count else null,
                    .is_expected = is_expected,
                });
                if (!is_new) continue;
                count += 1;
                try wanted.print(self.arena, "{s}\n", .{result.?.id});
            }
        };
        if (files.items.len == 0) return;

        const cwd = std.Io.Dir.cwd();
        try cwd.createDir(self.io, repository.copies_name, .default_dir);
        const contents: Ended = if (count == 0) .{ .code = 0, .text = "" } else try self.git("own", &.{ "cat-file", "--batch" }, wanted.items);
        if (contents.code != 0) return self.fail("cat-file");
        var rest = contents.text;
        for (0..count) |number| {
            // "ID blob SIZE", then the content
            const end = std.mem.findScalar(u8, rest, '\n') orelse return self.fail("cat-file");
            const size = std.fmt.parseInt(usize, rest[(std.mem.findScalarLast(u8, rest[0..end], ' ') orelse 0) + 1 .. end], 10) catch return self.fail("cat-file");
            const name = try std.fmt.allocPrint(self.arena, "{s}/{d}", .{ repository.copies_name, number });
            try cwd.writeFile(self.io, .{ .sub_path = name, .data = rest[end + 1 ..][0..size] });
            rest = rest[end + 1 + size + 1 ..];
        }
        // The daemon keeps the list in memory. Without the last ones, it still gets most right.
        while (true) : (files.items.len /= 2) {
            const text = try std.json.Stringify.valueAlloc(self.arena, repository.Committed{
                .worktree = lastOf(self.own.settings, "core.worktree"),
                .has_modes = isSet(self.own.settings, "core.filemode", true),
                .files = files.items,
            }, .{});
            if (text.len <= repository.max_committed) return cwd.writeFile(self.io, .{ .sub_path = repository.committed_name, .data = text });
        }
    }

    fn hasContent(blob: Blob, wanted: repository.Committed.Version) bool {
        return blob != null and std.mem.eql(u8, blob.?.id, wanted.id);
    }

    /// The files of the new HEAD. When it needs help, those that git could merge.
    fn newTree(self: *Merger) ![]const u8 {
        return if (self.open) |open| open.files.tree else self.treeOf(self.head.commit);
    }

    // --- references ---

    fn mergeReferences(self: *Merger) !void {
        var names: std.StringArrayHashMapUnmanaged(void) = .empty;
        for ([_]*const State{ &self.base, &self.own, &self.their }) |state| {
            for (state.references.keys()) |name| try names.put(self.arena, name, {});
        }
        for (names.keys()) |name| {
            if (std.mem.eql(u8, name, stash) or same(name, self.head.branch)) continue;
            const base, const own, const their = .{ self.base.references.get(name), self.own.references.get(name), self.their.references.get(name) };
            if (same(their, base) or same(their, own)) continue;
            // What one side deleted comes back when the other one went on with it
            if (own == null or same(own, base)) {
                try self.updates.put(self.arena, name, their);
            } else if (their) |value| {
                try self.mergeReference(name, own.?, value);
            }
        }
        if (self.head.branch) |branch| try self.mergeBranchOfHead(branch);
        if (self.open) |open| if (!try self.isNamed(open.commit)) {
            _ = try self.keep(self.task.their, self.their.head.branch orelse "refs/HEAD", open.commit);
        };
        try self.checkNames();
        try self.dropKept();
    }

    /// Whether a reference leads to a commit. The next fetch can move one to a remote.
    fn isNamed(self: *Merger, id: []const u8) !bool {
        for ([_][]const []const u8{ self.own.references.keys(), self.updates.keys() }) |names| for (names) |name| {
            if (!std.mem.startsWith(u8, name, "refs/remotes/") and same(self.valueOf(name), id)) return true;
        };
        // The branch of the parent can be merged already, when the view has another one
        const branch = self.valueOf(self.their.head.branch orelse return false) orelse return false;
        return try self.isAncestor(id, branch) orelse false;
    }

    /// git has a file or a line for each reference, and no two of them can be `a` and `a/b`.
    /// Where each side has one of these, the view keeps its own.
    fn checkNames(self: *Merger) !void {
        var refused: std.StringArrayHashMapUnmanaged([]const u8) = .empty;
        for ([_]References{ self.own.references, self.their.references }) |references| for (references.keys()) |name| {
            if (self.valueOf(name) == null) continue;
            var folder = std.fs.path.dirnamePosix(name);
            while (folder) |other| : (folder = std.fs.path.dirnamePosix(other)) {
                if (self.valueOf(other) == null) continue;
                const new, const old = if (self.own.references.contains(name)) .{ other, name } else .{ name, other };
                try refused.put(self.arena, new, old);
            }
        };
        for (refused.keys(), refused.values()) |name, old| {
            const value = self.updates.fetchSwapRemove(name).?.value.?;
            if (std.mem.startsWith(u8, value, link)) continue;
            // The commit is still the right one for the files
            if (same(name, self.head.branch)) self.head.branch = null;
            self.is_complete = false;
            self.say("{s} of {s} cannot be here beside {s}. It is {s} now.", .{ short(name), self.task.their, short(old), try self.keep(self.task.their, name, value) });
        }
    }

    fn mergeBranchOfHead(self: *Merger, branch: []const u8) !void {
        const base = self.base.references.get(branch);
        for ([_]*const State{ &self.own, &self.their }, [_][]const u8{ self.task.own, self.task.their }) |state, place| {
            const value = state.references.get(branch) orelse continue;
            if (same(value, base)) continue;
            if (self.open) |open| if (std.mem.eql(u8, open.commit, value)) continue;
            if (self.head.commit) |new| if (try self.isAncestor(value, new) orelse false) continue;
            // It is not in HEAD of that side, so its content is not in the files
            self.is_complete = false;
            self.say("{s} has other commits in {s} as well. Take them in with `git merge {s}`.", .{ short(branch), place, try self.keep(place, branch, value) });
        }
        if (self.head.commit) |new| if (!same(new, self.own.references.get(branch))) try self.updates.put(self.arena, branch, new);
    }

    /// Decide about a reference that both sides moved.
    fn mergeReference(self: *Merger, name: []const u8, own: []const u8, their: []const u8) !void {
        if (std.mem.startsWith(u8, own, link) or std.mem.startsWith(u8, their, link)) return;
        if (std.mem.startsWith(u8, name, kept)) {
            // Commits of a third view wait on both sides
            if (!(try self.isAncestor(their, own) orelse false)) _ = try self.keep(self.task.their, name, their);
            return;
        }
        if (std.mem.startsWith(u8, name, "refs/heads/")) switch (try self.join(own, their, name, name)) {
            .commit => |new| return if (!std.mem.eql(u8, new, own)) try self.updates.put(self.arena, name, new),
            .conflict => |files| {
                self.is_complete = false;
                return self.say("{s} has commits in {s} that do not merge without help. Switch to it and run `git merge {s}`. Conflicts: {s}", .{
                    short(name), self.task.their, try self.keep(self.task.their, name, their), try self.namesIn(files),
                });
            },
            .no_commits => {},
        };
        if (std.mem.startsWith(u8, name, "refs/notes/") and try self.isAncestor(their, own) != null) {
            if (try self.ask("own", &.{ "notes", "--ref", name, "merge", "--quiet", their }) != null) return;
            _ = try self.ask("own", &.{ "notes", "--ref", name, "merge", "--abort" });
        }
        // Whoever asked the other repository last knows how it is
        if (std.mem.startsWith(u8, name, "refs/remotes/")) {
            if (try self.isNewer(their, own)) try self.updates.put(self.arena, name, their);
            return;
        }
        self.is_complete = false;
        self.say("Both sides changed {s}. The one of {s} is {s} now.", .{ name, self.task.their, try self.keep(self.task.their, name, their) });
    }

    fn isNewer(self: *Merger, new: []const u8, old: []const u8) !bool {
        if (try self.isAncestor(old, new) orelse false) return true;
        if (try self.isAncestor(new, old) orelse false) return false;
        // The branch was rewritten there
        return try self.timeOf(new) > try self.timeOf(old);
    }

    fn timeOf(self: *Merger, commit_id: []const u8) !u64 {
        return std.fmt.parseInt(u64, try self.need("own", &.{ "log", "-1", "--format=%ct", commit_id, "--" }, ""), 10);
    }

    /// What a reference has after the merge
    fn valueOf(self: *const Merger, name: []const u8) ?[]const u8 {
        return if (self.updates.get(name)) |value| value else self.own.references.get(name);
    }

    /// Give a commit that did not come in a name in the view. Returns it as git commands take
    /// it. `place` is a view or one of its checkpoints.
    fn keep(self: *Merger, place: []const u8, name: []const u8, value: []const u8) ![]const u8 {
        const folder = try keptFolder(self.arena, place);
        var number: usize = 2;
        var new = try std.mem.concat(self.arena, u8, &.{ folder, "/", name["refs/".len..] });
        // Commits from before can have a name that is a folder of this one
        while (!self.isFree(new)) : (number += 1) new = try std.fmt.allocPrint(self.arena, "{s}-{d}/{s}", .{ folder, number, name["refs/".len..] });
        try self.updates.put(self.arena, new, value);
        return new["refs/".len..];
    }

    fn keptFolder(arena: Allocator, place: []const u8) ![]const u8 {
        const view = place[0 .. std.mem.findScalar(u8, place, '@') orelse place.len];
        const folder = try std.mem.concat(arena, u8, &.{ kept, view });
        // A name in git cannot have two dots in a row, or end like a lock
        std.mem.replaceScalar(u8, folder[kept.len..], '.', '_');
        return folder;
    }

    fn isFree(self: *const Merger, name: []const u8) bool {
        for ([_][]const []const u8{ self.own.references.keys(), self.updates.keys() }) |names| for (names) |other| {
            const shorter, const longer = if (name.len < other.len) .{ name, other } else .{ other, name };
            if (shorter.len == longer.len or longer[shorter.len] != '/' or !std.mem.startsWith(u8, longer, shorter)) continue;
            if (self.valueOf(other) != null) return false;
        };
        return true;
    }

    /// Delete the names of commits that somebody merged since.
    fn dropKept(self: *Merger) !void {
        for (self.own.references.keys(), self.own.references.values()) |name, value| {
            if (!std.mem.startsWith(u8, name, kept) or self.updates.contains(name)) continue;
            const end = std.mem.findScalarPos(u8, name, kept.len, '/') orelse continue;
            const first = try std.mem.concat(self.arena, u8, &.{ "refs/", name[end + 1 ..] });
            const new = (if (std.mem.eql(u8, first, "refs/HEAD")) self.head.commit else self.valueOf(first)) orelse continue;
            if (same(new, value) or try self.isAncestor(value, new) orelse false) try self.updates.put(self.arena, name, null);
        }
    }

    /// Bring what is new in the parent under names of its own. Somebody goes on from there.
    fn mergeByHand(self: *Merger) !u8 {
        try self.setIdentity();
        try self.mergeShallow();
        const their = self.their.head;
        if (their.branch == null and !their.eql(self.base.head)) if (their.commit) |id| {
            _ = try self.keep(self.task.their, "refs/HEAD", id);
        };
        for (self.their.references.keys(), self.their.references.values()) |name, value| {
            if (same(value, self.base.references.get(name)) or same(value, self.own.references.get(name))) continue;
            if (std.mem.eql(u8, name, stash) or std.mem.startsWith(u8, name, kept) or std.mem.startsWith(u8, value, link)) continue;
            _ = try self.keep(self.task.their, name, value);
        }
        try self.dropKept();
        try self.writeReferences();
        // This list has a place for those of both
        try self.mergeStash();
        try std.Io.Dir.cwd().writeFile(self.io, .{ .sub_path = repository.needs_name, .data = "" });
        try self.restoreSettings();
        self.say("The references that {s} changed are in {s}. Merge them by hand.", .{ self.task.their, try keptFolder(self.arena, self.task.their) });
        return has_conflicts;
    }

    /// git moves no branch that is checked out in a linked worktree. The files there would seem
    /// to undo the new commits.
    fn checkWorktrees(self: *Merger) !void {
        for (self.own.worktrees.keys(), self.own.worktrees.values()) |branch, folder| {
            const own, const base = .{ self.own.references.get(branch), self.base.references.get(branch) };
            // When only the parent worked there, its files come as well
            if (same(self.valueOf(branch), own) or (same(own, base) and self.base.worktrees.contains(branch))) continue;
            self.say("{s} has other commits in {s}, and is checked out in the worktree {s}. Switch to something else there first.", .{ short(branch), self.task.their, folder });
            return error.GitFailed;
        }
        for (self.their.worktrees.keys(), self.their.worktrees.values()) |branch, folder| {
            if (self.own.worktrees.contains(branch) or self.base.worktrees.contains(branch)) continue;
            if (same(self.valueOf(branch), self.their.references.get(branch))) continue;
            self.say("{s} is checked out in the worktree {s} of {s}, and has other commits here. Rename the branch, or switch to something else there first.", .{ short(branch), folder, self.task.their });
            return error.GitFailed;
        }
    }

    fn writeReferences(self: *Merger) !void {
        const reason = try std.fmt.allocPrint(self.arena, "agentfs: rebase on {s}", .{self.task.their});
        const command: []const []const u8 = &.{ "update-ref", "--no-deref", "-m", reason, "--stdin" };
        // First what goes: `a` has to be gone before there can be `a/b`
        for ([_]bool{ true, false }) |is_deletion| {
            var lines: std.ArrayList(u8) = .empty;
            for (self.updates.keys(), self.updates.values()) |name, value| {
                if ((value == null) != is_deletion) continue;
                const new = value orelse {
                    try lines.print(self.arena, "delete {s}\n", .{name});
                    continue;
                };
                if (std.mem.startsWith(u8, new, link)) {
                    _ = try self.need("own", &.{ "symbolic-ref", "-m", reason, name, new[link.len..] }, "");
                } else {
                    try lines.print(self.arena, "update {s} {s}\n", .{ name, new });
                }
            }
            if (lines.items.len > 0) _ = try self.need("own", command, lines.items);
        }
        if (self.head.branch) |branch| {
            if (!same(branch, self.own.head.branch)) _ = try self.need("own", &.{ "symbolic-ref", "-m", reason, "HEAD", branch }, "");
        } else if (!self.head.eql(self.own.head)) {
            _ = try self.need("own", &.{ "update-ref", "--no-deref", "-m", reason, "HEAD", self.head.commit.? }, "");
        }
    }

    // --- the index ---

    fn mergeIndex(self: *Merger) !void {
        if (self.own.unfinished != null) return;
        const heads = .{ try self.treeOf(self.own.head.commit), try self.treeOf(self.their.head.commit) };
        const own = self.own.index.?;
        const their = self.their.index orelse heads[1];
        const committed = try self.newTree();
        var new: Combined = .{ .tree = committed };
        // By path. The three versions take the place of a file that git could not merge.
        var entries: std.StringArrayHashMapUnmanaged(std.ArrayList([]const u8)) = .empty;
        if (!same(own, heads[0]) or !same(their, heads[1])) {
            // The result refers to these trees
            for ([_][]const u8{ "base", "own", "their" }) |version| _ = try self.treeOfIndex(version, "own/objects");
            new = try self.combineStaged(self.base.index orelse try self.treeOf(self.base.head.commit), own, their);
            try self.addEntries(&entries, new);
            const staged = .{ try self.changesBetween(heads[0], own), try self.changesBetween(heads[1], their) };
            const others = try self.changesBetween(new.tree, committed);
            for (others.keys(), others.values()) |path, versions| {
                // What both sides had committed is as in the new commit
                if (self.own.head.commit == null or staged[0].contains(path) or staged[1].contains(path)) continue;
                const entry = try entries.getOrPutValue(self.arena, path, .empty);
                entry.value_ptr.clearRetainingCapacity();
                if (versions[1]) |blob| try entry.value_ptr.append(self.arena, try std.fmt.allocPrint(self.arena, "{s} {s} 0\t{s}", .{ blob.mode, blob.id, path }));
            }
            if (new.conflicts.len > 0) {
                self.is_complete = false;
                self.say("Staged changes do not merge without help. Put these files in order and add them: {s}", .{try self.namesIn(new)});
            }
        }
        if (self.open) |open| try self.addEntries(&entries, open.files);
        if (entries.count() == 0 and same(new.tree, own)) return;

        // Entries that stay keep the times of their files
        _ = try self.need("own", &.{ "read-tree", "-i", "-m", new.tree }, "");
        if (entries.count() == 0) return;
        var lines: std.Io.Writer.Allocating = .init(self.arena);
        const none = try self.arena.alloc(u8, own.len);
        @memset(none, '0');
        for (entries.keys(), entries.values()) |path, versions| {
            try lines.writer.print("0 {s}\t{s}\x00", .{ none, path });
            for (versions.items) |entry| try lines.writer.print("{s}\x00", .{entry});
        }
        _ = try self.need("own", &.{ "update-index", "-z", "--index-info" }, lines.written());
    }

    fn addEntries(self: *Merger, entries: *std.StringArrayHashMapUnmanaged(std.ArrayList([]const u8)), combined: Combined) !void {
        for (combined.conflicts) |entry| _ = entries.swapRemove(pathOf(entry));
        for (combined.conflicts) |entry| {
            const known = try entries.getOrPutValue(self.arena, pathOf(entry), .empty);
            try known.value_ptr.append(self.arena, entry);
        }
    }

    fn combineStaged(self: *Merger, base: []const u8, own: []const u8, their: []const u8) !Combined {
        if (same(their, base) or same(their, own)) return .{ .tree = own };
        if (same(own, base)) return .{ .tree = their };
        // git only merges commits
        const start = try self.commit(base, &.{}, "base");
        return self.combine(try self.commit(own, &.{start}, "own"), try self.commit(their, &.{start}, "their"));
    }

    // --- the rest ---

    const Stashed = struct { commit: []const u8, date: []const u8, message: []const u8 };

    /// The stashes of a version, the newest first
    fn stashesOf(self: *Merger, version: []const u8, state: *const State) ![]const Stashed {
        if (!state.references.contains(stash)) return &.{};
        const text = try self.need(version, &.{ "log", "-g", "--format=%H %ct %gs", stash, "--" }, "");
        var found: std.ArrayList(Stashed) = .empty;
        var lines = std.mem.tokenizeScalar(u8, text, '\n');
        while (lines.next()) |line| {
            var parts = std.mem.splitScalar(u8, line, ' ');
            try found.append(self.arena, .{ .commit = parts.next().?, .date = parts.next().?, .message = parts.rest() });
        }
        return found.items;
    }

    /// The stashes are a list, which git keeps in the log of one reference.
    fn mergeStash(self: *Merger) !void {
        const base = try self.stashesOf("base", &self.base);
        const own = try self.stashesOf("own", &self.own);
        const their = try self.stashesOf("their", &self.their);
        var new: std.ArrayList(Stashed) = .empty;
        for (own) |entry| if (!has(base, entry)) try new.append(self.arena, entry);
        for (their) |entry| if (!has(base, entry) and !has(own, entry)) try new.append(self.arena, entry);
        for (own) |entry| if (has(base, entry) and has(their, entry)) try new.append(self.arena, entry);
        const is_same = new.items.len == own.len and for (new.items, own) |a, b| {
            if (!std.mem.eql(u8, a.commit, b.commit)) break false;
        } else true;
        if (is_same) return;
        if (own.len > 0) _ = try self.need("own", &.{ "update-ref", "-d", stash }, "");
        var left = new.items.len;
        while (left > 0) : (left -= 1) {
            const entry = new.items[left - 1];
            try self.environ.put("GIT_COMMITTER_DATE", try std.fmt.allocPrint(self.arena, "@{s} +0000", .{entry.date}));
            _ = try self.need("own", &.{ "update-ref", "--create-reflog", "-m", entry.message, stash, entry.commit }, "");
        }
        _ = self.environ.swapRemove("GIT_COMMITTER_DATE");
    }

    fn has(list: []const Stashed, wanted: Stashed) bool {
        return for (list) |entry| {
            if (std.mem.eql(u8, entry.commit, wanted.commit)) break true;
        } else false;
    }

    /// The file `shallow` lists the commits whose parents were not fetched.
    fn mergeShallow(self: *Merger) !void {
        var texts: [3][]const u8 = undefined;
        for ([_][]const u8{ "base/shallow", "own/shallow", "their/shallow" }, &texts) |path, *text| {
            text.* = std.Io.Dir.cwd().readFileAlloc(self.io, path, self.arena, .unlimited) catch |err| if (err == error.FileNotFound) "" else return err;
        }
        const base, const own, const their = texts;
        if (std.mem.eql(u8, their, base) or std.mem.eql(u8, their, own)) return;
        var all: std.StringArrayHashMapUnmanaged(void) = .empty;
        for ([_][]const u8{ if (std.mem.eql(u8, own, base)) "" else own, their }) |text| {
            var lines = std.mem.tokenizeScalar(u8, text, '\n');
            while (lines.next()) |line| try all.put(self.arena, line, {});
        }
        if (all.count() == 0) return std.Io.Dir.cwd().deleteFile(self.io, "own/shallow");
        const text = try std.mem.join(self.arena, "\n", all.keys());
        try std.Io.Dir.cwd().writeFile(self.io, .{ .sub_path = "own/shallow", .data = try std.mem.concat(self.arena, u8, &.{ text, "\n" }) });
    }

    /// When one side deleted objects, look whether the result can do without them.
    fn checkObjects(self: *Merger) !void {
        if (self.task.dropped_by != null and try self.needsDropped()) {
            try std.Io.Dir.cwd().writeFile(self.io, .{ .sub_path = repository.needs_name, .data = "" });
        }
    }

    fn needsDropped(self: *Merger) !bool {
        // That side has all that it needs itself, so only what comes on top can miss something
        const state = if (self.task.dropped_by.? == .own) &self.own else &self.their;
        var lines: std.ArrayList(u8) = .empty;
        for (state.references.values()) |value| if (!std.mem.startsWith(u8, value, link)) try lines.print(self.arena, "^{s}\n", .{value});
        if (state.head.commit) |id| try lines.print(self.arena, "^{s}\n", .{id});
        if (self.open) |open| try lines.print(self.arena, "{s}\n", .{open.commit});
        // git skips commits that only a log names when they are not there. So it makes the list
        // while all objects are.
        const list = try self.git("own", &.{ "rev-list", "--objects", "--missing=allow-any", "--all", "--reflog", "--indexed-objects", "--stdin" }, lines.items);
        if (list.code != 0) return true;
        var ids: std.ArrayList(u8) = .empty;
        var objects = std.mem.tokenizeScalar(u8, list.text, '\n');
        while (objects.next()) |line| try ids.print(self.arena, "{s}\n", .{line[0 .. std.mem.findScalar(u8, line, ' ') orelse line.len]});
        const empty = try self.treeOf(null);
        try self.useObjects("own/objects", false);
        if (std.mem.find(u8, try self.need("own", &.{ "cat-file", "--batch-check" }, ids.items), " missing") != null) return true;
        // git knows the empty tree also when it is not there
        const path = try std.fmt.allocPrint(self.arena, "{s}/{s}", .{ empty[0..2], empty[2..] });
        return std.mem.find(u8, ids.items, empty) != null and try self.exists("dropped/objects", path);
    }

    /// Take the keys that only the other side changed. Where both did, the view keeps its own.
    fn mergeSettings(self: *Merger) !void {
        const base, const own, const their = .{ self.base.settings, self.own.settings, self.their.settings };
        const path = "own.config";
        var keys: std.StringArrayHashMapUnmanaged(void) = .empty;
        for ([_]Settings{ base, their }) |settings| for (settings.keys()) |key| try keys.put(self.arena, key, {});
        for (keys.keys()) |key| {
            const new = valuesOf(their, key);
            if (sameValues(new, valuesOf(base, key)) or !sameValues(valuesOf(own, key), valuesOf(base, key))) continue;
            if (own.contains(key)) _ = try self.need("none", &.{ "config", "--file", path, "--unset-all", key }, "");
            for (new) |value| _ = try self.need("none", &.{ "config", "--file", path, "--add", key, value }, "");
        }
        try self.restoreSettings();
    }

    fn restoreSettings(self: *Merger) !void {
        const cwd = std.Io.Dir.cwd();
        try cwd.rename("own.config", cwd, "own/config", self.io);
    }
};

/// The path in a line of git's list of conflicts, "100644 ID 1\tPATH"
fn pathOf(entry: []const u8) []const u8 {
    return entry[std.mem.findScalar(u8, entry, '\t').? + 1 ..];
}

fn short(name: []const u8) []const u8 {
    const start = "refs/heads/";
    return if (std.mem.startsWith(u8, name, start)) name[start.len..] else name;
}

fn same(a: ?[]const u8, b: ?[]const u8) bool {
    if (a == null or b == null) return a == null and b == null;
    return std.mem.eql(u8, a.?, b.?);
}

fn valuesOf(settings: Settings, key: []const u8) []const []const u8 {
    return if (settings.get(key)) |values| values.items else &.{};
}

fn sameValues(a: []const []const u8, b: []const []const u8) bool {
    if (a.len != b.len) return false;
    return for (a, b) |one, two| {
        if (!std.mem.eql(u8, one, two)) break false;
    } else true;
}

/// Null when it is not set, or to nothing
fn lastOf(settings: Settings, key: []const u8) ?[]const u8 {
    const values = valuesOf(settings, key);
    return if (values.len > 0 and values[values.len - 1].len > 0) values[values.len - 1] else null;
}

fn isSet(settings: Settings, key: []const u8, default: bool) bool {
    const value = lastOf(settings, key) orelse return default;
    return for ([_][]const u8{ "true", "yes", "on", "1" }) |word| {
        if (std.ascii.eqlIgnoreCase(value, word)) break true;
    } else false;
}
