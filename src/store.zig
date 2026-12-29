//! Workspaces, views and checkpoints on one Btrfs or reflink-enabled XFS volume.
//!
//! The folders are the only record of what exists:
//!
//!   workspaces/NAME/policy.json          build folders of the workspace, rules for merging
//!   workspaces/NAME/packages             package store
//!   workspaces/NAME/views/VIEW           writable tree
//!   workspaces/NAME/checkpoints/VIEW/N   private snapshot; the folder is the view's history
//!   workspaces/NAME/log/VIEW/N           what that checkpoint changed; stays when it is deleted
//!   workspaces/NAME/conflicts/VIEW/N     what the rebase that ended with N could not decide
//!   workspaces/NAME/steps/VIEW           copies for merge programs while a rebase runs them
//!
//! Unfinished work has a name starting with ".new-" or ".old-". It gets its real name in
//! one step at the end, and `recover` clears what a crash left. Facts about a view or a
//! checkpoint are attributes on it, so they are saved with the snapshot itself.
//! Attributes named trusted.* are readable only by root outside of containers.

const std = @import("std");
const linux = std.os.linux;
const btrfs = @import("btrfs.zig");
const changes = @import("changes.zig");
const conflicts = @import("conflicts.zig");
const editing = @import("edit.zig");
const freezer = @import("freezer.zig");
const log = @import("log.zig");
const repository = @import("repository.zig");
const steps = @import("steps.zig");
const sys = @import("sys.zig");
const xfs = @import("xfs.zig");

const Allocator = std.mem.Allocator;

pub const main_view = "main";
pub const view_attribute = "trusted.agentfs.view";
const checkpoint_attribute = "trusted.agentfs.checkpoint";
const counter_attribute = "trusted.agentfs.counter";
/// On the folder of checkpoints: number of the one to go back to while a request replaces
/// files in the view, until that request is done. Empty otherwise.
const writing_attribute = "trusted.agentfs.writing";
const policy_name = "policy.json";
const new_policy_name = ".new-policy.json";
const max_note = 1024;
const max_by = 256;

pub const Error = freezer.Error || changes.Error || error{
    InvalidName,
    InvalidBuildPath,
    InvalidRule,
    InvalidCheckpoint,
    NoteTooLong,
    UnknownWorkspace,
    UnknownView,
    UnknownCheckpoint,
    /// The view holds a subvolume that a checkpoint would silently leave out
    NestedSubvolume,
    SandboxAttached,
    CheckpointInUse,
    /// The view was not made from another one
    NoParent,
    /// The view to rebase on was itself made from this one
    InvalidParent,
    /// The last rebase left files that somebody has to decide on first
    OpenConflicts,
    /// The parent has changes that the view has to take in before it can be merged
    RebaseFirst,
    /// A git command runs in the view or its parent, or left a lock behind when it was killed
    GitBusy,
    /// The view or its parent is in the middle of a merge, a rebase or the like of git. It has
    /// to be done or given up before the commits of the two can come together.
    GitUnfinished,
    /// Git could not merge a repository, and nothing was written
    GitFailed,
    UnknownConflict,
    /// A request could neither finish writing into the view nor go back, because the disk is
    /// full. Its sandboxes stand still, and the next request for the view tries again.
    HalfWritten,
    CorruptMetadata,
};

/// What there is to say about an error, for the one who has to do something about it
pub const Trouble = struct {
    view: ?[]const u8 = null,
    /// In the view
    path: ?[]const u8 = null,
    folders: ?[]const []const u8 = null,
    /// What git said
    message: ?[]const u8 = null,
};

const Policy = struct { build: []const [:0]const u8, merge: []const steps.Rule = &.{} };
pub const ViewFacts = struct {
    /// Checkpoint of the parent that it started from, or took in with its last rebase
    base: ?[]const u8 = null,
    /// Number of its own checkpoint right after its last rebase. The log keeps for it what
    /// the view had changed itself by then.
    start: ?u64 = null,
    /// The view's own checkpoints have higher numbers. Lower ones are of an earlier view of
    /// the same name. Null in a view from before there was a log.
    starts_after: ?u64 = null,

    /// Whether `saved`, checkpoint `number`, is one of the view that `snapshot` was taken of.
    pub fn covers(self: ViewFacts, snapshot: linux.fd_t, saved: linux.fd_t, number: u64) Error!bool {
        if (self.starts_after) |last| return number > last;
        const source = (try btrfs.originOf(snapshot)).source;
        return std.mem.eql(u8, &source, &(try btrfs.originOf(saved)).source);
    }
};
const CheckpointFacts = struct {
    created_ms: u64,
    note: []const u8,
    op: log.Op = .checkpoint,
    by: []const u8 = "",
    with: ?[]const u8 = null,

    fn header(self: CheckpointFacts) log.Header {
        return .{ .created_ms = self.created_ms, .op = self.op, .by = self.by, .note = self.note, .with = self.with };
    }
};

pub const View = struct {
    view: []const u8,
    /// Checkpoint of the parent that it started from, or took in with its last rebase
    base: ?[]const u8,
    /// Files that the last rebase could not decide
    conflicts: usize,
    path: []const u8,
    sandboxes: []const [:0]const u8,
};
pub const Checkpoint = struct {
    checkpoint: []const u8,
    created_ms: u64,
    op: log.Op,
    /// Who took it, as the application names them
    by: []const u8,
    note: []const u8,
};
/// What to say about a checkpoint in the log
pub const About = struct {
    op: log.Op = .checkpoint,
    by: []const u8 = "",
    note: []const u8 = "",
    with: ?[]const u8 = null,
};
pub const Logged = struct {
    checkpoint: []const u8,
    /// State that the changes start from
    from: ?[]const u8,
    created_ms: u64,
    op: log.Op,
    by: []const u8,
    note: []const u8,
    /// The checkpoint that a rebase or merge took in
    with: ?[]const u8,
    /// The checkpoint was deleted, and only its list is left
    forgotten: bool,
    /// Null when the state before is not known
    files: ?log.Counts,
};
pub const Taken = struct {
    checkpoint: []const u8,
    /// Time the sandboxes stood still
    paused_us: u64,
};
/// The last checkpoint. Null when `force` gave it up.
pub const Discarded = struct { checkpoint: ?[]const u8 };
pub const Created = struct { path: []const u8, packages: []const u8 };
pub const Opened = struct { path: []const u8, base: []const u8, paused_us: u64 = 0 };

/// A name is also a folder name. The first letter rules out "..", and ".new-x".
pub fn checkName(name: []const u8) Error!void {
    if (name.len == 0 or name.len > 64) return error.InvalidName;
    if (!std.ascii.isAlphanumeric(name[0])) return error.InvalidName;
    for (name) |c| switch (c) {
        'a'...'z', 'A'...'Z', '0'...'9', '.', '_', '-' => {},
        else => return error.InvalidName,
    };
}

pub fn checkTexts(note: []const u8, by: []const u8) Error!void {
    if (note.len > max_note or by.len > max_by) return error.NoteTooLong;
}

fn checkBuildPaths(paths: []const []const u8) Error!void {
    if (paths.len > 64) return error.InvalidBuildPath;
    for (paths, 0..) |path, index| {
        if (path.len == 0 or path.len > 512) return error.InvalidBuildPath;
        if (std.mem.findScalar(u8, path, 0) != null) return error.InvalidBuildPath;
        var parts = std.mem.splitScalar(u8, path, '/');
        while (parts.next()) |part| {
            if (part.len == 0 or part.len > linux.NAME_MAX) return error.InvalidBuildPath;
            if (std.mem.eql(u8, part, ".") or std.mem.eql(u8, part, "..")) return error.InvalidBuildPath;
        }
        for (paths[0..index]) |other| {
            // One inside the other, or the same path twice
            const short, const long = if (path.len < other.len) .{ path, other } else .{ other, path };
            if (!std.mem.startsWith(u8, long, short)) continue;
            if (long.len == short.len or long[short.len] == '/') return error.InvalidBuildPath;
        }
    }
}

pub const CheckpointId = struct {
    view: [:0]const u8,
    number: u64,

    pub fn parse(arena: Allocator, text: []const u8) Error!CheckpointId {
        const at = std.mem.findScalar(u8, text, '@') orelse return error.InvalidCheckpoint;
        checkName(text[0..at]) catch return error.InvalidCheckpoint;
        return .{
            .view = try arena.dupeSentinel(u8, text[0..at], 0),
            .number = std.fmt.parseInt(u64, text[at + 1 ..], 10) catch return error.InvalidCheckpoint,
        };
    }

    pub fn print(self: CheckpointId, arena: Allocator) Error![]const u8 {
        return std.fmt.allocPrint(arena, "{s}@{d}", .{ self.view, self.number });
    }

    pub fn eql(a: CheckpointId, b: CheckpointId) bool {
        return a.number == b.number and std.mem.eql(u8, a.view, b.view);
    }
};

