//! Draws the lanes of attached data under the energy, on the same axis.
const std = @import("std");
const c = @import("c");
const cv = @import("chemviewer");
const ui = @import("ui.zig");
const App = @import("App.zig");
const plot = @import("plot.zig");
const find_mod = @import("find.zig");
const data_mod = @import("data.zig");
const Lane = data_mod.Lane;
const Scale = cv.scale.Scale;

/// Told apart with any colour vision (after Okabe and Ito), on light and dark.
pub fn color(app: *const App, i: usize) u32 {
    const light = [_][3]f32{ .{ 0.75, 0.30, 0.0 }, .{ 0.0, 0.50, 0.36 }, .{ 0.65, 0.30, 0.52 }, .{ 0.0, 0.36, 0.60 }, .{ 0.50, 0.42, 0.0 } };
    const dark = [_][3]f32{ .{ 0.95, 0.60, 0.25 }, .{ 0.15, 0.78, 0.60 }, .{ 0.88, 0.60, 0.76 }, .{ 0.40, 0.72, 0.95 }, .{ 0.92, 0.86, 0.35 } };
    const rgb = (if (app.style.theme == .light) light else dark)[i % light.len];
    return ui.rgba(rgb[0], rgb[1], rgb[2], 1);
}

/// What the lane's height stands for. Null if no value is known.
pub fn scaleOf(lane: Lane) ?Scale {
    if (lane.fitted) |s| return s;
    return asScale(lane.source.rangeOf(lane.column));
}

fn asScale(r: cv.pyramid.Range) ?Scale {
    return if (r.known()) .{ .lo = r.lo, .hi = r.hi } else null;
}

/// What is in view, as a scale. Null if nothing is known there.
pub fn scaleInView(app: *App, lane: Lane) ?Scale {
    return asScale(lane.source.rangeIn(lane.column, app.timeline.axis(0, 1), app.doc.?.frameCount()));
}

/// The value at `frame`: that of the last row at or before it.
pub fn valueAt(app: *App, lane: Lane, frame: f64) ?f64 {
    return lane.source.valueAt(lane.column, frame, app.doc.?.frameCount());
}

/// Whether the sample at `frame` is stale.
pub fn staleAt(app: *App, lane: Lane, frame: f64) bool {
    const a = lane.source;
    a.lock();
    defer a.unlock();
    const n = app.doc.?.frameCount();
    const al = a.aligned(n);
    const row = al.rowAt(frame, a.table.rows) orelse return false;
    return cv.stale.sample(al, row, n, Edited{ .app = app });
}

/// The lowest and highest of a lane's samples at the frames of a range, both included.
pub fn rangeOver(app: *App, lane: Lane, r: [2]usize) cv.pyramid.Range {
    const a = lane.source;
    a.lock();
    defer a.unlock();
    return rangeLocked(a, lane.column, a.aligned(app.doc.?.frameCount()), r);
}

/// Call with the source locked.
fn rangeLocked(a: *cv.attached.Attached, column: usize, al: cv.alignment.Alignment, r: [2]usize) cv.pyramid.Range {
    const values = a.table.columns[column].values.items;
    const first = al.rowFrom(@floatFromInt(r[0]), values.len);
    const end = al.rowsTo(@floatFromInt(r[1]), values.len);
    if (end <= first) return .{};
    return a.pyramid(column).range(values, first, end);
}

/// "over frames 12 to 80: min .. max", under a plot's label.
pub fn rangeNote(dl: *c.ImDrawList, x: f32, y: f32, col: u32, r: [2]usize, over: cv.pyramid.Range) void {
    var buf: [160]u8 = undefined;
    var lo: [64]u8 = undefined;
    var hi: [64]u8 = undefined;
    const text = if (over.known())
        ui.printZ(&buf, "frames {d} to {d}: min {s}  max {s}", .{ r[0] + 1, r[1] + 1, ui.valueText(&lo, over.lo), ui.valueText(&hi, over.hi) }) catch return
    else
        ui.printZ(&buf, "frames {d} to {d}: no samples", .{ r[0] + 1, r[1] + 1 }) catch return;
    ui.plotLabel(dl, x, y, col, text);
}

