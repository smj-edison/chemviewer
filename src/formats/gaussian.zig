//! Gaussian input (.gjf/.com) and output (.log/.out) readers.
const std = @import("std");
const Allocator = std.mem.Allocator;
const text = @import("text.zig");
const structure = @import("../core/structure.zig");
const elements = @import("../core/elements.zig");
const math = @import("../core/math.zig");
const masses = @import("../core/masses.zig");
const Frame = structure.Frame;
const Vec3 = math.Vec3;
const Vec3d = math.Vec3d;

pub const Error = error{ InvalidGaussianInput, UnsupportedZMatrix, NoGeometry, OutOfMemory };

/// Parse the Cartesian geometry of the first job in a Gaussian input file.
pub fn parseInput(gpa: Allocator, buf: []const u8) Error!Frame {
    var lines = text.Lines.init(buf);
    // Link0 (%...) and blank lines, then the route section starting with '#'.
    while (lines.next()) |l| {
        const t = std.mem.trim(u8, l, " \t");
        if (t.len > 0 and t[0] == '#') break;
    } else return error.InvalidGaussianInput;
    // Rest of the route section, up to a blank line.
    while (lines.next()) |l| if (text.isBlank(l)) break;
    // Title section, up to a blank line.
    var title: []const u8 = "";
    while (lines.next()) |l| {
        if (text.isBlank(l)) break;
        if (title.len == 0) title = std.mem.trim(u8, l, " \t");
    }
    // Charge / multiplicity (possibly several pairs for ONIOM/fragments).
    _ = lines.next() orelse return error.InvalidGaussianInput;

    var b: structure.FrameBuilder = .{};
    defer b.deinit(gpa);
    while (lines.next()) |l| {
        if (text.isBlank(l)) break;
        var toks: [8][]const u8 = undefined;
        var nt: usize = 0;
        var it = text.tokens(l);
        while (it.next()) |t| {
            if (nt == toks.len) break;
            toks[nt] = t;
            nt += 1;
        }
        // "C x y z" or "C flag x y z" (flag = freeze code, an integer).
        const xyz: []const []const u8 = switch (nt) {
            4 => toks[1..4],
            5 => if (isInt(toks[1])) toks[2..5] else return error.UnsupportedZMatrix,
            else => if (nt > 5 and isInt(toks[1])) toks[2..5] else return error.UnsupportedZMatrix,
        };
        var p: [3]f32 = undefined;
        for (xyz, 0..) |s, k| p[k] = @floatCast(text.parseFloat(s) catch return error.UnsupportedZMatrix);
        try b.append(gpa, elements.parseLabel(toks[0]) orelse 0, p);
    }
    if (b.len() == 0) return error.NoGeometry;
    var f = try b.finish(gpa);
    if (title.len > 0) f.comment = gpa.dupe(u8, title) catch |e| {
        f.deinit(gpa);
        return e;
    };
    return f;
}

fn isInt(s: []const u8) bool {
    _ = std.fmt.parseInt(i32, s, 10) catch return false;
    return true;
}

