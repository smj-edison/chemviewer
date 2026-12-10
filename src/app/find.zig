//! Find frames: filter state, sorted match set, background boolean scan,
//! single-frame edit re-evaluation, stepping, coalesced timeline match ticks,
//! filtered lane min/max stats, and the floating Find panel (D37).
const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const c = @import("c");
const cv = @import("chemviewer");
const FrameId = cv.commands.FrameId;
const abi_mod = @import("../python/abi.zig");
const py = @import("../python/runtime.zig");
const scan = @import("../python/scan.zig");
const App = @import("App.zig");
const plot = @import("plot.zig");
const data_mod = @import("data.zig");
const console_mod = @import("console.zig");
const dispatch_mod = @import("dispatch.zig");
const ui = @import("ui.zig");

pub const StepResult = struct {
    frame: usize,
    wrapped: bool,
};

pub const Scope = union(enum) {
    whole,
    range: [2]usize,
};

pub const Status = enum {
    idle,
    scanning,
    done,
    failed,
    cancelled,
};

pub const TargetOwner = union(enum) {
    none,
    expr: []u8,
    callable: struct {
        abi: *const abi_mod.Abi,
        obj: *abi_mod.PyObject,
        label: []u8,
    },

    pub fn deinit(t: *TargetOwner, gpa: Allocator) void {
        switch (t.*) {
            .none => {},
            .expr => |s| gpa.free(s),
            .callable => |cb| {
                const abi = cb.abi;
                const gs = abi.PyGILState_Ensure();
                defer abi.PyGILState_Release(gs);
                abi.decRef(cb.obj);
                gpa.free(cb.label);
            },
        }
        t.* = .none;
    }

    pub fn asScanTarget(t: *const TargetOwner) ?scan.Target {
        return switch (t.*) {
            .none => null,
            .expr => |s| .{ .expr = s },
            .callable => |cb| .{ .callable = cb.obj },
        };
    }
};

pub const StartTarget = union(enum) {
    expr: []const u8,
    callable: struct {
        abi: *const abi_mod.Abi,
        obj: *abi_mod.PyObject,
        label: []const u8,
    },
};

pub const StartError = error{
    NoDocument,
    FrameOutOfRange,
    InvalidRange,
    NoPython,
    OutOfMemory,
    ConcurrencyUnavailable,
};

pub const StepError = error{
    NoDocument,
    NoMatches,
};

const ActiveJob = struct {
    io: Io,
    gpa: Allocator,
    rt: *py.Runtime,
    snapshot: scan.ScanSnapshot,
    target: scan.Target,
    zero_indexed: bool,
    start_frame: usize,
    end_frame: usize,
    wake_sdl: bool,

    cancel: std.atomic.Value(bool) = .init(false),
    scanned: std.atomic.Value(usize) = .init(0),
    done: Io.Event = .unset,
    mutex: Io.Mutex = .init,
    pending_matches: std.ArrayList(usize) = .empty,
    signal: ?*cv.Signal = null,
    task: ?Io.Future(scan.ScanOutcome) = null,

    fn deinit(job: *ActiveJob) void {
        const gpa = job.gpa;
        if (job.task) |*t| {
            job.cancel.store(true, .release);
            var res = t.cancel(job.io);
            res.deinit(gpa);
            job.task = null;
        }
        if (job.signal) |sig| {
            sig.fire(job.io);
            sig.release(gpa);
            job.signal = null;
        }
        job.pending_matches.deinit(gpa);
        job.snapshot.deinit(gpa);
        gpa.destroy(job);
    }

    fn onChunk(ctx: ?*anyopaque, chunk: scan.BoolChunk) void {
        const job: *ActiveJob = @ptrCast(@alignCast(ctx.?));
        if (chunk.matches.len > 0) {
            job.mutex.lockUncancelable(job.io);
            defer job.mutex.unlock(job.io);
            job.pending_matches.appendSlice(job.gpa, chunk.matches) catch {};
        }
        job.scanned.store(chunk.end_frame -| job.start_frame, .release);
        if (job.wake_sdl) console_mod.wakeSdl(null);
    }

    fn run(job: *ActiveJob) scan.ScanOutcome {
        defer {
            job.done.set(job.io);
            if (job.signal) |sig| sig.fire(job.io);
            if (job.wake_sdl) console_mod.wakeSdl(null);
        }
        return job.rt.eval(.{ .scan_bool = .{
            .snapshot = &job.snapshot,
            .target = job.target,
            .opts = .{
                .start_frame = job.start_frame,
                .end_frame = job.end_frame,
                .zero_indexed = job.zero_indexed,
                .chunk_size = 256,
                .cancel = &job.cancel,
            },
            .sink = .{ .ctx = job, .on_chunk = onChunk },
        } }).scan;
    }
};

