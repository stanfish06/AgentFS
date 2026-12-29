//! What changed between two states of a view.
//!
//! btrfs compares two snapshots of a view by itself and answers with the steps that turn
//! the first into the second (`btrfs send`, here without the content of files). `Delta`
//! follows these steps and keeps for every file they touch where it was and where it is.
//! XFS builds the same list by following file identifiers across two reflinked trees.
//! Lists of single steps can be added up, also after their checkpoints were deleted.

const std = @import("std");
const linux = std.os.linux;
const btrfs = @import("btrfs.zig");
const sys = @import("sys.zig");
const xfs = @import("xfs.zig");

const Allocator = std.mem.Allocator;

pub const Error = sys.Error || Allocator.Error || error{
    /// The list does not fit the state it claims to start from
    CorruptMetadata,
    /// A changed file has more names than btrfs reports
    TooManyLinks,
};

pub const Kind = enum { file, folder, link, other };

/// One line of a change list. Paths can hold any byte except zero.
pub const Change = struct {
    /// Where it is now, or where it was when it is gone. "." is the top folder.
    path: []const u8,
    change: enum { added, changed, moved, deleted },
    /// Where it was, if that is another path. In a moved folder this is the only difference.
    was: ?[]const u8 = null,
    kind: Kind = .file,
    content: bool = false,
    /// Owner, permissions or extended attributes
    attributes: bool = false,
};

const Place = struct {
    folder: *Node,
    name: []const u8,

    fn eql(a: Place, b: Place) bool {
        return a.folder == b.folder and std.mem.eql(u8, a.name, b.name);
    }
};

const Names = std.StringHashMapUnmanaged(*Node);

/// A file or folder that differs between the two states, or a folder on the way to one.
pub const Node = struct {
    /// Place in the first state. Null when it did not exist, and for the top folder.
    old: ?Place = null,
    /// Place in the second state. Null when it is gone, and for the top folder.
    new: ?Place = null,
    kind: ?Kind = null,
    content: bool = false,
    attributes: bool = false,
    old_names: Names = .empty,
    new_names: Names = .empty,
    /// Further names it got while btrfs moves it
    more: std.ArrayList(Place) = .empty,
    /// The same file in a list that this one is added to
    counterpart: ?*Node = null,

    fn isMoved(self: *const Node) bool {
        return !self.old.?.eql(self.new.?);
    }
};