/// Parse every geometry in a Gaussian output file. Prefers "Input orientation"
/// (a consistent frame across steps) and falls back to "Standard orientation".
/// Each frame gets the most recent "SCF Done" (or external "Recovered energy")
/// printed after it. IRC jobs are put in the order of the path (see `Irc`).
pub fn parseOutput(gpa: Allocator, buf: []const u8) Error![]Frame {
    const has_input = std.mem.indexOf(u8, buf, "Input orientation:") != null or
        std.mem.indexOf(u8, buf, "Z-Matrix orientation:") != null;

    var frames: std.ArrayList(Frame) = .empty;
    errdefer {
        for (frames.items) |*f| f.deinit(gpa);
        frames.deinit(gpa);
    }
    var irc: Irc = .{};
    defer irc.points.deinit(gpa);
    var b: structure.FrameBuilder = .{};
    defer b.deinit(gpa);

    var lines = text.Lines.init(buf);
    while (lines.next()) |l| {
        const t = std.mem.trim(u8, l, " \t");
        const is_geom = if (has_input)
            std.mem.eql(u8, t, "Input orientation:") or std.mem.eql(u8, t, "Z-Matrix orientation:")
        else
            std.mem.eql(u8, t, "Standard orientation:");
        if (is_geom) {
            // dashes, two header lines, dashes
            for (0..4) |_| _ = lines.next();
            b.clear();
            while (lines.next()) |row| {
                if (std.mem.indexOf(u8, row, "-----") != null) break;
                var toks: [8][]const u8 = undefined;
                var nt: usize = 0;
                var it = text.tokens(row);
                while (it.next()) |tok| {
                    if (nt == toks.len) break;
                    toks[nt] = tok;
                    nt += 1;
                }
                if (nt < 5) break;
                const z = std.fmt.parseInt(u8, toks[1], 10) catch 0;
                var p: [3]f32 = undefined;
                for (0..3) |k| p[k] = @floatCast(text.parseFloat(toks[nt - 3 + k]) catch 0);
                try b.append(gpa, if (z <= elements.max_z) z else 0, p);
            }
            if (b.len() > 0) {
                try frames.ensureUnusedCapacity(gpa, 1);
                frames.appendAssumeCapacity(try b.finish(gpa));
                irc.geometries += 1;
            }
        } else if (std.mem.startsWith(u8, t, "Point Number:")) {
            try irc.point(gpa, t, frames.items.len);
        } else if (std.mem.startsWith(u8, t, "Integration on MW PES will use step size") and std.mem.endsWith(u8, t, "sqrt(amu)*bohr.")) {
            irc.mass_weighted = true;
        } else if (std.mem.startsWith(u8, t, "NET REACTION COORDINATE UP TO THIS POINT")) {
            irc.net(t, frames.items.len);
        } else if (t.len > 0 and t[0] == '#') {
            irc.route(t, &lines);
        } else if (std.mem.startsWith(u8, t, "Calculation of FORWARD path")) {
            irc.forward = true;
        } else if (std.mem.startsWith(u8, t, "Calculation of REVERSE path")) {
            irc.reverse = true;
        } else if (std.mem.startsWith(u8, t, "Entering Link 1 ")) {
            try irc.finishJob(gpa, &frames);
        } else if (std.mem.startsWith(u8, t, "SCF Done:") or std.mem.startsWith(u8, t, "Recovered energy=")) {
            // "Recovered energy=" is printed by external-program jobs (e.g. xTB).
            if (frames.items.len == 0) continue;
            if (std.mem.indexOfScalar(u8, t, '=')) |eq| {
                var it = text.tokens(t[eq + 1 ..]);
                if (it.next()) |v| {
                    frames.items[frames.items.len - 1].energy = text.parseFloat(v) catch null;
                }
            }
        }
    }
    try irc.finishJob(gpa, &frames);
    if (frames.items.len == 0) return error.NoGeometry;
    return frames.toOwnedSlice(gpa);
}

