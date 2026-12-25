//! Takes the changes of the parent into a view, and those of the view into its parent (D11,
//! D18).
//!
//! The two are compared through the checkpoint that both go back to. `Edit` writes what comes
//! out into the files.

const std = @import("std");
const linux = std.os.linux;
const changes = @import("changes.zig");
const conflicts = @import("conflicts.zig");
const diff = @import("diff.zig");
const editing = @import("edit.zig");
const log = @import("log.zig");
const merging = @import("merge.zig");
const repository = @import("repository.zig");
const steps = @import("steps.zig");
const store = @import("store.zig");
const sys = @import("sys.zig");

const Allocator = std.mem.Allocator;
const CheckpointId = store.CheckpointId;
const Edit = editing.Edit;
const Error = store.Error;
const Live = store.Live;
const Merge = merging.Merge;
const States = diff.States;
const Steps = steps.Steps;
const Store = store.Store;

// --- from the parent into the view ---

pub const Rebased = struct {
    /// Checkpoint of the parent that the view goes back to now
    base: []const u8,
    /// The view with the parent's changes. Null when there was nothing to take in.
    checkpoint: ?[]const u8 = null,
    /// What changed in the view
    files: log.Counts = .{},
    /// Files that a merge step put together from both versions. Somebody should look at them.
    merged: []const []const u8 = &.{},
    /// Files that both sides changed. The view keeps its own version of them.
    conflicts: []const conflicts.Conflict = &.{},
    /// Time the sandboxes stood still
    paused_us: u64 = 0,
};

/// Take in the newest checkpoint of the parent, or of `onto`, which becomes the parent.
pub fn rebase(s: *Store, arena: Allocator, workspace: []const u8, view: []const u8, onto: ?[]const u8, by: []const u8, trouble: *store.Trouble) Error!Rebased {
    try store.checkName(view);
    if (onto) |name| try store.checkName(name);
    const ws = try s.openWorkspace(arena, workspace);
    defer ws.close();
    var held = try s.locks.acquire(arena, workspace, view, null);
    defer held.release();
    // Nobody deletes a checkpoint from here on
    var reading = try s.locks.share(arena, workspace, store.saved_lock);
    defer reading.release();
    const live: Live = try .open(ws, try arena.dupeSentinel(u8, view, 0));
    defer live.close();

    var all: ?Rebased = null;
    var busy_since: ?u64 = null;
    while (true) {
        trouble.* = .{};
        s.mend(arena, ws, live) catch |err| return all orelse err;
        var states: States = .{ .store = s, .arena = arena, .ws = ws };
        defer states.close();
        const facts = try live.facts(arena);
        if (try conflicts.count(arena, ws, live.history.view, facts.start) > 0) return all orelse error.OpenConflicts;
        const base = try states.parse(facts.base) orelse return error.NoParent;
        const next = if (onto) |name| try states.newestOfView(name) else try states.nextFor(base);
        if (next == null or next.?.eql(base)) return all orelse .{ .base = try base.print(arena) };
        var step = takeIn(s, arena, ws, live, &states, next.?, by, trouble) catch |err| {
            if (!isWorthWaiting(err, &busy_since)) return err;
            waitForGit(s);
            continue;
        };
        if (all) |before| {
            step.paused_us += before.paused_us;
            step.merged = try std.mem.concat(arena, []const u8, &.{ before.merged, step.merged });
            inline for (@typeInfo(log.Counts).@"struct".field_names) |name| @field(step.files, name) += @field(before.files, name);
        }
        // A parent that is gone hands over to its own parent
        if (try states.isLive(next.?)) return step;
        all = step;
    }
}

/// Most commands of git hold their locks for a short time only.
const git_patience = 2 * std.time.ns_per_s;

fn isWorthWaiting(err: Error, busy_since: *?u64) bool {
    if (err != error.GitBusy) return false;
    const now = sys.now();
    if (busy_since.* == null) busy_since.* = now;
    return now - busy_since.*.? < git_patience;
}

fn waitForGit(s: *Store) void {
    s.io.sleep(.fromMilliseconds(100), .awake) catch {};
}