pub const Delta = struct {
    arena: Allocator,
    root: *Node,
    /// Folders come before what was found in them
    nodes: std.ArrayList(*Node) = .empty,

    pub fn init(arena: Allocator) Allocator.Error!Delta {
        const root = try arena.create(Node);
        root.* = .{ .kind = .folder };
        return .{ .arena = arena, .root = root };
    }

    /// Compare two read-only snapshots of one view.
    pub fn compare(arena: Allocator, old: linux.fd_t, new: linux.fd_t) Error!Delta {
        if (try sys.filesystem(new) == .xfs) return XfsScan.compare(arena, old, new);
        var delta: Delta = try .init(arena);
        try readSteps(&delta, old, new);
        try delta.separateNames();
        try delta.inspect(old, new);
        try delta.matchReplaced();
        return delta;
    }

    /// Read a list that `list` made.
    pub fn parse(arena: Allocator, changes: []const Change) Error!Delta {
        var delta: Delta = try .init(arena);
        const nodes = try arena.alloc(*Node, changes.len);
        // First find everything where it was, then take away what moved, then place it
        for (changes, nodes) |change, *slot| {
            slot.* = if (change.change == .added)
                try delta.add(null, null)
            else
                try delta.find(change.was orelse change.path);
            slot.*.kind = change.kind;
            slot.*.content = change.content;
            slot.*.attributes = change.attributes;
        }
        for (changes, nodes) |change, node| switch (change.change) {
            .added, .changed => {},
            .moved, .deleted => try take(node),
        };
        const order = try arena.alloc(usize, changes.len);
        for (order, 0..) |*index, value| index.* = value;
        std.mem.sort(usize, order, changes, struct {
            fn before(all: []const Change, a: usize, b: usize) bool {
                return std.mem.countScalar(u8, all[a].path, '/') < std.mem.countScalar(u8, all[b].path, '/');
            }
        }.before);
        for (order) |index| switch (changes[index].change) {
            .added, .moved => try delta.put(nodes[index], changes[index].path),
            .changed, .deleted => {},
        };
        return delta;
    }

    /// The changes, sorted by path.
    pub fn list(self: *const Delta) Error![]Change {
        var found: std.ArrayList(Change) = .empty;
        if (self.root.attributes) {
            try found.append(self.arena, .{ .path = ".", .change = .changed, .kind = .folder, .attributes = true });
        }
        for (self.nodes.items) |node| {
            if (node.old != null and node.new != null and !node.isMoved() and !node.content and !node.attributes) continue;
            var change: Change = .{
                .path = try pathOf(self.arena, node, if (node.new != null) .new else .old),
                .change = .changed,
                .kind = node.kind orelse .file,
                .content = node.content,
                .attributes = node.attributes,
            };
            if (node.old == null) {
                change.change = .added;
                change.content, change.attributes = .{ false, false };
            } else if (node.new == null) {
                change.change = .deleted;
                change.content, change.attributes = .{ false, false };
            } else {
                if (node.isMoved()) change.change = .moved;
                const was = try pathOf(self.arena, node, .old);
                if (!std.mem.eql(u8, was, change.path)) change.was = was;
            }
            try found.append(self.arena, change);
        }
        std.mem.sort(Change, found.items, {}, struct {
            fn before(_: void, a: Change, b: Change) bool {
                return std.mem.lessThan(u8, a.path, b.path);
            }
        }.before);
        return found.items;
    }

    /// Continue with the next list: from A to B and from B to C becomes from A to C.
    pub fn then(self: *Delta, next: *const Delta) Error!void {
        next.root.counterpart = self.root;
        self.root.attributes = self.root.attributes or next.root.attributes;
        for (next.nodes.items) |node| {
            // Folders come before what was in them, so the folder has its counterpart already
            node.counterpart = if (node.old) |place|
                try self.child(place.folder.counterpart.?, place.name)
            else
                try self.add(null, null);
        }
        for (next.nodes.items) |node| {
            const mine = node.counterpart.?;
            if (node.kind) |kind| mine.kind = kind;
            mine.content = mine.content or node.content;
            mine.attributes = mine.attributes or node.attributes;
            if (node.old != null) try take(mine);
        }
        for (next.nodes.items) |node| if (node.new) |place| {
            const name = try self.arena.dupe(u8, place.name);
            try self.placeAt(node.counterpart.?, .{ .folder = place.folder.counterpart.?, .name = name });
        };
        try self.matchReplaced();
    }

    /// Drop what is the same in both states after all, such as a file that was changed and
    /// changed back. `old` and `new` are the first and the last state.
    pub fn settle(self: *Delta, gpa: Allocator, old: linux.fd_t, new: linux.fd_t) Error!void {
        var scratch: std.heap.ArenaAllocator = .init(gpa);
        defer scratch.deinit();
        const arena = scratch.allocator();
        for (self.nodes.items) |node| {
            if (node.old == null or node.new == null) continue;
            if (!node.content and !node.attributes) continue;
            defer _ = scratch.reset(.{ .retain_with_limit = 1024 * 1024 });
            const before = try open(arena, old, node, .old);
            defer before.close();
            const after = try open(arena, new, node, .new);
            defer after.close();
            if (node.content and try sys.sameContent(arena, before.folder, before.name, after.folder, after.name)) node.content = false;
            if (node.attributes and try sys.sameAttributes(arena, before.folder, before.name, after.folder, after.name)) node.attributes = false;
        }
    }

    // --- places ---

    fn add(self: *Delta, old: ?Place, new: ?Place) Error!*Node {
        const node = try self.arena.create(Node);
        node.* = .{ .old = old, .new = new };
        try self.nodes.append(self.arena, node);
        return node;
    }

    /// What has this name in a folder now. When nothing was said about it so far, it is
    /// where it always was.
    fn child(self: *Delta, folder: *Node, name: []const u8) Error!*Node {
        if (folder.new_names.get(name)) |node| return node;
        // A new folder holds nothing that is not listed, and neither does a name given up
        if (folder != self.root and folder.old == null) return error.CorruptMetadata;
        if (folder.old_names.contains(name)) return error.CorruptMetadata;
        const place: Place = .{ .folder = folder, .name = try self.arena.dupe(u8, name) };
        const node = try self.add(place, place);
        try folder.old_names.put(self.arena, place.name, node);
        try folder.new_names.put(self.arena, place.name, node);
        return node;
    }

    fn find(self: *Delta, path: []const u8) Error!*Node {
        if (std.mem.eql(u8, path, ".")) return self.root;
        var node = self.root;
        var parts = std.mem.tokenizeScalar(u8, path, '/');
        while (parts.next()) |part| node = try self.child(node, part);
        return node;
    }

    fn placeOf(self: *Delta, path: []const u8) Error!Place {
        const slash = std.mem.findScalarLast(u8, path, '/');
        return .{
            .folder = if (slash) |at| try self.find(path[0..at]) else self.root,
            .name = try self.arena.dupe(u8, if (slash) |at| path[at + 1 ..] else path),
        };
    }

    fn placeAt(self: *Delta, node: *Node, place: Place) Error!void {
        const entry = try place.folder.new_names.getOrPut(self.arena, place.name);
        if (entry.found_existing) return error.CorruptMetadata;
        entry.value_ptr.* = node;
        node.new = place;
    }

    fn put(self: *Delta, node: *Node, path: []const u8) Error!void {
        try self.placeAt(node, try self.placeOf(path));
    }

    /// Take a node out of the folder it is in.
    fn take(node: *Node) Error!void {
        const place = node.new orelse return error.CorruptMetadata;
        _ = place.folder.new_names.remove(place.name);
        node.new = null;
    }

    // --- the steps of btrfs ---

    fn follow(self: *Delta, step: Step) Error!void {
        switch (step.command) {
            .mkfile, .mkdir, .mknod, .mkfifo, .mksock, .symlink => {
                const node = try self.add(null, null);
                node.kind = switch (step.command) {
                    .mkfile => .file,
                    .mkdir => .folder,
                    .symlink => .link,
                    else => .other,
                };
                try self.put(node, step.path);
            },
            .link => {
                // btrfs moves a file by adding the new name and removing the old one later
                const node = try self.find(step.link);
                const place = try self.placeOf(step.path);
                try place.folder.new_names.put(self.arena, place.name, node);
                try node.more.append(self.arena, place);
            },
            .rename => {
                const node = try self.find(step.path);
                const from = try self.placeOf(step.path);
                const to = try self.placeOf(step.to);
                _ = from.folder.new_names.remove(from.name);
                try to.folder.new_names.put(self.arena, to.name, node);
                if (node.new.?.eql(from)) {
                    node.new = to;
                } else for (node.more.items) |*place| {
                    if (place.eql(from)) place.* = to;
                }
            },
            .unlink, .rmdir => {
                const node = try self.find(step.path);
                const from = try self.placeOf(step.path);
                _ = from.folder.new_names.remove(from.name);
                if (node.new.?.eql(from)) {
                    node.new = if (node.more.items.len > 0) node.more.orderedRemove(0) else null;
                } else for (node.more.items, 0..) |place, index| {
                    if (!place.eql(from)) continue;
                    _ = node.more.orderedRemove(index);
                    break;
                }
            },
            .write, .clone, .truncate, .update_extent => (try self.find(step.path)).content = true,
            .chmod, .chown, .set_xattr, .remove_xattr => {
                // Ours, on the top folder
                if (std.mem.startsWith(u8, step.attribute, "trusted.")) return;
                (try self.find(step.path)).attributes = true;
            },
            else => {},
        }
    }

    /// Count a file that got a second name as two files.
    fn separateNames(self: *Delta) Error!void {
        var index: usize = 0;
        while (index < self.nodes.items.len) : (index += 1) {
            const node = self.nodes.items[index];
            for (node.more.items) |place| {
                const other = try self.add(null, place);
                other.kind = .file;
                place.folder.new_names.putAssumeCapacity(place.name, other);
            }
            node.more = .empty;
        }
    }

    /// Look up what the steps leave open: the kind of the files that existed before, and
    /// the further names of a file whose content or attributes changed.
    fn inspect(self: *Delta, old: linux.fd_t, new: linux.fd_t) Error!void {
        var index: usize = 0;
        while (index < self.nodes.items.len) : (index += 1) {
            const node = self.nodes.items[index];
            if (node.old == null) continue;
            if (node.new != null and !node.isMoved() and !node.content and !node.attributes) continue;
            const side: Side = if (node.new != null) .new else .old;
            const opened = try open(self.arena, if (side == .new) new else old, node, side);
            defer opened.close();
            const found = sys.stat(opened.folder, opened.name) catch |err| {
                if (err != error.NotFound or side == .old) return err;
                // A deleted folder that held a subvolume. btrfs does not finish deleting it
                // in its steps and leaves it in the top folder under a name of its own.
                try take(node);
                node.kind = .folder;
                continue;
            };
            node.kind = kindOf(found.mode);
            if (side == .old or node.kind != .file or found.links < 2) continue;
            if (!node.content and !node.attributes) continue;
            const names = try btrfs.namesOf(self.arena, new, found.inode);
            if (names.len < found.links) return error.TooManyLinks;
            for (names) |path| {
                const other = try self.find(path);
                other.kind = .file;
                other.content = other.content or node.content;
                other.attributes = other.attributes or node.attributes;
            }
        }
    }

    /// A file deleted and made again under the same name is the same file with new content.
    /// Editors save like this, and a link gets a new target in no other way. Goes from the
    /// top down, so the folders match first.
    fn matchReplaced(self: *Delta) Error!void {
        var added: std.ArrayList(*Node) = .empty;
        for (self.nodes.items) |node| {
            if (node.old == null and node.new != null) try added.append(self.arena, node);
        }
        std.mem.sort(*Node, added.items, {}, struct {
            fn before(_: void, a: *Node, b: *Node) bool {
                return depthOf(a) < depthOf(b);
            }
        }.before);
        for (added.items) |node| {
            const place = node.new.?;
            const before = place.folder.old_names.get(place.name) orelse continue;
            if (before.new != null or before.kind != node.kind) continue;
            before.new = place;
            before.content = node.kind != .folder;
            before.attributes = true;
            place.folder.new_names.putAssumeCapacity(place.name, before);
            // What is in the new folder is now in the old one
            var names = node.new_names.iterator();
            while (names.next()) |entry| {
                entry.value_ptr.*.new = .{ .folder = before, .name = entry.key_ptr.* };
                try before.new_names.put(self.arena, entry.key_ptr.*, entry.value_ptr.*);
            }
            node.new = null;
        }
        // Nothing is left of what was made and deleted again
        var kept: usize = 0;
        for (self.nodes.items) |node| {
            if (node.old == null and node.new == null) continue;
            self.nodes.items[kept] = node;
            kept += 1;
        }
        self.nodes.shrinkRetainingCapacity(kept);
    }
};

