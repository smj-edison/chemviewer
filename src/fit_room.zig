//! How much of the window around its centre isn't covered by panels, so that fitting
//! the view can keep what it shows clear of them while it stays in the middle.
const std = @import("std");

pub const Rect = struct { x0: f32, y0: f32, x1: f32, y1: f32 };

/// The free part of the window, in pixels: its centre, from the window's, with y down,
/// and half its width and height.
pub const Room = struct { center: [2]f32, half: [2]f32 };

/// Never less than this share of the window, even under many panels.
const least = 0.3;

pub fn of(width: f32, height: f32, covered: []const Rect) Room {
    if (!(width > 0 and height > 0)) return .{ .center = .{ 0, 0 }, .half = .{ @max(width, 0) / 2, @max(height, 0) / 2 } };
    const cx = width / 2;
    const cy = height / 2;
    var left: f32 = 0;
    var right: f32 = width;
    var top: f32 = 0;
    var bottom: f32 = height;
    for (covered) |r| {
        // Across the centre's row or column: it bounds that way only.
        const across_x = r.x0 <= cx and r.x1 >= cx;
        const across_y = r.y0 <= cy and r.y1 >= cy;
        if (across_x and across_y) continue; // over the middle: nothing can be done
        if (across_x) {
            if (r.y1 <= cy) top = @max(top, r.y1) else bottom = @min(bottom, r.y0);
        } else if (r.x1 <= cx) {
            left = @max(left, r.x1);
        } else right = @min(right, r.x0);
    }
    return .{
        .center = .{ (left + right) / 2 - cx, (top + bottom) / 2 - cy },
        .half = .{ @max((right - left) / 2, least * cx), @max((bottom - top) / 2, least * cy) },
    };
}

const testing = std.testing;

test "the free part of the window, between the nearest edges on each side" {
    const timeline: Rect = .{ .x0 = 0, .y0 = 600, .x1 = 1400, .y1 = 900 };
    const menu: Rect = .{ .x0 = 0, .y0 = 0, .x1 = 1400, .y1 = 20 };
    const inspector: Rect = .{ .x0 = 8, .y0 = 30, .x1 = 306, .y1 = 590 };
    const data: Rect = .{ .x0 = 1030, .y0 = 150, .x1 = 1390, .y1 = 590 };
    try testing.expectEqual(Room{ .center = .{ 0, 0 }, .half = .{ 700, 450 } }, of(1400, 900, &.{}));
    try testing.expectEqual(Room{ .center = .{ -32, -140 }, .half = .{ 362, 290 } }, of(1400, 900, &.{ timeline, menu, inspector, data }));
    // A panel over the middle is left out; one past the middle leaves at least `least`.
    try testing.expectEqual(Room{ .center = .{ 0, 0 }, .half = .{ 700, 450 } }, of(1400, 900, &.{.{ .x0 = 600, .y0 = 400, .x1 = 800, .y1 = 500 }}));
    try testing.expectEqual(least * 450, of(1400, 900, &.{ .{ .x0 = 0, .y0 = 0, .x1 = 1400, .y1 = 440 }, .{ .x0 = 0, .y0 = 460, .x1 = 1400, .y1 = 900 } }).half[1]);
    try testing.expectEqual(Room{ .center = .{ 0, 0 }, .half = .{ 0, 450 } }, of(0, 900, &.{timeline}));
}

test "panels on the other sides, or wider ones, bound the same way" {
    const timeline: Rect = .{ .x0 = 0, .y0 = 600, .x1 = 1400, .y1 = 900 };
    // The inspector and the Data panel swapped.
    const swapped = of(1400, 900, &.{ timeline, .{ .x0 = 1094, .y0 = 30, .x1 = 1392, .y1 = 590 }, .{ .x0 = 10, .y0 = 150, .x1 = 370, .y1 = 590 } });
    try testing.expectEqual(Room{ .center = .{ 32, -150 }, .half = .{ 362, 300 } }, swapped);
    // Both on one side: the one that reaches furthest in.
    const both = of(1400, 900, &.{ .{ .x0 = 1100, .y0 = 0, .x1 = 1400, .y1 = 500 }, .{ .x0 = 900, .y0 = 500, .x1 = 1400, .y1 = 800 } });
    try testing.expectEqual(Room{ .center = .{ -250, 0 }, .half = .{ 450, 450 } }, both);
    // A wide one at the top bounds the top.
    try testing.expectEqual(Room{ .center = .{ 0, 100 }, .half = .{ 700, 350 } }, of(1400, 900, &.{.{ .x0 = 300, .y0 = 0, .x1 = 1100, .y1 = 200 }}));
}
