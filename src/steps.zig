//! Merge steps (D13): programs that make one file out of two versions.
//!
//! A rebase needs them when both sides changed the content of a file, or a git repository
//! (D12). They run while the sandboxes go on working, on copies in `steps/VIEW`. What a
//! program made counts as long as nobody changed the file in the view meanwhile.
//! `runner.zig` starts the programs.

const std = @import("std");
const linux = std.os.linux;
const changes = @import("changes.zig");
const git = @import("git.zig");
const keys = @import("keys.zig");
const merging = @import("merge.zig");
const repository = @import("repository.zig");
const runner = @import("runner.zig");
const store = @import("store.zig");
const sys = @import("sys.zig");

const Allocator = std.mem.Allocator;
const Error = store.Error;
const Item = merging.Item;
const Merge = merging.Merge;

/// Which program merges a file. The first rule that fits counts.
pub const Rule = struct {
    /// Without a slash it is about the name of a file, otherwise about its path in the view.
    /// `*` stands for any characters and `?` for one, but not for a slash. `**` stands for
    /// any folders.
    path: []const u8,
    /// The program and its arguments, with the placeholders of git's merge drivers: %O, %A
    /// and %B are the common start, the version of the view and the one of its parent. %A gets
    /// the result. `agentfs` is this program itself. Without a program, an agent or person has
    /// to merge such files.
    run: []const []const u8 = &.{},
    seconds: u32 = 10,

    fn needsOwnProgram(self: Rule) bool {
        return self.run.len > 0 and std.mem.eql(u8, self.run[0], own_program);
    }
};
const own_program = "agentfs";

/// For text that no rule of the workspace is about
const standard = [_]Rule{
    byKeys("*.json", .json),
    byKeys("*.jsonc", .json),
    byKeys("*.toml", .toml),
    byKeys("*.yaml", .yaml),
    byKeys("*.yml", .yaml),
    byKeys("*.csv", .csv),
    byKeys("*.tsv", .csv),
    by_lines,
};

pub const by_lines: Rule = .{
    .path = "*",
    .run = &.{ "git", "merge-file", "--quiet", "-L", "%X", "-L", "%S", "-L", "%Y", "%A", "%O", "%B" },
};

fn byKeys(comptime path: []const u8, comptime format: keys.Format) Rule {
    return .{ .path = path, .run = &.{ own_program, keys.command, @tagName(format), "%O", "%A", "%B", "%S", "%X", "%Y" } };
}
/// Text has no zero byte at the start, as for git
const text_start = 8000;
/// Lines that a conflict marker has, as for git
const marker_size = "7";
/// It goes into an attribute with what else there is to say
const max_message = 2048;

pub fn checkRules(rules: []const Rule) Error!void {
    if (rules.len > 64) return error.InvalidRule;
    for (rules) |rule| {
        if (rule.path.len == 0 or rule.path.len > 512 or std.mem.endsWith(u8, rule.path, "/")) return error.InvalidRule;
        if (rule.run.len > 64 or (rule.run.len > 0 and rule.run[0].len == 0)) return error.InvalidRule;
        for (rule.run) |part| if (std.mem.findScalar(u8, part, 0) != null) return error.InvalidRule;
        if (rule.seconds == 0 or rule.seconds > 60) return error.InvalidRule;
    }
}

