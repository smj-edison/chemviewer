//! Data files attached to the open trajectory: attaching them, the panel with their
//! columns, and which columns have a lane on the timeline (lanes.zig draws them).
const std = @import("std");
const Io = std.Io;
const c = @import("c");
const cv = @import("chemviewer");
const ui = @import("ui.zig");
const App = @import("App.zig");
const recall_mod = @import("recall.zig");
const dispatch_mod = @import("dispatch.zig");
const computed_mod = @import("computed.zig");
const Attached = cv.attached.Attached;
const Scale = cv.scale.Scale;

pub const Lane = struct {
    source: *Attached,
    column: usize,
    /// Dots instead of steps.
    points: bool,
    /// Scale the user fitted (null = that of the whole variable).
    fitted: ?Scale = null,
    slot: cv.layout.Slot = .{},
};

pub const Column = struct {
    source: *Attached,
    column: usize,
};

pub const AxisChoice = union(enum) {
    /// The reaction coordinate of the document's path.
    path,
    variable: Column,
    /// A monotonic computed variable, identified by `ComputedVariable.id`.
    computed: u64,
};

/// A remembered file that isn't where it was. It keeps its place until it is found
/// or forgotten.
pub const Missing = struct {
    arena: std.heap.ArenaAllocator,
    source: cv.recall.Source,
    /// Where it was among the sources.
    place: usize,
    /// Its lanes (`source` unused), and where each was among the lanes.
    lanes: []cv.recall.Lane,
    lane_places: []usize,
    /// Its column that was the axis.
    axis: ?[]const u8 = null,

    pub fn deinit(m: *Missing) void {
        m.arena.deinit();
    }
};