/// Bring a view to what it and a checkpoint of another view become together.
fn takeIn(s: *Store, arena: Allocator, ws: store.Workspace, live: Live, states: *States, target: CheckpointId, by: []const u8, trouble: *store.Trouble) Error!Rebased {
    const their = try states.saved(target);
    if (their.files == null) return error.UnknownCheckpoint;
    for (try states.wayBack(their)) |step| {
        if (std.mem.eql(u8, step.from.view, live.history.view) and try states.isLive(step.from)) return error.InvalidParent;
    }
    var tools: Steps = .{
        .store = s,
        .arena = arena,
        .ws = ws,
        .view = live.history.view,
        .trouble = trouble,
        .labels = .{ .base = "", .their = try target.print(arena) },
    };
    defer tools.close();
    var paused: u64 = 0;
    // The view as the programs saw it
    var seen: ?Edit = null;
    defer if (seen) |*edit| {
        edit.drop();
        edit.close();
    };
    for (1..Steps.max_rounds + 1) |round| {
        // All that does not depend on the last changes in the view comes before the pause
        var job: Rebase = .{
            .states = states,
            .own = try states.unsavedState(live, try store.lastNumber(live.history.checkpoints)),
            .their = their,
            .with = tools.labels.their,
            .by = by,
            .steps = &tools,
            .seen = if (seen) |edit| edit.files else null,
            .is_last = round == Steps.max_rounds,
        };
        const start = try states.commonStart(job.own, their);
        tools.labels.base = try start.at.print(arena);
        job.files = try states.open(start.at);
        job.their_changes = try states.changesSince(start.at, start.their_way);
        if (job.files) |old| try job.their_changes.settle(s.locks.gpa, old, their.files.?);
        job.own_changes = try states.changesSince(start.at, start.own_way);

        const note = try std.fmt.allocPrint(arena, "before the rebase on {s}", .{job.with});
        var edit: Edit = try .begin(s, arena, ws, live, .{ .by = by, .note = note });
        const is_done = job.run(&edit) catch |err| {
            defer edit.close();
            return edit.giveUp(err);
        };
        if (seen) |*old| {
            old.drop();
            old.close();
            seen = null;
        }
        if (!is_done) {
            // The sandboxes go on while the programs work
            edit.release();
            paused += edit.paused;
            seen = edit;
            try tools.run(.{ .base = job.files, .own = edit.files, .their = their.files });
            continue;
        }
        defer edit.close();
        edit.finish();
        edit.writeStep(job.step);
        return .{
            .base = job.with,
            .checkpoint = try live.history.id(edit.after.id.number).print(arena),
            .files = log.count(job.step),
            .merged = tools.merged.items,
            .conflicts = try conflicts.list(s, arena, ws, live.history.view, edit.after.id.number),
            .paused_us = (paused + edit.paused) / std.time.ns_per_us,
        };
    }
    unreachable;
}

/// The part of a rebase that runs while the sandboxes stand still.
const Rebase = struct {
    states: *States,
    /// The common start, if it still exists
    files: ?linux.fd_t = null,
    own: diff.State,
    own_changes: changes.Delta = undefined,
    their: diff.State,
    their_changes: changes.Delta = undefined,
    with: []const u8,
    by: []const u8,
    steps: *Steps,
    /// The files of the view that the merge programs have seen
    seen: ?linux.fd_t,
    /// Whether it is the last try, also when a file changed again
    is_last: bool,
    /// What it changed in the view
    step: []const changes.Change = &.{},

    /// Returns false when merge programs have to run first. Nothing was written then.
    fn run(self: *Rebase, edit: *Edit) Error!bool {
        const arena = edit.arena;
        const gpa = edit.store.locks.gpa;
        self.own.files = edit.files;
        try self.own_changes.then(&try self.states.unsavedChanges(self.own));
        var together: Merge = try .init(arena, gpa, &self.own_changes, &self.their_changes, .{
            .base = self.files,
            .own = edit.files,
            .their = self.their.files,
        });
        if (self.seen) |before| try self.steps.forget(&try .compare(arena, before, edit.files));
        if (!try self.steps.apply(&together, self.is_last)) return false;
        self.step = try together.changesFrom(.own);

        const number = edit.after.id.number;
        try conflicts.keep(arena, edit.ws, edit.live, number, &together);
        const facts = try startFrom(edit, number, self.with, try together.changesFrom(.their), self.by);
        try edit.write(&together, .own);
        try edit.save(facts, .{ .op = .rebase, .by = self.by, .with = self.with });
        return true;
    }
};

