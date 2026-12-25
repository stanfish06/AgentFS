//! The files that a rebase could not decide.
//!
//! Each has a folder in `conflicts/VIEW/NUMBER` with the versions `base`, `own` and
//! `their`, as far as they exist. NUMBER is the checkpoint that the rebase ended with, and
//! the conflicts count while the view says that it starts from there. So they appear
//! together with the files that the rebase wrote. What happened to a file is in the
//! attributes of its folder: btrfs saves those together with the checkpoint, but the content
//! of a new file only later.

const std = @import("std");
const linux = std.os.linux;
const changes = @import("changes.zig");
const merging = @import("merge.zig");
const store = @import("store.zig");
const sys = @import("sys.zig");

const Allocator = std.mem.Allocator;
const Error = store.Error;
const Reason = merging.Reason;

pub const Conflict = struct {
    /// Names it in a request: the path in the view, or else in the parent
    path: []const u8,
    reasons: []const Reason,
    kind: changes.Kind,
    /// Path in the common start, in the view and in the parent. Null where it does not exist.
    base: ?[]const u8,
    own: ?[]const u8,
    their: ?[]const u8,
    /// Holds the versions. For a folder, the checkpoints have them.
    folder: []const u8,
    /// Whether there is a version `merged` as well: what the merge step could put together.
    /// In text, markers show the places that are left.
    merged: bool,
    /// What the program of the merge step said
    message: ?[]const u8,
};

const Version = struct { state: merging.State, name: [:0]const u8, attribute: [:0]const u8 };
const versions = [_]Version{
    .{ .state = .base, .name = "base", .attribute = "trusted.agentfs.base" },
    .{ .state = .own, .name = "own", .attribute = "trusted.agentfs.own" },
    .{ .state = .their, .name = "their", .attribute = "trusted.agentfs.their" },
};
const reasons_attribute = "trusted.agentfs.reasons";
const kind_attribute = "trusted.agentfs.kind";
const message_attribute = "trusted.agentfs.message";
const merged_name = "merged";

// --- requests ---

pub fn read(s: *store.Store, arena: Allocator, workspace: []const u8, view: []const u8) Error![]const Conflict {
    try store.checkName(view);
    const ws = try s.openWorkspace(arena, workspace);
    defer ws.close();
    var held = try s.locks.acquire(arena, workspace, view, null);
    defer held.release();
    const live: store.Live = try .open(ws, try arena.dupeSentinel(u8, view, 0));
    defer live.close();
    return list(s, arena, ws, live.history.view, (try live.facts(arena)).start);
}

/// How many conflicts are left
pub const Resolved = struct { conflicts: usize };

/// Settle the conflicts of one path, or all of them. The view as it is now is the answer.
pub fn resolve(s: *store.Store, arena: Allocator, workspace: []const u8, view: []const u8, path: ?[]const u8) Error!Resolved {
    try store.checkName(view);
    const ws = try s.openWorkspace(arena, workspace);
    defer ws.close();
    var held = try s.locks.acquire(arena, workspace, view, null);
    defer held.release();
    const live: store.Live = try .open(ws, try arena.dupeSentinel(u8, view, 0));
    defer live.close();
    const folder = try open(arena, ws, live.history.view, (try live.facts(arena)).start) orelse
        return if (path == null) .{ .conflicts = 0 } else error.UnknownConflict;
    defer sys.close(folder);
    const names = try store.listNames(arena, folder);
    var left = names.len;
    for (names) |name| {
        if (path) |wanted| if (!std.mem.eql(u8, wanted, (try readOne(arena, folder, name, "")).path)) continue;
        // In one step, or a crash could leave a conflict without its versions
        const temporary = try std.fmt.allocPrintSentinel(arena, ".old-{s}", .{name}, 0);
        try sys.rename(folder, name, temporary);
        sys.deleteFolder(folder, temporary) catch |err| store.logLeftover(temporary, err);
        left -= 1;
    }
    if (path != null and left == names.len) return error.UnknownConflict;
    try s.sync(folder);
    return .{ .conflicts = left };
}

// --- steps of a rebase ---

/// Write down what a merge could not decide, for the rebase that ends with checkpoint
/// `number`. The view can have no open conflicts when a rebase begins.
pub fn keep(arena: Allocator, ws: store.Workspace, live: store.Live, number: u64, merge: *merging.Merge) Error!void {
    try clear(ws, live.history.view);
    // For the programs in the sandbox, if the application shows them the folder
    const owner = try sys.stat(live.folder, "");
    const parent = try store.openOrMake(ws.conflicts, live.history.view);
    defer sys.close(parent);
    const folder = try makeFolder(parent, try store.numberName(arena, number), owner);
    defer sys.close(folder);
    var count_so_far: u64 = 0;
    for (merge.items.items) |item| {
        if (item.clash.eql(.empty)) continue;
        count_so_far += 1;
        const own = try makeFolder(folder, try store.numberName(arena, count_so_far), owner);
        defer sys.close(own);
        var reasons: std.ArrayList(u8) = .empty;
        var each = item.clash.iterator();
        while (each.next()) |reason| {
            try reasons.appendSlice(arena, @tagName(reason));
            try reasons.append(arena, ' ');
        }
        try sys.setAttribute(own, reasons_attribute, reasons.items);
        try sys.setAttribute(own, kind_attribute, @tagName(item.kind));
        for (versions) |version| {
            if (item != merge.root and item.placeIn(version.state) == null) continue;
            try sys.setAttribute(own, version.attribute, try merge.pathIn(item, version.state));
            if (item.kind == .folder) continue;
            const file = try merge.open(item, version.state) orelse continue;
            defer file.close();
            try sys.copy(merge.gpa, file.folder, file.name, own, version.name);
            try sys.copyAttributes(merge.gpa, file.folder, file.name, own, version.name);
        }
        if (item.step != null and item.clash.contains(.content)) try keepStep(arena, merge.gpa, own, item.step.?);
    }
}

