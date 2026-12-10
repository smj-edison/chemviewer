//! Finding a trajectory's data again: what is attached, how it is lined up, the lanes,
//! the axis and the view window are remembered when the trajectory is closed, and
//! brought back when it is opened again or reloaded (`cv.recall` keeps them).
const std = @import("std");
const Io = std.Io;
const cv = @import("chemviewer");
const App = @import("App.zig");
const data_mod = @import("data.zig");
const computed_mod = @import("computed.zig");
const py_abi = @import("../python/abi.zig");
const recall = cv.recall;
const Attached = cv.attached.Attached;

/// Remember the open trajectory, if it is a file and there is somewhere to keep it.
pub fn save(app: *App) void {
    const k = &(app.keeper orelse return);
    var arena: std.heap.ArenaAllocator = .init(app.gpa);
    defer arena.deinit();
    const entry = (capture(app, arena.allocator()) catch |e| {
        return app.fail("Could not remember the data of this file: {t}", .{e});
    }) orelse return;
    k.remember(entry) catch |e| {
        app.fail("Could not remember the data of {s}: {t}. Tried again later.", .{ std.fs.path.basename(entry.path), e });
    };
}

/// Write what couldn't be written before, at the end.
pub fn flush(app: *App) void {
    const k = &(app.keeper orelse return);
    // Nothing is shown any more: the log says it.
    k.flush() catch |e| std.log.err("could not remember the data of trajectories in {s}: {t}", .{ k.path, e });
}

/// What there is to remember of the open trajectory, in `arena`. Null if it isn't a
/// file.
pub fn capture(app: *App, arena: std.mem.Allocator) !?recall.Entry {
    const d = &(app.doc orelse return null);
    const path = d.remembered_as orelse return null;
    const s = &app.data;
    const n = d.frameCount();

    // Sources, with the missing ones where they were.
    var sources: std.ArrayList(recall.Source) = .empty;
    var which: std.ArrayList(?*Attached) = .empty;
    for (s.sources.items) |a| {
        try sources.append(arena, try sourceOf(a, arena));
        try which.append(arena, a);
    }
    for (s.missing.items) |m| {
        const at = @min(m.place, sources.items.len);
        try sources.insert(arena, at, m.source);
        try which.insert(arena, at, null);
    }
    const indexOf = struct {
        fn f(list: []const ?*Attached, a: *Attached) usize {
            for (list, 0..) |x, i| if (x == a) return i;
            unreachable;
        }
    }.f;

    var lanes: std.ArrayList(recall.Lane) = .empty;
    for (s.lanes.items) |l| try lanes.append(arena, .{
        .source = indexOf(which.items, l.source),
        .column = l.source.table.columns[l.column].name,
        .points = l.points,
        .plot = plotOf(l.slot, l.fitted),
    });
    var computed: std.ArrayList(recall.ComputedVariable) = .empty;
    for (app.computed.vars.items) |v| {
        const expr = switch (v.origin) {
            .expr => |expr| expr,
            .callable => continue,
        };
        try computed.append(arena, .{
            .name = v.name,
            .expr = expr,
            .unit = v.unit,
            .has_lane = v.has_lane,
            .points = v.points,
            .zero_indexed = v.zero_indexed,
            .plot = plotOf(v.slot, v.fitted),
        });
    }
    var axis: recall.Axis = .frames;
    if (s.axis) |x| axis = switch (x) {
        .path => .path,
        .computed => |id| blk: {
            const v = app.computed.findById(id) orelse break :blk .frames;
            break :blk switch (v.origin) {
                .expr => .{ .computed = v.name },
                .callable => .frames,
            };
        },
        .variable => |v| .{ .column = .{ .source = indexOf(which.items, v.source), .name = v.source.table.columns[v.column].name } },
    };
    // The missing ones' lanes and axis.
    var m_index: usize = 0;
    for (which.items, 0..) |x, i| {
        if (x != null) continue;
        const m = s.missing.items[m_index];
        m_index += 1;
        for (m.lanes, m.lane_places) |l, place| {
            var lane = l;
            lane.source = i;
            try lanes.insert(arena, @min(place, lanes.items.len), lane);
        }
        if (m.axis) |name| if (axis == .frames) {
            axis = .{ .column = .{ .source = i, .name = name } };
        };
    }

    const e: recall.Entry = .{
        .path = path,
        .stamp = d.stamp,
        .offered = s.offered_beside,
        .window = windowInFrames(app, n),
        .axis = axis,
        .show_energy = s.show_energy,
        .energy = plotOf(s.energy_slot, app.timeline.fitted),
        .panel = app.timeline.panel.height,
        .sources = sources.items,
        .lanes = lanes.items,
        .computed = computed.items,
    };
    // Its names are the document's and the sources', which may close before it is used.
    return try e.dupe(arena);
}