/// Reorders the frames of an IRC job. Gaussian prints where it starts (the TS, if all
/// is well), then the forward path, then the reverse path. They go from one end over
/// the start to the other, with the larger drop in energy last, as is the convention;
/// without energies, reverse endpoint first, as in Gaussian's summary table. Which
/// path is forward is arbitrary; the coordinates keep the signs of
/// the summary table, negative on the reverse path.
/// Each geometry that became a point on the path is followed by "Point Number:".
const Irc = struct {
    const Point = struct {
        frame: usize,
        path: i32,
        /// Signed position along the path: 0 = TS, negative = reverse.
        pos: i32,
        /// Distance from point 0 along the path, as printed.
        net: ?f64,
        geometry: u32,

        fn lessThan(_: void, a: Point, b: Point) bool {
            return a.pos < b.pos;
        }
    };

    /// First frame of the current job.
    job_start: usize = 0,
    /// A reverse path was calculated or asked for. It is path 2, or path 1 if it's the only one.
    reverse: bool = false,
    /// So was a forward one.
    forward: bool = false,
    mass_weighted: bool = false,
    /// How many there were in the file.
    geometries: u32 = 0,
    points: std.ArrayList(Point) = .empty,

    /// "Point Number:  31          Path Number:   2" after `n_frames` frames.
    fn point(irc: *Irc, gpa: Allocator, line: []const u8, n_frames: usize) !void {
        if (n_frames <= irc.job_start) return;
        var it = text.tokens(line);
        var nums: [2]i32 = undefined;
        var k: usize = 0;
        while (it.next()) |tok| {
            const v = std.fmt.parseInt(i32, tok, 10) catch continue;
            if (k < 2) nums[k] = v;
            k += 1;
        }
        if (k != 2) return;
        const frame = n_frames - 1;
        // One point per geometry.
        if (irc.points.items.len > 0 and irc.points.items[irc.points.items.len - 1].frame == frame) return;
        try irc.points.append(gpa, .{
            .frame = frame,
            .path = nums[1],
            .pos = nums[0],
            // Nothing more is printed for point 0.
            .net = if (nums[0] == 0) 0 else null,
            .geometry = irc.geometries,
        });
    }

    /// The route section, up to a line of dashes. Gaussian breaks its lines anywhere.
    fn route(irc: *Irc, first: []const u8, lines: *text.Lines) void {
        var buf: [2048]u8 = undefined;
        var w: std.Io.Writer = .fixed(&buf);
        w.writeAll(first) catch return;
        while (lines.next()) |l| {
            const t = std.mem.trim(u8, l, " \t\r");
            if (t.len == 0 or std.mem.startsWith(u8, t, "---")) break;
            w.writeAll(t) catch return;
        }
        const all = w.buffered();
        if (std.ascii.findIgnoreCase(all, "irc") != null and std.ascii.findIgnoreCase(all, "reverse") != null) irc.reverse = true;
    }

    /// "NET REACTION COORDINATE UP TO THIS POINT =    0.25640" after a point.
    fn net(irc: *Irc, line: []const u8, n_frames: usize) void {
        if (irc.points.items.len == 0) return;
        const p = &irc.points.items[irc.points.items.len - 1];
        if (p.frame + 1 != n_frames or p.net != null) return;
        const eq = std.mem.findScalar(u8, line, '=') orelse return;
        const v = text.parseFloat(std.mem.trim(u8, line[eq + 1 ..], " \t")) catch return;
        if (std.math.isFinite(v)) p.net = v;
    }

    /// Sort the current job's points and drop its other geometries
    /// (unconverged corrector steps, and the endpoint printed again at the end).
    fn finishJob(irc: *Irc, gpa: Allocator, frames: *std.ArrayList(Frame)) !void {
        const pts = irc.points.items;
        if (pts.len > 0) {
            var two_paths = false;
            for (pts) |p| two_paths = two_paths or p.path == 2;
            for (pts) |*p| {
                if (p.path == 2 or (irc.reverse and !irc.forward and !two_paths)) p.pos = -p.pos;
            }
            std.mem.sort(Point, pts, {}, Point.lessThan);

            const job = frames.items[irc.job_start..];
            const old = try gpa.dupe(Frame, job);
            defer gpa.free(old);
            const keep = try gpa.alloc(bool, old.len);
            defer gpa.free(keep);
            @memset(keep, false);
            for (pts, 0..) |p, i| {
                job[i] = old[p.frame - irc.job_start];
                const reverse = p.pos < 0;
                job[i].path = .{
                    .number = @abs(p.pos),
                    .reverse = reverse,
                    .coordinate = if (p.net) |x| (if (reverse) -x else x) else null,
                    .geometry = p.geometry,
                    .mass_weighted = irc.mass_weighted,
                };
                keep[p.frame - irc.job_start] = true;
            }
            for (old, keep) |*f, k| if (!k) f.deinit(gpa);
            frames.shrinkRetainingCapacity(irc.job_start + pts.len);
            centreStart(frames.items[irc.job_start..]);
            if (dropsFirst(frames.items[irc.job_start..])) std.mem.reverse(Frame, frames.items[irc.job_start..]);
        }
        irc.points.clearRetainingCapacity();
        irc.reverse = false;
        irc.forward = false;
        irc.mass_weighted = false;
        irc.job_start = frames.items.len;
    }

    /// Gaussian prints point 0 where the input had it, and all others with their centre
    /// of mass at the origin. Put it there too, if that is really how the others are.
    fn centreStart(points: []Frame) void {
        // As near as printed coordinates get.
        const tolerance = 2e-3;
        var others: usize = 0;
        for (points) |f| {
            if (f.path.?.number == 0) continue;
            const at = centreOfMass(f) orelse return;
            if (length(at) > tolerance) return;
            others += 1;
        }
        // One could be there by chance.
        if (others < 2) return;
        for (points) |*f| {
            if (f.path.?.number != 0) continue;
            const at = centreOfMass(f.*) orelse return;
            if (length(at) <= tolerance) continue;
            for (f.positions) |*p| p.* -= @as(Vec3, @floatCast(at));
            f.path.?.moved = @floatCast(length(at));
        }
    }

    fn length(v: Vec3d) f64 {
        return @sqrt(@reduce(.Add, v * v));
    }

    /// Null if a mass isn't known.
    fn centreOfMass(f: Frame) ?Vec3d {
        var sum: Vec3d = @splat(0);
        var total: f64 = 0;
        for (f.numbers, f.positions) |z, p| {
            const m = masses.mainIsotope(z) orelse return null;
            total += m;
            sum += @as(Vec3d, @splat(m)) * @as(Vec3d, @floatCast(p));
        }
        if (total == 0) return null;
        return sum / @as(Vec3d, @splat(total));
    }

    /// Whether the energy drops more towards the first frame than towards the last.
    fn dropsFirst(points: []const Frame) bool {
        const first = points[0].energy orelse return false;
        const last = points[points.len - 1].energy orelse return false;
        return first < last;
    }
};

