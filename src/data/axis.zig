//! What the timeline's axis measures: frames, or a column of a source that only goes
//! one way. Places between two rows are spread evenly between their values; after the
//! last row nothing is known, and all share its place. Only places are: the values of
//! series are those of rows.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Alignment = @import("align.zig").Alignment;
const Window = @import("window.zig").Window;

/// Why a column can't be the axis. Rows are 0-based.
pub const Refusal = union(enum) {
    reading,
    no_unit,
    few,
    not_a_number: usize,
    turns: usize,
    constant,
    outside,

    pub fn write(r: Refusal, buf: []u8) []const u8 {
        return switch (r) {
            .reading => std.fmt.bufPrint(buf, "still being read", .{}),
            .no_unit => std.fmt.bufPrint(buf, "choose its time unit first", .{}),
            .few => std.fmt.bufPrint(buf, "too few rows", .{}),
            .not_a_number => |row| std.fmt.bufPrint(buf, "row {d} isn't a number", .{row + 1}),
            .turns => |row| std.fmt.bufPrint(buf, "turns back at row {d}", .{row + 1}),
            .constant => std.fmt.bufPrint(buf, "the same all through the trajectory", .{}),
            .outside => std.fmt.bufPrint(buf, "none of its rows are in the trajectory", .{}),
        } catch "";
    }
};

/// Whether values only go one way; they may stand still.
pub fn check(values: []const f64) ?Refusal {
    if (values.len < 2) return .few;
    var up = false;
    var down = false;
    for (values, 0..) |v, row| {
        if (!std.math.isFinite(v)) return .{ .not_a_number = row };
        if (row == 0) continue;
        const was = values[row - 1];
        if (v > was) up = true;
        if (v < was) down = true;
        if (up and down) return .{ .turns = row };
    }
    return null;
}