fn sourceOf(a: *Attached, arena: std.mem.Allocator) !recall.Source {
    a.lock();
    defer a.unlock();
    return .{
        .path = try arena.dupe(u8, a.path),
        .stamp = .{ .size = a.size, .mtime = a.mtime },
        .alignment = a.alignment,
        .preferred = a.preferred,
        .unit = if (a.unit.origin != .user) null else if (a.unit.unit) |u| .{ .known = u } else .unknown,
    };
}

fn plotOf(slot: cv.layout.Slot, fitted: ?cv.scale.Scale) recall.Plot {
    return .{ .height = slot.height, .collapsed = slot.collapsed, .fitted = if (fitted) |f| .{ f.lo, f.hi } else null };
}

/// The view window, in frames; null if everything is in view.
fn windowInFrames(app: *App, n: usize) ?[2]f64 {
    const t = &app.timeline;
    // Not drawn yet: as it was asked for.
    if (t.document != app.documents_opened) return t.initial;
    const w = t.window;
    if (w.isAll(n)) return null;
    const r: [2]f64 = if (t.coord) |*x| .{ x.positionAt(w.lo), x.positionAt(w.hi) } else .{ w.lo, w.hi };
    return if (r[0] < r[1]) r else null;
}

pub const How = enum {
    /// Opened again: files changed since are marked, and their positions unconfirmed.
    reopen,
    /// Read again now: what was confirmed stays so.
    reload,
};

/// After a trajectory is opened: what was remembered of it, and files beside it that
/// haven't been offered yet.
pub fn opened(app: *App) void {
    openedWith(app, null);
}

/// Like `opened`, with an explicit override for scanning companion data files
/// beside the trajectory: `true` always scans and opens the Data panel if any
/// unattached data files are detected, `false` skips scanning, and `null`
/// scans on every interactive open (when recall/keeper is active), deferring to
/// the current files on disk rather than suppressing future scans.
pub fn openedWith(app: *App, offer_data: ?bool) void {
    const d = app.doc orelse return;
    const path = d.remembered_as orelse d.path;
    if (app.keeper) |*k| {
        if (d.remembered_as) |rem| {
            var arena: std.heap.ArenaAllocator = .init(app.gpa);
            defer arena.deinit();
            const entry = k.recall(arena.allocator(), rem) catch null;
            if (entry) |e| restore(app, e, .reopen);
        }
    }
    if (offer_data) |explicit| {
        if (explicit) data_mod.lookBeside(app, path);
    } else if (app.keeper != null) {
        // Always rescan beside the trajectory so `+ Data` stays current with disk,
        // but only auto-open the Data panel the first time (not after it was already handled).
        if (app.data.offered_beside) {
            data_mod.rescanBeside(app);
        } else {
            data_mod.lookBeside(app, path);
        }
    }
}

const SavedCallable = struct {
    place: usize,
    name: []const u8,
    unit: ?[]const u8,
    zero_indexed: bool,
    has_lane: bool,
    points: bool,
    plot: recall.Plot,
    is_axis: bool,
    fn_obj: ?*py_abi.PyObject,
    abi: *const py_abi.Abi,
};