/// Which frames are edited, as `cv.stale` asks.
pub const Edited = struct {
    app: *const App,

    pub fn isEdited(e: Edited, frame: usize) bool {
        return e.app.session.isEdited(frame);
    }
};

/// Says "stale" left of a value box that ends at `right`.
pub fn staleNote(dl: *c.ImDrawList, right: f32, y: f32, box: ?f64) void {
    var buf: [64]u8 = undefined;
    const shown = ui.valueText(&buf, box);
    const w = c.igCalcTextSize(shown.ptr, null, false, -1).x + c.igGetFontSize() * 0.5;
    const note = "(stale)";
    const nw = c.igCalcTextSize(note, null, false, -1).x;
    ui.plotLabel(dl, right - w - nw - c.igGetFontSize() * 0.4, y, c.igGetColorU32_Col(c.ImGuiCol_Text, 1), note);
}

pub fn draw(app: *App, dl: *c.ImDrawList, i: usize, axis: plot.Axis, top: f32, h: f32, head: f64) void {
    const lane = app.data.lanes.items[i];
    const a = lane.source;
    a.lock();
    defer a.unlock();
    const n = app.doc.?.frameCount();
    const t = &a.table;
    const col = t.columns[lane.column];
    const values = col.values.items;
    const pyramid = a.pyramid(lane.column);
    const al = a.aligned(n);
    const whole = pyramid.range(values, 0, t.rows);
    const label_col = c.igGetColorU32_Col(c.ImGuiCol_TextDisabled, 1);
    c.ImDrawList_AddLine(dl, ui.v2(axis.x0, top), ui.v2(axis.x0 + axis.width, top), c.igGetColorU32_Col(c.ImGuiCol_Border, 1), 1, 0);

    c.igPushID_Int(@intCast(i));
    defer c.igPopID();
    var buf: [384]u8 = undefined;
    const name = cut(std.fs.path.basename(a.path), 60);
    const column = cut(col.name, 60);
    var words: [128]u8 = undefined;
    const doubt = if (al.confirmed) "" else al.evidence(&words);
    if (lane.slot.collapsed) {
        const label = ui.printZ(&buf, "{s}: {s}  {s}", .{ name, column, if (al.confirmed) "" else al.standing() }) catch "";
        ui.plotLabel(dl, axis.x0 + 6, top + 3, label_col, label);
    } else draw: {
        outside(dl, al, t.rows, n, axis, top, h);
        if (!whole.known()) {
            const label = ui.printZ(&buf, "{s}: {s}  {s}  ", .{ name, column, if (a.state == .reading) "reading..." else "no values" }) catch "";
            laneLabel(app, a, axis, top, label, doubt, label_col, n, al.confirmed);
            break :draw;
        }
        const scale: Scale = lane.fitted orelse .{ .lo = whole.lo, .hi = whole.hi };
        plot.valueAxis(dl, scale, axis, top, h);
        c.ImDrawList_PushClipRect(dl, ui.v2(axis.x0 - 4, top), ui.v2(axis.x0 + axis.width + 4, top + h), true);
        curve(dl, lane.points, a.state != .reading, values, pyramid, al, scale, axis, n, top, h, 4, color(app, i), Edited{ .app = app });
        c.ImDrawList_PopClipRect(dl);
        const unit = a.unitOf(lane.column);
        const label = ui.printZ(&buf, "{s}: {s}{s}{s}{s}{s}  {s}{s}{s}", .{
            name,                                   column,
            if (unit != null) " (" else "",         cut(unit orelse "", 20),
            if (unit != null) ")" else "",          if (lane.fitted != null) "  fitted" else "",
            if (al.confirmed) "" else "alignment ", if (al.confirmed) "" else al.standing(),
            if (al.confirmed) "" else ": ",
        }) catch "";
        laneLabel(app, a, axis, top, label, doubt, label_col, n, al.confirmed);
        const marked = plot.markedRange(app);
        const find_active = app.find.isActive();
        if ((marked != null or find_active) and h > c.igGetFontSize() * 3) {
            const over = if (find_active)
                find_mod.rangeOverMatchesAligned(app.find.matches.items(), marked, values, al)
            else
                rangeLocked(a, lane.column, al, marked.?);
            find_mod.drawLaneStatsNote(dl, axis.x0 + 6, top + c.igGetFontSize() * 1.3, label_col, marked, find_active, over);
        }
    }

    // At the playhead, at the right end.
    const row = al.rowAt(head, t.rows);
    const value = if (row) |r| values[r] else null;
    ui.valueBox("##value", axis.x0 + axis.width - 4, top + 2, value);
    if (row) |r| if (cv.stale.sample(al, r, n, Edited{ .app = app })) staleNote(dl, axis.x0 + axis.width - 4, top + 2, value);
}