pub const State = struct {
    show: bool = false,
    focus_input: bool = false,
    move_cursor_end: bool = false,
    want_range: bool = false,

    input_buf: [2048]u8 = @splat(0),
    pending_replace: ?[]const u8 = null,
    history: History = .{},

    target: TargetOwner = .none,
    zero_indexed: bool = false,
    scope: Scope = .whole,
    scan_start: usize = 0,
    scan_end: usize = 0,
    scanned_frames: usize = 0,
    total_frames: usize = 0,
    status: Status = .idle,
    document: u64 = 0,

    matches: MatchSet = .{},
    error_msg: ?[]u8 = null,
    error_frame: ?usize = null,

    note_buf: [128]u8 = @splat(0),
    note_len: usize = 0,
    note_at: f64 = -100,

    dirty_after_scan: std.ArrayList(usize) = .empty,
    tick_cols: std.ArrayList(usize) = .empty,
    job: ?*ActiveJob = null,

    pub fn isActive(s: *const State) bool {
        return s.target != .none and (s.status == .scanning or s.status == .done or s.status == .cancelled);
    }

    pub fn isScanning(s: *const State) bool {
        return s.job != null;
    }

    pub fn matchCount(s: *const State) usize {
        return s.matches.len();
    }

    pub fn progress(s: *const State) f32 {
        if (s.total_frames == 0) return 1.0;
        return std.math.clamp(
            @as(f32, @floatFromInt(s.scanned_frames)) / @as(f32, @floatFromInt(s.total_frames)),
            0.0,
            1.0,
        );
    }

    pub fn open(s: *State) void {
        s.show = true;
        s.focus_input = true;
    }

    pub fn setNote(s: *State, now: f64, msg: []const u8) void {
        const n = @min(msg.len, s.note_buf.len);
        @memcpy(s.note_buf[0..n], msg[0..n]);
        s.note_len = n;
        s.note_at = now;
    }

    pub fn currentNote(s: *const State, now: f64) ?[]const u8 {
        if (s.note_len == 0) return null;
        if (now - s.note_at >= 3.0) return null;
        return s.note_buf[0..s.note_len];
    }

    fn clearError(s: *State, gpa: Allocator) void {
        if (s.error_msg) |m| {
            gpa.free(m);
            s.error_msg = null;
        }
        s.error_frame = null;
    }

    pub fn cancelAndJoin(s: *State, io: Io) void {
        const job = s.job orelse return;
        job.cancel.store(true, .release);
        if (job.task) |*t| {
            var res = t.cancel(io);
            res.deinit(job.gpa);
            job.task = null;
        }
        job.deinit();
        s.job = null;
    }

    /// Clear active filter/matches/job on document close/switch while keeping input history & panel open state.
    pub fn resetForDocument(s: *State, io: Io, gpa: Allocator) void {
        s.cancelAndJoin(io);
        s.target.deinit(gpa);
        s.matches.clear();
        s.clearError(gpa);
        s.dirty_after_scan.clearRetainingCapacity();
        s.status = .idle;
        s.scope = .whole;
        s.scan_start = 0;
        s.scan_end = 0;
        s.scanned_frames = 0;
        s.total_frames = 0;
        s.note_len = 0;
    }

    pub fn deinit(s: *State, io: Io, gpa: Allocator) void {
        s.resetForDocument(io, gpa);
        s.matches.deinit(gpa);
        s.history.deinit(gpa);
        s.dirty_after_scan.deinit(gpa);
        s.tick_cols.deinit(gpa);
        s.* = .{};
    }
};

// ------------------------------------------------ App-level Find operations

pub fn togglePanel(app: *App) void {
    if (app.find.show) {
        app.find.show = false;
    } else {
        app.find.open();
    }
}

pub fn clear(app: *App) void {
    app.find.resetForDocument(app.io, app.gpa);
}

pub fn stop(app: *App) void {
    if (app.find.job) |job| {
        job.cancel.store(true, .release);
    }
}

/// Start an asynchronous background Find scan.
/// Validates all arguments before mutating existing Find state.
pub fn startScan(
    app: *App,
    target_in: StartTarget,
    start_opt: ?FrameId,
    end_opt: ?FrameId,
    zero_indexed: bool,
) StartError!void {
    return startScanWithSignal(app, target_in, start_opt, end_opt, zero_indexed, null);
}

/// Same as `startScan`, optionally firing `signal` when the background scan finishes or cancels.
pub fn startScanWithSignal(
    app: *App,
    target_in: StartTarget,
    start_opt: ?FrameId,
    end_opt: ?FrameId,
    zero_indexed: bool,
    signal: ?*cv.Signal,
) StartError!void {
    const d = &(app.doc orelse return error.NoDocument);
    const n = d.frameCount();
    if (n == 0) return error.NoDocument;

    const start_idx: usize = if (start_opt) |fid| (fid.toZero() orelse return error.FrameOutOfRange) else 0;
    const end_idx: usize = if (end_opt) |fid| (fid.toZero() orelse return error.FrameOutOfRange) else n - 1;
    if (start_idx >= n or end_idx >= n) return error.FrameOutOfRange;
    if (start_idx > end_idx) return error.InvalidRange;

    if (!console_mod.ensureRuntime(app)) return error.NoPython;
    const rt = app.console.runtime orelse return error.NoPython;

    // Prepare owned target and snapshot BEFORE tearing down previous Find state.
    var new_target: TargetOwner = switch (target_in) {
        .expr => |raw| .{ .expr = try app.gpa.dupe(u8, raw) },
        .callable => |cb| blk: {
            const label = try app.gpa.dupe(u8, cb.label);
            const gs = cb.abi.PyGILState_Ensure();
            cb.abi.incRef(cb.obj);
            cb.abi.PyGILState_Release(gs);
            break :blk .{ .callable = .{ .abi = cb.abi, .obj = cb.obj, .label = label } };
        },
    };
    errdefer new_target.deinit(app.gpa);

    var snapshot = try scan.ScanSnapshot.capture(
        app.gpa,
        data_mod.docPath(app),
        d.source,
        &app.session,
        app.data.sources.items,
    );
    var snapshot_owned = true;
    errdefer if (snapshot_owned) snapshot.deinit(app.gpa);

    const job = try app.gpa.create(ActiveJob);
    errdefer app.gpa.destroy(job);

    const new_scope: Scope = if (start_opt == null and end_opt == null) .whole else .{ .range = .{ start_idx, end_idx } };
    const new_scan_end = end_idx + 1;
    const owned_sig = if (signal) |sg| sg.acquire() else null;
    errdefer if (owned_sig) |sg| sg.release(app.gpa);

    job.* = .{
        .io = app.io,
        .gpa = app.gpa,
        .rt = rt,
        .snapshot = snapshot,
        .target = new_target.asScanTarget().?,
        .zero_indexed = zero_indexed,
        .start_frame = start_idx,
        .end_frame = new_scan_end,
        .wake_sdl = app.console.use_sdl_wake,
        .signal = owned_sig,
    };
    snapshot_owned = false;
    errdefer job.snapshot.deinit(app.gpa);

    // Spawn BEFORE mutating `app.find` so ConcurrencyUnavailable leaves prior state intact.
    job.task = app.io.concurrent(ActiveJob.run, .{job}) catch return error.ConcurrencyUnavailable;

    const s = &app.find;
    // Cancel & join any prior scan, then swap in the newly started job cleanly.
    s.cancelAndJoin(app.io);
    s.target.deinit(app.gpa);
    s.target = new_target;
    new_target = .none;

    s.matches.clear();
    s.clearError(app.gpa);
    s.dirty_after_scan.clearRetainingCapacity();
    s.zero_indexed = zero_indexed;
    s.scope = new_scope;
    s.scan_start = start_idx;
    s.scan_end = new_scan_end;
    s.scanned_frames = 0;
    s.total_frames = new_scan_end - start_idx;
    s.status = .scanning;
    s.document = app.documents_opened;
    s.note_len = 0;
    s.job = job;

    // Mirror active string expression into input buffer for visibility in the Find panel.
    if (s.target == .expr) {
        const expr = s.target.expr;
        const copy_len = @min(expr.len, s.input_buf.len - 1);
        @memcpy(s.input_buf[0..copy_len], expr[0..copy_len]);
        s.input_buf[copy_len] = 0;
    }
}

