//! Where the rows of a table are among the frames of a trajectory, with the evidence:
//! energies that match, the clock of another table, or only how many rows there are.
const std = @import("std");
const Range = @import("pyramid.zig").Range;
const Precision = @import("table.zig").Precision;

pub const Rule = enum {
    /// The table's energies are the frames'.
    energies,
    /// Through the times of another table.
    clock,
    /// A whole number of frames per row, or rows per frame.
    whole,
    /// First row at the first frame, last at the last. Only a guess.
    equal_spans,
    user,

    pub fn label(r: Rule) [:0]const u8 {
        return switch (r) {
            .energies => "matching energies",
            .clock => "another file's clock",
            .whole => "whole frames per sample",
            .equal_spans => "equal spans",
            .user => "set by hand",
        };
    }
};

/// The name of a file, cut short if need be.
pub const Name = struct {
    buf: [40]u8 = @splat(0),
    len: u8 = 0,

    pub fn of(s: []const u8) Name {
        var n: Name = .{ .len = @intCast(@min(s.len, 40)) };
        @memcpy(n.buf[0..n.len], s[0..n.len]);
        return n;
    }

    pub fn text(n: *const Name) []const u8 {
        return n.buf[0..n.len];
    }
};

/// Times that go up in equal steps, in picoseconds.
pub const Clock = struct {
    start: f64,
    step: f64,

    /// Null if the steps aren't equal, as far as the digits show.
    pub fn of(times: []const f64, decimals: i32, ps: f64) ?Clock {
        if (times.len < 2) return null;
        const last: f64 = @floatFromInt(times.len - 1);
        const step = (times[times.len - 1] - times[0]) / last;
        if (!std.math.isFinite(step) or step <= 0) return null;
        const tolerance = 0.01 * step + digit(decimals);
        const samples = @min(times.len, 256);
        for (0..samples) |k| {
            const i = spread(k, samples, times.len);
            const want = times[0] + step * @as(f64, @floatFromInt(i));
            if (!(@abs(times[i] - want) <= tolerance)) return null;
        }
        return .{ .start = times[0] * ps, .step = step * ps };
    }
};

/// The k-th of `samples` places spread over `n`, both ends included.
fn spread(k: usize, samples: usize, n: usize) usize {
    return if (samples < 2) 0 else k * (n - 1) / (samples - 1);
}

/// The last digit's worth.
fn digit(decimals: i32) f64 {
    return std.math.pow(f64, 10, @floatFromInt(-decimals));
}