pub const State = struct {
    sources: std.ArrayList(*Attached) = .empty,
    missing: std.ArrayList(Missing) = .empty,
    /// Files beside it were offered, now or before.
    offered_beside: bool = false,
    /// What is offered was found beside the trajectory, not in a folder the user chose.
    found_beside: bool = false,
    /// The missing file a dialog is locating.
    dialog_locate: ?usize = null,
    /// From the top, under the energy.
    lanes: std.ArrayList(Lane) = .empty,
    show_energy: bool = true,
    energy_slot: cv.layout.Slot = .{},
    /// What is the axis, or is to be once it is read (null = frames).
    axis: ?AxisChoice = null,
    show_panel: bool = false,
    /// Deferred `recall_mod.save(app)` flag set while holding a source lock (e.g. Confirm).
    recall_dirty: bool = false,
    /// Recognised files of a folder, to choose from. Owned paths.
    offered: std.ArrayList([]u8) = .empty,

    /// Paths from a file dialog, each ended by a 0.
    dialog_paths: [64 * 1024]u8 = undefined,
    dialog_len: usize = 0,
    /// Chosen files there was no room for.
    dialog_left_out: usize = 0,
    /// What it was opened for (`App.documents_opened`).
    dialog_document: u64 = 0,
    dialog_ready: std.atomic.Value(bool) = .init(false),
    dialog_open: std.atomic.Value(bool) = .init(false),

    /// Back to nothing attached. The panel stays as it is.
    pub fn clear(s: *State, gpa: std.mem.Allocator) void {
        for (s.sources.items) |a| a.deinit();
        s.sources.clearRetainingCapacity();
        for (s.missing.items) |*m| m.deinit();
        s.missing.clearRetainingCapacity();
        s.lanes.clearRetainingCapacity();
        s.axis = null;
        s.clearOffered(gpa);
        s.offered_beside = false;
        s.dialog_locate = null;
        s.show_energy = true;
        s.energy_slot = .{};
        s.recall_dirty = false;
    }

    pub fn deinit(s: *State, gpa: std.mem.Allocator) void {
        s.clear(gpa);
        s.sources.deinit(gpa);
        s.missing.deinit(gpa);
        s.lanes.deinit(gpa);
        s.offered.deinit(gpa);
    }

    fn clearOffered(s: *State, gpa: std.mem.Allocator) void {
        for (s.offered.items) |p| gpa.free(p);
        s.offered.clearRetainingCapacity();
        s.found_beside = false;
    }

    pub fn forget(s: *State, i: usize) void {
        var m = s.missing.orderedRemove(i);
        m.deinit();
        if (s.dialog_locate) |k| {
            if (k == i) s.dialog_locate = null else if (k > i) s.dialog_locate = k - 1;
        }
    }

    /// Don't offer this file any more.
    fn withdraw(s: *State, app: *App, path: []const u8) void {
        var i = s.offered.items.len;
        while (i > 0) {
            i -= 1;
            const offer = s.offered.items[i];
            // `path` may be the offer itself.
            if (offer.ptr == path.ptr or !sameFile(app, offer, path)) continue;
            app.gpa.free(s.offered.orderedRemove(i));
        }
    }

    pub fn reading(s: *State) bool {
        for (s.sources.items) |a| {
            a.lock();
            defer a.unlock();
            if (a.state == .reading) return true;
        }
        return false;
    }

    /// Of the plots that are shown, from the top; the energy's is first.
    pub fn slot(s: *State, i: usize) ?*cv.layout.Slot {
        if (s.show_energy and i == 0) return &s.energy_slot;
        const k = i - @intFromBool(s.show_energy);
        return if (k < s.lanes.items.len) &s.lanes.items[k].slot else null;
    }

    pub fn laneOf(s: *const State, source: *const Attached, column: usize) ?usize {
        for (s.lanes.items, 0..) |l, i| if (l.source == source and l.column == column) return i;
        return null;
    }

    /// Give a column a lane, or take it away.
    pub fn toggleLane(s: *State, gpa: std.mem.Allocator, source: *Attached, column: usize) !void {
        if (s.laneOf(source, column)) |i| {
            _ = s.lanes.orderedRemove(i);
        } else {
            const points = source.table.isHills();
            try s.lanes.append(gpa, .{ .source = source, .column = column, .points = points });
        }
    }

    pub const ColumnError = error{ SourceNotFound, ColumnNotFound, OutOfMemory };

    /// Resolve an attached source strictly by document-relative or absolute path
    /// (canonicalizing relative paths against `dirname(doc_path)`). No CWD fallback,
    /// no fuzzy basename matching.
    pub fn findSourceIndex(s: *const State, io: Io, gpa: std.mem.Allocator, doc_path: ?[]const u8, path: []const u8) ?usize {
        const resolved = cv.source_path.resolveForLookup(io, gpa, doc_path, path) catch return null;
        defer gpa.free(resolved);
        for (s.sources.items, 0..) |a, i| {
            if (std.mem.eql(u8, a.path, resolved)) return i;
        }
        return null;
    }

    pub fn findSource(s: *const State, io: Io, gpa: std.mem.Allocator, doc_path: ?[]const u8, path: []const u8) ?*Attached {
        const i = s.findSourceIndex(io, gpa, doc_path, path) orelse return null;
        return s.sources.items[i];
    }

    /// Detach an attached source strictly by document-relative or absolute path.
    pub fn detachByPath(s: *State, io: Io, gpa: std.mem.Allocator, doc_path: ?[]const u8, source_path: []const u8) error{SourceNotFound}!void {
        const i = s.findSourceIndex(io, gpa, doc_path, source_path) orelse return error.SourceNotFound;
        s.detach(i);
    }

    /// Add a lane for `variable` in a specific attached `source` (identified by path).
    pub fn addLaneFrom(s: *State, io: Io, gpa: std.mem.Allocator, doc_path: ?[]const u8, source_path: []const u8, variable: []const u8) ColumnError!void {
        const a = s.findSource(io, gpa, doc_path, source_path) orelse return error.SourceNotFound;
        const col_idx: usize = blk: {
            a.lock();
            defer a.unlock();
            for (a.table.columns, 0..) |*col, k| {
                if (std.mem.eql(u8, col.name, variable)) break :blk k;
            }
            return error.ColumnNotFound;
        };
        if (s.laneOf(a, col_idx) == null) try s.toggleLane(gpa, a, col_idx);
    }

    /// Remove the lane for `variable` in a specific attached `source`.
    pub fn removeLaneFrom(s: *State, io: Io, gpa: std.mem.Allocator, doc_path: ?[]const u8, source_path: []const u8, variable: []const u8) error{ SourceNotFound, ColumnNotFound, LaneNotFound }!void {
        const a = s.findSource(io, gpa, doc_path, source_path) orelse return error.SourceNotFound;
        const col_idx: usize = blk: {
            a.lock();
            defer a.unlock();
            for (a.table.columns, 0..) |*col, k| {
                if (std.mem.eql(u8, col.name, variable)) break :blk k;
            }
            return error.ColumnNotFound;
        };
        const lane_idx = s.laneOf(a, col_idx) orelse return error.LaneNotFound;
        _ = s.lanes.orderedRemove(lane_idx);
    }

    /// Toggle dot rendering (`points`) on an existing lane for `(source_path, variable)`.
    pub fn setLaneDots(s: *State, io: Io, gpa: std.mem.Allocator, doc_path: ?[]const u8, source_path: []const u8, variable: []const u8, on: bool) error{ SourceNotFound, ColumnNotFound, LaneNotFound }!void {
        const a = s.findSource(io, gpa, doc_path, source_path) orelse return error.SourceNotFound;
        const col_idx: usize = blk: {
            a.lock();
            defer a.unlock();
            for (a.table.columns, 0..) |*col, k| {
                if (std.mem.eql(u8, col.name, variable)) break :blk k;
            }
            return error.ColumnNotFound;
        };
        const lane_idx = s.laneOf(a, col_idx) orelse return error.LaneNotFound;
        s.lanes.items[lane_idx].points = on;
    }

    /// Choose `variable` in a specific attached `source` (identified by path) as the axis.
    pub fn chooseAxisFrom(s: *State, io: Io, gpa: std.mem.Allocator, doc_path: ?[]const u8, source_path: []const u8, variable: []const u8) error{ SourceNotFound, ColumnNotFound }!void {
        const a = s.findSource(io, gpa, doc_path, source_path) orelse return error.SourceNotFound;
        const col_idx: usize = blk: {
            a.lock();
            defer a.unlock();
            for (a.table.columns, 0..) |*col, k| {
                if (std.mem.eql(u8, col.name, variable)) break :blk k;
            }
            return error.ColumnNotFound;
        };
        s.axis = .{ .variable = .{ .source = a, .column = col_idx } };
    }

    /// A lane for the first column of that name. False if there is none.
    pub fn addLane(s: *State, gpa: std.mem.Allocator, name: []const u8) !bool {
        for (s.sources.items) |a| for (a.table.columns, 0..) |*col, k| {
            if (!std.mem.eql(u8, col.name, name)) continue;
            if (s.laneOf(a, k) == null) try s.toggleLane(gpa, a, k);
            return true;
        };
        return false;
    }

    /// The first column of that name as the axis. False if there is none.
    pub fn chooseAxis(s: *State, name: []const u8) bool {
        for (s.sources.items) |a| for (a.table.columns, 0..) |*col, k| {
            if (!std.mem.eql(u8, col.name, name)) continue;
            s.axis = .{ .variable = .{ .source = a, .column = k } };
            return true;
        };
        return false;
    }

    pub fn detach(s: *State, i: usize) void {
        const a = s.sources.orderedRemove(i);
        if (s.axis) |x| if (x == .variable and x.variable.source == a) {
            s.axis = null;
        };
        var k = s.lanes.items.len;
        while (k > 0) {
            k -= 1;
            if (s.lanes.items[k].source == a) _ = s.lanes.orderedRemove(k);
        }
        a.deinit();
    }
};