/// Drain streamed matches and finalize completed/cancelled/failed background scans.
pub fn update(app: *App) void {
    const s = &app.find;
    const job = s.job orelse {
        if (s.status == .done and s.dirty_after_scan.items.len > 0) {
            const python_busy = if (app.console.runtime) |rt| rt.isExecutingPython() else false;
            if (!python_busy) {
                var pending = s.dirty_after_scan;
                s.dirty_after_scan = .empty;
                defer pending.deinit(app.gpa);
                for (pending.items) |frame_idx| evalEditedFrameNow(app, frame_idx);
            }
        }
        return;
    };

    var drained: std.ArrayList(usize) = .empty;
    defer drained.deinit(app.gpa);

    {
        job.mutex.lockUncancelable(app.io);
        defer job.mutex.unlock(app.io);
        if (job.pending_matches.items.len > 0) {
            std.mem.swap(std.ArrayList(usize), &drained, &job.pending_matches);
        }
    }
    s.scanned_frames = job.scanned.load(.acquire);

    if (drained.items.len > 0) {
        s.matches.appendSortedChunk(app.gpa, drained.items) catch {};
    }

    if (!job.done.isSet()) return;

    var out: scan.ScanOutcome = if (job.task) |*t| blk: {
        const res = t.await(app.io);
        job.task = null;
        break :blk res;
    } else .cancelled;
    defer out.deinit(app.gpa);

    // Drain any final matches flushed right before `done`.
    if (job.pending_matches.items.len > 0) {
        s.matches.appendSortedChunk(app.gpa, job.pending_matches.items) catch {};
    }
    s.scanned_frames = job.scanned.load(.acquire);

    switch (out) {
        .done => {
            s.status = .done;
            s.scanned_frames = s.total_frames;
        },
        .cancelled => {
            s.status = .cancelled;
        },
        .failed => |*f| {
            s.status = .failed;
            s.matches.clear();
            s.clearError(app.gpa);
            s.error_frame = f.frame_index;
            s.error_msg = f.formatUser(app.gpa) catch null;
        },
    }

    job.deinit();
    s.job = null;

    // Re-evaluate any frames edited while the scan was in flight.
    if (s.status == .done and s.dirty_after_scan.items.len > 0) {
        var pending = s.dirty_after_scan;
        s.dirty_after_scan = .empty;
        defer pending.deinit(app.gpa);
        for (pending.items) |frame_idx| {
            evalEditedFrameNow(app, frame_idx);
        }
    } else {
        s.dirty_after_scan.clearRetainingCapacity();
    }
}

/// Immediately re-evaluate the active Find filter on `frame_index` after an edit, undo, redo, or revert.
pub fn onFrameEdited(app: *App, frame_index: usize) void {
    const s = &app.find;
    if (!s.isActive() or s.document != app.documents_opened) return;
    if (frame_index < s.scan_start or frame_index >= s.scan_end) return;

    const python_busy = if (app.console.runtime) |rt| rt.isExecutingPython() else false;
    if (s.job != null or python_busy) {
        // Scan is still running against a pre-edit snapshot (or a script holds the GIL);
        // queue for immediate refresh once idle.
        s.dirty_after_scan.append(app.gpa, frame_index) catch {};
        return;
    }
    evalEditedFrameNow(app, frame_index);
}

fn evalEditedFrameNow(app: *App, frame_index: usize) void {
    const s = &app.find;
    const d = &(app.doc orelse return);
    const rt = app.console.runtime orelse return;
    const target = s.target.asScanTarget() orelse return;
    if (frame_index >= d.frameCount()) return;

    var single = scan.ScanSnapshot.captureSingleFrame(
        app.gpa,
        data_mod.docPath(app),
        d.source,
        frame_index,
        &app.session,
        app.data.sources.items,
    ) catch return;
    defer single.deinit(app.gpa);

    var res = rt.eval(.{ .bool_frame = .{
        .snapshot = &single,
        .target = target,
        .frame_index = frame_index,
        .zero_indexed = s.zero_indexed,
    } }).bool_;
    defer res.deinit(app.gpa);
    switch (res) {
        .ok => |sample| {
            _ = s.matches.setFrame(app.gpa, frame_index, sample.matched) catch {};
            if (s.error_frame != null and s.error_frame.? == frame_index) {
                s.clearError(app.gpa);
            }
        },
        .failed => |*f| {
            _ = s.matches.setFrame(app.gpa, frame_index, false) catch {};
            s.clearError(app.gpa);
            s.error_frame = f.frame_index;
            s.error_msg = f.formatUser(app.gpa) catch null;
        },
    }
}

/// Jump to next (`forward = true`) or previous (`forward = false`) matching frame, wrapping at ends.
pub fn stepMatch(app: *App, forward: bool) StepError!usize {
    const d = &(app.doc orelse return error.NoDocument);
    const s = &app.find;
    const step = (if (forward) s.matches.nextAfter(d.current) else s.matches.prevBefore(d.current)) orelse return error.NoMatches;
    app.setFrame(step.frame);
    if (step.wrapped) {
        const msg = if (forward) "Wrapped to first match" else "Wrapped to last match";
        s.setNote(app.seconds(), msg);
        app.inform("{s} (frame {d})", .{ msg, step.frame + 1 });
    } else {
        s.note_len = 0;
    }
    return step.frame;
}

/// Keyboard shortcut helper for `]` / `F3` and `[` / `Shift+F3`: quiet when no Find is active.
pub fn stepShortcut(app: *App, forward: bool) void {
    if (app.find.matches.len() == 0) {
        if (app.find.isActive()) {
            app.find.setNote(app.seconds(), "No matching frames");
            app.inform("No matching frames", .{});
        }
        return;
    }
    dispatch_mod.ui(app, if (forward) .{ .next_match = .{} } else .{ .prev_match = .{} });
}

// ------------------------------------------------ Timeline ticks & lane stats

pub fn matchTickColor(app: *const App) u32 {
    return if (app.style.theme == .light)
        ui.rgba(0.0, 0.52, 0.38, 0.95)
    else
        ui.rgba(0.18, 0.85, 0.65, 0.95);
}

