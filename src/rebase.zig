//! Takes the changes of the parent into a view (D11, D18).
//!
//! The two are compared through the checkpoint that both go back to. `Edit` writes what comes
//! out into the view.

const std = @import("std");
const linux = std.os.linux;
const changes = @import("changes.zig");
const conflicts = @import("conflicts.zig");
const diff = @import("diff.zig");
const editing = @import("edit.zig");
const log = @import("log.zig");
const merging = @import("merge.zig");
const store = @import("store.zig");
const sys = @import("sys.zig");

const Allocator = std.mem.Allocator;
const CheckpointId = store.CheckpointId;
const Edit = editing.Edit;
const Error = store.Error;
const Live = store.Live;
const Merge = merging.Merge;
const States = diff.States;
const Store = store.Store;

pub const Rebased = struct {
    /// Checkpoint of the parent that the view goes back to now
    base: []const u8,
    /// The view with the parent's changes. Null when there was nothing to take in.
    checkpoint: ?[]const u8 = null,
    /// What changed in the view
    files: log.Counts = .{},
    /// Files that both sides changed. The view keeps its own version of them.
    conflicts: []const conflicts.Conflict = &.{},
    /// Time the sandboxes stood still
    paused_us: u64 = 0,
};

/// Take in the newest checkpoint of the parent, or of `onto`, which becomes the parent.
pub fn rebase(s: *Store, arena: Allocator, workspace: []const u8, view: []const u8, onto: ?[]const u8, by: []const u8) Error!Rebased {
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
    while (true) {
        s.mend(arena, ws, live) catch |err| return all orelse err;
        var states: States = .{ .store = s, .arena = arena, .ws = ws };
        defer states.close();
        const facts = try live.facts(arena);
        if (try conflicts.count(arena, ws, live.history.view, facts.start) > 0) return all orelse error.OpenConflicts;
        const base = try states.parse(facts.base) orelse return error.NoParent;
        const next = if (onto) |name| try states.newestOfView(name) else try states.nextFor(base);
        if (next == null or next.?.eql(base)) return all orelse .{ .base = try base.print(arena) };
        var step = try takeIn(s, arena, ws, live, &states, next.?, by);
        if (all) |before| {
            step.paused_us += before.paused_us;
            inline for (@typeInfo(log.Counts).@"struct".field_names) |name| @field(step.files, name) += @field(before.files, name);
        }
        // A parent that is gone hands over to its own parent
        if (try states.isLive(next.?)) return step;
        all = step;
    }
}

/// Bring a view to what it and a checkpoint of another view become together.
fn takeIn(s: *Store, arena: Allocator, ws: store.Workspace, live: Live, states: *States, target: CheckpointId, by: []const u8) Error!Rebased {
    const their = try states.saved(target);
    if (their.files == null) return error.UnknownCheckpoint;
    for (try states.wayBack(their)) |step| {
        if (std.mem.eql(u8, step.from.view, live.history.view) and try states.isLive(step.from)) return error.InvalidParent;
    }
    // All that does not depend on the last changes in the view comes before the pause
    var job: Rebase = .{
        .states = states,
        .own = try states.unsavedState(live, try store.lastNumber(live.history.checkpoints)),
        .their = their,
        .with = try target.print(arena),
        .by = by,
    };
    const start = try states.commonStart(job.own, their);
    job.files = try states.open(start.at);
    job.their_changes = try states.changesSince(start.at, start.their_way);
    if (job.files) |old| try job.their_changes.settle(s.locks.gpa, old, their.files.?);
    job.own_changes = try states.changesSince(start.at, start.own_way);

    const note = try std.fmt.allocPrint(arena, "before the rebase on {s}", .{job.with});
    var edit: Edit = try .begin(s, arena, ws, live, .{ .by = by, .note = note });
    defer edit.close();
    job.run(&edit) catch |err| return edit.giveUp(err);
    edit.finish(job.step);
    return .{
        .base = job.with,
        .checkpoint = try live.history.id(edit.after.id.number).print(arena),
        .files = log.count(job.step),
        .conflicts = try conflicts.list(s, arena, ws, live.history.view, edit.after.id.number),
        .paused_us = edit.paused / std.time.ns_per_us,
    };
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
    /// What it changed in the view
    step: []const changes.Change = &.{},

    fn run(self: *Rebase, edit: *Edit) Error!void {
        const arena = edit.arena;
        const gpa = edit.store.locks.gpa;
        self.own.files = edit.files;
        try self.own_changes.then(&try self.states.unsavedChanges(self.own));
        var merge: Merge = try .init(arena, gpa, &self.own_changes, &self.their_changes, .{
            .base = self.files,
            .own = edit.files,
            .their = self.their.files,
        });
        self.step = try merge.changesFrom(.own);

        const number = edit.after.id.number;
        try conflicts.keep(arena, edit.ws, edit.live, number, &merge);
        const own = try merge.changesFrom(.their);
        try log.write(arena, edit.live.history.log, .own, number, .{
            .header = .{ .from = self.with, .created_ms = sys.wallClock(), .op = .rebase, .by = self.by, .note = "", .files = log.count(own) },
            .changes = own,
        });
        // Nothing can make this list again
        try log.keep(edit.live.history.log, .own, number);

        try edit.write(&merge, .own);
        var facts = try edit.live.facts(arena);
        facts.base, facts.start = .{ self.with, number };
        try edit.save(facts, .{ .op = .rebase, .by = self.by, .with = self.with });
    }
};
