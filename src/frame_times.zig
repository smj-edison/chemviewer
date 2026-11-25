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

pub const parts_len = std.enums.values(Part).len;

pub const Summary = struct {
    /// Of the frames there are, which may be fewer than asked.
    frames: usize,
    fps: f32,
    /// The median and slowest, in milliseconds.
    median: [parts_len]f32,
    slowest_interval: f32,
};

/// Of any number of frames; `buf` is as long as they are. The app only draws when
/// something happens, so a long pause between frames isn't lag, and isn't counted.
pub fn summarize(intervals: []const u32, parts: []const [parts_len]u32, buf: []u32) Summary {
    const n = intervals.len;
    var s: Summary = .{ .frames = n, .fps = 0, .median = @splat(0), .slowest_interval = 0 };
    if (n == 0) return s;
    for (0..parts_len) |p| {
        for (parts, buf[0..n]) |x, *b| b.* = x[p];
        std.mem.sort(u32, buf[0..n], {}, std.sort.asc(u32));
        s.median[p] = @as(f32, @floatFromInt(buf[n / 2])) / 1000;
    }
    var total: u64 = 0;
    var counted: usize = 0;
    for (intervals) |us| {
        // Idle, not slow.
        if (us > 250_000 or us == 0) continue;
        total += us;
        counted += 1;
        s.slowest_interval = @max(s.slowest_interval, @as(f32, @floatFromInt(us)) / 1000);
    }
    if (counted > 0 and total > 0) s.fps = @as(f32, @floatFromInt(counted)) * 1e6 / @as(f32, @floatFromInt(total));
    return s;
}

pub const FrameTimes = struct {
    const size = 120;

    /// Microseconds, per frame and part; and between the starts of frames.
    parts: [size][parts_len]u32 = std.mem.zeroes([size][parts_len]u32),
    intervals: [size]u32 = @splat(0),
    count: usize = 0,

    pub fn add(t: *FrameTimes, interval_us: u32, parts: [parts_len]u32) void {
        const i = t.count % size;
        t.parts[i] = parts;
        t.intervals[i] = interval_us;
        t.count += 1;
    }

    /// Of the last `last` frames.
    pub fn summary(t: *const FrameTimes, last: usize) Summary {
        const n = @min(@min(last, size), t.count);
        var intervals: [size]u32 = undefined;
        var parts: [size][parts_len]u32 = undefined;
        for (0..n) |k| {
            const i = (t.count - 1 - k) % size;
            intervals[k] = t.intervals[i];
            parts[k] = t.parts[i];
        }
        var buf: [size]u32 = undefined;
        return summarize(intervals[0..n], parts[0..n], &buf);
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