/// Frames that what is plotted reaches past the trajectory's ends.
pub fn reach(app: *App) [2]f64 {
    var r: [2]f64 = .{ 0, 0 };
    for (app.data.lanes.items) |lane| {
        for (&r, lane.source.reach(app.doc.?.frameCount())) |*x, past| x.* = @max(x.*, past);
    }
    return r;
}

/// Canonical path of the open document on disk, or null for unsaved/pasted structures.
pub fn docPath(app: *const App) ?[]const u8 {
    const d = app.doc orelse return null;
    return d.remembered_as;
}

/// Format a canonical source path for Console echoing: clean relative path if inside
/// the open document's directory, else the canonical path unchanged.
pub fn echoPath(app: *const App, source_path: []const u8) []const u8 {
    return cv.source_path.formatForDoc(docPath(app), source_path);
}

// ------------------------------------------------------------ attaching

pub fn attach(app: *App, path: []const u8) void {
    const name = std.fs.path.basename(path);
    if (app.doc == null) return app.refuse("Open a trajectory first, then its data", .{});
    const a = add(app, path, null) catch |e| return tellNotAttached(app, name, e);
    app.data.show_panel = true;
    app.inform("Attached {s}", .{name});
    dispatch_mod.echo(app, .{ .attach_data = .{ .path = echoPath(app, a.path) } }, false);
}

/// Why `add` didn't attach the file called `name`.
pub fn tellNotAttached(app: *App, name: []const u8, e: anyerror) void {
    switch (e) {
        error.Attached => app.refuse("{s} is attached already", .{name}),
        error.NotATable => app.refuse("{s} has no named variables", .{name}),
        error.NotAFile => app.refuse("{s} isn't a file", .{name}),
        else => app.fail("Could not attach {s}: {t}", .{ name, e }),
    }
}

/// Attaches a file at `place` among the sources (null = last), by its absolute path.
/// It isn't offered any more.
pub fn add(app: *App, path: []const u8, place: ?usize) !*Attached {
    const s = &app.data;
    for (s.sources.items) |a| if (sameFile(app, a.path, path)) {
        s.withdraw(app, path);
        return error.Attached;
    };
    // Remembered by where it is, however it was named.
    const full: ?[:0]u8 = Io.Dir.cwd().realPathFileAlloc(app.io, path, app.gpa) catch null;
    defer if (full) |f| app.gpa.free(f);
    const a = try Attached.start(app.io, app.gpa, full orelse path);
    errdefer a.deinit();
    try s.sources.insert(app.gpa, @min(place orelse s.sources.items.len, s.sources.items.len), a);
    s.withdraw(app, path);
    return a;
}

/// However the paths are written.
fn sameFile(app: *App, a: []const u8, b: []const u8) bool {
    if (std.mem.eql(u8, a, b)) return true;
    const sa = Io.Dir.cwd().statFile(app.io, a, .{}) catch return false;
    const sb = Io.Dir.cwd().statFile(app.io, b, .{}) catch return false;
    return sa.inode == sb.inode and sa.size == sb.size and std.mem.eql(u8, std.fs.path.basename(a), std.fs.path.basename(b));
}

