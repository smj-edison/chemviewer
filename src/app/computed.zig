//! Per-frame computed variables evaluated by the embedded Python DSL (D37):
//! data model, progressive background scanning, single-frame edit re-evaluation,
//! timeline lane drawing, X-axis integration, one-click Plot, and Data panel UI.
const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const c = @import("c");
const cv = @import("chemviewer");
const py = @import("../python/runtime.zig");
const py_abi = @import("../python/abi.zig");
const scan = py.scan;
const ui = @import("ui.zig");
const App = @import("App.zig");
const plot = @import("plot.zig");
const lanes = @import("lanes.zig");
const data_mod = @import("data.zig");
const find_mod = @import("find.zig");
const console_mod = @import("console.zig");
const dispatch_mod = @import("dispatch.zig");
const Scale = cv.scale.Scale;

/// Computed variables have one sample per frame.
pub const each_frame: cv.alignment.Alignment = .{ .rule = .whole, .frames_per_row = 1, .confirmed = true };

pub const Origin = union(enum) {
    /// Persisted Python expression string (trimmed).
    expr: []u8,
    /// Session-only Python callable (owned ref, released with GIL on deinit).
    callable: struct {
        fn_obj: *py_abi.PyObject,
        abi: *const py_abi.Abi,
    },
};

pub const ScanState = union(enum) {
    /// Restored from `remembered` (or reload), waiting for attached sources / Python runtime.
    pending,
    scanning,
    done,
    cancelled,
    failed: ?[]u8,
};

pub const Sample = struct {
    value: ?f64,
    stale: bool,
};

pub const ComputedVariable = struct {
    id: u64,
    name: []u8,
    origin: Origin,
    zero_indexed: bool,
    unit: ?[]u8,
    explicit_unit: bool,

    /// Protects `values`, `stale`, `pyramid`, `scanned`, `version`, `state`, and `pending_reeval`.
    mutex: Io.Mutex = .init,
    values: []f64,
    stale: std.DynamicBitSetUnmanaged,
    pyramid: cv.pyramid.Pyramid = .{},
    scanned: usize = 0,
    version: u64 = 0,
    state: ScanState = .scanning,
    /// 0-based frame where a runtime error occurred, or `null` for compile/pre-scan errors.
    error_frame: ?usize = null,
    /// Frame indices edited while scanning that still need a post-scan re-evaluation.
    pending_reeval: std.ArrayList(usize) = .empty,

    /// Background scan control (UI thread owns `task` and `snapshot`).
    cancel: std.atomic.Value(bool) = .init(false),
    done: Io.Event = .unset,
    signal: ?*cv.Signal = null,
    task: ?Io.Future(scan.ScanOutcome) = null,
    snapshot: ?scan.ScanSnapshot = null,

    /// Timeline lane presentation state (UI thread only).
    has_lane: bool = true,
    points: bool = false,
    fitted: ?Scale = null,
    slot: cv.layout.Slot = .{},

    pub fn requestCancel(v: *ComputedVariable) void {
        v.cancel.store(true, .release);
    }

    /// Arrange for `sig` to fire when the background scan finishes (or immediately if not scanning).
    pub fn watchScan(v: *ComputedVariable, io: Io, gpa: Allocator, sig: *cv.Signal) void {
        var old_sig: ?*cv.Signal = null;
        const already_done = blk: {
            v.mutex.lockUncancelable(io);
            defer v.mutex.unlock(io);
            if (v.task == null or v.done.isSet()) break :blk true;
            old_sig = v.signal;
            v.signal = sig.acquire();
            break :blk false;
        };
        if (old_sig) |old| {
            old.fire(io);
            old.release(gpa);
        }
        if (already_done) sig.fire(io);
    }

    /// Non-blocking collection of a finished background scan task on the UI thread.
    /// Returns true if no scan is running (either already idle or just collected).
    pub fn collectIfDone(v: *ComputedVariable, io: Io, gpa: Allocator) bool {
        const fut_ptr = &(v.task orelse return true);
        if (!v.done.isSet()) return false;
        var outcome = fut_ptr.await(io);
        defer outcome.deinit(gpa);
        v.task = null;
        v.applyOutcome(io, gpa, &outcome);
        if (v.snapshot) |*snap| {
            snap.deinit(gpa);
            v.snapshot = null;
        }
        return true;
    }

    fn applyOutcome(v: *ComputedVariable, io: Io, gpa: Allocator, outcome: *const scan.ScanOutcome) void {
        const err_text: ?[]u8 = switch (outcome.*) {
            .failed => |*f| f.formatUser(gpa) catch null,
            .done, .cancelled => null,
        };
        const err_frame: ?usize = switch (outcome.*) {
            .failed => |f| f.frame_index,
            .done, .cancelled => null,
        };
        v.mutex.lockUncancelable(io);
        defer v.mutex.unlock(io);
        if (v.state == .failed) if (v.state.failed) |old| gpa.free(old);
        v.error_frame = err_frame;
        v.state = switch (outcome.*) {
            .done => .done,
            .cancelled => .cancelled,
            .failed => .{ .failed = err_text },
        };
        v.version += 1;
    }

    pub fn joinTask(v: *ComputedVariable, io: Io, gpa: Allocator) void {
        if (v.task) |*t| {
            var res = t.cancel(io);
            res.deinit(gpa);
            v.task = null;
        }
        if (v.snapshot) |*snap| {
            snap.deinit(gpa);
            v.snapshot = null;
        }
        if (v.signal) |sig| {
            sig.fire(io);
            sig.release(gpa);
            v.signal = null;
        }
    }

    pub fn deinit(v: *ComputedVariable, io: Io, gpa: Allocator) void {
        v.requestCancel();
        v.joinTask(io, gpa);
        gpa.free(v.name);
        if (v.unit) |u| gpa.free(u);
        switch (v.origin) {
            .expr => |s| gpa.free(s),
            .callable => |cb| {
                const gs = cb.abi.PyGILState_Ensure();
                defer cb.abi.PyGILState_Release(gs);
                cb.abi.decRef(cb.fn_obj);
            },
        }
        if (v.values.len > 0) gpa.free(v.values);
        v.stale.deinit(gpa);
        v.pyramid.deinit(gpa);
        v.pending_reeval.deinit(gpa);
        if (v.state == .failed) if (v.state.failed) |msg| gpa.free(msg);
        gpa.destroy(v);
    }

    pub fn target(v: *const ComputedVariable) scan.Target {
        return switch (v.origin) {
            .expr => |e| .{ .expr = e },
            .callable => |cb| .{ .callable = cb.fn_obj },
        };
    }

    pub fn frameCount(v: *const ComputedVariable) usize {
        return v.values.len;
    }

    pub fn isScanning(v: *ComputedVariable, io: Io) bool {
        v.mutex.lockUncancelable(io);
        defer v.mutex.unlock(io);
        return v.state == .scanning;
    }
};

