//! How much of the window around its centre isn't covered by panels, so that fitting
//! the view can keep what it shows clear of them while it stays in the middle.
const std = @import("std");

pub const Rect = struct { x0: f32, y0: f32, x1: f32, y1: f32 };

/// The free part of the window, in pixels: its centre, from the window's, with y down,
/// and half its width and height.
pub const Room = struct { center: [2]f32, half: [2]f32 };

/// Never less than this share of the window, even under many panels.
const least = 0.15;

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
        if (across_x and across_y) {
            // A panel reaching past the centre still bounds the outer edge it sits
            // against (e.g. a tall timeline dragged past halfway); a floating panel
            // over the middle is skipped.
            const edge_tol = 32;
            const at_left = r.x0 <= edge_tol;
            const at_right = r.x1 >= width - edge_tol;
            const at_top = r.y0 <= edge_tol;
            const at_bottom = r.y1 >= height - edge_tol;
            const horiz = at_left != at_right;
            const vert = at_top != at_bottom;
            if (!horiz and !vert) continue;
            const pick_vert = vert and (!horiz or (r.x1 - r.x0) / width >= (r.y1 - r.y0) / height);
            if (pick_vert) {
                if (at_top) top = @max(top, r.y1) else bottom = @min(bottom, r.y0);
            } else {
                if (at_left) left = @max(left, r.x1) else right = @min(right, r.x0);
            }
            continue;
        }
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

test "a tall timeline or wide side panel reaching past the centre still bounds its side" {
    const menu: Rect = .{ .x0 = 0, .y0 = 0, .x1 = 1400, .y1 = 20 };
    // Timeline dragged past halfway (y0 = 320 < cy = 450, y1 = 900).
    const tall_timeline: Rect = .{ .x0 = 0, .y0 = 320, .x1 = 1400, .y1 = 900 };
    try testing.expectEqual(
        Room{ .center = .{ 0, -280 }, .half = .{ 700, 150 } },
        of(1400, 900, &.{ menu, tall_timeline }),
    );
    // Wide Inspector stretched past horizontal midpoint (x1 = 800 > cx = 700).
    const wide_inspector: Rect = .{ .x0 = 8, .y0 = 30, .x1 = 800, .y1 = 850 };
    try testing.expectEqual(
        Room{ .center = .{ 400, 0 }, .half = .{ 300, 450 } },
        of(1400, 900, &.{wide_inspector}),
    );
    // A floating panel sitting dead centre (not near any edge) is still skipped.
    try testing.expectEqual(
        Room{ .center = .{ 0, 0 }, .half = .{ 700, 450 } },
        of(1400, 900, &.{.{ .x0 = 550, .y0 = 350, .x1 = 850, .y1 = 550 }}),
    );
}
