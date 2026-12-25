//! What two states become together that both started from the same one.
//!
//! A file has three parts: its place, its content and its attributes. Each part that only
//! one side changed is taken from that side. Then everything has to fit together: a folder
//! with something in it exists, no name is used twice and no folder is inside itself.
//! Where the two sides cannot both have their way, `own` keeps its part and the file is
//! reported as a clash.
//!
//! The files of a git repository only fit together as a whole. When both sides changed one,
//! git decides about it (D12).

const std = @import("std");
const linux = std.os.linux;
const changes = @import("changes.zig");
const repository = @import("repository.zig");
const sys = @import("sys.zig");

const Allocator = std.mem.Allocator;

pub const Error = changes.Error;

pub const Side = enum {
    own,
    their,

    pub fn state(self: Side) State {
        return if (self == .own) .own else .their;
    }
};

pub const Reason = enum {
    /// Both changed the content
    content,
    /// Both changed owner, permissions or extended attributes
    attributes,
    /// Both moved it, to different places
    moved,
    /// One side deleted it and the other changed or moved it
    deleted_by_own,
    deleted_by_their,
    /// Another file has the name it would get
    name_taken,
    /// Each side moved one folder into the other
    circle,
};

pub const Place = struct {
    folder: *Item,
    name: []const u8,

    pub fn eql(a: Place, b: Place) bool {
        return a.folder.real() == b.folder.real() and std.mem.eql(u8, a.name, b.name);
    }
};

const Parts = struct { content: bool = false, attributes: bool = false };

/// What came out of the merge step of a file that both sides changed
pub const Step = struct {
    /// Folder with the file it made, if any
    files: linux.fd_t,
    path: ?[:0]const u8 = null,
    /// Whether it decided everything
    is_merged: bool = false,
    /// The side that has the same content
    same_as: ?Side = null,
    /// What the program said, or why it has no result
    message: []const u8 = "",
};

/// What git made of a repository
pub const Outcome = struct {
    /// Whether it decided everything, and what it said
    step: Step,
    /// The files that differ from `own`, each folder before what is in it
    files: []const Made = &.{},
    /// Whether the result can need objects that one side deleted
    needs_dropped: bool = true,

    pub const Made = struct {
        /// Path in the folder of the repository
        path: []const u8,
        kind: changes.Kind = .file,
        change: enum { added, changed, deleted },
        step: Step = .{ .files = -1 },
    };
};

/// A file in the commit that git made of the two sides
pub const Committed = struct {
    kind: changes.Kind,
    /// What each side had committed. Null when the file was not there.
    own: ?repository.Committed.Version,
    their: ?repository.Committed.Version,
    has_modes: bool,
    /// Null when the new commit does not have it
    step: ?Step,
    /// The only side with the same permission to run it as the new commit, if there is one
    attributes: ?Side,
    /// Whether the files are known to be like that, without changes that are in no commit
    is_checked: bool,

    /// Whether the result has the same already.
    fn is(self: *const Committed, item: *const Item) bool {
        for (about_content) |reason| if (item.clash.contains(reason)) return false;
        const step = self.step orelse return item.result == null;
        if (self.attributes) |side| if (item.differsFrom(side).attributes) return false;
        return item.result != null and step.same_as != null and !item.differsFrom(step.same_as.?).content;
    }

    fn isIn(self: *const Committed, merge: *Merge, comptime side: Side, path: [:0]const u8) Error!bool {
        const files = @field(merge.files, @tagName(side)).?;
        return repository.isCommitted(merge.arena, merge.gpa, files, path, @field(self, @tagName(side)), self.has_modes);
    }

    const about_content = [_]Reason{ .content, .deleted_by_own, .deleted_by_their };
};

/// A git repository with changes
pub const Repository = struct {
    /// Its folder on each side. Two items when both sides made it.
    own: ?*Item = null,
    their: ?*Item = null,
    /// Who changed what git has to merge
    changed_by: std.EnumSet(Side) = .empty,
    /// Who wrote files that are made from the objects
    derived_by: std.EnumSet(Side) = .empty,
    /// Who deleted objects that the other side still has, and the paths of these
    dropped_by: std.EnumSet(Side) = .empty,
    dropped: std.ArrayList([]const u8) = .empty,
    /// Says that `own` began a merge, a rebase or the like and is in the middle of it
    unfinished: ?*Item = null,
    outcome: ?*const Outcome = null,

    pub fn isShared(self: *const Repository) bool {
        return self.changed_by.count() == 2 and (self.own != null or self.their != null);
    }

    /// Whether both sides still have it
    pub fn isMergeable(self: *const Repository) bool {
        return self.isShared() and self.own != null and self.their != null;
    }

    /// Whether the result can need objects that one side deleted.
    fn needsAll(self: *const Repository) bool {
        return self.isShared() and (self.dropped_by.count() != 1 or self.outcome == null or self.outcome.?.needs_dropped);
    }

    /// The side whose derived files are about objects that the result has.
    fn derivedFrom(self: *const Repository) Side {
        if (!self.needsAll() and self.dropped_by.count() == 1) return if (self.dropped_by.contains(.own)) .own else .their;
        return if (self.derived_by.contains(.their) and !self.derived_by.contains(.own)) .their else .own;
    }
};