test "gaussian IRC is in the order of the path" {
    const gpa = std.testing.allocator;
    const Step = struct { x: []const u8, after: []const u8 };
    const ts: Step = .{ .x = "0.0", .after = " SCF Done:  E(R) =  -1.0 A.U.\n Point Number:   0          Path Number:   1\n" };
    const f1: Step = .{ .x = "1.0", .after = " SCF Done:  E(R) =  -1.1 A.U.\n Point Number:   1          Path Number:   1\n" };
    const f2: Step = .{ .x = "2.0", .after = " Point Number:   2          Path Number:   1\n Calculation of FORWARD path complete.\n" };
    const r1: Step = .{ .x = "-1.0", .after = " Point Number:   1          Path Number:   2\n" };
    const r2: Step = .{ .x = "-2.0", .after = " Point Number:   2          Path Number:   2\n Calculation of REVERSE path complete.\n" };
    const b1: Step = .{ .x = "-1.0", .after = " Point Number:   1          Path Number:   1\n Calculation of REVERSE path complete.\n" };
    const extra: Step = .{ .x = "9.0", .after = "" };
    const opt: Step = .{ .x = "7.0", .after = " Entering Link 1 = l1.exe PID= 1.\n" };
    const Case = struct { steps: []const Step, xs: []const f32 };
    const cases = [_]Case{
        .{ .steps = &.{ ts, f1, f2, r1, r2, extra }, .xs = &.{ -2, -1, 0, 1, 2 } },
        // Still running, with a rejected corrector step before f1.
        .{ .steps = &.{ ts, extra, f1, f2, r1, extra }, .xs = &.{ -1, 0, 1, 2 } },
        .{ .steps = &.{ ts, f1, f2 }, .xs = &.{ 0, 1, 2 } },
        // Reverse direction only: printed as path 1.
        .{ .steps = &.{ ts, b1 }, .xs = &.{ -1, 0 } },
        // Another job before the IRC keeps its frames.
        .{ .steps = &.{ extra, opt, ts, f1, r1 }, .xs = &.{ 9, 7, -1, 0, 1 } },
    };
    for (cases) |cs| {
        var src: std.ArrayList(u8) = .empty;
        defer src.deinit(gpa);
        for (cs.steps) |s| {
            try src.appendSlice(gpa, " Input orientation:\n ---\n h\n h\n ---\n 1 8 0 ");
            try src.appendSlice(gpa, s.x);
            try src.appendSlice(gpa, " 0.0 0.0\n -----\n");
            try src.appendSlice(gpa, s.after);
        }
        const frames = try parseOutput(gpa, src.items);
        defer {
            for (frames) |*f| f.deinit(gpa);
            gpa.free(frames);
        }
        try std.testing.expectEqual(cs.xs.len, frames.len);
        for (cs.xs, frames) |x, f| {
            try std.testing.expectEqual(x, f.positions[0][0]);
            if (x == 1) try std.testing.expectEqual(@as(?f64, -1.1), f.energy);
        }
    }
}