/// Without half a character at its end.
pub fn cut(s: []const u8, most: usize) []const u8 {
    if (s.len <= most) return s;
    var end = most;
    while (end > 0 and s[end] & 0xC0 == 0x80) end -= 1;
    return s[0..end];
}

/// What a lane is, why it is where it is, and Confirm, which is always in reach.
/// Call with the source locked.
fn laneLabel(app: *App, a: *cv.attached.Attached, axis: plot.Axis, top: f32, label: []const u8, doubt: []const u8, col: u32, n: usize, confirmed: bool) void {
    const fs = c.igGetFontSize();
    var buf: [400]u8 = undefined;
    const full = ui.printZ(&buf, "{s}{s}", .{ label, doubt }) catch return;
    const button_w = c.igCalcTextSize("Confirm", null, false, -1).x + 2 * c.igGetStyle().*.FramePadding.x;
    // Left of the value box.
    const most = axis.x0 + axis.width - button_w - 12 * fs;
    const wanted = axis.x0 + 6 + c.igCalcTextSize(full.ptr, null, false, -1).x + 0.6 * fs;
    const x = @max(@min(wanted, most), axis.x0 + 6);
    const dl = c.igGetWindowDrawList();
    c.ImDrawList_PushClipRect(dl, ui.v2(axis.x0, top), ui.v2(if (confirmed) axis.x0 + axis.width else x - 0.3 * fs, top + 2 * fs), true);
    ui.plotLabel(dl, axis.x0 + 6, top + 3, col, full);
    c.ImDrawList_PopClipRect(dl);
    if (confirmed) return;
    c.igSetCursorScreenPos(ui.v2(x, top + 3));
    data_mod.confirmButton(app, a, n);
}

fn dashed(dl: *c.ImDrawList, from: f32, to: f32, y: f32, col: u32) void {
    const dash = c.igGetFontSize() * 0.3;
    var x = from;
    while (x < to) : (x += 2 * dash) c.ImDrawList_AddLine(dl, ui.v2(x, y), ui.v2(@min(x + dash, to), y), col, 1.5, 0);
}

/// Hatch where there are rows but no frames.
fn outside(dl: *c.ImDrawList, al: cv.alignment.Alignment, rows: usize, n: usize, axis: plot.Axis, top: f32, h: f32) void {
    const past = al.beyond(rows, n);
    const last: f64 = @floatFromInt(n -| 1);
    const col = c.igGetColorU32_Col(c.ImGuiCol_TextDisabled, 0.35);
    // Rows before the axis has any are nowhere.
    const before = if (past[0] > 0) axis.place(-past[0]) orelse -axis.window.before else 0;
    const after = if (past[1] > 0) axis.place(last + past[1]) orelse last else last;
    for ([_][2]f64{ .{ before, 0 }, .{ last, after } }) |stretch| {
        const lo = @max(stretch[0], axis.window.lo);
        const hi = @min(stretch[1], axis.window.hi);
        if (hi <= lo) continue;
        const x0 = axis.window.toX(lo, axis.x0, axis.width);
        const x1 = axis.window.toX(hi, axis.x0, axis.width);
        c.ImDrawList_PushClipRect(dl, ui.v2(x0, top), ui.v2(x1, top + h), true);
        const step = c.igGetFontSize() * 0.5;
        // From the same places whatever is in view.
        var x = @floor((x0 - h) / step) * step;
        while (x < x1) : (x += step) c.ImDrawList_AddLine(dl, ui.v2(x, top + h), ui.v2(x + h, top), col, 1, 0);
        c.ImDrawList_PopClipRect(dl);
    }
}

