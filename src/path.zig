//! The reaction path of a file whose frames are points on one.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Frame = @import("core/structure.zig").Frame;
const Alignment = @import("data/align.zig").Alignment;
const axis = @import("data/axis.zig");

/// Of mass-weighted coordinates, as Gaussian writes it.
pub const mass_weighted_unit = "sqrt(amu)*bohr";

/// Of the coordinates among the frames: each has its own.
pub const alignment: Alignment = .{ .rule = .whole, .frames_per_row = 1, .confirmed = true };

pub const Path = struct {
    /// Per frame; NaN where there is none.
    coordinates: []f64,
    /// How many have none.
    missing: usize,
    /// The frame with the highest energy of the path, if any has one.
    highest: ?usize,
    /// Of the coordinates, where the file says, for all of them.
    unit: ?[]const u8,

    /// Null if no frame is on a path.
    pub fn of(gpa: Allocator, frames: []const Frame) error{OutOfMemory}!?Path {
        for (frames) |f| {
            if (f.path != null) break;
        } else return null;
        var p: Path = .{ .coordinates = try gpa.alloc(f64, frames.len), .missing = 0, .highest = null, .unit = mass_weighted_unit };
        for (frames, p.coordinates, 0..) |f, *x, i| {
            const point = f.path orelse {
                x.* = std.math.nan(f64);
                p.missing += 1;
                continue;
            };
            if (!point.mass_weighted) p.unit = null;
            x.* = point.coordinate orelse std.math.nan(f64);
            p.missing += @intFromBool(point.coordinate == null);
            const e = f.energy orelse continue;
            if (p.highest == null or e > frames[p.highest.?].energy.?) p.highest = i;
        }
        return p;
    }

    /// Why its coordinate can't be the axis, if so.
    pub fn refusal(p: *const Path) ?Refusal {
        if (p.missing > 0) return .{ .missing = p.missing };
        const r = axis.Coordinate.refusal(p.coordinates, alignment, p.coordinates.len) orelse return null;
        return .{ .other = r };
    }

    pub const Refusal = union(enum) {
        missing: usize,
        other: axis.Refusal,

        pub fn write(r: Refusal, buf: []u8) []const u8 {
            return switch (r) {
                .missing => |n| std.fmt.bufPrint(buf, "{d} frame{s} none", .{ n, if (n == 1) " has" else "s have" }) catch "",
                .other => |o| switch (o) {
                    .turns => |row| std.fmt.bufPrint(buf, "turns back at frame {d}", .{row + 1}) catch "",
                    else => o.write(buf),
                },
            };
        }
    };

    pub fn deinit(p: *Path, gpa: Allocator) void {
        gpa.free(p.coordinates);
        p.* = undefined;
    }
};

const testing = std.testing;

fn testFrames(gpa: Allocator, points: []const ?Frame.PathPoint, energies: []const ?f64) ![]Frame {
    const frames = try gpa.alloc(Frame, points.len);
    for (frames, points, energies) |*f, p, e| {
        f.* = try Frame.init(gpa, 0);
        f.path = p;
        f.energy = e;
    }
    return frames;
}

test "why a coordinate can't be the axis" {
    const Case = struct { []const f64, usize, ?[]const u8 };
    const nan = std.math.nan(f64);
    for ([_]Case{
        .{ &.{ -1, 0, 1 }, 0, null },
        .{ &.{ 1, 0, -1 }, 0, null },
        .{ &.{ nan, 0, 1 }, 1, "1 frame has none" },
        .{ &.{ nan, nan, 1 }, 2, "2 frames have none" },
        // Two paths, one after the other.
        .{ &.{ -1, 0, 1, -1, 0 }, 0, "turns back at frame 4" },
        .{ &.{0}, 0, "too few samples" },
    }) |case| {
        const p: Path = .{ .coordinates = @constCast(case[0]), .missing = case[1], .highest = null, .unit = null };
        var buf: [64]u8 = undefined;
        if (case[2]) |want| try testing.expectEqualStrings(want, p.refusal().?.write(&buf)) else try testing.expectEqual(null, p.refusal());
    }
}

test "out of memory there is no path" {
    var failing: testing.FailingAllocator = .init(testing.allocator, .{ .fail_index = 0 });
    const frames = try testFrames(testing.allocator, &.{.{ .number = 0, .reverse = false, .coordinate = 0, .geometry = 1 }}, &.{null});
    defer {
        for (frames) |*f| f.deinit(testing.allocator);
        testing.allocator.free(frames);
    }
    try testing.expectError(error.OutOfMemory, Path.of(failing.allocator(), frames));
}

test "a path's coordinates and its highest point" {
    const gpa = testing.allocator;
    const at = struct {
        fn at(x: ?f64) ?Frame.PathPoint {
            return .{ .number = 1, .reverse = false, .coordinate = x, .geometry = 1, .mass_weighted = x != null };
        }
    }.at;
    const Case = struct { points: []const ?Frame.PathPoint, energies: []const ?f64, missing: usize, highest: ?usize };
    for ([_]Case{
        .{ .points = &.{ at(-1), at(0), at(1) }, .energies = &.{ -3, -1, -2 }, .missing = 0, .highest = 1 },
        // A frame that isn't on it isn't its highest point.
        .{ .points = &.{ null, at(0), at(1) }, .energies = &.{ 5, -1, -2 }, .missing = 1, .highest = 1 },
        .{ .points = &.{ at(-1), at(null) }, .energies = &.{ null, null }, .missing = 1, .highest = null },
    }) |case| {
        const frames = try testFrames(gpa, case.points, case.energies);
        defer {
            for (frames) |*f| f.deinit(gpa);
            gpa.free(frames);
        }
        var p = (try Path.of(gpa, frames)).?;
        defer p.deinit(gpa);
        try testing.expectEqual(case.missing, p.missing);
        try testing.expectEqual(case.highest, p.highest);
        try testing.expectEqual(case.missing == 0 or case.points[0] == null, p.unit != null);
        for (case.points, p.coordinates) |point, x| {
            const want = if (point) |q| q.coordinate else null;
            if (want) |w| try testing.expectEqual(w, x) else try testing.expect(std.math.isNan(x));
        }
    }
    const plain = try testFrames(gpa, &.{ null, null }, &.{ 1, 2 });
    defer {
        for (plain) |*f| f.deinit(gpa);
        gpa.free(plain);
    }
    try testing.expectEqual(null, try Path.of(gpa, plain));
}
