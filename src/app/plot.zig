//! The timeline's plots: the energy and the lanes over the visible window of frames, the playhead
//! and marks, the strip under it that shows where the window is, and the zoom
//! controls. Everything that takes a modifier key also works on the strip.
const std = @import("std");
const c = @import("c");
const cv = @import("chemviewer");
const ui = @import("ui.zig");
const App = @import("App.zig");
const lanes = @import("lanes.zig");
const data_mod = @import("data.zig");
const find_mod = @import("find.zig");
const computed_mod = @import("computed.zig");
const dispatch_mod = @import("dispatch.zig");
const Window = cv.window.Window;
pub const Axis = cv.axis.Axis;
const Coordinate = cv.axis.Coordinate;
const Scale = cv.scale.Scale;
const Ticks = cv.scale.Ticks;

pub const State = struct {
    window: Window = .{ .lo = 0, .hi = 0 },
    /// Whose window it is (`App.documents_opened`).
    document: u64 = 0,
    /// Window of the next file that is opened, in frames.
    initial: ?[2]f64 = null,
    /// Its fitted energy scale.
    initial_fitted: ?Scale = null,
    /// It, until the axis is what it is for.
    opened_with: ?[2]f64 = null,
    /// Where the playhead was, to follow it.
    last_head: f64 = 0,
    was_playing: bool = false,
    /// Middle button pan: where the mouse was.
    pan_x: ?f32 = null,
    /// What of the strip is being dragged, where the mouse was, and how far
    /// from it that is.
    grab: ?struct { part: Part, x: f32, off: f32 } = null,
    /// The mouse was on the plot or the strip.
    hovered: bool = false,
    /// Wheel movement over the UI since the last frame.
    wheel: cv.window.Wheel = .{},
    /// The edge being dragged, and the gutter meanwhile.
    drag: ?cv.layout.Drag = null,
    /// What it began with.
    drag_document: u64 = 0,
    drag_slots: usize = 0,
    gutter: f32 = 0,
    /// What the user dragged the panel to.
    panel: cv.layout.Panel = .{},
    /// The energies scanned so far, in order, and their pyramid. NaN where none.
    energies: std.ArrayList(f64) = .empty,
    energy_pyramid: cv.pyramid.Pyramid = .{},
    /// Whose they are (`App.documents_opened`).
    energies_of: u64 = 0,
    /// The energy scale the user fitted (null = that of the whole trajectory).
    fitted: ?Scale = null,
    /// What the axis measures (null = frames), and what it was made from.
    coord: ?Coordinate = null,
    coord_key: ?CoordKey = null,
    /// Counts its changes.
    coord_changes: u64 = 0,
    /// Frames marked with Shift+drag, both included (D35), and whose they are.
    range: ?[2]usize = null,
    range_document: u64 = 0,
    /// Where a Shift+drag began.
    range_from: ?usize = null,
    /// A right click on the plots that hasn't been looked at yet: a right press that
    /// didn't move.
    right_click: bool = false,
    /// The title of the frame the tooltip was last about, read once.
    title: struct { document: u64 = 0, index: usize = std.math.maxInt(usize), buf: [80]u8 = undefined, len: usize = 0 } = .{},

    const CoordKey = struct { choice: data_mod.AxisChoice, rows: usize, rewinds: usize, offset: f64, per: f64, document: u64 };

    const Part = enum { lo, hi, window };

    pub fn deinit(s: *State, gpa: std.mem.Allocator) void {
        s.dropCoord(gpa);
        s.energies.deinit(gpa);
        s.energy_pyramid.deinit(gpa);
    }

    fn dropCoord(s: *State, gpa: std.mem.Allocator) void {
        if (s.coord) |*x| x.deinit(gpa) else return;
        s.coord = null;
        s.coord_key = null;
        s.coord_changes += 1;
    }

    pub fn axis(s: *const State, x0: f32, width: f32) Axis {
        return .{ .window = s.window, .x0 = x0, .width = width, .coord = if (s.coord) |*x| x else null };
    }

    /// Where a position among the frames is on the axis, if it is.
    fn place(s: *const State, position: f64) ?f64 {
        return s.axis(0, 1).place(position);
    }

    /// Make the axis what `app.data.axis` says, if it can be; or it says why not. Call
    /// before anything is drawn: the source may be gone.
    pub fn updateCoord(s: *State, app: *App, d: *const App.Document) void {
        const n = d.frameCount();
        const old = if (s.coord_key) |k| k.choice else null;
        const changes = s.coord_changes;
        s.remake(app, n);
        const new = if (s.coord_key) |k| k.choice else null;
        s.window.least = if (s.coord) |*x| x.leastIn(s.window) else 10;
        if (std.meta.eql(old, new)) {
            // Moved with its alignment, not by the user.
            if (s.coord_changes != changes) s.last_head = s.place(playhead(app, d)) orelse s.last_head;
            return;
        }
        // Other places: everything in view, to begin with, or what was asked for.
        s.window = .all(n);
        if (s.opened_with) |r| {
            s.opened_with = null;
            if (s.coord != null) s.showFrames(r, n);
        }
        s.grab = null;
        s.pan_x = null;
        s.last_head = s.place(playhead(app, d)) orelse 0;
    }

    fn showFrames(s: *State, r: [2]f64, n: usize) void {
        const lo = s.place(r[0]) orelse 0;
        const hi = s.place(r[1]) orelse s.window.hi;
        s.window.least = 0;
        s.window = s.window.withLo(lo, n).withHi(hi, n);
    }

    fn remake(s: *State, app: *App, n: usize) void {
        const choice = app.data.axis orelse return if (s.coord != null) s.dropCoord(app.gpa);
        const want = switch (choice) {
            .path => return s.remakePath(app, n),
            .computed => |id| return s.remakeComputed(app, id, n),
            .variable => |v| v,
        };
        const a = want.source;
        a.lock();
        defer a.unlock();
        const at = a.aligned(n);
        const key: CoordKey = .{ .choice = choice, .rows = a.table.rows, .rewinds = a.table.rewinds, .offset = at.offset, .per = at.frames_per_row, .document = app.documents_opened };
        const has_unit = a.table.time != want.column or a.unit.unit != null;
        if (has_unit) if (s.coord_key) |k| if (std.meta.eql(k, key)) return;
        const name = a.table.columns[want.column].name;
        const made = a.coordinate(app.gpa, want.column, n) catch |e| {
            return s.notMade(app, choice, name, e);
        };
        s.take(app, made, key, name);
    }

    /// The reaction coordinate: every frame has one of its own.
    fn remakePath(s: *State, app: *App, n: usize) void {
        const name = "The reaction coordinate";
        const p = &(app.doc.?.reaction_path orelse {
            app.data.axis = null;
            return s.dropCoord(app.gpa);
        });
        const at = cv.path.alignment;
        const key: CoordKey = .{ .choice = .path, .rows = n, .rewinds = 0, .offset = at.offset, .per = at.frames_per_row, .document = app.documents_opened };
        if (s.coord_key) |k| if (std.meta.eql(k, key)) return;
        if (p.refusal()) |r| {
            app.data.axis = null;
            s.dropCoord(app.gpa);
            var buf: [64]u8 = undefined;
            return app.refuse("{s} can't be the axis: {s}", .{ name, r.write(&buf) });
        }
        const made = Coordinate.init(app.gpa, p.coordinates, at, n) catch |e| return s.notMade(app, .path, name, e);
        s.take(app, made, key, name);
    }

    /// A monotonic computed variable as the X-axis.
    fn remakeComputed(s: *State, app: *App, id: u64, n: usize) void {
        const v = app.computed.findById(id) orelse {
            app.data.axis = null;
            return s.dropCoord(app.gpa);
        };
        v.mutex.lockUncancelable(app.io);
        defer v.mutex.unlock(app.io);
        const key: CoordKey = .{
            .choice = .{ .computed = id },
            .rows = v.scanned,
            .rewinds = @intCast(v.version),
            .offset = 0,
            .per = 1,
            .document = app.documents_opened,
        };
        if (s.coord_key) |k| if (std.meta.eql(k, key)) return;
        if (v.state == .scanning or v.state == .pending) {
            s.take(app, .{ .refused = .reading }, key, v.name);
            return;
        }
        if (v.state != .done) {
            s.take(app, .{ .refused = .few }, key, v.name);
            return;
        }
        const made = Coordinate.init(app.gpa, v.values[0..v.scanned], each_frame, n) catch |e|
            return s.notMade(app, .{ .computed = id }, v.name, e);
        s.take(app, made, key, v.name);
    }

    fn take(s: *State, app: *App, made: Coordinate.Result, key: CoordKey, name: []const u8) void {
        s.dropCoord(app.gpa);
        switch (made) {
            .ok => |x| {
                s.coord = x;
                s.coord_key = key;
                s.coord_changes += 1;
            },
            // Later, then.
            .refused => |r| if (r != .reading) {
                app.data.axis = null;
                var buf: [64]u8 = undefined;
                app.refuse("{s} can't be the axis: {s}", .{ name, r.write(&buf) });
            },
        }
    }

    /// What was the axis still is, unless that is what has changed.
    fn notMade(s: *State, app: *App, choice: data_mod.AxisChoice, name: []const u8, e: anyerror) void {
        const was = if (s.coord_key) |k| k.choice else null;
        if (was != null and !std.meta.eql(was.?, choice)) {
            app.data.axis = was;
        } else {
            app.data.axis = null;
            s.dropCoord(app.gpa);
        }
        app.fail("Could not make {s} the axis: {t}", .{ name, e });
    }

    /// The energy scale changes only when the user fits it, so that a height
    /// always means the same.
    fn scale(s: *const State) ?Scale {
        if (s.fitted) |f| return f;
        return asScale(s.energy_pyramid.range(s.energies.items, 0, s.energies.items.len));
    }

    /// Of what is in view.
    fn scaleInView(s: *const State) ?Scale {
        const rows = s.axis(0, 1).rows(each_frame, s.energies.items.len);
        return asScale(s.energy_pyramid.range(s.energies.items, rows[0], rows[1]));
    }

    /// Takes the energies that were scanned since. Out of memory, it waits.
    fn takeEnergies(s: *State, gpa: std.mem.Allocator, app: *const App, d: *const App.Document) void {
        if (s.energies_of != app.documents_opened) {
            s.energies_of = app.documents_opened;
            s.energies.clearRetainingCapacity();
            s.energy_pyramid.deinit(gpa);
            s.energy_pyramid = .{};
        }
        const scanned = d.stream.energiesScanned();
        if (scanned <= s.energies.items.len) return;
        s.energies.ensureTotalCapacity(gpa, scanned) catch return;
        for (s.energies.items.len..scanned) |i| s.energies.appendAssumeCapacity(d.stream.energy(i) orelse std.math.nan(f64));
        s.energy_pyramid.update(gpa, s.energies.items, 0);
    }

    /// Keep the playhead in view. A new file starts with everything in view, or
    /// `initial`.
    pub fn follow(s: *State, app: *const App, d: *const App.Document) void {
        const n = d.frameCount();
        if (s.document != app.documents_opened) {
            s.document = app.documents_opened;
            s.window = .all(n);
            s.opened_with = null;
            if (s.initial) |r| if (s.coord == null) {
                s.window = .between(r[0], r[1], n);
                s.opened_with = r;
            } else s.showFrames(r, n);
            s.initial = null;
            s.fitted = s.initial_fitted;
            s.initial_fitted = null;
            s.pan_x = null;
            s.grab = null;
        } else if (app.plot_drag == null and s.grab == null) {
            // Not while dragging: it would run away under the mouse. Pausing
            // moves the playhead too, as part of playing.
            if (s.place(playhead(app, d))) |now| {
                s.window = s.window.following(s.last_head, now, app.playing or s.was_playing, n);
            }
        }
        s.was_playing = app.playing;
        s.last_head = s.place(playhead(app, d)) orelse s.last_head;
    }
};