/// XFS reflinks have different inode numbers even for unchanged files. First
/// index the old names by their original file identifier. While walking the new
/// tree match names that stayed in the same folder before pairing moved links.
const XfsScan = struct {
    delta: Delta,
    identities: std.StringHashMapUnmanaged(Links) = .empty,
    moved: std.ArrayList(struct { links: *Links, place: Place, kind: Kind }) = .empty,

    const Links = struct {
        first: ?*Node,
        others: std.AutoArrayHashMapUnmanaged(*Node, void) = .empty,

        fn takeNamed(self: *Links, node: *Node) bool {
            if (node != self.first) return self.others.swapRemove(node);
            self.first = null;
            return true;
        }

        fn next(self: *Links) ?*Node {
            if (self.first) |first| {
                self.first = null;
                return first;
            }
            return if (self.others.pop()) |pair| pair.key else null;
        }
    };

    fn compare(arena: Allocator, old: linux.fd_t, new: linux.fd_t) Error!Delta {
        // Only the changed paths escape this comparison, including during a
        // rebase that takes several rounds of snapshots.
        var scratch: std.heap.ArenaAllocator = .init(std.heap.smp_allocator);
        defer scratch.deinit();
        var scan: XfsScan = .{ .delta = try .init(scratch.allocator()) };
        try scan.walk(old, .old);
        try scan.walk(new, .new);
        for (scan.moved.items) |entry| {
            _ = try scan.place(entry.links.next(), entry.place, entry.kind);
        }
        scan.delta.root.attributes = !try sys.sameAttributes(std.heap.smp_allocator, old, ".", new, ".");
        // Check unchanged identities before pairing replacements. The step log
        // records replacing a file or link even with identical bytes. A diff
        // or merge settles those replacements against its actual base later.
        try scan.delta.settle(std.heap.smp_allocator, old, new);
        try scan.delta.matchReplaced();
        return .parse(arena, try scan.delta.list());
    }

    fn walk(self: *XfsScan, root: linux.fd_t, side: Side) Error!void {
        const arena = self.delta.arena;
        var pending: std.ArrayList(*Node) = .empty;
        try pending.append(arena, self.delta.root);
        while (pending.pop()) |parent| {
            const folder = try sys.openBeneath(root, try pathOf(arena, parent, side));
            defer sys.close(folder);
            for (try sys.list(arena, folder)) |entry| {
                const kind = kindOf((try sys.stat(folder, entry.name)).mode);
                const place_in: Place = .{ .folder = parent, .name = entry.name };
                var origin: xfs.Identity = .{};
                const id = try origin.read(folder, entry.name) orelse return error.CorruptMetadata;
                const node = switch (side) {
                    .old => try self.index(id, place_in, kind),
                    .new => try self.match(id, place_in, kind) orelse continue,
                };
                if (kind == .folder) try pending.append(arena, node);
            }
        }
    }

    fn index(self: *XfsScan, id: []const u8, before: Place, kind: Kind) Error!*Node {
        const arena = self.delta.arena;
        const node = try self.delta.add(before, null);
        node.kind = kind;
        try before.folder.old_names.put(arena, before.name, node);
        const slot = try self.identities.getOrPut(arena, id);
        if (slot.found_existing) {
            if (kind == .folder) return error.CorruptMetadata;
            try slot.value_ptr.others.put(arena, node, {});
        } else {
            slot.key_ptr.* = try arena.dupe(u8, id);
            slot.value_ptr.* = .{ .first = node };
        }
        return node;
    }

    fn match(self: *XfsScan, id: []const u8, here: Place, kind: Kind) Error!?*Node {
        const links = self.identities.getPtr(id) orelse return try self.place(null, here, kind);
        // A directory has only one name. Its identity must be settled before
        // matching children, even when it moved.
        if (kind == .folder) return try self.place(links.next() orelse return error.CorruptMetadata, here, kind);
        if (here.folder.old_names.get(here.name)) |same| {
            if (links.takeNamed(same)) return try self.place(same, here, kind);
        }
        try self.moved.append(self.delta.arena, .{ .links = links, .place = here, .kind = kind });
        return null;
    }

    fn place(self: *XfsScan, before: ?*Node, here: Place, kind: Kind) Error!*Node {
        const node = before orelse try self.delta.add(null, null);
        if (node.kind != null and node.kind != kind) return error.CorruptMetadata;
        node.kind = kind;
        node.content = kind != .folder;
        node.attributes = true;
        try self.delta.placeAt(node, here);
        return node;
    }
};

