//! Merge steps (D13): programs that make one file out of two versions.
//!
//! A rebase needs them when both sides changed the content of a file. They run while the
//! sandboxes go on working, on copies in `steps/VIEW`. What a program made counts as long as
//! nobody changed the file in the view meanwhile. `runner.zig` starts the programs.

const std = @import("std");
const linux = std.os.linux;
const changes = @import("changes.zig");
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
    /// the result. Without a program, an agent or person has to merge such files.
    run: []const []const u8 = &.{},
    seconds: u32 = 10,
};

/// For text that no other rule is about
const by_lines: Rule = .{
    .path = "*",
    .run = &.{ "git", "merge-file", "--quiet", "-L", "%X", "-L", "%S", "-L", "%Y", "%A", "%O", "%B" },
};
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
    /// Files that a program has to see
    waiting: std.ArrayList(File) = .empty,
    /// What the programs made, by path in the view
    done: std.StringHashMapUnmanaged(*Done) = .empty,
    /// The files that the last `apply` put together, as the view names them
    merged: std.ArrayList([]const u8) = .empty,

    /// Where the three states have a file
    const Paths = struct { base: [:0]const u8, own: [:0]const u8, their: [:0]const u8 };
    const File = struct { rule: Rule, paths: Paths };
    const Done = struct { paths: Paths, step: merging.Step };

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
        self.merged.clearRetainingCapacity();
        for (merge.repositories.items) |shared| if (shared.own != null and shared.changed_by.contains(.their)) {
            try repository.checkLock(self.arena, merge, shared.own.?, .own, self.view, self.trouble);
        };
        try merge.combine();
        for (merge.items.items) |item| {
            if (item.kind != .file or item.base == null or !item.clash.contains(.content)) continue;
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
        return self.waiting.items.len == 0;
    }

    const too_late: merging.Step = .{ .files = -1, .message = "the file changed again and again while its program ran" };

    fn find(self: *const Steps, paths: Paths) ?*const merging.Step {
        const done = self.done.get(paths.own) orelse return null;
        // Two files can have swapped their places
        const is_same = std.mem.eql(u8, done.paths.base, paths.base) and std.mem.eql(u8, done.paths.their, paths.their);
        return if (is_same) &done.step else null;
    }

    /// Drop the results for files that changed in the view since the programs saw them. The
    /// other two states stay as they are during a rebase.
    pub fn forget(self: *Steps, changed: *const changes.Delta) Error!void {
        for (try changed.list()) |change| _ = self.done.remove(change.was orelse change.path);
    }

    fn ruleFor(self: *const Steps, merge: *Merge, item: *Item, path: []const u8) Error!?Rule {
        // A repository is one unit (D12)
        var parts = std.mem.splitScalar(u8, path, '/');
        while (parts.next()) |part| if (std.mem.eql(u8, part, ".git")) return null;
        for (self.ws.merge) |rule| {
            if (matches(rule.path, path)) return if (rule.run.len > 0) rule else null;
        }
        for ([_]merging.State{ .base, .own, .their }) |state| {
            const file = try merge.open(item, state) orelse return null;
            defer file.close();
            if (!try isText(file.folder, file.name)) return null;
        }
        return by_lines;
    }

    fn isText(folder: linux.fd_t, name: [:0]const u8) Error!bool {
        const fd = try sys.openFile(folder, name);
        defer sys.close(fd);
        var buffer: [text_start]u8 = undefined;
        return std.mem.findScalar(u8, buffer[0..try sys.readAll(fd, &buffer)], 0) == null;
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

        const jobs = try self.arena.alloc(runner.Job, self.waiting.items.len);
        const results = try self.arena.alloc(Done, jobs.len);
        for (self.waiting.items, jobs, results, 0..) |file, *job, *result, index| {
            const name = try std.fmt.allocPrintSentinel(self.arena, "{d}", .{index}, 0);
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
            job.* = .{ .run = try self.fill(file), .seconds = file.rule.seconds };
            result.* = .{ .paths = file.paths, .step = .{ .files = self.folder, .message = "the program did not run" } };
            try self.done.put(self.arena, file.paths.own, result);
        }
        try store.writeFile(folder, runner.jobs_name, try store.toJson(self.arena, jobs));
        try giveAway(folder, runner.jobs_name);
        try sys.changeOwner(folder, runner.nobody, runner.nobody);

        const output = self.start(folder) catch |err| output: {
            std.log.err("cannot run merge programs: {t}", .{err});
            break :output "";
        };
        var lines = std.mem.tokenizeScalar(u8, output, '\n');
        while (lines.next()) |line| {
            const result = std.json.parseFromSliceLeaky(runner.Result, self.arena, line, .{}) catch continue;
            if (result.job < jobs.len) try self.read(folder, round, result, files, &results[result.job]);
        }
    }

    fn giveAway(folder: linux.fd_t, name: [:0]const u8) Error!void {
        _ = try sys.check(linux.fchownat(folder, name, runner.nobody, runner.nobody, linux.AT.SYMLINK_NOFOLLOW));
    }

    /// Put the names and labels into a command.
    fn fill(self: *const Steps, file: File) Error![]const []const u8 {
        const run_parts = try self.arena.alloc([]const u8, file.rule.run.len);
        for (file.rule.run, run_parts) |part, *result| {
            var text: std.ArrayList(u8) = .empty;
            var at: usize = 0;
            while (at < part.len) : (at += 1) {
                const value: ?[]const u8 = if (part[at] != '%' or at + 1 == part.len) null else switch (part[at + 1]) {
                    'O' => "base",
                    'A' => "own",
                    'B' => "their",
                    'L' => marker_size,
                    'P' => file.paths.own,
                    'S' => self.labels.base,
                    'X' => self.view,
                    'Y' => self.labels.their,
                    '%' => "%",
                    else => null,
                };
                try text.appendSlice(self.arena, value orelse part[at..][0..1]);
                if (value != null) at += 1;
            }
            result.* = text.items;
        }
        return run_parts;
    }

    /// Let the runner work through the jobs in `folder`. Returns what it says about them.
    fn start(self: *Steps, folder: linux.fd_t) ![]const u8 {
        const io = self.store.io;
        var child = try std.process.spawn(io, .{
            .argv = &.{ "/proc/self/exe", runner.command },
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

    /// Look at what a program left. All programs have ended by now, but they can have put
    /// anything in the place of their files.
    fn read(self: *Steps, folder: linux.fd_t, round: []const u8, result: runner.Result, files: merging.Files, done: *Done) Error!void {
        const step = &done.step;
        const said = try self.readMessage(folder, result.job);
        // git ends with 128 when it gives up, and a shell adds 128 to the number of a signal
        const crashed = result.code == null or result.code.? >= 128;
        step.message = if (!crashed) said else try std.fmt.allocPrint(self.arena, "{s}{s}{s}", .{
            if (result.code) |code| try std.fmt.allocPrint(self.arena, "exit code {d}", .{code}) else result.failure,
            if (said.len > 0) "\n" else "",
            said,
        });
        if (crashed) return;
        const path = try std.fmt.allocPrintSentinel(self.arena, "{s}/{d}/own", .{ round, result.job }, 0);
        const made = Merge.openIn(self.arena, self.folder, path) catch |err| return noResult(step, err);
        defer made.close();
        const found = sys.stat(made.folder, made.name) catch |err| return noResult(step, err);
        if (found.mode & linux.S.IFMT != linux.S.IFREG) return noResult(step, error.NotFound);
        step.path = path;
        step.is_merged = result.code == 0;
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