/// Where the playhead is, in frames: between two if it rests there or while a blend
/// plays, which aren't next to each other if one that can't be read is between them.
pub fn playhead(app: *const App, d: *const App.Document) f64 {
    const from: f64 = @floatFromInt(d.current);
    if (!app.playing) if (app.rest) |r| if (r.frame == d.current) return from + r.part;
    const t: f64 = if (app.playing) app.blendTime() else 0;
    const next = d.display.next orelse return from;
    return if (t > 0) from + t * (@as(f64, @floatFromInt(next.index)) - from) else from;
}

/// Show every frame, and every value.
pub fn showAll(app: *App, n: usize) void {
    const was_fitted = isFitted(app);
    app.timeline.window = app.timeline.window.whole(n);
    resetScales(app);
    dispatch_mod.echo(app, .{ .view_window = .{
        .start = app.timeline.window.lo + 1,
        .end = app.timeline.window.hi + 1,
    } }, false);
    if (was_fitted) dispatch_mod.echo(app, .{ .reset_scales = .{} }, false);
}

/// Zoom in (`factor` > 1) or out by a key, at the playhead if it is in view.
pub fn zoomKey(app: *App, factor: f64) void {
    const d = &(app.doc orelse return);
    const s = &app.timeline;
    const n = d.frameCount();
    const head = s.place(playhead(app, d));
    const at = if (head != null and s.window.containsAt(head.?)) head.? else s.window.middle();
    s.window = s.window.zoomed(at, factor, n);
    dispatch_mod.echo(app, .{ .view_window = .{
        .start = s.window.lo + 1,
        .end = s.window.hi + 1,
    } }, false);
}

pub fn fitScales(app: *App) void {
    app.timeline.fitted = app.timeline.scaleInView();
    for (app.data.lanes.items) |*l| l.fitted = lanes.scaleInView(app, l.*);
    for (app.computed.vars.items) |v| if (v.has_lane) {
        v.fitted = computed_mod.scaleInView(app, v);
    };
}

pub fn resetScales(app: *App) void {
    app.timeline.fitted = null;
    for (app.data.lanes.items) |*l| l.fitted = null;
    for (app.computed.vars.items) |v| v.fitted = null;
}

fn isFitted(app: *const App) bool {
    if (app.timeline.fitted != null) return true;
    for (app.data.lanes.items) |l| if (l.fitted != null) return true;
    for (app.computed.vars.items) |v| if (v.has_lane and v.fitted != null) return true;
    return false;
}

pub const hint: [:0]const u8 = "drag: scrub   right drag: finely   Shift+drag: mark a range   Ctrl+wheel: zoom   Shift+wheel or middle drag: pan   Z: show all";

/// How high the plots are, in pixels. The energy's is first.
const Heights = struct {
    view: f32,
    all: f32,
    stretched: f32,

    fn of(app: *App) Heights {
        const fs = c.igGetFontSize();
        var buf: [max_slots]*cv.layout.Slot = undefined;
        const slots = slotsOf(app, &buf);
        // Something to say that nothing is shown.
        if (slots.len == 0) return .{ .view = cv.layout.Slot.default_height * fs, .all = cv.layout.Slot.default_height * fs, .stretched = 1 };
        const content = cv.layout.content(slots);
        const view = app.timeline.panel.view(content, windowHeight(), rest());
        const k = cv.layout.stretch(slots, view);
        return .{ .view = @ceil(view * fs), .all = @max(content, if (k > 1) view else 0) * fs, .stretched = k };
    }

    fn slot(hs: Heights, s: cv.layout.Slot) f32 {
        return cv.layout.drawn(s, hs.stretched) * c.igGetFontSize();
    }
};

/// More can't be told apart, nor scrolled through.
const max_slots = 256;

/// The plots shown, from the top.
fn slotsOf(app: *App, buf: *[max_slots]*cv.layout.Slot) []const *cv.layout.Slot {
    var n: usize = 0;
    while (n < buf.len) : (n += 1) buf[n] = app.data.slot(n) orelse break;
    for (app.computed.vars.items) |v| {
        if (!v.has_lane) continue;
        if (n >= buf.len) break;
        buf[n] = &v.slot;
        n += 1;
    }
    return buf[0..n];
}

/// In font sizes.
fn windowHeight() f32 {
    return c.igGetMainViewport().*.Size.y / c.igGetFontSize();
}

/// What the timeline has besides its plots, in font sizes: the bar, the buttons, the
/// axis and the strip (see `timeline.height`).
fn rest() f32 {
    const style = c.igGetStyle();
    const px = 2 * c.igGetFrameHeightWithSpacing() + style.*.WindowPadding.y * 2 + style.*.ItemSpacing.y +
        axisHeight() + style.*.ItemSpacing.y + c.igGetFrameHeight();
    return px / c.igGetFontSize();
}

fn mouseY() f32 {
    return c.igGetMousePos().y;
}

fn markSize() f32 {
    return c.igGetFontSize() * 0.4;
}

/// Marks and frame numbers under the plots.
fn axisHeight() f32 {
    return c.igGetFontSize() * 1.2 + 2.5 * markSize();
}