pub const Alignment = struct {
    rule: Rule,
    /// Frame of row 0.
    offset: f64 = 0,
    frames_per_row: f64,
    confirmed: bool = false,
    /// How many energies were compared; they all match.
    matched: usize = 0,
    /// Whose clock it is.
    clock: Name = .{},

    /// Of `rows` rows with `frames` frames.
    pub fn propose(rows: usize, frames: usize) Alignment {
        return whole(rows, frames) orelse equalSpans(rows, frames);
    }

    pub fn whole(rows: usize, frames: usize) ?Alignment {
        if (rows < 2 or frames < 2) return null;
        const k = equalSpans(rows, frames).frames_per_row;
        // Runs that were stopped end a little before or after the other file.
        const per = wholeNumber(k);
        return if (@abs(k - per) <= 0.01 * per) .{ .rule = .whole, .frames_per_row = per } else null;
    }

    pub fn equalSpans(rows: usize, frames: usize) Alignment {
        if (rows < 2 or frames < 2) return .{ .rule = .equal_spans, .frames_per_row = 1 };
        const k = @as(f64, @floatFromInt(frames - 1)) / @as(f64, @floatFromInt(rows - 1));
        return .{ .rule = .equal_spans, .frames_per_row = k };
    }

    /// Confirmed: whoever sets it means it. Null if the numbers can't be used.
    pub fn byHand(offset: f64, per: f64) ?Alignment {
        if (!(per >= 1e-6 and per <= 1e9) or !(@abs(offset) <= 1e12)) return null;
        return .{ .rule = .user, .offset = offset, .frames_per_row = per, .confirmed = true };
    }

    /// The nearest, or one over it.
    fn wholeNumber(k: f64) f64 {
        return if (k >= 1) @round(k) else 1 / @round(1 / k);
    }

    /// `rows` rows with the clock `own`, by the clock `other` of the file `name`,
    /// whose rows are at `at`.
    pub fn byClock(own: Clock, rows: usize, other: Clock, at: Alignment, name: []const u8) Alignment {
        const frames_per_ps = at.frames_per_row / other.step;
        var per = own.step * frames_per_ps;
        var offset = at.offset + (own.start - other.start) * frames_per_ps;
        // Times are rounded: whole numbers aren't lost to that.
        const near = wholeNumber(per);
        if (@abs(near - per) * @as(f64, @floatFromInt(rows)) < 0.05) per = near;
        if (@abs(@round(offset) - offset) < 0.01) offset = @round(offset);
        return .{ .rule = .clock, .offset = offset, .frames_per_row = per, .clock = .of(name) };
    }

    const least_matches = 8;
    const most_matches = 64;
    const most_ratio = 10_000;

    /// Places where `tryAnchor` can look.
    pub const anchors = 33;

    pub const Step = union(enum) { none, several, found: Alignment };

    /// By the column `values` being the energies of some frames. `frames` has `len`,
    /// `get(i) ?f64` and their `range`. Looks from one place, and adds how many values
    /// it went through to `cost`.
    pub fn tryAnchor(values: []const f64, precision: Precision, frames: anytype, anchor: usize, cost: *usize) Step {
        var rows: Values = .{ .values = values, .len = values.len };
        for (values) |v| rows.range.add(v);
        cost.* += values.len;
        switch (search(rows, frames, 1, precision, anchor, cost)) {
            .none => {},
            .several => return .several,
            .one => |m| return .{ .found = .{
                .rule = .energies,
                .offset = @floatFromInt(m.offset),
                .frames_per_row = @floatFromInt(m.ratio),
                .matched = m.matched,
            } },
        }
        return switch (search(frames, rows, 2, precision, anchor, cost)) {
            .none => .none,
            .several => .several,
            .one => |m| .{ .found = .{
                .rule = .energies,
                .offset = -@as(f64, @floatFromInt(m.offset)) / @as(f64, @floatFromInt(m.ratio)),
                .frames_per_row = 1 / @as(f64, @floatFromInt(m.ratio)),
                .matched = m.matched,
            } },
        };
    }

    /// From everywhere. Null if it isn't so, or could be so in two ways.
    fn byEnergies(values: []const f64, precision: Precision, frames: anytype) ?Alignment {
        var cost: usize = 0;
        for (0..anchors) |anchor| switch (tryAnchor(values, precision, frames, anchor, &cost)) {
            .none => {},
            .several => return null,
            .found => |a| return a,
        };
        return null;
    }

    /// `a`, found by energies earlier, if it holds for all there is by now. Costs
    /// much less than looking for it.
    pub fn rechecked(a: Alignment, values: []const f64, precision: Precision, frames: anytype) ?Alignment {
        const rows: Values = .{ .values = values, .len = values.len };
        var result = a;
        var left: usize = most_matches;
        if (a.frames_per_row >= 1) {
            result.matched = verify(rows, frames, @intFromFloat(a.frames_per_row), @intFromFloat(a.offset), precision, &left) orelse return null;
        } else {
            const ratio = @round(1 / a.frames_per_row);
            result.matched = verify(frames, rows, @intFromFloat(ratio), @intFromFloat(@round(-a.offset * ratio)), precision, &left) orelse return null;
        }
        return result;
    }

    const Values = struct {
        values: []const f64,
        len: usize,
        range: Range = .{},

        fn get(v: Values, i: usize) ?f64 {
            return if (std.math.isFinite(v.values[i])) v.values[i] else null;
        }
    };

    const Match = struct { ratio: i64, offset: i64, matched: usize };

    const Searched = union(enum) { none, several, one: Match };

    /// `a[i] == b[offset + ratio * i]`, for the rows there are of both. Two values
    /// next to each other in `a` are looked for in `b`, and give the candidates.
    fn search(a: anytype, b: anytype, least_ratio: i64, precision: Precision, anchor: usize, cost: *usize) Searched {
        if (a.len < least_matches or b.len < least_matches) return .none;
        if (!b.range.known()) return .none;
        const i = spread(anchor, anchors, a.len - 1);
        const first = a.get(i) orelse return .none;
        const second = a.get(i + 1) orelse return .none;
        if (@min(first, second) < b.range.lo - precision.rounding(b.range.lo)) return .none;
        if (@max(first, second) > b.range.hi + precision.rounding(b.range.hi)) return .none;
        cost.* += 2 * b.len;
        return around(a, b, i, first, second, least_ratio, precision, cost);
    }

    const Places = struct {
        buf: [4096]usize = undefined,
        len: usize = 0,

        /// False if there are too many to say anything.
        fn find(p: *Places, b: anytype, v: f64, precision: Precision) bool {
            const tolerance = precision.rounding(v);
            for (0..b.len) |j| {
                const w = b.get(j) orelse continue;
                if (@abs(w - v) > tolerance) continue;
                if (p.len == p.buf.len) return false;
                p.buf[p.len] = j;
                p.len += 1;
            }
            return p.len > 0;
        }
    };

    fn around(a: anytype, b: anytype, i: usize, first: f64, second: f64, least_ratio: i64, precision: Precision, cost: *usize) Searched {
        var p: Places = .{};
        var q: Places = .{};
        if (!p.find(b, first, precision) or !q.find(b, second, precision)) return .none;
        var best: ?Match = null;
        var tie = false;
        // So that it ends soon if nearly everything is the same, and says nothing.
        const budget = 1_000_000;
        var left: usize = budget;
        defer cost.* += budget - left;
        var from: usize = 0;
        for (p.buf[0..p.len]) |j| {
            while (from < q.len and q.buf[from] <= j) from += 1;
            for (q.buf[from..q.len]) |next| {
                const ratio: i64 = @intCast(next - j);
                if (ratio > most_ratio) break;
                if (ratio < least_ratio) continue;
                left -|= 1;
                const offset = @as(i64, @intCast(j)) - ratio * @as(i64, @intCast(i));
                if (left < most_matches) return .several;
                const matched = verify(a, b, ratio, offset, precision, &left) orelse continue;
                if (best == null or matched > best.?.matched) {
                    best = .{ .ratio = ratio, .offset = offset, .matched = matched };
                    tie = false;
                } else if (matched == best.?.matched) tie = true;
            }
        }
        if (tie) return .several;
        return if (best) |m| .{ .one = m } else .none;
    }

    /// How many were compared, if all match and enough of them are different.
    fn verify(a: anytype, b: anytype, ratio: i64, offset: i64, precision: Precision, left: *usize) ?usize {
        const start: usize = @intCast(if (offset < 0) @divFloor(-offset + ratio - 1, ratio) else 0);
        const room = @as(i64, @intCast(b.len)) - 1 - offset;
        if (room < 0) return null;
        const end = @min(a.len, @as(usize, @intCast(@divFloor(room, ratio))) + 1);
        if (end < start + least_matches) return null;
        const samples = @min(end - start, most_matches);
        var seen: [most_matches]f64 = undefined;
        var matched: usize = 0;
        var distinct: usize = 0;
        for (0..samples) |k| {
            const i = start + spread(k, samples, end - start);
            left.* -= 1;
            const v = a.get(i) orelse continue;
            const w = b.get(@intCast(offset + ratio * @as(i64, @intCast(i)))) orelse continue;
            // Either may be the one that was printed.
            const tolerance = precision.rounding(@max(@abs(v), @abs(w)));
            if (@abs(v - w) > tolerance) return null;
            matched += 1;
            for (seen[0..distinct]) |x| {
                if (@abs(x - v) <= 2 * tolerance) break;
            } else {
                seen[distinct] = v;
                distinct += 1;
            }
        }
        return if (distinct >= least_matches) matched else null;
    }

    pub fn frameOf(a: Alignment, row: usize) f64 {
        return a.offset + @as(f64, @floatFromInt(row)) * a.frames_per_row;
    }

    /// The last of `rows` rows at or before `frame`, or null before the first.
    pub fn rowAt(a: Alignment, frame: f64, rows: usize) ?usize {
        if (rows == 0 or frame < a.offset) return null;
        // Rows that are exactly at a frame aren't lost to rounding.
        const r = @floor((frame - a.offset) / a.frames_per_row + 1e-6);
        return @intFromFloat(@min(r, @as(f64, @floatFromInt(rows - 1))));
    }

    /// How many of `rows` rows are at or before `frame`.
    pub fn rowsTo(a: Alignment, frame: f64, rows: usize) usize {
        return if (a.rowAt(frame, rows)) |row| row + 1 else 0;
    }

    /// The first row at or after `frame`; `rows` if there is none.
    pub fn rowFrom(a: Alignment, frame: f64, rows: usize) usize {
        if (frame <= a.offset) return 0;
        const r = @ceil((frame - a.offset) / a.frames_per_row - 1e-6);
        return @intFromFloat(std.math.clamp(r, 0, @as(f64, @floatFromInt(rows))));
    }

    /// How many rows are after the last of `frames` frames.
    pub fn rowsAfter(a: Alignment, rows: usize, frames: usize) usize {
        if (frames == 0) return rows;
        return rows - a.rowFrom(@as(f64, @floatFromInt(frames - 1)) + 0.001, rows);
    }

    /// How many rows are before the first frame.
    pub fn rowsBefore(a: Alignment, rows: usize) usize {
        return a.rowFrom(0, rows);
    }

    /// Frames that `rows` rows reach past either end of `frames` frames.
    pub fn beyond(a: Alignment, rows: usize, frames: usize) [2]f64 {
        if (rows == 0 or frames == 0) return .{ 0, 0 };
        return .{ @max(-a.offset, 0), @max(a.frameOf(rows - 1) - @as(f64, @floatFromInt(frames - 1)), 0) };
    }

    /// Whether nothing but the number of rows speaks for it.
    pub fn isGuess(a: Alignment) bool {
        return a.rule == .whole or a.rule == .equal_spans;
    }

    pub fn standing(a: Alignment) []const u8 {
        return if (a.confirmed) "confirmed" else if (a.isGuess()) "guessed" else "not confirmed";
    }

    /// Why, in words.
    pub fn evidence(a: Alignment, buf: []u8) []const u8 {
        var w: std.Io.Writer = .fixed(buf);
        a.writeEvidence(&w) catch {};
        return w.buffered();
    }

    fn writeEvidence(a: Alignment, w: *std.Io.Writer) !void {
        switch (a.rule) {
            .energies => try w.print("{d} of {d} energies match, ", .{ a.matched, a.matched }),
            .clock => try w.print("by the clock of {s}, ", .{a.clock.text()}),
            .user => try w.writeAll("set by hand, "),
            .whole => {},
            .equal_spans => return w.writeAll("same start and end as the trajectory"),
        }
        const inverse = @round(1 / a.frames_per_row);
        if (a.frames_per_row < 1 and @abs(inverse * a.frames_per_row - 1) < 1e-9) {
            try w.print("{d} samples per frame", .{inverse});
        } else try w.print("{d} frame{s} per sample", .{ a.frames_per_row, if (a.frames_per_row == 1) "" else "s" });
        if (a.offset != 0) try w.print(", offset {d} frame{s}", .{ a.offset, if (@abs(a.offset) == 1) "" else "s" });
    }
};

