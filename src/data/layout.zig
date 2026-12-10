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

    /// How high it is, in a window that high, with plots that need `needed`, and the
    /// rest of the timeline (its axis and buttons) taking `rest`.
    pub fn view(p: Panel, needed: f32, window: f32, rest: f32) f32 {
        const least = Slot.default_height;
        const h = p.height orelse return @min(needed, @max(window * default_share, least));
        return std.math.clamp(h, @min(least, needed), most(window, rest));
    }

    pub fn resize(p: *Panel, height: f32, window: f32, rest: f32) void {
        if (!std.math.isFinite(height)) return;
        p.height = std.math.clamp(height, Slot.collapsed_height, most(window, rest));
    }

    /// The whole timeline isn't higher than two thirds of the window.
    fn most(window: f32, rest: f32) f32 {
        return @max(window * most_share - rest, Slot.default_height);
    }
};

/// An edge being dragged. The panel hangs from the window's bottom, so dragging up makes
/// things higher, and what is below an edge stays where it is.
pub const Drag = struct {
    /// Null = the panel's.
    slot: ?usize,
    /// Where the mouse was, in font sizes, and how high it was then.
    mouse: f32,
    start: f32,
    /// Until it moves, nothing changes.
    moved: bool = false,
    /// The panel has no room to scroll in, and stays just as high as its plots.
    grows: bool = false,

    /// The mouse is at `mouse` now. False if nothing is to be changed.
    pub fn apply(d: *Drag, slots: []const *Slot, p: *Panel, mouse: f32, window: f32, rest: f32) bool {
        const by = d.mouse - mouse;
        if (!d.moved and by == 0) return false;
        const i = d.slot orelse {
            d.moved = true;
            const target = d.start + by;
            if (slots.len == 1 and !slots[0].collapsed and target < slots[0].height) {
                slots[0].resize(target);
                p.resize(slots[0].height, window, rest);
            } else p.resize(target, window, rest);
            return true;
        };
        if (i >= slots.len) return false;
        if (!d.moved) {
            d.moved = true;
            // What is drawn higher than it is now is so, and nothing else changes.
            const needed = content(slots);
            const view = p.view(needed, window, rest);
            const k = stretch(slots, view);
            for (slots) |s| if (!s.collapsed) {
                s.height *= k;
            };
            d.start = slots[i].natural();
            d.grows = needed <= view + 1e-3;
        }
        slots[i].resize(d.start + by);
        if (d.grows and p.height != null) p.resize(content(slots), window, rest);
        return true;
    }
};

/// What the plots need together.
pub fn content(slots: []const *Slot) f32 {
    var sum: f32 = 0;
    for (slots) |s| sum += s.natural();
    return sum;
}

