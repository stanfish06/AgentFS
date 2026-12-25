//! What separates two states of a workspace.
//!
//! btrfs can only compare states of one view. So two states are compared through one that
//! both go back to, and each side's changes are counted from there (D17). The way back from
//! a state is the log of its view down to the checkpoint that the view was made from, then
//! the log of that view, and so on.

const std = @import("std");
const linux = std.os.linux;
const btrfs = @import("btrfs.zig");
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
    var own_changes = try states.changesSince(own, start.at, start.own_way);
    var their_changes = try states.changesSince(their, start.at, start.their_way);
    if (files) |old| {
        if (own.files) |new| try own_changes.settle(s.locks.gpa, old, new);
        if (their.files) |new| try their_changes.settle(s.locks.gpa, old, new);
    }
    const together: merge.Merge = try .init(arena, s.locks.gpa, &own_changes, &their_changes, .{
        .base = files,
        .own = own.files,
        .their = their.files,
    });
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
    /// Checkpoint that the view was made from
    base: ?CheckpointId,
    /// Null when the checkpoint was deleted
    files: ?linux.fd_t,
    /// Holds the view as it is now for the time of the request
    temporary: ?[:0]const u8 = null,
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
        for (self.temporaries.items) |each| btrfs.deleteSubvolumeAt(each.history.checkpoints, each.name) catch |err|
            store.logLeftover(each.name, err);
        for (self.histories.values()) |history| history.close();
    }

    pub fn find(self: *States, name: []const u8) Error!State {
        if (std.mem.findScalar(u8, name, '@') == null) return self.now(name);
        const id: CheckpointId = try .parse(self.arena, name);
        const header = try self.headerOf(id);
        return .{ .view = id.view, .number = id.number, .base = try self.parse(header.base), .files = try self.open(id) };
    }

    /// Take a snapshot of a view as it is, without a pause.
    fn now(self: *States, name: []const u8) Error!State {
        try store.checkName(name);
        var held = try self.store.locks.acquire(self.arena, self.ws.name, name, null);
        defer held.release();
        const view = try self.arena.dupeSentinel(u8, name, 0);
        const live = try store.orUnknown(sys.openDirAt(self.ws.views, view), error.UnknownView);
        defer sys.close(live);
        const history = try self.historyOf(view);
        const facts = try store.readFacts(store.ViewFacts, self.arena, live, store.view_attribute);
        const unique = self.store.temporaries.fetchAdd(1, .monotonic);
        const temporary = try std.fmt.allocPrintSentinel(self.arena, ".new-state-{d}", .{unique}, 0);
        try self.temporaries.ensureUnusedCapacity(self.arena, 1);
        try btrfs.snapshotAt(live, history.checkpoints, temporary, .read_only);
        self.temporaries.appendAssumeCapacity(.{ .history = history, .name = temporary });
        return .{
            .view = view,
            .number = try store.lastNumber(history.checkpoints),
            .base = try self.parse(facts.base),
            .files = try self.keepOpen(try sys.openDirAt(history.checkpoints, temporary)),
            .temporary = temporary,
        };
    }

    fn parentOf(self: *States, state: State) Error!State {
        if (state.base) |base| return self.now(base.view) catch |err|
            // The parent was discarded
            if (err == error.UnknownView) self.find(try base.print(self.arena)) else err;
        const before = try self.newestOf(state) orelse return error.UnknownCheckpoint;
        return self.find(try before.print(self.arena));
    }

    // --- the way back ---

    /// A state on the way back, and the views between it and where the way began.
    const Start = struct { at: CheckpointId, own_way: []const Step, their_way: []const Step };
    /// Part of the way in one view: from checkpoint `from` down to the one the view was made from.
    const Step = struct { from: CheckpointId, base: ?CheckpointId };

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

    fn wayBack(self: *States, state: State) Error![]const Step {
        var way: std.ArrayList(Step) = .empty;
        var base = state.base;
        if (try self.newestOf(state)) |from| {
            // A view without a checkpoint of its own goes on from its base
            if (base == null or !from.eql(base.?)) try way.append(self.arena, .{ .from = from, .base = base });
        }
        while (base) |from| {
            base = try self.parse((try self.headerOf(from)).base);
            try way.append(self.arena, .{ .from = from, .base = base });
        }
        return way.items;
    }

    /// The checkpoint that a state goes on from, or is.
    fn newestOf(self: *States, state: State) Error!?CheckpointId {
        if (state.temporary == null) return .{ .view = state.view, .number = state.number };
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

    /// Everything that changed from the checkpoint `start` to a state, along the way found.
    pub fn changesSince(self: *States, state: State, start: CheckpointId, way: []const Step) Error!changes.Delta {
        // Newest first
        var lists: std.ArrayList([]const changes.Change) = .empty;
        if (state.temporary != null) try lists.append(self.arena, try self.sinceCheckpoint(state));
        for (way, 1..) |step, length| {
            const goal = if (length == way.len) start else step.base.?;
            var at = step.from;
            while (!at.eql(goal)) {
                const history = try self.historyOf(at.view);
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
    fn sinceCheckpoint(self: *States, state: State) Error![]const changes.Change {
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
        return kept.items;
    }

    fn isBuilt(self: *const States, path: []const u8) bool {
        for (self.ws.build) |folder| {
            if (std.mem.startsWith(u8, path, folder) and (path.len == folder.len or path[folder.len] == '/')) return true;
        }
        return false;
    }

    // --- metadata ---

    fn parse(self: *States, id: ?[]const u8) Error!?CheckpointId {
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