pub const Side = enum { old, new };

fn placeOn(node: *const Node, side: Side) ?Place {
    return switch (side) {
        .old => node.old,
        .new => node.new,
    };
}

fn depthOf(node: *const Node) usize {
    var depth: usize = 0;
    var place = node.new;
    while (place) |here| : (place = here.folder.new) depth += 1;
    return depth;
}

pub fn pathOf(arena: Allocator, node: *const Node, side: Side) Error![:0]const u8 {
    var length: usize = 0;
    var place = placeOn(node, side);
    if (place == null) return ".";
    while (place) |here| : (place = placeOn(here.folder, side)) length += here.name.len + 1;
    const path = try arena.allocSentinel(u8, length - 1, 0);
    place = placeOn(node, side);
    var end = path.len;
    while (place) |here| : (place = placeOn(here.folder, side)) {
        end -= here.name.len;
        @memcpy(path[end..][0..here.name.len], here.name);
        if (end == 0) break;
        end -= 1;
        path[end] = '/';
    }
    return path;
}

const Opened = struct {
    folder: linux.fd_t,
    name: [:0]const u8,

    fn close(self: Opened) void {
        sys.close(self.folder);
    }
};

/// Open the folder that holds a node, without following links.
fn open(arena: Allocator, root: linux.fd_t, node: *const Node, side: Side) Error!Opened {
    const path = try pathOf(arena, node, side);
    const split = std.mem.findScalarLast(u8, path, '/') orelse
        return .{ .folder = try sys.openBeneath(root, "."), .name = path };
    return .{
        .folder = try sys.openBeneath(root, try arena.dupeSentinel(u8, path[0..split], 0)),
        .name = path[split + 1 ..],
    };
}