/// A file or folder that one of the sides changed, or a folder on the way to one.
pub const Item = struct {
    kind: changes.Kind = .folder,
    /// Place in each state. Null when it does not exist there, and for the top folder.
    base: ?Place = null,
    own: ?Place = null,
    their: ?Place = null,
    result: ?Place = null,
    /// Place in a view that is being brought to the result
    now: ?Place = null,
    own_changed: Parts = .{},
    their_changed: Parts = .{},
    /// Where the result takes the parts from
    content: Side = .own,
    attributes: Side = .own,
    /// When it decided everything, the content comes from here
    step: ?*const Step = null,
    /// Parts that both sides changed to the same
    alike: Parts = .{},
    clash: std.EnumSet(Reason) = .empty,

    /// What the folder held in the first state, and what it holds in the result
    base_names: Names = .empty,
    names: Names = .empty,
    /// New in `their` and left out of the result
    left_out: bool = false,
    /// The other item stands for this one in the result: both sides made a file of this name,
    /// or two folders became one. `own` does not have this one.
    same_as: ?*Item = null,
    /// Name of the file with its new content, until that takes its place
    fresh: ?[:0]const u8 = null,
    walked: usize = 0,
    /// The repository that it is in, when a side changed it there, and what it is for git
    repository: ?*Repository = null,
    part: repository.Part = .other,
    /// Whether it is the folder of a repository. Null until somebody looked.
    is_repository: ?bool = null,

    const Names = std.StringHashMapUnmanaged(*Item);

    pub fn real(self: *Item) *Item {
        var item = self;
        while (item.same_as) |other| item = other;
        return item;
    }

    pub fn placeIn(self: *const Item, state: State) ?Place {
        return switch (state) {
            inline else => |tag| @field(self, @tagName(tag)),
        };
    }

    fn isMovedBy(self: *const Item, side: Side) bool {
        return !self.placeIn(side.state()).?.eql(self.base.?);
    }

    fn isTouchedBy(self: *const Item, side: Side) bool {
        const parts = if (side == .own) self.own_changed else self.their_changed;
        return parts.content or parts.attributes or (self.base != null and self.isMovedBy(side));
    }

    /// Whether a side made, deleted, moved or changed it.
    fn isChangedBy(self: *const Item, side: Side) bool {
        const is_there = self.placeIn(side.state()) != null;
        return if (self.base == null or !is_there) (self.base != null) != is_there else self.isTouchedBy(side);
    }

    /// Whether the result has it where one side has it.
    pub fn isWhere(self: *const Item, side: Side) bool {
        const before = self.placeIn(side.state()) orelse return false;
        const after = self.result orelse return false;
        return before.folder.inFiles(side) == after.folder.real() and std.mem.eql(u8, before.name, after.name);
    }

    /// The item that stands for this one in the files of `side`. When `side` has two folders
    /// that became one, each stands for itself.
    fn inFiles(self: *Item, side: Side) *Item {
        const other = self.real();
        const one, const two = .{ self.placeIn(side.state()), other.placeIn(side.state()) };
        return if (one != null and two != null and one.?.eql(two.?)) other else self;
    }

    fn isAsIn(self: *const Item, side: Side) bool {
        const parts = self.differsFrom(side);
        return self.isWhere(side) and !parts.content and !parts.attributes;
    }

    /// Take what a merge step made of a file whose content both sides changed.
    pub fn useStep(self: *Item, step: *const Step) void {
        self.step = step;
        if (!step.is_merged) return;
        self.clash.remove(.content);
        const side = step.same_as orelse return;
        if (self.placeIn(side.state()) != null) self.content, self.step = .{ side, null };
    }

    fn isMadeByStep(self: *const Item) bool {
        return self.step != null and self.step.?.is_merged;
    }

    /// Whether the result has another content or other attributes than one side.
    pub fn differsFrom(self: *const Item, side: Side) Parts {
        return .{
            .content = self.kind != .folder and (self.isMadeByStep() or
                (self.content != side and !self.alike.content and (self.own_changed.content or self.their_changed.content))),
            .attributes = self.attributes != side and !self.alike.attributes and (self.own_changed.attributes or self.their_changed.attributes),
        };
    }
};

pub const State = enum { base, own, their, result, now };

/// The files of each state. Null when it is only known from the log.
pub const Files = struct { base: ?linux.fd_t = null, own: ?linux.fd_t = null, their: ?linux.fd_t = null };