/// The steps of one rebase.
pub const Steps = struct {
    /// How often a rebase looks at the files. After each time but the last, the programs run
    /// for those that are new to them.
    pub const max_rounds = 4;

    store: *store.Store,
    arena: Allocator,
    ws: store.Workspace,
    view: [:0]const u8,
    trouble: *store.Trouble,
    /// What the programs call the versions
    labels: struct { base: []const u8, their: []const u8 },
    /// Holds a folder for each round, and that one a folder for each file
    folder: linux.fd_t = -1,
    rounds: usize = 0,
    /// Files that a program has to see, and repositories that git has to see
    waiting: std.ArrayList(File) = .empty,
    waiting_repositories: std.ArrayList(Repository) = .empty,
    /// What the programs made, by path in the view
    done: std.StringHashMapUnmanaged(*Done) = .empty,
    done_repositories: std.StringHashMapUnmanaged(*DoneRepository) = .empty,
    /// The files and repositories that the last `apply` put together, as the view names them
    merged: std.ArrayList([]const u8) = .empty,

    /// Where the three states have a file
    const Paths = struct { base: [:0]const u8, own: [:0]const u8, their: [:0]const u8 };
    const File = struct { rule: Rule, paths: Paths };
    const Done = struct { paths: Paths, step: merging.Step };
    const Repository = struct { shared: *const merging.Repository, paths: repository.Paths, by_hand: bool };
    const DoneRepository = struct {
        paths: repository.Paths,
        by_hand: bool,
        outcome: merging.Outcome,
        /// Whether git came to an end
        is_done: bool = false,
        committed: std.StringHashMapUnmanaged(merging.Committed) = .empty,
    };

    pub fn close(self: *Steps) void {
        if (self.folder < 0) return;
        sys.close(self.folder);
        self.clear() catch |err| store.logLeftover("steps", err);
    }

    fn clear(self: *Steps) Error!void {
        const all = try store.openOrMake(self.ws.folder, "steps");
        defer sys.close(all);
        sys.deleteFolder(all, self.view) catch |err| if (err != error.NotFound) return err;
    }

    /// Put into a merge what the programs made, and let it decide the rest. Returns whether
    /// they have seen every file that they can merge. In the last round, the others stay as
    /// they are.
    pub fn apply(self: *Steps, merge: *Merge, is_last: bool) Error!bool {
        self.waiting.clearRetainingCapacity();
        self.waiting_repositories.clearRetainingCapacity();
        self.merged.clearRetainingCapacity();
        for (merge.repositories.items) |shared| {
            if (shared.own != null and shared.changed_by.contains(.their)) {
                try repository.checkLock(self.arena, merge, shared.own.?, .own, self.view, self.trouble);
            }
            if (shared.isMergeable()) try self.applyRepository(merge, shared, is_last);
        }
        try merge.combine();
        for (merge.items.items) |item| {
            if (item.kind != .file) continue;
            if (item.step != null and item.repository == null) {
                try self.merged.append(self.arena, try merge.pathIn(item, .result));
                continue;
            }
            if (item.base == null or !item.clash.contains(.content)) continue;
            const paths: Paths = .{
                .base = try merge.pathIn(item, .base),
                .own = try merge.pathIn(item, .own),
                .their = try merge.pathIn(item, .their),
            };
            if (self.find(paths)) |step| {
                item.useStep(step);
                if (item.step != null and step.is_merged) try self.merged.append(self.arena, paths.own);
            } else if (try self.ruleFor(merge, item, paths.own)) |rule| {
                if (is_last) item.step = &too_late else try self.waiting.append(self.arena, .{ .rule = rule, .paths = paths });
            }
        }
        return self.waiting.items.len + self.waiting_repositories.items.len == 0;
    }

    const too_late: merging.Step = .{ .files = -1, .message = "the file changed again and again while its program ran" };

    fn applyRepository(self: *Steps, merge: *Merge, shared: *merging.Repository, is_last: bool) Error!void {
        const paths: repository.Paths = .{
            .base = if (shared.own.?.base == null) null else try merge.pathIn(shared.own.?, .base),
            .own = try merge.pathIn(shared.own.?, .own),
            .their = try merge.pathIn(shared.their.?, .their),
        };
        if (self.done_repositories.get(paths.own)) |known| if (std.mem.eql(u8, known.paths.their, paths.their)) {
            shared.outcome = &known.outcome;
            if (known.outcome.step.is_merged and known.outcome.files.len > 0) try self.merged.append(self.arena, paths.own);
            var files = known.committed.iterator();
            while (files.next()) |entry| try merge.committed.put(self.arena, entry.key_ptr.*, entry.value_ptr.*);
            return;
        };
        // Without the commits of the parent, the repository would be behind the files
        if (is_last) {
            self.trouble.* = .{ .view = self.view, .path = paths.own, .message = "the repository changed again and again while it was merged" };
            return error.GitBusy;
        }
        const rule = findRule(self.ws.merge, paths.own);
        try self.waiting_repositories.append(self.arena, .{ .shared = shared, .paths = paths, .by_hand = rule != null and rule.?.run.len == 0 });
    }

    fn find(self: *const Steps, paths: Paths) ?*const merging.Step {
        const done = self.done.get(paths.own) orelse return null;
        // Two files can have swapped their places
        const is_same = std.mem.eql(u8, done.paths.base, paths.base) and std.mem.eql(u8, done.paths.their, paths.their);
        return if (is_same) &done.step else null;
    }

    /// Drop the results for files that changed in the view since the programs saw them. The
    /// other two states stay as they are during a rebase.
    pub fn forget(self: *Steps, changed: *const changes.Delta) Error!void {
        for (try changed.list()) |change| {
            const path = change.was orelse change.path;
            _ = self.done.remove(path);
            var repositories = self.done_repositories.valueIterator();
            while (repositories.next()) |known| for ([_][]const u8{ path, change.path }) |name| {
                _ = known.*.committed.remove(name);
            };
            if (std.mem.find(u8, path, ".git") == null) continue;
            var folder: ?[]const u8 = path;
            while (folder) |name| : (folder = std.fs.path.dirname(name)) _ = self.done_repositories.remove(name);
        }
    }

    fn ruleFor(self: *const Steps, merge: *Merge, item: *Item, path: []const u8) Error!?Rule {
        if (findRule(self.ws.merge, path)) |rule| return if (rule.run.len > 0) rule else null;
        for ([_]merging.State{ .base, .own, .their }) |state| {
            const file = try merge.open(item, state) orelse return null;
            defer file.close();
            if (!try isText(file.folder, file.name)) return null;
        }
        return standardRule(path);
    }

    // --- the programs ---

    /// Run the programs for all files that wait for one. `files` are the three states.
    pub fn run(self: *Steps, files: merging.Files) Error!void {
        if (self.folder < 0) {
            // A crash can have left it
            try self.clear();
            const all = try store.openOrMake(self.ws.folder, "steps");
            defer sys.close(all);
            try sys.makeDir(all, self.view);
            self.folder = try sys.openDirAt(all, self.view);
        }
        const round = try std.fmt.allocPrintSentinel(self.arena, "{d}", .{self.rounds}, 0);
        self.rounds += 1;
        try sys.makeDir(self.folder, round);
        const folder = try sys.openDirAt(self.folder, round);
        defer sys.close(folder);

        var jobs: std.ArrayList(runner.Job) = .empty;
        var results: std.ArrayList(union(enum) { file: *Done, repository: *DoneRepository }) = .empty;
        for (self.waiting.items) |file| {
            const name = try std.fmt.allocPrintSentinel(self.arena, "{d}", .{jobs.items.len}, 0);
            try sys.makeDir(folder, name);
            const own = try sys.openDirAt(folder, name);
            defer sys.close(own);
            inline for (@typeInfo(Paths).@"struct".field_names) |version| {
                const from = try Merge.openIn(self.arena, @field(files, version).?, @field(file.paths, version));
                defer from.close();
                try sys.copy(self.store.locks.gpa, from.folder, from.name, own, version);
                try giveAway(own, version);
            }
            try giveAway(folder, name);
            const done = try self.arena.create(Done);
            done.* = .{ .paths = file.paths, .step = .{ .files = self.folder, .message = "the program did not run" } };
            try self.done.put(self.arena, file.paths.own, done);
            try jobs.append(self.arena, .{ .run = try self.fill(file), .seconds = file.rule.seconds });
            try results.append(self.arena, .{ .file = done });
        }
        for (self.waiting_repositories.items) |waiting| {
            const done = try self.arena.create(DoneRepository);
            done.* = .{ .paths = waiting.paths, .by_hand = waiting.by_hand, .outcome = .{ .step = .{ .files = self.folder, .message = "git did not run" } } };
            try self.done_repositories.put(self.arena, waiting.paths.own, done);
            const name = try std.fmt.allocPrintSentinel(self.arena, "{d}", .{jobs.items.len}, 0);
            try sys.makeDir(folder, name);
            const own = try sys.openDirAt(folder, name);
            defer sys.close(own);
            const dropped_by = waiting.shared.dropped_by;
            if (try repository.layOut(self.arena, self.store.locks.gpa, own, files, waiting.paths, waiting.shared.dropped.items, .{
                .base = self.labels.base,
                .own = self.view,
                .their = self.labels.their,
                .path = waiting.paths.own,
                .dropped_by = if (dropped_by.count() != 1) null else if (dropped_by.contains(.own)) .own else .their,
                .by_hand = waiting.by_hand,
                .rules = self.ws.merge,
            })) |reason| {
                done.outcome.step.message = reason;
                try self.expectDone(done);
                try sys.deleteFolder(folder, name);
                continue;
            }
            try giveAway(folder, name);
            try jobs.append(self.arena, .{ .run = &.{ runner.own_program, git.merge_command }, .seconds = git.max_seconds });
            try results.append(self.arena, .{ .repository = done });
        }
        try store.writeFile(folder, runner.jobs_name, try store.toJson(self.arena, jobs.items));
        try giveAway(folder, runner.jobs_name);
        try sys.changeOwner(folder, runner.nobody, runner.nobody);

        const output = self.start(folder) catch |err| output: {
            std.log.err("cannot run merge programs: {t}", .{err});
            break :output "";
        };
        var lines = std.mem.tokenizeScalar(u8, output, '\n');
        while (lines.next()) |line| {
            const result = std.json.parseFromSliceLeaky(runner.Result, self.arena, line, .{}) catch continue;
            if (result.job >= results.items.len) continue;
            // The runner could not make the file for what the program prints
            if (std.mem.eql(u8, result.failure, @errorName(error.NoSpaceLeft))) return error.NoSpace;
            switch (results.items[result.job]) {
                .file => |done| try self.read(folder, round, result, files, done),
                .repository => |done| try self.readRepository(folder, round, result, files, done),
            }
        }
        for (results.items) |result| if (result == .repository) try self.expectDone(result.repository);
    }

    /// Nobody would find the commits of the parent when git has not merged them. So the rebase
    /// does not happen, unless a rule says that somebody does this by hand.
    fn expectDone(self: *Steps, done: *const DoneRepository) Error!void {
        if (done.is_done or done.by_hand) return;
        self.trouble.* = .{ .view = self.view, .path = done.paths.own, .message = done.outcome.step.message };
        return error.GitFailed;
    }

    fn giveAway(folder: linux.fd_t, name: [:0]const u8) Error!void {
        _ = try sys.check(linux.fchownat(folder, name, runner.nobody, runner.nobody, linux.AT.SYMLINK_NOFOLLOW));
    }

    fn fill(self: *const Steps, file: File) Error![]const []const u8 {
        return fillIn(self.arena, file.rule.run, .{
            .path = file.paths.own,
            .labels = .{ self.labels.base, self.view, self.labels.their },
        });
    }

    /// Let the runner work through the jobs in `folder`. Returns what it says about them.
    fn start(self: *Steps, folder: linux.fd_t) ![]const u8 {
        const io = self.store.io;
        const needs_program = for (self.waiting.items) |file| {
            if (file.rule.needsOwnProgram()) break true;
        } else self.waiting_repositories.items.len > 0;
        const command: []const []const u8 = &.{ "/proc/self/exe", runner.command, runner.with_program };
        var child = try std.process.spawn(io, .{
            .argv = command[0..if (needs_program) 3 else 2],
            .cwd = .{ .dir = .{ .handle = folder } },
            .stdin = .ignore,
            .stdout = .pipe,
        });
        defer child.kill(io);
        var output: std.ArrayList(u8) = .empty;
        while (true) {
            try output.ensureUnusedCapacity(self.arena, 4096);
            const count = try sys.check(linux.read(child.stdout.?.handle, output.unusedCapacitySlice().ptr, output.unusedCapacitySlice().len));
            if (count == 0) break;
            output.items.len += count;
        }
        _ = try child.wait(io);
        return output.items;
    }

    /// Read what a program said. Returns its exit code if it came to an end.
    fn readEnd(self: *Steps, folder: linux.fd_t, result: runner.Result, step: *merging.Step) Error!?u8 {
        const said = try self.readMessage(folder, result.job);
        // git ends with 128 when it gives up, and a shell adds 128 to the number of a signal
        const crashed = result.code == null or result.code.? >= 128;
        step.message = if (!crashed) said else try std.fmt.allocPrint(self.arena, "{s}{s}{s}", .{
            if (result.code) |code| try std.fmt.allocPrint(self.arena, "exit code {d}", .{code}) else result.failure,
            if (said.len > 0) "\n" else "",
            said,
        });
        return if (crashed) null else result.code;
    }

    fn readRepository(self: *Steps, folder: linux.fd_t, round: []const u8, result: runner.Result, files: merging.Files, done: *DoneRepository) Error!void {
        const outcome = &done.outcome;
        const code = try self.readEnd(folder, result, &outcome.step) orelse return;
        if (code == git.no_space) return error.NoSpace;
        if (code == git.failed) return;
        if (code == git.unfinished or code == git.unfinished_in_parent) {
            const parent = self.labels.their[0..std.mem.findScalar(u8, self.labels.their, '@').?];
            const view: []const u8, const path = if (code == git.unfinished) .{ self.view, done.paths.own } else .{ parent, done.paths.their };
            self.trouble.* = .{ .view = view, .path = path, .message = outcome.step.message };
            return error.GitUnfinished;
        }
        done.is_done = true;
        outcome.step.is_merged = code == 0;
        const name = try std.fmt.allocPrintSentinel(self.arena, "{d}", .{result.job}, 0);
        const own = try sys.openDirAt(folder, name);
        defer sys.close(own);
        outcome.needs_dropped = !try store.isGone(own, repository.needs_name);
        const path = try std.fmt.allocPrintSentinel(self.arena, "{s}/{s}/own", .{ round, name }, 0);
        outcome.files = try repository.readBack(self.arena, self.store.locks.gpa, self.folder, path, files, done.paths);
        try self.readCommitted(own, path[0 .. path.len - "/own".len], files, done);
    }

    /// Look which files are in both views as they are in their commits.
    fn readCommitted(self: *Steps, folder: linux.fd_t, name: []const u8, files: merging.Files, done: *DoneRepository) Error!void {
        const gpa = self.store.locks.gpa;
        const found = sys.stat(folder, repository.committed_name) catch |err| return if (err == error.NotFound) {} else err;
        const fd = try sys.openFile(folder, repository.committed_name);
        defer sys.close(fd);
        if (found.size > repository.max_committed) return error.CorruptMetadata;
        const text = try self.arena.alloc(u8, found.size);
        const committed = std.json.parseFromSliceLeaky(repository.Committed, self.arena, text[0..try sys.readAll(fd, text)], .{}) catch return error.CorruptMetadata;
        const project = try repository.projectOf(self.arena, done.paths.own, committed.worktree) orelse return;
        for (committed.files) |file| {
            const path = try std.fmt.allocPrintSentinel(self.arena, "{s}{s}{s}", .{ project, if (project.len > 0) "/" else "", file.path }, 0);
            // The others only have to be read when the merge comes to another result
            if (!file.is_expected) {
                if (!try repository.isCommitted(self.arena, gpa, files.own.?, path, file.own, committed.has_modes)) continue;
                if (!try repository.isCommitted(self.arena, gpa, files.their.?, path, file.their, committed.has_modes)) continue;
            }
            const side: ?merging.Side = if (file.copy != null) null else if (hasId(file.own, file.result)) .own else .their;
            try done.committed.put(self.arena, path, .{
                .kind = kindOf(file) orelse continue,
                .own = file.own,
                .their = file.their,
                .has_modes = committed.has_modes,
                .is_checked = !file.is_expected,
                .attributes = if (committed.has_modes) sideWithMode(file) else null,
                .step = if (file.result == null) null else .{
                    .files = self.folder,
                    .path = if (file.copy) |number| try std.fmt.allocPrintSentinel(self.arena, "{s}/{s}/{d}", .{ name, repository.copies_name, number }, 0) else null,
                    .is_merged = true,
                    .same_as = side,
                },
            });
        }
    }

    fn kindOf(file: repository.Committed.File) ?changes.Kind {
        for ([_]?repository.Committed.Version{ file.result, file.own, file.their }) |version| if (version) |found| return found.kind();
        return null;
    }

    fn hasId(a: ?repository.Committed.Version, b: ?repository.Committed.Version) bool {
        if (a == null or b == null) return false;
        return std.mem.eql(u8, a.?.id, b.?.id);
    }

    /// The side with the permission of the result, when the other one has another.
    fn sideWithMode(file: repository.Committed.File) ?merging.Side {
        const result = file.result orelse return null;
        const own = file.own != null and file.own.?.canRun() == result.canRun();
        const their = file.their != null and file.their.?.canRun() == result.canRun();
        return if (own == their) null else if (own) .own else .their;
    }

    /// Look at what a program left. All programs have ended by now, but they can have put
    /// anything in the place of their files.
    fn read(self: *Steps, folder: linux.fd_t, round: []const u8, result: runner.Result, files: merging.Files, done: *Done) Error!void {
        const step = &done.step;
        const code = try self.readEnd(folder, result, step) orelse return;
        const path = try std.fmt.allocPrintSentinel(self.arena, "{s}/{d}/own", .{ round, result.job }, 0);
        const made = Merge.openIn(self.arena, self.folder, path) catch |err| return noResult(step, err);
        defer made.close();
        const found = sys.stat(made.folder, made.name) catch |err| return noResult(step, err);
        if (found.mode & linux.S.IFMT != linux.S.IFREG) return noResult(step, error.NotFound);
        step.path = path;
        step.is_merged = code == 0;
        inline for (.{ merging.Side.own, merging.Side.their }) |side| {
            const file = try Merge.openIn(self.arena, @field(files, @tagName(side)).?, @field(done.paths, @tagName(side)));
            defer file.close();
            if (step.same_as == null and try sys.sameContent(self.store.locks.gpa, made.folder, made.name, file.folder, file.name)) step.same_as = side;
        }
    }

    fn noResult(step: *merging.Step, err: Error) Error!void {
        switch (err) {
            error.NotFound, error.NotDirectory, error.SymbolicLink, error.CrossDevice => step.message = "the program left no file",
            else => return err,
        }
    }

    fn readMessage(self: *Steps, folder: linux.fd_t, job: usize) Error![]const u8 {
        const name = try std.fmt.allocPrintSentinel(self.arena, "{d}.out", .{job}, 0);
        const found = sys.stat(folder, name) catch |err| return if (err == error.NotFound) "" else err;
        if (found.mode & linux.S.IFMT != linux.S.IFREG) return "";
        const fd = try sys.openFile(folder, name);
        defer sys.close(fd);
        const buffer = try self.arena.alloc(u8, max_message);
        const text = std.mem.trim(u8, buffer[0..try sys.readAll(fd, buffer)], &std.ascii.whitespace);
        // The answer is JSON
        return if (std.unicode.utf8ValidateSlice(text)) text else try std.fmt.allocPrint(self.arena, "{f}", .{std.ascii.hexEscape(text, .lower)});
    }
};

