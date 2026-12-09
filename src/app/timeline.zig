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
    if (c.igButton("|<", ui.v2(0, 0))) App.console_mod.runUi(app, .{ .goto = .{ .frame = .fromZero(0) } });
    c.igSameLine(0, -1);
    if (c.igButton("<", ui.v2(0, 0))) {
        app.stepBack(false);
        App.console_mod.echoUi(app, .{ .goto = .{ .frame = .fromZero(d.current) } }, false);
    }
    c.igSameLine(0, -1);
    if (c.igButton(if (app.playing) "Pause" else " Play", ui.v2(c.igGetFontSize() * 4.6, 0))) {
        App.console_mod.runUi(app, if (app.playing) .{ .pause = .{} } else .{ .play = .{} });
    }
    c.igSameLine(0, -1);
    if (c.igButton(">", ui.v2(0, 0))) App.console_mod.runUi(app, .{ .goto = .{ .frame = .fromZero(@min(d.current + 1, n - 1)) } });
    c.igSameLine(0, -1);
    if (c.igButton(">|", ui.v2(0, 0))) App.console_mod.runUi(app, .{ .goto = .{ .frame = .fromZero(n - 1) } });
    c.igSameLine(0, -1);

    // Frame number: type one and press Enter to go there, or select and copy it.
    const enter = c.ImGuiInputTextFlags_EnterReturnsTrue | c.ImGuiInputTextFlags_AutoSelectAll;
    const head = plot.playhead(app, d);
    c.igAlignTextToFramePadding();
    ui.text("frame", .{});
    c.igSameLine(0, -1);
    c.igSetNextItemWidth(c.igGetFontSize() * 5.5);
    // A blend runs by too fast to read.
    var number = (if (app.playing) @floor(head) else head) + 1;
    if (c.igInputDouble("##frame", &number, 0, 0, "%.10g", enter)) {
        app.goTo(number - 1);
        App.console_mod.echoUi(app, .{ .goto = .{ .frame = .fromZero(d.current) } }, false);
    }
    ui.tooltip("Type a frame number and press Enter. Between two frames, the structure and all values are those of the last one before.");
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
                App.console_mod.echoUi(app, .{ .goto = .{ .frame = .fromZero(d.current) } }, false);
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
            ui.text("Where the playhead is on the axis: {s}.", .{x.describe(at, plot.coordUnit(app), &buf)});
            ui.text("Type a value and press Enter to go there.", .{});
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
    if (c.igIsItemDeactivatedAfterEdit()) App.console_mod.echoUi(app, .{ .fps = .{ .rate = app.fps } }, false);
    ui.tooltip("Frames per second. Negative plays backwards. Ctrl+click to type it.");
    c.igSameLine(0, -1);
    if (c.igCheckbox("Loop", &app.loop_playback)) App.console_mod.echoUi(app, .{ .loop = .{ .on = app.loop_playback } }, false);
    c.igSameLine(0, -1);
    if (c.igCheckbox("Interpolate", &app.interpolate)) {
        if (!app.interpolate and app.playing) app.moveTo(d.current);
        App.console_mod.echoUi(app, .{ .interpolate = .{ .on = app.interpolate } }, false);
    }
    ui.tooltip("Play smoothly at the screen's frame rate: atoms follow a smooth curve through every real step (never overshooting between steps); the fps sets steps per second. Pausing or editing goes back to the step it was playing from.");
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
    if (c.igCheckbox(id.ptr, &lock)) App.console_mod.runUi(app, .{ .lock_rotation = .{ .on = lock } });
    if (c.igIsItemHovered(0) and c.igBeginTooltip()) {
        defer c.igEndTooltip();
        c.igPushTextWrapPos(c.igGetFontSize() * 30);
        defer c.igPopTextWrapPos();
        ui.textWrapped("Turn the view with each frame so the structure keeps its orientation: every frame is superposed onto the frame shown when this was switched on, or onto the reference of a diff. Your own rotations still apply. Editing the structure switches it off.", .{});
        const held = if (app.rotation_lock) |l| (if (l.held) std.mem.count(f32, l.weights, &.{1}) else 0) else app.selected().len;
        if (held > 0) {
            ui.textWrapped("Holds still: the {d} atom{s} selected when it was switched on.", .{ held, if (held == 1) "" else "s" });
        } else ui.textWrapped("Holds still: all atoms alike. Where the structure has changed shape so much that several orientations fit about as well, it keeps the one nearest the last, so the view doesn't swing. Select a part that stays rigid before switching it on to hold that still instead.", .{});
    }
    c.igEndDisabled();
    c.igSameLine(0, -1);
    if (c.igButton("+ Data", ui.v2(0, 0))) data_mod.togglePanel(app);
    ui.tooltip("Plot data from other files: PLUMED, MD logs, or any file with named variables. Files can be dropped on the window, too.");
    c.igSameLine(0, -1);
    if (c.igButton("Find", ui.v2(0, 0))) App.find_mod.togglePanel(app);
    ui.tooltip("Find frames matching a Python expression (Ctrl+F). Step with ] / F3 and [ / Shift+F3.");

    plot.draw(app, d);
}