pub fn height(app: *App) f32 {
    return Heights.of(app).view + axisHeight() + c.igGetStyle().*.ItemSpacing.y + c.igGetFrameHeight();
}

/// How many values fit along a plot's axis.
fn tickCount(h: f32) usize {
    return @intFromFloat(@max(h / (c.igGetFontSize() * 1.4), 2));
}

fn ticksWidth(scale: Scale, most: usize) f32 {
    const t: Ticks = .of(scale, most);
    var widest: f32 = 0;
    for (0..t.count) |i| {
        var buf: [64]u8 = undefined;
        const s = t.print(&buf, i) catch continue;
        widest = @max(widest, c.igCalcTextSize(s.ptr, null, false, -1).x);
    }
    return widest;
}

/// Room left of the plots for their values.
fn gutter(app: *App) f32 {
    // Other tick labels would move everything sideways.
    if (app.timeline.drag != null and app.timeline.gutter > 0) return app.timeline.gutter;
    var widest: f32 = 0;
    const hs: Heights = .of(app);
    if (app.data.show_energy and !app.data.energy_slot.collapsed) if (app.timeline.scale()) |s| {
        widest = ticksWidth(s, tickCount(hs.slot(app.data.energy_slot)));
    };
    for (app.data.lanes.items) |l| if (!l.slot.collapsed) if (lanes.scaleOf(l)) |s| {
        widest = @max(widest, ticksWidth(s, tickCount(hs.slot(l.slot))));
    };
    for (app.computed.vars.items) |v| if (v.has_lane and !v.slot.collapsed) if (computed_mod.scaleOf(app, v)) |s| {
        widest = @max(widest, ticksWidth(s, tickCount(hs.slot(v.slot))));
    };
    // In steps, so that it seldom moves.
    const fs = c.igGetFontSize();
    var buf: [64]u8 = undefined;
    widest = @max(widest, c.igCalcTextSize(axisName(app, &buf).ptr, null, false, -1).x);
    app.timeline.gutter = @ceil((widest + 1.8 * fs) / fs) * fs;
    return app.timeline.gutter;
}

/// Energies are one to a frame.
const each_frame: cv.alignment.Alignment = .{ .rule = .whole, .frames_per_row = 1, .confirmed = true };

fn asScale(r: cv.pyramid.Range) ?Scale {
    return if (r.known()) .{ .lo = r.lo, .hi = r.hi } else null;
}

/// For the menu's button; short.
fn axisName(app: *const App, buf: []u8) [:0]const u8 {
    const k = app.timeline.coord_key orelse return "frame";
    return switch (k.choice) {
        .path => "rxn coord",
        .computed => |id| blk: {
            const v = app.computed.findById(id) orelse break :blk "axis";
            const name = lanes.cut(v.name, 10);
            break :blk (if (v.unit) |u| ui.printZ(buf, "{s} ({s})", .{ name, lanes.cut(u, 8) }) else ui.printZ(buf, "{s}", .{name})) catch "axis";
        },
        .variable => |v| blk: {
            const a = v.source;
            const name = lanes.cut(a.table.columns[v.column].name, 10);
            break :blk (if (a.unitOf(v.column)) |u| ui.printZ(buf, "{s} ({s})", .{ name, lanes.cut(u, 8) }) else ui.printZ(buf, "{s}", .{name})) catch "axis";
        },
    };
}

pub fn coordUnit(app: *const App) ?[]const u8 {
    const choice = (app.timeline.coord_key orelse return null).choice;
    return switch (choice) {
        .path => app.doc.?.reaction_path.?.unit,
        .computed => |id| blk: {
            const v = app.computed.findById(id) orelse break :blk null;
            break :blk lanes.cut(v.unit orelse break :blk null, 20);
        },
        .variable => |k| lanes.cut(k.source.unitOf(k.column) orelse return null, 20),
    };
}

/// What the axis can be, and what it can't and why.
fn axisMenu(app: *App, n: usize) void {
    var buf: [64]u8 = undefined;
    const label = axisName(app, &buf);
    c.igPushID_Str("axis menu");
    defer c.igPopID();
    if (c.igSmallButton(label.ptr)) _ = c.igOpenPopup_Str("choose", 0);
    const chosen_now: ?data_mod.AxisChoice = if (app.timeline.coord_key) |k| k.choice else null;
    if (chosen_now) |choice| switch (choice) {
        .path => ui.tooltip("The reaction coordinate: the distance along the path, as in the file. 0 where the paths start, negative on the reverse one. Click for another axis."),
        .computed => |id| {
            var tip: [256]u8 = undefined;
            const cname = if (app.computed.findById(id)) |v| lanes.cut(v.name, 80) else "computed";
            ui.tooltip(ui.printZ(&tip, "{s} (computed variable). Click for another axis.", .{cname}) catch "");
        },
        .variable => |v| {
            var tip: [400]u8 = undefined;
            const col = v.source.table.columns[v.column].name;
            ui.tooltip(ui.printZ(&tip, "{s} of {s}. Frames between two of its samples are spread evenly; that is only where they are, values are never estimated. Click for another axis.", .{ lanes.cut(col, 80), lanes.cut(std.fs.path.basename(v.source.path), 80) }) catch "");
        },
    } else ui.tooltip("The axis is the frame number. Click for another.");
    if (!c.igBeginPopup("choose", 0)) return;
    defer c.igEndPopup();
    const s = &app.data;
    if (c.igSelectable_Bool("frame", s.axis == null, 0, ui.v2(0, 0))) {
        dispatch_mod.ui(app, .{ .set_axis = .{ .name = "frame" } });
    }
    if (app.doc.?.reaction_path) |p| {
        var line: [128]u8 = undefined;
        var why: [64]u8 = undefined;
        const refused = p.refusal();
        const words = ui.printZ(&line, "reaction coordinate{s}{s}{s}{s}{s}", .{
            if (p.unit != null) " (" else "",       p.unit orelse "",
            if (p.unit != null) ")" else "",        if (refused != null) ": " else "",
            if (refused) |r| r.write(&why) else "",
        }) catch "";
        const chosen = if (s.axis) |x| x == .path else false;
        if (c.igSelectable_Bool(words.ptr, chosen, if (refused != null) c.ImGuiSelectableFlags_Disabled else 0, ui.v2(0, 0))) {
            dispatch_mod.ui(app, .{ .set_axis = .{ .name = "path" } });
        }
    }
    if (app.computed.vars.items.len > 0) {
        c.igSeparator();
        ui.textDisabled("Computed", .{});
        for (app.computed.vars.items, 0..) |v, idx| {
            c.igPushID_Int(@intCast(100000 + idx));
            defer c.igPopID();
            const refused = computed_mod.axisRefusal(app, v, n);
            var why: [64]u8 = undefined;
            var line: [256]u8 = undefined;
            const words = ui.printZ(&line, "{s}{s}{s}{s}{s}{s}", .{
                lanes.cut(v.name, 80),             if (v.unit != null) " (" else "",
                lanes.cut(v.unit orelse "", 20),   if (v.unit != null) ")" else "",
                if (refused != null) ": " else "", if (refused) |r| r.write(&why) else "",
            }) catch continue;
            const chosen = if (s.axis) |x| x == .computed and x.computed == v.id else false;
            const flags: c_int = if (refused != null) c.ImGuiSelectableFlags_Disabled else 0;
            if (c.igSelectable_Bool(words.ptr, chosen, flags, ui.v2(0, 0))) {
                dispatch_mod.ui(app, .{ .set_axis = .{ .name = v.name } });
            }
        }
    }
    for (s.sources.items, 0..) |a, i| {
        c.igPushID_Int(@intCast(i));
        defer c.igPopID();
        a.lock();
        defer a.unlock();
        c.igSeparator();
        ui.textDisabled("{s}", .{std.fs.path.basename(a.path)});
        for (a.table.columns, 0..) |col, k| {
            c.igPushID_Int(@intCast(k));
            defer c.igPopID();
            const refused = a.refusal(k, n);
            var why: [64]u8 = undefined;
            var line: [256]u8 = undefined;
            const unit = a.unitOf(k);
            const words = ui.printZ(&line, "{s}{s}{s}{s}{s}{s}", .{
                lanes.cut(col.name, 80),           if (unit != null) " (" else "",
                lanes.cut(unit orelse "", 20),     if (unit != null) ")" else "",
                if (refused != null) ": " else "", if (refused) |r| r.write(&why) else "",
            }) catch continue;
            const chosen = if (s.axis) |x| x == .variable and x.variable.source == a and x.variable.column == k else false;
            const flags: c_int = if (refused != null) c.ImGuiSelectableFlags_Disabled else 0;
            if (c.igSelectable_Bool(words.ptr, chosen, flags, ui.v2(0, 0))) {
                s.axis = .{ .variable = .{ .source = a, .column = k } };
                dispatch_mod.echo(app, .{ .set_axis = .{ .name = col.name, .source = data_mod.echoPath(app, a.path) } }, false);
            }
        }
    }
}