const testing = std.testing;
const expectEqual = testing.expectEqual;

test "a whole number of frames per row is proposed, even if one file ends early" {
    const Case = struct { rows: usize, frames: usize, per: f64 };
    for ([_]Case{
        .{ .rows = 49_299, .frames = 492_963, .per = 10 }, // COLVAR
        .{ .rows = 49_296, .frames = 492_963, .per = 10 }, // md.log
        .{ .rows = 24_649, .frames = 492_963, .per = 20 }, // HILLS
        .{ .rows = 100, .frames = 100, .per = 1 },
        .{ .rows = 991, .frames = 100, .per = 0.1 },
        .{ .rows = 11, .frames = 101, .per = 10 },
    }) |case| {
        const a: Alignment = .propose(case.rows, case.frames);
        try expectEqual(.whole, a.rule);
        try expectEqual(case.per, a.frames_per_row);
        try testing.expect(!a.confirmed);
    }
}

test "otherwise equal spans, as a guess" {
    const a: Alignment = .propose(68, 101);
    try expectEqual(.equal_spans, a.rule);
    try testing.expectApproxEqAbs(100, a.frameOf(67), 1e-9);
    for ([_][2]usize{ .{ 0, 0 }, .{ 1, 100 }, .{ 100, 1 }, .{ 0, 5 } }) |c| {
        const b: Alignment = .propose(c[0], c[1]);
        try expectEqual(.equal_spans, b.rule);
        try testing.expect(b.frames_per_row > 0);
    }
}