/// Draw coalesced vertical match tick marks along a horizontal band `[top, bottom]`.
pub fn drawMatchTicks(
    app: *App,
    dl: *c.ImDrawList,
    axis: plot.Axis,
    frame_count: usize,
    top: f32,
    bottom: f32,
) void {
    const s = &app.find;
    if (!s.isActive() or s.matches.len() == 0) return;
    coalesceColumns(s.matches.items(), axis, frame_count, app.gpa, &s.tick_cols) catch return;
    const col = matchTickColor(app);
    const thick: f32 = if (s.tick_cols.items.len < 200) 2.0 else 1.5;
    for (s.tick_cols.items) |k| {
        const x = axis.x0 + @as(f32, @floatFromInt(k)) + 0.5;
        c.ImDrawList_AddLine(dl, ui.v2(x, top), ui.v2(x, bottom), col, thick, 0);
    }
}

/// Draw the filtered/marked-range `min`/`max` stats line under a lane's label.
/// Reusable across energy, attached lanes, and computed variable lanes (D37).
pub fn drawLaneStatsNote(
    dl: *c.ImDrawList,
    x: f32,
    y: f32,
    col: u32,
    marked_range: ?[2]usize,
    find_active: bool,
    over: cv.pyramid.Range,
) void {
    var buf: [160]u8 = undefined;
    const text = formatStatsNote(&buf, marked_range, find_active, over) orelse return;
    ui.plotLabel(dl, x, y, col, text);
}

// -------------------------------------------------------- Floating Find panel

fn inputCallback(data: [*c]c.ImGuiInputTextCallbackData) callconv(.c) c_int {
    const app: *App = @ptrCast(@alignCast(data.*.UserData));
    const s = &app.find;
    if (s.pending_replace) |rep| {
        s.pending_replace = null;
        c.ImGuiInputTextCallbackData_DeleteChars(data, 0, data.*.BufTextLen);
        c.ImGuiInputTextCallbackData_InsertChars(data, 0, rep.ptr, rep.ptr + rep.len);
    }
    if (s.move_cursor_end) {
        s.move_cursor_end = false;
        data.*.CursorPos = data.*.BufTextLen;
        data.*.SelectionStart = data.*.BufTextLen;
        data.*.SelectionEnd = data.*.BufTextLen;
    }
    return 0;
}

fn appendSnippetToInput(s: *State, snippet: []const u8) void {
    const cur = std.mem.sliceTo(&s.input_buf, 0);
    var len = cur.len;
    const need_space = len > 0 and cur[len - 1] != ' ' and cur[len - 1] != '(' and cur[len - 1] != '[';
    const extra: usize = if (need_space) 1 else 0;
    if (len + extra + snippet.len >= s.input_buf.len) return;
    if (need_space) {
        s.input_buf[len] = ' ';
        len += 1;
    }
    @memcpy(s.input_buf[len .. len + snippet.len], snippet);
    s.input_buf[len + snippet.len] = 0;
    s.focus_input = true;
    s.move_cursor_end = true;
}

fn submitUi(app: *App) void {
    const s = &app.find;
    const raw = std.mem.sliceTo(&s.input_buf, 0);
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    if (trimmed.len == 0) {
        s.clearError(app.gpa);
        s.error_msg = app.gpa.dupe(u8, "Enter a filter expression (e.g. d(1, 2) < 2.5)") catch null;
        return;
    }
    s.history.record(app.gpa, trimmed) catch {};
    const marked = plot.markedRange(app);
    const use_range = s.want_range and marked != null;
    const start_id: ?FrameId = if (use_range) .fromZero(marked.?[0]) else null;
    const end_id: ?FrameId = if (use_range) .fromZero(marked.?[1]) else null;
    dispatch_mod.ui(app, .{ .find = .{ .expr = trimmed, .start = start_id, .end = end_id } });
}

