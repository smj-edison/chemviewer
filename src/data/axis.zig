//! What the timeline's axis measures: frames, or a column of a source that only goes
//! one way. Places between two rows are spread evenly between their values; after the
//! last row nothing is known, and all share its place. Only places are: the values
//! of variables are those of rows.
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
            .few => std.fmt.bufPrint(buf, "too few samples", .{}),
            .not_a_number => |row| std.fmt.bufPrint(buf, "sample {d} isn't a number", .{row + 1}),
            .turns => |row| std.fmt.bufPrint(buf, "turns back at sample {d}", .{row + 1}),
            .constant => std.fmt.bufPrint(buf, "the same all through the trajectory", .{}),
            .outside => std.fmt.bufPrint(buf, "none of its samples are in the trajectory", .{}),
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

    pub fn init(gpa: Allocator, all: []const f64, at: Alignment, frames: usize) error{OutOfMemory}!Result {
        const x = switch (span(all, at, frames)) {
            .refused => |r| return .{ .refused = r },
            .ends => |e| e,
        };
        var c: Coordinate = .{
            .values = try gpa.dupe(f64, all[x.rows[0]..x.rows[1]]),
            .at = at,
            .frames = frames,
            .first = x.first,
            .start = x.from,
            .per = (x.to - x.from) / @as(f64, @floatFromInt(frames - 1)),
        };
        c.at.offset = at.frameOf(x.rows[0]);
        return .{ .ok = c };
    }

    /// What ten frames around `p` take; more, if those share a place.
    fn leastAt(c: *const Coordinate, p: f64) f64 {
        const f = c.frameAt(p);
        var reach: usize = 5;
        while (true) : (reach *= 2) {
            var lo = @max(f -| reach, c.first);
            const hi = @min(lo + 2 * reach, c.frames - 1);
            lo = @max(hi -| 2 * reach, c.first);
            const s = c.place(@floatFromInt(hi)).? - c.place(@floatFromInt(lo)).?;
            const all = lo == c.first and hi == c.frames - 1;
            if (s > 0 or all) return @max(s, 1e-9 * @as(f64, @floatFromInt(c.frames)));
        }
    }

    /// The least a window may be zoomed to: by where frames are closest in it, at its
    /// ends or in its middle.
    pub fn leastIn(c: *const Coordinate, w: Window) f64 {
        return @min(c.leastAt(w.lo), c.leastAt(w.middle()), c.leastAt(w.hi));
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

    /// `rows` are those it goes one way in, with the trajectory's among them.
    const Ends = struct { first: usize, from: f64, to: f64, rows: [2]usize };

    fn span(values: []const f64, at: Alignment, frames: usize) union(enum) { refused: Refusal, ends: Ends } {
        if (values.len < 2) return .{ .refused = .few };
        if (frames < 2) return .{ .refused = .outside };
        const first: usize = @intFromFloat(std.math.clamp(@ceil(at.offset), 0, 1e15));
        if (first >= frames) return .{ .refused = .outside };
        // From the row that holds at the first frame to the one after the last frame.
        var lo = at.rowAt(@floatFromInt(first), values.len) orelse return .{ .refused = .outside };
        const last: f64 = @floatFromInt(frames - 1);
        const held = at.rowAt(last, values.len).?;
        var hi = held + 1;
        if (hi < values.len and at.frameOf(held) < last - 1e-6) hi += 1;
        if (hi - lo < 2) return .{ .refused = .few };
        if (check(values[lo..hi])) |r| return .{ .refused = switch (r) {
            .turns => |k| .{ .turns = k + lo },
            .not_a_number => |k| .{ .not_a_number = k + lo },
            else => r,
        } };
        const from = valueIn(values, at, @floatFromInt(first)).?;
        const to = valueIn(values, at, last).?;
        if (from == to) return .{ .refused = .constant };
        // Past the ends as long as it goes on the same way.
        const up = to > from;
        while (lo > 0 and goesOn(values[lo - 1], values[lo], up)) lo -= 1;
        while (hi < values.len and goesOn(values[hi - 1], values[hi], up)) hi += 1;
        return .{ .ends = .{ .first = first, .from = from, .to = to, .rows = .{ lo, hi } } };
    }

    fn goesOn(a: f64, b: f64, up: bool) bool {
        return std.math.isFinite(a) and std.math.isFinite(b) and (if (up) b >= a else b <= a);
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
        return c.origin(position) == .sample;
    }

    /// Where the value at a position is from.
    pub const Origin = enum { none, sample, last, estimated };

    pub fn origin(c: *const Coordinate, position: f64) Origin {
        const r = c.row(position) orelse return .none;
        // As much as computing it can be off.
        const tolerance = 1e-6 + 1e-12 * @abs(position);
        if (@abs(position - c.at.frameOf(r)) <= tolerance) return .sample;
        return if (r + 1 == c.values.len) .last else .estimated;
    }

    /// The same in words.
    pub fn describe(c: *const Coordinate, position: f64, unit: ?[]const u8, buf: []u8) []const u8 {
        var w: std.Io.Writer = .fixed(buf);
        c.writeDescription(position, unit, &w) catch {};
        return w.buffered();
    }

    fn writeDescription(c: *const Coordinate, position: f64, unit: ?[]const u8, w: *std.Io.Writer) !void {
        const r = c.row(position) orelse return w.writeAll("nothing before its first sample");
        try w.print("{d}{s}{s}, ", .{ c.valueAt(position).?, if (unit != null) " " else "", unit orelse "" });
        const at = c.at.frameOf(r) + 1;
        switch (c.origin(position)) {
            .none, .sample => try w.print("of the sample at frame {d}", .{at}),
            .last => try w.print("of its last sample, at frame {d}", .{at}),
            .estimated => try w.print("estimated between the samples at frames {d} and {d}", .{ at, at + c.at.frames_per_row }),
        }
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
        var r: [2]f64 = .{ @max(-c.placeOf(c.values[0]), 0), @max(c.placeOf(c.values[c.values.len - 1]) - last, 0) };
        // A slip shouldn't make the trajectory vanish.
        if (c.at.rule == .user) for (&r) |*x| {
            x.* = @min(x.*, last);
        };
        return r;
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

    /// Of a stretch from a position to the next one; what starts before the axis does
    /// is seen from there on. Null if none of it is on this axis.
    pub fn startX(a: Axis, position: f64, next: f64) ?f32 {
        if (a.toX(position)) |x| return x;
        if (a.place(next) == null) return null;
        return a.toX(a.coord.?.at.offset);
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
    try testing.expectEqualStrings("turns back at sample 4", (Refusal{ .turns = 3 }).write(&buf));
}

test "only what is in the trajectory has to go one way" {
    const each: Alignment = .{ .rule = .whole, .frames_per_row = 1 };
    var c = try testCoordinate(&.{ 1, 2, 3, 1 }, each, 3);
    defer c.deinit(testing.allocator);
    try testing.expectApproxEqAbs(2, c.place(2).?, 1e-9);
    try expectEqual([2]f64{ 0, 0 }, c.beyond());
    // Past the ends it is followed as long as it goes the same way.
    var d = try testCoordinate(&.{ 9, 0, 1, 2, 3, 4, 2 }, .{ .rule = .clock, .offset = -2, .frames_per_row = 1 }, 3);
    defer d.deinit(testing.allocator);
    try testing.expectApproxEqAbs(1, d.beyond()[0], 1e-9);
    try testing.expectApproxEqAbs(1, d.beyond()[1], 1e-9);
    try testing.expectApproxEqAbs(1, d.valueAt(0).?, 1e-9);
    // The sample is numbered as in the file.
    try expectEqual(Refusal{ .turns = 4 }, Coordinate.refusal(&.{ 9, 0, 1, 2, 1, 5 }, .{ .rule = .clock, .offset = -2, .frames_per_row = 1 }, 4).?);
}

test "where a value is from" {
    var c = try testCoordinate(&.{ 0.5, 0.6 }, .{ .rule = .clock, .offset = 2, .frames_per_row = 10 }, 20);
    defer c.deinit(testing.allocator);
    const Case = struct { f64, Coordinate.Origin, []const u8 };
    for ([_]Case{
        .{ 1, .none, "nothing before its first sample" },
        .{ 2, .sample, "0.5 fs, of the sample at frame 3" },
        .{ 7, .estimated, "0.55 fs, estimated between the samples at frames 3 and 13" },
        .{ 15, .last, "0.6 fs, of its last sample, at frame 13" },
    }) |case| {
        var buf: [128]u8 = undefined;
        try expectEqual(case[1], c.origin(case[0]));
        try testing.expectEqualStrings(case[2], c.describe(case[0], "fs", &buf));
    }
}

test "crowded frames can be zoomed apart" {
    var values: [101]f64 = undefined;
    for (&values, 0..) |*v, i| v.* = std.math.pow(f64, 1.5, @floatFromInt(i));
    var c = try testCoordinate(&values, .{ .rule = .whole, .frames_per_row = 1 }, 101);
    defer c.deinit(testing.allocator);
    var w: Window = .all(101);
    for (0..200) |_| {
        w.least = c.leastIn(w);
        w = w.zoomed(c.place(60).?, 1.25, 101);
    }
    const axis: Axis = .{ .window = w, .x0 = 0, .width = 1000, .coord = &c };
    try expect(axis.xOf(61).? - axis.xOf(60).? > 5);
    try expect(axis.xOf(64) != null);
    for (0..400) |_| w = w.zoomed(c.place(60).?, 0.8, 101);
    try expect(w.isAll(101));
}

test "numbers set by hand don't make the trajectory vanish" {
    var c = try testCoordinate(&.{ 0, 0.001, 0.002, 1000 }, Alignment.byHand(0, 10).?, 21);
    defer c.deinit(testing.allocator);
    try testing.expect(c.beyond()[1] <= 21);
}

test "an estimate is never called a sample" {
    var c = try testCoordinate(&.{ 0, 1 }, .{ .rule = .whole, .frames_per_row = 499_999 }, 500_000);
    defer c.deinit(testing.allocator);
    try expect(!c.isRow(0.4) and c.isRow(0) and c.isRow(499_999));
}

test "out of memory there is no coordinate" {
    var failing: testing.FailingAllocator = .init(testing.allocator, .{ .fail_index = 0 });
    try testing.expectError(error.OutOfMemory, Coordinate.init(failing.allocator(), &.{ 1, 2 }, by_ten, 20));
}