pub fn kindOf(mode: u16) Kind {
    return switch (mode & linux.S.IFMT) {
        linux.S.IFREG => .file,
        linux.S.IFDIR => .folder,
        linux.S.IFLNK => .link,
        else => .other,
    };
}

// --- the send stream ---

/// enum btrfs_send_cmd in fs/btrfs/send.h
const Command = enum(u16) {
    mkfile = 3,
    mkdir = 4,
    mknod = 5,
    mkfifo = 6,
    mksock = 7,
    symlink = 8,
    rename = 9,
    link = 10,
    unlink = 11,
    rmdir = 12,
    set_xattr = 13,
    remove_xattr = 14,
    write = 15,
    clone = 16,
    truncate = 17,
    chmod = 18,
    chown = 19,
    update_extent = 22,
    _,
};

/// The attributes used here of enum btrfs_send_attr in fs/btrfs/send.h
const Attribute = enum(u16) { xattr_name = 13, path = 15, path_to = 16, path_link = 17, _ };

const Step = struct {
    command: Command,
    path: []const u8 = "",
    to: []const u8 = "",
    link: []const u8 = "",
    attribute: []const u8 = "",
};

/// Magic and version at the start of the stream
const header_size = 17;

const Stream = struct {
    pipe: linux.fd_t,
    /// A command takes at most 64 KiB
    buffer: []u8,
    start: usize = 0,
    end: usize = 0,

    /// The next bytes, valid until the next call. Null at the end of the stream.
    fn read(self: *Stream, count: usize) Error!?[]const u8 {
        if (self.buffer.len - self.start < count) {
            std.mem.copyForwards(u8, self.buffer, self.buffer[self.start..self.end]);
            self.end -= self.start;
            self.start = 0;
        }
        while (self.end - self.start < count) {
            const free = self.buffer[self.end..];
            const got = try sys.check(linux.read(self.pipe, free.ptr, free.len));
            if (got == 0) return null;
            self.end += got;
        }
        defer self.start += count;
        return self.buffer[self.start..][0..count];
    }

    fn next(self: *Stream) Error!?Step {
        const header = try self.read(10) orelse return null;
        const length = std.mem.readInt(u32, header[0..4], .little);
        var step: Step = .{ .command = @fromBackingInt(std.mem.readInt(u16, header[4..6], .little)) };
        if (length > self.buffer.len) return error.Unexpected;
        const body = try self.read(length) orelse return null;
        var at: usize = 0;
        while (at + 4 <= body.len) {
            const attribute: Attribute = @fromBackingInt(std.mem.readInt(u16, body[at..][0..2], .little));
            const size = std.mem.readInt(u16, body[at + 2 ..][0..2], .little);
            at += 4;
            if (at + size > body.len) return error.Unexpected;
            const value = body[at..][0..size];
            at += size;
            switch (attribute) {
                .path => step.path = value,
                .path_to => step.to = value,
                .path_link => step.link = value,
                .xattr_name => step.attribute = value,
                _ => {},
            }
        }
        return step;
    }
};