/// A column as the axis. Places go from 0 to the last frame's number, as frames would,
/// so that a `Window` works the same.
pub const Coordinate = struct {
    /// A copy, so that its source needn't be locked.
    values: []f64,
    at: Alignment,
    frames: usize,
    /// The first frame that has a row. Those before have no place.
    first: usize,
    /// Value at place 0, and how much a step of 1 is.
    start: f64,
    per: f64,

    pub const Result = union(enum) { ok: Coordinate, refused: Refusal };

    pub fn init(gpa: Allocator, values: []const f64, at: Alignment, frames: usize) error{OutOfMemory}!Result {
        const range = span(values, at, frames);
        if (range == .refused) return .{ .refused = range.refused };
        const ends = range.ends;
        return .{ .ok = .{
            .values = try gpa.dupe(f64, values),
            .at = at,
            .frames = frames,
            .first = ends.first,
            .start = ends.from,
            .per = (ends.to - ends.from) / @as(f64, @floatFromInt(frames - 1)),
        } };
    }

    pub fn deinit(c: *Coordinate, gpa: Allocator) void {
        gpa.free(c.values);
        c.* = undefined;
    }

    /// Why it can't be the axis, if so.
    pub fn refusal(values: []const f64, at: Alignment, frames: usize) ?Refusal {
        return switch (span(values, at, frames)) {
            .refused => |r| r,
            .ends => null,
        };
    }

    const Ends = struct { first: usize, from: f64, to: f64 };

    fn span(values: []const f64, at: Alignment, frames: usize) union(enum) { refused: Refusal, ends: Ends } {
        if (check(values)) |r| return .{ .refused = r };
        if (frames < 2) return .{ .refused = .outside };
        const first: usize = @intFromFloat(std.math.clamp(@ceil(at.offset), 0, 1e15));
        if (first >= frames) return .{ .refused = .outside };
        const from = valueIn(values, at, @floatFromInt(first)) orelse return .{ .refused = .outside };
        const to = valueIn(values, at, @floatFromInt(frames - 1)).?;
        if (from == to) return .{ .refused = .constant };
        return .{ .ends = .{ .first = first, .from = from, .to = to } };
    }

    fn valueIn(values: []const f64, at: Alignment, position: f64) ?f64 {
        const r = at.rowAt(position, values.len) orelse return null;
        if (r + 1 == values.len) return values[r];
        const t = std.math.clamp((position - at.frameOf(r)) / at.frames_per_row, 0, 1);
        if (t < 1e-9) return values[r];
        return values[r] + t * (values[r + 1] - values[r]);
    }

    pub fn valueOf(c: *const Coordinate, p: f64) f64 {
        return c.start + p * c.per;
    }

    pub fn placeOf(c: *const Coordinate, value: f64) f64 {
        return (value - c.start) / c.per;
    }

    /// The row a position among the frames is at: the last at or before it.
    pub fn row(c: *const Coordinate, position: f64) ?usize {
        return c.at.rowAt(position, c.values.len);
    }

    pub fn place(c: *const Coordinate, position: f64) ?f64 {
        return c.placeOf(c.valueAt(position) orelse return null);
    }

    /// Between two rows it is an estimate; see `isRow`.
    pub fn valueAt(c: *const Coordinate, position: f64) ?f64 {
        return valueIn(c.values, c.at, position);
    }

    /// Whether the value at a position is a row's.
    pub fn isRow(c: *const Coordinate, position: f64) bool {
        const r = c.row(position) orelse return false;
        return @abs(position - c.at.frameOf(r)) <= 1e-6 * @max(c.at.frames_per_row, 1);
    }

    /// The position among the frames that is at `p`, the first one if there are
    /// several; within the trajectory.
    pub fn positionAt(c: *const Coordinate, p: f64) f64 {
        const last: f64 = @floatFromInt(c.frames - 1);
        return std.math.clamp(c.positionFrom(p, false), @as(f64, @floatFromInt(c.first)), last);
    }

    /// How far it reaches past the trajectory's ends.
    pub fn beyond(c: *const Coordinate) [2]f64 {
        const last: f64 = @floatFromInt(c.frames - 1);
        return .{ @max(-c.placeOf(c.values[0]), 0), @max(c.placeOf(c.values[c.values.len - 1]) - last, 0) };
    }

    /// The first frame at `p` or after it, or, with `past`, after it.
    fn frameFrom(c: *const Coordinate, p: f64, past: bool) usize {
        var lo = c.first;
        var hi = c.frames;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            const at = c.place(@floatFromInt(mid)).?;
            if (at < p or (past and at == p)) lo = mid + 1 else hi = mid;
        }
        return lo;
    }

    /// The first frame at the place nearest to `p`.
    pub fn frameAt(c: *const Coordinate, p: f64) usize {
        const after = c.frameFrom(p, false);
        if (after == c.first) return after;
        const before = c.place(@floatFromInt(after - 1)).?;
        if (after < c.frames and c.place(@floatFromInt(after)).? - p < p - before) return after;
        return c.frameFrom(before, false);
    }

    /// The first position at `p` (with `past`, the last), or infinity if it is after
    /// the last row.
    fn positionFrom(c: *const Coordinate, p: f64, past: bool) f64 {
        var lo: usize = 0;
        var hi = c.values.len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            const at = c.placeOf(c.values[mid]);
            if (at < p or (past and at == p)) lo = mid + 1 else hi = mid;
        }
        if (lo == c.values.len) return std.math.inf(f64);
        if (lo == 0) return c.at.frameOf(0);
        const a = c.placeOf(c.values[lo - 1]);
        const b = c.placeOf(c.values[lo]);
        return c.at.frameOf(lo - 1) + (p - a) / (b - a) * c.at.frames_per_row;
    }
};

/// Where things are on screen.
pub const Axis = struct {
    window: Window,
    x0: f32,
    width: f32,
    /// Null = frames.
    coord: ?*const Coordinate = null,

    /// Of a position among the frames. Null if it has none on this axis.
    pub fn place(a: Axis, position: f64) ?f64 {
        return if (a.coord) |c| c.place(position) else position;
    }

    pub fn toX(a: Axis, position: f64) ?f32 {
        return a.window.toX(a.place(position) orelse return null, a.x0, a.width);
    }

    /// Where a frame is, if it is in view.
    pub fn xOf(a: Axis, frame: usize) ?f32 {
        const p = a.place(@floatFromInt(frame)) orelse return null;
        return if (a.window.containsAt(p)) a.window.toX(p, a.x0, a.width) else null;
    }

    /// The nearest of `n` frames.
    pub fn frameAt(a: Axis, px: f32, n: usize) usize {
        if (a.coord) |c| return c.frameAt(a.window.fromX(px, a.x0, a.width));
        return @min(a.window.frameAt(px, a.x0, a.width), n - 1);
    }

    /// The position among the frames at `px`.
    pub fn positionAt(a: Axis, px: f32) f64 {
        const p = a.window.fromX(px, a.x0, a.width);
        return if (a.coord) |c| c.positionAt(p) else p;
    }

    /// The frames in view, and those that lines going out of it lead to: [first, end).
    pub fn frames(a: Axis, n: usize) [2]usize {
        const c = a.coord orelse return a.window.frames(n);
        const first = c.frameFrom(a.window.lo, false);
        const end = c.frameFrom(a.window.hi, true);
        return .{ @max(first -| 1, c.first), @min(end + 1, n) };
    }

    /// The rows of a source in view, [first, end), from the one that holds at the left
    /// end on.
    pub fn rows(a: Axis, at: Alignment, count: usize) [2]usize {
        if (a.coord) |c| {
            const first = at.rowAt(c.positionFrom(a.window.lo, false), count) orelse 0;
            // Not to lose the last one to rounding.
            const end = at.rowsTo(c.positionFrom(a.window.hi, true) + 1e-6, count);
            return .{ first, @max(first, end) };
        }
        const first = at.rowAt(a.window.lo, count) orelse 0;
        return .{ first, @max(first, at.rowsTo(a.window.hi, count)) };
    }

    /// The first of `count` rows that is at `px` or right of it.
    pub fn rowFrom(a: Axis, px: f32, at: Alignment, count: usize) usize {
        const p = a.window.fromX(px, a.x0, a.width);
        return at.rowFrom(if (a.coord) |c| c.positionFrom(p, false) else p, count);
    }
};

