//! The reaction path of a file whose frames are points on one.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Frame = @import("core/structure.zig").Frame;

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
        var p: Path = .{ .coordinates = try gpa.alloc(f64, frames.len), .missing = 0, .highest = null, .unit = "sqrt(amu)*bohr" };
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