/// A file or folder was dropped on the window.
pub fn drop(app: *App, path: []const u8) void {
    if (offerFolder(app, path)) return;
    const data = isData(app, path) catch |e| return app.fail("Could not open {s}: {t}", .{ std.fs.path.basename(path), e });
    if (data) attach(app, path) else app.leaveToOpen(path);
}

/// Whether the file is data rather than a structure.
fn isData(app: *App, path: []const u8) error{OutOfMemory}!bool {
    const buf = try app.gpa.alloc(u8, 16 * 1024);
    defer app.gpa.free(buf);
    const head = headOf(app, path, buf) orelse return false;
    return switch (try cv.attached.likeness(app.gpa, head)) {
        .sure => true,
        .maybe => cv.source.detect(path, head) == null,
        .no => false,
    };
}

fn headOf(app: *App, path: []const u8, buf: []u8) ?[]u8 {
    // Opening a pipe could wait for ever.
    const stat = Io.Dir.cwd().statFile(app.io, path, .{}) catch return null;
    if (stat.kind != .file) return null;
    const file = Io.Dir.cwd().openFile(app.io, path, .{}) catch return null;
    defer file.close(app.io);
    const got = file.readPositionalAll(app.io, buf, 0) catch return null;
    return buf[0..got];
}

/// Offer the data files in a folder. False if it isn't one.
fn offerFolder(app: *App, path: []const u8) bool {
    var dir = Io.Dir.cwd().openDir(app.io, path, .{ .iterate = true }) catch return false;
    defer dir.close(app.io);
    if (app.doc == null) {
        app.refuse("Open a trajectory first, then its data", .{});
        return true;
    }
    const s = &app.data;
    const name = std.fs.path.basename(path);
    var found: std.ArrayList([]u8) = .empty;
    const all = findData(app, dir, path, &found) catch |e| {
        // What was offered before still is.
        for (found.items) |p| app.gpa.free(p);
        found.deinit(app.gpa);
        app.fail("Could not look through {s}: {t}", .{ name, e });
        return true;
    };
    s.clearOffered(app.gpa);
    s.offered.deinit(app.gpa);
    s.offered = found;
    if (!all) {
        app.refuse("{s} has more than {d} files: only the first were looked at", .{ name, most_files });
    } else if (found.items.len == 0) app.refuse("No data files in {s}", .{name});
    if (found.items.len > 0) s.show_panel = true;
    return true;
}

/// Toggle the Data panel; when opening it manually, rescan beside the open
/// trajectory so current unattached companion files appear immediately.
pub fn togglePanel(app: *App) void {
    app.data.show_panel = !app.data.show_panel;
    if (app.data.show_panel) rescanBeside(app);
}

/// Rescan the open trajectory's folder for currently unattached companion data
/// files without changing `show_panel`.
pub fn rescanBeside(app: *App) void {
    const d = app.doc orelse return;
    const path = d.remembered_as orelse d.path;
    lookBesideInner(app, path, false);
}

/// Offer the data files in the trajectory's folder that aren't attached, in the Data
/// panel, which opens for them.
pub fn lookBeside(app: *App, trajectory: []const u8) void {
    lookBesideInner(app, trajectory, true);
}

fn lookBesideInner(app: *App, trajectory: []const u8, open_if_found: bool) void {
    const s = &app.data;
    const folder = std.fs.path.dirname(trajectory) orelse ".";
    var dir = Io.Dir.cwd().openDir(app.io, folder, .{ .iterate = true }) catch return;
    defer dir.close(app.io);
    var found: std.ArrayList([]u8) = .empty;
    _ = findData(app, dir, folder, &found) catch {
        // Nothing is offered, then: it is only a suggestion.
        for (found.items) |p| app.gpa.free(p);
        found.deinit(app.gpa);
        return;
    };
    if (found.items.len == 0) {
        found.deinit(app.gpa);
        if (s.found_beside) s.clearOffered(app.gpa);
        return;
    }
    s.clearOffered(app.gpa);
    s.offered.deinit(app.gpa);
    s.offered = found;
    s.offered_beside = true;
    s.found_beside = true;
    if (open_if_found) s.show_panel = true;
}

/// Not a whole disk, if someone drops that.
const most_files = 5000;

/// Adds the data files in a folder that aren't attached. False if there were too
/// many files to look at all.
fn findData(app: *App, dir: Io.Dir, path: []const u8, found: *std.ArrayList([]u8)) !bool {
    const s = &app.data;
    var it = dir.iterate();
    var looked: usize = 0;
    const all = while (try it.next(app.io)) |entry| {
        if (entry.kind != .file and entry.kind != .sym_link and entry.kind != .unknown) continue;
        if (looked == most_files) break false;
        looked += 1;
        const full = try std.fs.path.join(app.gpa, &.{ path, entry.name });
        errdefer app.gpa.free(full);
        const attached = for (s.sources.items) |a| {
            if (sameFile(app, a.path, full)) break true;
        } else false;
        if (attached or !try isData(app, full)) {
            app.gpa.free(full);
            continue;
        }
        try found.append(app.gpa, full);
    } else true;
    std.mem.sort([]u8, found.items, {}, struct {
        fn lt(_: void, a: []u8, b: []u8) bool {
            return std.mem.lessThan(u8, a, b);
        }
    }.lt);
    return all;
}