// --- rules ---

/// The rule of a workspace for a path, if it has one.
pub fn findRule(rules: []const Rule, path: []const u8) ?Rule {
    return for (rules) |rule| {
        if (matches(rule.path, path)) break rule;
    } else null;
}

/// The rule for text when the workspace has none.
pub fn standardRule(path: []const u8) Rule {
    return findRule(&standard, path).?;
}

pub fn isText(folder: linux.fd_t, name: [:0]const u8) Error!bool {
    const fd = try sys.openFile(folder, name);
    defer sys.close(fd);
    var buffer: [text_start]u8 = undefined;
    return std.mem.findScalar(u8, buffer[0..try sys.readAll(fd, &buffer)], 0) == null;
}

/// What the placeholders in a command stand for
pub const Values = struct {
    /// The files with the common start and the two versions
    files: [3][]const u8 = .{ "base", "own", "their" },
    path: []const u8,
    /// Names for the three
    labels: [3][]const u8,
};

pub fn fillIn(arena: Allocator, run: []const []const u8, values: Values) Error![]const []const u8 {
    const filled = try arena.alloc([]const u8, run.len);
    for (run, filled) |part, *result| {
        var text: std.ArrayList(u8) = .empty;
        var at: usize = 0;
        while (at < part.len) : (at += 1) {
            const value: ?[]const u8 = if (part[at] != '%' or at + 1 == part.len) null else switch (part[at + 1]) {
                'O' => values.files[0],
                'A' => values.files[1],
                'B' => values.files[2],
                'L' => marker_size,
                'P' => values.path,
                'S' => values.labels[0],
                'X' => values.labels[1],
                'Y' => values.labels[2],
                '%' => "%",
                else => null,
            };
            try text.appendSlice(arena, value orelse part[at..][0..1]);
            if (value != null) at += 1;
        }
        result.* = text.items;
    }
    if (run.len > 0 and std.mem.eql(u8, run[0], own_program)) filled[0] = runner.own_program;
    return filled;
}