/// How much higher plots are drawn than they are, to fill a panel that is higher than
/// they need. Collapsed ones aren't.
pub fn stretch(slots: []const *Slot, view: f32) f32 {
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

/// Target vertical scroll offset (in font sizes) while dragging `d`'s plot edge
/// inside a scrolling viewport of height `view`, so the dragged edge follows the
/// mouse while the plot is resizing and stops scrolling once it hits its limit.
pub fn dragScroll(d: Drag, slots: []const *Slot, view: f32, outer_top: f32) ?f32 {
    if (!d.moved) return null;
    const idx = d.slot orelse return null;
    if (idx >= slots.len) return null;
    const all = content(slots);
    if (all <= view) return null;
    var edge: f32 = 0;
    for (slots[0..idx]) |s| edge += s.natural();
    const clamped_mouse = d.mouse - (slots[idx].natural() - d.start);
    return std.math.clamp(edge - (clamped_mouse - outer_top), 0, all - view);
}

const testing = std.testing;

test "plots are as high as they were dragged, within reason, and dragging opens them" {
    var s: Slot = .{ .collapsed = true };
    try testing.expectEqual(Slot.collapsed_height, content(&.{&s}));
    s.resize(10);
    try testing.expectEqual(10, content(&.{&s}));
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
    try testing.expectEqual(10, content(&.{&s}));
}

test "the panel has what the plots need up to half the window, or what it was dragged to up to two thirds" {
    var p: Panel = .{};
    try testing.expectEqual(8.6, p.view(8.6, 60, 0));
    try testing.expectEqual(30, p.view(90, 60, 0));
    p.resize(38, 60, 0);
    try testing.expectEqual(38, p.view(90, 60, 0));
    p.resize(100, 60, 0);
    try testing.expectApproxEqAbs(40, p.view(90, 60, 0), 1e-4);
    // A smaller window later.
    try testing.expectApproxEqAbs(20, p.view(90, 30, 0), 1e-4);
    // Not smaller than a plot, but the collapsed ones may be.
    p.resize(0, 60, 0);
    try testing.expectEqual(Slot.default_height, p.view(90, 60, 0));
    try testing.expectEqual(Slot.collapsed_height, p.view(Slot.collapsed_height, 60, 0));
    p.resize(std.math.inf(f32), 60, 0);
    try testing.expectEqual(Slot.default_height, p.view(90, 60, 0));
    // The rest of the timeline counts towards two thirds.
    p.resize(100, 60, 12);
    try testing.expectApproxEqAbs(28, p.view(90, 60, 12), 1e-4);
    // Tiny windows.
    try testing.expectEqual(Slot.default_height, (Panel{}).view(90, 1, 0));
}

test "dragging an edge: what is below it stays, and a click changes nothing" {
    const window = 60;
    for ([_]?f32{ null, 30 }) |set| {
        var a: Slot = .{};
        var b: Slot = .{ .collapsed = true };
        var e: Slot = .{ .height = 6 };
        const slots = [_]*Slot{ &a, &b, &e };
        var p: Panel = .{ .height = set };
        const before = p.view(content(&slots), window, 0);
        const k = stretch(&slots, before);
        const drawn_below = drawn(e, k);
        const drawn_first = drawn(a, k);
        var d: Drag = .{ .slot = 0, .mouse = 20, .start = 0 };
        try testing.expect(!d.apply(&slots, &p, 20, window, 0));
        try testing.expectEqual(Slot.default_height, a.height);
        try testing.expectEqual(set, p.height);
        // Up and down, the edge goes with the mouse.
        for ([_]f32{ 19, 17.5, 18, 21, 20 }) |mouse| {
            try testing.expect(d.apply(&slots, &p, mouse, window, 0));
            const view = p.view(content(&slots), window, 0);
            const now = stretch(&slots, view);
            try testing.expectApproxEqAbs(drawn_first + 20 - mouse, drawn(a, now), 1e-3);
            try testing.expectApproxEqAbs(drawn_below, drawn(e, now), 1e-3);
            try testing.expectApproxEqAbs(before + 20 - mouse, view, 1e-3);
        }
    }
    // In a panel that scrolls, only the plot changes.
    var a: Slot = .{ .height = 30 };
    var b: Slot = .{ .height = 30 };
    var p: Panel = .{ .height = 20 };
    var d: Drag = .{ .slot = 1, .mouse = 0, .start = 0 };
    try testing.expect(d.apply(&.{ &a, &b }, &p, -5, window, 0));
    try testing.expectEqual(35, b.height);
    try testing.expectEqual(20, p.height.?);
    // The panel's own, and a plot that is gone.
    d = .{ .slot = null, .mouse = 10, .start = 20 };
    try testing.expect(d.apply(&.{ &a, &b }, &p, 7, window, 0));
    try testing.expectEqual(23, p.height.?);
    d = .{ .slot = 2, .mouse = 10, .start = 20 };
    try testing.expect(!d.apply(&.{ &a, &b }, &p, 7, window, 0));
}

test "plots fill a panel that is higher than they need" {
    var a: Slot = .{ .height = 4 };
    var b: Slot = .{ .collapsed = true };
    var e: Slot = .{ .height = 6 };
    const slots = [_]*Slot{ &a, &b, &e };
    for ([_]f32{ 5, 11.5, 21.5, 40 }) |view| {
        const k = stretch(&slots, view);
        var sum: f32 = 0;
        for (slots) |s| sum += drawn(s.*, k);
        try testing.expectApproxEqAbs(@max(view, 11.5), sum, 1e-4);
        try testing.expectEqual(Slot.collapsed_height, drawn(b, k));
    }
    var closed: Slot = .{ .collapsed = true };
    try testing.expectEqual(1, stretch(&.{&closed}, 50));
    try testing.expectEqual(1, stretch(&.{}, 50));
}

test "shrinking a plot stops scrolling once it hits its minimum height, and a lone plot never scrolls" {
    // 6 plots of height 4.3 (total 25.8) inside a 18.0 viewport; scrolled to 6.0.
    // Slot 3 top edge is at 12.9, so on screen at outer_top + 6.9 (outer_top = 30.0 -> 36.9).
    var s0: Slot = .{};
    var s1: Slot = .{};
    var s2: Slot = .{};
    var s3: Slot = .{};
    var s4: Slot = .{};
    var s5: Slot = .{};
    const slots = [_]*Slot{ &s0, &s1, &s2, &s3, &s4, &s5 };
    var p: Panel = .{ .height = 18 };
    const outer_top: f32 = 30;
    var d: Drag = .{ .slot = 3, .mouse = 36.9, .start = s3.height };
    // Drag down by 1.8 (hits Slot.least = 2.5): scroll adjusts from 6.0 to 4.2 to anchor below.
    try testing.expect(d.apply(&slots, &p, 38.7, 60, 0));
    try testing.expectApproxEqAbs(Slot.least, s3.height, 1e-4);
    const at_min = dragScroll(d, &slots, p.view(content(&slots), 60, 0), outer_top).?;
    try testing.expectApproxEqAbs(@as(f32, 4.2), at_min, 1e-4);
    // Keep dragging down past Slot.least: scroll must stay frozen at 4.2 instead of sliding to 0.
    try testing.expect(d.apply(&slots, &p, 45.0, 60, 0));
    try testing.expectEqual(Slot.least, s3.height);
    const past_min = dragScroll(d, &slots, p.view(content(&slots), 60, 0), outer_top).?;
    try testing.expectApproxEqAbs(at_min, past_min, 1e-4);

    // Dragging the panel edge down on a single tall plot shrinks the plot and stops at Slot.least without scrolling.
    var lone: Slot = .{ .height = 10 };
    var p1: Panel = .{ .height = 10 };
    var dp: Drag = .{ .slot = null, .mouse = 20, .start = 10 };
    try testing.expect(dp.apply(&.{&lone}, &p1, 29, 60, 0));
    try testing.expectEqual(Slot.least, lone.height);
    try testing.expectEqual(Slot.least, p1.view(content(&.{&lone}), 60, 0));
    try testing.expect(content(&.{&lone}) <= p1.view(content(&.{&lone}), 60, 0) + 1e-4);
}