pub const State = struct {
    vars: std.ArrayList(*ComputedVariable) = .empty,
    next_id: u64 = 1,

    /// Data panel Computed section input state.
    expr_buf: [1024]u8 = @splat(0),
    name_buf: [256]u8 = @splat(0),
    input_error: ?[]u8 = null,
    refocus_expr: bool = false,

    pub fn clear(s: *State, io: Io, gpa: Allocator) void {
        // Signal cancel on every active scan first so concurrent workers stop in parallel.
        for (s.vars.items) |v| v.requestCancel();
        for (s.vars.items) |v| v.deinit(io, gpa);
        s.vars.clearRetainingCapacity();
        s.setInputError(gpa, null);
        s.expr_buf[0] = 0;
        s.name_buf[0] = 0;
    }

    pub fn deinit(s: *State, io: Io, gpa: Allocator) void {
        s.clear(io, gpa);
        s.vars.deinit(gpa);
    }

    pub fn setInputError(s: *State, gpa: Allocator, msg: ?[]const u8) void {
        if (s.input_error) |old| {
            gpa.free(old);
            s.input_error = null;
        }
        if (msg) |m| {
            s.input_error = gpa.dupe(u8, m) catch null;
        }
    }

    pub fn findByName(s: *const State, name: []const u8) ?*ComputedVariable {
        for (s.vars.items) |v| {
            if (std.mem.eql(u8, v.name, name)) return v;
        }
        return null;
    }

    pub fn findIndexByName(s: *const State, name: []const u8) ?usize {
        for (s.vars.items, 0..) |v, i| {
            if (std.mem.eql(u8, v.name, name)) return i;
        }
        return null;
    }

    pub fn findById(s: *const State, id: u64) ?*ComputedVariable {
        for (s.vars.items) |v| {
            if (v.id == id) return v;
        }
        return null;
    }

    pub fn findByExpr(s: *const State, expr: []const u8, zero_indexed: bool) ?*ComputedVariable {
        const trimmed = std.mem.trim(u8, expr, " \t\r\n");
        for (s.vars.items) |v| {
            if (v.zero_indexed != zero_indexed) continue;
            switch (v.origin) {
                .expr => |e| if (std.mem.eql(u8, e, trimmed)) return v,
                .callable => {},
            }
        }
        return null;
    }

    pub fn laneCount(s: *const State) usize {
        var n: usize = 0;
        for (s.vars.items) |v| if (v.has_lane) {
            n += 1;
        };
        return n;
    }

    pub fn anyScanning(s: *const State, io: Io) bool {
        for (s.vars.items) |v| {
            if (v.task != null or v.isScanning(io)) return true;
        }
        return false;
    }
};

// --------------------------------------------------------------- pure helpers

/// Auto-infer display unit for simple top-level geometry calls:
/// `"Å"` for `d(i, j)`, `"°"` for `a(i, j, k)` or `t(i, j, k, l)`, else `null`.
pub fn inferUnit(raw: []const u8) ?[]const u8 {
    const s = std.mem.trim(u8, raw, " \t\r\n");
    if (s.len < 4 or s[s.len - 1] != ')') return null;
    const kind = s[0];
    const want_args: usize = switch (kind) {
        'd' => 2,
        'a' => 3,
        't' => 4,
        else => return null,
    };
    var open: usize = 1;
    while (open < s.len and (s[open] == ' ' or s[open] == '\t')) open += 1;
    if (open >= s.len or s[open] != '(') return null;

    var depth: usize = 0;
    var commas: usize = 0;
    var has_content = false;
    var in_single = false;
    var in_double = false;
    var escaped = false;
    for (s[open..], open..) |ch, idx| {
        if (escaped) {
            escaped = false;
            continue;
        }
        if (in_single or in_double) {
            if (ch == '\\') {
                escaped = true;
            } else if ((in_single and ch == '\'') or (in_double and ch == '"')) {
                in_single = false;
                in_double = false;
            }
            continue;
        }
        switch (ch) {
            '\'' => in_single = true,
            '"' => in_double = true,
            '(', '[', '{' => depth += 1,
            ')', ']', '}' => {
                if (depth == 0) return null;
                depth -= 1;
                if (depth == 0 and idx != s.len - 1) return null;
            },
            ',' => if (depth == 1) {
                commas += 1;
            },
            ' ', '\t', '\r', '\n' => {},
            else => if (depth == 1) {
                has_content = true;
            },
        }
    }
    if (depth != 0 or !has_content) return null;
    if (commas + 1 != want_args) return null;
    return if (kind == 'd') "Å" else "°";
}

/// Format 2, 3, or 4 selected 0-based atom indices as a 1-based DSL call
/// (`d(i, j)`, `a(i, j, k)`, or `t(i, j, k, l)`). Null if selection size is not 2..4.
pub fn selectionExpr(buf: []u8, sel: []const u32) ?[]const u8 {
    return switch (sel.len) {
        2 => std.fmt.bufPrint(buf, "d({d}, {d})", .{ sel[0] + 1, sel[1] + 1 }) catch null,
        3 => std.fmt.bufPrint(buf, "a({d}, {d}, {d})", .{ sel[0] + 1, sel[1] + 1, sel[2] + 1 }) catch null,
        4 => std.fmt.bufPrint(buf, "t({d}, {d}, {d}, {d})", .{ sel[0] + 1, sel[1] + 1, sel[2] + 1, sel[3] + 1 }) catch null,
        else => null,
    };
}

