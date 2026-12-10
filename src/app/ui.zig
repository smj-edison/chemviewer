//! Thin helpers over cimgui: Zig formatting for text, small widgets.
const std = @import("std");
const c = @import("c");
const Renderer = @import("../render/Renderer.zig");

pub fn v2(x: f32, y: f32) c.ImVec2_c {
    return .{ .x = x, .y = y };
}

pub fn printZ(buf: []u8, comptime fmt: []const u8, args: anytype) ![:0]u8 {
    return std.fmt.bufPrintSentinel(buf, fmt, args, 0);
}

threadlocal var fmt_buf: [2048]u8 = undefined;

fn fmtZ(comptime fmt: []const u8, args: anytype) [:0]const u8 {
    return printZ(&fmt_buf, fmt, args) catch blk: {
        fmt_buf[fmt_buf.len - 1] = 0;
        break :blk fmt_buf[0 .. fmt_buf.len - 1 :0];
    };
}

pub fn text(comptime fmt: []const u8, args: anytype) void {
    const s = fmtZ(fmt, args);
    c.igTextUnformatted(s.ptr, s.ptr + s.len);
}

pub fn textDisabled(comptime fmt: []const u8, args: anytype) void {
    c.igTextDisabled("%s", fmtZ(fmt, args).ptr);
}

pub fn textWrapped(comptime fmt: []const u8, args: anytype) void {
    c.igTextWrapped("%s", fmtZ(fmt, args).ptr);
}

/// Text that looks like a label but can be selected and copied (Ctrl+C):
/// a borderless read-only input field spanning the rest of the line.
pub fn selectableText(id: [:0]const u8, comptime fmt: []const u8, args: anytype) void {
    var buf: [1024]u8 = undefined;
    const s = printZ(&buf, fmt, args) catch blk: {
        buf[buf.len - 1] = 0;
        break :blk buf[0 .. buf.len - 1 :0];
    };
    c.igPushStyleColor_U32(c.ImGuiCol_FrameBg, 0);
    c.igPushStyleVar_Vec2(c.ImGuiStyleVar_FramePadding, v2(0, c.igGetStyle().*.FramePadding.y));
    c.igSetNextItemWidth(-1);
    _ = c.igInputText(id.ptr, s.ptr, s.len + 1, c.ImGuiInputTextFlags_ReadOnly | c.ImGuiInputTextFlags_AutoSelectAll, null, null);
    c.igPopStyleVar(1);
    c.igPopStyleColor(1);
}

pub fn tooltip(s: [:0]const u8) void {
    if (c.igBeginItemTooltip()) {
        c.igPushTextWrapPos(c.igGetFontSize() * 25);
        c.igTextUnformatted(s.ptr, s.ptr + s.len);
        c.igPopTextWrapPos();
        c.igEndTooltip();
    }
}

/// Text over a plot, on a backing so that the curves don't hide it.
pub fn plotLabel(dl: *c.ImDrawList, x: f32, y: f32, col: u32, s: [:0]const u8) void {
    const size = c.igCalcTextSize(s.ptr, null, false, -1);
    c.ImDrawList_AddRectFilled(dl, v2(x - 3, y), v2(x + size.x + 3, y + size.y), c.igGetColorU32_Col(c.ImGuiCol_WindowBg, 0.8), 2, 0);
    c.ImDrawList_AddText_Vec2(dl, v2(x, y), col, s.ptr, null);
}

/// A value exactly as it is.
pub fn valueText(buf: []u8, value: ?f64) [:0]const u8 {
    const v = value orelse return "-";
    const a = @abs(v);
    const plain = v == 0 or (a >= 1e-4 and a < 1e12);
    return (if (plain) printZ(buf, "{d}", .{v}) else printZ(buf, "{e}", .{v})) catch "?";
}