/// Round values along the axis.
fn valueTicks(dl: *c.ImDrawList, axis: Axis, y: f32, col: u32) void {
    const x = axis.coord.?;
    const fs = c.igGetFontSize();
    const ends = [_]f64{ x.valueOf(axis.window.lo), x.valueOf(axis.window.hi) };
    const scale: Scale = .{ .lo = @min(ends[0], ends[1]), .hi = @max(ends[0], ends[1]) };
    var most: usize = @intFromFloat(@max(axis.width / (6 * fs), 2));
    var t: Ticks = .of(scale, most);
    // Fewer, if their labels are long.
    while (most > 2 and (ticksWidth(scale, most) + fs) * @as(f32, @floatFromInt(t.count)) > axis.width) {
        most = @max(most / 2, 2);
        t = .of(scale, most);
    }
    for (0..t.count) |i| {
        var buf: [64]u8 = undefined;
        const label = t.print(&buf, i) catch continue;
        const px = axis.window.toX(x.placeOf(t.value(i)), axis.x0, axis.width);
        c.ImDrawList_AddLine(dl, ui.v2(px, y), ui.v2(px, y + fs * 0.25), col, 1, 0);
        const lw = c.igCalcTextSize(label.ptr, null, false, -1).x;
        const lx = std.math.clamp(px - lw / 2, axis.x0, @max(axis.x0 + axis.width - lw, axis.x0));
        c.ImDrawList_AddText_Vec2(dl, ui.v2(lx, y + fs * 0.2), col, label.ptr, null);
    }
}

/// Round values left of a plot, and faint lines across it.
pub fn valueAxis(dl: *c.ImDrawList, scale: Scale, axis: Axis, top: f32, h: f32) void {
    const fs = c.igGetFontSize();
    const t: Ticks = .of(scale, tickCount(h));
    const col = c.igGetColorU32_Col(c.ImGuiCol_TextDisabled, 1);
    const line = c.igGetColorU32_Col(c.ImGuiCol_Border, 0.7);
    for (0..t.count) |i| {
        var buf: [64]u8 = undefined;
        const s = t.print(&buf, i) catch continue;
        const y = yOf(t.value(i), scale, top, h, 4);
        c.ImDrawList_AddLine(dl, ui.v2(axis.x0 - 0.3 * fs, y), ui.v2(axis.x0 + axis.width, y), line, 1, 0);
        const size = c.igCalcTextSize(s.ptr, null, false, -1);
        const ty = std.math.clamp(y - size.y / 2, top, @max(top + h - size.y, top));
        c.ImDrawList_AddText_Vec2(dl, ui.v2(axis.x0 - 0.5 * fs - size.x, ty), col, s.ptr, null);
    }
}

const Mark = cv.edit.EditSession.Mark;

/// The mark within `reach` of x, the nearest one. Many frames can share a pixel,
/// so only this gets to an edited frame for sure.
fn markAt(marks: []const Mark, x: f32, reach: f32, axis: Axis) ?Mark {
    var best: ?Mark = null;
    var best_d = reach;
    for (marks) |m| {
        const dist = @abs((axis.xOf(m.index) orelse continue) - x);
        if (dist < best_d or (best == null and dist == best_d)) {
            best = m;
            best_d = dist;
        }
    }
    return best;
}

test "the mouse gets to the mark it is on, however many frames share a pixel" {
    const marks = [_]Mark{ .{ .index = 0, .unsaved = true }, .{ .index = 250_123, .unsaved = true }, .{ .index = 250_125, .unsaved = true }, .{ .index = 499_999, .unsaved = false } };
    const n = 500_000;
    const axis: Axis = .{ .window = .all(n), .x0 = 10, .width = 1000 };
    const x = axis.xOf(250_123).?;
    try std.testing.expectEqual(250_123, markAt(marks[0..2], x + 4, 5, axis).?.index);
    try std.testing.expectEqual(null, markAt(&marks, x + 6, 5, axis));
    try std.testing.expectEqual(0, markAt(&marks, 8, 5, axis).?.index);
    try std.testing.expectEqual(499_999, markAt(&marks, 1010, 5, axis).?.index);
    try std.testing.expectEqual(null, markAt(&.{}, x, 5, axis));
    // Zoomed in, ones that shared a pixel are apart, and others out of reach.
    const near: Axis = .{ .window = .between(250_100, 250_150, n), .x0 = 10, .width = 1000 };
    try std.testing.expectEqual(250_123, markAt(&marks, near.xOf(250_123).?, 5, near).?.index);
    try std.testing.expectEqual(250_125, markAt(&marks, near.xOf(250_125).?, 5, near).?.index);
    try std.testing.expectEqual(null, markAt(&marks, 10, 5, near));
    // A single frame.
    const one: Axis = .{ .window = .all(1), .x0 = 10, .width = 1000 };
    try std.testing.expectEqual(0, markAt(marks[0..1], 10.5, 5, one).?.index);
}

pub fn draw(app: *App, d: *App.Document) void {
    const s = &app.timeline;
    s.takeEnergies(app.gpa, app, d);
    s.follow(app, d);
    const reach = if (s.coord) |*x| x.beyond() else data_mod.reach(app);
    s.window = s.window.reaching(reach[0], reach[1], d.frameCount());
    s.hovered = false;
    plot(app, d);
    strip(app, d);
}

/// The wheel over an item whose axis this is.
fn wheel(app: *App, axis: Axis, n: usize) void {
    const s = &app.timeline;
    const before = s.window;
    const mods = c.SDL_GetModState();
    var moved = s.wheel;
    moved.ctrl = (mods & c.SDL_KMOD_CTRL) != 0;
    moved.shift = (mods & c.SDL_KMOD_SHIFT) != 0;
    s.window = s.window.wheeled(axis.window.fromX(c.igGetMousePos().x, axis.x0, axis.width), moved, n);
    if (s.window.lo != before.lo or s.window.hi != before.hi) {
        dispatch_mod.echo(app, .{ .view_window = .{
            .start = s.window.lo + 1,
            .end = s.window.hi + 1,
        } }, true);
    }
}

/// The buttons that collapse plots, and the edges between them, to drag.
fn arrange(app: *App, dl: *c.ImDrawList, hs: Heights, at: c.ImVec2_c, width: f32) void {
    const fs = c.igGetFontSize();
    const grip = fs * 0.4;
    var y = at.y;
    var buf: [max_slots]*cv.layout.Slot = undefined;
    for (slotsOf(app, &buf), 0..) |slot, i| {
        c.igPushID_Int(@intCast(i));
        defer c.igPopID();
        const h = hs.slot(slot.*);
        c.igSetCursorScreenPos(ui.v2(at.x + 0.2 * fs, y + 0.2 * fs));
        if (c.igInvisibleButton("##fold", ui.v2(fs, fs), 0)) slot.collapsed = !slot.collapsed;
        const hot = c.igIsItemHovered(0);
        ui.tooltip(if (slot.collapsed) "Open this plot" else "Collapse this plot");
        const col = c.igGetColorU32_Col(if (hot) c.ImGuiCol_Text else c.ImGuiCol_TextDisabled, 1);
        const m = ui.v2(at.x + 0.7 * fs, y + 0.7 * fs);
        const r = 0.3 * fs;
        if (slot.collapsed) {
            c.ImDrawList_AddTriangleFilled(dl, ui.v2(m.x - 0.6 * r, m.y - r), ui.v2(m.x + r, m.y), ui.v2(m.x - 0.6 * r, m.y + r), col);
        } else c.ImDrawList_AddTriangleFilled(dl, ui.v2(m.x - r, m.y - 0.6 * r), ui.v2(m.x + r, m.y - 0.6 * r), ui.v2(m.x, m.y + r), col);
        // The edge above it.
        c.igSetCursorScreenPos(ui.v2(at.x + 1.4 * fs, y));
        _ = c.igInvisibleButton("##edge", ui.v2(@max(width - 1.4 * fs, 1), grip), 0);
        dragEdge(app, i, slot.height, at.x, y, width);
        if (c.igIsItemHovered(0) and c.igIsMouseDoubleClicked_Nil(c.ImGuiMouseButton_Left)) slot.* = .{};
        y += h;
    }
}

