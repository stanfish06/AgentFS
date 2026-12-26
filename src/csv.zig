//! Merges two versions of a table such as a CSV file (D13).
//!
//! Finds out which columns and rows are the same in the three versions, and merges them cell by
//! cell. A row that nobody changed is copied as it is.

const std = @import("std");
const keys = @import("keys.zig");
const lists = @import("lists.zig");
const ordering = @import("order.zig");
const tree = @import("tree.zig");
const Allocator = std.mem.Allocator;
const Error = tree.Error;
const Places = ordering.Places;
const Side = ordering.Side;
const Three = ordering.Three;

/// Merge the texts `base`, `own` and `their` like `keys.merge`.
pub fn merge(arena: Allocator, versions: [3][]const u8, labels: [3][]const u8, out: *std.Io.Writer) !keys.Result {
    const tables = try readAll(arena, versions, labels, out) orelse return .unreadable;
    var merger: Merger = .{
        .arena = arena,
        .tables = .{ .base = &tables[0], .own = &tables[1], .their = &tables[2] },
        .labels = labels,
    };
    try merger.run();
    const made = if (merger.is_undecided) versions[1] else if (try merger.check()) merger.out.items else null;
    return merger.clashes.finish(out, made, versions[1]);
}

// --- reading ---

const Span = struct { from: usize, to: usize };

const Table = struct {
    text: []const u8,
    delimiter: u8,
    /// The byte order mark, when it has one
    mark: []const u8,
    /// The cells of the first row, and what they say
    header: []const []const u8,
    names: []const []const u8,
    /// All rows with the first one, without what ends their line
    rows: []const Span,
    /// After the first row, when there is something
    line_end: ?[]const u8,
    /// All line ends after the last row
    tail: []const u8,

    fn rowText(self: *const Table, row: usize) []const u8 {
        return self.text[self.rows[row].from..self.rows[row].to];
    }

    /// Put the cells of a row into `cells`, with their quotes.
    fn split(self: *const Table, row: usize, cells: [][]const u8) void {
        splitText(self.rowText(row), self.delimiter, cells);
    }
};

const byte_order_mark = "\u{feff}";
/// What can be between two cells. With as many of each in the headers, the first one is likely.
const delimiters = "\t;,|";

/// Read the versions with a delimiter that fits all of them, or say where the likely one does not.
fn readAll(arena: Allocator, versions: [3][]const u8, labels: [3][]const u8, out: *std.Io.Writer) !?[3]Table {
    var counts: [delimiters.len]usize = @splat(0);
    for (versions) |text| {
        var is_in_quotes = false;
        for (text) |letter| {
            if (letter == '"') is_in_quotes = !is_in_quotes;
            if (is_in_quotes) continue;
            if (letter == '\n') break;
            if (std.mem.findScalar(u8, delimiters, letter)) |index| counts[index] += 1;
        }
    }
    var trouble: ?struct { line: usize, label: []const u8 } = null;
    while (true) {
        const most = std.mem.findMax(usize, &counts);
        // A table with one column has none
        const delimiter = if (counts[most] > 0) delimiters[most] else if (trouble == null) ',' else break;
        counts[most] = 0;
        var tables: [3]Table = undefined;
        for (versions, &tables, labels) |text, *table, label| {
            var place: usize = 0;
            table.* = read(arena, text, delimiter, &place) catch |err| switch (err) {
                error.OutOfMemory, error.TooLarge => |other| return other,
                error.Unreadable => {
                    if (trouble == null) trouble = .{ .line = lineAt(text, place), .label = label };
                    break;
                },
            };
        } else return tables;
    }
    try out.print("merged by lines, because line {d} of {s} is not CSV that this can read\n", .{ trouble.?.line, trouble.?.label });
    return null;
}

/// Columns in a table. More is merged by lines.
const max_columns = 10_000;

/// `place` is where the row begins that it does not know.
fn read(arena: Allocator, text: []const u8, delimiter: u8, place: *usize) Error!Table {
    const mark = if (std.mem.startsWith(u8, text, byte_order_mark)) byte_order_mark else "";
    const body = std.mem.trimEnd(u8, text, "\r\n");
    var rows: std.ArrayList(Span) = .empty;
    var width: usize = 0;
    var at = mark.len;
    while (true) {
        place.* = at;
        const from = at;
        var count: usize = 1;
        at = try cellEnd(body, at, delimiter);
        while (at < body.len and body[at] == delimiter) : (count += 1) at = try cellEnd(body, at + 1, delimiter);
        if (rows.items.len == 0) width = count;
        if (width > max_columns) return error.TooLarge;
        if (at <= from or count != width) return error.Unreadable;
        try rows.append(arena, .{ .from = from, .to = at });
        if (at == body.len) break;
        at += if (body[at] == '\r') 2 else 1;
    }
    const top = rows.items[0];
    const header = try arena.alloc([]const u8, width);
    splitText(text[top.from..top.to], delimiter, header);
    const names = try arena.alloc([]const u8, width);
    for (names, header) |*name, cell| name.* = try valueOf(arena, cell);
    const end = text[top.to..];
    return .{
        .text = text,
        .delimiter = delimiter,
        .mark = mark,
        .header = header,
        .names = names,
        .rows = rows.items,
        .line_end = if (std.mem.startsWith(u8, end, "\r\n")) "\r\n" else if (end.len > 0) "\n" else null,
        .tail = text[body.len..],
    };
}