/// Whether a rule with this pattern is about a file.
fn matches(rule: []const u8, path: []const u8) bool {
    const is_name = std.mem.findScalar(u8, rule, '/') == null;
    const pattern = std.mem.trimStart(u8, rule, "/");
    const text = if (is_name) std.fs.path.basename(path) else path;
    var p: usize = 0;
    var t: usize = 0;
    // The last `*` and the last `**`, with where they are taken to end. It is enough to try
    // other ends for these.
    var star: ?[2]usize = null;
    var folders: ?[2]usize = null;
    while (true) {
        const is_folder_start = t == 0 or text[t - 1] == '/';
        if (is_folder_start and std.mem.startsWith(u8, pattern[p..], "**/")) {
            p += 3;
            star, folders = .{ null, .{ p, t } };
        } else if (is_folder_start and std.mem.eql(u8, pattern[p..], "**")) {
            return true;
        } else if (p < pattern.len and pattern[p] == '*') {
            p += 1;
            star = .{ p, t };
        } else if (p == pattern.len and t == text.len) {
            return true;
        } else if (p < pattern.len and t < text.len and (pattern[p] == text[t] or (pattern[p] == '?' and text[t] != '/'))) {
            p += 1;
            t += 1;
        } else if (star != null and star.?[1] < text.len and text[star.?[1]] != '/') {
            star.?[1] += 1;
            p, t = star.?;
        } else if (folders != null and std.mem.findScalarPos(u8, text, folders.?[1], '/') != null) {
            folders.?[1] = std.mem.findScalarPos(u8, text, folders.?[1], '/').? + 1;
            star = null;
            p, t = folders.?;
        } else {
            return false;
        }
    }
}

