//! How long the last frames took, and in what: to see where lag comes from.
const std = @import("std");

pub const Part = enum {
    /// Input, loading and the UI.
    ui,
    /// Building the scene again, when it changed.
    scene,
    /// Waiting for the GPU or the screen.
    wait,
    /// Recording and handing over the frame.
    draw,
};

pub const FrameTimes = struct {
    const size = 120;

    /// Microseconds, per frame and part; and between the starts of frames.
    parts: [size][std.enums.values(Part).len]u32 = std.mem.zeroes([size][std.enums.values(Part).len]u32),
    intervals: [size]u32 = @splat(0),
    count: usize = 0,

    pub fn add(t: *FrameTimes, interval_us: u32, parts: [std.enums.values(Part).len]u32) void {
        const i = t.count % size;
        t.parts[i] = parts;
        t.intervals[i] = interval_us;
        t.count += 1;
    }

    pub const Summary = struct {
        /// Of the frames there are, which may be fewer than asked.
        frames: usize,
        fps: f32,
        /// The median and slowest, in milliseconds.
        median: [std.enums.values(Part).len]f32,
        slowest_interval: f32,
    };

    /// Of the last `last` frames. The app only draws when something happens, so a
    /// long pause between frames isn't lag; those count as the screen's rate.
    pub fn summary(t: *const FrameTimes, last: usize) Summary {
        const n = @min(@min(last, size), t.count);
        var s: Summary = .{ .frames = n, .fps = 0, .median = @splat(0), .slowest_interval = 0 };
        if (n == 0) return s;
        var buf: [size]u32 = undefined;
        for (std.enums.values(Part), 0..) |_, p| {
            for (0..n) |k| buf[k] = t.parts[(t.count - 1 - k) % size][p];
            std.mem.sort(u32, buf[0..n], {}, std.sort.asc(u32));
            s.median[p] = @as(f32, @floatFromInt(buf[n / 2])) / 1000;
        }
        var total: u64 = 0;
        var counted: usize = 0;
        for (0..n) |k| {
            const us = t.intervals[(t.count - 1 - k) % size];
            // Idle, not slow.
            if (us > 250_000) continue;
            total += us;
            counted += 1;
            s.slowest_interval = @max(s.slowest_interval, @as(f32, @floatFromInt(us)) / 1000);
        }
        if (counted > 0 and total > 0) s.fps = @as(f32, @floatFromInt(counted)) * 1e6 / @as(f32, @floatFromInt(total));
        return s;
    }
};

const testing = std.testing;

test "medians per part, frames per second, and pauses that aren't lag" {
    var t: FrameTimes = .{};
    try testing.expectEqual(0, t.summary(60).frames);
    for (0..300) |i| t.add(if (i % 50 == 0) 2_000_000 else 16_667, .{ @intCast(1000 + i % 3), 2000, 3000, 4000 });
    const s = t.summary(60);
    try testing.expectEqual(60, s.frames);
    try testing.expectApproxEqAbs(60, s.fps, 0.1);
    try testing.expectEqual([4]f32{ 1.001, 2, 3, 4 }, s.median);
    try testing.expectApproxEqAbs(16.667, s.slowest_interval, 1e-3);
    // More than there are.
    try testing.expectEqual(120, t.summary(1000).frames);
}