pub fn fileDialog(app: *App) void {
    if (app.data.dialog_open.swap(true, .acq_rel)) return;
    app.data.dialog_document = app.documents_opened;
    app.data.dialog_locate = null;
    c.SDL_ShowOpenFileDialog(dialogCallback, app, app.window, null, 0, null, true);
}

pub fn folderDialog(app: *App) void {
    if (app.data.dialog_open.swap(true, .acq_rel)) return;
    app.data.dialog_document = app.documents_opened;
    app.data.dialog_locate = null;
    c.SDL_ShowOpenFolderDialog(dialogCallback, app, app.window, null, false);
}

/// Where a missing file is now.
fn locateDialog(app: *App, i: usize) void {
    if (app.data.dialog_open.swap(true, .acq_rel)) return;
    app.data.dialog_document = app.documents_opened;
    app.data.dialog_locate = i;
    c.SDL_ShowOpenFileDialog(dialogCallback, app, app.window, null, 0, null, false);
}

fn dialogCallback(userdata: ?*anyopaque, filelist: [*c]const [*c]const u8, filter: c_int) callconv(.c) void {
    _ = filter;
    const app: *App = @ptrCast(@alignCast(userdata));
    const s = &app.data;
    s.dialog_len = 0;
    s.dialog_left_out = 0;
    if (filelist != null) {
        var i: usize = 0;
        while (filelist[i] != null) : (i += 1) {
            const p = std.mem.span(filelist[i]);
            if (s.dialog_len + p.len + 1 > s.dialog_paths.len) {
                s.dialog_left_out += 1;
                continue;
            }
            @memcpy(s.dialog_paths[s.dialog_len..][0..p.len], p);
            s.dialog_paths[s.dialog_len + p.len] = 0;
            s.dialog_len += p.len + 1;
        }
    }
    if (s.dialog_len > 0) s.dialog_ready.store(true, .release) else s.dialog_open.store(false, .release);
}

/// What a dialog answered, and files that failed. Call once per UI frame.
pub fn update(app: *App) void {
    const s = &app.data;
    for (s.sources.items) |a| tellFailure(app, a);
    if (app.doc) |*d| cv.attached.resolve(s.sources.items, d.stream);
    if (s.recall_dirty) {
        s.recall_dirty = false;
        recall_mod.save(app);
    }
    if (!s.dialog_ready.load(.acquire)) return;
    // Another file may have been opened meanwhile.
    if (s.dialog_document == app.documents_opened) {
        var it = std.mem.tokenizeScalar(u8, s.dialog_paths[0..s.dialog_len], 0);
        if (s.dialog_locate) |i| {
            s.dialog_locate = null;
            if (it.next()) |path| recall_mod.locate(app, i, path);
        } else while (it.next()) |path| if (!offerFolder(app, path)) attach(app, path);
        if (s.dialog_left_out > 0) app.fail("Too many files at once: {d} not attached", .{s.dialog_left_out});
    }
    s.dialog_ready.store(false, .release);
    s.dialog_open.store(false, .release);
}

/// Once.
fn tellFailure(app: *App, a: *Attached) void {
    if (a.told) return;
    const err, const rows = blk: {
        a.lock();
        defer a.unlock();
        break :blk switch (a.state) {
            .failed => |e| .{ e, a.table.rows },
            else => return,
        };
    };
    a.told = true;
    app.fail("{s}: {s} ({d} sample{s} read)", .{ std.fs.path.basename(a.path), reason(err), rows, if (rows == 1) "" else "s" });
}

fn reason(err: anyerror) []const u8 {
    return switch (err) {
        error.NotATable => "no line of it has numbers for every variable",
        error.FieldsChanged => "its variables change halfway",
        else => @errorName(err),
    };
}

// ------------------------------------------------------------ panel