/// Compact floating Find panel (`Ctrl+F`, `View > Find`, or timeline `Find` button).
pub fn draw(app: *App, timeline_h: f32) void {
    const s = &app.find;
    if (!s.show) return;

    const py_ok = console_mod.ensureRuntime(app);
    const vp = c.igGetMainViewport();
    const fs = c.igGetFontSize();
    const pad = fs * 0.7;
    const width = @min(fs * 34, @max(fs * 22, vp.*.Size.x * 0.45));
    const cond = app.layoutCond();
    c.igSetNextWindowPos(
        ui.v2(vp.*.Pos.x + vp.*.Size.x * 0.5, vp.*.Pos.y + vp.*.Size.y - timeline_h - pad),
        cond,
        ui.v2(0.5, 1.0),
    );
    c.igSetNextWindowSize(ui.v2(width, 0), cond);
    if (!c.igBegin("Find", &s.show, c.ImGuiWindowFlags_AlwaysAutoResize)) {
        c.igEnd();
        return;
    }
    defer c.igEnd();
    app.cover();

    if (!py_ok) {
        ui.textWrapped("{s}", .{app.console.init_error orelse "Python 3.9+ is required for Find expressions."});
        if (c.igButton("Open Console...", ui.v2(0, 0))) {
            app.console.show = true;
        }
        return;
    }

    const has_doc = app.doc != null;
    c.igBeginDisabled(!has_doc);
    defer c.igEndDisabled();

    // Row 1: expression input + Find button (runs on Enter or click, never per keystroke).
    if (s.focus_input) {
        c.igSetKeyboardFocusHere(0);
        s.focus_input = false;
    }
    const style = c.igGetStyle();
    const find_btn_w = c.igCalcTextSize("Find", null, false, -1).x + 2 * style.*.FramePadding.x + fs * 0.4;
    const input_w = @max(fs * 10, c.igGetContentRegionAvail().x - find_btn_w - style.*.ItemSpacing.x);
    c.igSetNextItemWidth(input_w);
    const input_flags = c.ImGuiInputTextFlags_EnterReturnsTrue | c.ImGuiInputTextFlags_CallbackAlways;
    const entered = c.igInputTextWithHint(
        "##find_expr",
        "e.g. d(1, 2) < 2.5 and energy < -100",
        &s.input_buf,
        s.input_buf.len,
        input_flags,
        inputCallback,
        app,
    );
    if (c.igIsItemActive()) {
        if (c.igIsKeyPressed_Bool(c.ImGuiKey_UpArrow, true)) {
            s.pending_replace = s.history.prev(app.gpa, std.mem.sliceTo(&s.input_buf, 0)) catch null;
        } else if (c.igIsKeyPressed_Bool(c.ImGuiKey_DownArrow, true)) {
            s.pending_replace = s.history.next();
        }
    }
    ui.tooltip("Python expression per frame: d(i, j), a(i, j, k), t(i, j, k, l), energy, frame, data(source, var). Press Enter to search; Up/Down for history.");
    c.igSameLine(0, -1);
    const clicked_find = c.igButton("Find", ui.v2(find_btn_w, 0));
    if (entered or clicked_find) submitUi(app);

    // Row 2: scope toggle (Whole trajectory vs Marked range) + Insert selection helper.
    const marked = plot.markedRange(app);
    if (marked == null) s.want_range = false;
    var scope_mode: c_int = if (s.want_range) 1 else 0;
    _ = c.igRadioButton_IntPtr("Whole trajectory", &scope_mode, 0);
    c.igSameLine(0, fs * 0.6);
    c.igBeginDisabled(marked == null);
    _ = c.igRadioButton_IntPtr("Marked range", &scope_mode, 1);
    c.igEndDisabled();
    if (marked == null and c.igIsItemHovered(c.ImGuiHoveredFlags_AllowWhenDisabled)) {
        ui.tooltip("Shift+drag on the timeline to mark a range.");
    }
    s.want_range = (scope_mode == 1) and (marked != null);

    var sel_buf: [64]u8 = undefined;
    const sel_expr = selectionExpr(app.selected(), &sel_buf);
    c.igSameLine(0, fs * 0.8);
    c.igBeginDisabled(sel_expr == null);
    if (c.igSmallButton("Insert selection")) {
        if (sel_expr) |snip| appendSnippetToInput(s, snip);
    }
    c.igEndDisabled();
    if (c.igIsItemHovered(c.ImGuiHoveredFlags_AllowWhenDisabled)) {
        if (sel_expr) |snip| {
            var tip_buf: [96]u8 = undefined;
            const tip = ui.printZ(&tip_buf, "Insert {s} into the filter expression.", .{snip}) catch "Insert selection";
            _ = c.igSetTooltip("%s", tip.ptr);
        } else {
            _ = c.igSetTooltip("%s", "Select 2-4 atoms in the viewport to insert d(), a(), or t().");
        }
    }

    // Row 3: navigation, Clear, Save matches..., and status/progress.
    const count = s.matches.len();
    c.igBeginDisabled(count == 0);
    if (c.igButton("Prev", ui.v2(0, 0))) dispatch_mod.ui(app, .{ .prev_match = .{} });
    ui.tooltip("Previous matching frame ([ or Shift+F3)");
    c.igSameLine(0, -1);
    if (c.igButton("Next", ui.v2(0, 0))) dispatch_mod.ui(app, .{ .next_match = .{} });
    ui.tooltip("Next matching frame (] or F3)");
    c.igEndDisabled();
    c.igSameLine(0, -1);
    c.igBeginDisabled(!s.isActive() and s.error_msg == null);
    if (c.igButton("Clear", ui.v2(0, 0))) dispatch_mod.ui(app, .{ .clear_find = .{} });
    c.igEndDisabled();
    c.igSameLine(0, -1);
    c.igBeginDisabled(count == 0 or s.isScanning());
    if (c.igButton("Save matches...", ui.v2(0, 0))) app.saveDialogFor(.{ .matches = s.matches.items() });
    c.igEndDisabled();
    ui.tooltip("Save matching frames as XYZ or ASE .traj.");

    c.igSameLine(0, fs * 0.6);
    c.igAlignTextToFramePadding();
    if (s.status == .scanning) {
        const pct: u32 = @intFromFloat(@round(s.progress() * 100.0));
        ui.text("{d}% ({d} match{s})", .{ pct, count, if (count == 1) "" else "es" });
        c.igSameLine(0, fs * 0.5);
        if (c.igSmallButton("Stop")) stop(app);
    } else if (s.status == .done or s.status == .cancelled) {
        const suffix: []const u8 = if (s.status == .cancelled) " (stopped)" else "";
        ui.text("{d} match{s}{s}", .{ count, if (count == 1) "" else "es", suffix });
    } else {
        ui.textDisabled("Press Enter to search", .{});
    }

    if (s.target == .callable and s.isActive()) {
        ui.textDisabled("Callable: {s}", .{s.target.callable.label});
    }

    if (s.currentNote(app.seconds())) |note| {
        ui.textDisabled("{s}", .{note});
    }

    if (s.error_msg) |err_text| {
        const err_col = if (app.style.theme == .light)
            c.ImVec4_c{ .x = 0.72, .y = 0.10, .z = 0.10, .w = 1.0 }
        else
            c.ImVec4_c{ .x = 1.0, .y = 0.45, .z = 0.45, .w = 1.0 };
        c.igPushStyleColor_Vec4(c.ImGuiCol_Text, err_col);
        ui.textWrapped("{s}", .{err_text});
        c.igPopStyleColor(1);
    }
}

// ------------------------------------------------ Pure headless data helpers

fn lowerBound(sorted: []const usize, value: usize) usize {
    var lo: usize = 0;
    var hi: usize = sorted.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        if (sorted[mid] < value) lo = mid + 1 else hi = mid;
    }
    return lo;
}

fn upperBound(sorted: []const usize, value: usize) usize {
    var lo: usize = 0;
    var hi: usize = sorted.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        if (sorted[mid] <= value) lo = mid + 1 else hi = mid;
    }
    return lo;
}

pub fn sliceInRange(sorted: []const usize, lo: usize, hi_inclusive: usize) []const usize {
    if (sorted.len == 0 or lo > hi_inclusive) return &.{};
    const a = lowerBound(sorted, lo);
    const b = upperBound(sorted, hi_inclusive);
    return sorted[a..b];
}