test "gaussian IRC: coordinates, and the larger drop last" {
    const gpa = std.testing.allocator;
    const Step = struct { x: i32, e: ?f64, number: i32, path: i32, net: ?f64, after: []const u8 = "" };
    const ts: Step = .{ .x = 0, .e = -1, .number = 0, .path = 1, .net = null };
    const f1: Step = .{ .x = 1, .e = -1.1, .number = 1, .path = 1, .net = 0.25 };
    const f2: Step = .{ .x = 2, .e = -1.3, .number = 2, .path = 1, .net = 0.5 };
    const low: Step = .{ .x = -2, .e = -1.9, .number = 2, .path = 2, .net = 0.6 };
    const r1: Step = .{ .x = -1, .e = -1.2, .number = 1, .path = 2, .net = 0.3 };
    const unfinished: Step = .{ .x = -1, .e = -1.05, .number = 1, .path = 2, .net = null };
    const unknown: Step = .{ .x = 0, .e = null, .number = 0, .path = 1, .net = null };
    const cut: Step = .{ .x = -1, .e = -1.2, .number = 1, .path = 1, .net = 0.3 };
    const both: Step = .{ .x = 1, .e = -1.2, .number = 1, .path = 1, .net = 0.25, .after = " Calculation of FORWARD path complete.\n Calculation of REVERSE path complete.\n" };
    const only: Step = .{ .x = -1, .e = -1.2, .number = 1, .path = 1, .net = 0.3, .after = " Calculation of REVERSE path complete.\n" };
    const Case = struct { route: []const u8 = "", steps: []const Step, xs: []const i32, coordinates: []const ?f64, geometries: []const u32 };
    for ([_]Case{
        .{ .steps = &.{ ts, f1, f2, r1 }, .xs = &.{ -1, 0, 1, 2 }, .coordinates = &.{ -0.3, 0, 0.25, 0.5 }, .geometries = &.{ 4, 1, 2, 3 } },
        // Lower on the reverse side: that goes last, and keeps its sign.
        .{ .steps = &.{ ts, f1, f2, r1, low }, .xs = &.{ 2, 1, 0, -1, -2 }, .coordinates = &.{ 0.5, 0.25, 0, -0.3, -0.6 }, .geometries = &.{ 3, 2, 1, 4, 5 } },
        // Only one side: down from the TS.
        .{ .steps = &.{ ts, only }, .xs = &.{ 0, -1 }, .coordinates = &.{ 0, -0.3 }, .geometries = &.{ 1, 2 } },
        .{ .steps = &.{ ts, f1, f2 }, .xs = &.{ 0, 1, 2 }, .coordinates = &.{ 0, 0.25, 0.5 }, .geometries = &.{ 1, 2, 3 } },
        // Without the starting point's energy the ends still say it.
        .{ .steps = &.{ unknown, f1, low }, .xs = &.{ 1, 0, -2 }, .coordinates = &.{ 0.25, 0, -0.6 }, .geometries = &.{ 2, 1, 3 } },
        // Only the reverse path was asked for, and it isn't finished.
        .{ .route = " # irc=(calcfc,\n reverse) hf\n ---\n", .steps = &.{ ts, cut }, .xs = &.{ 0, -1 }, .coordinates = &.{ 0, -0.3 }, .geometries = &.{ 1, 2 } },
        // Both were, and the reverse path has no points.
        .{ .steps = &.{ ts, both }, .xs = &.{ 0, 1 }, .coordinates = &.{ 0, 0.25 }, .geometries = &.{ 1, 2 } },
        // Cut off before the coordinate was printed.
        .{ .steps = &.{ ts, f1, unfinished }, .xs = &.{ -1, 0, 1 }, .coordinates = &.{ null, 0, 0.25 }, .geometries = &.{ 3, 1, 2 } },
    }) |case| {
        var src: std.Io.Writer.Allocating = .init(gpa);
        defer src.deinit();
        const w = &src.writer;
        const weighted = case.xs.len == 4;
        try w.writeAll(case.route);
        if (weighted) try w.writeAll("    Integration on MW PES will use step size of   0.2564 sqrt(amu)*bohr.\n");
        for (case.steps) |s| {
            try w.print(" Input orientation:\n ---\n h\n h\n ---\n 1 8 0 {d}.0 0.0 0.0\n -----\n", .{s.x});
            if (s.e) |e| try w.print(" SCF Done:  E(R) =  {d}     A.U. after   10 cycles\n", .{e});
            try w.print(" Point Number:   {d}          Path Number:   {d}\n", .{ s.number, s.path });
            if (s.net) |x| try w.print("   CHANGE IN THE REACTION COORDINATE =    0.1\n   NET REACTION COORDINATE UP TO THIS POINT =    {d}\n", .{x});
            try w.writeAll(s.after);
        }
        const frames = try parseOutput(gpa, src.written());
        defer {
            for (frames) |*f| f.deinit(gpa);
            gpa.free(frames);
        }
        try std.testing.expectEqual(case.xs.len, frames.len);
        for (frames, case.xs, case.coordinates, case.geometries) |f, x, coordinate, geometry| {
            try std.testing.expectEqual(@as(f32, @floatFromInt(x)), f.positions[0][0]);
            try std.testing.expectEqual(coordinate, f.path.?.coordinate);
            try std.testing.expectEqual(x < 0, f.path.?.reverse);
            try std.testing.expectEqual(@abs(x), f.path.?.number);
            try std.testing.expectEqual(geometry, f.path.?.geometry);
            try std.testing.expectEqual(weighted, f.path.?.mass_weighted);
        }
    }
}