pub fn panel(app: *App, timeline_h: f32) void {
    const s = &app.data;
    const vp = c.igGetMainViewport();
    const fs = c.igGetFontSize();
    const cond = app.layoutCond();
    const h = fs * 24;
    const room = vp.*.Size.y - timeline_h - 4 * fs;
    const right = vp.*.Pos.x + vp.*.Size.x - fs * 28 - 8;
    // In the top-right corner, unless the Diff panel is there: then above the timeline.
    if (!app.show_diff) {
        c.igSetNextWindowPos(ui.v2(right, vp.*.Pos.y + c.igGetFrameHeight() + 8), cond, ui.v2(0, 0));
    } else c.igSetNextWindowPos(ui.v2(right, vp.*.Pos.y + vp.*.Size.y - timeline_h - 8), cond, ui.v2(0, 1));
    c.igSetNextWindowSize(ui.v2(fs * 28, @min(h, room)), cond);
    defer c.igEnd();
    if (!c.igBegin("Data", &s.show_panel, 0)) return;
    app.cover();
    if (app.doc == null) return ui.textDisabled("Open a trajectory first, then its data.", .{});
    if (c.igButton("Attach files...", ui.v2(0, 0))) fileDialog(app);
    c.igSameLine(0, -1);
    if (c.igButton("Look in a folder...", ui.v2(0, 0))) folderDialog(app);

    if (s.offered.items.len > 0) offers(app);
    c.igSeparator();
    var show_e = s.show_energy;
    if (c.igCheckbox("Energy (trajectory)", &show_e)) {
        dispatch_mod.ui(app, .{ .show_energy = .{ .on = show_e } });
    }
    computed_mod.dataPanelSection(app);

    var remove: ?usize = null;
    var forget: ?usize = null;
    // Missing files where they were, the rest at the end.
    var m: usize = 0;
    for (0..s.sources.items.len + s.missing.items.len) |place| {
        if (m < s.missing.items.len and (s.missing.items[m].place <= place or place - m >= s.sources.items.len)) {
            c.igPushID_Int(@intCast(-1 - @as(i32, @intCast(m))));
            defer c.igPopID();
            if (missingRow(app, m)) forget = m;
            m += 1;
            continue;
        }
        const i = place - m;
        c.igPushID_Int(@intCast(i));
        defer c.igPopID();
        if (sourceTree(app, s.sources.items[i])) remove = i;
    }
    if (remove) |i| {
        const src_path = app.gpa.dupe(u8, echoPath(app, s.sources.items[i].path)) catch null;
        if (src_path) |sp| {
            defer app.gpa.free(sp);
            dispatch_mod.ui(app, .{ .detach_data = .{ .source = sp } });
        } else {
            s.detach(i);
        }
    }
    if (forget) |i| s.forget(i);
}

/// True to forget it.
fn missingRow(app: *App, i: usize) bool {
    const m = &app.data.missing.items[i];
    var buf: [256]u8 = undefined;
    const label = ui.printZ(&buf, "{s} (missing)###missing", .{std.fs.path.basename(m.source.path)}) catch return false;
    const open = c.igTreeNodeEx_Str(label.ptr, c.ImGuiTreeNodeFlags_DefaultOpen | c.ImGuiTreeNodeFlags_Framed);
    if (!open) return false;
    defer c.igTreePop();
    ui.textWrapped("Not found at {s}. Its position and {d} plot{s} are kept until it is found.", .{ m.source.path, m.lanes.len, if (m.lanes.len == 1) "" else "s" });
    if (c.igSmallButton("Locate...")) locateDialog(app, i);
    c.igSameLine(0, -1);
    const forget = c.igSmallButton("Forget");
    ui.tooltip("Stop keeping its place, its position and its plots.");
    return forget;
}

fn offers(app: *App) void {
    const s = &app.data;
    c.igSeparator();
    ui.text("{s}", .{if (s.found_beside) "Found beside it:" else "Found:"});
    var chosen: ?usize = null;
    for (s.offered.items, 0..) |path, i| {
        c.igPushID_Int(@intCast(i));
        defer c.igPopID();
        if (c.igSmallButton("Attach")) chosen = i;
        c.igSameLine(0, -1);
        ui.text("{s}", .{std.fs.path.basename(path)});
    }
    if (c.igSmallButton("Attach all")) {
        // Taken out first: attaching withdraws offers.
        while (s.offered.items.len > 0) {
            const path = s.offered.orderedRemove(0);
            defer app.gpa.free(path);
            attach(app, path);
        }
        return;
    }
    c.igSameLine(0, -1);
    if (c.igSmallButton("Dismiss")) return s.clearOffered(app.gpa);
    if (chosen) |i| {
        const path = s.offered.orderedRemove(i);
        defer app.gpa.free(path);
        attach(app, path);
    }
}

