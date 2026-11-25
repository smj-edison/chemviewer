//! How high the timeline's plots are, and the panel they are in. Lengths are in font
//! sizes, so that they stay right at any UI scale.
const std = @import("std");

/// One plot.
pub const Slot = struct {
    height: f32 = default_height,
    collapsed: bool = false,

    pub const default_height: f32 = 4.3;
    const least: f32 = 2.5;
    const most: f32 = 40;

    /// Only its label.
    pub const collapsed_height: f32 = 1.5;

    /// Dragged to a height; a collapsed one opens.
    pub fn resize(s: *Slot, height: f32) void {
        if (!std.math.isFinite(height)) return;
        s.height = std.math.clamp(height, least, most);
        s.collapsed = false;
    }

    fn natural(s: Slot) f32 {
        return if (s.collapsed) collapsed_height else s.height;
    }
};

/// The part of the panel that has the plots.
pub const Panel = struct {
    /// What the user dragged it to (null = as the plots need, up to half the window).
    height: ?f32 = null,

    const default_share = 0.5;
    const most_share = 2.0 / 3.0;

    /// How high it is, in a window that high, with plots that need `content`.
    pub fn view(p: Panel, needed: f32, window: f32) f32 {
        const least = Slot.default_height;
        const h = p.height orelse return @min(needed, @max(window * default_share, least));
        return std.math.clamp(h, @min(least, needed), @max(window * most_share, least));
    }

    pub fn resize(p: *Panel, height: f32, window: f32) void {
        if (!std.math.isFinite(height)) return;
        p.height = std.math.clamp(height, Slot.collapsed_height, @max(window * most_share, Slot.default_height));
    }
};

/// What the plots need together.
pub fn content(slots: []const Slot) f32 {
    var sum: f32 = 0;
    for (slots) |s| sum += s.natural();
    return sum;
}

/// How much higher plots are drawn than they are, to fill a panel that is higher than
/// they need. Collapsed ones aren't.
pub fn stretch(slots: []const Slot, view: f32) f32 {
    var open: f32 = 0;
    var closed: f32 = 0;
    for (slots) |s| {
        if (s.collapsed) closed += s.natural() else open += s.natural();
    }
    return if (open > 0) @max((view - closed) / open, 1) else 1;
}

pub fn drawn(s: Slot, stretched: f32) f32 {
    return if (s.collapsed) Slot.collapsed_height else s.height * stretched;
}

const testing = std.testing;

test "plots are as high as they were dragged, within reason, and dragging opens them" {
    var s: Slot = .{ .collapsed = true };
    try testing.expectEqual(Slot.collapsed_height, content(&.{s}));
    s.resize(10);
    try testing.expectEqual(10, content(&.{s}));
    for ([_][2]f32{ .{ -5, Slot.least }, .{ 1e9, Slot.most } }) |x| {
        s.resize(x[0]);
        try testing.expectEqual(x[1], s.height);
    }
    s.resize(10);
    s.resize(std.math.nan(f32));
    try testing.expectEqual(10, s.height);
    // It is as high as before when opened again.
    s.collapsed = true;
    s.collapsed = false;
    try testing.expectEqual(10, content(&.{s}));
}

test "the panel has what the plots need up to half the window, or what it was dragged to up to two thirds" {
    var p: Panel = .{};
    try testing.expectEqual(8.6, p.view(8.6, 60));
    try testing.expectEqual(30, p.view(90, 60));
    p.resize(38, 60);
    try testing.expectEqual(38, p.view(90, 60));
    p.resize(100, 60);
    try testing.expectApproxEqAbs(40, p.view(90, 60), 1e-4);
    // A smaller window later.
    try testing.expectApproxEqAbs(20, p.view(90, 30), 1e-4);
    // Not smaller than a plot, but the collapsed ones may be.
    p.resize(0, 60);
    try testing.expectEqual(Slot.default_height, p.view(90, 60));
    try testing.expectEqual(Slot.collapsed_height, p.view(Slot.collapsed_height, 60));
    p.resize(std.math.inf(f32), 60);
    try testing.expectEqual(Slot.default_height, p.view(90, 60));
    // Tiny windows.
    try testing.expectEqual(Slot.default_height, (Panel{}).view(90, 1));
}

test "plots fill a panel that is higher than they need" {
    const slots = [_]Slot{ .{ .height = 4 }, .{ .collapsed = true }, .{ .height = 6 } };
    for ([_]f32{ 5, 11.5, 21.5, 40 }) |view| {
        const k = stretch(&slots, view);
        var sum: f32 = 0;
        for (slots) |s| sum += drawn(s, k);
        try testing.expectApproxEqAbs(@max(view, 11.5), sum, 1e-4);
        try testing.expectEqual(Slot.collapsed_height, drawn(slots[1], k));
    }
    try testing.expectEqual(1, stretch(&.{.{ .collapsed = true }}, 50));
    try testing.expectEqual(1, stretch(&.{}, 50));
}