/// Read the trajectory and its data again, keeping what was made of them.
pub fn reload(app: *App) !void {
    const d = &(app.doc orelse return error.NoDocument);
    const path_now = d.remembered_as orelse {
        app.refuse("Only a file can be reloaded", .{});
        return error.NoFileOnDisk;
    };
    var arena: std.heap.ArenaAllocator = .init(app.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const path = a.dupe(u8, path_now) catch |e| {
        app.fail("Could not reload: {t}", .{e});
        return e;
    };
    const entry = (capture(app, a) catch |e| {
        app.fail("Could not reload: {t}", .{e});
        return e;
    }).?;
    const frame = d.current;

    // Session-only Python callables aren't written to `remembered`, but stay alive across F5 reload.
    var callables: std.ArrayList(SavedCallable) = .empty;
    defer {
        for (callables.items) |*sc| {
            if (sc.fn_obj) |obj| {
                const gs = sc.abi.PyGILState_Ensure();
                defer sc.abi.PyGILState_Release(gs);
                sc.abi.decRef(obj);
                sc.fn_obj = null;
            }
        }
    }
    const active_computed_axis: ?u64 = if (app.data.axis) |ax| (if (ax == .computed) ax.computed else null) else null;
    for (app.computed.vars.items, 0..) |v, place| {
        const cb = switch (v.origin) {
            .callable => |cb| cb,
            .expr => continue,
        };
        const name_copy = a.dupe(u8, v.name) catch |e| {
            app.fail("Could not reload: {t}", .{e});
            return e;
        };
        const unit_copy: ?[]const u8 = if (v.unit) |u| a.dupe(u8, u) catch |e| {
            app.fail("Could not reload: {t}", .{e});
            return e;
        } else null;
        {
            const gs = cb.abi.PyGILState_Ensure();
            defer cb.abi.PyGILState_Release(gs);
            cb.abi.incRef(cb.fn_obj);
        }
        callables.append(a, .{
            .place = place,
            .name = name_copy,
            .unit = unit_copy,
            .zero_indexed = v.zero_indexed,
            .has_lane = v.has_lane,
            .points = v.points,
            .plot = plotOf(v.slot, v.fitted),
            .is_axis = active_computed_axis != null and active_computed_axis.? == v.id,
            .fn_obj = cb.fn_obj,
            .abi = cb.abi,
        }) catch |e| {
            const gs = cb.abi.PyGILState_Ensure();
            defer cb.abi.PyGILState_Release(gs);
            cb.abi.decRef(cb.fn_obj);
            app.fail("Could not reload: {t}", .{e});
            return e;
        };
    }

    // It says why not.
    try app.openFileAs(path);
    restore(app, entry, .reload);
    for (callables.items) |*sc| {
        const obj = sc.fn_obj orelse continue;
        const v = computed_mod.restoreCommon(
            app,
            sc.name,
            .{ .callable = .{ .fn_obj = obj, .abi = sc.abi } },
            sc.unit,
            sc.zero_indexed,
            sc.has_lane,
            sc.points,
            sc.plot,
            sc.place,
        ) catch |e| {
            app.fail("Could not bring back {s}: {t}", .{ sc.name, e });
            continue;
        };
        sc.fn_obj = null;
        if (sc.is_axis) app.data.axis = .{ .computed = v.id };
    }
    if (callables.items.len > 0) computed_mod.startPending(app);
    if (app.keeper != null) {
        if (app.data.offered_beside) data_mod.rescanBeside(app) else data_mod.lookBeside(app, path);
    }
    app.setFrame(@min(frame, app.doc.?.frameCount() - 1));
}

/// Make the data what `e` says. Says what couldn't be brought back.
pub fn restore(app: *App, e: recall.Entry, how: How) void {
    const s = &app.data;
    var gone: Gone = .{};
    var placed = std.ArrayList(?*Attached).initCapacity(app.gpa, e.sources.len) catch |err| return app.fail("Could not bring back the data: {t}", .{err});
    defer placed.deinit(app.gpa);
    var changed: usize = 0;
    // Its frames may not be where they were: nothing is surely in its place.
    const all_changed = how == .reopen and !std.meta.eql(e.stamp, app.doc.?.stamp);
    for (e.sources, 0..) |src_as_was, i| {
        var src = src_as_was;
        if (all_changed) src.stamp = .{ .size = std.math.maxInt(u64), .mtime = 0 };
        const a = data_mod.add(app, src.path, null) catch |err| blk: {
            if (err != error.FileNotFound) gone.add("{s} ({t})", .{ std.fs.path.basename(src.path), err });
            keepMissing(app, e, i) catch |oom| app.fail("Could not keep {s}: {t}", .{ std.fs.path.basename(src.path), oom });
            break :blk null;
        };
        if (a) |x| changed += @intFromBool(apply(x, src, how));
        placed.appendAssumeCapacity(a);
    }
    s.lanes.clearRetainingCapacity();
    for (e.lanes) |l| {
        const a = placed.items[l.source] orelse continue;
        addLane(app, a, l, null) catch |err| switch (err) {
            error.NoColumn => gone.add("{s} of {s}", .{ l.column, std.fs.path.basename(a.path) }),
            else => app.fail("Could not bring back {s}: {t}", .{ l.column, err }),
        };
    }
    app.computed.clear(app.io, app.gpa);
    for (e.computed) |c| {
        _ = computed_mod.restoreExpr(app, c) catch |err| {
            app.fail("Could not bring back {s}: {t}", .{ c.name, err });
        };
    }
    s.axis = switch (e.axis) {
        .frames => null,
        .path => if (app.doc.?.reaction_path != null) .path else null,
        .column => |x| if (placed.items[x.source]) |a| axisOf(a, x.name) orelse blk: {
            gone.add("{s} as the axis", .{x.name});
            break :blk null;
        } else null,
        .computed => |name| if (app.computed.findByName(name)) |v|
            .{ .computed = v.id }
        else blk: {
            gone.add("{s} as the axis", .{name});
            break :blk null;
        },
    };
    s.show_energy = e.show_energy;
    if (e.energy) |p| {
        s.energy_slot = slotOf(p);
        app.timeline.initial_fitted = scaleOf(p);
    }
    if (e.panel) |h| app.timeline.panel.height = h;
    if (app.timeline.initial == null) app.timeline.initial = e.window;
    s.offered_beside = s.offered_beside or e.offered;
    // Where they are to be dealt with.
    if (s.missing.items.len > 0 or changed > 0) s.show_panel = true;
    tell(app, e, how, &gone, changed);
    computed_mod.startPending(app);
}

/// What couldn't be brought back, in words.
const Gone = struct {
    buf: [256]u8 = undefined,
    len: usize = 0,
    count: usize = 0,

    fn add(g: *Gone, comptime fmt: []const u8, args: anytype) void {
        g.count += 1;
        var w: Io.Writer = .fixed(g.buf[g.len..]);
        w.print("{s}" ++ fmt, .{if (g.len > 0) ", " else ""} ++ args) catch return;
        g.len += w.end;
    }

    fn text(g: *const Gone) []const u8 {
        return g.buf[0..g.len];
    }
};

fn tell(app: *App, e: recall.Entry, how: How, gone: *const Gone, changed: usize) void {
    const name = std.fs.path.basename(e.path);
    const missing = app.data.missing.items.len;
    if (gone.count > 0) {
        app.refuse("{s} {s}, but not: {s}", .{ if (how == .reload) "Reloaded" else "Brought back the data of", name, gone.text() });
    } else if (missing > 0) {
        app.refuse("{d} data file{s} of {s} not found: Locate {s} in the Data panel", .{ missing, if (missing == 1) "" else "s", name, if (missing == 1) "it" else "them" });
    } else if (changed > 0) {
        app.refuse("{d} data file{s} of {s} changed since: check {s} position in the Data panel", .{ changed, if (changed == 1) "" else "s", name, if (changed == 1) "its" else "their" });
    } else if (how == .reload) {
        app.inform("Reloaded {s}", .{name});
    } else if (e.sources.len > 0 or e.computed.len > 0) {
        app.inform("Brought back the data of {s}", .{name});
    }
}

/// Lined up as before. True if it changed since, which a reload expects.
fn apply(a: *Attached, src: recall.Source, how: How) bool {
    a.lock();
    defer a.unlock();
    const changed = how == .reopen and (src.stamp.size != a.size or src.stamp.mtime != a.mtime);
    a.changed = changed;
    a.preferred = src.preferred;
    if (src.alignment) |al| {
        var x = al;
        if (changed) x.confirmed = false;
        a.alignment = x;
    }
    if (src.unit) |u| a.unit = .{ .unit = if (u == .known) u.known else null, .origin = .user };
    return changed;
}

fn axisOf(a: *Attached, name: []const u8) ?data_mod.AxisChoice {
    const k = columnOf(a, name) orelse return null;
    return .{ .variable = .{ .source = a, .column = k } };
}

/// Names never change, so it needn't be locked for them.
fn columnOf(a: *Attached, name: []const u8) ?usize {
    for (a.table.columns, 0..) |col, k| if (std.mem.eql(u8, col.name, name)) return k;
    return null;
}

/// At `place` among the lanes (null = last).
fn addLane(app: *App, a: *Attached, l: recall.Lane, place: ?usize) !void {
    const lanes = &app.data.lanes;
    const k = columnOf(a, l.column) orelse return error.NoColumn;
    if (app.data.laneOf(a, k) != null) return;
    try lanes.insert(app.gpa, @min(place orelse lanes.items.len, lanes.items.len), .{
        .source = a,
        .column = k,
        .points = l.points,
        .fitted = scaleOf(l.plot),
        .slot = slotOf(l.plot),
    });
}

fn slotOf(p: recall.Plot) cv.layout.Slot {
    var slot: cv.layout.Slot = .{};
    slot.resize(p.height);
    slot.collapsed = p.collapsed;
    return slot;
}

fn scaleOf(p: recall.Plot) ?cv.scale.Scale {
    const f = p.fitted orelse return null;
    return .{ .lo = f[0], .hi = f[1] };
}

/// Source `i` of `e` isn't there: it keeps its place, with its lanes and axis.
fn keepMissing(app: *App, e: recall.Entry, i: usize) !void {
    var arena: std.heap.ArenaAllocator = .init(app.gpa);
    errdefer arena.deinit();
    const a = arena.allocator();
    var lanes: std.ArrayList(recall.Lane) = .empty;
    var places: std.ArrayList(usize) = .empty;
    for (e.lanes, 0..) |l, place| if (l.source == i) {
        var lane = l;
        lane.column = try a.dupe(u8, l.column);
        try lanes.append(a, lane);
        try places.append(a, place);
    };
    var src = e.sources[i];
    src.path = try a.dupe(u8, src.path);
    const axis: ?[]const u8 = switch (e.axis) {
        .column => |x| if (x.source == i) try a.dupe(u8, x.name) else null,
        else => null,
    };
    try app.data.missing.append(app.gpa, .{
        .arena = arena,
        .source = src,
        .place = i,
        .lanes = lanes.items,
        .lane_places = places.items,
        .axis = axis,
    });
}

/// The missing file `i` is at `path`: attach it as it was.
pub fn locate(app: *App, i: usize, path: []const u8) void {
    const s = &app.data;
    if (i >= s.missing.items.len) return;
    const m = &s.missing.items[i];
    const name = std.fs.path.basename(path);
    // Among the attached ones, where it was among all of them.
    const a = data_mod.add(app, path, m.place -| i) catch |e| return data_mod.tellNotAttached(app, name, e);
    // Room for its lanes first: all of it comes back, or none.
    s.lanes.ensureUnusedCapacity(app.gpa, m.lanes.len) catch |e| {
        for (s.sources.items, 0..) |x, k| if (x == a) s.detach(k);
        return app.fail("Could not attach {s}: {t}", .{ name, e });
    };
    // Another file may be in its place: it is checked as one that changed.
    const changed = apply(a, m.source, .reopen);
    var gone: Gone = .{};
    for (m.lanes, m.lane_places) |l, place| addLane(app, a, l, place) catch |err| switch (err) {
        error.NoColumn => gone.add("{s}", .{l.column}),
        // There is room for it.
        error.OutOfMemory => unreachable,
    };
    if (m.axis) |axis| if (s.axis == null) {
        s.axis = axisOf(a, axis);
        if (s.axis == null) gone.add("{s} as the axis", .{axis});
    };
    s.forget(i);
    if (gone.count > 0) {
        app.refuse("Attached {s}, but it has no {s}", .{ name, gone.text() });
    } else if (changed) {
        app.refuse("Attached {s}: it isn't the file that was remembered, so check its position", .{name});
    } else app.inform("Attached {s} as before", .{name});
}