pub const Merge = struct {
    arena: Allocator,
    gpa: Allocator,
    files: Files,
    root: *Item,
    items: std.ArrayList(*Item) = .empty,
    repositories: std.ArrayList(*Repository) = .empty,
    /// By path in the view
    committed: std.StringHashMapUnmanaged(Committed) = .empty,
    /// Items that still have to get their place in the result
    waiting: std.ArrayList(*Item) = .empty,
    walks: usize = 0,
    /// The result needs a folder that one side deleted
    revived: bool = false,
    /// Two folders of `their` are one in the result
    joined: bool = false,

    /// Read the two sides. After that, `combine` decides what they become.
    pub fn init(arena: Allocator, gpa: Allocator, own: *const changes.Delta, their: *const changes.Delta, files: Files) Error!Merge {
        const root = try arena.create(Item);
        root.* = .{};
        var self: Merge = .{ .arena = arena, .gpa = gpa, .files = files, .root = root };
        try self.items.append(arena, root);
        try self.collect(own, .own);
        try self.collect(their, .their);
        try self.findRepositories();
        return self;
    }

    pub fn combine(self: *Merge) Error!void {
        for (self.items.items) |item| try self.decide(item);
        for (self.repositories.items) |shared| try self.decideRepository(shared);
        try self.takeCommitted();
        try self.waiting.appendSlice(self.arena, self.items.items);
        while (true) {
            while (self.waiting.pop()) |item| try self.put(item);
            if (!try self.breakCircle()) break;
        }
        for (self.items.items) |item| {
            // Both moved it into folders that are one now
            if (item.clash.contains(.moved) and item.own.?.eql(item.their.?)) item.clash.remove(.moved);
        }
    }

    // --- the three states ---

    fn collect(self: *Merge, delta: *const changes.Delta, side: Side) Error!void {
        var items: std.AutoHashMapUnmanaged(*const changes.Node, *Item) = .empty;
        try items.put(self.arena, delta.root, self.root);
        noteChanges(self.root, delta.root, side);
        for (delta.nodes.items) |node| {
            const item = if (node.old) |place| try self.at(items.get(place.folder).?, place.name) else try self.add();
            if (node.kind) |kind| item.kind = kind;
            noteChanges(item, node, side);
            try items.put(self.arena, node, item);
        }
        for (delta.nodes.items) |node| {
            const item = items.get(node).?;
            const place: ?Place = if (node.new) |new| .{ .folder = items.get(new.folder).?, .name = new.name } else null;
            if (side == .own) item.own = place else item.their = place;
        }
    }

    fn noteChanges(item: *Item, node: *const changes.Node, side: Side) void {
        const parts: Parts = .{ .content = node.content, .attributes = node.attributes };
        if (side == .own) item.own_changed = parts else item.their_changed = parts;
    }

    fn add(self: *Merge) Error!*Item {
        const item = try self.arena.create(Item);
        item.* = .{};
        try self.items.append(self.arena, item);
        return item;
    }

    /// What had this name in the first state. Until a side says otherwise it is still there.
    fn at(self: *Merge, folder: *Item, name: []const u8) Error!*Item {
        const entry = try folder.base_names.getOrPut(self.arena, name);
        if (!entry.found_existing) {
            const item = try self.add();
            const place: Place = .{ .folder = folder, .name = name };
            item.base, item.own, item.their = .{ place, place, place };
            entry.value_ptr.* = item;
        }
        return entry.value_ptr.*;
    }

    // --- repositories ---

    fn findRepositories(self: *Merge) Error!void {
        for (self.items.items) |item| for ([_]Side{ .own, .their }) |side| {
            if (item == self.root or !item.isChangedBy(side)) continue;
            const state: State = if (item.placeIn(side.state()) != null) side.state() else .base;
            const folder = try self.repositoryOf(item, state) orelse continue;
            const shared = try self.repositoryAt(folder);
            const path = if (item == folder) "" else (try self.pathIn(item, state))[(try self.pathIn(folder, state)).len + 1 ..];
            item.repository, item.part = .{ shared, repository.partOf(path) };
            switch (item.part) {
                .state => {
                    shared.changed_by.insert(side);
                    if (state == .own and repository.isUnfinished(path)) shared.unfinished = item;
                },
                // A branch that is checked out there should not move alone
                .worktree => shared.changed_by.insert(side),
                .derived => shared.derived_by.insert(side),
                .object => {
                    const other: Side = if (side == .own) .their else .own;
                    if (item.kind == .folder or state != .base or item.placeIn(other.state()) == null) continue;
                    // What the other side did since can need it
                    shared.changed_by.insert(side);
                    shared.dropped_by.insert(side);
                    try shared.dropped.append(self.arena, path);
                },
                .running, .other => {},
            }
        };
    }

    /// The folder of the repository that holds an item in one state.
    fn repositoryOf(self: *Merge, item: *Item, state: State) Error!?*Item {
        // Looking at the names first is enough for most items. The repository of a submodule
        // is in the folder `.git/modules`.
        var place = item.placeIn(state);
        while (place) |here| : (place = here.folder.placeIn(state)) {
            if (std.mem.endsWith(u8, here.name, ".git")) break;
        } else return null;
        var folder = item;
        while (folder != self.root) : (folder = folder.placeIn(state).?.folder) {
            if (folder.kind == .folder and try self.isRepository(folder)) return folder;
        }
        return null;
    }

    fn isRepository(self: *Merge, folder: *Item) Error!bool {
        if (folder.is_repository == null) folder.is_repository = for ([_]State{ .own, .their, .base }) |state| {
            const opened = self.open(folder, state) catch |err| switch (err) {
                error.NotFound, error.NotDirectory, error.SymbolicLink => continue,
                else => return err,
            } orelse continue;
            defer opened.close();
            if (try repository.isIn(opened.folder, opened.name)) break true;
        } else false;
        return folder.is_repository.?;
    }

    fn repositoryAt(self: *Merge, folder: *Item) Error!*Repository {
        for (self.repositories.items) |known| {
            if (known.own == folder or known.their == folder) return known;
            if (folder.base != null) continue;
            // Both sides made one here
            const side: Side = if (folder.own != null) .own else .their;
            const other = (if (side == .own) known.their else known.own) orelse continue;
            if (other.base != null) continue;
            const places = .{ try self.pathIn(folder, side.state()), try self.pathIn(other, if (side == .own) .their else .own) };
            if (!std.mem.eql(u8, places[0], places[1])) continue;
            if (side == .own) known.own = folder else known.their = folder;
            return known;
        }
        const new = try self.arena.create(Repository);
        new.* = .{ .own = if (folder.own != null) folder else null, .their = if (folder.their != null) folder else null };
        try self.repositories.append(self.arena, new);
        return new;
    }

    /// Decide about an item in a repository. Returns false for a file like any other.
    fn decideInRepository(item: *Item, shared: *const Repository) bool {
        const is_refused = shared.isShared() and !shared.isMergeable();
        // Git that runs in another view says nothing about this one
        if (is_refused or item.part == .running) {
            item.result = item.own;
            return true;
        }
        switch (item.part) {
            .running => unreachable,
            .worktree, .other => return false,
            .state => {
                if (!shared.isShared()) return false;
                item.result = item.own;
            },
            .derived => {
                const side = shared.derivedFrom();
                item.result = item.placeIn(side.state());
                item.content, item.attributes = .{ side, side };
            },
            .object => {
                if (!shared.isShared()) return false;
                // Those of both sides are kept. One that a side deleted counts as deleted, unless
                // the result needs it.
                const needs_all = shared.needsAll();
                if (item.own == null and (item.base == null or (needs_all and item.kind != .folder))) {
                    item.result = item.their;
                    item.content, item.attributes = .{ .their, .their };
                } else {
                    item.result = if (item.their == null and item.base != null and !needs_all) null else item.own;
                    item.alike = .{ .content = true, .attributes = true };
                }
            },
        }
        return true;
    }

    /// Take the files out that are there while a git command runs. In a merge, each side keeps
    /// its own. Returns what turns those of `their` into those of `own`.
    pub fn leaveRunning(self: *Merge) Error![]const changes.Change {
        var running, var others = .{ @as(std.ArrayList(*Item), .empty), @as(std.ArrayList(*Item), .empty) };
        for (self.items.items) |item| try (if (item.part == .running) &running else &others).append(self.arena, item);
        self.items = running;
        defer self.items = others;
        return self.changesFrom(.their);
    }

    fn decideRepository(self: *Merge, shared: *Repository) Error!void {
        if (!shared.isShared()) return;
        if (!shared.isMergeable()) {
            const folder = shared.own orelse shared.their.?;
            return folder.clash.insert(if (shared.own == null) .deleted_by_own else .deleted_by_their);
        }
        const folder = shared.own.?;
        const outcome = shared.outcome orelse return folder.clash.insert(.content);
        folder.step = &outcome.step;
        if (!outcome.step.is_merged) folder.clash.insert(.content);
        var own = try self.itemsIn(folder, .own);
        const their = try self.itemsIn(shared.their.?, .their);
        for (outcome.files) |*made| {
            const item = own.get(made.path) orelse item: {
                const holder = try self.folderIn(folder, &own, std.fs.path.dirname(made.path) orelse "");
                const name = std.fs.path.basename(made.path);
                if (made.change != .added) break :item try self.at(holder, name);
                const same = if (their.get(made.path)) |item| item.kind == made.kind else false;
                const item = if (same) their.get(made.path).? else try self.add();
                item.result = .{ .folder = holder, .name = name };
                break :item item;
            };
            item.kind, item.part, item.repository = .{ made.kind, repository.partOf(made.path), shared };
            if (made.change == .deleted) {
                item.result = null;
                // Something of another kind can come in its place
                _ = own.remove(made.path);
                continue;
            }
            try own.put(self.arena, made.path, item);
            if (item.result == null) item.result = item.own;
            item.useStep(&made.step);
            if (item.own == null and item.step == null) item.attributes = .their;
        }
    }

    /// Give files that both sides had committed the content that they have in the new commit. A
    /// file that a side moved, or that is in a folder with a new name, stays as it was decided.
    fn takeCommitted(self: *Merge) Error!void {
        if (self.committed.size == 0) return;
        var own, var their = .{ try self.itemsIn(self.root, .own), try self.itemsIn(self.root, .their) };
        var files = self.committed.iterator();
        while (files.next()) |entry| {
            const path, const file = .{ entry.key_ptr.*, entry.value_ptr };
            var one, var two = .{ own.get(path), their.get(path) };
            if (one == null and two == null) {
                // Nobody touched it, but git follows files that got another name
                if (!file.is_checked or file.own == null or file.their == null) continue;
                const folder = std.fs.path.dirname(path) orelse "";
                const holder = try self.folderIn(self.root, &own, folder);
                if (holder != try self.folderIn(self.root, &their, folder)) continue;
                one = try self.at(holder, std.fs.path.basename(path));
                two = one;
                one.?.kind = file.kind;
            }
            const item = one orelse two.?;
            const has = .{ file.own != null, file.their != null };
            if (item.kind != file.kind or (one != null) != has[0] or (two != null) != has[1]) continue;
            const are_two = one != null and two != null and one != two;
            if (are_two and (one.?.base != null or two.?.base != null or two.?.kind != file.kind)) continue;
            if (!are_two and ((item.own != null) != has[0] or (item.their != null) != has[1])) continue;
            if (!file.is_checked) {
                if (!are_two and file.is(item)) continue;
                const name = try self.arena.dupeSentinel(u8, path, 0);
                if (!try file.isIn(self, .own, name) or !try file.isIn(self, .their, name)) continue;
            }
            const place = (item.own orelse item.their).?;
            if (!self.isAt(place, path) or !self.isAt(item.result orelse place, path)) continue;
            if (are_two) try self.unite(item, two.?);
            for (Committed.about_content) |reason| item.clash.remove(reason);
            if (item.own == null) item.attributes = .their;
            if (file.attributes) |side| {
                item.attributes = side;
                item.clash.remove(.attributes);
            }
            item.result = if (file.step == null) null else place;
            if (file.step) |*step| item.useStep(step);
        }
    }

    /// Whether a place in the result is at `path`. A folder that would go comes back when
    /// something is in it.
    fn isAt(self: *const Merge, place: Place, path: []const u8) bool {
        var here = place;
        var rest = path;
        while (true) {
            if (!std.mem.endsWith(u8, rest, here.name)) return false;
            rest = rest[0 .. rest.len - here.name.len];
            const folder = here.folder.real();
            if (folder == self.root) return rest.len == 0;
            if (!std.mem.endsWith(u8, rest, "/")) return false;
            rest = rest[0 .. rest.len - 1];
            here = folder.result orelse folder.own orelse folder.their orelse return false;
        }
    }

    /// The items in a folder, by their path in it.
    fn itemsIn(self: *Merge, folder: *Item, state: State) Error!std.StringHashMapUnmanaged(*Item) {
        var found: std.StringHashMapUnmanaged(*Item) = .empty;
        const start = if (folder == self.root) 0 else (try self.pathIn(folder, state)).len + 1;
        for (self.items.items) |item| {
            var place = item.placeIn(state);
            while (place) |here| : (place = here.folder.placeIn(state)) {
                if (here.folder == folder) break;
            } else continue;
            try found.put(self.arena, (try self.pathIn(item, state))[start..], item);
        }
        return found;
    }

    /// A folder below `top` that `own` has. When nobody changed it, it has no item so far.
    fn folderIn(self: *Merge, top: *Item, known: *std.StringHashMapUnmanaged(*Item), path: []const u8) Error!*Item {
        var holder = top;
        var start: usize = 0;
        while (start < path.len) {
            const end = std.mem.findScalarPos(u8, path, start, '/') orelse path.len;
            holder = known.get(path[0..end]) orelse item: {
                const item = try self.at(holder, path[start..end]);
                item.result = item.own;
                try known.put(self.arena, path[0..end], item);
                break :item item;
            };
            start = end + 1;
        }
        return holder;
    }

    // --- one file ---

    fn decide(self: *Merge, item: *Item) Error!void {
        if (item == self.root) return self.decideParts(item);
        if (item.repository) |shared| if (decideInRepository(item, shared)) return;
        if (item.base == null) {
            const side: Side = if (item.own != null) .own else .their;
            item.result = item.own orelse item.their;
            item.content, item.attributes = .{ side, side };
            return;
        }
        if (item.own == null or item.their == null) {
            item.result = null;
            if (item.own != null and try self.isNeeded(item, .own, item.own_changed)) {
                item.clash.insert(.deleted_by_their);
                item.result = item.own;
            } else if (item.their != null and try self.isNeeded(item, .their, item.their_changed)) {
                item.clash.insert(.deleted_by_own);
            }
            return;
        }
        item.result = item.own;
        if (item.isMovedBy(.their)) {
            if (!item.isMovedBy(.own)) item.result = item.their else if (!item.own.?.eql(item.their.?)) item.clash.insert(.moved);
        }
        try self.decideParts(item);
    }

    /// Take the content and the attributes from the side that changed them.
    fn decideParts(self: *Merge, item: *Item) Error!void {
        // The same name says the same object, however it was packed
        if (item.part == .object) {
            item.alike = .{ .content = true, .attributes = true };
            return;
        }
        // The lists also name a file that was written again as it was. Where only one side did
        // something, that makes no difference.
        const look = item.isTouchedBy(.own) and item.isTouchedBy(.their);
        if (item.kind != .folder) try self.decidePart(item, "content", sys.sameContent, look);
        try self.decidePart(item, "attributes", sys.sameAttributes, look);
    }

    fn decidePart(self: *Merge, item: *Item, comptime part: []const u8, compare: @TypeOf(sys.sameContent), look: bool) Error!void {
        const own, const their = .{ &@field(item.own_changed, part), &@field(item.their_changed, part) };
        if (look and own.*) own.* = !try self.isSame(item, .base, .own, compare);
        if (look and their.*) their.* = !try self.isSame(item, .base, .their, compare);
        if (!their.*) return;
        if (!own.*) {
            @field(item, part) = .their;
        } else if (try self.isSame(item, .own, .their, compare)) {
            @field(item.alike, part) = true;
        } else {
            item.clash.insert(@field(Reason, part));
        }
    }

    /// Open the folder with the content that an item gets.
    pub fn openContent(self: *Merge, item: *Item) Error!?Opened {
        if (item.isMadeByStep()) return try openIn(self.arena, item.step.?.files, item.step.?.path.?);
        return self.open(item, item.content.state());
    }

    /// Open the folder with the file whose attributes an item gets.
    pub fn openAttributes(self: *Merge, item: *Item) Error!?Opened {
        // Git can make a file that `own` does not have
        if (item.own == null and item.attributes == .own and item.isMadeByStep()) return try openIn(self.arena, item.step.?.files, item.step.?.path.?);
        return self.open(item, item.attributes.state());
    }

    /// When the first of the three versions was written. git compares the time of its index
    /// with those of the files, by the second, and looks into every file that is not older.
    /// With a later time, it would miss changes from the second when a file was added.
    pub fn oldestTime(self: *Merge, item: *Item) Error!?linux.timespec {
        var oldest: ?linux.timespec = null;
        for ([_]State{ .base, .own, .their }) |state| {
            const opened = try self.open(item, state) orelse continue;
            defer opened.close();
            const time = (try sys.stat(opened.folder, opened.name)).time;
            if (oldest == null or time.sec < oldest.?.sec or (time.sec == oldest.?.sec and time.nsec < oldest.?.nsec)) oldest = time;
        }
        return oldest;
    }

    /// Whether one side did something to a file that the other side deleted.
    fn isNeeded(self: *Merge, item: *Item, comptime side: Side, changed: Parts) Error!bool {
        if (item.isMovedBy(side)) return true;
        return changed.content and !try self.isSame(item, .base, if (side == .own) .own else .their, sys.sameContent);
    }

    fn isSame(self: *Merge, item: *Item, a: State, b: State, compare: @TypeOf(sys.sameContent)) Error!bool {
        const one = try self.open(item, a) orelse return false;
        defer one.close();
        const two = try self.open(item, b) orelse return false;
        defer two.close();
        return compare(self.gpa, one.folder, one.name, two.folder, two.name);
    }

    pub const Opened = struct {
        folder: linux.fd_t,
        name: [:0]const u8,

        pub fn close(self: Opened) void {
            sys.close(self.folder);
        }
    };

    /// Open the folder that holds an item. Null when the state has no such file.
    pub fn open(self: *Merge, item: *Item, state: State) Error!?Opened {
        const files = switch (state) {
            .base => self.files.base,
            .own => self.files.own,
            .their => self.files.their,
            .result, .now => unreachable,
        } orelse return null;
        if (item != self.root and item.placeIn(state) == null) return null;
        return try openIn(self.arena, files, try self.pathIn(item, state));
    }

    pub fn openIn(arena: Allocator, files: linux.fd_t, path: [:0]const u8) Error!Opened {
        const slash = std.mem.findScalarLast(u8, path, '/') orelse
            return .{ .folder = try sys.openBeneath(files, "."), .name = path };
        return .{
            .folder = try sys.openBeneath(files, try arena.dupeSentinel(u8, path[0..slash], 0)),
            .name = path[slash + 1 ..],
        };
    }

    // --- all together ---

    fn put(self: *Merge, item: *Item) Error!void {
        const place = item.result orelse return;
        const folder = place.folder.real();
        if (folder.left_out) return self.refuse(item, .name_taken);
        if (folder != self.root and folder.result == null) {
            // It is about a repository that is gone
            if (item.part == .running) {
                item.result = null;
                return;
            }
            // Deleted by one side, but the other put something into it
            const side: Side = if (folder.own != null) .own else .their;
            folder.result = if (side == .own) folder.own else folder.their;
            folder.content, folder.attributes = .{ side, side };
            self.revived = true;
            try self.waiting.append(self.arena, folder);
        }
        const entry = try folder.names.getOrPut(self.arena, place.name);
        if (!entry.found_existing) {
            entry.value_ptr.* = item;
            return;
        }
        const other = entry.value_ptr.*;
        if (other == item) return;
        const are_folders = item.kind == .folder and other.kind == .folder;
        const is_first = isOwnPlace(item) or (are_folders and item.own != null and other.own == null);
        const holder, const late = if (is_first) .{ item, other } else .{ other, item };
        entry.value_ptr.* = holder;
        const are_same = if (are_folders)
            // Of a folder that `own` has, too, the merge does not know everything that is in it
            late.own == null
        else
            holder.kind == late.kind and holder.base == null and late.base == null and holder.their == null;
        if (are_same) try self.unite(holder, late) else try self.refuse(late, .name_taken);
    }

    fn isOwnPlace(item: *const Item) bool {
        return if (item.own) |own| own.eql(item.result.?) else false;
    }

    /// Both sides made a file of this name, or two folders have it. What is in the one goes
    /// into the other, as if folders were only parts of a path.
    fn unite(self: *Merge, item: *Item, late: *Item) Error!void {
        late.same_as = item;
        late.result = null;
        late.clash.remove(.deleted_by_own);
        if (item.their == null) {
            item.their = late.their;
            item.clash.remove(.deleted_by_their);
            item.own_changed, item.their_changed = .{ .{ .content = true, .attributes = true }, .{ .content = true, .attributes = true } };
            try self.decideParts(item);
        } else {
            self.joined = true;
        }
        try self.releaseNames(late);
    }

    /// Leave an item where `own` has it, or leave it out when `own` does not have it.
    fn refuse(self: *Merge, item: *Item, reason: Reason) Error!void {
        const place = item.result.?;
        const names = &place.folder.real().names;
        if (names.get(place.name) == item) _ = names.remove(place.name);
        item.result = item.own;
        if (item.own != null) {
            item.clash.insert(reason);
            try self.waiting.append(self.arena, item);
            return;
        }
        // What is in a new folder is reported with the folder
        if (!place.folder.real().left_out) item.clash.insert(reason);
        item.left_out = true;
        try self.releaseNames(item);
    }

    /// What was placed in this folder needs another place.
    fn releaseNames(self: *Merge, folder: *Item) Error!void {
        var names = folder.names.valueIterator();
        while (names.next()) |item| try self.waiting.append(self.arena, item.*);
        folder.names = .empty;
    }

    /// Look for a folder that ended up inside itself and undo what `their` did to it.
    fn breakCircle(self: *Merge) Error!bool {
        const before = self.walks;
        for (self.items.items) |start| {
            if (start.result == null) continue;
            self.walks += 1;
            var item = start;
            while (item != self.root and item.walked <= before) : (item = item.result.?.folder.real()) item.walked = self.walks;
            if (item == self.root or item.walked != self.walks) continue;
            // Back at a folder of this walk. Each side alone has no circle, so `their` moved
            // at least one of these folders that `own` has as well.
            const first = item;
            var moved: std.ArrayList(*Item) = .empty;
            while (true) {
                if (item.own != null and !isOwnPlace(item)) try moved.append(self.arena, item);
                item = item.result.?.folder.real();
                if (item == first) break;
            }
            for (moved.items) |each| try self.refuse(each, .circle);
            return true;
        }
        return false;
    }

    // --- what came out ---

    /// Whether the result holds something that neither side has: a clash, or a file with one
    /// part from each side. Somebody should test that before others work with it.
    pub fn isMixed(self: *const Merge) bool {
        if (self.revived or self.joined) return true;
        for (self.repositories.items) |shared| if (shared.isShared()) return true;
        for (self.items.items) |item| {
            if (!item.clash.eql(.empty)) return true;
            if (item.result != null and !item.isAsIn(.own) and !item.isAsIn(.their)) return true;
        }
        return false;
    }

    /// Make the state of one side the result, whatever the other one did.
    pub fn takeAll(self: *Merge, side: Side) void {
        for (self.items.items) |item| {
            if (item.inFiles(side) == item) item.same_as = null;
            item.result = item.placeIn(side.state());
            item.content, item.attributes, item.alike, item.step = .{ side, side, .{}, null };
        }
    }

    /// What turns one side into the result, sorted by path.
    pub fn changesFrom(self: *const Merge, side: Side) Error![]const changes.Change {
        var found: std.ArrayList(changes.Change) = .empty;
        for (self.items.items) |item| {
            if (item.inFiles(side) != item) continue;
            const before = item.placeIn(side.state());
            const parts = item.differsFrom(side);
            var change: changes.Change = .{ .path = undefined, .change = .changed, .kind = item.kind };
            if (before != null and item.result != null) {
                if (!item.isWhere(side)) change.change = .moved;
            } else if (item != self.root) {
                if (before == null and item.result == null) continue;
                change.change = if (before == null) .added else .deleted;
            }
            change.path = try self.pathIn(item, if (change.change == .deleted) side.state() else .result);
            if (change.change == .changed or change.change == .moved) {
                change.content, change.attributes = .{ parts.content, parts.attributes };
                if (change.change == .changed and !parts.content and !parts.attributes) continue;
                const was = try self.pathIn(item, side.state());
                if (!std.mem.eql(u8, was, change.path)) change.was = was;
            }
            try found.append(self.arena, change);
        }
        std.mem.sort(changes.Change, found.items, {}, struct {
            fn before(_: void, a: changes.Change, b: changes.Change) bool {
                return std.mem.lessThan(u8, a.path, b.path);
            }
        }.before);
        return found.items;
    }

    pub fn pathIn(self: *const Merge, item: *const Item, state: State) Error![:0]const u8 {
        var length: usize = 0;
        var place = item.placeIn(state);
        if (place == null) return ".";
        while (place) |here| : (place = folderOf(here, state).placeIn(state)) length += here.name.len + 1;
        const path = try self.arena.allocSentinel(u8, length - 1, 0);
        var end = path.len;
        place = item.placeIn(state);
        while (place) |here| : (place = folderOf(here, state).placeIn(state)) {
            end -= here.name.len;
            @memcpy(path[end..][0..here.name.len], here.name);
            if (end == 0) break;
            end -= 1;
            path[end] = '/';
        }
        return path;
    }

    fn folderOf(place: Place, state: State) *Item {
        return switch (state) {
            .base, .own, .their => place.folder,
            .result, .now => place.folder.real(),
        };
    }

    /// The files on which the sides do not agree, by path.
    pub fn clashes(self: *const Merge) Error![]const Clash {
        var found: std.ArrayList(Clash) = .empty;
        for (self.items.items) |item| {
            if (item.clash.eql(.empty)) continue;
            var reasons: std.ArrayList(Reason) = .empty;
            var each = item.clash.iterator();
            while (each.next()) |reason| try reasons.append(self.arena, reason);
            try found.append(self.arena, .{
                .reasons = reasons.items,
                .kind = item.kind,
                .base = if (item.base != null or item == self.root) try self.pathIn(item, .base) else null,
                .own = if (item.own != null or item == self.root) try self.pathIn(item, .own) else null,
                .their = if (item.their != null or item == self.root) try self.pathIn(item, .their) else null,
            });
        }
        std.mem.sort(Clash, found.items, {}, struct {
            fn before(_: void, a: Clash, b: Clash) bool {
                return std.mem.lessThan(u8, a.path(), b.path());
            }
        }.before);
        return found.items;
    }
};