const Sender = struct {
    new: linux.fd_t,
    old_tree: u64,
    pipe: linux.fd_t,
    result: sys.Error!void = {},

    fn run(self: *Sender) void {
        self.result = btrfs.sendSteps(self.new, self.old_tree, self.pipe);
        sys.close(self.pipe);
    }
};

/// Let btrfs write its steps into a pipe on a thread of its own and follow them here.
fn readSteps(delta: *Delta, old: linux.fd_t, new: linux.fd_t) Error!void {
    var pipe: [2]linux.fd_t = undefined;
    _ = try sys.check(linux.pipe2(&pipe, .{ .CLOEXEC = true }));
    defer sys.close(pipe[0]);
    _ = linux.fcntl(pipe[0], linux.F.SETPIPE_SZ, 1024 * 1024);
    var sender: Sender = .{
        .new = new,
        .old_tree = btrfs.treeOf(old) catch |err| {
            sys.close(pipe[1]);
            return err;
        },
        .pipe = pipe[1],
    };
    const thread = std.Thread.spawn(.{ .stack_size = 256 * 1024 }, Sender.run, .{&sender}) catch {
        sys.close(pipe[1]);
        return error.OutOfMemory;
    };
    var stream: Stream = .{ .pipe = pipe[0], .buffer = try delta.arena.alloc(u8, 256 * 1024) };
    const followed = followAll(delta, &stream);
    // Read to the end in any case: without a reader the kernel would send SIGPIPE
    while ((sys.check(linux.read(pipe[0], stream.buffer.ptr, stream.buffer.len)) catch 0) > 0) {}
    thread.join();
    try sender.result;
    try followed;
}