/// A value exactly as it is, that can be selected and copied, ending at `right`.
/// Over another item, which must allow overlap.
pub fn valueBox(id: [:0]const u8, right: f32, y: f32, value: ?f64) void {
    var buf: [64]u8 = undefined;
    const s = valueText(&buf, value);
    const pad = c.igGetFontSize() * 0.25;
    const w = c.igCalcTextSize(s.ptr, null, false, -1).x + 2 * pad;
    c.igSetCursorScreenPos(v2(right - w, y));
    c.igSetNextItemWidth(w);
    c.igPushStyleVar_Vec2(c.ImGuiStyleVar_FramePadding, v2(pad, 0));
    c.igPushStyleColor_U32(c.ImGuiCol_FrameBg, c.igGetColorU32_Col(c.ImGuiCol_WindowBg, 0.8));
    var text_buf: [64]u8 = undefined;
    @memcpy(text_buf[0 .. s.len + 1], s[0 .. s.len + 1]);
    _ = c.igInputText(id.ptr, &text_buf, s.len + 1, c.ImGuiInputTextFlags_ReadOnly | c.ImGuiInputTextFlags_AutoSelectAll, null, null);
    c.igPopStyleColor(1);
    c.igPopStyleVar(1);
}

/// A dot of a colour, on the line of framed widgets.
pub fn swatch(rgb: [3]f32, size: f32) void {
    const p = c.igGetCursorScreenPos();
    const h = c.igGetFrameHeight();
    const centre = v2(p.x + size / 2, p.y + h / 2);
    const dl = c.igGetWindowDrawList();
    c.ImDrawList_AddCircleFilled(dl, centre, size / 2, rgba(rgb[0], rgb[1], rgb[2], 1), 0);
    c.ImDrawList_AddCircle(dl, centre, size / 2, c.igGetColorU32_Col(c.ImGuiCol_Border, 1), 0, 1, 0);
    c.igDummy(v2(size, h));
}

/// A section that can be collapsed, starting as `open` says and keeping it up
/// to date. Whether to draw its contents.
pub fn section(label: [:0]const u8, open: *bool) bool {
    c.igSetNextItemOpen(open.*, c.ImGuiCond_Always);
    open.* = c.igCollapsingHeader_TreeNodeFlags(label.ptr, 0);
    return open.*;
}

/// A table row of the mouse and keys help.
pub fn helpRow(input: [:0]const u8, action: [:0]const u8) void {
    c.igTableNextRow(0, 0);
    _ = c.igTableNextColumn();
    c.igPushTextWrapPos(0);
    c.igTextUnformatted(input.ptr, input.ptr + input.len);
    c.igPopTextWrapPos();
    _ = c.igTableNextColumn();
    c.igPushTextWrapPos(0);
    c.igTextUnformatted(action.ptr, action.ptr + action.len);
    c.igPopTextWrapPos();
}

/// Put the next radio button or checkbox on the same line, if it fits.
pub fn sameLineIfFits(label: [:0]const u8) void {
    const style = c.igGetStyle();
    const width = c.igGetFrameHeight() + style.*.ItemInnerSpacing.x + c.igCalcTextSize(label.ptr, null, true, -1).x;
    c.igSameLine(0, -1);
    if (c.igGetContentRegionAvail().x < width) c.igNewLine();
}

pub fn rgba(r: f32, g: f32, b: f32, a: f32) u32 {
    return c.igGetColorU32_Vec4(.{ .x = r, .y = g, .z = b, .w = a });
}

/// Horizontal bar showing the bond-character gradient with 0..3 ticks,
/// sampled finely so the snap curve and OKLCh interpolation show as rendered.
pub fn gradientLegend(theme: Renderer.Theme, snap_strength: f32) void {
    const dl = c.igGetWindowDrawList();
    const p = c.igGetCursorScreenPos();
    const w = c.igGetContentRegionAvail().x;
    const h: f32 = c.igGetFontSize() * 0.9;
    const bg = theme.background();
    const palette = theme.palette();
    const segments = 96;
    var prev_col: u32 = 0;
    for (0..segments + 1) |i| {
        const t = @as(f32, @floatFromInt(i)) / segments;
        // Pre-blend alpha against the viewport background so it reads like the 3D view.
        const col = blend(Renderer.gradientColor(palette, t * 3, snap_strength), bg);
        if (i > 0) {
            const x0 = p.x + (t - 1.0 / @as(f32, segments)) * w;
            c.ImDrawList_AddRectFilledMultiColor(dl, v2(x0, p.y), v2(p.x + t * w + 0.5, p.y + h), prev_col, col, col, prev_col);
        }
        prev_col = col;
    }
    const labels = [_][:0]const u8{ "0", "single", "double", "triple" };
    const tcol = c.igGetColorU32_Col(c.ImGuiCol_TextDisabled, 1);
    for (labels, 0..) |l, i| {
        const fi: f32 = @floatFromInt(i);
        const tw = c.igCalcTextSize(l.ptr, null, false, -1).x;
        const x = std.math.clamp(p.x + fi / 3 * w - tw / 2, p.x, p.x + w - tw);
        c.ImDrawList_AddText_Vec2(dl, v2(x, p.y + h + 2), tcol, l.ptr, null);
    }
    c.igDummy(v2(w, h + c.igGetFontSize() + 4));
}