/// Format `data("<relative_or_canonical>", "<col>")` for clipboard copy in the Data panel.
pub fn formatDataExpr(buf: []u8, doc_path: ?[]const u8, source_path: []const u8, col_name: []const u8) ![]const u8 {
    const shown_path = cv.source_path.formatForDoc(doc_path, source_path);
    var w: Io.Writer = .fixed(buf);
    try w.writeAll("data(");
    try cv.commands.writePyString(&w, shown_path);
    try w.writeAll(", ");
    try cv.commands.writePyString(&w, col_name);
    try w.writeByte(')');
    return w.buffered();
}

// --------------------------------------------------- lifecycle & scanning

pub const AddError = error{
    NoDocument,
    PythonUnavailable,
    EmptyExpression,
    EmptyName,
    DuplicateName,
    OutOfMemory,
};

/// Create a new string-expression computed variable and launch its background scan.
pub fn addExpr(
    app: *App,
    raw_expr: []const u8,
    raw_name: ?[]const u8,
    raw_unit: ?[]const u8,
    plot_lane: bool,
    zero_indexed: bool,
) AddError!*ComputedVariable {
    const trimmed_expr = std.mem.trim(u8, raw_expr, " \t\r\n");
    if (trimmed_expr.len == 0) return error.EmptyExpression;

    const chosen_name = if (raw_name) |n| std.mem.trim(u8, n, " \t\r\n") else trimmed_expr;
    if (chosen_name.len == 0) return error.EmptyName;

    const owned_expr = try app.gpa.dupe(u8, trimmed_expr);
    errdefer app.gpa.free(owned_expr);

    const resolved_unit: ?[]const u8 = if (raw_unit) |u|
        (if (u.len > 0) u else null)
    else
        inferUnit(trimmed_expr);

    return addCommon(app, chosen_name, .{ .expr = owned_expr }, resolved_unit, raw_unit != null, plot_lane, zero_indexed);
}

/// Create a new session-only callable computed variable and launch its background scan.
/// Takes ownership of `fn_obj` on success (caller keeps ownership on error!).
pub fn addCallable(
    app: *App,
    fn_obj: *py_abi.PyObject,
    abi: *const py_abi.Abi,
    raw_name: []const u8,
    raw_unit: ?[]const u8,
    plot_lane: bool,
    zero_indexed: bool,
) AddError!*ComputedVariable {
    const chosen_name = std.mem.trim(u8, raw_name, " \t\r\n");
    if (chosen_name.len == 0) return error.EmptyName;
    const resolved_unit: ?[]const u8 = if (raw_unit) |u| (if (u.len > 0) u else null) else null;
    return addCommon(
        app,
        chosen_name,
        .{ .callable = .{ .fn_obj = fn_obj, .abi = abi } },
        resolved_unit,
        raw_unit != null,
        plot_lane,
        zero_indexed,
    );
}

fn addCommon(
    app: *App,
    name: []const u8,
    origin: Origin,
    unit: ?[]const u8,
    explicit_unit: bool,
    plot_lane: bool,
    zero_indexed: bool,
) AddError!*ComputedVariable {
    const d = &(app.doc orelse return error.NoDocument);
    if (app.computed.findByName(name) != null) return error.DuplicateName;
    if (!console_mod.ensureRuntime(app)) return error.PythonUnavailable;
    const rt = app.console.runtime orelse return error.PythonUnavailable;

    const gpa = app.gpa;
    const n = d.frameCount();

    const owned_name = try gpa.dupe(u8, name);
    errdefer gpa.free(owned_name);
    const owned_unit: ?[]u8 = if (unit) |u| try gpa.dupe(u8, u) else null;
    errdefer if (owned_unit) |u| gpa.free(u);

    const values: []f64 = if (n > 0) try gpa.alloc(f64, n) else &.{};
    errdefer if (values.len > 0) gpa.free(values);
    @memset(values, std.math.nan(f64));

    var stale = try std.DynamicBitSetUnmanaged.initEmpty(gpa, n);
    errdefer stale.deinit(gpa);

    const v = try gpa.create(ComputedVariable);
    errdefer gpa.destroy(v);

    const id = app.computed.next_id;
    app.computed.next_id += 1;
    v.* = .{
        .id = id,
        .name = owned_name,
        .origin = origin,
        .zero_indexed = zero_indexed,
        .unit = owned_unit,
        .explicit_unit = explicit_unit,
        .values = values,
        .stale = stale,
        .state = .pending,
        .has_lane = plot_lane,
    };

    try app.computed.vars.append(gpa, v);
    errdefer _ = app.computed.vars.pop();

    try launchScan(app, rt, v);
    return v;
}

/// Restore a remembered string-expression computed variable in `.pending` state
/// (preserving its unit, lane visibility, dots, height, collapsed state, and fitted scale).
/// Call `startPending(app)` once attached sources and Python are ready.
pub fn restoreExpr(app: *App, saved: cv.recall.ComputedVariable) Allocator.Error!*ComputedVariable {
    const owned_expr = try app.gpa.dupe(u8, saved.expr);
    errdefer app.gpa.free(owned_expr);
    return restoreCommon(app, saved.name, .{ .expr = owned_expr }, saved.unit, saved.zero_indexed, saved.has_lane, saved.points, saved.plot, null);
}