test "gaussian IRC: point 0 is put on its centre of mass, as the other points are" {
    const gpa = std.testing.allocator;
    const Point = struct { off: f32, bond: f32, number: u32, path: u32 };
    const Case = struct { points: []const Point, moved: f32 };
    for ([_]Case{
        .{ .points = &.{ .{ .off = 0.06, .bond = 1, .number = 0, .path = 1 }, .{ .off = 0, .bond = 1.01, .number = 1, .path = 1 }, .{ .off = 0, .bond = 1.02, .number = 2, .path = 1 }, .{ .off = 0, .bond = 0.99, .number = 1, .path = 2 } }, .moved = 0.06 },
        // Already there.
        .{ .points = &.{ .{ .off = 0, .bond = 1, .number = 0, .path = 1 }, .{ .off = 0, .bond = 1.01, .number = 1, .path = 1 }, .{ .off = 0, .bond = 1.02, .number = 2, .path = 1 } }, .moved = 0 },
        // The others aren't: other masses, or not how it is done.
        .{ .points = &.{ .{ .off = 0.06, .bond = 1, .number = 0, .path = 1 }, .{ .off = 0.2, .bond = 1.01, .number = 1, .path = 1 }, .{ .off = 0, .bond = 1.02, .number = 2, .path = 1 } }, .moved = 0 },
        // Too few to tell.
        .{ .points = &.{ .{ .off = 0.06, .bond = 1, .number = 0, .path = 1 }, .{ .off = 0, .bond = 1.01, .number = 1, .path = 1 } }, .moved = 0 },
    }) |case| {
        var src: std.Io.Writer.Allocating = .init(gpa);
        defer src.deinit();
        for (case.points) |p| {
            // Two fluorines about their centre.
            try src.writer.print(" Input orientation:\n ---\n h\n h\n ---\n 1 9 0 {d} 0.0 0.0\n 2 9 0 {d} 0.0 0.0\n -----\n Point Number: {d} Path Number: {d}\n", .{ p.off - p.bond / 2, p.off + p.bond / 2, p.number, p.path });
        }
        const frames = try parseOutput(gpa, src.written());
        defer {
            for (frames) |*f| f.deinit(gpa);
            gpa.free(frames);
        }
        for (frames) |f| {
            const start = f.path.?.number == 0;
            try std.testing.expectApproxEqAbs(if (start) case.moved else 0, f.path.?.moved, 1e-5);
            if (start and case.moved > 0) try std.testing.expectApproxEqAbs(-0.5, f.positions[0][0], 1e-5);
        }
    }
}

