//! How much of the window around its centre isn't covered by panels, so that fitting
//! the view can keep what it shows clear of them while it stays in the middle.
const std = @import("std");

pub const Rect = struct { x0: f32, y0: f32, x1: f32, y1: f32 };

/// Half the free width and height around the centre, as shares of the window's halves.
pub const Room = struct { x: f32, y: f32 };

/// Never less than this, even under many panels.
const least = 0.3;

pub fn of(width: f32, height: f32, covered: []const Rect) Room {
    if (!(width > 0 and height > 0)) return .{ .x = 1, .y = 1 };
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
        .x = @max(@min(cx - left, right - cx) / cx, least),
        .y = @max(@min(cy - top, bottom - cy) / cy, least),
    };
}

const testing = std.testing;

test "the free room around the centre, on each side the nearer edge" {
    const timeline: Rect = .{ .x0 = 0, .y0 = 600, .x1 = 1400, .y1 = 900 };
    const menu: Rect = .{ .x0 = 0, .y0 = 0, .x1 = 1400, .y1 = 20 };
    const inspector: Rect = .{ .x0 = 8, .y0 = 30, .x1 = 306, .y1 = 590 };
    const data: Rect = .{ .x0 = 1030, .y0 = 150, .x1 = 1390, .y1 = 590 };
    try testing.expectEqual(Room{ .x = 1, .y = 1 }, of(1400, 900, &.{}));
    const r = of(1400, 900, &.{ timeline, menu, inspector, data });
    try testing.expectApproxEqAbs(150.0 / 450.0, r.y, 1e-6);
    try testing.expectApproxEqAbs(330.0 / 700.0, r.x, 1e-6);
    // A panel over the middle is left out; one past the middle is at least `least`.
    try testing.expectEqual(Room{ .x = 1, .y = 1 }, of(1400, 900, &.{.{ .x0 = 600, .y0 = 400, .x1 = 800, .y1 = 500 }}));
    try testing.expectEqual(least, of(1400, 900, &.{.{ .x0 = 0, .y0 = 460, .x1 = 1400, .y1 = 900 }}).y);
    try testing.expectEqual(Room{ .x = 1, .y = 1 }, of(0, 900, &.{timeline}));
}