test "rows floor: the last at or before a frame, none before the first" {
    const a: Alignment = .{ .rule = .whole, .offset = 20, .frames_per_row = 10 };
    try expectEqual(null, a.rowAt(19.9, 5));
    try expectEqual(0, a.rowAt(20, 5).?);
    try expectEqual(0, a.rowAt(29.9, 5).?);
    try expectEqual(1, a.rowAt(30, 5).?);
    try expectEqual(4, a.rowAt(1000, 5).?);
    try expectEqual(null, a.rowAt(1000, 0));
    try expectEqual(0, a.rowFrom(5, 5));
    try expectEqual(1, a.rowFrom(20.1, 5));
    try expectEqual(1, a.rowFrom(30, 5));
    try expectEqual(5, a.rowFrom(61, 5));
}

test "rows up to a frame include the one at it" {
    const a: Alignment = .{ .rule = .whole, .frames_per_row = 10 };
    try expectEqual(11, a.rowsTo(100, 20));
    try expectEqual(10, a.rowsTo(99.9, 20));
    try expectEqual(5, a.rowsTo(100, 5));
    try expectEqual(0, a.rowsTo(-1, 5));
    try expectEqual(0, a.rowsTo(100, 0));
}

test "every row is found at its own frame" {
    for ([_]f64{ 10, 1, 0.1, 1.0 / 3.0, 9.9996 }) |per| {
        const a: Alignment = .{ .rule = .whole, .frames_per_row = per };
        for (0..1000) |row| {
            try expectEqual(row, a.rowAt(a.frameOf(row), 1000).?);
            try expectEqual(row, a.rowFrom(a.frameOf(row), 1000));
        }
    }
}