/// Keep what a merge step has to say about a file that it could not merge.
fn keepStep(arena: Allocator, gpa: Allocator, folder: linux.fd_t, step: *const merging.Step) Error!void {
    if (step.message.len > 0) try sys.setAttribute(folder, message_attribute, step.message);
    if (step.same_as == .own) return;
    const made = try merging.Merge.openIn(arena, step.files, step.path orelse return);
    defer made.close();
    try sys.copy(gpa, made.folder, made.name, folder, merged_name);
    try sys.copyAttributes(gpa, folder, "own", folder, merged_name);
}

fn makeFolder(parent: linux.fd_t, name: [:0]const u8, owner: sys.Stat) Error!linux.fd_t {
    try sys.makeDir(parent, name);
    const fd = try sys.openDirAt(parent, name);
    errdefer sys.close(fd);
    try sys.changeOwner(fd, owner.uid, owner.gid);
    return fd;
}

/// Delete all conflicts of a view.
pub fn clear(ws: store.Workspace, view: [:0]const u8) Error!void {
    sys.deleteFolder(ws.conflicts, view) catch |err| if (err != error.NotFound) return err;
}

pub fn count(arena: Allocator, ws: store.Workspace, view: [:0]const u8, start: ?u64) Error!usize {
    const folder = try open(arena, ws, view, start) orelse return 0;
    defer sys.close(folder);
    return (try store.listNames(arena, folder)).len;
}

/// The conflicts of the rebase that a view starts from, sorted by path.
pub fn list(s: *const store.Store, arena: Allocator, ws: store.Workspace, view: [:0]const u8, start: ?u64) Error![]const Conflict {
    const folder = try open(arena, ws, view, start) orelse return &.{};
    defer sys.close(folder);
    var found: std.ArrayList(Conflict) = .empty;
    for (try store.listNames(arena, folder)) |name| {
        const path = try std.fmt.allocPrint(arena, "{s}/workspaces/{s}/conflicts/{s}/{d}/{s}", .{ s.root, ws.name, view, start.?, name });
        try found.append(arena, try readOne(arena, folder, name, path));
    }
    std.mem.sort(Conflict, found.items, {}, struct {
        fn before(_: void, a: Conflict, b: Conflict) bool {
            return std.mem.lessThan(u8, a.path, b.path);
        }
    }.before);
    return found.items;
}

fn open(arena: Allocator, ws: store.Workspace, view: [:0]const u8, start: ?u64) Error!?linux.fd_t {
    const parent = sys.openDirAt(ws.conflicts, view) catch |err| return if (err == error.NotFound) null else err;
    defer sys.close(parent);
    const name = try store.numberName(arena, start orelse return null);
    return sys.openDirAt(parent, name) catch |err| if (err == error.NotFound) null else err;
}

fn readOne(arena: Allocator, parent: linux.fd_t, name: [:0]const u8, folder: []const u8) Error!Conflict {
    const fd = try sys.openDirAt(parent, name);
    defer sys.close(fd);
    var reasons: std.ArrayList(Reason) = .empty;
    var words = std.mem.tokenizeScalar(u8, try attribute(arena, fd, reasons_attribute) orelse "", ' ');
    while (words.next()) |word| try reasons.append(arena, std.meta.stringToEnum(Reason, word) orelse return error.CorruptMetadata);
    const kind = try attribute(arena, fd, kind_attribute) orelse return error.CorruptMetadata;
    var paths: [versions.len]?[]const u8 = undefined;
    for (versions, &paths) |version, *path| path.* = try attribute(arena, fd, version.attribute);
    const base, const own, const their = paths;
    return .{
        .path = own orelse their orelse base orelse return error.CorruptMetadata,
        .reasons = reasons.items,
        .kind = std.meta.stringToEnum(changes.Kind, kind) orelse return error.CorruptMetadata,
        .base = base,
        .own = own,
        .their = their,
        .folder = folder,
        .merged = !try store.isGone(fd, merged_name),
        .message = try attribute(arena, fd, message_attribute),
    };
}

fn attribute(arena: Allocator, fd: linux.fd_t, name: [:0]const u8) Error!?[]const u8 {
    var buffer: [linux.PATH_MAX]u8 = undefined;
    return if (try sys.getAttribute(fd, name, &buffer)) |value| try arena.dupe(u8, value) else null;
}