/// The last item is an edge: what is shown of it, and the beginning of a drag.
fn dragEdge(app: *App, slot: ?usize, start: f32, x: f32, y: f32, width: f32) void {
    if (!c.igIsItemHovered(0) and !c.igIsItemActive()) return;
    c.igSetMouseCursor(c.ImGuiMouseCursor_ResizeNS);
    c.ImDrawList_AddLine(c.igGetWindowDrawList(), ui.v2(x, y + 1), ui.v2(x + width, y + 1), c.igGetColorU32_Col(c.ImGuiCol_SeparatorHovered, 1), 2, 0);
    if (c.igIsItemActivated()) {
        var buf: [max_slots]*cv.layout.Slot = undefined;
        app.timeline.drag = .{ .slot = slot, .mouse = c.igGetMousePos().y / c.igGetFontSize(), .start = start };
        app.timeline.drag_document = app.documents_opened;
        app.timeline.drag_slots = slotsOf(app, &buf).len;
    }
}

/// The edge above the timeline, to drag it higher.
pub fn panelEdge(app: *App, y: f32, x: f32, width: f32) void {
    c.igSetCursorScreenPos(ui.v2(x, y));
    _ = c.igInvisibleButton("##panel edge", ui.v2(@max(width, 1), c.igGetFontSize() * 0.4), 0);
    dragEdge(app, null, Heights.of(app).view / c.igGetFontSize(), x, y, width);
    if (c.igIsItemHovered(0) and c.igIsMouseDoubleClicked_Nil(c.ImGuiMouseButton_Left)) app.timeline.panel.height = null;
}

/// Before anything is laid out, so that nothing lags behind the mouse.
pub fn applyDrag(app: *App) void {
    const s = &app.timeline;
    const d = &(s.drag orelse return);
    var buf: [max_slots]*cv.layout.Slot = undefined;
    const slots = slotsOf(app, &buf);
    // Let go, or what it was dragging isn't there any more.
    if (!c.igIsMouseDown_Nil(c.ImGuiMouseButton_Left) or s.drag_document != app.documents_opened or s.drag_slots != slots.len) {
        s.drag = null;
        return;
    }
    _ = d.apply(slots, &s.panel, c.igGetMousePos().y / c.igGetFontSize(), windowHeight(), rest());
}