/// The facts of a view that goes back to `base` from its checkpoint `number` on, and differs
/// from it by `own` there.
fn startFrom(edit: *Edit, number: u64, base: []const u8, own: []const changes.Change, by: []const u8) Error!store.ViewFacts {
    const folder = edit.live.history.log;
    try log.write(edit.arena, folder, .own, number, .{
        .header = .{ .from = base, .created_ms = sys.wallClock(), .op = .rebase, .by = by, .note = "", .files = log.count(own) },
        .changes = own,
    });
    // Nothing can make this list again
    try log.keep(folder, .own, number);
    var facts = try edit.live.facts(edit.arena);
    facts.base, facts.start = .{ base, number };
    return facts;
}

// --- from the view into the parent ---

pub const Merged = struct {
    /// The parent with the view's changes. Null when there were none.
    checkpoint: ?[]const u8 = null,
    /// What changed in the parent
    files: log.Counts = .{},
    /// What changed in the view, because the parent had other changes. Null when these could
    /// not be written. The next rebase brings them.
    taken_in: ?log.Counts = .{},
    /// Time the sandboxes of the parent stood still
    paused_us: u64 = 0,
};

pub const Wishes = struct {
    by: []const u8 = "",
    note: []const u8 = "",
    /// Refuse when the parent has any change that the view does not have
    strict: bool = false,
};

/// Write the changes of a view into its parent. Both hold the same files after that, and the
/// view goes on from the parent's new checkpoint.
pub fn merge(s: *Store, arena: Allocator, workspace: []const u8, view: []const u8, wishes: Wishes, trouble: *store.Trouble) Error!Merged {
    try store.checkName(view);
    try store.checkTexts(wishes.note, wishes.by);
    const ws = try s.openWorkspace(arena, workspace);
    defer ws.close();
    const name = try arena.dupeSentinel(u8, view, 0);
    var busy_since: ?u64 = null;
    while (true) {
        // Without the locks, so other requests can go on
        if (busy_since != null) waitForGit(s);
        trouble.* = .{};
        const parent = try s.parentOf(arena, ws, name);
        var held = try s.locks.acquire(arena, workspace, name, parent);
        defer held.release();
        const own: Live = try .open(ws, name);
        defer own.close();
        try s.mend(arena, ws, own);
        // Until now, another request could give the view a new parent
        if (!std.mem.eql(u8, parent, try s.parentOf(arena, ws, name))) continue;
        return mergeInto(s, arena, ws, own, parent, wishes, trouble) catch |err| {
            if (!isWorthWaiting(err, &busy_since)) return err;
            continue;
        };
    }
}

fn mergeInto(s: *Store, arena: Allocator, ws: store.Workspace, own: Live, parent: [:0]const u8, wishes: Wishes, trouble: *store.Trouble) Error!Merged {
    // Nobody deletes a checkpoint from here on
    var reading = try s.locks.share(arena, ws.name, store.saved_lock);
    defer reading.release();
    var states: States = .{ .store = s, .arena = arena, .ws = ws };
    defer states.close();
    const facts = try own.facts(arena);
    if (try conflicts.count(arena, ws, own.history.view, facts.start) > 0) return error.OpenConflicts;
    // A rebase takes in the last state of a parent that is gone, and finds the one above it
    if (!try states.isLive((try states.parse(facts.base)).?)) return error.RebaseFirst;
    const their: Live = try .open(ws, parent);
    defer their.close();
    try s.mend(arena, ws, their);

    var job: Merging = .{
        .states = &states,
        .own = try states.unsavedState(own, try store.lastNumber(own.history.checkpoints)),
        .their = try states.unsavedState(their, try store.lastNumber(their.history.checkpoints)),
        .parent = their,
        .wishes = wishes,
        .trouble = trouble,
    };
    const start = try states.commonStart(job.own, job.their);
    job.files = try states.open(start.at);
    job.own_changes = try states.changesSince(start.at, start.own_way);
    job.their_changes = try states.changesSince(start.at, start.their_way);
    const newest = try states.open((try states.newestOf(job.their)).?);
    // Leave out what was written again as it was. It takes long, so it comes before the pause.
    if (job.files) |old| if (newest) |new| try job.their_changes.settle(s.locks.gpa, old, new);
    const note = try std.fmt.allocPrint(arena, "before the merge into {s}", .{parent});
    var child: Edit = try .begin(s, arena, ws, own, .{ .by = wishes.by, .note = note });
    defer child.close();
    return job.run(&child) catch |err| return child.giveUp(err);
}