/// Shared restored-variable allocator; takes ownership of `origin` on success (caller keeps on error).
pub fn restoreCommon(
    app: *App,
    name: []const u8,
    origin: Origin,
    unit: ?[]const u8,
    zero_indexed: bool,
    has_lane: bool,
    points: bool,
    saved_plot: cv.recall.Plot,
    place: ?usize,
) Allocator.Error!*ComputedVariable {
    const d = &(app.doc orelse unreachable);
    const gpa = app.gpa;
    const n = d.frameCount();

    const owned_name = try gpa.dupe(u8, name);
    errdefer gpa.free(owned_name);
    const owned_unit: ?[]u8 = if (unit) |u| try gpa.dupe(u8, u) else null;
    errdefer if (owned_unit) |u| gpa.free(u);

    const values: []f64 = if (n > 0) try gpa.alloc(f64, n) else &.{};
    errdefer if (values.len > 0) gpa.free(values);
    @memset(values, std.math.nan(f64));

    var stale = try std.DynamicBitSetUnmanaged.initEmpty(gpa, n);
    errdefer stale.deinit(gpa);

    const v = try gpa.create(ComputedVariable);
    errdefer gpa.destroy(v);

    var slot: cv.layout.Slot = .{};
    slot.resize(saved_plot.height);
    slot.collapsed = saved_plot.collapsed;

    const id = app.computed.next_id;
    app.computed.next_id += 1;
    v.* = .{
        .id = id,
        .name = owned_name,
        .origin = origin,
        .zero_indexed = zero_indexed,
        .unit = owned_unit,
        .explicit_unit = true,
        .values = values,
        .stale = stale,
        .state = .pending,
        .has_lane = has_lane,
        .points = points,
        .fitted = if (saved_plot.fitted) |f| .{ .lo = f[0], .hi = f[1] } else null,
        .slot = slot,
    };

    const idx = @min(place orelse app.computed.vars.items.len, app.computed.vars.items.len);
    try app.computed.vars.insert(gpa, idx, v);
    return v;
}

/// Launch background evaluation for any `.pending` computed variables once
/// attached data sources have finished reading and the Python runtime is available.
pub fn startPending(app: *App) void {
    if (app.doc == null) return;
    if (app.data.reading()) return;
    var has_pending = false;
    for (app.computed.vars.items) |v| {
        if (v.task == null and isPending(v, app.io)) {
            has_pending = true;
            break;
        }
    }
    if (!has_pending) return;
    if (!console_mod.ensureRuntime(app)) return;
    const rt = app.console.runtime orelse return;
    for (app.computed.vars.items) |v| {
        if (v.task != null or !isPending(v, app.io)) continue;
        launchScan(app, rt, v) catch |e| {
            app.fail("Could not evaluate {s}: {t}", .{ v.name, e });
        };
    }
}

fn isPending(v: *ComputedVariable, io: Io) bool {
    v.mutex.lockUncancelable(io);
    defer v.mutex.unlock(io);
    return v.state == .pending;
}

fn launchScan(app: *App, rt: *py.Runtime, v: *ComputedVariable) Allocator.Error!void {
    const d = &(app.doc orelse return);
    const gpa = app.gpa;
    var snap = try scan.ScanSnapshot.capture(
        gpa,
        data_mod.docPath(app),
        d.source,
        &app.session,
        app.data.sources.items,
    );
    errdefer snap.deinit(gpa);

    v.cancel.store(false, .release);
    v.snapshot = snap;
    {
        v.mutex.lockUncancelable(app.io);
        defer v.mutex.unlock(app.io);
        v.state = .scanning;
    }

    const worker_args: WorkerArgs = .{
        .v = v,
        .rt = rt,
        .io = app.io,
        .gpa = gpa,
        .wake_sdl = app.console.use_sdl_wake,
    };
    v.task = app.io.concurrent(scanWorker, .{worker_args}) catch {
        // Fallback: run synchronously on calling thread if concurrent spawn fails.
        var outcome = scanWorker(worker_args);
        defer outcome.deinit(gpa);
        v.applyOutcome(app.io, gpa, &outcome);
        if (v.snapshot) |*s| {
            s.deinit(gpa);
            v.snapshot = null;
        }
        return;
    };
}

const WorkerArgs = struct {
    v: *ComputedVariable,
    rt: *py.Runtime,
    io: Io,
    gpa: Allocator,
    wake_sdl: bool,
};

fn onScalarChunk(ctx_raw: ?*anyopaque, chunk: scan.ScalarChunk) void {
    const args: *const WorkerArgs = @ptrCast(@alignCast(ctx_raw.?));
    const v = args.v;
    {
        v.mutex.lockUncancelable(args.io);
        defer v.mutex.unlock(args.io);
        const start = chunk.start_frame;
        const count = @min(chunk.values.len, v.values.len -| start);
        @memcpy(v.values[start..][0..count], chunk.values[0..count]);
        for (0..count) |k| {
            v.stale.setValue(start + k, chunk.stale[k]);
        }
        const reached = start + count;
        if (reached > v.scanned) v.scanned = reached;
        v.pyramid.update(args.gpa, v.values[0..v.scanned], 0);
        v.version += 1;
    }
    if (args.wake_sdl) console_mod.wakeSdl(null);
}

fn scanWorker(args: WorkerArgs) scan.ScanOutcome {
    const v = args.v;
    defer {
        v.done.set(args.io);
        const sig: ?*cv.Signal = blk: {
            v.mutex.lockUncancelable(args.io);
            defer v.mutex.unlock(args.io);
            const s = v.signal;
            v.signal = null;
            break :blk s;
        };
        if (sig) |s| {
            s.fire(args.io);
            s.release(args.gpa);
        }
        if (args.wake_sdl) console_mod.wakeSdl(null);
    }
    const snap = &(v.snapshot orelse return .cancelled);
    return args.rt.eval(.{ .scan_scalar = .{
        .snapshot = snap,
        .target = v.target(),
        .opts = .{
            .zero_indexed = v.zero_indexed,
            .chunk_size = 256,
            .cancel = &v.cancel,
        },
        .sink = .{
            .ctx = @ptrCast(@constCast(&args)),
            .on_chunk = onScalarChunk,
        },
    } }).scan;
}

/// Remove a computed variable by name, cancelling & joining any active scan first.
pub fn removeByName(app: *App, name: []const u8) error{NotFound}!void {
    const idx = app.computed.findIndexByName(name) orelse return error.NotFound;
    removeAt(app, idx);
}

/// Remove a computed variable by ID (if present).
pub fn removeById(app: *App, id: u64) void {
    for (app.computed.vars.items, 0..) |v, i| {
        if (v.id == id) {
            removeAt(app, i);
            return;
        }
    }
}