test "rows after the last frame are counted" {
    const a: Alignment = .propose(49_299, 492_963);
    try expectEqual(2, a.rowsAfter(49_299, 492_963));
    try expectEqual(0, a.rowsAfter(49_296, 492_963));
    try expectEqual(0, a.rowsAfter(0, 10));
}

test "the evidence in words" {
    var buf: [64]u8 = undefined;
    try testing.expectEqualStrings("10 frames per sample", Alignment.propose(11, 101).evidence(&buf));
    try testing.expectEqualStrings("1 frame per sample", Alignment.propose(100, 100).evidence(&buf));
    try testing.expectEqualStrings("10 samples per frame", Alignment.propose(991, 100).evidence(&buf));
    try testing.expectEqualStrings("same start and end as the trajectory", Alignment.propose(68, 101).evidence(&buf));
}

fn fixed(decimals: i32) Precision {
    return .{ .decimals = decimals, .digits = 300 };
}

const TestFrames = struct {
    energies: []const f64,
    len: usize,
    range: Range,

    fn of(energies: []const f64) TestFrames {
        var f: TestFrames = .{ .energies = energies, .len = energies.len, .range = .{} };
        for (energies) |e| f.range.add(e);
        return f;
    }

    fn get(f: TestFrames, i: usize) ?f64 {
        return if (std.math.isNan(f.energies[i])) null else f.energies[i];
    }
};

/// Like a run's: no two stretches are alike.
fn testEnergies(buf: []f64) []f64 {
    var prng: std.Random.DefaultPrng = .init(7);
    for (buf) |*e| e.* = -57_021 + prng.random().floatNorm(f64);
    return buf;
}

fn rounded(v: f64, decimals: i32) f64 {
    return @round(v / digit(decimals)) * digit(decimals);
}