pub fn orUnknown(result: sys.Error!linux.fd_t, unknown: Error) Error!linux.fd_t {
    return result catch |err| if (err == error.NotFound) unknown else err;
}

/// Locks by name within a workspace. Unused ones are freed. To never wait in a circle, a
/// request takes them in this order: views, then `saved_lock`, then the log of a view.
const Locks = struct {
    io: std.Io,
    gpa: Allocator,
    table: std.Io.Mutex = .init,
    entries: std.StringHashMapUnmanaged(*Entry) = .empty,

    const Entry = struct { lock: std.Io.RwLock = .init, users: usize = 0, key: []const u8 };
    const Held = struct {
        locks: *Locks,
        entries: [2]?*Entry = .{ null, null },
        shared: bool = false,

        pub fn release(self: *Held) void {
            for (&self.entries) |*slot| if (slot.*) |entry| {
                if (self.shared) entry.lock.unlockShared(self.locks.io) else entry.lock.unlock(self.locks.io);
                self.locks.drop(entry);
                slot.* = null;
            };
        }
    };

    /// Take a lock that others can share.
    pub fn share(self: *Locks, arena: Allocator, workspace: []const u8, name: []const u8) Error!Held {
        const entry = try self.find(try std.fmt.allocPrint(arena, "{s}/{s}", .{ workspace, name }));
        entry.lock.lockSharedUncancelable(self.io);
        return .{ .locks = self, .entries = .{ entry, null }, .shared = true };
    }

    pub fn acquire(self: *Locks, arena: Allocator, workspace: []const u8, first: []const u8, second: ?[]const u8) Error!Held {
        var names = [2]?[]const u8{ first, second };
        if (second) |other| switch (std.mem.order(u8, first, other)) {
            .lt => {},
            // Everybody locks in the same order, so nobody waits in a circle
            .gt => names = .{ other, first },
            .eq => names[1] = null,
        };
        var held: Held = .{ .locks = self };
        errdefer held.release();
        for (names, 0..) |name, index| {
            if (name == null) continue;
            const entry = try self.find(try std.fmt.allocPrint(arena, "{s}/{s}", .{ workspace, name.? }));
            entry.lock.lockUncancelable(self.io);
            held.entries[index] = entry;
        }
        return held;
    }

    fn find(self: *Locks, key: []const u8) Error!*Entry {
        self.table.lockUncancelable(self.io);
        defer self.table.unlock(self.io);
        if (self.entries.get(key)) |entry| {
            entry.users += 1;
            return entry;
        }
        const entry = try self.gpa.create(Entry);
        errdefer self.gpa.destroy(entry);
        entry.* = .{ .users = 1, .key = try self.gpa.dupe(u8, key) };
        errdefer self.gpa.free(entry.key);
        try self.entries.put(self.gpa, entry.key, entry);
        return entry;
    }

    fn drop(self: *Locks, entry: *Entry) void {
        self.table.lockUncancelable(self.io);
        defer self.table.unlock(self.io);
        entry.users -= 1;
        if (entry.users > 0) return;
        _ = self.entries.remove(entry.key);
        self.gpa.free(entry.key);
        self.gpa.destroy(entry);
    }
};

/// Shared by requests that read saved checkpoints, and held alone to delete one
pub const saved_lock = "@saved";

pub const Workspace = struct {
    filesystem: sys.Filesystem,
    name: []const u8,
    folder: linux.fd_t,
    views: linux.fd_t,
    checkpoints: linux.fd_t,
    log: linux.fd_t,
    conflicts: linux.fd_t,
    build: []const [:0]const u8,
    merge: []const steps.Rule,

    /// Writable views are staged under a private name until finishView. The
    /// XFS walk can omit build directories before copying a single file in them.
    pub fn snapshot(self: Workspace, source: linux.fd_t, parent: linux.fd_t, name: [:0]const u8, purpose: enum { checkpoint, view, temporary }) Error!void {
        switch (self.filesystem) {
            .btrfs => try btrfs.snapshotAt(source, parent, name, if (purpose == .view) .writable else .read_only),
            .xfs => try xfs.snapshotAt(source, parent, name, if (purpose == .view) &.{} else self.build, if (purpose == .checkpoint) .retained else .temporary),
        }
    }

    pub fn dropTemporary(self: Workspace, history: linux.fd_t, name: [:0]const u8) Error!void {
        switch (self.filesystem) {
            .btrfs => try btrfs.deleteSubvolumeAt(history, name),
            .xfs => try sys.deleteFolder(history, name),
        }
    }

    pub fn close(self: Workspace) void {
        sys.close(self.folder);
        sys.close(self.views);
        sys.close(self.checkpoints);
        sys.close(self.log);
        sys.close(self.conflicts);
    }
};

