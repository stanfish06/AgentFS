//! Replaces files in a view while its sandboxes stand still.
//!
//! The view is saved before and after, and the number of the first checkpoint is noted as
//! the way back. When something fails or the daemon dies before the second checkpoint
//! exists, the view gets its old files again.

const std = @import("std");
const linux = std.os.linux;
const changes = @import("changes.zig");
const freezer = @import("freezer.zig");
const merging = @import("merge.zig");
const store = @import("store.zig");
const sys = @import("sys.zig");
const writing = @import("write.zig");

const Allocator = std.mem.Allocator;
const Error = store.Error;
const Live = store.Live;
const Merge = merging.Merge;
const Store = store.Store;

/// The sandboxes of the view stand still from `begin` until `save` or `giveUp`.
pub const Edit = struct {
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
    /// The first checkpoint stays, whatever happens
    is_needed: bool = false,
    bin: writing.Bin,
    paused: u64 = 0,

    pub fn begin(s: *Store, arena: Allocator, ws: store.Workspace, live: Live, about: store.About) Error!Edit {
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

    pub fn close(self: *Edit) void {
        sys.close(self.files);
        self.bin.empty();
    }

    /// Bring the files to the result of a merge in which they are one `side`.
    pub fn write(self: *Edit, merge: *Merge, side: merging.Side) Error!void {
        // Comes first: a crash would leave the folder that the writer makes
        try self.live.history.setWayBack(self.arena, self.before.id.number);
        self.is_writing = true;
        // XFS commits the preceding snapshot before the first change. Persist
        // its rollback pointer as well before changing the live tree.
        if (self.ws.filesystem == .xfs) try self.store.sync(self.live.history.checkpoints);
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
    pub fn save(self: *Edit, facts: store.ViewFacts, about: store.About) Error!void {
        try self.live.setFacts(self.arena, facts);
        var after = try self.store.prepare(self.arena, self.ws, self.live, about, null);
        std.debug.assert(after.id.number == self.after.id.number);
        after.is_hidden = true;
        errdefer after.undo();
        try after.takeSnapshots();
        self.after = after;
        self.is_saved = true;
        self.paused = self.pause.end();
    }

    /// The files are right as they are, so the first checkpoint is enough.
    pub fn saveFacts(self: *Edit, facts: store.ViewFacts) Error!void {
        self.is_needed = true;
        try self.live.setFacts(self.arena, facts);
        try self.store.sync(self.live.folder);
        self.is_saved = true;
        self.paused = self.pause.end();
    }

    /// What is left to do once the sandboxes run again. The next request does what fails here.
    pub fn finish(self: *Edit) void {
        const history = self.live.history;
        Store.finishHistory(self.arena, self.ws, history) catch |err|
            std.log.err("the last checkpoints of {s}/{s} have no numbers yet: {t}", .{ self.ws.name, history.view, err });
    }

    /// Write down what the request changed. btrfs would report a file that moved and got new
    /// content as a new one.
    pub fn writeStep(self: *Edit, step: []const changes.Change) void {
        const history = self.live.history;
        self.store.writeEntry(self.arena, self.ws, history, self.after.id.number, step) catch |err|
            std.log.err("cannot write the list of {s}@{d}: {t}", .{ history.view, self.after.id.number, err });
    }

    /// Bring the files back to where they were. Returns the error to report.
    pub fn giveUp(self: *Edit, err: Error) Error {
        std.debug.assert(!self.is_saved);
        if (self.is_writing) goBack(self.arena, self.store.locks.gpa, self.ws, self.live, self.files, &self.bin) catch |failure| {
            // Between two states, no program may read the files or go on writing. The first
            // checkpoint and the note stay for the next request, or the next start.
            std.log.err("{s}/{s} is half written and stays paused: {t}, after {t}", .{ self.ws.name, self.live.history.view, failure, err });
            self.pause.leave();
            return error.HalfWritten;
        };
        self.cancel();
        return err;
    }

    /// Let the sandboxes go on. Nothing was written.
    pub fn cancel(self: *Edit) void {
        self.release();
        self.drop();
    }

    /// The first half of `cancel`, for a request that goes on reading the first checkpoint.
    pub fn release(self: *Edit) void {
        self.paused = self.pause.end();
    }

    /// The second half. It has to come before another edit of the view finishes, because that
    /// one gives every checkpoint its number.
    pub fn drop(self: *Edit) void {
        if (self.is_needed) self.finish() else self.before.undo();
    }
};

fn writerFor(arena: Allocator, ws: store.Workspace, live: Live, merge: *Merge, side: merging.Side, bin: *writing.Bin) writing.Writer {
    return .{ .arena = arena, .merge = merge, .view = live.folder, .side = side, .build = ws.build, .bin = bin };
}

/// Give a view the files of one of its checkpoints again.
fn goBack(arena: Allocator, gpa: Allocator, ws: store.Workspace, live: Live, saved: linux.fd_t, bin: *writing.Bin) Error!void {
    const history = live.history.checkpoints;
    const temporary = ".new-half";
    ws.dropTemporary(history, temporary) catch |err| if (err != error.NotFound) return err;
    try ws.snapshot(live.folder, history, temporary, .temporary);
    defer ws.dropTemporary(history, temporary) catch |err| store.logLeftover(temporary, err);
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
    if (ws.filesystem == .xfs) _ = try sys.check(linux.syncfs(live.folder));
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
    // The first checkpoint stays. A parent that was written before can name it in its log.
    try goBack(arena, s.locks.gpa, ws, live, saved, &bin);
    std.log.info("{s}/{s} is back at checkpoint {d}", .{ ws.name, view, number });
}