fn removeAt(app: *App, idx: usize) void {
    const v = app.computed.vars.orderedRemove(idx);
    if (app.data.axis) |ax| {
        if (ax == .computed and ax.computed == v.id) {
            app.data.axis = null;
        }
    }
    v.deinit(app.io, app.gpa);
}

/// Reap finished background scan futures and apply any queued post-scan frame re-evaluations.
/// Call once per UI frame from `App.update()`.
pub fn update(app: *App) void {
    startPending(app);
    const python_busy = if (app.console.runtime) |rt| rt.isExecutingPython() else false;
    for (app.computed.vars.items) |v| {
        if (!v.collectIfDone(app.io, app.gpa)) continue;

        if (python_busy) continue;
        // Drain any frames edited while scanning or while a Python script held the GIL.
        var to_reeval: std.ArrayList(usize) = .empty;
        defer to_reeval.deinit(app.gpa);
        {
            v.mutex.lockUncancelable(app.io);
            defer v.mutex.unlock(app.io);
            if ((v.state == .done or v.state == .cancelled) and v.pending_reeval.items.len > 0) {
                to_reeval.appendSlice(app.gpa, v.pending_reeval.items) catch {};
                v.pending_reeval.clearRetainingCapacity();
            } else if (v.state == .failed) {
                v.pending_reeval.clearRetainingCapacity();
            }
        }
        for (to_reeval.items) |frame_idx| {
            reevaluateOne(app, v, frame_idx);
        }
    }
}

/// Immediately re-evaluate all active computed variables on 0-based `frame_index`
/// after a geometry edit, undo, redo, or revert.
pub fn reevaluateFrame(app: *App, frame_index: usize) void {
    if (app.computed.vars.items.len == 0) return;
    const d = &(app.doc orelse return);
    if (frame_index >= d.frameCount()) return;
    const rt = app.console.runtime orelse return;
    // Never block the UI thread on the GIL if a user script is actively executing Python.
    if (rt.isExecutingPython()) {
        for (app.computed.vars.items) |v| {
            v.mutex.lockUncancelable(app.io);
            defer v.mutex.unlock(app.io);
            if (v.state == .done or v.state == .scanning or v.state == .cancelled) {
                v.pending_reeval.append(app.gpa, frame_index) catch {};
            }
        }
        return;
    }

    var snap = scan.ScanSnapshot.captureSingleFrame(
        app.gpa,
        data_mod.docPath(app),
        d.source,
        frame_index,
        &app.session,
        app.data.sources.items,
    ) catch return;
    defer snap.deinit(app.gpa);

    for (app.computed.vars.items) |v| {
        const action: enum { skip, queue, eval } = blk: {
            v.mutex.lockUncancelable(app.io);
            defer v.mutex.unlock(app.io);
            switch (v.state) {
                .pending => break :blk .skip,
                .done => break :blk .eval,
                .scanning => {
                    if (frame_index < v.scanned) {
                        break :blk .eval;
                    } else {
                        v.pending_reeval.append(app.gpa, frame_index) catch {};
                        break :blk .queue;
                    }
                },
                .cancelled => {
                    if (frame_index < v.scanned) break :blk .eval else break :blk .skip;
                },
                .failed => break :blk .skip,
            }
        };
        if (action != .eval) continue;
        evalSingleWithSnapshot(app.io, app.gpa, rt, &snap, v, frame_index);
    }
}

fn reevaluateOne(app: *App, v: *ComputedVariable, frame_index: usize) void {
    const d = &(app.doc orelse return);
    if (frame_index >= d.frameCount()) return;
    const rt = app.console.runtime orelse return;
    var snap = scan.ScanSnapshot.captureSingleFrame(
        app.gpa,
        data_mod.docPath(app),
        d.source,
        frame_index,
        &app.session,
        app.data.sources.items,
    ) catch return;
    defer snap.deinit(app.gpa);
    evalSingleWithSnapshot(app.io, app.gpa, rt, &snap, v, frame_index);
}

fn evalSingleWithSnapshot(
    io: Io,
    gpa: Allocator,
    rt: *py.Runtime,
    snap: *const scan.ScanSnapshot,
    v: *ComputedVariable,
    frame_index: usize,
) void {
    var res = rt.eval(.{ .scalar_frame = .{
        .snapshot = snap,
        .target = v.target(),
        .frame_index = frame_index,
        .zero_indexed = v.zero_indexed,
    } }).scalar;
    defer res.deinit(gpa);

    v.mutex.lockUncancelable(io);
    defer v.mutex.unlock(io);
    if (frame_index >= v.values.len) return;
    switch (res) {
        .ok => |sample| {
            v.values[frame_index] = sample.value;
            v.stale.setValue(frame_index, sample.stale);
        },
        .failed => {
            v.values[frame_index] = std.math.nan(f64);
            v.stale.setValue(frame_index, false);
        },
    }
    if (frame_index < v.scanned) {
        v.pyramid.updateAt(v.values[0..v.scanned], frame_index);
    }
    v.version += 1;
}

// --------------------------------------------------- queries & axis helpers

pub fn sampleAt(app: *const App, v: *ComputedVariable, frame_index: usize) Sample {
    v.mutex.lockUncancelable(app.io);
    defer v.mutex.unlock(app.io);
    if (frame_index >= v.scanned or frame_index >= v.values.len) return .{ .value = null, .stale = false };
    const val = v.values[frame_index];
    return .{
        .value = if (std.math.isFinite(val)) val else null,
        .stale = v.stale.isSet(frame_index),
    };
}

/// Owned copy of all per-frame values (`NaN` for missing/uncomputed).
pub fn copyValues(app: *const App, gpa: Allocator, v: *ComputedVariable) Allocator.Error![]f64 {
    v.mutex.lockUncancelable(app.io);
    defer v.mutex.unlock(app.io);
    return gpa.dupe(f64, v.values);
}

pub fn scaleOf(app: *const App, v: *ComputedVariable) ?Scale {
    if (v.fitted) |s| return s;
    v.mutex.lockUncancelable(app.io);
    defer v.mutex.unlock(app.io);
    const r = v.pyramid.range(v.values[0..v.scanned], 0, v.scanned);
    return if (r.known()) .{ .lo = r.lo, .hi = r.hi } else null;
}