/// True to remove it.
fn sourceTree(app: *App, a: *Attached) bool {
    a.lock();
    defer a.unlock();
    var buf: [256]u8 = undefined;
    const label = ui.printZ(&buf, "{s}###source", .{std.fs.path.basename(a.path)}) catch return false;
    const open = c.igTreeNodeEx_Str(label.ptr, c.ImGuiTreeNodeFlags_DefaultOpen | c.ImGuiTreeNodeFlags_Framed | c.ImGuiTreeNodeFlags_AllowOverlap);
    // At the right end of the header.
    const button_w = c.igCalcTextSize("Remove", null, false, -1).x + 2 * c.igGetStyle().*.FramePadding.x;
    c.igSameLine(c.igGetWindowWidth() - button_w - c.igGetStyle().*.WindowPadding.x - c.igGetStyle().*.ScrollbarSize, 0);
    const remove = c.igSmallButton("Remove");
    if (!open) return remove;
    defer c.igTreePop();
    const t = &a.table;
    switch (a.state) {
        .reading => ui.textDisabled("{s}, reading: {d} %", .{ t.kind.label(), if (a.size > 0) a.read * 100 / a.size else 0 }),
        .done => ui.textDisabled("{s}, {d} samples", .{ t.kind.label(), t.rows }),
        .failed => |e| ui.textWrapped("{s}, {d} samples, then: {s}", .{ t.kind.label(), t.rows, reason(e) }),
    }
    if (a.changed) ui.textWrapped("Changed since it was last open: check its position, and confirm it again.", .{});
    if (t.skipped > 0) ui.textWrapped("{d} line{s} skipped: not numbers for every variable, or cut short", .{ t.skipped, if (t.skipped == 1) "" else "s" });
    if (t.rewinds > 0) ui.textWrapped("Time went back {d} time{s}: later samples were kept", .{ t.rewinds, if (t.rewinds == 1) "" else "s" });
    const frames = app.doc.?.frameCount();
    if (t.time != null) unitChoice(app, a);
    if (a.hasEnergies()) {
        var why: [128]u8 = undefined;
        ui.textDisabled("Energies in {s}, {s}", .{ a.energy.name(), a.energy.why(&why) });
    }
    position(app, a, frames);
    const al = a.aligned(frames);
    const before = al.rowsBefore(t.rows);
    if (before > 0 and a.state != .reading) ui.textDisabled("{d} sample{s} before the first frame", .{ before, if (before == 1) "" else "s" });
    const after = al.rowsAfter(t.rows, frames);
    if (after > 0 and a.state != .reading) ui.textDisabled("{d} sample{s} after the last frame", .{ after, if (after == 1) "" else "s" });

    for (t.columns, 0..) |col, k| if (col.group() == null) columnBox(app, a, k, col.name);
    // Groups, each where its first column is.
    for (t.columns, 0..) |col, k| {
        const g = col.group() orelse continue;
        const first = for (t.columns[0..k]) |other| {
            if (other.group()) |o| if (std.mem.eql(u8, o, g)) break false;
        } else true;
        if (!first) continue;
        const group_label = ui.printZ(&buf, "{s}", .{g}) catch continue;
        if (!c.igTreeNode_Str(group_label.ptr)) continue;
        defer c.igTreePop();
        for (t.columns[k..], k..) |member, m| {
            const mg = member.group() orelse continue;
            if (std.mem.eql(u8, mg, g)) columnBox(app, a, m, member.name[g.len + 1 ..]);
        }
    }
    return remove;
}

fn timeUnitToCmd(u: cv.units.TimeUnit) cv.commands.TimeUnit {
    return switch (u) {
        .fs => .fs,
        .ps => .ps,
        .ns => .ns,
        .us => .us,
    };
}

/// Call with the source locked.
fn unitChoice(app: *App, a: *Attached) void {
    var buf: [128]u8 = undefined;
    const fs = c.igGetFontSize();
    c.igAlignTextToFramePadding();
    ui.text("Time unit", .{});
    c.igSameLine(0, -1);
    c.igSetNextItemWidth(fs * 6);
    const preview: [:0]const u8 = if (a.unit.unit) |u| @tagName(u) else "unknown";
    if (c.igBeginCombo("##unit", preview.ptr, 0)) {
        for (std.enums.values(cv.units.TimeUnit)) |u| {
            if (c.igSelectable_Bool(@tagName(u).ptr, a.unit.unit == u, 0, ui.v2(0, 0))) {
                a.unit = .{ .unit = u, .origin = .user };
                dispatch_mod.echo(app, .{ .set_time_unit = .{ .source = echoPath(app, a.path), .unit = timeUnitToCmd(u) } }, false);
            }
        }
        if (c.igSelectable_Bool("unknown", a.unit.unit == null, 0, ui.v2(0, 0))) {
            a.unit = .{ .origin = .user };
            dispatch_mod.echo(app, .{ .set_time_unit = .{ .source = echoPath(app, a.path), .unit = .unknown } }, false);
        }
        c.igEndCombo();
    }
    ui.tooltip("Of its times. With both units known, a file can be lined up by the clock of another.");
    c.igSameLine(0, -1);
    if (a.unit.unit != null or a.unit.origin == .user) {
        ui.textDisabled("{s}", .{a.unit.why(&buf)});
    } else ui.textWrapped("Choose it: {s}", .{a.unit.why(&buf)});
}