const testing = std.testing;
const expectEqual = testing.expectEqual;
const expect = testing.expect;

fn testCoordinate(values: []const f64, at: Alignment, frames: usize) !Coordinate {
    return (try Coordinate.init(testing.allocator, values, at, frames)).ok;
}

const by_ten: Alignment = .{ .rule = .whole, .frames_per_row = 10 };

test "frames between rows are spread evenly, and after the last all at its place" {
    var c = try testCoordinate(&.{ 0.5, 0.6, 0.6, 0.9 }, by_ten, 31);
    defer c.deinit(testing.allocator);
    for (0..11) |f| try testing.expectApproxEqAbs(0.75 * @as(f64, @floatFromInt(f)), c.place(@floatFromInt(f)).?, 1e-9);
    try testing.expectApproxEqAbs(0.525, c.valueAt(2.5).?, 1e-12);
    try expectEqual(0.6, c.valueAt(10).?);
    try expect(c.isRow(10) and !c.isRow(11) and c.isRow(0) and !c.isRow(-1));
    try expectEqual(c.place(10), c.place(20));
    try testing.expectApproxEqAbs(30, c.place(30).?, 1e-9);
    try expectEqual(c.place(30), c.place(35));
    // And back, to the first there; rows 1 and 2 are a tie.
    try expectEqual(0, c.frameAt(-5));
    try expectEqual(4, c.frameAt(3));
    try expectEqual(10, c.frameAt(7.5));
    try expectEqual(21, c.frameAt(9.7));
    try expectEqual(30, c.frameAt(99));
    try testing.expectApproxEqAbs(2.5, c.positionAt(c.place(2.5).?), 1e-9);
    try testing.expectApproxEqAbs(10, c.positionAt(c.place(15).?), 1e-9);
    try testing.expectApproxEqAbs(23.7, c.positionAt(c.place(23.7).?), 1e-9);
    try expectEqual(0, c.positionAt(-9));
    try expectEqual(30, c.positionAt(99));
    try expectEqual([2]f64{ 0, 0 }, c.beyond());
}