pub const MatchSet = struct {
    frames: std.ArrayList(usize) = .empty,
    generation: u64 = 0,

    pub fn deinit(m: *MatchSet, gpa: Allocator) void {
        m.frames.deinit(gpa);
        m.* = .{};
    }

    pub fn clear(m: *MatchSet) void {
        m.frames.clearRetainingCapacity();
        m.generation += 1;
    }

    pub fn len(m: *const MatchSet) usize {
        return m.frames.items.len;
    }

    pub fn items(m: *const MatchSet) []const usize {
        return m.frames.items;
    }

    pub fn contains(m: *const MatchSet, frame: usize) bool {
        const s = m.frames.items;
        const i = lowerBound(s, frame);
        return i < s.len and s[i] == frame;
    }

    pub fn appendSortedChunk(m: *MatchSet, gpa: Allocator, chunk: []const usize) Allocator.Error!void {
        if (chunk.len == 0) return;
        const fast = m.frames.items.len == 0 or chunk[0] > m.frames.items[m.frames.items.len - 1];
        if (fast) {
            var strictly_asc = true;
            for (chunk[1..], chunk[0 .. chunk.len - 1]) |cur, prev| {
                if (cur <= prev) {
                    strictly_asc = false;
                    break;
                }
            }
            if (strictly_asc) {
                try m.frames.appendSlice(gpa, chunk);
                m.generation += 1;
                return;
            }
        }
        for (chunk) |f| _ = try m.setFrame(gpa, f, true);
    }

    pub fn setFrame(m: *MatchSet, gpa: Allocator, frame: usize, matched: bool) Allocator.Error!bool {
        const i = lowerBound(m.frames.items, frame);
        const present = i < m.frames.items.len and m.frames.items[i] == frame;
        if (matched) {
            if (present) return false;
            try m.frames.insert(gpa, i, frame);
            m.generation += 1;
            return true;
        } else {
            if (!present) return false;
            _ = m.frames.orderedRemove(i);
            m.generation += 1;
            return true;
        }
    }

    pub fn nextAfter(m: *const MatchSet, current: usize) ?StepResult {
        const s = m.frames.items;
        if (s.len == 0) return null;
        const i = upperBound(s, current);
        if (i < s.len) return .{ .frame = s[i], .wrapped = false };
        return .{ .frame = s[0], .wrapped = true };
    }

    pub fn prevBefore(m: *const MatchSet, current: usize) ?StepResult {
        const s = m.frames.items;
        if (s.len == 0) return null;
        const i = lowerBound(s, current);
        if (i > 0) return .{ .frame = s[i - 1], .wrapped = false };
        return .{ .frame = s[s.len - 1], .wrapped = true };
    }

    pub fn inRange(m: *const MatchSet, lo: usize, hi_inclusive: usize) []const usize {
        return sliceInRange(m.frames.items, lo, hi_inclusive);
    }
};

/// Coalesce visible matching frames into ascending pixel-column x-offsets (`0..cols`),
/// guaranteeing O(min(visible_matches, width * log(matches))) work and at most `cols` ticks.
pub fn coalesceColumns(
    matches: []const usize,
    axis: plot.Axis,
    frame_count: usize,
    gpa: Allocator,
    out: *std.ArrayList(usize),
) Allocator.Error!void {
    out.clearRetainingCapacity();
    if (matches.len == 0 or frame_count == 0 or axis.width <= 0) return;
    const cols: usize = @intFromFloat(@ceil(axis.width));
    if (cols == 0) return;
    const vis = axis.frames(frame_count);
    if (vis[1] <= vis[0]) return;
    const sub = sliceInRange(matches, vis[0], vis[1] - 1);
    if (sub.len == 0) return;

    if (sub.len <= cols) {
        var last_col: ?usize = null;
        for (sub) |f| {
            const x = axis.xOf(f) orelse continue;
            const raw: isize = @intFromFloat(@floor(x - axis.x0));
            const col: usize = @intCast(std.math.clamp(raw, 0, @as(isize, @intCast(cols - 1))));
            if (last_col == null or col > last_col.?) {
                try out.append(gpa, col);
                last_col = col;
            }
        }
        return;
    }

    const each_frame: cv.alignment.Alignment = .{ .rule = .whole, .frames_per_row = 1, .confirmed = true };
    var cursor: usize = 0;
    for (0..cols) |k| {
        const x_lo = axis.x0 + @as(f32, @floatFromInt(k));
        const x_hi = if (k + 1 == cols)
            axis.x0 + axis.width + 1e-3
        else
            axis.x0 + @as(f32, @floatFromInt(k + 1));
        const f_lo = axis.rowFrom(x_lo, each_frame, frame_count);
        const f_hi = if (k + 1 == cols)
            @min(axis.rowFrom(x_hi, each_frame, frame_count), frame_count)
        else
            axis.rowFrom(x_hi, each_frame, frame_count);
        if (f_hi <= f_lo) continue;
        cursor += lowerBound(sub[cursor..], f_lo);
        if (cursor >= sub.len) break;
        if (sub[cursor] < f_hi) {
            try out.append(gpa, k);
        }
    }
}

/// Min/max of a per-frame value array (energy or computed variable) over `matches`,
/// intersected with `marked_range` (inclusive) if non-null.
pub fn rangeOverMatchesPerFrame(
    matches: []const usize,
    marked_range: ?[2]usize,
    values: []const f64,
) cv.pyramid.Range {
    const slice = if (marked_range) |r| sliceInRange(matches, r[0], r[1]) else matches;
    var out: cv.pyramid.Range = .{};
    for (slice) |f| {
        if (f >= values.len) break;
        out.add(values[f]);
    }
    return out;
}

/// Min/max of an aligned data column over `matches`, intersected with `marked_range` if non-null.
pub fn rangeOverMatchesAligned(
    matches: []const usize,
    marked_range: ?[2]usize,
    values: []const f64,
    al: cv.alignment.Alignment,
) cv.pyramid.Range {
    if (values.len == 0) return .{};
    const slice = if (marked_range) |r| sliceInRange(matches, r[0], r[1]) else matches;
    var out: cv.pyramid.Range = .{};
    var prev_row: ?usize = null;
    for (slice) |f| {
        const row = al.rowAt(@floatFromInt(f), values.len) orelse continue;
        if (prev_row != null and prev_row.? == row) continue;
        prev_row = row;
        out.add(values[row]);
    }
    return out;
}