pub const Store = struct {
    io: std.Io,
    root: []const u8,
    filesystem: sys.Filesystem,
    lock_file: linux.fd_t,
    workspaces: linux.fd_t,
    locks: Locks,
    freezer: freezer.Freezer,
    syncing: std.Io.Mutex = .init,
    borrowing: std.Io.Mutex = .init,
    /// Makes the names of temporary snapshots unique
    temporaries: std.atomic.Value(u64) = .init(0),

    /// Open the store in the folder `root`, check its filesystem and clean up
    /// after a crash. The folder stays locked while the process runs.
    pub fn open(io: std.Io, gpa: Allocator, arena: Allocator, root: [:0]const u8) Error!Store {
        const fd = try sys.openDir(root);
        defer sys.close(fd);
        const filesystem = try sys.filesystem(fd);
        if (filesystem == .xfs) try xfs.requireReflink(fd);
        const lock: linux.fd_t = @intCast(try sys.check(linux.openat(fd, "lock", .{
            .ACCMODE = .RDWR,
            .NOFOLLOW = true,
            .CREAT = true,
            .CLOEXEC = true,
        }, 0o600)));
        errdefer sys.close(lock);
        const exclusive_nonblocking = 2 | 4;
        if (linux.errno(linux.flock(lock, exclusive_nonblocking)) == .AGAIN) return error.Busy;
        sys.makeDir(fd, "workspaces") catch |err| if (err != error.AlreadyExists) return err;
        var store: Store = .{
            .io = io,
            .root = root,
            .filesystem = filesystem,
            .lock_file = lock,
            .workspaces = try sys.openDirAt(fd, "workspaces"),
            .locks = .{ .io = io, .gpa = gpa },
            .freezer = .{ .io = io, .gpa = gpa },
        };
        if (filesystem == .xfs) store.holdReserve();
        try store.recover(arena);
        return store;
    }

    fn holdReserve(self: *Store) void {
        // A pre-existing full store may not have the reserve yet. Still open
        // it, so reads and recovery remain available.
        xfs.reserve(self.lock_file, .hold) catch |err| std.log.warn("XFS deletion reserve unavailable: {t}", .{err});
    }

    /// Remove the checkpoint's name atomically before deleting its contents.
    /// Even a crash partway through cannot expose a partial tree.
    fn removeCheckpoint(self: *Store, arena: Allocator, history: linux.fd_t, name: [:0]const u8) Error!void {
        if (self.filesystem == .btrfs) return btrfs.deleteSubvolumeAt(history, name);
        const retired = try std.fmt.allocPrintSentinel(arena, ".old-{s}", .{name}, 0);
        var borrowed = false;
        defer if (borrowed) {
            self.holdReserve();
            self.borrowing.unlock(self.io);
        };
        sys.rename(history, name, retired) catch |err| {
            if (err != error.NoSpace) return err;
            self.borrowing.lockUncancelable(self.io);
            borrowed = true;
            try xfs.reserve(self.lock_file, .release);
            try sys.rename(history, name, retired);
        };
        try self.sync(history);
        sys.deleteFolder(history, retired) catch |err| logLeftover(retired, err);
    }

    // --- requests ---

    pub const CreateOptions = struct {
        build: []const []const u8 = &.{},
        uid: linux.uid_t = 0,
        gid: linux.gid_t = 0,
    };

    /// Create a workspace with an empty main view that belongs to `uid` and `gid`.
    pub fn create(self: *Store, arena: Allocator, name: []const u8, options: CreateOptions) Error!Created {
        try checkName(name);
        try checkBuildPaths(options.build);
        var held = try self.locks.acquire(arena, name, "", null);
        defer held.release();

        const final = try arena.dupeSentinel(u8, name, 0);
        if (sys.stat(self.workspaces, final)) |_| return error.AlreadyExists else |err| {
            if (err != error.NotFound) return err;
        }
        const temporary = try std.fmt.allocPrintSentinel(arena, ".new-{s}", .{name}, 0);
        // Left when an earlier attempt failed and could not be undone
        self.deleteWorkspace(arena, temporary) catch |err| if (err != error.NotFound) return err;
        try sys.makeDir(self.workspaces, temporary);
        errdefer self.deleteWorkspace(arena, temporary) catch |err| logLeftover(temporary, err);

        const folder = try sys.openDirAt(self.workspaces, temporary);
        defer sys.close(folder);
        try writeFile(folder, policy_name, try toJson(arena, .{ .build = options.build }));
        for ([_][:0]const u8{ "views", "checkpoints", "log", "conflicts" }) |part| try sys.makeDir(folder, part);
        const checkpoints = try sys.openDirAt(folder, "checkpoints");
        defer sys.close(checkpoints);
        try sys.makeDir(checkpoints, main_view);
        const logs = try sys.openDirAt(folder, "log");
        defer sys.close(logs);
        try sys.makeDir(logs, main_view);
        const views = try sys.openDirAt(folder, "views");
        defer sys.close(views);
        try createOwned(folder, "packages", options.uid, options.gid);
        try createOwned(views, main_view, options.uid, options.gid);

        const view = try sys.openDirAt(views, main_view);
        defer sys.close(view);
        try sys.setAttribute(view, view_attribute, try toJson(arena, ViewFacts{ .starts_after = 0 }));
        for (options.build) |path| try ensureBuildFolder(view, try arena.dupeSentinel(u8, path, 0));
        _ = try sys.check(linux.syncfs(folder));
        try sys.rename(self.workspaces, temporary, final);
        try self.sync(self.workspaces);
        return .{
            .path = try self.viewPath(arena, name, main_view),
            .packages = try std.fmt.allocPrint(arena, "{s}/workspaces/{s}/packages", .{ self.root, name }),
        };
    }

    /// Read the rules for merging files, or replace them all.
    pub fn rules(self: *Store, arena: Allocator, workspace: []const u8, new: ?[]const steps.Rule) Error![]const steps.Rule {
        if (new) |list| try steps.checkRules(list);
        var held = try self.locks.acquire(arena, workspace, "", null);
        defer held.release();
        const ws = try self.openWorkspace(arena, workspace);
        defer ws.close();
        const list = new orelse return ws.merge;
        errdefer sys.deleteFile(ws.folder, new_policy_name) catch {};
        try writeFile(ws.folder, new_policy_name, try toJson(arena, Policy{ .build = ws.build, .merge = list }));
        _ = try sys.check(linux.syncfs(ws.folder));
        try sys.replace(ws.folder, new_policy_name, ws.folder, policy_name);
        try self.sync(ws.folder);
        return list;
    }

    pub fn listWorkspaces(self: *Store, arena: Allocator) Error![]const []const u8 {
        return listNames(arena, self.workspaces);
    }

    pub fn listViews(self: *Store, arena: Allocator, workspace: []const u8) Error![]View {
        const ws = try self.openWorkspace(arena, workspace);
        defer ws.close();
        var found: std.ArrayList(View) = .empty;
        for (try listNames(arena, ws.views)) |name| {
            // A view discarded since the listing is no error
            const view = sys.openDirAt(ws.views, name) catch |err| if (err == error.NotFound) continue else return err;
            defer sys.close(view);
            const history = try sys.openDirAt(ws.checkpoints, name);
            defer sys.close(history);
            const facts = readFacts(ViewFacts, arena, view, view_attribute) catch |err|
                if (try isGone(ws.views, name)) continue else return err;
            try found.append(arena, .{
                .view = name,
                .base = facts.base,
                .conflicts = try conflicts.count(arena, ws, name, facts.start),
                .path = try self.viewPath(arena, workspace, name),
                .sandboxes = try freezer.readSandboxes(arena, history),
            });
        }
        return found.items;
    }

    /// The checkpoints of one view, oldest first. They stay after the view is discarded.
    pub fn listCheckpoints(self: *Store, arena: Allocator, workspace: []const u8, view: []const u8) Error![]Checkpoint {
        try checkName(view);
        const ws = try self.openWorkspace(arena, workspace);
        defer ws.close();
        const history = try orUnknown(sys.openDirAt(ws.checkpoints, try arena.dupeSentinel(u8, view, 0)), error.UnknownView);
        defer sys.close(history);
        var found: std.ArrayList(Checkpoint) = .empty;
        for (try listNumbers(arena, &.{history})) |number| {
            const facts = try readCheckpoint(arena, history, number) orelse continue;
            try found.append(arena, .{
                .checkpoint = try std.fmt.allocPrint(arena, "{s}@{d}", .{ view, number }),
                .created_ms = facts.created_ms,
                .op = facts.op,
                .by = facts.by,
                .note = facts.note,
            });
        }
        return found.items;
    }

    /// What the checkpoints of a view changed, oldest first, or only the `last` ones.
    pub fn readLog(self: *Store, arena: Allocator, workspace: []const u8, view: []const u8, last: ?u32) Error![]Logged {
        try checkName(view);
        const ws = try self.openWorkspace(arena, workspace);
        defer ws.close();
        const history: History = try .open(ws, try arena.dupeSentinel(u8, view, 0));
        defer history.close();
        const recent = if (last) |most| try history.recentNumbers(arena, .{ .last = most }) else null;
        var numbers = recent orelse try listNumbers(arena, &.{ history.checkpoints, history.log });
        if (last) |most| numbers = numbers[numbers.len -| most..];
        var found: std.ArrayList(Logged) = .empty;
        for (numbers) |number| {
            const facts = try readCheckpoint(arena, history.checkpoints, number);
            const entry = self.readEntry(arena, ws, history, number, .header) catch |err| entry: {
                logMissingList(ws, history, number, err);
                break :entry null;
            };
            const header = if (entry) |known| known.header else if (facts) |known| known.header() else continue;
            try found.append(arena, .{
                .checkpoint = try history.id(number).print(arena),
                .from = header.from,
                .created_ms = header.created_ms,
                .op = header.op,
                .by = header.by,
                .note = header.note,
                .with = header.with,
                .forgotten = facts == null,
                .files = header.files,
            });
        }
        return found.items;
    }

    /// Save the state of a view.
    pub fn checkpoint(self: *Store, arena: Allocator, workspace: []const u8, view: []const u8, about: About) Error!Taken {
        try checkName(view);
        const ws = try self.openWorkspace(arena, workspace);
        defer ws.close();
        var held = try self.locks.acquire(arena, workspace, view, null);
        defer held.release();
        return self.capture(arena, ws, try arena.dupeSentinel(u8, view, 0), about, null);
    }

    /// Open a new view that starts from the current state of another one, build output
    /// included. The checkpoint this takes is the common state a later merge compares with.
    pub fn branch(self: *Store, arena: Allocator, workspace: []const u8, from: []const u8, new: []const u8, by: []const u8) Error!Opened {
        try checkName(from);
        try checkName(new);
        const ws = try self.openWorkspace(arena, workspace);
        defer ws.close();
        var held = try self.locks.acquire(arena, workspace, from, new);
        defer held.release();
        const child = try arena.dupeSentinel(u8, new, 0);
        try requireFree(arena, ws, child);
        const note = try std.fmt.allocPrint(arena, "branch {s}", .{new});
        const about: About = .{ .op = .branch, .by = by, .note = note };
        const taken = try self.capture(arena, ws, try arena.dupeSentinel(u8, from, 0), about, child);
        return .{
            .path = try self.viewPath(arena, workspace, new),
            .base = taken.checkpoint,
            .paused_us = taken.paused_us,
        };
    }

    /// Open a new view with the state of a checkpoint and empty build folders.
    pub fn restore(self: *Store, arena: Allocator, workspace: []const u8, id: []const u8, new: []const u8) Error!Opened {
        try checkName(new);
        const source_id = try CheckpointId.parse(arena, id);
        const ws = try self.openWorkspace(arena, workspace);
        defer ws.close();
        // Lock the checkpoint's view as well, so `forget` cannot delete the source meanwhile
        var held = try self.locks.acquire(arena, workspace, source_id.view, new);
        defer held.release();
        const child = try arena.dupeSentinel(u8, new, 0);
        try requireFree(arena, ws, child);

        const history = try orUnknown(sys.openDirAt(ws.checkpoints, source_id.view), error.UnknownCheckpoint);
        defer sys.close(history);
        const source = try orUnknown(sys.openDirAt(history, try numberName(arena, source_id.number)), error.UnknownCheckpoint);
        defer sys.close(source);
        const temporary = try std.fmt.allocPrintSentinel(arena, ".new-{s}", .{child}, 0);
        try ws.snapshot(source, ws.views, temporary, .view);
        errdefer deleteTreeAt(arena, ws.views, temporary) catch |err| logLeftover(temporary, err);
        const base = try source_id.print(arena);
        try self.finishView(arena, ws, temporary, child, base);
        return .{ .path = try self.viewPath(arena, workspace, new), .base = base };
    }

    /// Delete a view. Takes a last checkpoint first, so its files stay recoverable. With
    /// `force` it also deletes a view that no checkpoint can hold completely.
    pub fn discard(self: *Store, arena: Allocator, workspace: []const u8, view: []const u8, by: []const u8, force: bool) Error!Discarded {
        try checkName(view);
        const ws = try self.openWorkspace(arena, workspace);
        defer ws.close();
        var held = try self.locks.acquire(arena, workspace, view, null);
        defer held.release();
        const name = try arena.dupeSentinel(u8, view, 0);
        const live: Live = try .open(ws, name);
        defer live.close();
        const history = live.history.checkpoints;
        // Writing the list back drops the sandboxes that are gone
        try freezer.writeSandboxes(arena, history, try freezer.readSandboxes(arena, history));
        if ((try freezer.readSandboxes(arena, history)).len > 0) return error.SandboxAttached;

        const about: About = .{ .op = .discard, .by = by, .note = "discard" };
        const last: ?[]const u8 = if (self.capture(arena, ws, name, about, null)) |taken|
            taken.checkpoint
        else |err| if (force and err == error.NestedSubvolume)
            null
        else if (force and err == error.HalfWritten)
            try self.stateBeforeWriting(arena, ws, live.history)
        else
            return err;
        // Without the view, nothing keeps the checkpoint that its first list is made from
        try self.fillLog(arena, ws, name, .all);
        // The number keeps it apart from an earlier one that could not be deleted
        const unique = last orelse try (CheckpointId{ .view = name, .number = try nextNumber(arena, history) }).print(arena);
        const temporary = try std.fmt.allocPrintSentinel(arena, ".old-{s}", .{unique}, 0);
        try sys.rename(ws.views, name, temporary);
        try self.sync(ws.views);
        // The view is gone from here on. What fails now is cleaned up at the next start.
        deleteTreeAt(arena, ws.views, temporary) catch |err| logLeftover(temporary, err);
        conflicts.clear(ws, name) catch |err| logLeftover(name, err);
        // Those of a view that was half written still stand still
        self.freezer.recover(arena, history) catch |err|
            std.log.err("the sandboxes of {s}/{s} may still be paused: {t}", .{ ws.name, name, err });
        return .{ .checkpoint = last };
    }

    /// Name the subvolumes in a view that keep it from being saved, for the error message.
    pub fn strayFolders(self: *Store, arena: Allocator, workspace: []const u8, view: []const u8) Error![]const []const u8 {
        const ws = try self.openWorkspace(arena, workspace);
        defer ws.close();
        const live = try sys.openDirAt(ws.views, try arena.dupeSentinel(u8, view, 0));
        defer sys.close(live);
        const inside = try std.fmt.allocPrint(arena, "{s}/", .{try sys.pathOf(arena, live)});
        var found: std.ArrayList([]const u8) = .empty;
        var children: btrfs.Children = .{ .subvolume = live };
        while (try children.next()) |tree| {
            if (found.items.len == 10) break;
            const fd = try btrfs.openTree(ws.views, tree);
            defer sys.close(fd);
            const path = try sys.pathOf(arena, fd);
            if (!std.mem.startsWith(u8, path, inside)) continue;
            const relative = path[inside.len..];
            for (ws.build) |build| {
                if (std.mem.eql(u8, build, relative)) break;
            } else try found.append(arena, relative);
        }
        return found.items;
    }

    /// Delete a checkpoint for good, unless `isNeeded`.
    pub fn forget(self: *Store, arena: Allocator, workspace: []const u8, id: []const u8) Error!void {
        const parsed = try CheckpointId.parse(arena, id);
        const ws = try self.openWorkspace(arena, workspace);
        defer ws.close();
        var held = try self.locks.acquire(arena, workspace, parsed.view, null);
        defer held.release();
        const history = try orUnknown(sys.openDirAt(ws.checkpoints, parsed.view), error.UnknownCheckpoint);
        defer sys.close(history);
        const saved = try listNumbers(arena, &.{history});
        if (std.mem.findScalar(u64, saved, parsed.number) == null) return error.UnknownCheckpoint;
        // Its own list and the next one can only be made while it exists
        try self.keepListsAt(arena, ws, parsed);
        // Wait for the requests that read it. A rebase can also make it the base of a view.
        var alone = try self.locks.acquire(arena, workspace, saved_lock, null);
        defer alone.release();
        if (try self.isNeeded(arena, ws, parsed, saved.len == 1)) return error.CheckpointInUse;
        self.removeCheckpoint(arena, history, try numberName(arena, parsed.number)) catch |err|
            return if (err == error.NotFound) error.UnknownCheckpoint else err;
        try self.sync(history);
    }

    /// Tell the store that the processes in `cgroup` work in a view, so checkpoints pause them.
    pub fn attach(self: *Store, arena: Allocator, workspace: []const u8, view: []const u8, cgroup: []const u8) Error!void {
        const path = try arena.dupeSentinel(u8, std.mem.trimEnd(u8, cgroup, "/"), 0);
        try freezer.checkCgroup(arena, path);
        try self.changeSandboxes(arena, workspace, view, path, .add);
    }

    pub fn detach(self: *Store, arena: Allocator, workspace: []const u8, view: []const u8, cgroup: []const u8) Error!void {
        const path = try arena.dupeSentinel(u8, std.mem.trimEnd(u8, cgroup, "/"), 0);
        try self.changeSandboxes(arena, workspace, view, path, .remove);
    }

    /// List the changes of the checkpoints of a view that have no list yet.
    pub fn catchUp(self: *Store, arena: Allocator, workspace: []const u8, view: []const u8) Error!void {
        const ws = try self.openWorkspace(arena, workspace);
        defer ws.close();
        try self.fillLog(arena, ws, try arena.dupeSentinel(u8, view, 0), .newest);
    }

    // --- shared steps ---

    /// Whether a view goes back to a checkpoint: the view started from it, or from a
    /// checkpoint of a view that did. A merge needs it to compare with. After a rebase, and in
    /// a view without a parent, the next list of changes needs an earlier checkpoint of the
    /// same view, so those keep one.
    fn isNeeded(self: *Store, arena: Allocator, ws: Workspace, id: CheckpointId, is_last: bool) Error!bool {
        for (try listNames(arena, ws.views)) |name| {
            const live = Live.open(ws, name) catch |err| if (err == error.UnknownView) continue else return err;
            defer live.close();
            const facts = live.facts(arena) catch |err| if (try isGone(ws.views, name)) continue else return err;
            if (std.mem.eql(u8, name, id.view)) {
                if (facts.start == id.number or (facts.base == null and is_last)) return true;
            }
            var next = facts.base;
            while (next) |text| {
                const base: CheckpointId = try .parse(arena, text);
                if (base.eql(id)) return true;
                const history: History = History.open(ws, base.view) catch break;
                defer history.close();
                const entry = try self.readEntry(arena, ws, history, base.number, .header) orelse break;
                next = entry.header.base;
            }
        }
        return false;
    }

    /// Name of the view that a view was made from, or was rebased on.
    pub fn parentOf(_: *const Store, arena: Allocator, ws: Workspace, view: [:0]const u8) Error![:0]const u8 {
        const live: Live = try .open(ws, view);
        defer live.close();
        const base = (try live.facts(arena)).base orelse return error.NoParent;
        return (try CheckpointId.parse(arena, base)).view;
    }

    /// Make the missing lists of a view: all of them, or the newest ones up to the first
    /// checkpoint that has one. The newest itself can have one that a rebase wrote.
    fn fillLog(self: *Store, arena: Allocator, ws: Workspace, view: [:0]const u8, which: enum { newest, all }) Error!void {
        const history: History = try .open(ws, view);
        defer history.close();
        const recent = if (which == .newest) try history.recentNumbers(arena, .missing) else null;
        const numbers = recent orelse try listNumbers(arena, &.{history.checkpoints});
        var first = numbers.len;
        while (first > 0 and (which == .all or first == numbers.len or !try log.exists(history.log, numbers[first - 1]))) first -= 1;
        for (numbers[first..]) |number| {
            _ = self.readEntry(arena, ws, history, number, .header) catch |err| logMissingList(ws, history, number, err);
        }
    }

    /// The log entry of a checkpoint. Makes it when there is none, or only the part that a
    /// power loss left. Null when the checkpoint is gone too.
    pub fn readEntry(self: *Store, arena: Allocator, ws: Workspace, history: History, number: u64, part: log.Part) Error!?log.Entry {
        // Not the lock of the view, which goes on while a long list takes seconds
        var held = try self.locks.acquire(arena, ws.name, try std.fmt.allocPrint(arena, "{s}/log", .{history.view}), null);
        defer held.release();
        if (try log.read(arena, history.log, .step, number, part)) |entry| return entry;

        var scratch: std.heap.ArenaAllocator = .init(self.locks.gpa);
        defer scratch.deinit();
        if (!try makeEntry(scratch.allocator(), ws, history, number, null)) return null;
        return log.read(arena, history.log, .step, number, part);
    }

    /// Write the log entry of a checkpoint whose changes are known already.
    pub fn writeEntry(self: *Store, arena: Allocator, ws: Workspace, history: History, number: u64, known: []const changes.Change) Error!void {
        var held = try self.locks.acquire(arena, ws.name, try std.fmt.allocPrint(arena, "{s}/log", .{history.view}), null);
        defer held.release();
        _ = try makeEntry(arena, ws, history, number, known);
    }

    /// Without the changes, look for them. Returns whether the checkpoint exists.
    fn makeEntry(arena: Allocator, ws: Workspace, history: History, number: u64, known: ?[]const changes.Change) Error!bool {
        const facts = try readCheckpoint(arena, history.checkpoints, number) orelse return false;
        const new = try sys.openDirAt(history.checkpoints, try numberName(arena, number));
        defer sys.close(new);
        var entry: log.Entry = .{ .header = facts.header(), .changes = &.{} };
        const view_facts = try readFacts(ViewFacts, arena, new, view_attribute);
        entry.header.base, entry.header.start = .{ view_facts.base, view_facts.start };
        if (try stateBefore(arena, history, number, new)) |before| {
            entry.changes = known orelse found: {
                const old = try openCheckpoint(arena, ws, before);
                defer sys.close(old);
                const delta: changes.Delta = try .compare(arena, old, new);
                break :found try delta.list();
            };
            entry.header.from = try before.print(arena);
            entry.header.files = log.count(entry.changes);
        }
        try log.write(arena, history.log, .step, number, entry);
        // The parent's checkpoint can be deleted once this view is gone
        if (entry.header.base != null and std.mem.eql(u8, entry.header.base.?, entry.header.from.?)) try log.keep(history.log, .step, number);
        return true;
    }

    /// Put the lists on disk that need a checkpoint: its own and that of the next one.
    fn keepListsAt(self: *Store, arena: Allocator, ws: Workspace, checkpoint_id: CheckpointId) Error!void {
        const history: History = try .open(ws, checkpoint_id.view);
        defer history.close();
        self.keepList(arena, ws, history, checkpoint_id.number);
        for (try listNumbers(arena, &.{history.checkpoints})) |number| {
            if (number > checkpoint_id.number) return self.keepList(arena, ws, history, number);
        }
    }

    /// A list that cannot be made is given up, because on a full disk deleting is what helps.
    fn keepList(self: *Store, arena: Allocator, ws: Workspace, history: History, number: u64) void {
        const entry = self.readEntry(arena, ws, history, number, .all) catch |err| return logMissingList(ws, history, number, err);
        if (entry != null) log.keep(history.log, .step, number) catch |err| logMissingList(ws, history, number, err);
    }

    fn changeSandboxes(
        self: *Store,
        arena: Allocator,
        workspace: []const u8,
        view: []const u8,
        cgroup: [:0]const u8,
        change: enum { add, remove },
    ) Error!void {
        try checkName(view);
        const ws = try self.openWorkspace(arena, workspace);
        defer ws.close();
        var held = try self.locks.acquire(arena, workspace, view, null);
        defer held.release();
        const live: Live = try .open(ws, try arena.dupeSentinel(u8, view, 0));
        defer live.close();
        // Nobody else may see a view that is half written
        if (change == .add) try self.mend(arena, ws, live);
        const history = live.history.checkpoints;
        var kept: std.ArrayList([:0]const u8) = .empty;
        for (try freezer.readSandboxes(arena, history)) |other| {
            if (!std.mem.eql(u8, other, cgroup)) try kept.append(arena, other);
        }
        if (change == .add) try kept.append(arena, cgroup);
        try freezer.writeSandboxes(arena, history, kept.items);
    }

    pub fn openWorkspace(self: *const Store, arena: Allocator, name: []const u8) Error!Workspace {
        try checkName(name);
        const folder = try orUnknown(sys.openDirAt(self.workspaces, try arena.dupeSentinel(u8, name, 0)), error.UnknownWorkspace);
        errdefer sys.close(folder);
        const text = try readFile(arena, folder, policy_name);
        const policy = std.json.parseFromSliceLeaky(Policy, arena, text, .{}) catch return error.CorruptMetadata;
        const views = try sys.openDirAt(folder, "views");
        errdefer sys.close(views);
        const checkpoints = try sys.openDirAt(folder, "checkpoints");
        errdefer sys.close(checkpoints);
        // An older workspace lacks the folders for what came later
        const logs = try openOrMake(folder, "log");
        errdefer sys.close(logs);
        return .{
            .filesystem = self.filesystem,
            .name = name,
            .folder = folder,
            .views = views,
            .checkpoints = checkpoints,
            .log = logs,
            .conflicts = try openOrMake(folder, "conflicts"),
            .build = policy.build,
            .merge = policy.merge,
        };
    }

    fn viewPath(self: *const Store, arena: Allocator, workspace: []const u8, view: []const u8) Error![]const u8 {
        return std.fmt.allocPrint(arena, "{s}/workspaces/{s}/views/{s}", .{ self.root, workspace, view });
    }

    /// Checkpoint a view and, when `child` is given, open it as a new view with the same
    /// state. The caller holds the locks of both views.
    fn capture(
        self: *Store,
        arena: Allocator,
        ws: Workspace,
        view: [:0]const u8,
        about: About,
        child: ?[:0]const u8,
    ) Error!Taken {
        const live: Live = try .open(ws, view);
        defer live.close();
        try self.mend(arena, ws, live);
        var job = try self.prepare(arena, ws, live, about, child);
        var pause = try self.freezer.begin(arena, live.history.checkpoints);
        const result = job.takeSnapshots();
        const paused = pause.end();
        errdefer job.undo();
        try result;

        try job.finishCheckpoint();
        const name = try job.id.print(arena);
        if (child) |new| try self.finishView(arena, ws, job.child.?, new, name);
        return .{ .checkpoint = name, .paused_us = paused / std.time.ns_per_us };
    }

    /// Finish or undo what an earlier request could not, because the disk was full. Comes
    /// before everything that reads or saves the state of a view.
    pub fn mend(self: *Store, arena: Allocator, ws: Workspace, live: Live) Error!void {
        if (try live.history.wayBack() == null) return;
        self.thawView(arena, ws, live.history.view) catch |err| {
            std.log.err("{s}/{s} is still half written: {t}", .{ ws.name, live.history.view, err });
            return error.HalfWritten;
        };
        try finishHistory(arena, ws, live.history);
    }

    /// The checkpoint of a half written view from before.
    fn stateBeforeWriting(_: *Store, arena: Allocator, ws: Workspace, history: History) Error![]const u8 {
        const number = try history.wayBack() orelse return error.CorruptMetadata;
        try finishSnapshot(arena, ws, history.checkpoints, number);
        return history.id(number).print(arena);
    }

    /// What a checkpoint needs before the snapshot, while the sandboxes still run.
    pub fn prepare(self: *Store, arena: Allocator, ws: Workspace, live: Live, about: About, child: ?[:0]const u8) Error!Capture {
        try checkTexts(about.note, about.by);
        // The owner of a subvolume can make it read-only
        if (self.filesystem == .btrfs and try btrfs.getAccess(live.folder) == .read_only) try btrfs.setAccessOf(live.folder, .writable);
        for (ws.build) |path| try ensureBuildFolder(live.folder, path);
        const id = live.history.id(try nextNumber(arena, live.history.checkpoints));
        // The snapshot copies the attribute
        try sys.setAttribute(live.folder, checkpoint_attribute, try toJson(arena, CheckpointFacts{
            .created_ms = sys.wallClock(),
            .note = about.note,
            .op = about.op,
            .by = about.by,
            .with = about.with,
        }));
        return .{
            .store = self,
            .arena = arena,
            .ws = ws,
            .live = live.folder,
            .history = live.history.checkpoints,
            .id = id,
            .number = try numberName(arena, id.number),
            .temporary = try temporaryName(arena, id.number),
            .child = if (child) |name| try std.fmt.allocPrintSentinel(arena, ".new-{s}", .{name}, 0) else null,
            .is_hidden = child != null,
        };
    }

    /// Give a new view its facts and build folders, then its real name.
    fn finishView(
        self: *Store,
        arena: Allocator,
        ws: Workspace,
        temporary: [:0]const u8,
        name: [:0]const u8,
        base: []const u8,
    ) Error!void {
        const view = try sys.openDirAt(ws.views, temporary);
        defer sys.close(view);
        for (ws.build) |path| try ensureBuildFolder(view, path);
        try repository.dropLocks(arena, view);
        // On a full disk, the log can only be read when its folder exists
        for ([_]linux.fd_t{ ws.checkpoints, ws.log }) |folder| sys.close(try openOrMake(folder, name));
        const history: History = try .open(ws, name);
        defer history.close();
        // An earlier view of this name can have left its checkpoints, and a way back to one
        if (try history.wayBack() != null) try history.setWayBack(arena, null);
        const facts: ViewFacts = .{ .base = base, .starts_after = try lastNumber(history.checkpoints) };
        try sys.setAttribute(view, view_attribute, try toJson(arena, facts));
        if (self.filesystem == .xfs) _ = try sys.check(linux.syncfs(view));
        try sys.rename(ws.views, temporary, name);
        try self.sync(ws.views);
    }

    /// Wait until the names in a folder are on disk. One request at a time, because of the
    /// kernel fault noted at `syncDir`. Those that waited find most of the work done.
    /// START_SYNC with WAIT_SYNC is no way out: when it comes at the end of another commit,
    /// it can wait for the next regular one, 30 s later.
    pub fn sync(self: *Store, folder: linux.fd_t) Error!void {
        self.syncing.lockUncancelable(self.io);
        defer self.syncing.unlock(self.io);
        try sys.syncDir(folder);
    }

    /// Finish or undo what a crash interrupted. Runs before the first request.
    /// A workspace with a fault is logged and does not keep the others from being served.
    fn recover(self: *Store, arena: Allocator) Error!void {
        const entries = try sys.list(arena, self.workspaces);
        // Nothing else may come before the thaw: its sandboxes stand still until then
        for ([_]enum { thaw, clean }{ .thaw, .clean }) |phase| {
            for (entries) |entry| {
                // Release checkpoint listings before opening the next workspace.
                var scratch: std.heap.ArenaAllocator = .init(self.locks.gpa);
                defer scratch.deinit();
                (switch (phase) {
                    .thaw => self.thawWorkspace(scratch.allocator(), entry.name),
                    .clean => self.cleanWorkspace(scratch.allocator(), entry.name),
                }) catch |err| std.log.err("workspace {s}: cannot {t}: {t}", .{ entry.name, phase, err });
            }
        }
    }

    fn thawWorkspace(self: *Store, arena: Allocator, name: [:0]const u8) Error!void {
        if (name[0] == '.') return;
        const ws = try self.openWorkspace(arena, name);
        defer ws.close();
        for (try sys.list(arena, ws.checkpoints)) |view| self.thawView(arena, ws, view.name) catch |err|
            std.log.err("the sandboxes of {s}/{s} may still be paused: {t}", .{ name, view.name, err });
    }

    fn thawView(self: *Store, arena: Allocator, ws: Workspace, view: [:0]const u8) Error!void {
        // Between two states, no program may read the files or go on writing
        try editing.recover(self, arena, ws, view);
        const history = try sys.openDirAt(ws.checkpoints, view);
        defer sys.close(history);
        try self.freezer.recover(arena, history);
    }

    fn cleanWorkspace(self: *const Store, arena: Allocator, name: [:0]const u8) Error!void {
        if (name[0] == '.') return self.deleteWorkspace(arena, name);
        const ws = try self.openWorkspace(arena, name);
        defer ws.close();
        try deleteUnfinished(arena, ws.views);
        sys.deleteFolder(ws.folder, "steps") catch |err| if (err != error.NotFound) return err;
        sys.deleteFile(ws.folder, new_policy_name) catch |err| if (err != error.NotFound) return err;
        for (try sys.list(arena, ws.checkpoints)) |view| cleanHistory(arena, ws, view.name) catch |err|
            std.log.err("cannot clean up the checkpoints of {s}/{s}: {t}", .{ name, view.name, err });
        for (try listNames(arena, ws.conflicts)) |view| {
            const live = sys.openDirAt(ws.views, view) catch |err| {
                if (err != error.NotFound) return err;
                try conflicts.clear(ws, view);
                continue;
            };
            defer sys.close(live);
            const facts = try readFacts(ViewFacts, arena, live, view_attribute);
            if (try conflicts.count(arena, ws, view, facts.start) == 0) try conflicts.clear(ws, view);
        }
    }

    fn cleanHistory(arena: Allocator, ws: Workspace, view: [:0]const u8) Error!void {
        const history: History = try .open(ws, view);
        defer history.close();
        try finishHistory(arena, ws, history);
        try deleteUnfinished(arena, history.checkpoints);
    }

    /// Finish the checkpoints of a request that cannot fail any more.
    pub fn finishHistory(arena: Allocator, ws: Workspace, history: History) Error!void {
        for (try sys.list(arena, history.checkpoints)) |entry| {
            const number = std.mem.cutPrefix(u8, entry.name, ".new-") orelse continue;
            try finishSnapshot(arena, ws, history.checkpoints, std.fmt.parseInt(u64, number, 10) catch continue);
        }
        const number = try history.wayBack() orelse return;
        // Without the second checkpoint, the view is still half written
        sys.close(try openSnapshot(arena, history.checkpoints, number + 1) orelse return);
        try history.setWayBack(arena, null);
    }

    /// Delete the ordinary build folders from a snapshot and give it its number as name.
    /// Needs no wait for the disk, because the next start finishes it as well.
    fn finishSnapshot(arena: Allocator, ws: Workspace, history: linux.fd_t, number: u64) Error!void {
        const temporary = try temporaryName(arena, number);
        const fd = sys.openDirAt(history, temporary) catch |err| return if (err == error.NotFound) {} else err;
        defer sys.close(fd);
        if (ws.filesystem == .btrfs) {
            for (ws.build) |path| {
                if (try buildFolderKind(fd, path) != .ordinary) continue;
                try btrfs.setAccessOf(fd, .writable);
                const holder = (try openHolder(fd, path)).?;
                defer sys.close(holder);
                try sys.deleteFolder(holder, nameOf(path));
            }
            try btrfs.setAccessOf(fd, .read_only);
        }
        try sys.rename(history, temporary, try numberName(arena, number));
    }

    fn deleteUnfinished(arena: Allocator, folder: linux.fd_t) Error!void {
        for (try sys.list(arena, folder)) |entry| {
            if (entry.name[0] != '.') continue;
            deleteTreeAt(arena, folder, entry.name) catch |err| logLeftover(entry.name, err);
        }
    }

    /// Remove a workspace that was never finished.
    fn deleteWorkspace(self: *const Store, arena: Allocator, name: [:0]const u8) Error!void {
        const folder = try sys.openDirAt(self.workspaces, name);
        defer sys.close(folder);
        deleteTreeAt(arena, folder, "packages") catch |err| if (err != error.NotFound) return err;
        if (sys.openDirAt(folder, "views")) |views| {
            defer sys.close(views);
            for (try sys.list(arena, views)) |view| try deleteTreeAt(arena, views, view.name);
        } else |err| if (err != error.NotFound) return err;
        try sys.deleteFolder(self.workspaces, name);
    }
};