pub fn scaleInView(app: *const App, v: *ComputedVariable) ?Scale {
    v.mutex.lockUncancelable(app.io);
    defer v.mutex.unlock(app.io);
    const rows = app.timeline.axis(0, 1).rows(each_frame, v.scanned);
    if (rows[1] <= rows[0]) return null;
    const r = v.pyramid.range(v.values[0..v.scanned], rows[0], rows[1]);
    return if (r.known()) .{ .lo = r.lo, .hi = r.hi } else null;
}

pub fn axisRefusal(app: *const App, v: *ComputedVariable, frames: usize) ?cv.axis.Refusal {
    v.mutex.lockUncancelable(app.io);
    defer v.mutex.unlock(app.io);
    if (v.state == .scanning or v.state == .pending) return .reading;
    if (v.state != .done) return .few;
    return cv.axis.Coordinate.refusal(v.values[0..v.scanned], each_frame, frames);
}

// --------------------------------------------------- one-click Plot helper

/// One-click Plot for 2, 3, or 4 selected atoms in the measurement bar.
/// If a computed variable with that exact expression already exists, turns on
/// its lane without duplicating or erroring.
pub fn plotSelection(app: *App) void {
    const sel = app.selected();
    var buf: [64]u8 = undefined;
    const expr = selectionExpr(&buf, sel) orelse return;
    if (app.computed.findByExpr(expr, false)) |v| {
        if (!v.has_lane) {
            dispatch_mod.ui(app, .{ .variable_lane = .{ .name = v.name, .on = true } });
        }
        return;
    }
    if (!console_mod.ensureRuntime(app)) {
        app.refuse("Python 3.9+ is needed to plot computed variables (open Console to configure)", .{});
        app.data.show_panel = true;
        return;
    }
    dispatch_mod.ui(app, .{ .add_variable = .{ .expr = expr } });
}

// --------------------------------------------------------- timeline drawing

const DynamicStale = struct {
    stale: *const std.DynamicBitSetUnmanaged,

    pub fn isEdited(s: DynamicStale, frame: usize) bool {
        if (frame >= s.stale.bit_length) return false;
        return s.stale.isSet(frame);
    }
};

/// Draw one computed variable lane in the timeline stack.
pub fn drawLane(
    app: *App,
    dl: *c.ImDrawList,
    v: *ComputedVariable,
    color_idx: usize,
    axis: plot.Axis,
    top: f32,
    h: f32,
    head: f64,
) void {
    const n = app.doc.?.frameCount();
    const label_col = c.igGetColorU32_Col(c.ImGuiCol_TextDisabled, 1);
    c.ImDrawList_AddLine(dl, ui.v2(axis.x0, top), ui.v2(axis.x0 + axis.width, top), c.igGetColorU32_Col(c.ImGuiCol_Border, 1), 1, 0);

    c.igPushID_Ptr(v);
    defer c.igPopID();

    v.mutex.lockUncancelable(app.io);
    defer v.mutex.unlock(app.io);

    const vals = v.values[0..v.scanned];
    const whole = v.pyramid.range(vals, 0, vals.len);
    const short_name = lanes.cut(v.name, 60);
    var buf: [384]u8 = undefined;

    if (v.slot.collapsed) {
        const label = ui.printZ(&buf, "{s}{s}{s}{s}", .{
            short_name,
            if (v.unit != null) " (" else "",
            lanes.cut(v.unit orelse "", 20),
            if (v.unit != null) ")" else "",
        }) catch "";
        ui.plotLabel(dl, axis.x0 + 6, top + 3, label_col, label);
    } else draw: {
        if (!whole.known()) {
            var pbuf: [32]u8 = undefined;
            const status: []const u8 = switch (v.state) {
                .pending => if (app.console.init_error != null) "waiting for Python" else "waiting for data...",
                .scanning => std.fmt.bufPrint(&pbuf, "scanning {d}%...", .{if (n > 0) v.scanned * 100 / n else 0}) catch "scanning...",
                .failed => |msg| lanes.cut(msg orelse "Scan failed", 120),
                .cancelled => "cancelled",
                .done => "no values",
            };
            const label = ui.printZ(&buf, "{s}  {s}", .{ short_name, status }) catch "";
            ui.plotLabel(dl, axis.x0 + 6, top + 3, label_col, label);
            break :draw;
        }
        const scale: Scale = v.fitted orelse .{ .lo = whole.lo, .hi = whole.hi };
        plot.valueAxis(dl, scale, axis, top, h);
        c.ImDrawList_PushClipRect(dl, ui.v2(axis.x0 - 4, top), ui.v2(axis.x0 + axis.width + 4, top + h), true);
        lanes.curve(
            dl,
            v.points,
            v.state != .scanning and v.state != .pending,
            vals,
            &v.pyramid,
            each_frame,
            scale,
            axis,
            n,
            top,
            h,
            4,
            lanes.color(app, color_idx),
            DynamicStale{ .stale = &v.stale },
        );
        c.ImDrawList_PopClipRect(dl);

        var status_buf: [160]u8 = undefined;
        const status: []const u8 = switch (v.state) {
            .pending => "",
            .scanning => std.fmt.bufPrint(&status_buf, "  scanning {d}%", .{if (n > 0) v.scanned * 100 / n else 0}) catch "",
            .failed => |msg| std.fmt.bufPrint(&status_buf, "  error: {s}", .{lanes.cut(msg orelse "Scan failed", 100)}) catch "",
            .cancelled => "  cancelled",
            .done => "",
        };
        const label = ui.printZ(&buf, "{s}{s}{s}{s}{s}{s}", .{
            short_name,
            if (v.unit != null) " (" else "",
            lanes.cut(v.unit orelse "", 20),
            if (v.unit != null) ")" else "",
            if (v.fitted != null) "  fitted" else "",
            status,
        }) catch "";
        ui.plotLabel(dl, axis.x0 + 6, top + 3, label_col, label);

        const marked = plot.markedRange(app);
        const find_active = app.find.isActive();
        if ((marked != null or find_active) and h > c.igGetFontSize() * 3) {
            const over: cv.pyramid.Range = if (find_active)
                find_mod.rangeOverMatchesPerFrame(app.find.matches.items(), marked, vals)
            else blk: {
                const r = marked.?;
                const end = @min(r[1] + 1, vals.len);
                break :blk if (r[0] < end) v.pyramid.range(vals, r[0], end) else .{};
            };
            find_mod.drawLaneStatsNote(dl, axis.x0 + 6, top + c.igGetFontSize() * 1.3, label_col, marked, find_active, over);
        }
    }

    // Playhead value box (and dynamic stale indicator).
    const row = each_frame.rowAt(head, vals.len);
    const val: ?f64 = if (row) |r| (if (std.math.isFinite(vals[r])) vals[r] else null) else null;
    ui.valueBox("##value", axis.x0 + axis.width - 4, top + 2, val);
    if (row) |r| if (r < v.stale.bit_length and v.stale.isSet(r)) {
        lanes.staleNote(dl, axis.x0 + axis.width - 4, top + 2, val);
    };
}