/// The part of a merge that runs while the sandboxes of the view stand still. Those of the
/// parent join them for as short as possible.
const Merging = struct {
    states: *States,
    /// The common start, if it still exists
    files: ?linux.fd_t = null,
    own: diff.State,
    own_changes: changes.Delta = undefined,
    their: diff.State,
    their_changes: changes.Delta = undefined,
    parent: Live,
    wishes: Wishes,
    trouble: *store.Trouble,
    together: Merge = undefined,
    /// What it changes in the parent, and in the view
    step: []const changes.Change = &.{},
    taken_in: []const changes.Change = &.{},
    /// Where the two still differ after that, because git runs in one of them
    running: []const changes.Change = &.{},

    fn run(self: *Merging, child: *Edit) Error!Merged {
        const arena = child.arena;
        const s = child.store;
        self.own.files = child.files;
        try self.own_changes.then(&try self.states.unsavedChanges(self.own));
        // Or files that were written again as they were would be new ones in the parent
        if (self.files) |old| try self.own_changes.settle(s.locks.gpa, old, child.files);

        const note = try std.fmt.allocPrint(arena, "before the merge of {s}", .{child.live.history.view});
        var parent: Edit = try .begin(s, arena, child.ws, self.parent, .{ .by = self.wishes.by, .note = note });
        defer parent.close();
        const saved = self.writeParent(&parent, child) catch |err| return parent.giveUp(err);
        const new = saved orelse {
            parent.cancel();
            child.cancel();
            return .{};
        };
        // Whatever happens to the view now, the parent has its changes
        var merged: Merged = .{ .checkpoint = new, .files = log.count(self.step), .taken_in = log.count(self.taken_in), .paused_us = parent.paused / std.time.ns_per_us };
        self.writeView(child, new) catch |err| {
            std.log.err("{s}/{s} was merged but did not get the changes of {s}: {t}", .{ child.ws.name, child.live.history.view, new, child.giveUp(err) });
            merged.taken_in = null;
        };
        parent.finish();
        parent.writeStep(self.step);
        return merged;
    }

    /// Returns the new checkpoint of the parent, or null when the view has nothing for it.
    fn writeParent(self: *Merging, parent: *Edit, child: *Edit) Error!?[]const u8 {
        const arena = parent.arena;
        self.their.files = parent.files;
        const unsaved = try self.states.unsavedChanges(self.their);
        try self.their_changes.then(&unsaved);
        self.together = try .init(arena, parent.store.locks.gpa, &self.own_changes, &self.their_changes, .{
            .base = self.files,
            .own = child.files,
            .their = parent.files,
        });
        for (self.together.repositories.items) |shared| try self.checkRepository(shared, child.live.history.view);
        try self.together.combine();
        self.running = try self.together.leaveRunning();
        self.step = try self.together.changesFrom(.their);
        self.taken_in = try self.together.changesFrom(.own);
        if (self.step.len == 0) return null;
        if (self.together.isMixed() or (self.wishes.strict and self.taken_in.len > 0)) {
            // A rebase only takes in what is saved
            parent.is_needed = unsaved.nodes.items.len > 0;
            return error.RebaseFirst;
        }
        const new = try parent.live.history.id(parent.after.id.number).print(arena);
        try parent.write(&self.together, .their);
        try parent.save(try parent.live.facts(arena), .{
            .op = .merge,
            .by = self.wishes.by,
            .note = self.wishes.note,
            .with = try child.before.id.print(arena),
        });
        child.is_needed = true;
        return new;
    }

    fn checkRepository(self: *Merging, shared: *const merging.Repository, view: []const u8) Error!void {
        const arena = self.together.arena;
        // In the parent, nobody would go on with it
        if (shared.unfinished) |item| {
            self.trouble.* = .{ .view = view, .path = try self.together.pathIn(item, .own) };
            return error.GitUnfinished;
        }
        if (shared.own != null and shared.changed_by.count() > 0) {
            try repository.checkLock(arena, &self.together, shared.own.?, .own, view, self.trouble);
        }
        if (shared.their != null and shared.changed_by.contains(.own)) {
            try repository.checkLock(arena, &self.together, shared.their.?, .their, self.parent.history.view, self.trouble);
        }
    }

    /// Bring the view to the parent's new checkpoint.
    fn writeView(self: *Merging, child: *Edit, base: []const u8) Error!void {
        if (self.taken_in.len == 0) {
            try child.saveFacts(try startFrom(child, child.before.id.number, base, self.running, self.wishes.by));
            return child.finish();
        }
        const facts = try startFrom(child, child.after.id.number, base, self.running, self.wishes.by);
        try child.write(&self.together, .own);
        try child.save(facts, .{ .op = .rebase, .by = self.wishes.by, .with = base });
        child.finish();
        child.writeStep(self.taken_in);
    }
};