test "energies that match say where the rows are" {
    var buf: [5000]f64 = undefined;
    const energies = testEnergies(&buf);
    var values: [700]f64 = undefined;
    const Case = struct { per: usize, offset: i64, rows: usize, decimals: i32 };
    for ([_]Case{
        .{ .per = 10, .offset = 0, .rows = 500, .decimals = 12 }, // exact
        .{ .per = 10, .offset = 0, .rows = 400, .decimals = 4 }, // rounded, ends early
        .{ .per = 10, .offset = 0, .rows = 520, .decimals = 4 }, // goes on after the trajectory
        .{ .per = 10, .offset = 20, .rows = 498, .decimals = 4 }, // starts late
        .{ .per = 10, .offset = -50, .rows = 505, .decimals = 4 }, // starts early
        .{ .per = 1, .offset = 0, .rows = 700, .decimals = 2 },
        .{ .per = 500, .offset = 3, .rows = 10, .decimals = 4 },
    }) |case| {
        for (values[0..case.rows], 0..) |*v, i| {
            const f = case.offset + @as(i64, @intCast(case.per * i));
            v.* = if (f >= 0 and f < energies.len) rounded(energies[@intCast(f)], case.decimals) else -57_020.5;
        }
        const a = Alignment.byEnergies(values[0..case.rows], fixed(case.decimals), TestFrames.of(energies)).?;
        try expectEqual(.energies, a.rule);
        try expectEqual(@as(f64, @floatFromInt(case.per)), a.frames_per_row);
        try expectEqual(@as(f64, @floatFromInt(case.offset)), a.offset);
        try testing.expect(a.matched >= 8 and !a.confirmed);
        try expectEqual(a, a.rechecked(values[0..case.rows], fixed(case.decimals), TestFrames.of(energies)).?);
        values[case.rows / 2] += 1;
        try expectEqual(null, a.rechecked(values[case.rows / 2 - 4 ..][0..8], fixed(case.decimals), TestFrames.of(energies)));
    }
    // More rows than frames.
    const a = Alignment.byEnergies(energies, fixed(12), TestFrames.of(blk: {
        for (0..100) |f| values[f] = energies[5 + 10 * f];
        break :blk values[0..100];
    })).?;
    try expectEqual(0.1, a.frames_per_row);
    try testing.expectApproxEqAbs(-0.5, a.offset, 1e-12);
    try expectEqual(0, a.frameOf(5));
    try expectEqual(a, a.rechecked(energies, fixed(12), TestFrames.of(values[0..100])).?);
    try expectEqual(null, a.rechecked(energies, fixed(12), TestFrames.of(values[1..101])));
}

test "energies prove nothing if one is wrong, they are too few, constant, or unknown, or fit in two ways" {
    var buf: [1000]f64 = undefined;
    const energies = testEnergies(&buf);
    var values: [50]f64 = undefined;
    for (&values, 0..) |*v, i| v.* = energies[10 * i];
    try testing.expect(Alignment.byEnergies(&values, fixed(12), TestFrames.of(energies)) != null);
    try expectEqual(null, Alignment.byEnergies(values[0..7], fixed(12), TestFrames.of(energies)));
    try expectEqual(null, Alignment.byEnergies(&.{}, fixed(12), TestFrames.of(energies)));
    try expectEqual(null, Alignment.byEnergies(&values, fixed(12), TestFrames.of(&.{})));
    values[30] += 0.5;
    try expectEqual(null, Alignment.byEnergies(&values, fixed(12), TestFrames.of(energies)));
    // Unknown at the trajectory's end isn't wrong.
    values[30] -= 0.5;
    var part: [1000]f64 = buf;
    @memset(part[300..], std.math.nan(f64));
    try expectEqual(10, Alignment.byEnergies(&values, fixed(12), TestFrames.of(&part)).?.frames_per_row);
    @memset(&part, std.math.nan(f64));
    try expectEqual(null, Alignment.byEnergies(&values, fixed(12), TestFrames.of(&part)));
    @memset(&part, -5);
    const constant: [50]f64 = @splat(-5);
    try expectEqual(null, Alignment.byEnergies(&constant, fixed(12), TestFrames.of(&part)));
    // Again and again the same.
    for (&part, 0..) |*e, i| e.* = @floatFromInt(i % 20);
    for (&values, 0..) |*v, i| v.* = @floatFromInt(i % 20);
    try expectEqual(null, Alignment.byEnergies(&values, fixed(0), TestFrames.of(&part)));
}

test "energies match where only a stretch of the log is the trajectory" {
    var buf: [1000]f64 = undefined;
    const log = testEnergies(&buf);
    const a = Alignment.byEnergies(log, fixed(12), TestFrames.of(log[300..400])).?;
    try expectEqual(-300, a.offset);
    try expectEqual(1, a.frames_per_row);
}