/// Steps, each value until the next row, or dots. With more rows than pixel columns,
/// the lowest and highest per column.
/// `complete`: there are no more values, and the last holds to the trajectory's end.
/// Stale samples are dashed, with hollow dots: not told by colour alone.
pub fn curve(dl: *c.ImDrawList, points: bool, complete: bool, values: []const f64, pyramid: *const cv.pyramid.Pyramid, al: cv.alignment.Alignment, scale: Scale, axis: plot.Axis, n: usize, top: f32, h: f32, pad: f32, col: u32, edited: anytype) void {
    const rows = values.len;
    const in_view = axis.rows(al, rows);
    // The line that comes into view from the left, too.
    const first = if (axis.coord != null) in_view[0] -| 1 else in_view[0];
    const end = in_view[1];
    if (end <= first) return;
    // The last row's value holds to the trajectory's end.
    const last = @max(@as(f64, @floatFromInt(n -| 1)), al.frameOf(rows - 1));
    if (end - first <= @as(usize, @intFromFloat(@max(axis.width, 1)))) {
        const roomy = axis.width / @as(f32, @floatFromInt(end - first)) > 8;
        var prev_y: ?f32 = null;
        for (first..end) |row| {
            const frame = al.frameOf(row);
            const v = values[row];
            if (!std.math.isFinite(v)) {
                prev_y = null;
                continue;
            }
            const x = axis.startX(frame, @min(al.frameOf(row + 1), last)) orelse {
                prev_y = null;
                continue;
            };
            const y = plot.yOf(v, scale, top, h, pad);
            const stale = cv.stale.sample(al, row, n, edited);
            if (!points) {
                if (prev_y) |p| c.ImDrawList_AddLine(dl, ui.v2(x, p), ui.v2(x, y), col, 1, 0);
                const until = if (complete or row + 1 < rows) @min(al.frameOf(row + 1), last) else frame;
                const to = axis.toX(until) orelse x;
                if (stale) dashed(dl, x, to, y, col) else c.ImDrawList_AddLine(dl, ui.v2(x, y), ui.v2(to, y), col, 1, 0);
            }
            if (stale) {
                c.ImDrawList_AddCircleFilled(dl, ui.v2(x, y), 3.5, c.igGetColorU32_Col(c.ImGuiCol_FrameBg, 1), 0);
                c.ImDrawList_AddCircle(dl, ui.v2(x, y), 3.5, col, 0, 1.5, 0);
            } else if (points or roomy) c.ImDrawList_AddCircleFilled(dl, ui.v2(x, y), 2, col, 0);
            prev_y = y;
        }
        return;
    }
    var prev: ?[2]f32 = null;
    var row = first;
    const cols: usize = @intFromFloat(axis.width);
    for (0..cols) |k| {
        const x = axis.x0 + @as(f32, @floatFromInt(k)) + 0.5;
        // The last column has what is at the very end, too.
        const next = if (k + 1 == cols) end else @min(axis.rowFrom(x + 0.5, al, rows), end);
        defer row = @max(row, next);
        if (next <= row) continue;
        const r = pyramid.range(values, row, next);
        if (!r.known()) {
            prev = null;
            continue;
        }
        const ya = plot.yOf(r.hi, scale, top, h, pad);
        const yb = plot.yOf(r.lo, scale, top, h, pad);
        if (points) {
            c.ImDrawList_AddCircleFilled(dl, ui.v2(x, ya), 1.5, col, 0);
            c.ImDrawList_AddCircleFilled(dl, ui.v2(x, yb), 1.5, col, 0);
            continue;
        }
        const from = if (prev) |p| @min(ya, p[1]) else ya;
        const to = if (prev) |p| @max(yb, p[0]) else yb;
        c.ImDrawList_AddLine(dl, ui.v2(x, from), ui.v2(x, to + 1), col, 1, 0);
        prev = .{ ya, yb };
    }
    // The last row's value holds to the trajectory's end.
    if (points or !complete or end < rows or !std.math.isFinite(values[rows - 1])) return;
    const from = @max(axis.place(al.frameOf(rows - 1)) orelse return, axis.window.lo);
    const until = @min(axis.place(last) orelse return, axis.window.hi);
    if (until <= from) return;
    const y = plot.yOf(values[rows - 1], scale, top, h, pad);
    c.ImDrawList_AddLine(dl, ui.v2(axis.window.toX(from, axis.x0, axis.width), y), ui.v2(axis.window.toX(until, axis.x0, axis.width), y), col, 1, 0);
}