fn plot(app: *App, d: *App.Document) void {
    const s = &app.timeline;
    const n = d.frameCount();
    const marks = app.session.marks(app.gpa) catch &.{};
    defer app.gpa.free(marks);
    const fs = c.igGetFontSize();
    const outer0 = c.igGetCursorScreenPos();
    const outer_w = @max(c.igGetContentRegionAvail().x, 1);
    const hs: Heights = .of(app);
    const all_h = hs.all;
    const view_h = hs.view;
    const h = hs.slot(app.data.energy_slot);
    const bar_w = if (all_h > view_h + 0.5) c.igGetStyle().*.ScrollbarSize else 0;
    // The frames keep off the edges, so that the first and last can be seen.
    const inset = fs * 0.4;
    const left = outer0.x + gutter(app) + inset;
    const w = @max(outer_w - (left - outer0.x) - inset - bar_w, 1);
    const outer1 = ui.v2(outer0.x + outer_w, outer0.y + view_h + axisHeight());
    const outer_dl = c.igGetWindowDrawList();
    c.ImDrawList_AddRectFilled(outer_dl, outer0, outer1, c.igGetColorU32_Col(c.ImGuiCol_FrameBg, 1), 3, 0);

    // The frame axis, which stays in view, then the plots, which scroll.
    const axis_top = outer0.y + view_h;
    c.igSetCursorScreenPos(ui.v2(outer0.x, axis_top));
    // The menu is on it.
    c.igSetNextItemAllowOverlap();
    _ = c.igInvisibleButton("##axis", ui.v2(outer_w, axisHeight()), 0);
    const on_axis = c.igIsItemHovered(0);
    const axis_active = c.igIsItemActive();
    c.igSetCursorScreenPos(outer0);
    c.igPushStyleColor_U32(c.ImGuiCol_ChildBg, 0);
    defer c.igPopStyleColor(1);
    if (s.drag) |drag| if (drag.moved and drag.slot != null and all_h > view_h) {
        // Scrolled so that the edge is at the mouse.
        var edge_y: f32 = 0;
        var buf: [max_slots]*cv.layout.Slot = undefined;
        for (slotsOf(app, &buf)[0..@min(drag.slot.?, app.timeline.drag_slots)]) |slot| edge_y += hs.slot(slot.*);
        c.igSetNextWindowScroll(ui.v2(-1, std.math.clamp(edge_y - (mouseY() - outer0.y), 0, all_h - view_h)));
    };
    _ = c.igBeginChild_Str("##plots", ui.v2(outer_w, view_h), 0, 0);
    const dl = c.igGetWindowDrawList();
    const p0 = ui.v2(left, c.igGetCursorScreenPos().y);
    const p1 = ui.v2(p0.x + w, p0.y + all_h);
    // The value boxes are on it.
    c.igSetNextItemAllowOverlap();
    _ = c.igInvisibleButton("##values", ui.v2(outer_w - bar_w, all_h), 0);
    const hovered = c.igIsItemHovered(0) or on_axis;
    const active = c.igIsItemActive() or axis_active;
    const mouse = c.igGetMousePos();

    // Also over the value boxes, but not the scroll bar.
    const over = hovered or (c.igIsWindowHovered(0) and mouse.x < outer0.x + outer_w - bar_w);

    // Pan and zoom first, so that everything below is drawn where it ends up.
    if (over) {
        s.hovered = true;
        wheel(app, .{ .window = s.window, .x0 = p0.x, .width = w }, n);
        if (c.igIsMouseClicked_Bool(c.ImGuiMouseButton_Middle, false)) s.pan_x = mouse.x;
        if (c.igIsMouseClicked_Bool(c.ImGuiMouseButton_Right, false)) app.beginFineScrub();
    }
    if (s.pan_x) |x| {
        if (c.igIsMouseDown_Nil(c.ImGuiMouseButton_Middle)) {
            s.window = s.window.dragged(mouse.x - x, w, n);
            s.pan_x = mouse.x;
        } else {
            s.pan_x = null;
            dispatch_mod.echo(app, .{ .view_window = .{
                .start = s.window.lo + 1,
                .end = s.window.hi + 1,
            } }, false);
        }
    }
    const axis = s.axis(p0.x, w);

    // Marks of edited frames are at the top of the axis.
    const mark_size = markSize();
    const in_marks = mouse.y >= axis_top and mouse.y <= axis_top + 2.5 * mark_size;
    const pointed: ?Mark = if (in_marks) markAt(marks, mouse.x, mark_size + 2, axis) else null;
    if (active and n > 0) {
        const i = if (pointed) |m| m.index else axis.frameAt(mouse.x, n);
        const shift = (c.SDL_GetModState() & c.SDL_KMOD_SHIFT) != 0;
        if (s.range_from) |from| {
            s.range = ordered(from, i);
        } else if (app.plot_drag == null and shift) {
            // Shift+drag marks a range instead of scrubbing.
            s.range_from = i;
            s.range = .{ i, i };
            s.range_document = app.documents_opened;
        } else {
            // A click clears it.
            if (app.plot_drag == null and s.range != null) {
                dispatch_mod.ui(app, .{ .clear_range = .{} });
            }
            // Holding the button still isn't asking for the frame again (playback
            // may have moved on from it meanwhile).
            if (app.plot_drag == i) app.moveTo(i) else app.setFrame(i);
            app.plot_drag = i;
        }
    } else {
        if (app.plot_drag) |dragged| {
            dispatch_mod.echo(app, .{ .goto = .{ .frame = .fromZero(dragged) } }, false);
        }
        app.plot_drag = null;
        // Shift+click without a drag marks nothing.
        if (s.range_from != null) if (s.range) |r| {
            if (r[0] == r[1]) {
                s.range = null;
            } else {
                dispatch_mod.echo(app, .{ .mark_range = .{
                    .start = cv.commands.FrameId.fromZero(r[0]),
                    .end = cv.commands.FrameId.fromZero(r[1]),
                } }, false);
            }
        };
        s.range_from = null;
    }

    const light = app.style.theme == .light;
    const accent = lineColor(app);
    const label_col = c.igGetColorU32_Col(c.ImGuiCol_TextDisabled, 1);
    const scanned = d.stream.energiesScanned();
    const unit = d.format.energyUnit();
    const head = playhead(app, d);
    var lane_top = if (app.data.show_energy) p0.y + h else p0.y;
    for (app.data.lanes.items, 0..) |l, i| {
        const lane_h = hs.slot(l.slot);
        lanes.draw(app, dl, i, axis, lane_top, lane_h, head);
        lane_top += lane_h;
    }
    var comp_lane_idx: usize = 0;
    for (app.computed.vars.items) |v| {
        if (!v.has_lane) continue;
        const lane_h = hs.slot(v.slot);
        computed_mod.drawLane(app, dl, v, app.data.lanes.items.len + comp_lane_idx, axis, lane_top, lane_h, head);
        lane_top += lane_h;
        comp_lane_idx += 1;
    }
    arrange(app, dl, hs, ui.v2(outer0.x, p0.y), outer_w - bar_w);
    if (!app.data.show_energy) {
        if (app.data.lanes.items.len == 0 and app.computed.laneCount() == 0) c.ImDrawList_AddText_Vec2(dl, ui.v2(p0.x + 6, p0.y + 3), label_col, "nothing shown (see Data)", null);
    } else if (app.data.energy_slot.collapsed) {
        ui.valueBox("##energy", p1.x - 4, p0.y + 2, d.stream.energy(d.current));
        var buf: [64]u8 = undefined;
        ui.plotLabel(dl, p0.x + 6, p0.y + 3, label_col, energyLabel(app, d, &buf));
    } else if (s.scale()) |scale| {
        valueAxis(dl, scale, axis, p0.y, h);
        c.ImDrawList_PushClipRect(dl, ui.v2(p0.x - inset, p0.y), ui.v2(p1.x + inset, p0.y + h), true);
        lanes.curve(dl, false, s.energies.items.len == n, s.energies.items, &s.energy_pyramid, each_frame, scale, axis, n, p0.y, h, 4, accent, lanes.Edited{ .app = app });
        // The top of a path, pointed at from below.
        if (d.reaction_path) |p| if (p.highest) |i| if (axis.xOf(i)) |x| if (d.stream.energy(i)) |e| {
            const y = yOf(e, scale, p0.y, h, 4) + 3;
            const m = markSize();
            c.ImDrawList_AddTriangleFilled(dl, ui.v2(x, y), ui.v2(x + 0.8 * m, y + 1.6 * m), ui.v2(x - 0.8 * m, y + 1.6 * m), c.igGetColorU32_Col(c.ImGuiCol_Text, 1));
        };
        c.ImDrawList_PopClipRect(dl);
        // Frames loaded ahead of the scan have energies the curve hasn't got yet.
        if (s.energies.items.len < n) aheadOfScan(dl, d, s.energies.items.len, scale, axis, p0.y, h, accent);
        var buf: [64]u8 = undefined;
        ui.valueBox("##energy", p1.x - 4, p0.y + 2, d.stream.energy(d.current));
        if (app.session.isEdited(d.current)) lanes.staleNote(dl, p1.x - 4, p0.y + 2, d.stream.energy(d.current));
        ui.plotLabel(dl, p0.x + 6, p0.y + 3, label_col, energyLabel(app, d, &buf));
        // Once its energies have been read (or while Find matches are active).
        const marked = markedRange(app);
        const find_active = app.find.isActive();
        if ((marked != null or find_active) and h > fs * 3) {
            if (find_active) {
                const stats_range = find_mod.rangeOverMatchesPerFrame(app.find.matches.items(), marked, s.energies.items);
                find_mod.drawLaneStatsNote(dl, p0.x + 6, p0.y + fs * 1.3, label_col, marked, true, stats_range);
            } else if (marked) |r| if (s.energies.items.len > r[1] or s.energies.items.len == n) {
                const end = @min(r[1] + 1, s.energies.items.len);
                const in_range: cv.pyramid.Range = if (r[0] < end) s.energy_pyramid.range(s.energies.items, r[0], end) else .{};
                find_mod.drawLaneStatsNote(dl, p0.x + 6, p0.y + fs * 1.3, label_col, r, false, in_range);
            };
        }
    } else {
        const msg: [:0]const u8 = if (scanned < n) "scanning energies..." else "no energies in this file";
        c.ImDrawList_AddText_Vec2(dl, ui.v2(p0.x + 6, p0.y + 3), label_col, msg.ptr, null);
    }

    rangeBand(app, dl, axis, p0.y, p1.y);
    rangeMenu(app, axis);
    // Diff reference marker and playhead.
    if (n > 1) {
        if (app.diff) |df| if (axis.xOf(df.reference.index)) |x| {
            const rc = App.reference_color;
            c.ImDrawList_AddLine(dl, ui.v2(x, p0.y), ui.v2(x, p1.y), ui.rgba(rc[0], rc[1], rc[2], 1), 2, 0);
            const label_w = c.igCalcTextSize("ref", null, false, -1).x;
            const label_x = if (x + label_w + 8 > p1.x) x - label_w - 4 else x + 4;
            c.ImDrawList_AddText_Vec2(dl, ui.v2(label_x, outer0.y + view_h - fs - 2), c.igGetColorU32_Col(c.ImGuiCol_Text, 1), "ref", null);
        };
        if (axis.place(head)) |at| if (s.window.containsAt(at)) {
            const x = s.window.toX(at, axis.x0, axis.width);
            c.ImDrawList_AddLine(dl, ui.v2(x, p0.y), ui.v2(x, p1.y), headColor(app, light), 2, 0);
        };
    }
    c.igEndChild();

    if (s.coord != null) {
        valueTicks(outer_dl, axis, axis_top + 2.5 * mark_size, label_col);
    } else ticks(outer_dl, axis, n, axis_top + 2.5 * mark_size, label_col);
    if (s.coord) |*x| {
        const at = blk: {
            const choice = s.coord_key.?.choice;
            switch (choice) {
                .path => break :blk cv.path.alignment,
                .computed => break :blk each_frame,
                .variable => |v| {
                    const a = v.source;
                    a.lock();
                    defer a.unlock();
                    break :blk a.aligned(n);
                },
            }
        };
        var buf: [128]u8 = undefined;
        var notes: std.Io.Writer = .fixed(buf[0 .. buf.len - 1]);
        if (!at.confirmed) notes.print("axis position {s}  ", .{at.standing()}) catch {};
        if (x.first > 0) notes.print("{d} frame{s} before its first sample not shown", .{ x.first, if (x.first == 1) "" else "s" }) catch {};
        buf[notes.end] = 0;
        c.ImDrawList_AddText_Vec2(outer_dl, ui.v2(p1.x - c.igCalcTextSize(&buf, null, false, -1).x, axis_top), label_col, &buf, null);
    }
    find_mod.drawMatchTicks(app, outer_dl, axis, n, axis_top + 1, axis_top + 2.3 * mark_size);
    const mark_col = c.igGetColorU32_Col(c.ImGuiCol_Text, 1);
    for (marks) |m| {
        const x = axis.xOf(m.index) orelse continue;
        const base = axis_top + 2.2 * mark_size;
        const top = ui.v2(x, base - 2 * mark_size);
        const base_l = ui.v2(x - mark_size, base);
        const base_r = ui.v2(x + mark_size, base);
        // Hollow once saved.
        if (m.unsaved) {
            c.ImDrawList_AddTriangleFilled(outer_dl, top, base_l, base_r, mark_col);
        } else c.ImDrawList_AddTriangle(outer_dl, top, base_l, base_r, mark_col, 1.5, 0);
    }
    c.igSetCursorScreenPos(ui.v2(outer0.x, axis_top + 0.2 * fs));
    axisMenu(app, n);
    // On to what is below, wherever the items above left off.
    c.igSetCursorScreenPos(ui.v2(outer0.x, outer1.y + c.igGetStyle().*.ItemSpacing.y));
    if (hovered and n > 0 and s.pan_x == null) {
        // Scrubbing finely, the mouse stays and the playhead moves.
        const i = if (app.fine_scrub != null) d.current else if (pointed) |m| m.index else axis.frameAt(mouse.x, n);
        const at = if (app.fine_scrub != null) head else @as(f64, @floatFromInt(i));
        if (c.igBeginTooltip()) {
            // Long titles and notes wrap instead of widening it; leave enough room for
            // `file: column = value unit` without wrapping the unit onto a second line.
            c.igPushTextWrapPos(fs * 40);
            const stale_here = if (app.session.isEdited(i)) " (stale)" else "";
            if (d.stream.energy(i)) |e| ui.text("frame {d}: E = {d:.8} {s}{s}", .{ i + 1, e, unit orelse "", stale_here }) else ui.text("frame {d}", .{i + 1});
            const title = frameTitle(app, d, i);
            if (title.len > 0) ui.text("{s}{s}", .{ title, if (title.len == s.title.buf.len) "..." else "" });
            if (s.coord) |*x| {
                var buf: [256]u8 = undefined;
                ui.text("axis: {s}", .{x.describe(at, coordUnit(app), &buf)});
            }
            for (app.data.lanes.items) |lane| {
                // Names never change, so it needn't be locked for them.
                const name = lane.source.table.columns[lane.column].name;
                const file = std.fs.path.basename(lane.source.path);
                const stale = if (lanes.staleAt(app, lane, at)) " (stale)" else "";
                const col_unit = blk: {
                    lane.source.lock();
                    defer lane.source.unlock();
                    break :blk lane.source.unitOf(lane.column);
                };
                if (lanes.valueAt(app, lane, at)) |v| {
                    if (col_unit) |u| {
                        ui.text("{s}: {s} = {d:.8} {s}{s}", .{ file, name, v, u, stale });
                    } else {
                        ui.text("{s}: {s} = {d:.8}{s}", .{ file, name, v, stale });
                    }
                } else ui.text("{s}: {s} = -", .{ file, name });
            }
            for (app.computed.vars.items) |v| {
                if (!v.has_lane) continue;
                const sample = computed_mod.sampleAt(app, v, i);
                const stale = if (sample.stale) " (stale)" else "";
                if (sample.value) |val| {
                    if (v.unit) |u| {
                        ui.text("{s} = {d:.8} {s}{s}", .{ v.name, val, u, stale });
                    } else {
                        ui.text("{s} = {d:.8}{s}", .{ v.name, val, stale });
                    }
                } else {
                    ui.text("{s} = -", .{v.name});
                }
            }
            if (d.reaction_path) |p| if (p.highest == i) ui.text("highest point of the path", .{});
            for (marks) |m| if (m.index == i) markText(m);
            if (app.find.isActive() and app.find.matches.contains(i)) ui.textDisabled("Matches active Find filter", .{});
            if (markedRange(app)) |r| ui.textDisabled("Marked: frames {d} to {d}. Right-click it to save.", .{ r[0] + 1, r[1] + 1 });
            c.igPopTextWrapPos();
            c.igEndTooltip();
        }
    }
}