test "gaussian IRC: running out of memory leaks nothing" {
    const log = " Input orientation:\n ---\n h\n h\n ---\n 1 8 0 0.0 0.0 0.0\n -----\n Point Number: 0  Path Number: 1\n" ++
        " Input orientation:\n ---\n h\n h\n ---\n 1 8 0 1.0 0.0 0.0\n -----\n Point Number: 1  Path Number: 1\n";
    const run = struct {
        fn run(gpa: Allocator) !void {
            const frames = try parseOutput(gpa, log);
            for (frames) |*f| f.deinit(gpa);
            gpa.free(frames);
        }
    }.run;
    try std.testing.checkAllAllocationFailures(std.testing.allocator, run, .{});
}

test "gaussian input" {
    const gpa = std.testing.allocator;
    const src =
        \\%chk=water.chk
        \\%mem=1GB
        \\#p B3LYP/6-31G(d)
        \\ opt freq
        \\
        \\Water opt
        \\
        \\0 1
        \\O    0.000000   0.000000   0.117300
        \\H-H_  0   0.000000   0.757200  -0.469200
        \\H(Iso=2)    0.000000  -0.757200  -0.469200
        \\
        \\
    ;
    var f = try parseInput(gpa, src);
    defer f.deinit(gpa);
    try std.testing.expectEqual(@as(usize, 3), f.len());
    try std.testing.expectEqualSlices(u8, &.{ 8, 1, 1 }, f.numbers);
    try std.testing.expectApproxEqAbs(@as(f32, 0.7572), f.positions[1][1], 1e-6);
    try std.testing.expectEqualStrings("Water opt", f.comment);
}

test "gaussian z-matrix is rejected" {
    const src = "# hf\n\nt\n\n0 1\nO\nH 1 0.96\n\n";
    try std.testing.expectError(error.UnsupportedZMatrix, parseInput(std.testing.allocator, src));
}

test "gaussian output" {
    const gpa = std.testing.allocator;
    const src =
        \\                          Input orientation:
        \\ ---------------------------------------------------------------------
        \\ Center     Atomic      Atomic             Coordinates (Angstroms)
        \\ Number     Number       Type             X           Y           Z
        \\ ---------------------------------------------------------------------
        \\      1          8           0        0.000000    0.000000    0.117300
        \\      2          1           0        0.000000    0.757200   -0.469200
        \\ ---------------------------------------------------------------------
        \\                         Standard orientation:
        \\ ---------------------------------------------------------------------
        \\ Center     Atomic      Atomic             Coordinates (Angstroms)
        \\ Number     Number       Type             X           Y           Z
        \\ ---------------------------------------------------------------------
        \\      1          8           0        9.000000    0.000000    0.117300
        \\      2          1           0        9.000000    0.757200   -0.469200
        \\ ---------------------------------------------------------------------
        \\ SCF Done:  E(RB3LYP) =  -76.4089533     A.U. after   10 cycles
        \\                          Input orientation:
        \\ ---------------------------------------------------------------------
        \\ Center     Atomic      Atomic             Coordinates (Angstroms)
        \\ Number     Number       Type             X           Y           Z
        \\ ---------------------------------------------------------------------
        \\      1          8           0        0.000000    0.000000    0.120000
        \\      2          1           0        0.000000    0.760000   -0.470000
        \\ ---------------------------------------------------------------------
        \\ SCF Done:  E(RB3LYP) =  -76.4090000     A.U. after    6 cycles
    ;
    const frames = try parseOutput(gpa, src);
    defer {
        for (frames) |*f| f.deinit(gpa);
        gpa.free(frames);
    }
    try std.testing.expectEqual(@as(usize, 2), frames.len);
    try std.testing.expectApproxEqAbs(@as(f32, 0), frames[0].positions[0][0], 1e-6);
    try std.testing.expectApproxEqAbs(@as(f64, -76.4089533), frames[0].energy.?, 1e-9);
    try std.testing.expectApproxEqAbs(@as(f64, -76.409), frames[1].energy.?, 1e-9);
}