/// Where the cell ends that begins at `from`. One in quotes can have all characters, with two
/// quotes for each one of its own (RFC 4180).
fn cellEnd(text: []const u8, from: usize, delimiter: u8) error{Unreadable}!usize {
    var at = from;
    if (at < text.len and text[at] == '"') {
        at += 1;
        while (true) : (at += 2) {
            at = std.mem.findScalarPos(u8, text, at, '"') orelse return error.Unreadable;
            if (at + 1 == text.len or text[at + 1] != '"') break;
        }
        const rest = text[at + 1 ..];
        const is_end = rest.len == 0 or rest[0] == delimiter or rest[0] == '\n' or std.mem.startsWith(u8, rest, "\r\n");
        return if (is_end) at + 1 else error.Unreadable;
    }
    while (at < text.len and text[at] != delimiter and text[at] != '\n') at += 1;
    const has_return = at > from and at < text.len and text[at] == '\n' and text[at - 1] == '\r';
    return if (has_return) at - 1 else at;
}

/// For a row that `read` went over
fn splitText(row: []const u8, delimiter: u8, cells: [][]const u8) void {
    var at: usize = 0;
    for (cells) |*cell| {
        const end = cellEnd(row, at, delimiter) catch unreachable;
        cell.* = row[at..end];
        at = end + 1;
    }
}

/// What a cell says, without its quotes
fn valueOf(arena: Allocator, cell: []const u8) Allocator.Error![]const u8 {
    if (cell.len == 0 or cell[0] != '"') return cell;
    const inner = cell[1 .. cell.len - 1];
    return if (std.mem.find(u8, inner, "\"\"") == null) inner else std.mem.replaceOwned(u8, arena, inner, "\"\"", "\"");
}

fn isSameCell(arena: Allocator, a: []const u8, b: []const u8) Allocator.Error!bool {
    return std.mem.eql(u8, a, b) or std.mem.eql(u8, try valueOf(arena, a), try valueOf(arena, b));
}

/// Whether the first cell of a column looks like its name.
fn isName(cell: []const u8) bool {
    _ = std.fmt.parseFloat(f64, cell) catch return cell.len > 0;
    return false;
}

fn lineAt(text: []const u8, place: usize) usize {
    return 1 + std.mem.countScalar(u8, text[0..@min(place, text.len)], '\n');
}

// --- the same columns ---

/// Where a version has the columns of the start
const Columns = struct {
    /// For each column its number in the start
    in_base: []?usize,
    /// Whether the first row is surely one like the others, and not the names of the columns
    is_data: bool = false,
    /// Whether a column that tells the rows apart has its old name
    has_same_key: bool = true,

    /// Null when it is not clear where they are.
    fn find(arena: Allocator, base: *const Table, side: *const Table) Allocator.Error!?Columns {
        const self: Columns = .{ .in_base = try arena.alloc(?usize, side.names.len) };
        self.takeInOrder();
        if (hasSameNames(base, side)) return self;

        @memset(self.in_base, null);
        const old_places, const new_places = .{ try placesOf(arena, base.names), try placesOf(arena, side.names) };
        for (self.in_base, side.names) |*known, name| {
            if (new_places.get(name).? != null) known.* = old_places.get(name) orelse null;
        }
        const values: Values = try .init(arena, base, side);
        const is_found = try self.findRenamed(&values);
        const has_moved = for (self.in_base, 0..) |known, index| {
            if (known != null and known != index) break true;
        } else false;
        if (has_moved and base.names.len == side.names.len) switch (try values.whereMoved(self, base, side)) {
            .eq => return null,
            .gt => {},
            // Without names, a cell of the first row can have the value of another one before
            .lt => {
                self.takeInOrder();
                return .{ .in_base = self.in_base, .is_data = true };
            },
        };
        const is_data = for (self.in_base, 0..) |known, index| {
            if (known) |old| if (values.comesAgain(old, index)) break true;
        } else false;
        // Then a cell that is not like before says nothing about the column
        if (is_data and !has_moved and base.names.len == side.names.len) self.takeInOrder();
        for (self.in_base, side.names) |known, name| if (known == null) {
            for (base.names, is_found) |old_name, is_known| if (!is_known and std.mem.eql(u8, old_name, name)) return null;
        };
        const has_same_key = for (self.in_base, side.names) |known, name| {
            const old = known orelse continue;
            if (values.counts[old] == std.mem.max(usize, values.counts) and std.mem.eql(u8, name, base.names[old])) break true;
        } else false;
        return .{ .in_base = self.in_base, .is_data = is_data, .has_same_key = has_same_key };
    }

    /// Find columns with other names by their values. Returns which ones of the start are there.
    fn findRenamed(self: Columns, values: *const Values) Allocator.Error![]const bool {
        const is_found = try values.arena.alloc(bool, values.base.width);
        @memset(is_found, false);
        for (self.in_base) |known| if (known) |old| {
            is_found[old] = true;
        };
        // As far from a known column as before
        for (self.in_base, 0..) |*known, new| if (known.* == null) {
            for ([_]?usize{ self.placeFromLeft(new), self.placeFromRight(new, is_found.len) }) |place| {
                const old = place orelse continue;
                if (old >= is_found.len or is_found[old] or !try values.isSame(old, new, try values.findKey(self), true)) continue;
                known.*, is_found[old] = .{ old, true };
                break;
            }
        };
        // or at any other place
        const rows = @max(values.base.height(), values.side.height());
        if (std.mem.countScalar(bool, is_found, false) * std.mem.countScalar(?usize, self.in_base, null) * rows > Values.max_compared) return is_found;
        for (self.in_base, 0..) |*known, new| if (known.* == null) {
            for (is_found, 0..) |*is_known, old| {
                if (is_known.* or !try values.isSame(old, new, try values.findKey(self), false)) continue;
                known.*, is_known.* = .{ old, true };
                break;
            }
        };
        return is_found;
    }

    fn placeFromLeft(self: Columns, new: usize) ?usize {
        var distance: usize = 1;
        while (distance <= new) : (distance += 1) if (self.in_base[new - distance]) |old| return old + distance;
        return new;
    }

    fn placeFromRight(self: Columns, new: usize, width: usize) ?usize {
        for (self.in_base[new..], 0..) |known, distance| if (known) |old| return std.math.sub(usize, old, distance) catch null;
        return std.math.sub(usize, width + new, self.in_base.len) catch null;
    }

    fn takeInOrder(self: Columns) void {
        for (self.in_base, 0..) |*known, index| known.* = index;
    }

    /// Names that are the same in two versions for the same column
    fn nameAll(self: Columns, arena: Allocator, table: *const Table) Allocator.Error![]const []const u8 {
        const names = try arena.alloc([]const u8, self.in_base.len);
        var new: std.StringHashMapUnmanaged(usize) = .empty;
        for (names, self.in_base, table.names) |*name, known, own_name| {
            if (known) |old| {
                name.* = try std.fmt.allocPrint(arena, "{d}", .{old});
                continue;
            }
            const count = (try new.getOrPutValue(arena, own_name, 0)).value_ptr;
            count.* += 1;
            name.* = try std.fmt.allocPrint(arena, "new {d} {s}", .{ count.*, own_name });
        }
        return names;
    }
};