pub fn deleteTreeAt(arena: Allocator, parent: linux.fd_t, name: [:0]const u8) Error!void {
    switch (try sys.filesystem(parent)) {
        .btrfs => try btrfs.deleteTreeAt(arena, parent, name),
        .xfs => if (std.mem.startsWith(u8, name, ".old-"))
            try xfs.deleteRetired(arena, parent, name)
        else
            try sys.deleteFolder(parent, name),
    }
}

/// The part of a checkpoint that runs while the sandboxes stand still, and what follows.
pub const Capture = struct {
    store: *Store,
    arena: Allocator,
    ws: Workspace,
    live: linux.fd_t,
    history: linux.fd_t,
    id: CheckpointId,
    number: [:0]const u8,
    temporary: [:0]const u8,
    child: ?[:0]const u8,
    /// The snapshot has a temporary name until `finishCheckpoint`. Either the request can
    /// still fail, or the snapshot holds ordinary build folders, which do not belong into it.
    is_hidden: bool,
    made_checkpoint: bool = false,
    made_child: bool = false,

    fn checkSubvolumes(self: *Capture) Error!void {
        var built: std.ArrayList(u64) = .empty;
        for (self.ws.build) |path| switch (try buildFolderKind(self.live, path)) {
            .subvolume => try built.append(self.arena, try buildFolderTree(self.live, path)),
            .ordinary => self.is_hidden = true,
            .none, .stub => {},
        };
        var children: btrfs.Children = .{ .subvolume = self.live };
        while (try children.next()) |child| {
            if (std.mem.findScalar(u64, built.items, child) == null) return error.NestedSubvolume;
        }
    }

    pub fn takeSnapshots(self: *Capture) Error!void {
        if (self.ws.filesystem == .btrfs) {
            try self.checkSubvolumes();
        } else if (self.child) |child| {
            // One walk of the live XFS view keeps hard links across source
            // and build folders. Derive the checkpoint after the writers thaw.
            try self.ws.snapshot(self.live, self.ws.views, child, .view);
            self.made_child = true;
            return;
        }
        try self.checkpointFrom(self.live);

        const child = self.child orelse return;
        {
            // From the checkpoint and not from the view. They would differ when a process
            // that nobody attached goes on writing, and the list of changes needs both equal.
            const saved = try sys.openDirAt(self.history, self.name());
            defer sys.close(saved);
            try self.ws.snapshot(saved, self.ws.views, child, .view);
        }
        self.made_child = true;
        const inside = try sys.openDirAt(self.ws.views, child);
        defer sys.close(inside);
        for (self.ws.build) |path| {
            if (try buildFolderKind(self.live, path) == .subvolume) try copyBuildFolder(self.live, inside, path);
        }
    }

    fn checkpointFrom(self: *Capture, source: linux.fd_t) Error!void {
        try self.ws.snapshot(source, self.history, self.name(), .checkpoint);
        self.made_checkpoint = true;
        // Only the directory fsync is serialized. Other views can clone in parallel.
        if (self.ws.filesystem == .xfs) try self.store.sync(self.history);
    }

    /// Name of the snapshot now
    pub fn name(self: *const Capture) [:0]const u8 {
        return if (self.is_hidden) self.temporary else self.number;
    }

    /// Give the checkpoint its real name. The sandboxes run again by now.
    pub fn finishCheckpoint(self: *Capture) Error!void {
        if (!self.is_hidden) return;
        if (!self.made_checkpoint) {
            std.debug.assert(self.ws.filesystem == .xfs and self.made_child);
            const inside = try sys.openDirAt(self.ws.views, self.child.?);
            defer sys.close(inside);
            try self.checkpointFrom(inside);
        }
        try Store.finishSnapshot(self.arena, self.ws, self.history, self.id.number);
        self.is_hidden = false;
    }

    pub fn undo(self: *Capture) void {
        if (self.made_child) deleteTreeAt(self.arena, self.ws.views, self.child.?) catch |err|
            logLeftover(self.child.?, err);
        // With its real name it stays, because another view can go back to it by now
        if (!self.made_checkpoint or !self.is_hidden) return;
        self.store.removeCheckpoint(self.arena, self.history, self.temporary) catch |err| logLeftover(self.temporary, err);
    }
};