fn followAll(delta: *Delta, stream: *Stream) Error!void {
    _ = try stream.read(header_size);
    while (try stream.next()) |step| try delta.follow(step);
}

fn expectList(delta: *const Delta, expected: []const Change) !void {
    try std.testing.expectEqualDeep(expected, @as([]const Change, try delta.list()));
}

test "a list read back is the same list" {
    var scratch: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer scratch.deinit();
    const list = [_]Change{
        .{ .path = ".", .change = .changed, .kind = .folder, .attributes = true },
        // Two files that swapped places
        .{ .path = "a", .change = .moved, .was = "b" },
        .{ .path = "b", .change = .moved, .was = "a", .content = true },
        .{ .path = "new", .change = .added, .kind = .folder },
        .{ .path = "new/inside", .change = .moved, .was = "old/inside" },
        .{ .path = "old", .change = .deleted, .kind = .folder },
    };
    const delta: Delta = try .parse(scratch.allocator(), &list);
    try expectList(&delta, &list);
}

test "lists of two steps add up" {
    var scratch: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer scratch.deinit();
    const arena = scratch.allocator();
    var sum: Delta = try .parse(arena, &.{
        .{ .path = "docs", .change = .moved, .was = "doc", .kind = .folder },
        .{ .path = "docs/draft", .change = .added },
        .{ .path = "docs/a", .change = .changed, .was = "doc/a", .content = true },
        .{ .path = "gone", .change = .deleted },
        .{ .path = "saved", .change = .deleted },
    });
    const second: Delta = try .parse(arena, &.{
        .{ .path = "a", .change = .moved, .was = "docs/a", .attributes = true },
        .{ .path = "docs/draft", .change = .deleted },
        .{ .path = "docs/b", .change = .changed, .content = true },
        .{ .path = "docs/new", .change = .added },
        .{ .path = "saved", .change = .added },
    });
    try sum.then(&second);
    try expectList(&sum, &.{
        .{ .path = "a", .change = .moved, .was = "doc/a", .content = true, .attributes = true },
        .{ .path = "docs", .change = .moved, .was = "doc", .kind = .folder },
        .{ .path = "docs/b", .change = .changed, .was = "doc/b", .content = true },
        .{ .path = "docs/new", .change = .added },
        .{ .path = "gone", .change = .deleted },
        // Deleted in one step and made again in the next
        .{ .path = "saved", .change = .changed, .content = true, .attributes = true },
    });
}

test "a list that does not fit is refused" {
    var scratch: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer scratch.deinit();
    const arena = scratch.allocator();
    var delta: Delta = try .parse(arena, &.{.{ .path = "a", .change = .deleted }});
    const next: Delta = try .parse(arena, &.{.{ .path = "a", .change = .changed, .content = true }});
    try std.testing.expectError(error.CorruptMetadata, delta.then(&next));
    try std.testing.expectError(error.CorruptMetadata, Delta.parse(arena, &.{
        .{ .path = "x", .change = .added },
        .{ .path = "x", .change = .added },
    }));
}

test "XFS pairs surviving hardlink names before assigning a rename" {
    var scratch: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer scratch.deinit();
    var scan: XfsScan = .{ .delta = try .init(scratch.allocator()) };
    const parent = scan.delta.root;
    _ = try scan.index("identifier", .{ .folder = parent, .name = "kept" }, .file);
    _ = try scan.index("identifier", .{ .folder = parent, .name = "old" }, .file);
    // Directory entry order need not put surviving names first.
    try std.testing.expectEqual(null, try scan.match("identifier", .{ .folder = parent, .name = "new" }, .file));
    const kept = (try scan.match("identifier", .{ .folder = parent, .name = "kept" }, .file)).?;
    const moved = scan.moved.items[0];
    const renamed = try scan.place(moved.links.next(), moved.place, moved.kind);
    try std.testing.expectEqualStrings("kept", kept.old.?.name);
    try std.testing.expectEqualStrings("old", renamed.old.?.name);
    try std.testing.expectEqualStrings("new", renamed.new.?.name);
    try std.testing.expectEqual(null, moved.links.next());
}