fn hasSameNames(a: *const Table, b: *const Table) bool {
    if (a.names.len != b.names.len) return false;
    for (a.names, b.names) |name, other| if (!std.mem.eql(u8, name, other)) return false;
    return true;
}

/// The place of each name, or null when it is there twice
fn placesOf(arena: Allocator, names: []const []const u8) Allocator.Error!std.StringHashMapUnmanaged(?usize) {
    var places: std.StringHashMapUnmanaged(?usize) = .empty;
    for (names, 0..) |name, index| {
        const known = try places.getOrPut(arena, name);
        known.value_ptr.* = if (known.found_existing) null else index;
    }
    return places;
}

/// The values of the start and of another version, to find out which columns are the same
const Values = struct {
    arena: Allocator,
    base: Grid,
    side: Grid,
    /// How many values each column of the start has
    counts: []const usize,
    /// For a column of the start whose place is known, how many of its values are still there
    kept: []?u64,

    /// Rows to look at in a version
    const max_rows = 2_000;
    /// Values to compare for columns that are at no known place
    const max_compared = 1_000_000;

    fn init(arena: Allocator, base: *const Table, side: *const Table) Allocator.Error!Values {
        const self: Values = .{
            .arena = arena,
            .base = try .init(arena, base),
            .side = try .init(arena, side),
            .counts = try arena.alloc(usize, base.names.len),
            .kept = try arena.alloc(?u64, base.names.len),
        };
        @memset(self.kept, null);
        for (@constCast(self.counts), 0..) |*count, column| {
            var seen: Counts = .empty;
            for (0..self.base.height()) |row| try seen.add(arena, self.base.at(row, column));
            count.* = seen.all.count();
        }
        return self;
    }

    const Grid = struct {
        width: usize,
        cells: []const tree.Hash,

        fn init(arena: Allocator, table: *const Table) Allocator.Error!Grid {
            const width = table.names.len;
            const cells = try arena.alloc(tree.Hash, @min(table.rows.len, max_rows) * width);
            const row = try arena.alloc([]const u8, width);
            for (cells, 0..) |*value, index| {
                if (index % width == 0) table.split(index / width, row);
                value.* = tree.hashOf('s', &.{try valueOf(arena, row[index % width])});
            }
            return .{ .width = width, .cells = cells };
        }

        fn at(self: Grid, row: usize, column: usize) tree.Hash {
            return self.cells[row * self.width + column];
        }

        /// The number of rows with the first one, which can have the names of the columns
        fn height(self: Grid) usize {
            return self.cells.len / self.width;
        }
    };

    /// Two columns in the rows of both versions that have the same key
    const Comparison = struct {
        rows: u64 = 0,
        same: u64 = 0,
        /// Pairs of a row in each version with the same value, whatever their keys are
        pairs: u64 = 0,
    };

    /// Compare the rows from `first` on. `key` is a column in each version that tells them apart.
    fn compare(self: *const Values, old: usize, new: usize, key: ?[2]usize, first: usize) Allocator.Error!Comparison {
        var rows: Counts = .empty;
        var same: Counts = .empty;
        var all: Counts = .empty;
        for (first..self.side.height()) |row| {
            const name, const value = .{ if (key) |both| self.side.at(row, both[1]) else 0, self.side.at(row, new) };
            try rows.add(self.arena, name);
            try same.add(self.arena, name *% 3 +% value);
            try all.add(self.arena, value);
        }
        var result: Comparison = .{};
        for (first..self.base.height()) |row| {
            const name, const value = .{ if (key) |both| self.base.at(row, both[0]) else 0, self.base.at(row, old) };
            result.rows += @intFromBool(rows.take(name));
            result.same += @intFromBool(same.take(name *% 3 +% value));
            result.pairs += all.get(value);
        }
        return result;
    }

    /// Compare how many values are where the names say, and how many are at the place of before.
    fn whereMoved(self: *const Values, columns: Columns, base: *const Table, side: *const Table) Allocator.Error!std.math.Order {
        const key = (try self.findKey(columns)).?;
        var moved: u64 = 0;
        var stayed: u64 = 0;
        for (columns.in_base, 0..) |known, index| {
            const old = known orelse continue;
            if (old == index) continue;
            // The name itself counts too, unless it is only a value
            const has_name = std.mem.eql(u8, base.names[old], side.names[index]) and isName(base.names[old]) and !self.comesAgain(old, index);
            moved += (try self.compare(old, index, key, 1)).same + @intFromBool(has_name);
            stayed += (try self.compare(old, old, .{ key[0], key[0] }, 0)).same;
        }
        return std.math.order(moved, stayed);
    }

    /// Whether two columns with other names are the same one.
    fn isSame(self: *const Values, old: usize, new: usize, key: ?[2]usize, is_same_place: bool) Allocator.Error!bool {
        if (is_same_place and old == new and self.base.width == self.side.width and self.comesAgain(old, new)) return true;
        const found = try self.compare(old, new, key, 1);
        if (is_same_place and found.same == found.rows) return found.rows > 0;
        // More than half of what is above chance. Two columns with `yes` and `no` have many
        // values in common, and are not the same.
        const all = @as(u64, self.base.height() - 1) * (self.side.height() - 1);
        return 2 * found.same * all > found.rows * (all + found.pairs);
    }

    /// Whether the first cell of a column comes again in it, which the name of a column does not.
    fn comesAgain(self: *const Values, old: usize, new: usize) bool {
        const empty = tree.hashOf('s', &.{""});
        for ([_]tree.Hash{ self.base.at(0, old), self.side.at(0, new) }) |first| {
            if (first == empty) continue;
            for (1..self.base.height()) |row| if (self.base.at(row, old) == first) return true;
            for (1..self.side.height()) |row| if (self.side.at(row, new) == first) return true;
        }
        return false;
    }

    /// Of the columns that both versions have, the one with the most values that are still there,
    /// by its place in each. One that did not move is better.
    fn findKey(self: *const Values, columns: Columns) Allocator.Error!?[2]usize {
        var most: u64 = 0;
        var has_stayed = false;
        var key: ?[2]usize = null;
        for (columns.in_base, 0..) |known, index| if (known) |old| {
            if (has_stayed and old != index) continue;
            const kept = self.kept[old] orelse try self.countKept(old, index);
            self.kept[old] = kept;
            if (key != null and kept <= most and has_stayed == (old == index)) continue;
            most, has_stayed, key = .{ kept, old == index, .{ old, index } };
        };
        return key;
    }

    fn countKept(self: *const Values, old: usize, new: usize) Allocator.Error!u64 {
        var left: std.AutoHashMapUnmanaged(tree.Hash, void) = .empty;
        for (1..self.base.height()) |row| try left.put(self.arena, self.base.at(row, old), {});
        var kept: u64 = 0;
        for (1..self.side.height()) |row| kept += @intFromBool(left.remove(self.side.at(row, new)));
        return kept;
    }
};