/// Whether a name was deleted since it was listed.
pub fn isGone(folder: linux.fd_t, name: [:0]const u8) Error!bool {
    _ = sys.stat(folder, name) catch |err| return if (err == error.NotFound) true else err;
    return false;
}

fn logMissingList(ws: Workspace, history: History, number: u64, err: anyerror) void {
    std.log.err("cannot list the changes of {s}/{s}@{d}: {t}", .{ ws.name, history.view, number, err });
}

pub fn logLeftover(name: []const u8, err: anyerror) void {
    std.log.err("cannot delete {s}, the next start will: {t}", .{ name, err });
}

/// Check that a view name is unused, and clear what a failed attempt left under it.
fn requireFree(arena: Allocator, ws: Workspace, view: [:0]const u8) Error!void {
    if (sys.stat(ws.views, view)) |_| return error.AlreadyExists else |err| {
        if (err != error.NotFound) return err;
    }
    const temporary = try std.fmt.allocPrintSentinel(arena, ".new-{s}", .{view}, 0);
    deleteTreeAt(arena, ws.views, temporary) catch |err| if (err != error.NotFound) return err;
}

// --- checkpoints ---

/// Numbers are never used twice, also after `forget`.
fn nextNumber(arena: Allocator, history: linux.fd_t) Error!u64 {
    const number = try lastNumber(history) + 1;
    try sys.setAttribute(history, counter_attribute, try numberName(arena, number));
    return number;
}