pub const Clash = struct {
    reasons: []const Reason,
    kind: changes.Kind,
    /// Path in each of the three states. Null where it does not exist.
    base: ?[]const u8,
    own: ?[]const u8,
    their: ?[]const u8,

    fn path(self: Clash) []const u8 {
        return self.own orelse self.their orelse self.base.?;
    }
};

// --- tests ---

const Change = changes.Change;

const Expected = struct { clash: []const Clash = &.{}, revived: bool = false, mixed: bool = false };

/// Without files, everything that both sides changed counts as different.
fn expectMerge(own: []const Change, their: []const Change, result: []const [2][]const u8, expected: Expected) !void {
    var scratch: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer scratch.deinit();
    const arena = scratch.allocator();
    var ours: changes.Delta = try .parse(arena, own);
    var theirs: changes.Delta = try .parse(arena, their);
    var merge: Merge = try .init(arena, std.testing.allocator, &ours, &theirs, .{});
    try merge.combine();
    try std.testing.expectEqualDeep(expected.clash, try merge.clashes());
    try std.testing.expectEqual(expected.revived, merge.revived);
    try std.testing.expectEqual(expected.mixed or expected.revived or expected.clash.len > 0, merge.isMixed());
    for (result) |pair| {
        const from, const to = pair;
        const item = for (merge.items.items) |item| {
            const before = try merge.pathIn(item, if (item.base != null) .base else if (item.own != null) .own else .their);
            if (item.same_as == null and std.mem.eql(u8, before, from)) break item;
        } else return error.TestUnexpectedResult;
        try std.testing.expectEqualStrings(to, if (item.result != null) try merge.pathIn(item, .result) else "gone");
    }

    // From the base to the result, the way over each side has to lead to the same paths
    try ours.then(&try .parse(arena, try merge.changesFrom(.own)));
    try theirs.then(&try .parse(arena, try merge.changesFrom(.their)));
    var over: [2]std.ArrayList([]const u8) = @splat(.empty);
    for ([_]changes.Delta{ ours, theirs }, &over) |delta, *paths| {
        for (try delta.list()) |change| {
            if (change.change == .moved or change.change == .deleted) try paths.append(arena, try std.mem.concat(arena, u8, &.{ "-", change.was orelse change.path }));
            if (change.change == .moved or change.change == .added) try paths.append(arena, try std.mem.concat(arena, u8, &.{ "+", change.path }));
        }
        std.mem.sort([]const u8, paths.items, {}, struct {
            fn before(_: void, a: []const u8, b: []const u8) bool {
                return std.mem.lessThan(u8, a, b);
            }
        }.before);
    }
    try std.testing.expectEqualDeep(over[0].items, over[1].items);
    merge.takeAll(.their);
    try std.testing.expectEqual(0, (try merge.changesFrom(.their)).len);
}