/// How often something is there
const Counts = struct {
    all: std.AutoHashMapUnmanaged(tree.Hash, u64),

    const empty: Counts = .{ .all = .empty };

    fn add(self: *Counts, arena: Allocator, value: tree.Hash) Allocator.Error!void {
        (try self.all.getOrPutValue(arena, value, 0)).value_ptr.* += 1;
    }

    fn get(self: *const Counts, value: tree.Hash) u64 {
        return self.all.get(value) orelse 0;
    }

    fn take(self: *Counts, value: tree.Hash) bool {
        const count = self.all.getPtr(value) orelse return false;
        if (count.* == 0) return false;
        count.* -= 1;
        return true;
    }
};

// --- the merge ---

const Merger = struct {
    arena: Allocator,
    tables: Three(*const Table),
    labels: [3][]const u8,
    /// All columns that a version has
    all: []const Places = &.{},
    /// The ones that all versions have
    common: []const Places = &.{},
    /// The columns of the result, and whether these are all of a version in its order
    columns: []const Places = &.{},
    is_whole: Three(bool) = .{ .base = false, .own = false, .their = false },
    /// The column that tells the rows apart
    key: ?Places = null,
    /// Whether the first row is not like the others, because it has the names
    has_header: bool = true,
    rows: []const Places = &.{},
    /// The cells of the rows it is at
    cells: Three([][]const u8) = .{ .base = &.{}, .own = &.{}, .their = &.{} },
    line_end: []const u8 = "",
    out: std.ArrayList(u8) = .empty,
    /// Where each row starts in it
    starts: std.ArrayList(usize) = .empty,
    clashes: keys.Clashes = .{},
    /// Whether there is no result, because the versions do not fit together at all
    is_undecided: bool = false,

    /// Cells to compare one by one. The rows before the first change and after the last one do
    /// not count.
    const max_cells = 2_000_000;

    fn run(self: *Merger) !void {
        const base, const own, const their = .{ self.tables.base, self.tables.own, self.tables.their };
        inline for (.{ "base", "own", "their" }) |side| {
            @field(self.cells, side) = try self.arena.alloc([]const u8, @field(self.tables, side).names.len);
        }
        if (!try self.findColumns()) {
            // By lines, a value could get into another column
            self.is_undecided = true;
            return self.clash("", "it is not clear which columns are the same", .{});
        }
        self.rows = try self.findRows() orelse {
            self.is_undecided = true;
            return;
        };
        self.columns = try self.pickColumns();
        inline for (.{ "base", "own", "their" }) |side| {
            const is_whole = for (self.columns, 0..) |column, index| {
                if (@field(column, side) != index) break false;
            } else self.columns.len == @field(self.tables, side).names.len;
            @field(self.is_whole, side) = is_whole;
        }
        const line_end = base.line_end orelse own.line_end orelse their.line_end orelse "\n";
        const their_end = their.line_end orelse line_end;
        self.line_end = if (std.mem.eql(u8, line_end, their_end)) own.line_end orelse line_end else their_end;
        try self.out.appendSlice(self.arena, if (std.mem.eql(u8, base.mark, their.mark)) own.mark else their.mark);
        if (self.has_header) try self.writeHeader();
        for (self.rows, 0..) |places, index| {
            if (index > 0) try self.out.appendSlice(self.arena, self.lineEndAfter(self.rows[index - 1])) else if (self.has_header) try self.out.appendSlice(self.arena, self.line_end);
            try self.starts.append(self.arena, self.out.items.len);
            try self.writeRow(places);
        }
        try self.out.appendSlice(self.arena, if (std.mem.eql(u8, base.tail, their.tail)) own.tail else their.tail);
    }

    fn cellOf(self: *const Merger, side: Side, column: Places, places: Places) ?[]const u8 {
        const index = column.get(side) orelse return null;
        return if (places.get(side) == null) null else self.cells.get(side)[index];
    }

    /// Split the rows at these places into cells.
    fn load(self: *Merger, places: Places) void {
        inline for (.{ "base", "own", "their" }) |side| {
            if (@field(places, side)) |row| @field(self.tables, side).split(row, @field(self.cells, side));
        }
    }

    // --- rows ---

    /// Find the rows of the result, or say why the versions do not fit together.
    fn findRows(self: *Merger) !?[]const Places {
        const base, const own, const their = .{ self.tables.base.rows.len, self.tables.own.rows.len, self.tables.their.rows.len };
        const most = @min(base, own, their);
        const start: usize = @intFromBool(self.has_header);
        var first = start;
        while (first < most and try self.isUnchanged(.{ .base = first, .own = first, .their = first })) first += 1;
        var last: usize = 0;
        while (last < most - first and try self.isUnchanged(.{ .base = base - last - 1, .own = own - last - 1, .their = their - last - 1 })) last += 1;

        const names = try self.columnNames();
        const documents: Three(tree.Document) = .{
            .base = try self.toList(.base, names, first, base - last),
            .own = try self.toList(.own, names, first, own - last),
            .their = try self.toList(.their, names, first, their - last),
        };
        const items = switch (try lists.nameItems(self.arena, try self.findKeys(names), .{
            .base = .{ .document = &documents.base, .items = documents.base.whole.value.entries },
            .own = .{ .document = &documents.own, .items = documents.own.whole.value.entries },
            .their = .{ .document = &documents.their, .items = documents.their.whole.value.entries },
        })) {
            .names => |known| known,
            .clash => |why| {
                try self.clash("", "{s}", .{try std.mem.replaceOwned(u8, self.arena, why, "item", "row")});
                return null;
            },
            .renumbered => |item| {
                try self.clash("", "{s}", .{try item.describe(self.arena, self.labels)});
                return null;
            },
        };
        if (items.key) |key| {
            for (names, self.common) |name, column| if (std.mem.eql(u8, name, key)) {
                self.key = column;
            };
        }
        const order = try ordering.find(self.arena, .{ .base = items.base, .own = items.own, .their = items.their }, false);
        if (order.is_clash) try self.clash("", "both sides changed the order of the rows", .{});

        var rows: std.ArrayList(Places) = .empty;
        for (start..first) |row| try rows.append(self.arena, .{ .base = row, .own = row, .their = row });
        for (order.all) |index| {
            var places = order.places.values()[index];
            inline for (.{ "base", "own", "their" }) |side| {
                if (@field(places, side)) |*row| row.* += first;
            }
            if (try self.keepsRow(places)) try rows.append(self.arena, places);
        }
        for (0..last) |row| try rows.append(self.arena, .{ .base = base - last + row, .own = own - last + row, .their = their - last + row });
        return rows.items;
    }

    /// Whether no version has another value in a column that all have.
    fn isUnchanged(self: *Merger, places: Places) !bool {
        const has_same_columns = for (self.all) |column| {
            if (column.base == null or column.own != column.base or column.their != column.base) break false;
        } else true;
        if (has_same_columns) {
            const text = self.tables.base.rowText(places.base.?);
            if (std.mem.eql(u8, text, self.tables.own.rowText(places.own.?)) and std.mem.eql(u8, text, self.tables.their.rowText(places.their.?))) return true;
        }
        self.load(places);
        for (self.common) |column| {
            const cell = self.cellOf(.base, column, places).?;
            if (!try isSameCell(self.arena, cell, self.cellOf(.own, column, places).?)) return false;
            if (!try isSameCell(self.arena, cell, self.cellOf(.their, column, places).?)) return false;
        }
        return true;
    }

    /// Names for the columns that all versions have, no two the same
    fn columnNames(self: *Merger) ![]const []const u8 {
        const names = try self.arena.alloc([]const u8, self.common.len);
        var seen: std.StringHashMapUnmanaged(void) = .empty;
        for (names, self.common) |*name, column| {
            name.* = self.tables.base.names[column.base.?];
            if (try seen.fetchPut(self.arena, name.*, {}) != null) name.* = try std.fmt.allocPrint(self.arena, "{s} in column {d}", .{ name.*, column.base.? + 1 });
        }
        return names;
    }

    /// The names of the columns that can tell the rows apart. The first column often does.
    fn findKeys(self: *Merger, names: []const []const u8) ![]const []const u8 {
        var found: std.ArrayList([]const u8) = .empty;
        for (lists.identities) |identity| {
            for (names) |name| if (std.ascii.eqlIgnoreCase(std.mem.trim(u8, name, " "), identity)) try found.append(self.arena, name);
        }
        for (names, self.common) |name, column| if (column.base == 0) try found.append(self.arena, name);
        return found.items;
    }

    /// Some rows of a version as a list of maps, with the columns that all versions have.
    fn toList(self: *Merger, side: Side, names: []const []const u8, from: usize, to: usize) !tree.Document {
        const table = self.tables.get(side);
        const width = self.common.len;
        if ((to - from) * width > max_cells) return error.TooLarge;
        const rows = try self.arena.alloc(tree.Entry, to - from);
        const cells = try self.arena.alloc(tree.Entry, rows.len * width);
        for (rows, from..) |*row, index| {
            table.split(index, self.cells.get(side));
            const entries = cells[(index - from) * width ..][0..width];
            var sum: tree.Sum = .{ .kind = .map };
            for (entries, names, self.common) |*entry, name, column| {
                const cell = self.cells.get(side)[column.get(side).?];
                const value = try valueOf(self.arena, cell);
                const start = @intFromPtr(cell.ptr) - @intFromPtr(table.text.ptr);
                // Without a text, an empty cell in quotes is no name either
                const node: tree.Node = .scalar(start, if (value.len == 0) start else start + cell.len, tree.hashOf('s', &.{value}));
                entry.* = asEntry(node);
                entry.name = name;
                sum.add(name, node.value);
            }
            const span = table.rows[index];
            row.* = asEntry(.{ .kind = .map, .start = span.from, .open = span.from, .close = span.to, .end = span.to, .value = sum.end(), .entries = entries });
        }
        const whole = asEntry(.{ .kind = .list, .start = 0, .open = 0, .close = table.text.len, .end = table.text.len, .value = 0, .entries = rows });
        return .{ .text = table.text, .whole = whole, .comments = &.{} };
    }

    fn asEntry(node: tree.Node) tree.Entry {
        return .{ .start = node.start, .key = node.start, .value = node, .stop = node.end, .rest = node.end, .end = node.end };
    }

    /// Whether a row is in the result. A side can have deleted it.
    fn keepsRow(self: *Merger, places: Places) !bool {
        if (places.own != null and places.their != null) return true;
        const side: Side = if (places.own != null) .own else if (places.their != null) .their else return false;
        if (places.base == null) return true;
        self.load(places);
        const is_same = for (self.all) |column| {
            const old = self.cellOf(.base, column, places) orelse continue;
            if (!try isSameCell(self.arena, old, self.cellOf(side, column, places) orelse continue)) break false;
        } else true;
        if (is_same) return false;
        const own_did, const their_did = if (side == .own) .{ "changed", "deleted" } else .{ "deleted", "changed" };
        try self.clash(try self.rowName(places), "{s} in {s}, {s} in {s}", .{ own_did, self.labels[1], their_did, self.labels[2] });
        return side == .own;
    }

    // --- columns ---

    /// Find out which columns are the same, and whether the first row has their names. False when
    /// that is not clear.
    fn findColumns(self: *Merger) !bool {
        const base, const own, const their = .{ self.tables.base, self.tables.own, self.tables.their };
        const sides: [2]Columns = .{
            try Columns.find(self.arena, base, own) orelse return false,
            try Columns.find(self.arena, base, their) orelse return false,
        };
        const order = try ordering.find(self.arena, .{
            .base = try (try Columns.find(self.arena, base, base)).?.nameAll(self.arena, base),
            .own = try sides[0].nameAll(self.arena, own),
            .their = try sides[1].nameAll(self.arena, their),
        }, false);
        const all = try self.arena.alloc(Places, order.all.len);
        for (all, order.all) |*column, index| column.* = order.places.values()[index];
        var common: std.ArrayList(Places) = .empty;
        for (all) |column| if (column.base != null and column.own != null and column.their != null) try common.append(self.arena, column);
        self.all, self.common = .{ all, common.items };
        if (common.items.len == 0) return false;
        if (order.is_clash) try self.clash("", "both sides changed the order of the columns", .{});

        // With another name in both sides, an old column looks like one that both replaced
        var replaced: std.AutoHashMapUnmanaged(usize, usize) = .empty;
        for (order.places.values(), order.replaced[0..order.places.count()]) |column, old| {
            if (old != null and column.own != null and column.their == null) try replaced.put(self.arena, old.?, column.own.?);
        }
        for (order.places.values(), order.replaced[0..order.places.count()]) |column, old| {
            if (old == null or column.their == null or column.own != null) continue;
            const new = replaced.get(old.?) orelse continue;
            const name = try self.columnName(.{ .base = old, .own = null, .their = null });
            try self.clash(name, "became {s} in {s}, {s} in {s}", .{ quote(own.header[new]), self.labels[1], quote(their.header[column.their.?]), self.labels[2] });
        }

        // When all have the same columns, a new name is a change in the first row
        if (sides[0].is_data or sides[1].is_data or common.items.len == all.len) {
            self.has_header = hasSameNames(base, own) and hasSameNames(base, their);
            return true;
        }
        for (sides, [_]*const Table{ own, their }) |columns, side| {
            var same: usize = 0;
            for (columns.in_base, side.names) |known, name| {
                if (known) |old| same += @intFromBool(std.mem.eql(u8, name, base.names[old]));
            }
            // With too many other names, it can be another row
            if (2 * same < @min(base.names.len, side.names.len) and !columns.has_same_key) return false;
        }
        return true;
    }

    /// Find the columns of the result. Rows of a side can have values in a column that the other
    /// side deleted.
    fn pickColumns(self: *Merger) ![]const Places {
        var kept: std.ArrayList(Places) = .empty;
        for (self.all) |column| {
            const base = column.base orelse {
                try kept.append(self.arena, column);
                continue;
            };
            const is_common = column.own != null and column.their != null;
            const side: Side = if (column.own != null) .own else if (column.their != null) .their else continue;
            const is_changed = is_common or !std.mem.eql(u8, self.tables.base.names[base], self.tables.get(side).names[column.get(side).?]) or for (self.rows) |places| {
                if (places.get(side) == null) continue;
                self.load(places);
                if (!try isSameCell(self.arena, self.cellOf(.base, column, places) orelse "", self.cellOf(side, column, places).?)) break true;
            } else false;
            if (!is_changed) continue;
            if (!is_common) {
                const own_did, const their_did = if (side == .own) .{ "changed", "deleted" } else .{ "deleted", "changed" };
                try self.clash(try self.columnName(column), "{s} in {s}, {s} in {s}", .{ own_did, self.labels[1], their_did, self.labels[2] });
                if (side == .their) continue;
            }
            try kept.append(self.arena, column);
        }
        return kept.items;
    }

    // --- the result ---

    fn writeHeader(self: *Merger) !void {
        for (self.columns, 0..) |column, index| {
            if (index > 0) try self.out.append(self.arena, self.tables.own.delimiter);
            const base = if (column.base) |place| self.tables.base.header[place] else null;
            const own = if (column.own) |place| self.tables.own.header[place] else null;
            const their = if (column.their) |place| self.tables.their.header[place] else null;
            const cell = if (own == null or their == null) own orelse their.? else try self.pick(base, own.?, their.?) orelse clash: {
                try self.clash(try self.columnName(column), "renamed to {s} in {s}, to {s} in {s}", .{ quote(own.?), self.labels[1], quote(their.?), self.labels[2] });
                break :clash own.?;
            };
            try self.out.appendSlice(self.arena, cell);
        }
    }

    fn writeRow(self: *Merger, places: Places) !void {
        if (self.wholeRow(places)) |text| return self.out.appendSlice(self.arena, text);
        self.load(places);
        const start = self.out.items.len;
        for (self.columns, 0..) |column, index| {
            if (index > 0) try self.out.append(self.arena, self.tables.own.delimiter);
            const own = self.cellOf(.own, column, places);
            const their = self.cellOf(.their, column, places);
            const cell = if (own == null or their == null) own orelse their orelse "" else try self.pick(self.cellOf(.base, column, places), own.?, their.?) orelse clash: {
                const path = try std.fmt.allocPrint(self.arena, "{s}.{s}", .{ try self.rowName(places), try self.columnName(column) });
                try self.clash(path, "{s} in {s}, {s} in {s}", .{ quote(own.?), self.labels[1], quote(their.?), self.labels[2] });
                break :clash own.?;
            };
            try self.out.appendSlice(self.arena, cell);
        }
        // An empty line would be no row
        if (self.out.items.len == start) try self.out.appendSlice(self.arena, "\"\"");
    }

    /// The text of a row that comes from one version
    fn wholeRow(self: *const Merger, places: Places) ?[]const u8 {
        const own = if (places.own) |row| self.tables.own.rowText(row) else null;
        const their = if (places.their) |row| self.tables.their.rowText(row) else null;
        if (own == null) return if (self.is_whole.their) their else null;
        if (their == null) return if (self.is_whole.own) own else null;
        if (!self.is_whole.own or !self.is_whole.their) return null;
        if (std.mem.eql(u8, own.?, their.?)) return own;
        if (!self.is_whole.base) return null;
        const base = self.tables.base.rowText(places.base orelse return null);
        if (std.mem.eql(u8, own.?, base)) return their;
        return if (std.mem.eql(u8, their.?, base)) own else null;
    }

    /// The cell for the result, or null when both sides changed it
    fn pick(self: *Merger, base: ?[]const u8, own: []const u8, their: []const u8) !?[]const u8 {
        if (std.mem.eql(u8, own, their)) return own;
        if (base) |old| {
            if (std.mem.eql(u8, own, old)) return their;
            if (std.mem.eql(u8, their, old)) return own;
        }
        // One of them can have other quotes and the same value
        if (try isSameCell(self.arena, own, their)) return own;
        const old = base orelse return null;
        if (try isSameCell(self.arena, own, old)) return their;
        return if (try isSameCell(self.arena, their, old)) own else null;
    }

    fn lineEndAfter(self: *const Merger, places: Places) []const u8 {
        const table, const row = if (places.own) |row| .{ self.tables.own, row } else .{ self.tables.their, places.their.? };
        if (row + 1 == table.rows.len) return self.line_end;
        const end = table.text[table.rows[row].to..table.rows[row + 1].from];
        return if (std.mem.eql(u8, end, table.line_end.?)) self.line_end else end;
    }

    // --- conflicts ---

    fn clash(self: *Merger, path: []const u8, comptime format: []const u8, values: anytype) !void {
        const said = self.clashes.add() orelse return;
        try said.print(self.arena, "{s}{s}" ++ format ++ "\n", .{ path, if (path.len > 0) ": " else "" } ++ values);
    }

    fn rowName(self: *Merger, places: Places) ![]const u8 {
        const side: Side = if (places.own != null) .own else .their;
        const row = places.get(side).?;
        if (self.key) |key| if (row > 0 and isName(self.tables.base.names[key.base.?])) {
            const name = self.tables.base.names[key.base.?];
            const value = try valueOf(self.arena, self.cellOf(side, key, places).?);
            const both = try std.fmt.allocPrint(self.arena, "{s}={s}", .{ name, value });
            return std.fmt.allocPrint(self.arena, "[{s}]", .{try tree.nameOf(self.arena, &.{both})});
        };
        const table = self.tables.get(side);
        return std.fmt.allocPrint(self.arena, "[line {d}]", .{lineAt(table.text, table.rows[row].from)});
    }

    /// The name that a column has in the start, or in the side that added it
    fn columnName(self: *Merger, column: Places) ![]const u8 {
        const side: Side = if (column.base != null) .base else if (column.own != null) .own else .their;
        const place = column.get(side).?;
        const name = self.tables.get(side).names[place];
        return if (isName(name)) tree.nameOf(self.arena, &.{name}) else std.fmt.allocPrint(self.arena, "column {d}", .{place + 1});
    }

    fn quote(cell: []const u8) []const u8 {
        if (cell.len == 0) return "nothing";
        return if (cell.len <= 60 and std.mem.findScalar(u8, cell, '\n') == null) cell else "a longer value";
    }

    // --- the check ---

    /// Whether the result reads as the rows that it was made of.
    fn check(self: *Merger) !bool {
        var place: usize = 0;
        const made = read(self.arena, self.out.items, self.tables.own.delimiter, &place) catch |err| return if (err == error.Unreadable) false else err;
        const first: usize = @intFromBool(self.has_header);
        if (made.names.len != self.columns.len or made.rows.len != first + self.starts.items.len) return false;
        for (made.rows[first..], self.starts.items) |row, start| if (row.from != start) return false;

        var names: std.StringHashMapUnmanaged(void) = .empty;
        for (made.names) |name| {
            if (try names.fetchPut(self.arena, name, {}) == null) continue;
            // One version can have the same name twice already
            if (countOf(self.tables.own.names, name) < 2 and countOf(self.tables.their.names, name) < 2) try self.clash("", "two columns would have the name {s}", .{quote(name)});
        }
        return true;
    }

    fn countOf(names: []const []const u8, name: []const u8) usize {
        var count: usize = 0;
        for (names) |each| count += @intFromBool(std.mem.eql(u8, each, name));
        return count;
    }
};