pub fn lastNumber(history: linux.fd_t) Error!u64 {
    var buffer: [32]u8 = undefined;
    const text = try sys.getAttribute(history, counter_attribute, &buffer) orelse return 0;
    return std.fmt.parseInt(u64, text, 10) catch error.CorruptMetadata;
}

pub fn numberName(arena: Allocator, number: u64) Error![:0]const u8 {
    return std.fmt.allocPrintSentinel(arena, "{d}", .{number}, 0);
}

/// Name of a snapshot that still holds ordinary build folders
pub fn temporaryName(arena: Allocator, number: u64) Error![:0]const u8 {
    return std.fmt.allocPrintSentinel(arena, ".new-{d}", .{number}, 0);
}

/// The checkpoint numbers in one or more folders, in order.
pub fn listNumbers(arena: Allocator, folders: []const linux.fd_t) Error![]u64 {
    var numbers: std.ArrayList(u64) = .empty;
    for (folders) |folder| for (try listNames(arena, folder)) |name| {
        try numbers.append(arena, std.fmt.parseInt(u64, name, 10) catch return error.CorruptMetadata);
    };
    std.mem.sort(u64, numbers.items, {}, std.sort.asc(u64));
    var kept: usize = 0;
    for (numbers.items) |number| {
        if (kept > 0 and numbers.items[kept - 1] == number) continue;
        numbers.items[kept] = number;
        kept += 1;
    }
    return numbers.items[0..kept];
}