/// Format the lane stats line under a lane's label for marked range, Find matches, or both.
pub fn formatStatsNote(
    buf: []u8,
    marked_range: ?[2]usize,
    find_active: bool,
    over: cv.pyramid.Range,
) ?[:0]const u8 {
    if (!find_active and marked_range == null) return null;
    var lo: [64]u8 = undefined;
    var hi: [64]u8 = undefined;
    if (find_active and marked_range != null) {
        return (if (over.known())
            ui.printZ(buf, "range & matches: min {s}  max {s}", .{ ui.valueText(&lo, over.lo), ui.valueText(&hi, over.hi) })
        else
            ui.printZ(buf, "range & matches: no samples", .{})) catch null;
    }
    if (find_active) {
        return (if (over.known())
            ui.printZ(buf, "matches: min {s}  max {s}", .{ ui.valueText(&lo, over.lo), ui.valueText(&hi, over.hi) })
        else
            ui.printZ(buf, "matches: no samples", .{})) catch null;
    }
    const r = marked_range.?;
    return (if (over.known())
        ui.printZ(buf, "frames {d} to {d}: min {s}  max {s}", .{ r[0] + 1, r[1] + 1, ui.valueText(&lo, over.lo), ui.valueText(&hi, over.hi) })
    else
        ui.printZ(buf, "frames {d} to {d}: no samples", .{ r[0] + 1, r[1] + 1 })) catch null;
}

/// Format 1-based geometry expression `d(i, j)` / `a(i, j, k)` / `t(i, j, k, l)` for 2–4 selected atoms.
pub fn selectionExpr(sel: []const u32, buf: []u8) ?[]const u8 {
    return switch (sel.len) {
        2 => std.fmt.bufPrint(buf, "d({d}, {d})", .{ sel[0] + 1, sel[1] + 1 }) catch null,
        3 => std.fmt.bufPrint(buf, "a({d}, {d}, {d})", .{ sel[0] + 1, sel[1] + 1, sel[2] + 1 }) catch null,
        4 => std.fmt.bufPrint(buf, "t({d}, {d}, {d}, {d})", .{ sel[0] + 1, sel[1] + 1, sel[2] + 1, sel[3] + 1 }) catch null,
        else => null,
    };
}

pub const History = struct {
    entries: std.ArrayList([]u8) = .empty,
    cursor: ?usize = null,
    draft: []u8 = &.{},
    max_entries: usize = 200,

    pub fn deinit(h: *History, gpa: Allocator) void {
        for (h.entries.items) |s| gpa.free(s);
        h.entries.deinit(gpa);
        if (h.draft.len > 0) gpa.free(h.draft);
        h.* = .{};
    }

    pub fn record(h: *History, gpa: Allocator, raw: []const u8) Allocator.Error!void {
        const trimmed = std.mem.trim(u8, raw, " \t\r\n");
        if (trimmed.len == 0) return;
        const same_as_last = h.entries.items.len > 0 and std.mem.eql(u8, h.entries.items[h.entries.items.len - 1], trimmed);
        if (!same_as_last) {
            const copy = try gpa.dupe(u8, trimmed);
            errdefer gpa.free(copy);
            try h.entries.ensureUnusedCapacity(gpa, 1);
            if (h.entries.items.len >= h.max_entries and h.max_entries > 0) {
                gpa.free(h.entries.items[0]);
                _ = h.entries.orderedRemove(0);
            }
            h.entries.appendAssumeCapacity(copy);
        }
        h.cursor = null;
        if (h.draft.len > 0) {
            gpa.free(h.draft);
            h.draft = &.{};
        }
    }

    pub fn prev(h: *History, gpa: Allocator, current_input: []const u8) Allocator.Error!?[]const u8 {
        if (h.entries.items.len == 0) return null;
        if (h.cursor) |cur| {
            if (cur == 0) return h.entries.items[0];
            h.cursor = cur - 1;
        } else {
            const new_draft: []u8 = if (current_input.len > 0) try gpa.dupe(u8, current_input) else &.{};
            if (h.draft.len > 0) gpa.free(h.draft);
            h.draft = new_draft;
            h.cursor = h.entries.items.len - 1;
        }
        return h.entries.items[h.cursor.?];
    }

    pub fn next(h: *History) ?[]const u8 {
        const cur = h.cursor orelse return null;
        if (cur + 1 < h.entries.items.len) {
            h.cursor = cur + 1;
            return h.entries.items[cur + 1];
        }
        h.cursor = null;
        return h.draft;
    }
};

// ------------------------------------------------------------------- tests

const testing = std.testing;

test "MatchSet sorted append, contains, setFrame insert/remove, and wrap-around stepping" {
    var ms: MatchSet = .{};
    defer ms.deinit(testing.allocator);

    try testing.expectEqual(@as(?StepResult, null), ms.nextAfter(0));
    try testing.expectEqual(@as(?StepResult, null), ms.prevBefore(0));

    try ms.appendSortedChunk(testing.allocator, &.{ 2, 5, 10 });
    try ms.appendSortedChunk(testing.allocator, &.{ 12, 20 });
    try testing.expectEqualSlices(usize, &.{ 2, 5, 10, 12, 20 }, ms.items());
    try testing.expect(ms.contains(5));
    try testing.expect(!ms.contains(6));

    // Next stepping with wrap-around.
    try testing.expectEqual(StepResult{ .frame = 2, .wrapped = false }, ms.nextAfter(0).?);
    try testing.expectEqual(StepResult{ .frame = 5, .wrapped = false }, ms.nextAfter(2).?);
    try testing.expectEqual(StepResult{ .frame = 10, .wrapped = false }, ms.nextAfter(7).?);
    try testing.expectEqual(StepResult{ .frame = 2, .wrapped = true }, ms.nextAfter(20).?);
    try testing.expectEqual(StepResult{ .frame = 2, .wrapped = true }, ms.nextAfter(50).?);

    // Prev stepping with wrap-around.
    try testing.expectEqual(StepResult{ .frame = 20, .wrapped = true }, ms.prevBefore(2).?);
    try testing.expectEqual(StepResult{ .frame = 20, .wrapped = true }, ms.prevBefore(0).?);
    try testing.expectEqual(StepResult{ .frame = 12, .wrapped = false }, ms.prevBefore(20).?);
    try testing.expectEqual(StepResult{ .frame = 5, .wrapped = false }, ms.prevBefore(7).?);

    // Live edit updates keep sorted order without duplicates.
    try testing.expect(try ms.setFrame(testing.allocator, 7, true));
    try testing.expect(!(try ms.setFrame(testing.allocator, 7, true)));
    try testing.expectEqualSlices(usize, &.{ 2, 5, 7, 10, 12, 20 }, ms.items());
    try testing.expect(try ms.setFrame(testing.allocator, 10, false));
    try testing.expect(!(try ms.setFrame(testing.allocator, 10, false)));
    try testing.expectEqualSlices(usize, &.{ 2, 5, 7, 12, 20 }, ms.items());

    // Range slicing.
    try testing.expectEqualSlices(usize, &.{ 5, 7, 12 }, ms.inRange(5, 12));
    try testing.expectEqualSlices(usize, &.{ 7, 12 }, ms.inRange(6, 15));
    try testing.expectEqualSlices(usize, &.{}, ms.inRange(8, 11));
}

