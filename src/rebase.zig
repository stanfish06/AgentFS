//! Takes the changes of the parent into a view (D11, D18).
//!
//! The view is saved before and after. In between its sandboxes stand still, and the number
//! of the first checkpoint is noted as the way back. When something fails or the daemon dies
//! before the second checkpoint exists, the view gets its old files again.

const std = @import("std");
const linux = std.os.linux;
const btrfs = @import("btrfs.zig");
const changes = @import("changes.zig");
const conflicts = @import("conflicts.zig");
const diff = @import("diff.zig");
const freezer = @import("freezer.zig");
const log = @import("log.zig");
const merging = @import("merge.zig");
const store = @import("store.zig");
const sys = @import("sys.zig");
const writing = @import("write.zig");

const Allocator = std.mem.Allocator;
const CheckpointId = store.CheckpointId;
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

/// A request that replaces files in a view. The sandboxes of the view stand still from
/// `begin` until `save` or `giveUp`.
const Edit = struct {
    store: *Store,
    arena: Allocator,
    ws: store.Workspace,
    live: Live,
    before: store.Capture,
    /// The files as they were before
    files: linux.fd_t,
    /// The second checkpoint. Its number is known from the start.
    after: store.Capture,
    pause: freezer.Pause,
    is_writing: bool = false,
    is_saved: bool = false,
    bin: writing.Bin,
    paused: u64 = 0,

    fn begin(s: *Store, arena: Allocator, ws: store.Workspace, live: Live, about: store.About) Error!Edit {
        var before = try s.prepare(arena, ws, live, about, null);
        before.is_hidden = true;
        var after = before;
        after.id.number += 1;
        var pause = try s.freezer.begin(arena, live.history.checkpoints);
        errdefer before.undo();
        errdefer _ = pause.end();
        try before.takeSnapshots();
        return .{
            .store = s,
            .arena = arena,
            .ws = ws,
            .live = live,
            .before = before,
            .files = try sys.openDirAt(live.history.checkpoints, before.name()),
            .after = after,
            .pause = pause,
            .bin = .{ .arena = arena, .folder = ws.views, .name = try std.fmt.allocPrint(arena, ".old-{s}", .{try before.id.print(arena)}) },
        };
    }

    fn close(self: *Edit) void {
        sys.close(self.files);
        self.bin.empty();
    }

    /// Bring the files to the result of a merge in which they are one `side`.
    fn write(self: *Edit, merge: *Merge, side: merging.Side) Error!void {
        // Comes first: a crash would leave the folder that the writer makes
        try self.live.history.setWayBack(self.arena, self.before.id.number);
        self.is_writing = true;
        var writer = writerFor(self.arena, self.ws, self.live, merge, side, &self.bin);
        defer writer.close();
        writer.prepare() catch |err| {
            // The disk can be full, and deleting that folder is all it takes to go back
            writer.clear() catch return err;
            self.live.history.setWayBack(self.arena, null) catch return err;
            self.is_writing = false;
            return err;
        };
        try writer.write();
    }

    /// Save the new state and let the sandboxes go on. Once this checkpoint exists, nothing
    /// goes back any more.
    fn save(self: *Edit, facts: store.ViewFacts, about: store.About) Error!void {
        try self.live.setFacts(self.arena, facts);
        var after = try self.store.prepare(self.arena, self.ws, self.live, about, null);
        std.debug.assert(after.id.number == self.after.id.number);
        after.is_hidden = true;
        try after.takeSnapshots();
        self.after = after;
        self.is_saved = true;
        self.paused = self.pause.end();
    }

    /// What is left to do once the sandboxes run again. `step` is what the request changed.
    /// The next request does what fails here.
    fn finish(self: *Edit, step: []const changes.Change) void {
        const history = self.live.history;
        Store.finishHistory(self.arena, self.ws, history) catch |err|
            std.log.err("the last checkpoints of {s}/{s} have no numbers yet: {t}", .{ self.ws.name, history.view, err });
        // btrfs would report a file that moved and got new content as a new one
        self.store.writeEntry(self.arena, self.ws, history, self.after.id.number, step) catch |err|
            std.log.err("cannot write the list of {s}@{d}: {t}", .{ history.view, self.after.id.number, err });
    }

    /// Bring the files back to where they were. Returns the error to report.
    fn giveUp(self: *Edit, err: Error) Error {
        std.debug.assert(!self.is_saved);
        if (self.is_writing) goBack(self.arena, self.store.locks.gpa, self.ws, self.live, self.files, &self.bin) catch |failure| {
            // Between two states, no program may read the files or go on writing. The first
            // checkpoint and the note stay for the next request, or the next start.
            std.log.err("{s}/{s} is half written and stays paused: {t}, after {t}", .{ self.ws.name, self.live.history.view, failure, err });
            self.pause.leave();
            return error.HalfWritten;
        };
        _ = self.pause.end();
        self.before.undo();
        return err;
    }
};

