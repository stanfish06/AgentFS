//! What separates two states of a workspace.
//!
//! btrfs can only compare states of one view. So two states are compared through one that
//! both go back to, and each side's changes are counted from there (D17). The way back from
//! a state is the log of its view down to the checkpoint that the view was made from, then
//! the log of that view, and so on.

const std = @import("std");
const linux = std.os.linux;
const changes = @import("changes.zig");
const log = @import("log.zig");
const merge = @import("merge.zig");
const store = @import("store.zig");
const sys = @import("sys.zig");

const Allocator = std.mem.Allocator;
const CheckpointId = store.CheckpointId;
const Error = store.Error;
const History = store.History;

pub const Diff = struct {
    /// The newest state that both go back to
    start: []const u8,
    /// What each side changed since then
    own: []const changes.Change,
    their: []const changes.Change,
    /// Files that both changed and that are not the same now
    both: []const merge.Clash,
};

/// Compare a view with another one, by default with its parent. Both can also be named by a
/// checkpoint. A view without a parent is compared with its newest checkpoint.
pub fn diff(s: *store.Store, arena: Allocator, workspace: []const u8, view: []const u8, with: ?[]const u8) Error!Diff {
    const ws = try s.openWorkspace(arena, workspace);
    defer ws.close();
    var states: States = .{ .store = s, .arena = arena, .ws = ws };
    defer states.close();
    const own = try states.find(view);
    const their = if (with) |name| try states.find(name) else try states.parentOf(own);

    // Nobody deletes a checkpoint from here on
    var reading = try s.locks.share(arena, workspace, store.saved_lock);
    defer reading.release();
    const start = try states.commonStart(own, their);
    const files = try states.open(start.at);
    var own_changes = try states.changesSince(start.at, start.own_way);
    if (own.unsaved) try own_changes.then(&try states.unsavedChanges(own));
    var their_changes = try states.changesSince(start.at, start.their_way);
    if (their.unsaved) try their_changes.then(&try states.unsavedChanges(their));
    if (files) |old| {
        if (own.files) |new| try own_changes.settle(s.locks.gpa, old, new);
        if (their.files) |new| try their_changes.settle(s.locks.gpa, old, new);
    }
    var together: merge.Merge = try .init(arena, s.locks.gpa, &own_changes, &their_changes, .{
        .base = files,
        .own = own.files,
        .their = their.files,
    });
    try together.combine();
    return .{
        .start = try start.at.print(arena),
        .own = try own_changes.list(),
        .their = try their_changes.list(),
        .both = try together.clashes(),
    };
}

/// A checkpoint, or a view as it is now.
pub const State = struct {
    view: [:0]const u8,
    /// Number of the checkpoint. For a view as it is now, that of its newest one.
    number: u64,
    /// Checkpoint of the parent that the view goes back to, and the one of its own right after
    base: ?CheckpointId,
    start: ?u64,
    /// Null when the checkpoint was deleted
    files: ?linux.fd_t,
    /// It is a view as it is now, which can differ from its newest checkpoint
    unsaved: bool = false,

    pub fn id(self: State) CheckpointId {
        return .{ .view = self.view, .number = self.number };
    }
};

