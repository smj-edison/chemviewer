//! The timeline docked at the bottom: the bar, transport controls, a frame number
//! and the plot (plot.zig).
const std = @import("std");
const c = @import("c");
const ui = @import("ui.zig");
const App = @import("App.zig");
const measure = @import("measure.zig");
const plot = @import("plot.zig");
const data_mod = @import("data.zig");

pub fn height(app: *App) f32 {
    const style = c.igGetStyle();
    return 2 * c.igGetFrameHeightWithSpacing() + plot.height(app) + style.*.WindowPadding.y * 2 + style.*.ItemSpacing.y;
}

pub fn draw(app: *App, h: f32) void {
    const vp = c.igGetMainViewport();
    c.igSetNextWindowPos(ui.v2(vp.*.WorkPos.x, vp.*.WorkPos.y + vp.*.WorkSize.y - h), c.ImGuiCond_Always, ui.v2(0, 0));
    c.igSetNextWindowSize(ui.v2(vp.*.WorkSize.x, h), c.ImGuiCond_Always);
    const flags = c.ImGuiWindowFlags_NoDecoration | c.ImGuiWindowFlags_NoMove | c.ImGuiWindowFlags_NoScrollWithMouse |
        c.ImGuiWindowFlags_NoSavedSettings | c.ImGuiWindowFlags_NoBringToFrontOnFocus;
    defer c.igEnd();
    if (!c.igBegin("##timeline", null, flags)) return;
    app.cover();
    const bar_at = c.igGetCursorScreenPos();
    const top = c.igGetWindowPos();
    plot.panelEdge(app, top.y, top.x, c.igGetWindowWidth());
    c.igSetCursorScreenPos(bar_at);
    measure.bar(app);

    const d = &(app.doc orelse return);
    const n = d.frameCount();
    app.timeline.updateCoord(app, d);

    // Transport controls, greyed out when there is nothing to step through.
    c.igBeginDisabled(n < 2);
    if (c.igButton("|<", ui.v2(0, 0))) App.dispatch_mod.ui(app, .{ .goto = .{ .frame = .fromZero(0) } });
    c.igSameLine(0, -1);
    if (c.igButton("<", ui.v2(0, 0))) {
        app.stepBack(false);
        App.dispatch_mod.echo(app, .{ .goto = .{ .frame = .fromZero(d.current) } }, false);
    }
    c.igSameLine(0, -1);
    if (c.igButton(if (app.playing) "Pause" else "Play", ui.v2(c.igGetFontSize() * 4.6, 0))) {
        App.dispatch_mod.ui(app, if (app.playing) .{ .pause = .{} } else .{ .play = .{} });
    }
    c.igSameLine(0, -1);
    if (c.igButton(">", ui.v2(0, 0))) App.dispatch_mod.ui(app, .{ .goto = .{ .frame = .fromZero(@min(d.current + 1, n - 1)) } });
    c.igSameLine(0, -1);
    if (c.igButton(">|", ui.v2(0, 0))) App.dispatch_mod.ui(app, .{ .goto = .{ .frame = .fromZero(n - 1) } });
    c.igSameLine(0, -1);

    // Frame number: type one and press Enter to go there, or select and copy it.
    const enter = c.ImGuiInputTextFlags_EnterReturnsTrue | c.ImGuiInputTextFlags_AutoSelectAll;
    const head = plot.playhead(app, d);
    c.igAlignTextToFramePadding();
    ui.text("Frame", .{});
    c.igSameLine(0, -1);
    c.igSetNextItemWidth(c.igGetFontSize() * 5.5);
    // A blend runs by too fast to read.
    var number = (if (app.playing) @floor(head) else head) + 1;
    if (c.igInputDouble("##frame", &number, 0, 0, "%.10g", enter)) {
        app.goTo(number - 1);
        App.dispatch_mod.echo(app, .{ .goto = .{ .frame = .fromZero(d.current) } }, false);
    }
    ui.tooltip("Type a frame number and press Enter. Between frames, values come from the preceding frame.");
    c.igSameLine(0, -1);
    ui.text("/ {d}", .{n});
    c.igSameLine(0, -1);
    if (app.timeline.coord) |*x| {
        const at = if (app.playing) @floor(head) else head;
        c.igSetNextItemWidth(c.igGetFontSize() * 7);
        if (x.valueAt(at)) |v| {
            var value = v;
            if (c.igInputDouble("##coordinate", &value, 0, 0, "%.15g", enter) and std.math.isFinite(value)) {
                app.goTo(x.positionAt(x.placeOf(value)));
                App.dispatch_mod.echo(app, .{ .goto = .{ .frame = .fromZero(d.current) } }, false);
            }
        } else {
            var none = "-".*;
            _ = c.igInputText("##coordinate", &none, none.len + 1, c.ImGuiInputTextFlags_ReadOnly, null, null);
        }
        const hovered = c.igIsItemHovered(c.ImGuiHoveredFlags_ForTooltip);
        if (plot.coordUnit(app)) |u| {
            c.igSameLine(0, c.igGetStyle().*.ItemInnerSpacing.x);
            ui.text("{s}", .{u});
        }
        if (hovered and c.igBeginTooltip()) {
            var buf: [256]u8 = undefined;
            ui.text("Playhead position: {s}.", .{x.describe(at, plot.coordUnit(app), &buf)});
            ui.text("Type a value and press Enter to jump there.", .{});
            c.igEndTooltip();
        }
        c.igSameLine(0, -1);
        // Never mistaken for a value in the file. It keeps its room, so that nothing moves.
        const left = c.igGetCursorScreenPos();
        const doubt: [:0]const u8 = switch (x.origin(at)) {
            .none, .sample => "",
            .last => "last sample",
            .estimated => "estimated",
        };
        c.igDummy(ui.v2(c.igCalcTextSize("last sample", null, false, -1).x, c.igGetFrameHeight()));
        c.ImDrawList_AddText_Vec2(c.igGetWindowDrawList(), ui.v2(left.x, left.y + c.igGetStyle().*.FramePadding.y), c.igGetColorU32_Col(c.ImGuiCol_TextDisabled, 1), doubt.ptr, null);
        c.igSameLine(0, -1);
    }
    c.igSetNextItemWidth(c.igGetFontSize() * 10);
    if (c.igSliderFloat("##fps", &app.fps, -240, 240, "%.0f fps", c.ImGuiSliderFlags_Logarithmic)) {
        // Slower than a frame a second either way is no rate at all.
        if (@abs(app.fps) < 1) app.fps = if (app.fps < 0) -1 else 1;
    }
    if (c.igIsItemDeactivatedAfterEdit()) App.dispatch_mod.echo(app, .{ .fps = .{ .rate = app.fps } }, false);
    ui.tooltip("Playback speed (frames/s). Negative plays backward. Ctrl+click to type a value.");
    c.igSameLine(0, -1);
    var loop = app.loop_playback;
    if (c.igCheckbox("Loop", &loop)) App.dispatch_mod.ui(app, .{ .loop = .{ .on = loop } });
    c.igSameLine(0, -1);
    var interp = app.interpolate;
    if (c.igCheckbox("Interpolate", &interp)) App.dispatch_mod.ui(app, .{ .interpolate = .{ .on = interp } });
    ui.tooltip("Blend smoothly between frames at the display refresh rate (fps sets trajectory frames per second). Pausing or editing returns to the last real frame.");
    c.igSameLine(0, -1);
    var lock = app.lock_rotation;
    const at = c.igGetCursorScreenPos();
    // What it holds still: the selected atoms, if it would or does.
    const holds_selection = if (app.rotation_lock) |l| l.held else app.selected().len > 0;
    const lock_label: [:0]const u8 = if (holds_selection) "Lock selected" else "Lock rotation";
    var id_buf: [64]u8 = undefined;
    if (app.unlocked_at) |t| {
        // It changed by itself: a tint that fades.
        const left: f32 = @floatCast(1 - (app.seconds() - t) / 2);
        if (left > 0) {
            const ac = app.style.theme.accent();
            const w = c.igGetFrameHeight() + c.igGetStyle().*.ItemInnerSpacing.x + c.igCalcTextSize(lock_label.ptr, null, false, -1).x;
            c.ImDrawList_AddRectFilled(c.igGetWindowDrawList(), ui.v2(at.x - 2, at.y), ui.v2(at.x + w + 2, at.y + c.igGetFrameHeight()), ui.rgba(ac[0], ac[1], ac[2], 0.3 * left), 3, 0);
        } else app.unlocked_at = null;
    }
    const id = ui.printZ(&id_buf, "{s}###lock", .{lock_label}) catch "Lock###lock";
    if (c.igCheckbox(id.ptr, &lock)) App.dispatch_mod.ui(app, .{ .lock_rotation = .{ .on = lock } });
    if (c.igIsItemHovered(0) and c.igBeginTooltip()) {
        defer c.igEndTooltip();
        c.igPushTextWrapPos(c.igGetFontSize() * 30);
        defer c.igPopTextWrapPos();
        ui.textWrapped("Keep orientation steady across frames by aligning each frame to the starting frame (or diff reference). Manual rotations still apply; editing switches this off.", .{});
        const held = if (app.rotation_lock) |l| (if (l.held) std.mem.count(f32, l.weights, &.{1}) else 0) else app.selected().len;
        if (held > 0) {
            ui.textWrapped("Holding: {d} selected atom{s}.", .{ held, if (held == 1) "" else "s" });
        } else ui.textWrapped("Holding: all atoms. Select a rigid group before enabling to lock onto that instead.", .{});
    }
    c.igEndDisabled();
    c.igSameLine(0, -1);
    if (c.igButton("+ Data", ui.v2(0, 0))) data_mod.togglePanel(app);
    ui.tooltip("Plot data from PLUMED, MD logs, or any tabular file with named columns (or drop files onto the window).");
    c.igSameLine(0, -1);
    if (c.igButton("Find", ui.v2(0, 0))) App.find_mod.togglePanel(app);
    ui.tooltip("Find frames matching a Python expression (Ctrl+F). Step with ] / F3 and [ / Shift+F3.");

    plot.draw(app, d);
}