/// The facts of a checkpoint. Null when it does not exist.
fn readCheckpoint(arena: Allocator, history: linux.fd_t, number: u64) Error!?CheckpointFacts {
    const name = try numberName(arena, number);
    const fd = sys.openDirAt(history, name) catch |err| return if (err == error.NotFound) null else err;
    defer sys.close(fd);
    return readFacts(CheckpointFacts, arena, fd, checkpoint_attribute) catch |err|
        if (try isGone(history, name)) null else err;
}

/// The checkpoints of one view and their log. An older workspace has no folder for the log.
pub const History = struct {
    view: [:0]const u8,
    checkpoints: linux.fd_t,
    log: linux.fd_t,

    pub fn open(ws: Workspace, view: [:0]const u8) Error!History {
        const checkpoints = try orUnknown(sys.openDirAt(ws.checkpoints, view), error.UnknownView);
        errdefer sys.close(checkpoints);
        return .{ .view = view, .checkpoints = checkpoints, .log = try openOrMake(ws.log, view) };
    }

    pub fn close(self: History) void {
        sys.close(self.checkpoints);
        sys.close(self.log);
    }

    pub fn id(self: History, number: u64) CheckpointId {
        return .{ .view = self.view, .number = number };
    }

    /// Probe a small tail directly instead of sorting a growing history on
    /// every checkpoint. Return null to use the full listing for old stores,
    /// gaps beyond the window, or recovery ahead of the recorded counter.
    fn recentNumbers(self: History, arena: Allocator, query: union(enum) { last: u32, missing }) Error!?[]u64 {
        var numbers: [32]u64 = undefined;
        if (query == .last and query.last > numbers.len) return null;
        const latest = lastNumber(self.checkpoints) catch return null;
        if (latest == 0 or latest == std.math.maxInt(u64)) return null;
        if (try log.exists(self.checkpoints, latest + 1) or try log.exists(self.log, latest + 1)) return null;
        var count: usize = 0;
        var number = latest;
        while (number > 0) : (number -= 1) {
            if (query == .last and count == query.last) break;
            if (latest - number == numbers.len) return null;
            const saved = try log.exists(self.checkpoints, number);
            switch (query) {
                // Forgotten checkpoints remain in the log.
                .last => if (!saved and !try log.exists(self.log, number)) continue,
                .missing => {
                    if (!saved) continue;
                    // Always visit the newest, even if a rebase wrote its entry.
                    if (count > 0 and try log.exists(self.log, number)) break;
                },
            }
            count += 1;
            numbers[numbers.len - count] = number;
        }
        return try arena.dupe(u64, numbers[numbers.len - count ..]);
    }

    /// Number of the checkpoint to go back to when a request did not finish.
    pub fn wayBack(self: History) Error!?u64 {
        var buffer: [32]u8 = undefined;
        const text = try sys.getAttribute(self.checkpoints, writing_attribute, &buffer) orelse return null;
        if (text.len == 0) return null;
        return std.fmt.parseInt(u64, text, 10) catch error.CorruptMetadata;
    }

    pub fn setWayBack(self: History, arena: Allocator, number: ?u64) Error!void {
        const text = if (number) |value| try numberName(arena, value) else "";
        try sys.setAttribute(self.checkpoints, writing_attribute, text);
    }
};

/// The files of a view and its history. The caller holds the lock of the view.
pub const Live = struct {
    folder: linux.fd_t,
    history: History,

    pub fn open(ws: Workspace, view: [:0]const u8) Error!Live {
        const folder = try orUnknown(sys.openDirAt(ws.views, view), error.UnknownView);
        errdefer sys.close(folder);
        return .{ .folder = folder, .history = try .open(ws, view) };
    }

    pub fn close(self: Live) void {
        sys.close(self.folder);
        self.history.close();
    }

    pub fn facts(self: Live, arena: Allocator) Error!ViewFacts {
        return readFacts(ViewFacts, arena, self.folder, view_attribute);
    }

    pub fn setFacts(self: Live, arena: Allocator, new: ViewFacts) Error!void {
        try sys.setAttribute(self.folder, view_attribute, try toJson(arena, new));
    }
};

/// Open a checkpoint that can still have its temporary name.
pub fn openSnapshot(arena: Allocator, history: linux.fd_t, number: u64) Error!?linux.fd_t {
    for ([_][:0]const u8{ try numberName(arena, number), try temporaryName(arena, number) }) |name| {
        return sys.openDirAt(history, name) catch |err| if (err == error.NotFound) continue else return err;
    }
    return null;
}

pub fn openCheckpoint(arena: Allocator, ws: Workspace, id: CheckpointId) Error!linux.fd_t {
    const history = try orUnknown(sys.openDirAt(ws.checkpoints, id.view), error.UnknownCheckpoint);
    defer sys.close(history);
    return orUnknown(sys.openDirAt(history, try numberName(arena, id.number)), error.UnknownCheckpoint);
}