test "merge" {
    const table = "id,name,qty\n1,apple,3\n2,pear,5\n3,plum,7\n";
    const cases = [_]keys.Case{
        // Rows at one place, and cells next to each other
        .{ .base = table, .own = "id,name,qty\n1,apple,4\n2,pear,5\n3,plum,7\n4,fig,1\n", .their = "id,name,qty\n1,APPLE,3\n2,pear,5\n3,plum,7\n5,kiwi,2\n", .result = "id,name,qty\n1,APPLE,4\n2,pear,5\n3,plum,7\n4,fig,1\n5,kiwi,2\n" },
        // A new column has nothing in a new row of the other side
        .{ .base = table, .own = "id,color,name,qty\n1,red,apple,3\n2,,pear,5\n3,blue,plum,7\n", .their = "id,name,qty\n2,pear,5\n3,plum,7\n4,fig,1\n", .result = "id,color,name,qty\n2,,pear,5\n3,blue,plum,7\n4,,fig,1\n" },
        // Another name for a column, and another place for one
        .{ .base = table, .own = "id,name,count\n1,apple,3\n2,pear,5\n3,plum,7\n", .their = "id,qty,name\n1,3,apple\n2,6,pear\n3,7,plum\n", .result = "id,count,name\n1,3,apple\n2,6,pear\n3,7,plum\n" },
        .{ .base = table, .own = "id,name,qty\n1,apple,3\n2,pear,6\n3,plum,7\n", .their = "id,name,qty\n1,apple,3\n2,pear,\n", .result = "id,name,qty\n1,apple,3\n2,pear,6\n", .says = "[id=2].qty: 6 in own, nothing in their\n" },
        .{ .base = table, .own = "id,name\n1,apple\n2,pear\n3,plum\n", .their = "id,name,qty\n1,apple,3\n2,pear,6\n3,plum,7\n", .result = "id,name\n1,apple\n2,pear\n3,plum\n", .says = "qty: deleted in own, changed in their\n" },
        // Two columns with nearly the same values are not the same one
        .{ .base = "id,is_open\n1,no\n2,no\n3,yes\n4,no\n", .own = "id,is_new\n1,no\n2,yes\n3,no\n4,no\n", .their = "id,is_open\n1,yes\n2,no\n3,yes\n4,no\n", .result = "id,is_new\n1,no\n2,yes\n3,no\n4,no\n", .says = "is_open: deleted in own, changed in their\n" },
        // The first row is one like all others
        .{ .base = "a,open\nb,open\nc,open\n", .own = "a,done\nb,done\nc,open\n", .their = "z,open\na,open\nb,open\nc,lost\n", .result = "z,open\na,done\nb,done\nc,lost\n" },
        .{ .base = "a,1\nb,2\nc,3\n", .own = "b,1\nc,3\n", .their = "a,4\nb,2\nc,3\n", .result = "b,1\nc,3\n", .says = "[line 1]: deleted in own, changed in their\n" },
        // Other quotes say the same, and a quoted cell can have all characters
        .{ .base = "id,text\n1,a\n2,b\n", .own = "\"id\",\"text\"\n\"1\",\"a\"\n\"2\",\"b\"\n", .their = "id,text\n1,\"a, \"\"b\"\"\nc\"\n2,b\n", .result = "\"id\",\"text\"\n\"1\",\"a, \"\"b\"\"\nc\"\n\"2\",\"b\"\n" },
        // One side changed all line ends
        .{ .base = "a;b\n1;2\n", .own = "a;b\r\n1;2\r\n", .their = "a;b\n1;2\n3;4", .result = "a;b\r\n1;2\r\n3;4" },
        .{ .base = "a,b\r\n1,2", .own = "a,b", .their = "a,b\r\n1,2\r\n3,4", .result = "a,b\r\n3,4" },
        .{ .base = "a,b\n1,2\n", .own = "a,b\n1,2,3\n", .their = "a,b\n1,4\n", .says = "merged by lines, because line 2 of own is not CSV that this can read\n" },
    };
    for (cases) |case| try keys.expectMerge(.csv, case);
}