test "each part comes from the side that changed it" {
    try expectMerge(
        &.{ .{ .path = "src/b", .change = .moved, .was = "src/a" }, .{ .path = "new", .change = .added } },
        &.{ .{ .path = ".", .change = .changed, .kind = .folder, .attributes = true }, .{ .path = "source", .change = .moved, .was = "src", .kind = .folder }, .{ .path = "source/a", .change = .changed, .was = "src/a", .content = true }, .{ .path = "old", .change = .deleted } },
        &.{ .{ "src", "source" }, .{ "src/a", "source/b" }, .{ "new", "new" }, .{ "old", "gone" } },
        // `source/b` has its name from one side and its content from the other
        .{ .mixed = true },
    );
    try expectMerge(
        &.{ .{ .path = "a", .change = .changed, .content = true }, .{ .path = "new", .change = .added } },
        &.{ .{ .path = "docs", .change = .moved, .was = "doc", .kind = .folder }, .{ .path = "docs/b", .change = .changed, .was = "doc/b", .content = true }, .{ .path = "old", .change = .deleted } },
        &.{ .{ "a", "a" }, .{ "new", "new" }, .{ "doc/b", "docs/b" } },
        .{},
    );
}

test "what both sides touch is a clash" {
    try expectMerge(
        &.{ .{ .path = "a", .change = .changed, .content = true }, .{ .path = "b", .change = .deleted }, .{ .path = "c1", .change = .moved, .was = "c" }, .{ .path = "d", .change = .changed, .content = true } },
        &.{ .{ .path = "a", .change = .changed, .content = true }, .{ .path = "b", .change = .changed, .content = true }, .{ .path = "c2", .change = .moved, .was = "c" }, .{ .path = "d", .change = .deleted } },
        &.{ .{ "a", "a" }, .{ "b", "gone" }, .{ "c", "c1" }, .{ "d", "d" } },
        .{ .clash = &.{
            .{ .reasons = &.{.content}, .kind = .file, .base = "a", .own = "a", .their = "a" },
            .{ .reasons = &.{.deleted_by_own}, .kind = .file, .base = "b", .own = null, .their = "b" },
            .{ .reasons = &.{.moved}, .kind = .file, .base = "c", .own = "c1", .their = "c2" },
            .{ .reasons = &.{.deleted_by_their}, .kind = .file, .base = "d", .own = "d", .their = null },
        } },
    );
}