/// The states that a request looks at, with the folders they are in.
pub const States = struct {
    store: *store.Store,
    arena: Allocator,
    ws: store.Workspace,
    histories: std.StringArrayHashMapUnmanaged(History) = .empty,
    opened: std.ArrayList(linux.fd_t) = .empty,
    temporaries: std.ArrayList(struct { history: History, name: [:0]const u8 }) = .empty,

    pub fn close(self: *States) void {
        for (self.opened.items) |fd| sys.close(fd);
        for (self.temporaries.items) |each| self.ws.dropTemporary(each.history.checkpoints, each.name) catch |err|
            store.logLeftover(each.name, err);
        for (self.histories.values()) |history| history.close();
    }

    pub fn find(self: *States, name: []const u8) Error!State {
        if (std.mem.findScalar(u8, name, '@') == null) return self.now(name);
        return self.saved(try .parse(self.arena, name));
    }

    pub fn saved(self: *States, id: CheckpointId) Error!State {
        const header = try self.headerOf(id);
        return .{
            .view = id.view,
            .number = id.number,
            .base = try self.parse(header.base),
            .start = header.start,
            .files = try self.open(id),
        };
    }

    /// A Btrfs snapshot needs one syscall. XFS has to pause the view for the walk.
    fn now(self: *States, name: []const u8) Error!State {
        try store.checkName(name);
        var held = try self.store.locks.acquire(self.arena, self.ws.name, name, null);
        defer held.release();
        const live: store.Live = try .open(self.ws, try self.arena.dupeSentinel(u8, name, 0));
        defer live.close();
        try self.store.mend(self.arena, self.ws, live);
        const history = try self.historyOf(live.history.view);
        const unique = self.store.temporaries.fetchAdd(1, .monotonic);
        const temporary = try std.fmt.allocPrintSentinel(self.arena, ".new-state-{d}", .{unique}, 0);
        try self.temporaries.ensureUnusedCapacity(self.arena, 1);
        if (self.ws.filesystem == .xfs) {
            var pause = try self.store.freezer.begin(self.arena, history.checkpoints);
            defer _ = pause.end();
            try self.ws.snapshot(live.folder, history.checkpoints, temporary, .temporary);
        } else try self.ws.snapshot(live.folder, history.checkpoints, temporary, .temporary);
        self.temporaries.appendAssumeCapacity(.{ .history = history, .name = temporary });
        var state = try self.unsavedState(live, try store.lastNumber(history.checkpoints));
        state.files = try self.keepOpen(try sys.openDirAt(history.checkpoints, temporary));
        return state;
    }

    /// A view after its checkpoint `number`. To list what changed since that one, `files`
    /// has to be replaced by those of a snapshot.
    pub fn unsavedState(self: *States, live: store.Live, number: u64) Error!State {
        const facts = try live.facts(self.arena);
        return .{
            .view = live.history.view,
            .number = number,
            .base = try self.parse(facts.base),
            .start = facts.start,
            .files = live.folder,
            .unsaved = true,
        };
    }

    fn parentOf(self: *States, state: State) Error!State {
        if (state.base) |base| return if (try self.isLive(base)) self.now(base.view) else self.saved(base);
        return self.saved(try self.newestOf(state) orelse return error.UnknownCheckpoint);
    }

    // --- views and their checkpoints ---

    /// Whether a checkpoint is of the view that has its name now, and not of an earlier one.
    pub fn isLive(self: *States, id: CheckpointId) Error!bool {
        const live = store.Live.open(self.ws, id.view) catch |err| return if (err == error.UnknownView) false else err;
        defer live.close();
        return self.isOfSameView(live.folder, id);
    }

    fn isOfSameView(self: *States, files: linux.fd_t, id: CheckpointId) Error!bool {
        const facts = try store.readFacts(store.ViewFacts, self.arena, files, store.view_attribute);
        const saved_files = store.openCheckpoint(self.arena, self.ws, id) catch |err|
            return if (err == error.UnknownCheckpoint) id.number > (facts.starts_after orelse return err) else err;
        defer sys.close(saved_files);
        return facts.covers(files, saved_files, id.number);
    }

    /// The newest checkpoint of a view by its name.
    pub fn newestOfView(self: *States, name: []const u8) Error!?CheckpointId {
        const live: store.Live = try .open(self.ws, try self.arena.dupeSentinel(u8, name, 0));
        defer live.close();
        return self.newestOf(try self.unsavedState(live, try store.lastNumber(live.history.checkpoints)));
    }

    /// The newest checkpoint of the view that `id` was taken of. That view can be gone, and
    /// a later one can have its name.
    fn newestLike(self: *States, id: CheckpointId) Error!CheckpointId {
        const history = try self.historyOf(id.view);
        const numbers = try store.listNumbers(self.arena, &.{history.checkpoints});
        var left = numbers.len;
        while (left > 0 and numbers[left - 1] > id.number) : (left -= 1) {
            const newer = history.id(numbers[left - 1]);
            const files = store.openCheckpoint(self.arena, self.ws, newer) catch |err|
                if (err == error.UnknownCheckpoint) continue else return err;
            defer sys.close(files);
            if (try self.isOfSameView(files, id)) return newer;
        }
        return id;
    }

    /// What a view with this base takes in next: the newest checkpoint of its parent. After
    /// the last one of a parent that is gone, it goes on with the parent of that one.
    pub fn nextFor(self: *States, base: CheckpointId) Error!?CheckpointId {
        const newest = try self.newestLike(base);
        if (!newest.eql(base) or try self.isLive(base)) return newest;
        const above = try self.parse((try self.headerOf(base)).base) orelse return null;
        return try self.newestLike(above);
    }

    // --- the way back ---

    /// A state on the way back, and the views between it and where the way began.
    pub const Start = struct { at: CheckpointId, own_way: []const Step, their_way: []const Step };
    /// Part of the way in one view: from checkpoint `from` down to `start`, the one after its
    /// last rebase if it had any, and from there to `base` in the parent.
    const Step = struct { from: CheckpointId, start: ?u64, base: ?CheckpointId };

    /// The nearest checkpoint that both states go back to.
    pub fn commonStart(self: *States, own: State, their: State) Error!Start {
        const own_way = try self.wayBack(own);
        const their_way = try self.wayBack(their);
        for (0..own_way.len + their_way.len) |distance| {
            for (own_way[0..@min(distance + 1, own_way.len)], 0..) |step, index| {
                if (distance - index >= their_way.len) continue;
                const at = try self.meet(step.from, their_way[distance - index].from) orelse continue;
                return .{ .at = at, .own_way = own_way[0 .. index + 1], .their_way = their_way[0 .. distance - index + 1] };
            }
        }
        return error.UnknownCheckpoint;
    }

    pub fn wayBack(self: *States, state: State) Error![]const Step {
        var way: std.ArrayList(Step) = .empty;
        var base = state.base;
        if (try self.newestOf(state)) |from| {
            // A view without a checkpoint of its own goes on from its base
            if (base == null or !from.eql(base.?)) try way.append(self.arena, .{ .from = from, .start = state.start, .base = base });
        }
        while (base) |from| {
            const header = try self.headerOf(from);
            base = try self.parse(header.base);
            try way.append(self.arena, .{ .from = from, .start = header.start, .base = base });
        }
        return way.items;
    }

    /// The checkpoint that a state goes on from, or is.
    pub fn newestOf(self: *States, state: State) Error!?CheckpointId {
        if (!state.unsaved) return state.id();
        return store.stateBefore(self.arena, try self.historyOf(state.view), state.number + 1, state.files.?);
    }

    /// Follow two checkpoints of one view back to where they come together.
    fn meet(self: *States, a: CheckpointId, b: CheckpointId) Error!?CheckpointId {
        if (!std.mem.eql(u8, a.view, b.view)) return null;
        var x, var y = .{ a.number, b.number };
        while (x != y) {
            const from = try self.parse((try self.headerOf(.{ .view = a.view, .number = @max(x, y) })).from) orelse return null;
            // It leads to another view, so one of the two is of an earlier view of this name
            if (!std.mem.eql(u8, from.view, a.view)) return null;
            if (x > y) x = from.number else y = from.number;
        }
        return .{ .view = a.view, .number = x };
    }

    /// Everything that changed from the checkpoint `start` to the one the way begins with.
    pub fn changesSince(self: *States, start: CheckpointId, way: []const Step) Error!changes.Delta {
        // Newest first
        var lists: std.ArrayList([]const changes.Change) = .empty;
        for (way, 1..) |step, length| {
            const goal = if (length == way.len) start else step.base.?;
            var at = step.from;
            while (!at.eql(goal)) {
                const history = try self.historyOf(at.view);
                if (length < way.len and step.start == at.number) {
                    // The step of the rebase itself starts from the state before it
                    const own = try log.read(self.arena, history.log, .own, at.number, .all) orelse return error.CorruptMetadata;
                    try lists.append(self.arena, own.changes);
                    break;
                }
                const entry = try self.store.readEntry(self.arena, self.ws, history, at.number, .all) orelse return error.UnknownCheckpoint;
                try lists.append(self.arena, entry.changes);
                at = try self.parse(entry.header.from) orelse return error.CorruptMetadata;
            }
        }
        var sum: changes.Delta = try .init(self.arena);
        while (lists.pop()) |list| {
            const next: changes.Delta = try .parse(self.arena, list);
            try sum.then(&next);
        }
        return sum;
    }

    /// What changed in a view since its newest checkpoint.
    pub fn unsavedChanges(self: *States, state: State) Error!changes.Delta {
        const before = try self.newestOf(state) orelse return error.UnknownCheckpoint;
        const old = try self.open(before) orelse return error.UnknownCheckpoint;
        const delta: changes.Delta = try .compare(self.arena, old, state.files.?);
        // A checkpoint has no build folders, but the view as it is can have ordinary ones
        var kept: std.ArrayList(changes.Change) = .empty;
        for (try delta.list()) |change| {
            if (change.change == .deleted or !self.isBuilt(change.path)) {
                try kept.append(self.arena, change);
            } else if (change.change == .moved) {
                try kept.append(self.arena, .{ .path = change.was orelse change.path, .change = .deleted, .kind = change.kind });
            }
        }
        return .parse(self.arena, kept.items);
    }

    fn isBuilt(self: *const States, path: []const u8) bool {
        for (self.ws.build) |folder| {
            if (std.mem.startsWith(u8, path, folder) and (path.len == folder.len or path[folder.len] == '/')) return true;
        }
        return false;
    }

    // --- metadata ---

    pub fn parse(self: *States, id: ?[]const u8) Error!?CheckpointId {
        return if (id) |text| try .parse(self.arena, text) else null;
    }

    fn historyOf(self: *States, view: [:0]const u8) Error!History {
        const entry = try self.histories.getOrPut(self.arena, view);
        if (!entry.found_existing) {
            errdefer _ = self.histories.pop();
            entry.value_ptr.* = try .open(self.ws, view);
        }
        return entry.value_ptr.*;
    }

    fn headerOf(self: *States, id: CheckpointId) Error!log.Header {
        const history = self.historyOf(id.view) catch |err| return if (err == error.UnknownView) error.UnknownCheckpoint else err;
        const entry = try self.store.readEntry(self.arena, self.ws, history, id.number, .header) orelse return error.UnknownCheckpoint;
        return entry.header;
    }

    /// The files of a checkpoint. Null when it was deleted.
    pub fn open(self: *States, id: CheckpointId) Error!?linux.fd_t {
        const fd = store.openCheckpoint(self.arena, self.ws, id) catch |err| return if (err == error.UnknownCheckpoint) null else err;
        return try self.keepOpen(fd);
    }

    fn keepOpen(self: *States, fd: linux.fd_t) Error!linux.fd_t {
        errdefer sys.close(fd);
        try self.opened.append(self.arena, fd);
        return fd;
    }
};