// ------------------------------------------------------- Data panel section

/// Draw the Computed variables section inside the Data panel.
pub fn dataPanelSection(app: *App) void {
    const s = &app.computed;
    const open = c.igTreeNodeEx_Str("Computed###computed_section", c.ImGuiTreeNodeFlags_DefaultOpen | c.ImGuiTreeNodeFlags_Framed);
    if (!open) return;
    defer c.igTreePop();

    const fs = c.igGetFontSize();
    if (!console_mod.ensureRuntime(app)) {
        ui.textWrapped("Python 3.9+ is required for computed variables.", .{});
        if (app.console.init_error) |msg| {
            ui.textDisabled("{s}", .{msg});
        }
        if (c.igSmallButton("Open Console...")) {
            app.console.show = true;
        }
        return;
    }

    // Add-variable form: expression input, optional name, Add + Insert selection.
    if (s.refocus_expr) {
        c.igSetKeyboardFocusHere(0);
        s.refocus_expr = false;
    }
    c.igSetNextItemWidth(-1);
    const expr_enter = c.igInputTextWithHint(
        "##comp_expr",
        "Expression, e.g. d(1, 2) or a(1, 2, 3)",
        &s.expr_buf,
        s.expr_buf.len,
        c.ImGuiInputTextFlags_EnterReturnsTrue,
        null,
        null,
    );
    ui.tooltip("Python expression per frame: d(i,j), a(i,j,k), t(i,j,k,l), energy, frame, data(\"file\", \"col\"), plus Console globals.");

    c.igSetNextItemWidth(-1);
    const name_enter = c.igInputTextWithHint(
        "##comp_name",
        "Name (optional, defaults to expression)",
        &s.name_buf,
        s.name_buf.len,
        c.ImGuiInputTextFlags_EnterReturnsTrue,
        null,
        null,
    );

    const add_clicked = c.igSmallButton("Add");
    const sel = app.selected();
    var sel_buf: [64]u8 = undefined;
    const sel_expr = selectionExpr(&sel_buf, sel);
    c.igSameLine(0, -1);
    c.igBeginDisabled(sel_expr == null);
    if (c.igSmallButton("Insert selection")) {
        if (sel_expr) |se| {
            appendToBuf(&s.expr_buf, se);
            s.refocus_expr = true;
        }
    }
    c.igEndDisabled();
    if (c.igIsItemHovered(c.ImGuiHoveredFlags_AllowWhenDisabled)) {
        ui.tooltip(if (sel_expr != null)
            "Insert d(), a(), or t() for the currently selected atoms."
        else
            "Select 2 to 4 atoms in the viewport to insert d(), a(), or t().");
    }

    if (expr_enter or name_enter or add_clicked) {
        const expr = std.mem.trim(u8, std.mem.sliceTo(&s.expr_buf, 0), " \t\r\n");
        const name = std.mem.trim(u8, std.mem.sliceTo(&s.name_buf, 0), " \t\r\n");
        if (expr.len == 0) {
            s.setInputError(app.gpa, "Enter a Python expression first.");
        } else {
            const cmd: cv.commands.Command = .{ .add_variable = .{
                .expr = expr,
                .name = if (name.len > 0) name else null,
            } };
            var rep = dispatch_mod.exec(app, cmd, .ui);
            defer rep.deinit(app.gpa);
            switch (rep) {
                .ok => {
                    dispatch_mod.echo(app, cmd, false);
                    s.expr_buf[0] = 0;
                    s.name_buf[0] = 0;
                    s.setInputError(app.gpa, null);
                },
                .err => |e| {
                    s.setInputError(app.gpa, e.message);
                },
            }
        }
    }

    if (s.input_error) |msg| {
        const err_col = if (app.style.theme == .light) ui.rgba(0.75, 0.10, 0.10, 1) else ui.rgba(1.0, 0.50, 0.45, 1);
        c.igPushStyleColor_U32(c.ImGuiCol_Text, err_col);
        ui.textWrapped("{s}", .{msg});
        c.igPopStyleColor(1);
    }

    if (s.vars.items.len == 0) return;
    c.igSeparator();

    const n = if (app.doc) |d| d.frameCount() else 0;
    var remove_idx: ?usize = null;
    for (s.vars.items, 0..) |v, idx| {
        c.igPushID_Ptr(v);
        defer c.igPopID();

        var lbl_buf: [256]u8 = undefined;
        const label = (if (v.unit) |u|
            ui.printZ(&lbl_buf, "{s} ({s})", .{ lanes.cut(v.name, 80), lanes.cut(u, 20) })
        else
            ui.printZ(&lbl_buf, "{s}", .{lanes.cut(v.name, 80)})) catch "?";

        var on = v.has_lane;
        if (c.igCheckbox(label.ptr, &on)) {
            dispatch_mod.ui(app, .{ .variable_lane = .{ .name = v.name, .on = on } });
        }
        switch (v.origin) {
            .expr => |e| {
                var tip_buf: [256]u8 = undefined;
                ui.tooltip(ui.printZ(&tip_buf, "Expression: {s}", .{lanes.cut(e, 200)}) catch "");
            },
            .callable => ui.tooltip("Python callable (session-only)"),
        }
        if (v.has_lane) {
            c.igSameLine(0, fs);
            var dots = v.points;
            if (c.igCheckbox("dots##switch", &dots)) {
                dispatch_mod.ui(app, .{ .variable_dots = .{ .name = v.name, .on = dots } });
            }
        }
        c.igSameLine(0, fs * 0.6);
        if (c.igSmallButton("Remove")) remove_idx = idx;

        // Progress + Stop, or inline scan error / cancelled state.
        v.mutex.lockUncancelable(app.io);
        const st = v.state;
        const scanned = v.scanned;
        v.mutex.unlock(app.io);

        switch (st) {
            .pending => {
                ui.textDisabled("  waiting...", .{});
            },
            .scanning => {
                const pct = if (n > 0) scanned * 100 / n else 0;
                ui.textDisabled("  scanning {d}%", .{pct});
                c.igSameLine(0, fs * 0.5);
                if (c.igSmallButton("Stop")) v.requestCancel();
            },
            .failed => |msg| {
                const err_col = if (app.style.theme == .light) ui.rgba(0.75, 0.10, 0.10, 1) else ui.rgba(1.0, 0.50, 0.45, 1);
                c.igPushStyleColor_U32(c.ImGuiCol_Text, err_col);
                ui.textWrapped("  {s}", .{msg orelse "Scan failed"});
                c.igPopStyleColor(1);
            },
            .cancelled => {
                ui.textDisabled("  stopped at {d}/{d}", .{ scanned, n });
            },
            .done => {},
        }
    }

    if (remove_idx) |i| {
        const v = s.vars.items[i];
        if (app.gpa.dupe(u8, v.name)) |name_copy| {
            defer app.gpa.free(name_copy);
            dispatch_mod.ui(app, .{ .remove_variable = .{ .name = name_copy } });
        } else |_| {}
    }
}