/// Where the rows are, why, and the means to change that. Call with the source locked.
fn position(app: *App, a: *Attached, frames: usize) void {
    const fs = c.igGetFontSize();
    const al = a.aligned(frames);
    var words: [128]u8 = undefined;
    ui.textWrapped("Position ({s}{s}): {s}", .{ al.standing(), if (al.isGuess() and !al.confirmed) " from the number of samples" else "", al.evidence(&words) });
    if (!al.confirmed) {
        confirmButton(app, a, frames);
        c.igSameLine(0, -1);
    }
    c.igBeginDisabled(a.alignment == null and a.preferred == null);
    if (c.igSmallButton("Back to the proposal")) {
        a.unset();
        dispatch_mod.echo(app, .{ .reset_alignment = .{ .source = echoPath(app, a.path) } }, false);
    }
    c.igEndDisabled();

    c.igAlignTextToFramePadding();
    ui.text("Lined up by", .{});
    c.igSameLine(0, -1);
    c.igSetNextItemWidth(-1);
    if (c.igBeginCombo("##rule", al.rule.label().ptr, 0)) {
        for (std.enums.values(cv.alignment.Rule)) |rule| {
            if (a.byRule(rule, frames) == null) continue;
            if (c.igSelectable_Bool(rule.label().ptr, rule == al.rule, 0, ui.v2(0, 0))) {
                a.prefer(rule);
                dispatch_mod.echo(app, .{ .set_alignment_rule = .{ .source = echoPath(app, a.path), .rule = rule } }, false);
            }
        }
        c.igEndCombo();
    }
    var per = al.frames_per_row;
    var offset = al.offset;
    c.igSetNextItemWidth(fs * 7);
    var edited = c.igInputDouble("frames per sample", &per, 0, 0, "%.10g", 0);
    var committed = c.igIsItemDeactivatedAfterEdit();
    c.igSetNextItemWidth(fs * 7);
    edited = c.igInputDouble("frame offset", &offset, 0, 0, "%.10g", 0) or edited;
    committed = c.igIsItemDeactivatedAfterEdit() or committed;
    ui.tooltip("How many frames after the first frame the first sample is. Negative if the data starts before the trajectory.");
    // While it is being typed it may not be a number that can be used.
    if (edited) if (cv.alignment.Alignment.byHand(offset, per)) |x| {
        a.alignment = x;
    };
    if (committed) if (a.alignment) |x| {
        dispatch_mod.echo(app, .{ .set_alignment = .{
            .source = echoPath(app, a.path),
            .offset = x.offset,
            .frames_per_sample = x.frames_per_row,
        } }, false);
    };
}

/// Call with the source locked.
pub fn confirmButton(app: *App, a: *Attached, frames: usize) void {
    c.igBeginDisabled(a.state == .reading);
    defer c.igEndDisabled();
    if (c.igSmallButton("Confirm")) {
        a.confirm(frames);
        app.data.recall_dirty = true;
        dispatch_mod.echo(app, .{ .confirm_alignment = .{ .source = echoPath(app, a.path) } }, false);
    }
    ui.tooltip("Its samples are where they should be. Nothing found later changes that.");
}

/// Call with the source locked.
fn columnBox(app: *App, a: *Attached, k: usize, name: []const u8) void {
    c.igPushID_Int(@intCast(k));
    defer c.igPopID();
    const s = &app.data;
    var buf: [256]u8 = undefined;
    const label = (if (a.unitOf(k)) |u| ui.printZ(&buf, "{s} ({s})", .{ name, u }) else ui.printZ(&buf, "{s}", .{name})) catch "?";
    var on = s.laneOf(a, k) != null;
    if (c.igCheckbox(label.ptr, &on)) {
        s.toggleLane(app.gpa, a, k) catch |e| {
            app.fail("Could not show {s}: {t}", .{ name, e });
            return;
        };
        if (on) {
            dispatch_mod.echo(app, .{ .add_lane = .{ .source = echoPath(app, a.path), .variable = a.table.columns[k].name } }, false);
        } else {
            dispatch_mod.echo(app, .{ .remove_lane = .{ .source = echoPath(app, a.path), .variable = a.table.columns[k].name } }, false);
        }
    }
    if (s.laneOf(a, k)) |i| {
        c.igSameLine(0, c.igGetFontSize());
        if (c.igCheckbox("dots##switch", &s.lanes.items[i].points)) {
            dispatch_mod.echo(app, .{ .lane_dots = .{
                .source = echoPath(app, a.path),
                .variable = a.table.columns[k].name,
                .on = s.lanes.items[i].points,
            } }, false);
        }
    }
    c.igSameLine(0, c.igGetFontSize() * 0.6);
    if (c.igSmallButton("Copy expr")) {
        var expr_buf: [1024]u8 = undefined;
        if (computed_mod.formatDataExpr(&expr_buf, docPath(app), a.path, a.table.columns[k].name)) |expr| {
            App.setClipboardText(expr) catch |e| {
                app.fail("Could not copy expression: {t}", .{e});
                return;
            };
            app.inform("Copied {s}", .{expr});
        } else |_| {}
    }
    ui.tooltip("Copy data(\"source\", \"variable\") expression for Computed variables or Find.");
}