test "a deleted folder stays when the other side put something into it" {
    const deleted: []const Change = &.{ .{ .path = "docs", .change = .deleted, .kind = .folder }, .{ .path = "docs/a", .change = .deleted } };
    const added: []const Change = &.{.{ .path = "docs/b", .change = .added }};
    const result: []const [2][]const u8 = &.{ .{ "docs", "docs" }, .{ "docs/a", "gone" }, .{ "docs/b", "docs/b" } };
    try expectMerge(deleted, added, result, .{ .revived = true });
    try expectMerge(added, deleted, result, .{ .revived = true });
}

test "both sides make the same folder" {
    const folder: Change = .{ .path = "docs", .change = .added, .kind = .folder };
    try expectMerge(
        &.{ folder, .{ .path = "docs/a", .change = .added } },
        &.{ folder, .{ .path = "docs/b", .change = .added }, .{ .path = "docs/c", .change = .moved, .was = "c" } },
        &.{ .{ "docs/a", "docs/a" }, .{ "docs/b", "docs/b" }, .{ "c", "docs/c" } },
        // Their attributes cannot be compared here
        .{ .clash = &.{.{ .reasons = &.{.attributes}, .kind = .folder, .base = null, .own = "docs", .their = "docs" }} },
    );
}

test "a folder goes into the one that has its name" {
    const renamed: []const Change = &.{.{ .path = "lib", .change = .moved, .was = "utils", .kind = .folder }};
    const made: []const Change = &.{ .{ .path = "lib", .change = .added, .kind = .folder }, .{ .path = "lib/new", .change = .added }, .{ .path = "lib/b", .change = .moved, .was = "b" } };
    try expectMerge(renamed, made, &.{ .{ "utils", "lib" }, .{ "lib/new", "lib/new" }, .{ "b", "lib/b" } }, .{ .mixed = true });
    // One side renames the folder and the other makes a new one instead. As above, the
    // attributes cannot be compared here.
    const instead: []const Change = &.{ .{ .path = "lib", .change = .added, .kind = .folder }, .{ .path = "lib/new", .change = .added }, .{ .path = "utils", .change = .deleted, .kind = .folder }, .{ .path = "utils/a", .change = .deleted } };
    const filled: []const Change = &.{ .{ .path = "lib", .change = .moved, .was = "utils", .kind = .folder }, .{ .path = "lib/c", .change = .added } };
    try expectMerge(filled, instead, &.{ .{ "utils", "lib" }, .{ "utils/a", "gone" }, .{ "lib/new", "lib/new" }, .{ "lib/c", "lib/c" } }, .{ .clash = &.{
        .{ .reasons = &.{.attributes}, .kind = .folder, .base = "utils", .own = "lib", .their = "lib" },
    } });
    try expectMerge(instead, filled, &.{ .{ "utils/a", "gone" }, .{ "lib/new", "lib/new" }, .{ "lib/c", "lib/c" } }, .{ .revived = true, .clash = &.{
        .{ .reasons = &.{.attributes}, .kind = .folder, .base = null, .own = "lib", .their = "lib" },
    } });
    // When `own` has both folders, they stay
    try expectMerge(made, renamed, &.{ .{ "utils", "utils" }, .{ "lib/new", "lib/new" } }, .{ .clash = &.{
        .{ .reasons = &.{.name_taken}, .kind = .folder, .base = "utils", .own = "utils", .their = "lib" },
    } });
}