test "coalesceColumns coalesces dense matches per pixel column on 500k frames" {
    const n = 500_000;
    var dense = try testing.allocator.alloc(usize, 100_000);
    defer testing.allocator.free(dense);
    for (0..100_000) |i| dense[i] = i * 5;

    var cols: std.ArrayList(usize) = .empty;
    defer cols.deinit(testing.allocator);

    // Whole trajectory in 1000 px: every pixel column has matches -> bounded by 1000 columns.
    const whole: plot.Axis = .{ .window = .all(n), .x0 = 10, .width = 1000 };
    try coalesceColumns(dense, whole, n, testing.allocator, &cols);
    try testing.expect(cols.items.len > 0 and cols.items.len <= 1000);
    for (cols.items[1..], cols.items[0 .. cols.items.len - 1]) |cur, prev_c| {
        try testing.expect(cur > prev_c);
    }

    // Zoomed in around frames 100..115: matches at 100, 105, 110, 115 are 4 distinct ticks.
    const zoomed: plot.Axis = .{ .window = .between(100, 115, n), .x0 = 10, .width = 1000 };
    try coalesceColumns(dense, zoomed, n, testing.allocator, &cols);
    try testing.expectEqual(@as(usize, 4), cols.items.len);
}

test "filtered min/max stats intersect matches and marked range for per-frame and aligned series" {
    const nan = std.math.nan(f64);
    const values = [_]f64{ 10.0, 2.0, nan, 8.0, 1.0, 20.0 };
    const matches = [_]usize{ 0, 2, 3, 5 };

    // Matches only: indices 0 (10), 2 (NaN), 3 (8), 5 (20) -> min 8, max 20.
    const r_all = rangeOverMatchesPerFrame(&matches, null, &values);
    try testing.expect(r_all.known());
    try testing.expectEqual(@as(f64, 8.0), r_all.lo);
    try testing.expectEqual(@as(f64, 20.0), r_all.hi);

    // Matches intersected with marked range [1, 4]: indices 2 (NaN), 3 (8) -> min 8, max 8.
    const r_inter = rangeOverMatchesPerFrame(&matches, .{ 1, 4 }, &values);
    try testing.expect(r_inter.known());
    try testing.expectEqual(@as(f64, 8.0), r_inter.lo);
    try testing.expectEqual(@as(f64, 8.0), r_inter.hi);

    // Partial energy scan (len 3): ignores matches >= 3 instead of clamping!
    const r_partial = rangeOverMatchesPerFrame(&matches, null, values[0..3]);
    try testing.expectEqual(@as(f64, 10.0), r_partial.lo);
    try testing.expectEqual(@as(f64, 10.0), r_partial.hi);

    // Empty intersection -> unknown range.
    const r_empty = rangeOverMatchesPerFrame(&matches, .{ 1, 2 }, &values);
    try testing.expect(!r_empty.known());

    // Aligned series (1 sample every 2 frames: row 0 at f=0, row 1 at f=2, row 2 at f=4).
    const al: cv.alignment.Alignment = .{ .rule = .whole, .offset = 0, .frames_per_row = 2, .confirmed = true };
    const col_vals = [_]f64{ 100.0, 50.0, 75.0 };
    const r_al = rangeOverMatchesAligned(&.{ 2, 3, 5 }, .{ 2, 4 }, &col_vals, al);
    try testing.expect(r_al.known());
    try testing.expectEqual(@as(f64, 50.0), r_al.lo);
    try testing.expectEqual(@as(f64, 50.0), r_al.hi);

    // Formatting covers range-only, matches-only, both, and neither.
    var buf: [160]u8 = undefined;
    try testing.expectEqual(@as(?[:0]const u8, null), formatStatsNote(&buf, null, false, r_all));
    try testing.expectEqualStrings("matches: min 8  max 20", formatStatsNote(&buf, null, true, r_all).?);
    try testing.expectEqualStrings("range & matches: min 8  max 8", formatStatsNote(&buf, .{ 1, 4 }, true, r_inter).?);
    try testing.expectEqualStrings("range & matches: no samples", formatStatsNote(&buf, .{ 1, 2 }, true, r_empty).?);
    try testing.expectEqualStrings("frames 2 to 5: min 8  max 20", formatStatsNote(&buf, .{ 1, 4 }, false, r_all).?);
}

test "selectionExpr formats 1-based d/a/t helpers for 2..4 selected atoms" {
    var buf: [64]u8 = undefined;
    try testing.expectEqual(@as(?[]const u8, null), selectionExpr(&.{}, &buf));
    try testing.expectEqual(@as(?[]const u8, null), selectionExpr(&.{0}, &buf));
    try testing.expectEqualStrings("d(1, 10)", selectionExpr(&.{ 0, 9 }, &buf).?);
    try testing.expectEqualStrings("a(2, 5, 8)", selectionExpr(&.{ 1, 4, 7 }, &buf).?);
    try testing.expectEqualStrings("t(1, 2, 3, 4)", selectionExpr(&.{ 0, 1, 2, 3 }, &buf).?);
    try testing.expectEqual(@as(?[]const u8, null), selectionExpr(&.{ 0, 1, 2, 3, 4 }, &buf));
}

test "History deduplicates consecutive entries and preserves draft on Up/Down" {
    var h: History = .{};
    defer h.deinit(testing.allocator);

    try h.record(testing.allocator, "d(1, 2) < 2.0");
    try h.record(testing.allocator, "d(1, 2) < 2.0");
    try h.record(testing.allocator, "energy < -10");
    try testing.expectEqual(@as(usize, 2), h.entries.items.len);

    try testing.expectEqualStrings("energy < -10", (try h.prev(testing.allocator, "draft")).?);
    try testing.expectEqualStrings("d(1, 2) < 2.0", (try h.prev(testing.allocator, "ignored")).?);
    try testing.expectEqualStrings("d(1, 2) < 2.0", (try h.prev(testing.allocator, "ignored")).?);
    try testing.expectEqualStrings("energy < -10", h.next().?);
    try testing.expectEqualStrings("draft", h.next().?);
    try testing.expectEqual(@as(?[]const u8, null), h.next());
}