fn appendToBuf(buf: []u8, text: []const u8) void {
    var cur_len = std.mem.sliceTo(buf, 0).len;
    const need_space = cur_len > 0 and buf[cur_len - 1] != ' ' and buf[cur_len - 1] != '(' and buf[cur_len - 1] != '\t';
    if (need_space and cur_len + 1 < buf.len) {
        buf[cur_len] = ' ';
        cur_len += 1;
    }
    const avail = (buf.len - 1) -| cur_len;
    const take = @min(text.len, avail);
    @memcpy(buf[cur_len..][0..take], text[0..take]);
    buf[cur_len + take] = 0;
}

// ---------------------------------------------------------------- unit tests

const testing = std.testing;

test "inferUnit infers Å for simple d(...) and ° for simple a(...)/t(...) only" {
    try testing.expectEqualStrings("Å", inferUnit("d(1, 2)").?);
    try testing.expectEqualStrings("Å", inferUnit("  d( 10 , 20 )  ").?);
    try testing.expectEqualStrings("°", inferUnit("a(1, 2, 3)").?);
    try testing.expectEqualStrings("°", inferUnit("t(1, 2, 3, 4)").?);

    // Compound, mismatched arg count, or other calls do not get auto-inferred units.
    try testing.expectEqual(@as(?[]const u8, null), inferUnit("d(1, 2) - d(1, 3)"));
    try testing.expectEqual(@as(?[]const u8, null), inferUnit("d(1, 2) / d(3, 4)"));
    try testing.expectEqual(@as(?[]const u8, null), inferUnit("abs(t(1, 2, 3, 4))"));
    try testing.expectEqual(@as(?[]const u8, null), inferUnit("energy"));
    try testing.expectEqual(@as(?[]const u8, null), inferUnit("data('COLVAR', 'cv1')"));
    try testing.expectEqual(@as(?[]const u8, null), inferUnit("d(1)"));
    try testing.expectEqual(@as(?[]const u8, null), inferUnit("d(1, 2, 3)"));
    try testing.expectEqual(@as(?[]const u8, null), inferUnit("a(1, 2)"));
    try testing.expectEqual(@as(?[]const u8, null), inferUnit("t(1, 2, 3)"));
    try testing.expectEqual(@as(?[]const u8, null), inferUnit("dist(1, 2)"));
    try testing.expectEqual(@as(?[]const u8, null), inferUnit(""));
}

test "selectionExpr formats 2, 3, and 4 selected atoms as 1-based DSL calls" {
    var buf: [64]u8 = undefined;
    try testing.expectEqual(@as(?[]const u8, null), selectionExpr(&buf, &.{}));
    try testing.expectEqual(@as(?[]const u8, null), selectionExpr(&buf, &.{0}));
    try testing.expectEqualStrings("d(1, 5)", selectionExpr(&buf, &.{ 0, 4 }).?);
    try testing.expectEqualStrings("a(1, 2, 3)", selectionExpr(&buf, &.{ 0, 1, 2 }).?);
    try testing.expectEqualStrings("t(2, 4, 6, 8)", selectionExpr(&buf, &.{ 1, 3, 5, 7 }).?);
    try testing.expectEqual(@as(?[]const u8, null), selectionExpr(&buf, &.{ 0, 1, 2, 3, 4 }));
}

test "formatDataExpr uses document-relative path when inside doc dir and canonical otherwise" {
    var buf: [256]u8 = undefined;
    try testing.expectEqualStrings(
        "data(\"COLVAR\", \"cv1\")",
        try formatDataExpr(&buf, "/sim/run.xyz", "/sim/COLVAR", "cv1"),
    );
    try testing.expectEqualStrings(
        "data(\"sub/COLVAR\", \"metad.bias\")",
        try formatDataExpr(&buf, "/sim/run.xyz", "/sim/sub/COLVAR", "metad.bias"),
    );
    try testing.expectEqualStrings(
        "data(\"/outside/OTHER\", \"x\")",
        try formatDataExpr(&buf, "/sim/run.xyz", "/outside/OTHER", "x"),
    );
    try testing.expectEqualStrings(
        "data(\"/sim/COLVAR\", \"x\")",
        try formatDataExpr(&buf, null, "/sim/COLVAR", "x"),
    );
}