test matches {
    const cases = [_]struct { []const u8, []const []const u8, []const []const u8 }{
        .{ "*.json", &.{ "a.json", ".json", "web/a.b.json" }, &.{ "a.jsonl", "json", "a.json/b" } },
        .{ "uv.lock", &.{ "uv.lock", "bench/uv.lock" }, &.{ "uv.lock2", "uv_lock" } },
        .{ "/uv.lock", &.{"uv.lock"}, &.{"bench/uv.lock"} },
        .{ "data/*.csv", &.{"data/a.csv"}, &.{ "data/x/a.csv", "a.csv", "more/data/a.csv" } },
        .{ "data/**", &.{ "data/a", "data/x/a" }, &.{ "data", "data2/a", "x/data/a" } },
        .{ "**/data/*", &.{ "data/a", "x/data/a", "x/data/y/data/a" }, &.{ "data/x/a", "xdata/a" } },
        .{ "a/**/b", &.{ "a/b", "a/x/b", "a/x/y/b" }, &.{ "ab", "a/xb", "a/b/c" } },
        .{ "a?c", &.{ "abc", "x/a-c" }, &.{ "ac", "abbc" } },
        .{ "a*b*c", &.{ "abc", "axbxbxc" }, &.{ "ab", "acb" } },
        .{ "[id].tsx", &.{"app/[id].tsx"}, &.{"i.tsx"} },
        .{ "**", &.{ "a", "a/b" }, &.{} },
    };
    for (cases) |case| {
        const pattern, const yes, const no = case;
        for (yes) |path| try std.testing.expect(matches(pattern, path));
        for (no) |path| try std.testing.expect(!matches(pattern, path));
    }
}