fn ordered(a: usize, b: usize) [2]usize {
    return .{ @min(a, b), @max(a, b) };
}

/// The range marked on the timeline of the open file, if there is one.
pub fn markedRange(app: *const App) ?[2]usize {
    const s = &app.timeline;
    const r = s.range orelse return null;
    if (s.range_document != app.documents_opened or r[0] == r[1]) return null;
    return r;
}

/// Where the band of a marked range is across the plots, if it is in view; and whether
/// each of its ends is.
const Band = struct { x0: f32, x1: f32, lo_shown: bool, hi_shown: bool };

fn bandOf(app: *const App, axis: Axis) ?Band {
    const r = markedRange(app) orelse return null;
    const a = axis.place(@floatFromInt(r[0])) orelse return null;
    const b = axis.place(@floatFromInt(r[1])) orelse return null;
    const lo = @max(a, axis.window.lo);
    const hi = @min(b, axis.window.hi);
    if (hi < lo) return null;
    const x0 = axis.window.toX(lo, axis.x0, axis.width);
    return .{ .x0 = x0, .x1 = @max(axis.window.toX(hi, axis.x0, axis.width), x0 + 2), .lo_shown = a >= axis.window.lo, .hi_shown = b <= axis.window.hi };
}

/// The band of a marked range across the plots, from the top to the bottom given.
fn rangeBand(app: *const App, dl: *c.ImDrawList, axis: Axis, top: f32, bottom: f32) void {
    const band = bandOf(app, axis) orelse return;
    const ac = app.style.theme.accent();
    c.ImDrawList_AddRectFilled(dl, ui.v2(band.x0, top), ui.v2(band.x1, bottom), ui.rgba(ac[0], ac[1], ac[2], 0.14), 0, 0);
    const edge = ui.rgba(ac[0], ac[1], ac[2], 0.7);
    if (band.lo_shown) c.ImDrawList_AddLine(dl, ui.v2(band.x0, top), ui.v2(band.x0, bottom), edge, 1, 0);
    if (band.hi_shown) c.ImDrawList_AddLine(dl, ui.v2(band.x1, top), ui.v2(band.x1, bottom), edge, 1, 0);
}

/// A right click on the band opens its menu (a right drag scrubs finely).
fn rangeMenu(app: *App, axis: Axis) void {
    const s = &app.timeline;
    if (s.right_click) {
        s.right_click = false;
        if (bandOf(app, axis)) |band| {
            const x = c.igGetMousePos().x;
            if (x >= band.x0 - 2 and x <= band.x1 + 2) _ = c.igOpenPopup_Str("##range menu", 0);
        }
    }
    if (!c.igBeginPopup("##range menu", 0)) return;
    defer c.igEndPopup();
    const r = markedRange(app) orelse return c.igCloseCurrentPopup();
    ui.textDisabled("Frames {d} to {d}", .{ r[0] + 1, r[1] + 1 });
    if (c.igMenuItem_Bool("Save range...", null, false, true)) app.saveDialogFor(.{ .range = r });
    if (c.igMenuItem_Bool("Clear range", "Esc", false, true)) dispatch_mod.ui(app, .{ .clear_range = .{} });
}

/// What frame `i` is called in its file, read when it is first asked for.
pub fn frameTitle(app: *App, d: *const App.Document, i: usize) []const u8 {
    const t = &app.timeline.title;
    if (t.document != app.documents_opened or t.index != i) {
        t.document = app.documents_opened;
        t.index = i;
        // Nothing to show is no reason to say so.
        const got: []const u8 = d.source.loadTitle(app.io, &t.buf, i) catch "";
        t.len = got.len;
    }
    return t.buf[0..t.len];
}

/// Which edits made the values of a frame stale.
fn markText(m: Mark) void {
    const saved = if (m.unsaved) "not saved" else "saved";
    if (m.last) |what| {
        // Undo is across frames, so the last step here may not be the one Ctrl+Z undoes next.
        ui.text("edited ({s}): last by {t}, {d} step{s} in the undo history", .{ saved, what, m.steps, if (m.steps == 1) "" else "s" });
    } else ui.text("edited ({s}): its edits are no longer in the undo history; Edit > Revert undoes them", .{saved});
    ui.textDisabled("Values read from files for this frame are stale. Click the mark to go there.", .{});
}

/// The energy's unit, whether it is fitted, and whether the playhead's is stale.
fn energyLabel(app: *const App, d: *const App.Document, buf: []u8) [:0]const u8 {
    const of = if (app.timeline.fitted != null) "  fitted" else "";
    // The energy at the playhead is the file's; an edited frame has none.
    const stale = if (app.session.isEdited(d.current)) "  stale at the playhead: its frame is edited" else "";
    const unit = d.format.energyUnit();
    return (if (unit) |u| ui.printZ(buf, "E ({s}){s}{s}", .{ u, of, stale }) else ui.printZ(buf, "E{s}{s}", .{ of, stale })) catch "E";
}

/// Dots for the energies of frames in view past `scanned`, if there are few enough.
fn aheadOfScan(dl: *c.ImDrawList, d: *const App.Document, scanned: usize, scale: Scale, axis: Axis, top: f32, h: f32, col: u32) void {
    const range = axis.frames(d.frameCount());
    const first = @max(range[0], scanned);
    if (range[1] <= first or range[1] - first > @as(usize, @intFromFloat(axis.width))) return;
    for (first..range[1]) |i| {
        const e = d.stream.energy(i) orelse continue;
        const x = axis.xOf(i) orelse continue;
        c.ImDrawList_AddCircleFilled(dl, ui.v2(x, yOf(e, scale, top, h, 4)), 2, col, 0);
    }
}

fn lineColor(app: *const App) u32 {
    return if (app.style.theme == .light) ui.rgba(0.12, 0.35, 0.80, 0.95) else ui.rgba(0.45, 0.75, 1.0, 0.9);
}

/// In a diff, the colour of the current frame.
fn headColor(app: *const App, light: bool) u32 {
    const cc = App.current_color;
    if (app.diff != null) return ui.rgba(cc[0], cc[1], cc[2], 1);
    return if (light) ui.rgba(0.85, 0.45, 0.0, 1) else ui.rgba(1, 0.85, 0.3, 1);
}