fn blend(col: [4]f32, bg: [3]f32) u32 {
    const a = col[3];
    return rgba(
        col[0] * a + bg[0] * (1 - a),
        col[1] * a + bg[1] * (1 - a),
        col[2] * a + bg[2] * (1 - a),
        1,
    );
}

fn isWordChar(ch: u8) bool {
    return std.ascii.isAlphanumeric(ch) or ch == '_';
}

fn isDelimiter(ch: u8) bool {
    return switch (ch) {
        '(', ')', '[', ']', '{', '}', ',', ';', ':' => true,
        else => false,
    };
}

/// Refine ImGui's double-click word selection (which swallows trailing punctuation
/// like `"d("` in `"d(2,5)"`) to stop at identifier/token boundaries.
pub fn trimDoubleClickSelection(s: []const u8, lo: usize, hi: usize) [2]usize {
    if (lo >= hi or hi > s.len) return .{ lo, hi };
    const first = s[lo];
    if (isWordChar(first)) {
        var start = lo;
        while (start > 0 and isWordChar(s[start - 1])) start -= 1;
        var end = lo + 1;
        while (end < s.len and isWordChar(s[end])) end += 1;
        return .{ start, end };
    }
    if (first == ' ' or first == '\t') {
        var end = lo + 1;
        while (end < hi and (s[end] == ' ' or s[end] == '\t')) end += 1;
        return .{ lo, end };
    }
    if (isDelimiter(first)) return .{ lo, lo + 1 };
    var end = lo + 1;
    while (end < hi and !isWordChar(s[end]) and !isDelimiter(s[end]) and s[end] != ' ' and s[end] != '\t') end += 1;
    return .{ lo, end };
}

/// Call from `ImGuiInputTextFlags_CallbackAlways` so double-clicking an identifier
/// in Python/expression fields selects only the identifier (e.g. `d` in `d(2,5)`).
pub fn refineDoubleClickSelection(data: [*c]c.ImGuiInputTextCallbackData) void {
    if (!c.igIsMouseDoubleClicked_Nil(c.ImGuiMouseButton_Left)) return;
    const len: usize = @intCast(@max(data.*.BufTextLen, 0));
    const a: usize = @intCast(@max(data.*.SelectionStart, 0));
    const b: usize = @intCast(@max(data.*.SelectionEnd, 0));
    if (a == b or len == 0) return;
    const lo = @min(a, b);
    const hi = @max(a, b);
    if (hi > len) return;
    const trimmed = trimDoubleClickSelection(data.*.Buf[0..len], lo, hi);
    data.*.SelectionStart = @intCast(trimmed[0]);
    data.*.SelectionEnd = @intCast(trimmed[1]);
    data.*.CursorPos = @intCast(trimmed[1]);
}

pub fn wordSelectCallback(data: [*c]c.ImGuiInputTextCallbackData) callconv(.c) c_int {
    refineDoubleClickSelection(data);
    return 0;
}

test "double-click word selection stops at parentheses and punctuation" {
    const expr = "d(2,5) <= 2.5 and energy_1 < -10";
    try std.testing.expectEqual([2]usize{ 0, 1 }, trimDoubleClickSelection(expr, 0, 2)); // "d(" -> "d"
    try std.testing.expectEqual([2]usize{ 2, 3 }, trimDoubleClickSelection(expr, 2, 4)); // "2," -> "2"
    try std.testing.expectEqual([2]usize{ 4, 5 }, trimDoubleClickSelection(expr, 4, 6)); // "5)" -> "5"
    try std.testing.expectEqual([2]usize{ 7, 9 }, trimDoubleClickSelection(expr, 7, 10)); // "<= " -> "<="
    try std.testing.expectEqual([2]usize{ 18, 26 }, trimDoubleClickSelection(expr, 18, 27)); // "energy_1 " -> "energy_1"
    try std.testing.expectEqual([2]usize{ 1, 2 }, trimDoubleClickSelection(expr, 1, 2)); // "(" -> "("
}