/// The state that a snapshot of a view goes on from: the newest checkpoint of the view
/// below `number`, or else the one that the view was made from.
pub fn stateBefore(arena: Allocator, history: History, number: u64, snapshot: linux.fd_t) Error!?CheckpointId {
    const facts = try readFacts(ViewFacts, arena, snapshot, view_attribute);
    var last = number;
    while (last > (facts.starts_after orelse 0) + 1) {
        last -= 1;
        const older = sys.openDirAt(history.checkpoints, try numberName(arena, last)) catch |err|
            if (err == error.NotFound) continue else return err;
        defer sys.close(older);
        if (try facts.covers(snapshot, older, last)) return history.id(last);
        break;
    }
    return if (facts.base) |base| try .parse(arena, base) else null;
}

pub fn openOrMake(parent: linux.fd_t, name: [:0]const u8) Error!linux.fd_t {
    return sys.openDirAt(parent, name) catch |err| {
        if (err != error.NotFound) return err;
        sys.makeDir(parent, name) catch |failure| if (failure != error.AlreadyExists) return failure;
        return sys.openDirAt(parent, name);
    };
}

// --- build folders ---

pub fn nameOf(path: [:0]const u8) [:0]const u8 {
    const slash = std.mem.findScalarLast(u8, path, '/') orelse return path;
    return path[slash + 1 ..];
}

fn folderOf(arena: Allocator, path: [:0]const u8) Error![:0]const u8 {
    const slash = std.mem.findScalarLast(u8, path, '/') orelse return ".";
    return arena.dupeSentinel(u8, path[0..slash], 0);
}

/// Open the folder that holds a build folder. Null when it does not exist or is
/// reached through a link, which AgentFS does not follow.
pub fn openHolder(view: linux.fd_t, path: [:0]const u8) Error!?linux.fd_t {
    var buffer: [linux.PATH_MAX]u8 = undefined;
    var fixed: std.heap.FixedBufferAllocator = .init(&buffer);
    return sys.openBeneath(view, try folderOf(fixed.allocator(), path)) catch |err| switch (err) {
        error.NotFound, error.NotDirectory, error.SymbolicLink => null,
        else => err,
    };
}

/// `stub` is the empty folder that a snapshot has in the place of a build folder.
pub fn buildFolderKind(view: linux.fd_t, path: [:0]const u8) Error!enum { none, ordinary, subvolume, stub } {
    const holder = try openHolder(view, path) orelse return .none;
    defer sys.close(holder);
    const found = sys.stat(holder, nameOf(path)) catch |err| return if (err == error.NotFound) .none else err;
    // A link or file with the name of a build folder is kept like any other file
    if (!found.is_dir) return .none;
    if (try sys.filesystem(view) == .xfs) return .ordinary;
    return switch (found.inode) {
        btrfs.root_inode => .subvolume,
        btrfs.stub_inode => .stub,
        else => .ordinary,
    };
}

fn buildFolderTree(view: linux.fd_t, path: [:0]const u8) Error!u64 {
    const holder = try openHolder(view, path) orelse return error.NotFound;
    defer sys.close(holder);
    const fd = try sys.openDirAt(holder, nameOf(path));
    defer sys.close(fd);
    return btrfs.treeOf(fd);
}

/// Make a build folder a subvolume where that costs nothing: when it is missing or empty.
/// A tool can delete and recreate it as an ordinary folder at any time.
pub fn ensureBuildFolder(view: linux.fd_t, path: [:0]const u8) Error!void {
    const holder = try openHolder(view, path) orelse return;
    defer sys.close(holder);
    const kind = try buildFolderKind(view, path);
    if (kind == .ordinary and try sys.filesystem(view) == .xfs) return;
    switch (kind) {
        .subvolume => return,
        .ordinary, .stub => sys.removeDir(holder, nameOf(path)) catch |err| switch (err) {
            error.NotEmpty, error.NotFound => return,
            else => return err,
        },
        .none => {},
    }
    const owner = try sys.stat(holder, "");
    createOwned(holder, nameOf(path), owner.uid, owner.gid) catch |err| switch (err) {
        // A program in the sandbox was faster
        error.AlreadyExists, error.NotFound, error.NotDirectory => {},
        else => return err,
    };
}

fn createOwned(parent: linux.fd_t, name: [:0]const u8, uid: linux.uid_t, gid: linux.gid_t) Error!void {
    const filesystem = try sys.filesystem(parent);
    switch (filesystem) {
        .btrfs => try btrfs.createSubvolumeAt(parent, name),
        .xfs => try sys.makeDir(parent, name),
    }
    const fd = try sys.openDirAt(parent, name);
    defer sys.close(fd);
    // In a view, a program can have put another folder in its place already
    const found = try sys.stat(fd, "");
    if ((filesystem == .xfs or found.inode == btrfs.root_inode) and found.uid == 0) try sys.changeOwner(fd, uid, gid);
}

/// Snapshot a build folder of `from` into `to`, a fresh snapshot of the same view.
fn copyBuildFolder(from: linux.fd_t, to: linux.fd_t, path: [:0]const u8) Error!void {
    const source_holder = try openHolder(from, path) orelse return error.NotFound;
    defer sys.close(source_holder);
    const source = try sys.openDirAt(source_holder, nameOf(path));
    defer sys.close(source);
    const holder = try openHolder(to, path) orelse return error.NotFound;
    defer sys.close(holder);
    // btrfs leaves an empty folder where the nested subvolume was
    try sys.removeDir(holder, nameOf(path));
    try btrfs.snapshotAt(source, holder, nameOf(path), .writable);
}

// --- metadata ---

pub fn listNames(arena: Allocator, dir: linux.fd_t) Error![][:0]const u8 {
    var names: std.ArrayList([:0]const u8) = .empty;
    for (try sys.list(arena, dir)) |entry| {
        if (entry.name[0] != '.') try names.append(arena, entry.name);
    }
    return names.items;
}

pub fn toJson(arena: Allocator, value: anytype) Error![]const u8 {
    return std.json.Stringify.valueAlloc(arena, value, .{});
}

pub fn readFacts(comptime T: type, arena: Allocator, fd: linux.fd_t, attribute: [:0]const u8) Error!T {
    var buffer: [16 * 1024]u8 = undefined;
    const text = try sys.getAttribute(fd, attribute, &buffer) orelse return error.CorruptMetadata;
    // The result points into the text
    return std.json.parseFromSliceLeaky(T, arena, try arena.dupe(u8, text), .{ .ignore_unknown_fields = true }) catch error.CorruptMetadata;
}

pub fn writeFile(dir: linux.fd_t, name: [:0]const u8, text: []const u8) Error!void {
    const flags: linux.O = .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true, .CLOEXEC = true };
    const fd: linux.fd_t = @intCast(try sys.check(linux.openat(dir, name, flags, 0o600)));
    defer sys.close(fd);
    try sys.writeAll(fd, text);
}

fn readFile(arena: Allocator, dir: linux.fd_t, name: [:0]const u8) Error![]const u8 {
    const fd: linux.fd_t = @intCast(try sys.check(linux.openat(dir, name, .{ .CLOEXEC = true }, 0)));
    defer sys.close(fd);
    const buffer = try arena.alloc(u8, 128 * 1024);
    var filled: usize = 0;
    while (true) {
        const count = try sys.check(linux.read(fd, buffer[filled..].ptr, buffer.len - filled));
        if (count == 0) return buffer[0..filled];
        filled += count;
    }
}

test checkName {
    for ([_][]const u8{ "main", "a", "agent-1", "v1.2_x", "0" }) |name| try checkName(name);
    for ([_][]const u8{ "", ".", "..", ".new-a", "-x", "a/b", "a@1", "a b", "\x00", &@as([65]u8, @splat('a')) }) |name| {
        try std.testing.expectError(error.InvalidName, checkName(name));
    }
}

test checkBuildPaths {
    try checkBuildPaths(&.{ "target", "web/node_modules", "web/dist", "target2" });
    for ([_][]const []const u8{
        &.{""},                  &.{"/abs"},              &.{"a/"},   &.{"a//b"},
        &.{"../x"},              &.{"a/./b"},             &.{"a/.."}, &.{ "a", "a" },
        &.{ "web", "web/dist" }, &.{ "web/dist", "web" },
    }) |paths| try std.testing.expectError(error.InvalidBuildPath, checkBuildPaths(paths));
}

test "checkpoint names" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const id = try CheckpointId.parse(arena.allocator(), "main@007");
    try std.testing.expectEqualStrings("main", id.view);
    try std.testing.expectEqual(7, id.number);
    for ([_][]const u8{ "main", "main@", "@1", "main@x", "main@1/..", "../a@1", "main@-1" }) |text| {
        try std.testing.expectError(error.InvalidCheckpoint, CheckpointId.parse(arena.allocator(), text));
    }
}