test "energies printed with a fixed number of digits, or an exponent" {
    var frames: [200]f64 = undefined;
    for (&frames, 0..) |*e, i| e.* = -10 + 0.05 * @sin(@as(f64, @floatFromInt(i * i)) * 0.37);
    var values: [200]f64 = undefined;
    // As %g has them: -10.0012, -9.98765.
    for (&values, frames) |*v, e| v.* = rounded(e, if (e <= -10) 4 else 5);
    const a = Alignment.byEnergies(&values, .{ .decimals = 5, .digits = 6 }, TestFrames.of(&frames)).?;
    try expectEqual(1, a.frames_per_row);
    try expectEqual(0, a.offset);
    const p: Precision = .{ .decimals = 8, .digits = 5 };
    try testing.expectApproxEqAbs(0.5, p.rounding(-57_021), 1e-5);
    try testing.expectApproxEqAbs(0.5e-8, p.rounding(0), 1e-13);
}

test "another table's clock, in another unit" {
    var log: [49]f64 = undefined;
    for (&log, 0..) |*t, i| t.* = rounded(0.05 * @as(f64, @floatFromInt(i)), 4);
    var hills: [20]f64 = undefined;
    for (&hills, 1..) |*t, i| t.* = 99.99999999999999 * @as(f64, @floatFromInt(i));
    var colvar: [60]f64 = undefined;
    for (&colvar, 0..) |*t, i| t.* = 50 * @as(f64, @floatFromInt(i));
    const at: Alignment = .{ .rule = .energies, .frames_per_row = 10 };
    const clock = Clock.of(&log, 4, 1).?;
    const a: Alignment = .byClock(Clock.of(&hills, 14, 1e-3).?, 20, clock, at, "md.log");
    try expectEqual(20, a.offset);
    try expectEqual(20, a.frames_per_row);
    const b: Alignment = .byClock(Clock.of(&colvar, 6, 1e-3).?, 60, clock, at, "md.log");
    try expectEqual(0, b.offset);
    try expectEqual(10, b.frames_per_row);
    var buf: [128]u8 = undefined;
    try testing.expectEqualStrings("by the clock of md.log, 20 frames per sample, offset 20 frames", a.evidence(&buf));
}

test "a clock with a gap, that stands still or is one row, is none" {
    var times: [100]f64 = undefined;
    for (&times, 0..) |*t, i| t.* = @floatFromInt(i);
    try testing.expect(Clock.of(&times, 0, 1) != null);
    for (times[60..]) |*t| t.* += 10;
    try expectEqual(null, Clock.of(&times, 0, 1));
    try expectEqual(null, Clock.of(&.{ 3, 3, 3 }, 0, 1));
    try expectEqual(null, Clock.of(&.{3}, 0, 1));
    try expectEqual(null, Clock.of(&.{ 0, std.math.nan(f64), 2 }, 0, 1));
}

test "numbers set by hand, if they can be used" {
    try expectEqual(2.5, Alignment.byHand(-3, 2.5).?.frames_per_row);
    try testing.expect(Alignment.byHand(-3, 2.5).?.confirmed);
    const nan = std.math.nan(f64);
    const inf = std.math.inf(f64);
    for ([_][2]f64{ .{ 0, 0 }, .{ 0, -1 }, .{ 0, nan }, .{ nan, 1 }, .{ inf, 1 }, .{ 0, inf } }) |x| try expectEqual(null, Alignment.byHand(x[0], x[1]));
}

test "rows before and after the trajectory" {
    const a: Alignment = .{ .rule = .user, .offset = -20, .frames_per_row = 10 };
    try expectEqual(2, a.rowsBefore(50));
    try expectEqual([2]f64{ 20, 371 }, a.beyond(50, 100));
    try expectEqual([2]f64{ 0, 0 }, Alignment.propose(11, 101).beyond(11, 101));
    try expectEqual([2]f64{ 0, 0 }, a.beyond(0, 100));
    var buf: [128]u8 = undefined;
    try testing.expectEqualStrings("set by hand, 10 frames per sample, offset -20 frames", a.evidence(&buf));
    const b: Alignment = .{ .rule = .energies, .frames_per_row = 10, .matched = 8 };
    try testing.expectEqualStrings("8 of 8 energies match, 10 frames per sample", b.evidence(&buf));
}