pub fn yOf(e: f64, scale: Scale, top: f32, h: f32, pad: f32) f32 {
    return top + pad + (1 - scale.height(e)) * (h - 2 * pad);
}

/// Frame numbers (1-based) at round places.
fn ticks(dl: *c.ImDrawList, axis: Axis, n: usize, y: f32, col: u32) void {
    if (n == 0) return;
    const fs = c.igGetFontSize();
    var buf: [32]u8 = undefined;
    const widest = ui.printZ(&buf, "{d}", .{n}) catch return;
    const room = c.igCalcTextSize(widest.ptr, null, false, -1).x + 2 * fs;
    const step = cv.window.tickStep(axis.window.span() * room / axis.width);
    const first: u64 = @intFromFloat(@max(@ceil(axis.window.lo) + 1, 1));
    var number = @max((first + step - 1) / step * step, 1);
    while (number <= n) : (number += step) {
        const i: usize = @intCast(number - 1);
        if (!axis.window.contains(i)) break;
        const x = axis.xOf(i) orelse break;
        c.ImDrawList_AddLine(dl, ui.v2(x, y), ui.v2(x, y + fs * 0.25), col, 1, 0);
        const label = ui.printZ(&buf, "{d}", .{number}) catch return;
        const lw = c.igCalcTextSize(label.ptr, null, false, -1).x;
        const lx = std.math.clamp(x - lw / 2, axis.x0, @max(axis.x0 + axis.width - lw, axis.x0));
        c.ImDrawList_AddText_Vec2(dl, ui.v2(lx, y + fs * 0.2), col, label.ptr, null);
    }
}

/// The whole trajectory with the window in it, and the zoom controls.
fn strip(app: *App, d: *App.Document) void {
    const s = &app.timeline;
    const n = d.frameCount();
    const fs = c.igGetFontSize();
    const style = c.igGetStyle();
    c.igBeginDisabled(!Window.canZoom(n));
    defer c.igEndDisabled();
    const slider_w = fs * 9;
    const inset = fs * 0.4;
    const outer0 = c.igGetCursorScreenPos();
    const fit_w = c.igCalcTextSize("Reset scales", null, false, -1).x + 2 * style.*.FramePadding.x;
    const outer_w = @max(c.igGetContentRegionAvail().x - slider_w - fit_w - 2 * style.*.ItemSpacing.x, fs * 4);
    const h = c.igGetFrameHeight();
    const outer1 = ui.v2(outer0.x + outer_w, outer0.y + h);
    _ = c.igInvisibleButton("##strip", ui.v2(outer_w, h), 0);
    const hovered = c.igIsItemHovered(0);
    const mouse = c.igGetMousePos();
    var whole = s.axis(outer0.x + inset, @max(outer_w - 2 * inset, 1));
    whole.window = s.window.whole(n);
    // At least wide enough to see and grab.
    var x_lo = whole.window.toX(s.window.lo, whole.x0, whole.width);
    var x_hi = whole.window.toX(s.window.hi, whole.x0, whole.width);
    const missing = 6 - (x_hi - x_lo);
    if (missing > 0) {
        x_lo -= missing / 2;
        x_hi += missing / 2;
    }
    const reach = fs * 0.4;
    const part: ?State.Part = if (@abs(mouse.x - x_lo) <= reach and mouse.x < x_lo + 2)
        .lo
    else if (@abs(mouse.x - x_hi) <= reach and mouse.x > x_hi - 2)
        .hi
    else if (mouse.x > x_lo and mouse.x < x_hi)
        .window
    else
        null;
    if (hovered) {
        s.hovered = true;
        wheel(app, whole, n);
        if (part == .lo or part == .hi) c.igSetMouseCursor(c.ImGuiMouseCursor_ResizeEW);
        if (c.igIsItemActivated()) {
            // Beside the window, it comes to the mouse.
            if (part == null) {
                s.window = s.window.centred(whole.window.fromX(mouse.x, whole.x0, whole.width), n);
            }
            const grabbed = part orelse .window;
            // Where that really is: it is drawn wider if it is narrow.
            const edge_x = whole.window.toX(if (grabbed == .hi) s.window.hi else s.window.lo, whole.x0, whole.width);
            s.grab = .{ .part = grabbed, .x = mouse.x, .off = mouse.x - edge_x };
        }
    }
    if (s.grab) |*g| {
        if (!c.igIsItemActive()) {
            s.grab = null;
            dispatch_mod.echo(app, .{ .view_window = .{
                .start = s.window.lo + 1,
                .end = s.window.hi + 1,
            } }, false);
        } else if (mouse.x != g.x) {
            const at = whole.window.fromX(mouse.x - g.off, whole.x0, whole.width);
            s.window = switch (g.part) {
                .lo => s.window.withLo(at, n),
                .hi => s.window.withHi(at, n),
                .window => s.window.panned(at - s.window.lo, n),
            };
            g.x = mouse.x;
        }
    }

    const dl = c.igGetWindowDrawList();
    const light = app.style.theme == .light;
    c.ImDrawList_AddRectFilled(dl, outer0, outer1, c.igGetColorU32_Col(c.ImGuiCol_FrameBg, 1), 3, 0);
    c.ImDrawList_PushClipRect(dl, outer0, outer1, true);
    if (asScale(s.energy_pyramid.range(s.energies.items, 0, s.energies.items.len))) |scale| {
        lanes.curve(dl, false, s.energies.items.len == n, s.energies.items, &s.energy_pyramid, each_frame, scale, whole, n, outer0.y, h, 3, lineColor(app), lanes.Edited{ .app = app });
    }
    find_mod.drawMatchTicks(app, dl, whole, n, outer1.y - 4, outer1.y - 1);
    const cover = c.igGetColorU32_Col(c.ImGuiCol_WindowBg, 0.65);
    c.ImDrawList_AddRectFilled(dl, outer0, ui.v2(x_lo, outer1.y), cover, 0, 0);
    c.ImDrawList_AddRectFilled(dl, ui.v2(x_hi, outer0.y), outer1, cover, 0, 0);
    if (n > 1) if (whole.toX(playhead(app, d))) |x| {
        c.ImDrawList_AddLine(dl, ui.v2(x, outer0.y), ui.v2(x, outer1.y), headColor(app, light), 2, 0);
    };
    const edge = c.igGetColorU32_Col(c.ImGuiCol_Text, 0.8);
    c.ImDrawList_AddRect(dl, ui.v2(x_lo, outer0.y + 1), ui.v2(x_hi, outer1.y - 1), edge, 2, 1, 0);
    // Handles, to be seen as such.
    for ([_]f32{ x_lo, x_hi }) |x| c.ImDrawList_AddLine(dl, ui.v2(x, outer0.y + h * 0.25), ui.v2(x, outer0.y + h * 0.75), edge, 3, 0);
    c.ImDrawList_PopClipRect(dl);
    if (hovered and s.grab == null) ui.tooltip("The whole trajectory. Drag the box to pan, its ends to zoom.");

    c.igSameLine(0, -1);
    c.igSetNextItemWidth(slider_w);
    var level: f32 = @floatCast(s.window.zoomLevel(n));
    if (c.igSliderFloat("##zoom", &level, 0, 1, "zoom", c.ImGuiSliderFlags_NoInput)) {
        // Around the playhead if it is in view.
        const current = s.place(playhead(app, d)) orelse s.window.lo - 1;
        const at = if (s.window.containsAt(current)) current else s.window.middle();
        s.window = s.window.atLevel(level, at, n);
    }
    if (c.igIsItemDeactivatedAfterEdit()) {
        dispatch_mod.echo(app, .{ .view_window = .{
            .start = s.window.lo + 1,
            .end = s.window.hi + 1,
        } }, false);
    }
    ui.tooltip("Zoom in around the playhead, or the middle if it is out of view.");
    c.igSameLine(0, -1);
    if (!isFitted(app)) {
        if (c.igButton("Fit scales##scale", ui.v2(fit_w, 0))) dispatch_mod.ui(app, .{ .fit_scales = .{} });
        ui.tooltip("Fit every plot's scale to what is in view now. They stay so until you reset them.");
    } else {
        if (c.igButton("Reset scales##scale", ui.v2(fit_w, 0))) dispatch_mod.ui(app, .{ .reset_scales = .{} });
        ui.tooltip("Back to the scales of the whole trajectory.");
    }
}