fn writerFor(arena: Allocator, ws: store.Workspace, live: Live, merge: *Merge, side: merging.Side, bin: *writing.Bin) writing.Writer {
    return .{ .arena = arena, .merge = merge, .view = live.folder, .side = side, .build = ws.build, .bin = bin };
}

/// Give a view the files of one of its checkpoints again.
fn goBack(arena: Allocator, gpa: Allocator, ws: store.Workspace, live: Live, saved: linux.fd_t, bin: *writing.Bin) Error!void {
    const history = live.history.checkpoints;
    const temporary = ".new-half";
    btrfs.deleteSubvolumeAt(history, temporary) catch |err| if (err != error.NotFound) return err;
    try btrfs.snapshotAt(live.folder, history, temporary, .read_only);
    defer btrfs.deleteSubvolumeAt(history, temporary) catch |err| store.logLeftover(temporary, err);
    const files = try sys.openDirAt(history, temporary);
    defer sys.close(files);
    const own: changes.Delta = try .compare(arena, saved, files);
    const nothing: changes.Delta = try .init(arena);
    var merge: Merge = try .init(arena, gpa, &own, &nothing, .{ .base = saved, .own = files, .their = saved });
    merge.takeAll(.their);
    var writer = writerFor(arena, ws, live, &merge, .own, bin);
    defer writer.close();
    try writer.prepare();
    try writer.write();
    for (ws.build) |path| try store.ensureBuildFolder(live.folder, path);
    try live.setFacts(arena, try store.readFacts(store.ViewFacts, arena, saved, store.view_attribute));
    try live.history.setWayBack(arena, null);
}

/// Undo what a crash or a full disk left half written in a view. Its sandboxes may not go on
/// before.
pub fn recover(s: *Store, arena: Allocator, ws: store.Workspace, view: [:0]const u8) Error!void {
    const live: Live = Live.open(ws, view) catch |err| return if (err == error.UnknownView) {} else err;
    defer live.close();
    const number = try live.history.wayBack() orelse return;
    const history = live.history.checkpoints;
    // With the second checkpoint, all was written
    if (try store.openSnapshot(arena, history, number + 1)) |after| return sys.close(after);
    const saved = try store.openSnapshot(arena, history, number) orelse return error.UnknownCheckpoint;
    defer sys.close(saved);
    var bin: writing.Bin = .{ .arena = arena, .folder = ws.views, .name = try std.fmt.allocPrint(arena, ".old-{s}", .{try live.history.id(number).print(arena)}) };
    defer bin.empty();
    try goBack(arena, s.locks.gpa, ws, live, saved, &bin);
    // The history is as before, too
    const hidden = try store.temporaryName(arena, number);
    btrfs.deleteSubvolumeAt(history, hidden) catch |err| if (err != error.NotFound) store.logLeftover(hidden, err);
    std.log.info("{s}/{s} is back at checkpoint {d}", .{ ws.name, view, number });
}