test "every frame leads to a place, and that back to the first frame there" {
    var prng: std.Random.DefaultPrng = .init(5);
    const r = prng.random();
    for (0..200) |_| {
        var buf: [60]f64 = undefined;
        const values = buf[0 .. 2 + r.uintLessThan(usize, 58)];
        const sign: f64 = if (r.boolean()) 1 else -1;
        var v: f64 = 10 * r.float(f64);
        for (values) |*x| {
            if (r.boolean()) v += sign * r.float(f64);
            x.* = v;
        }
        const at: Alignment = .{ .rule = .user, .offset = 20 * r.float(f64) - 10, .frames_per_row = 0.1 + 5 * r.float(f64) };
        const n = 2 + r.uintLessThan(usize, 200);
        var c = switch (try Coordinate.init(testing.allocator, values, at, n)) {
            .ok => |c| c,
            .refused => continue,
        };
        defer c.deinit(testing.allocator);
        const axis: Axis = .{ .window = .all(n), .x0 = 0, .width = 500, .coord = &c };
        for (0..n) |f| {
            const p = c.place(@floatFromInt(f)) orelse {
                try testing.expect(f < c.first);
                continue;
            };
            const back = c.frameAt(p);
            try testing.expect(back <= f);
            try expectEqual(p, c.place(@floatFromInt(back)).?);
            const position = c.positionAt(p);
            try testing.expectApproxEqAbs(p, c.place(position).?, 1e-6 * @as(f64, @floatFromInt(n)));
            try testing.expect(position <= @as(f64, @floatFromInt(f)) + 1e-6);
            if (back > c.first) try testing.expect(c.place(@floatFromInt(back - 1)).? < p);
            if (f > c.first) try testing.expect(c.place(@floatFromInt(f - 1)).? <= p);
        }
        // What is in view is what is listed.
        const w: Window = .between(r.float(f64) * 100, r.float(f64) * 100, n);
        const near: Axis = .{ .window = w, .x0 = 0, .width = 500, .coord = &c };
        const range = near.frames(n);
        for (0..n) |f| if (near.xOf(f) != null) try testing.expect(f >= range[0] and f < range[1]);
        const other: Alignment = .{ .rule = .whole, .frames_per_row = 0.7 };
        const listed = near.rows(other, 100);
        for (0..100) |row| if (c.place(other.frameOf(row))) |p| {
            if (w.containsAt(p)) try testing.expect(row >= listed[0] and row < listed[1]);
        };
        try testing.expect(axis.rowFrom(9999, other, 100) <= 100);
        try testing.expect(axis.frameAt(250, n) < n);
    }
}

test "frames before the first row have no place, and rows past the ends are in reach" {
    var c = try testCoordinate(&.{ 5, 4, 3 }, .{ .rule = .clock, .offset = 2, .frames_per_row = 2 }, 7);
    defer c.deinit(testing.allocator);
    try expectEqual(2, c.first);
    try expectEqual(null, c.place(1));
    try expectEqual(2, c.frameAt(0));
    // It goes down, and is drawn left to right.
    try testing.expectApproxEqAbs(4.5, c.valueAt(3).?, 1e-12);
    try expectEqual(0, c.place(2).?);
    try testing.expectApproxEqAbs(6, c.place(6).?, 1e-9);
    var d = try testCoordinate(&.{ 0, 1, 2, 3, 4 }, .{ .rule = .clock, .offset = -1, .frames_per_row = 1 }, 3);
    defer d.deinit(testing.allocator);
    try expectEqual(0, d.place(0).?);
    try testing.expectApproxEqAbs(1, d.beyond()[0], 1e-9);
    try testing.expectApproxEqAbs(1, d.beyond()[1], 1e-9);
}

test "columns that can't be an axis, with the first row that is wrong" {
    const nan = std.math.nan(f64);
    try expectEqual(Refusal{ .turns = 3 }, check(&.{ 1, 2, 2, 1, 0 }).?);
    try expectEqual(Refusal{ .turns = 2 }, check(&.{ 2, 1, 3 }).?);
    try expectEqual(Refusal{ .not_a_number = 1 }, check(&.{ 2, nan, 3 }).?);
    try expectEqual(.few, check(&.{2}).?);
    try expectEqual(null, check(&.{ 2, 2, 2 }));
    try expectEqual(.constant, Coordinate.refusal(&.{ 2, 2, 2 }, by_ten, 21).?);
    try expectEqual(.constant, Coordinate.refusal(&.{ 1, 1, 2 }, by_ten, 11).?);
    try expectEqual(.outside, Coordinate.refusal(&.{ 1, 2 }, .{ .rule = .user, .offset = 50, .frames_per_row = 1 }, 20).?);
    try expectEqual(.outside, Coordinate.refusal(&.{ 1, 2 }, by_ten, 1).?);
    try expectEqual(.outside, Coordinate.refusal(&.{ 1, 2 }, .{ .rule = .user, .offset = 18.5, .frames_per_row = 1 }, 19).?);
    try expectEqual(null, Coordinate.refusal(&.{ 3, 2, 2 }, by_ten, 21));
    var buf: [64]u8 = undefined;
    try testing.expectEqualStrings("turns back at row 4", (Refusal{ .turns = 3 }).write(&buf));
}

test "out of memory there is no coordinate" {
    var failing: testing.FailingAllocator = .init(testing.allocator, .{ .fail_index = 0 });
    try testing.expectError(error.OutOfMemory, Coordinate.init(failing.allocator(), &.{ 1, 2 }, by_ten, 20));
}