test "both sides move a file into a folder that both made" {
    const moved: []const Change = &.{ .{ .path = "src", .change = .added, .kind = .folder }, .{ .path = "src/a", .change = .moved, .was = "a" } };
    try expectMerge(moved, moved, &.{.{ "a", "src/a" }}, .{ .clash = &.{
        .{ .reasons = &.{.attributes}, .kind = .folder, .base = null, .own = "src", .their = "src" },
    } });
}

test "a name can only be used once" {
    // The new folder is left out with what is new in it. What was moved into it stays.
    try expectMerge(
        &.{.{ .path = "docs", .change = .added }},
        &.{ .{ .path = "docs", .change = .added, .kind = .folder }, .{ .path = "docs/a", .change = .added }, .{ .path = "docs/b", .change = .moved, .was = "b" } },
        &.{ .{ "docs", "docs" }, .{ "docs/a", "gone" }, .{ "b", "b" } },
        .{ .clash = &.{
            .{ .reasons = &.{.name_taken}, .kind = .file, .base = "b", .own = "b", .their = "docs/b" },
            .{ .reasons = &.{.name_taken}, .kind = .folder, .base = null, .own = null, .their = "docs" },
        } },
    );
}

test "folders moved into each other" {
    try expectMerge(
        &.{.{ .path = "b/a", .change = .moved, .was = "a", .kind = .folder }},
        &.{ .{ .path = "a/new", .change = .added, .kind = .folder }, .{ .path = "a/new/b", .change = .moved, .was = "b", .kind = .folder } },
        &.{ .{ "a", "b/a" }, .{ "b", "b" }, .{ "a/new", "b/a/new" } },
        .{ .clash = &.{.{ .reasons = &.{.circle}, .kind = .folder, .base = "b", .own = "b", .their = "a/new/b" }} },
    );
}
