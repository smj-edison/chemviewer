//! Worker-side lightweight CPython `Frame` object and chunked embedded Python DSL
//! scanner for D37 (Computed variables & Find frames).
//!
//! Architecture:
//! - `ScanSnapshot` captures read-only trajectory/edit/attached-data state on the UI
//!   thread once before scanning; scanning itself performs zero UI round-trips and
//!   never blocks on UI locks.
//! - One lightweight Python `_CvFrame` object (backed by a `PyCapsule` + 100% CPython
//!   3.9+ Stable ABI C methods) is reused across all frames of a scan; its capsule is
//!   repointed to a permanent inactive sentinel on teardown so stashing `f` cannot UAF.
//! - String expressions compile once via `Py_CompileString(..., Py_eval_input)` and
//!   evaluate against `_CvFrameGlobals(user_ns, f)`, keeping `energy`/`positions`/
//!   `numbers`/`cell`/`pbc` completely lazy (respecting short-circuit `and`/`or`) and
//!   never mutating Console globals.
const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const cv = @import("chemviewer");
const abi_mod = @import("abi.zig");
const Abi = abi_mod.Abi;
const PyObject = abi_mod.PyObject;
const PyMethodDef = abi_mod.PyMethodDef;
const Py_ssize_t = abi_mod.Py_ssize_t;

/// Python environment references borrowed from `Runtime` while the GIL is held.
pub const ScanEnv = struct {
    abi: *const Abi,
    /// Console user namespace dict (`_cv_user_ns`).
    user_ns: *PyObject,
    /// Helper `_CvFrame` class.
    frame_cls: *PyObject,
    /// Helper `_CvFrameGlobals` dict subclass.
    globals_cls: *PyObject,
};

pub const AttachedColumnSnapshot = struct {
    name: []u8,
    values: []f64,

    pub fn deinit(c: *AttachedColumnSnapshot, gpa: Allocator) void {
        gpa.free(c.name);
        gpa.free(c.values);
    }
};

pub const AttachedSourceSnapshot = struct {
    /// Canonical path of the attached source (same as `Attached.path`).
    path: []u8,
    alignment: cv.alignment.Alignment,
    rows: usize,
    columns: []AttachedColumnSnapshot,

    pub fn deinit(s: *AttachedSourceSnapshot, gpa: Allocator) void {
        gpa.free(s.path);
        for (s.columns) |*c| c.deinit(gpa);
        gpa.free(s.columns);
    }

    pub fn findColumn(s: *const AttachedSourceSnapshot, name: []const u8) ?*const AttachedColumnSnapshot {
        for (s.columns) |*c| {
            if (std.mem.eql(u8, c.name, name)) return c;
        }
        return null;
    }

    /// Aligned sample value at 0-based `frame_index`, or `null` if before the first row / empty.
    pub fn valueAt(s: *const AttachedSourceSnapshot, col: *const AttachedColumnSnapshot, frame_index: usize) ?f64 {
        const row = s.alignment.rowAt(@floatFromInt(frame_index), s.rows) orelse return null;
        if (row >= col.values.len) return null;
        return col.values[row];
    }
};

pub const EditedFrame = struct {
    frame: cv.Frame,
    file_energy: ?f64,

    pub fn deinit(e: *EditedFrame, gpa: Allocator) void {
        e.frame.deinit(gpa);
    }
};

/// Read-only snapshot captured on the UI thread for off-thread worker scanning.
/// `source` is borrowed and must outlive any scan using this snapshot.
pub const ScanSnapshot = struct {
    /// Canonical absolute path of the open document on disk, or null if unsaved/pasted.
    doc_path: ?[]u8,
    /// Borrowed thread-safe trajectory source.
    source: *const cv.source.Source,
    frame_count: usize,
    /// Cloned edited-frame overrides keyed by 0-based frame index.
    edited: std.AutoHashMapUnmanaged(usize, EditedFrame) = .empty,
    /// Cloned attached-data sources (path, alignment, columns).
    data_sources: []AttachedSourceSnapshot = &.{},
    /// Optional snapshot of already-scanned frame energies (`NaN` = missing).
    cached_energies: []f64 = &.{},

    /// Capture already-scanned energies from `stream` so `energy` expressions
    /// avoid re-reading frame headers from disk.
    pub fn captureEnergies(s: *ScanSnapshot, gpa: Allocator, stream: *const cv.stream.FrameStream) Allocator.Error!void {
        if (s.cached_energies.len > 0) gpa.free(s.cached_energies);
        s.cached_energies = try stream.copyScannedEnergies(gpa);
    }

    /// Capture a full snapshot of the open trajectory, all currently edited frames,
    /// and all attached data sources (briefly locking each attached source).
    pub fn capture(
        gpa: Allocator,
        doc_path: ?[]const u8,
        source: *const cv.source.Source,
        session: *const cv.edit.EditSession,
        attached: []const *cv.attached.Attached,
    ) Allocator.Error!ScanSnapshot {
        const owned_doc = if (doc_path) |p| try gpa.dupe(u8, p) else null;
        errdefer if (owned_doc) |p| gpa.free(p);

        const frame_count = source.frameCount();

        var edited: std.AutoHashMapUnmanaged(usize, EditedFrame) = .empty;
        errdefer {
            var it = edited.valueIterator();
            while (it.next()) |e| e.deinit(gpa);
            edited.deinit(gpa);
        }
        const entries = try session.cloneEdited(gpa);
        defer gpa.free(entries);
        var moved: usize = 0;
        errdefer for (entries[moved..]) |*e| e.frame.deinit(gpa);
        try edited.ensureTotalCapacity(gpa, @intCast(entries.len));
        for (entries) |entry| {
            edited.putAssumeCapacity(entry.index, .{
                .frame = entry.frame,
                .file_energy = entry.file_energy,
            });
            moved += 1;
        }

        const data_sources = try captureAttached(gpa, frame_count, attached);
        return .{
            .doc_path = owned_doc,
            .source = source,
            .frame_count = frame_count,
            .edited = edited,
            .data_sources = data_sources,
        };
    }

    /// Capture a lightweight snapshot for re-evaluating a single 0-based `frame_index`
    /// (clones only `frame_index`'s edited override if edited).
    pub fn captureSingleFrame(
        gpa: Allocator,
        doc_path: ?[]const u8,
        source: *const cv.source.Source,
        frame_index: usize,
        session: *const cv.edit.EditSession,
        attached: []const *cv.attached.Attached,
    ) Allocator.Error!ScanSnapshot {
        const owned_doc = if (doc_path) |p| try gpa.dupe(u8, p) else null;
        errdefer if (owned_doc) |p| gpa.free(p);

        const frame_count = source.frameCount();

        var edited: std.AutoHashMapUnmanaged(usize, EditedFrame) = .empty;
        errdefer {
            var it = edited.valueIterator();
            while (it.next()) |e| e.deinit(gpa);
            edited.deinit(gpa);
        }
        if (session.isEdited(frame_index)) {
            if (session.current(frame_index)) |cur| {
                var cloned = try cur.clone(gpa);
                errdefer cloned.deinit(gpa);
                try edited.put(gpa, frame_index, .{
                    .frame = cloned,
                    .file_energy = session.fileEnergy(frame_index),
                });
            }
        }

        const data_sources = try captureAttached(gpa, frame_count, attached);
        return .{
            .doc_path = owned_doc,
            .source = source,
            .frame_count = frame_count,
            .edited = edited,
            .data_sources = data_sources,
        };
    }

    fn captureAttached(
        gpa: Allocator,
        frame_count: usize,
        attached: []const *cv.attached.Attached,
    ) Allocator.Error![]AttachedSourceSnapshot {
        if (attached.len == 0) return &.{};
        const out = try gpa.alloc(AttachedSourceSnapshot, attached.len);
        var filled: usize = 0;
        errdefer {
            for (out[0..filled]) |*s| s.deinit(gpa);
            gpa.free(out);
        }
        for (attached, 0..) |a, i| {
            a.lock();
            defer a.unlock();
            const path = try gpa.dupe(u8, a.path);
            errdefer gpa.free(path);
            const al = a.aligned(frame_count);
            const rows = a.table.rows;
            const cols = try gpa.alloc(AttachedColumnSnapshot, a.table.columns.len);
            var col_filled: usize = 0;
            errdefer {
                for (cols[0..col_filled]) |*c| c.deinit(gpa);
                gpa.free(cols);
            }
            for (a.table.columns, 0..) |*col, k| {
                const name = try gpa.dupe(u8, col.name);
                errdefer gpa.free(name);
                const take = @min(rows, col.values.items.len);
                const vals = try gpa.dupe(f64, col.values.items[0..take]);
                cols[k] = .{ .name = name, .values = vals };
                col_filled = k + 1;
            }
            out[i] = .{
                .path = path,
                .alignment = al,
                .rows = rows,
                .columns = cols,
            };
            filled = i + 1;
        }
        return out;
    }

    pub fn deinit(s: *ScanSnapshot, gpa: Allocator) void {
        if (s.doc_path) |p| gpa.free(p);
        var it = s.edited.valueIterator();
        while (it.next()) |e| e.deinit(gpa);
        s.edited.deinit(gpa);
        for (s.data_sources) |*ds| ds.deinit(gpa);
        if (s.data_sources.len > 0) gpa.free(s.data_sources);
        if (s.cached_energies.len > 0) gpa.free(s.cached_energies);
        s.* = undefined;
    }
};

pub const Target = union(enum) {
    /// Python expression string compiled once with `Py_eval_input`.
    expr: []const u8,
    /// Borrowed reference to a Python callable `fn(f)`.
    callable: *PyObject,
};

pub const ScanOptions = struct {
    /// Inclusive 0-based start frame (clamped to `snapshot.frame_count`).
    start_frame: usize = 0,
    /// Exclusive 0-based end frame (null = `snapshot.frame_count`).
    end_frame: ?usize = null,
    /// Default false = 1-based (`d`, `a`, `t`, `frame`); true = 0-based.
    zero_indexed: bool = false,
    /// Number of frames batched per chunk callback.
    chunk_size: usize = 256,
    /// Optional atomic cancellation flag checked before every frame.
    cancel: ?*const std.atomic.Value(bool) = null,
    /// Optional secondary cancellation flag (e.g. `Runtime` shutdown).
    secondary_cancel: ?*const std.atomic.Value(bool) = null,
};

pub const ScanFailure = struct {
    /// 0-based frame index where a runtime exception occurred, or `null` for
    /// pre-scan errors (such as `SyntaxError` compiling an expression).
    frame_index: ?usize,
    /// Formatted error string (e.g. "ZeroDivisionError: division by zero").
    message: []const u8,
    /// True if `message` is heap-allocated and must be freed in `deinit`.
    owned: bool = true,

    pub fn static(frame_index: ?usize, msg: []const u8) ScanFailure {
        return .{ .frame_index = frame_index, .message = msg, .owned = false };
    }

    pub fn deinit(f: *ScanFailure, gpa: Allocator) void {
        if (f.owned) gpa.free(f.message);
        f.* = undefined;
    }

    /// Format as user-facing error text (`"Frame N: <message>"` with 1-based N,
    /// or `"<message>"` when `frame_index == null`).
    pub fn formatUser(f: *const ScanFailure, gpa: Allocator) Allocator.Error![]u8 {
        if (f.frame_index) |idx| {
            return std.fmt.allocPrint(gpa, "Frame {d}: {s}", .{ idx + 1, f.message });
        }
        return gpa.dupe(u8, f.message);
    }
};

pub const ScanOutcome = union(enum) {
    done,
    cancelled,
    failed: ScanFailure,

    pub fn deinit(o: *ScanOutcome, gpa: Allocator) void {
        switch (o.*) {
            .failed => |*f| f.deinit(gpa),
            .done, .cancelled => {},
        }
        o.* = .done;
    }
};

pub const ScalarChunk = struct {
    start_frame: usize,
    values: []const f64,
    stale: []const bool,
};

pub const BoolChunk = struct {
    start_frame: usize,
    end_frame: usize,
    matches: []const usize,
};

pub const ScalarSample = struct {
    value: f64,
    stale: bool,
};

pub const BoolSample = struct {
    matched: bool,
    stale: bool,
};

pub const ScalarEvalResult = union(enum) {
    ok: ScalarSample,
    failed: ScanFailure,

    pub fn deinit(r: *ScalarEvalResult, gpa: Allocator) void {
        if (r.* == .failed) r.failed.deinit(gpa);
    }
};

pub const BoolEvalResult = union(enum) {
    ok: BoolSample,
    failed: ScanFailure,

    pub fn deinit(r: *BoolEvalResult, gpa: Allocator) void {
        if (r.* == .failed) r.failed.deinit(gpa);
    }
};

pub const ScalarSink = struct {
    ctx: ?*anyopaque = null,
    on_chunk: *const fn (ctx: ?*anyopaque, chunk: ScalarChunk) void,
};

pub const BoolSink = struct {
    ctx: ?*anyopaque = null,
    on_chunk: *const fn (ctx: ?*anyopaque, chunk: BoolChunk) void,
};

// ----------------------------------------- CPython _CvFrame capsule & methods

const frame_capsule_name: [:0]const u8 = "chemviewer.frame";

const FrameEval = struct {
    /// Lazily loaded for streamed sources (`.xyz`, `.traj`); immediately populated
    /// for `.memory` and edited frames.
    frame: ?cv.Frame = null,
    frame_owned: bool = false,
    frame_index: usize,
    is_edited: bool,
    file_energy: ?f64,
    energy_loaded: bool = false,
    cached_energy: ?f64 = null,
    touched_stale: bool = false,

    fn init(snapshot: *const ScanSnapshot, frame_index: usize) FrameEval {
        if (snapshot.edited.get(frame_index)) |ed| {
            return .{
                .frame = ed.frame,
                .frame_owned = false,
                .frame_index = frame_index,
                .is_edited = true,
                .file_energy = ed.file_energy,
                .energy_loaded = true,
                .cached_energy = ed.file_energy,
            };
        }
        return switch (snapshot.source.*) {
            .memory => |frames| blk: {
                const f = frames[frame_index];
                break :blk .{
                    .frame = f,
                    .frame_owned = false,
                    .frame_index = frame_index,
                    .is_edited = false,
                    .file_energy = f.energy,
                    .energy_loaded = true,
                    .cached_energy = f.energy,
                };
            },
            .xyz, .traj => .{
                .frame = null,
                .frame_owned = false,
                .frame_index = frame_index,
                .is_edited = false,
                .file_energy = null,
            },
        };
    }

    fn deinit(e: *FrameEval, gpa: Allocator) void {
        if (e.frame_owned) {
            if (e.frame) |*f| f.deinit(gpa);
        }
        e.frame = null;
        e.frame_owned = false;
    }
};

const ActiveFrameState = struct {
    abi: ?*const Abi = null,
    snapshot: ?*const ScanSnapshot = null,
    io: ?Io = null,
    gpa: ?Allocator = null,
    zero_indexed: bool = false,
    active: ?*FrameEval = null,
    /// Per-scan cache mapping raw `data(source, ...)` path strings to index in
    /// `snapshot.data_sources`, avoiding repeated `realpath` syscalls per frame.
    source_cache: std.StringHashMapUnmanaged(usize) = .empty,

    fn deinitCache(s: *ActiveFrameState) void {
        const gpa = s.gpa orelse return;
        var it = s.source_cache.keyIterator();
        while (it.next()) |k| gpa.free(k.*);
        s.source_cache.deinit(gpa);
    }
};

/// Process-lifetime inactive sentinel installed into capsules on teardown so
/// any Python code that stashed `f` gets a clean `RuntimeError` instead of UAF.
var inactive_frame_state: ActiveFrameState = .{};
var inactive_abi: std.atomic.Value(?*const Abi) = .init(null);
var test_positions_built: std.atomic.Value(usize) = .init(0);

/// True on threads currently executing a worker-side scan, preventing re-entrant `cv.*` UI round-trips.
pub threadlocal var in_scan: bool = false;

const ActiveCtx = struct { abi: *const Abi, state: *ActiveFrameState, eval: *FrameEval };

fn getActiveState(self_cap: ?*PyObject) ?ActiveCtx {
    const fallback_abi = inactive_abi.load(.acquire) orelse return null;
    const raw = fallback_abi.PyCapsule_GetPointer(self_cap, frame_capsule_name.ptr) orelse return null;
    const state: *ActiveFrameState = @ptrCast(@alignCast(raw));
    const abi = state.abi orelse fallback_abi;
    const eval = state.active orelse {
        abi.PyErr_SetString(abi.runtime_error, "Frame object is only valid during scan evaluation");
        return null;
    };
    return .{ .abi = abi, .state = state, .eval = eval };
}

fn parseRawAtomIndex(abi: *const Abi, obj: ?*PyObject, zero_indexed: bool) ?u32 {
    if (!abi.isInt(obj)) {
        abi.PyErr_SetString(abi.type_error, "atom index must be an int");
        return null;
    }
    const raw = abi.PyLong_AsLongLong(obj);
    if (abi.PyErr_Occurred() != null) {
        abi.PyErr_Clear();
        abi.PyErr_SetString(abi.index_error, "atom index out of range");
        return null;
    }
    if (zero_indexed) {
        if (raw < 0 or raw > std.math.maxInt(u32)) {
            abi.setErrorFmt(abi.index_error, "atom index {d} out of range", .{raw});
            return null;
        }
        return @intCast(raw);
    } else {
        if (raw <= 0 or raw - 1 > std.math.maxInt(u32)) {
            abi.setErrorFmt(abi.index_error, "atom index {d} out of range", .{raw});
            return null;
        }
        return @intCast(raw - 1);
    }
}

fn loadAtomCoords(comptime N: usize, ctx: ActiveCtx, args: ?*PyObject) ?[N]cv.Vec3 {
    const abi = ctx.abi;
    var indices: [N]u32 = undefined;
    inline for (0..N) |k| {
        indices[k] = parseRawAtomIndex(abi, abi.PyTuple_GetItem(args, @intCast(k)), ctx.state.zero_indexed) orelse return null;
    }
    if (ctx.eval.frame) |f| {
        var coords: [N]cv.Vec3 = undefined;
        for (indices, &coords) |idx, *dst| {
            if (idx >= f.positions.len) {
                abi.setErrorFmt(abi.index_error, "atom index {d} out of range (frame has {d} atoms)", .{
                    if (ctx.state.zero_indexed) idx else idx + 1,
                    f.positions.len,
                });
                return null;
            }
            dst.* = f.positions[idx];
        }
        return coords;
    }
    const snapshot = ctx.state.snapshot.?;
    const io = ctx.state.io.?;
    const gpa = ctx.state.gpa.?;
    var coords: [N]cv.Vec3 = undefined;
    const tstate = abi.PyEval_SaveThread();
    const res = snapshot.source.loadAtomPositions(io, gpa, ctx.eval.frame_index, &indices, &coords);
    abi.PyEval_RestoreThread(tstate);
    res catch |e| switch (e) {
        error.AtomOutOfRange => {
            abi.PyErr_SetString(abi.index_error, "atom index out of range");
            return null;
        },
        else => {
            abi.setErrorFmt(abi.runtime_error, "Could not load frame: {t}", .{e});
            return null;
        },
    };
    return coords;
}

fn ensureFrameLoaded(ctx: ActiveCtx) ?*const cv.Frame {
    if (ctx.eval.frame) |*f| return f;
    const snapshot = ctx.state.snapshot.?;
    const io = ctx.state.io.?;
    const gpa = ctx.state.gpa.?;
    const abi = ctx.abi;
    const tstate = abi.PyEval_SaveThread();
    const loaded = snapshot.source.loadFrame(io, gpa, ctx.eval.frame_index) catch |e| {
        abi.PyEval_RestoreThread(tstate);
        abi.setErrorFmt(abi.runtime_error, "Could not load frame: {t}", .{e});
        return null;
    };
    abi.PyEval_RestoreThread(tstate);
    ctx.eval.frame = loaded;
    ctx.eval.frame_owned = true;
    ctx.eval.cached_energy = loaded.energy;
    ctx.eval.energy_loaded = true;
    return &ctx.eval.frame.?;
}

fn checkZeroArgs(abi: *const Abi, args: ?*PyObject, name: []const u8) bool {
    if (args != null and abi.PyTuple_Size(args) != 0) {
        abi.setErrorFmt(abi.type_error, "{s}() takes no arguments", .{name});
        return false;
    }
    return true;
}

fn pyFrameD(self_cap: ?*PyObject, args: ?*PyObject) callconv(.c) ?*PyObject {
    const ctx = getActiveState(self_cap) orelse return null;
    const abi = ctx.abi;
    if (args == null or abi.PyTuple_Size(args) != 2) {
        abi.PyErr_SetString(abi.type_error, "d() takes exactly 2 arguments (i, j)");
        return null;
    }
    const coords = loadAtomCoords(2, ctx, args) orelse return null;
    return abi.PyFloat_FromDouble(cv.geometry.distance(&coords, 0, 1));
}

fn pyFrameA(self_cap: ?*PyObject, args: ?*PyObject) callconv(.c) ?*PyObject {
    const ctx = getActiveState(self_cap) orelse return null;
    const abi = ctx.abi;
    if (args == null or abi.PyTuple_Size(args) != 3) {
        abi.PyErr_SetString(abi.type_error, "a() takes exactly 3 arguments (i, j, k)");
        return null;
    }
    const coords = loadAtomCoords(3, ctx, args) orelse return null;
    return abi.PyFloat_FromDouble(std.math.radiansToDegrees(cv.geometry.angle(&coords, 0, 1, 2)));
}

fn pyFrameT(self_cap: ?*PyObject, args: ?*PyObject) callconv(.c) ?*PyObject {
    const ctx = getActiveState(self_cap) orelse return null;
    const abi = ctx.abi;
    if (args == null or abi.PyTuple_Size(args) != 4) {
        abi.PyErr_SetString(abi.type_error, "t() takes exactly 4 arguments (i, j, k, l)");
        return null;
    }
    const coords = loadAtomCoords(4, ctx, args) orelse return null;
    return abi.PyFloat_FromDouble(std.math.radiansToDegrees(cv.geometry.dihedral(&coords, 0, 1, 2, 3)));
}

fn pyFrameData(self_cap: ?*PyObject, args: ?*PyObject) callconv(.c) ?*PyObject {
    const ctx = getActiveState(self_cap) orelse return null;
    const abi = ctx.abi;
    if (args == null or abi.PyTuple_Size(args) != 2) {
        abi.PyErr_SetString(abi.type_error, "data() takes exactly 2 arguments (source, variable)");
        return null;
    }
    const src_str = abi.strSlice(abi.PyTuple_GetItem(args, 0)) orelse {
        abi.PyErr_SetString(abi.type_error, "data() source must be a str");
        return null;
    };
    const var_str = abi.strSlice(abi.PyTuple_GetItem(args, 1)) orelse {
        abi.PyErr_SetString(abi.type_error, "data() variable must be a str");
        return null;
    };

    const snapshot = ctx.state.snapshot.?;
    const io = ctx.state.io.?;
    const gpa = ctx.state.gpa.?;

    const src_idx: usize = if (ctx.state.source_cache.get(src_str)) |cached| cached else blk: {
        const resolved = cv.source_path.resolveForLookup(io, gpa, snapshot.doc_path, src_str) catch |e| switch (e) {
            error.EmptyPath => {
                abi.PyErr_SetString(abi.value_error, "data source path must not be empty");
                return null;
            },
            error.NoDocumentDirectory => {
                abi.setErrorFmt(abi.value_error, "Relative data path '{s}' requires a document on disk (use an absolute path)", .{src_str});
                return null;
            },
            error.OutOfMemory => {
                abi.PyErr_SetString(abi.runtime_error, "out of memory");
                return null;
            },
        };
        defer gpa.free(resolved);

        var found: ?usize = null;
        for (snapshot.data_sources, 0..) |*ds, idx| {
            if (std.mem.eql(u8, ds.path, resolved)) {
                found = idx;
                break;
            }
        }
        const idx = found orelse {
            abi.setErrorFmt(abi.value_error, "No attached data source at '{s}'", .{src_str});
            return null;
        };
        if (gpa.dupe(u8, src_str)) |key_copy| {
            ctx.state.source_cache.put(gpa, key_copy, idx) catch gpa.free(key_copy);
        } else |_| {}
        break :blk idx;
    };

    const ds = &snapshot.data_sources[src_idx];
    const col = ds.findColumn(var_str) orelse {
        abi.setErrorFmt(abi.value_error, "No variable named '{s}' in '{s}'", .{ var_str, src_str });
        return null;
    };

    if (ctx.eval.is_edited) ctx.eval.touched_stale = true;

    const val = ds.valueAt(col, ctx.eval.frame_index) orelse return abi.newNone();
    return abi.PyFloat_FromDouble(val);
}

fn pyFrameEnergy(self_cap: ?*PyObject, args: ?*PyObject) callconv(.c) ?*PyObject {
    const ctx = getActiveState(self_cap) orelse return null;
    if (!checkZeroArgs(ctx.abi, args, "energy")) return null;
    if (ctx.eval.is_edited) {
        ctx.eval.touched_stale = true;
        return if (ctx.eval.file_energy) |e| ctx.abi.PyFloat_FromDouble(e) else ctx.abi.newNone();
    }
    if (ctx.eval.energy_loaded) {
        return if (ctx.eval.cached_energy) |e| ctx.abi.PyFloat_FromDouble(e) else ctx.abi.newNone();
    }
    const snapshot = ctx.state.snapshot.?;
    if (ctx.eval.frame_index < snapshot.cached_energies.len) {
        const raw = snapshot.cached_energies[ctx.eval.frame_index];
        const e_opt: ?f64 = if (std.math.isNan(raw)) null else raw;
        ctx.eval.cached_energy = e_opt;
        ctx.eval.energy_loaded = true;
        return if (e_opt) |e| ctx.abi.PyFloat_FromDouble(e) else ctx.abi.newNone();
    }
    const abi = ctx.abi;
    const tstate = abi.PyEval_SaveThread();
    const loaded = snapshot.source.loadEnergy(ctx.state.io.?, ctx.state.gpa.?, ctx.eval.frame_index) catch |e| {
        abi.PyEval_RestoreThread(tstate);
        abi.setErrorFmt(abi.runtime_error, "Could not load energy: {t}", .{e});
        return null;
    };
    abi.PyEval_RestoreThread(tstate);
    ctx.eval.cached_energy = loaded;
    ctx.eval.energy_loaded = true;
    return if (loaded) |e| abi.PyFloat_FromDouble(e) else abi.newNone();
}

fn pyFrameIndex(self_cap: ?*PyObject, args: ?*PyObject) callconv(.c) ?*PyObject {
    const ctx = getActiveState(self_cap) orelse return null;
    if (!checkZeroArgs(ctx.abi, args, "frame")) return null;
    const idx: i64 = if (ctx.state.zero_indexed)
        @intCast(ctx.eval.frame_index)
    else
        @intCast(ctx.eval.frame_index + 1);
    return ctx.abi.PyLong_FromLongLong(idx);
}

fn pyFramePositions(self_cap: ?*PyObject, args: ?*PyObject) callconv(.c) ?*PyObject {
    const ctx = getActiveState(self_cap) orelse return null;
    const abi = ctx.abi;
    if (!checkZeroArgs(abi, args, "positions")) return null;
    const frame = ensureFrameLoaded(ctx) orelse return null;
    if (comptime builtin.is_test) _ = test_positions_built.fetchAdd(1, .monotonic);
    const pos = frame.positions;
    const out = abi.PyList_New(@intCast(pos.len)) orelse return null;
    for (pos, 0..) |p, i| {
        const row = abi.PyList_New(3) orelse {
            abi.decRef(out);
            return null;
        };
        inline for (0..3) |k| {
            const f = abi.PyFloat_FromDouble(@floatCast(p[k])) orelse {
                abi.decRef(row);
                abi.decRef(out);
                return null;
            };
            _ = abi.PyList_SetItem(row, @intCast(k), f);
        }
        _ = abi.PyList_SetItem(out, @intCast(i), row);
    }
    return out;
}

fn pyFrameNumbers(self_cap: ?*PyObject, args: ?*PyObject) callconv(.c) ?*PyObject {
    const ctx = getActiveState(self_cap) orelse return null;
    const abi = ctx.abi;
    if (!checkZeroArgs(abi, args, "numbers")) return null;
    const frame = ensureFrameLoaded(ctx) orelse return null;
    const nums = frame.numbers;
    const out = abi.PyList_New(@intCast(nums.len)) orelse return null;
    for (nums, 0..) |z, i| {
        const item = abi.PyLong_FromLongLong(z) orelse {
            abi.decRef(out);
            return null;
        };
        _ = abi.PyList_SetItem(out, @intCast(i), item);
    }
    return out;
}

fn pyFrameCell(self_cap: ?*PyObject, args: ?*PyObject) callconv(.c) ?*PyObject {
    const ctx = getActiveState(self_cap) orelse return null;
    const abi = ctx.abi;
    if (!checkZeroArgs(abi, args, "cell")) return null;
    const frame = ensureFrameLoaded(ctx) orelse return null;
    const cell = frame.cell orelse return abi.newNone();
    const out = abi.PyList_New(3) orelse return null;
    for (0..3) |r| {
        const row = abi.PyList_New(3) orelse {
            abi.decRef(out);
            return null;
        };
        inline for (0..3) |k| {
            const f = abi.PyFloat_FromDouble(@floatCast(cell[r][k])) orelse {
                abi.decRef(row);
                abi.decRef(out);
                return null;
            };
            _ = abi.PyList_SetItem(row, @intCast(k), f);
        }
        _ = abi.PyList_SetItem(out, @intCast(r), row);
    }
    return out;
}

fn pyFramePbc(self_cap: ?*PyObject, args: ?*PyObject) callconv(.c) ?*PyObject {
    const ctx = getActiveState(self_cap) orelse return null;
    const abi = ctx.abi;
    if (!checkZeroArgs(abi, args, "pbc")) return null;
    const frame = ensureFrameLoaded(ctx) orelse return null;
    const pbc = frame.effectivePbc();
    const out = abi.PyList_New(3) orelse return null;
    for (0..3) |k| {
        const b = abi.PyBool_FromLong(if (pbc[k]) 1 else 0) orelse {
            abi.decRef(out);
            return null;
        };
        _ = abi.PyList_SetItem(out, @intCast(k), b);
    }
    return out;
}

var frame_method_defs = [_]PyMethodDef{
    .{ .ml_name = "d", .ml_meth = @ptrCast(&pyFrameD), .ml_flags = abi_mod.METH_VARARGS, .ml_doc = null },
    .{ .ml_name = "a", .ml_meth = @ptrCast(&pyFrameA), .ml_flags = abi_mod.METH_VARARGS, .ml_doc = null },
    .{ .ml_name = "t", .ml_meth = @ptrCast(&pyFrameT), .ml_flags = abi_mod.METH_VARARGS, .ml_doc = null },
    .{ .ml_name = "data", .ml_meth = @ptrCast(&pyFrameData), .ml_flags = abi_mod.METH_VARARGS, .ml_doc = null },
    .{ .ml_name = "_energy", .ml_meth = @ptrCast(&pyFrameEnergy), .ml_flags = abi_mod.METH_VARARGS, .ml_doc = null },
    .{ .ml_name = "_frame", .ml_meth = @ptrCast(&pyFrameIndex), .ml_flags = abi_mod.METH_VARARGS, .ml_doc = null },
    .{ .ml_name = "_positions", .ml_meth = @ptrCast(&pyFramePositions), .ml_flags = abi_mod.METH_VARARGS, .ml_doc = null },
    .{ .ml_name = "_numbers", .ml_meth = @ptrCast(&pyFrameNumbers), .ml_flags = abi_mod.METH_VARARGS, .ml_doc = null },
    .{ .ml_name = "_cell", .ml_meth = @ptrCast(&pyFrameCell), .ml_flags = abi_mod.METH_VARARGS, .ml_doc = null },
    .{ .ml_name = "_pbc", .ml_meth = @ptrCast(&pyFramePbc), .ml_flags = abi_mod.METH_VARARGS, .ml_doc = null },
};

// --------------------------------------- Compiled target & per-scan binding

const PreparedScan = struct {
    abi: *const Abi,
    cap: *PyObject,
    frame_obj: *PyObject,
    mode: union(enum) {
        expr: struct {
            code: *PyObject,
            globals: *PyObject,
        },
        callable: struct {
            fn_obj: *PyObject,
            args: *PyObject,
        },
    },

    fn init(
        env: ScanEnv,
        gpa: Allocator,
        state: *ActiveFrameState,
        target: Target,
    ) union(enum) { ok: PreparedScan, err: ScanFailure } {
        const abi = env.abi;
        inactive_abi.store(abi, .release);

        // Compile / validate target BEFORE allocating frame objects so bad syntax fails fast.
        var compiled_code: ?*PyObject = null;
        defer if (compiled_code) |co| abi.decRef(co);

        switch (target) {
            .expr => |raw| {
                if (std.mem.indexOfScalar(u8, raw, 0) != null) {
                    return .{ .err = ScanFailure.static(null, "SyntaxError: expression contains null byte") };
                }
                const trimmed = std.mem.trim(u8, raw, " \t\r\n");
                if (trimmed.len == 0) {
                    return .{ .err = ScanFailure.static(null, "SyntaxError: empty expression") };
                }
                const expr_z = gpa.dupeSentinel(u8, trimmed, 0) catch {
                    return .{ .err = ScanFailure.static(null, "OutOfMemory") };
                };
                defer gpa.free(expr_z);
                compiled_code = abi.Py_CompileString(expr_z.ptr, "<expr>", abi_mod.Py_eval_input) orelse {
                    return .{ .err = failFromPy(abi, gpa, null) };
                };
            },
            .callable => |fn_obj| {
                if (abi.PyCallable_Check(fn_obj) == 0) {
                    return .{ .err = ScanFailure.static(null, "TypeError: object is not callable") };
                }
            },
        }

        const cap = abi.PyCapsule_New(state, frame_capsule_name.ptr, null) orelse {
            return .{ .err = failFromPy(abi, gpa, null) };
        };
        var cap_owned = true;
        defer if (cap_owned) {
            _ = abi.PyCapsule_SetPointer(cap, &inactive_frame_state);
            if (abi.PyErr_Occurred() != null) abi.PyErr_Clear();
            abi.decRef(cap);
        };

        const mod_name = abi.PyUnicode_FromString("chemviewer.frame") orelse {
            return .{ .err = failFromPy(abi, gpa, null) };
        };
        defer abi.decRef(mod_name);

        const ctor_args = abi.PyTuple_New(1 + frame_method_defs.len) orelse {
            return .{ .err = failFromPy(abi, gpa, null) };
        };
        defer abi.decRef(ctor_args);

        abi.incRef(cap);
        _ = abi.PyTuple_SetItem(ctor_args, 0, cap);

        for (&frame_method_defs, 0..) |*def, idx| {
            const fn_obj = abi.PyCFunction_NewEx(def, cap, mod_name) orelse {
                return .{ .err = failFromPy(abi, gpa, null) };
            };
            _ = abi.PyTuple_SetItem(ctor_args, @intCast(1 + idx), fn_obj);
        }

        const frame_obj = abi.PyObject_CallObject(env.frame_cls, ctor_args) orelse {
            return .{ .err = failFromPy(abi, gpa, null) };
        };
        var frame_owned = true;
        defer if (frame_owned) abi.decRef(frame_obj);

        switch (target) {
            .expr => {
                const g_args = abi.PyTuple_New(2) orelse {
                    return .{ .err = failFromPy(abi, gpa, null) };
                };
                defer abi.decRef(g_args);
                abi.incRef(env.user_ns);
                abi.incRef(frame_obj);
                _ = abi.PyTuple_SetItem(g_args, 0, env.user_ns);
                _ = abi.PyTuple_SetItem(g_args, 1, frame_obj);
                const eval_globals = abi.PyObject_CallObject(env.globals_cls, g_args) orelse {
                    return .{ .err = failFromPy(abi, gpa, null) };
                };
                const co = compiled_code.?;
                compiled_code = null; // transfer ownership
                cap_owned = false;
                frame_owned = false;
                return .{ .ok = .{
                    .abi = abi,
                    .cap = cap,
                    .frame_obj = frame_obj,
                    .mode = .{ .expr = .{ .code = co, .globals = eval_globals } },
                } };
            },
            .callable => |fn_obj| {
                const call_args = abi.PyTuple_New(1) orelse {
                    return .{ .err = failFromPy(abi, gpa, null) };
                };
                abi.incRef(frame_obj);
                _ = abi.PyTuple_SetItem(call_args, 0, frame_obj);
                cap_owned = false;
                frame_owned = false;
                return .{ .ok = .{
                    .abi = abi,
                    .cap = cap,
                    .frame_obj = frame_obj,
                    .mode = .{ .callable = .{ .fn_obj = fn_obj, .args = call_args } },
                } };
            },
        }
    }

    fn evalCurrent(p: *const PreparedScan) ?*PyObject {
        return switch (p.mode) {
            .expr => |e| p.abi.PyEval_EvalCode(e.code, e.globals, e.globals),
            .callable => |c| p.abi.PyObject_CallObject(c.fn_obj, c.args),
        };
    }

    fn deinit(p: *PreparedScan, state: *ActiveFrameState) void {
        state.active = null;
        // Repoint capsule to permanent inactive sentinel BEFORE stack `state` dies!
        _ = p.abi.PyCapsule_SetPointer(p.cap, &inactive_frame_state);
        if (p.abi.PyErr_Occurred() != null) p.abi.PyErr_Clear();
        switch (p.mode) {
            .expr => |e| {
                p.abi.decRef(e.globals);
                p.abi.decRef(e.code);
            },
            .callable => |c| {
                p.abi.decRef(c.args);
            },
        }
        p.abi.decRef(p.frame_obj);
        p.abi.decRef(p.cap);
        state.deinitCache();
    }
};

fn failFromPy(abi: *const Abi, gpa: Allocator, frame_index: ?usize) ScanFailure {
    const msg = abi.fetchErrorString(gpa) catch return ScanFailure.static(frame_index, "OutOfMemory");
    return .{ .frame_index = frame_index, .message = msg, .owned = true };
}

fn isCancelled(opts: ScanOptions) bool {
    if (opts.cancel) |c| if (c.load(.acquire)) return true;
    if (opts.secondary_cancel) |c| if (c.load(.acquire)) return true;
    return false;
}

fn coerceScalar(abi: *const Abi, res: *PyObject) ?f64 {
    if (abi.isNone(res)) return std.math.nan(f64);
    const v = abi.PyFloat_AsDouble(res);
    if (abi.PyErr_Occurred() != null) return null;
    if (!std.math.isFinite(v)) return std.math.nan(f64);
    return v;
}

fn coerceBool(abi: *const Abi, res: *PyObject) ?bool {
    if (abi.isNone(res)) return false;
    if (abi.isBool(res)) return abi.PyObject_IsTrue(res) == 1;
    const is_float = abi.PyObject_IsInstance(res, abi.float_type);
    if (is_float < 0) return null;
    if (is_float == 1) {
        const v = abi.PyFloat_AsDouble(res);
        if (abi.PyErr_Occurred() != null) return null;
        return std.math.isFinite(v) and v != 0.0;
    }
    const t = abi.PyObject_IsTrue(res);
    if (t < 0) return null;
    return t != 0;
}

fn flushScalarChunk(abi: *const Abi, sink: ScalarSink, chunk: ScalarChunk) void {
    const tstate = abi.PyEval_SaveThread();
    defer abi.PyEval_RestoreThread(tstate);
    sink.on_chunk(sink.ctx, chunk);
}

fn flushBoolChunk(abi: *const Abi, sink: BoolSink, chunk: BoolChunk) void {
    const tstate = abi.PyEval_SaveThread();
    defer abi.PyEval_RestoreThread(tstate);
    sink.on_chunk(sink.ctx, chunk);
}

/// Scan a trajectory range producing scalar values (`NaN` for missing) + per-frame stale flags.
/// Caller MUST hold the CPython GIL.
pub fn scanScalar(
    env: ScanEnv,
    io: Io,
    gpa: Allocator,
    snapshot: *const ScanSnapshot,
    target: Target,
    opts: ScanOptions,
    sink: ScalarSink,
) ScanOutcome {
    if (isCancelled(opts)) return .cancelled;
    in_scan = true;
    defer in_scan = false;

    var state: ActiveFrameState = .{
        .abi = env.abi,
        .snapshot = snapshot,
        .io = io,
        .gpa = gpa,
        .zero_indexed = opts.zero_indexed,
    };
    var prepared = switch (PreparedScan.init(env, gpa, &state, target)) {
        .ok => |p| p,
        .err => |f| {
            state.deinitCache();
            return .{ .failed = f };
        },
    };
    defer prepared.deinit(&state);

    const start = @min(opts.start_frame, snapshot.frame_count);
    const end = @min(opts.end_frame orelse snapshot.frame_count, snapshot.frame_count);
    if (start >= end) return .done;

    const chunk_cap = @max(opts.chunk_size, 1);
    const vals_buf = gpa.alloc(f64, chunk_cap) catch {
        return .{ .failed = ScanFailure.static(null, "OutOfMemory") };
    };
    defer gpa.free(vals_buf);
    const stale_buf = gpa.alloc(bool, chunk_cap) catch {
        return .{ .failed = ScanFailure.static(null, "OutOfMemory") };
    };
    defer gpa.free(stale_buf);

    var chunk_start = start;
    var chunk_len: usize = 0;

    var frame_idx = start;
    while (frame_idx < end) : (frame_idx += 1) {
        if (isCancelled(opts)) {
            if (chunk_len > 0) {
                flushScalarChunk(env.abi, sink, .{
                    .start_frame = chunk_start,
                    .values = vals_buf[0..chunk_len],
                    .stale = stale_buf[0..chunk_len],
                });
            }
            return .cancelled;
        }

        var eval = FrameEval.init(snapshot, frame_idx);
        defer eval.deinit(gpa);

        state.active = &eval;
        const res = prepared.evalCurrent();
        state.active = null;

        const py_val = res orelse return .{ .failed = failFromPy(env.abi, gpa, frame_idx) };
        defer env.abi.decRef(py_val);

        const scalar = coerceScalar(env.abi, py_val) orelse return .{ .failed = failFromPy(env.abi, gpa, frame_idx) };
        vals_buf[chunk_len] = scalar;
        stale_buf[chunk_len] = eval.touched_stale;
        chunk_len += 1;

        if (chunk_len == chunk_cap) {
            flushScalarChunk(env.abi, sink, .{
                .start_frame = chunk_start,
                .values = vals_buf[0..chunk_len],
                .stale = stale_buf[0..chunk_len],
            });
            chunk_start = frame_idx + 1;
            chunk_len = 0;
        }
    }

    if (chunk_len > 0) {
        flushScalarChunk(env.abi, sink, .{
            .start_frame = chunk_start,
            .values = vals_buf[0..chunk_len],
            .stale = stale_buf[0..chunk_len],
        });
    }
    return .done;
}

/// Scan a trajectory range producing ascending 0-based matching frame indices.
/// Caller MUST hold the CPython GIL.
pub fn scanBool(
    env: ScanEnv,
    io: Io,
    gpa: Allocator,
    snapshot: *const ScanSnapshot,
    target: Target,
    opts: ScanOptions,
    sink: BoolSink,
) ScanOutcome {
    if (isCancelled(opts)) return .cancelled;
    in_scan = true;
    defer in_scan = false;

    var state: ActiveFrameState = .{
        .abi = env.abi,
        .snapshot = snapshot,
        .io = io,
        .gpa = gpa,
        .zero_indexed = opts.zero_indexed,
    };
    var prepared = switch (PreparedScan.init(env, gpa, &state, target)) {
        .ok => |p| p,
        .err => |f| {
            state.deinitCache();
            return .{ .failed = f };
        },
    };
    defer prepared.deinit(&state);

    const start = @min(opts.start_frame, snapshot.frame_count);
    const end = @min(opts.end_frame orelse snapshot.frame_count, snapshot.frame_count);
    if (start >= end) return .done;

    const chunk_cap = @max(opts.chunk_size, 1);
    const match_buf = gpa.alloc(usize, chunk_cap) catch {
        return .{ .failed = ScanFailure.static(null, "OutOfMemory") };
    };
    defer gpa.free(match_buf);

    var chunk_start = start;
    var chunk_seen: usize = 0;
    var match_len: usize = 0;

    var frame_idx = start;
    while (frame_idx < end) : (frame_idx += 1) {
        if (isCancelled(opts)) {
            if (chunk_seen > 0) {
                flushBoolChunk(env.abi, sink, .{
                    .start_frame = chunk_start,
                    .end_frame = frame_idx,
                    .matches = match_buf[0..match_len],
                });
            }
            return .cancelled;
        }

        var eval = FrameEval.init(snapshot, frame_idx);
        defer eval.deinit(gpa);

        state.active = &eval;
        const res = prepared.evalCurrent();
        state.active = null;

        const py_val = res orelse return .{ .failed = failFromPy(env.abi, gpa, frame_idx) };
        defer env.abi.decRef(py_val);

        const matched = coerceBool(env.abi, py_val) orelse return .{ .failed = failFromPy(env.abi, gpa, frame_idx) };
        if (matched) {
            match_buf[match_len] = frame_idx;
            match_len += 1;
        }
        chunk_seen += 1;

        if (chunk_seen == chunk_cap) {
            flushBoolChunk(env.abi, sink, .{
                .start_frame = chunk_start,
                .end_frame = frame_idx + 1,
                .matches = match_buf[0..match_len],
            });
            chunk_start = frame_idx + 1;
            chunk_seen = 0;
            match_len = 0;
        }
    }

    if (chunk_seen > 0) {
        flushBoolChunk(env.abi, sink, .{
            .start_frame = chunk_start,
            .end_frame = end,
            .matches = match_buf[0..match_len],
        });
    }
    return .done;
}

/// Evaluate a scalar expression/callable on a single 0-based frame.
/// Caller MUST hold the CPython GIL.
pub fn evalScalarFrame(
    env: ScanEnv,
    io: Io,
    gpa: Allocator,
    snapshot: *const ScanSnapshot,
    target: Target,
    frame_index: usize,
    zero_indexed: bool,
) ScalarEvalResult {
    in_scan = true;
    defer in_scan = false;
    var state: ActiveFrameState = .{
        .abi = env.abi,
        .snapshot = snapshot,
        .io = io,
        .gpa = gpa,
        .zero_indexed = zero_indexed,
    };
    var prepared = switch (PreparedScan.init(env, gpa, &state, target)) {
        .ok => |p| p,
        .err => |f| {
            state.deinitCache();
            return .{ .failed = f };
        },
    };
    defer prepared.deinit(&state);

    if (frame_index >= snapshot.frame_count) {
        return .{ .failed = ScanFailure.static(frame_index, "IndexError: frame index out of range") };
    }

    var eval = FrameEval.init(snapshot, frame_index);
    defer eval.deinit(gpa);

    state.active = &eval;
    const res = prepared.evalCurrent();
    state.active = null;

    const py_val = res orelse return .{ .failed = failFromPy(env.abi, gpa, frame_index) };
    defer env.abi.decRef(py_val);

    const scalar = coerceScalar(env.abi, py_val) orelse return .{ .failed = failFromPy(env.abi, gpa, frame_index) };
    return .{ .ok = .{ .value = scalar, .stale = eval.touched_stale } };
}

/// Evaluate a boolean filter expression/callable on a single 0-based frame.
/// Caller MUST hold the CPython GIL.
pub fn evalBoolFrame(
    env: ScanEnv,
    io: Io,
    gpa: Allocator,
    snapshot: *const ScanSnapshot,
    target: Target,
    frame_index: usize,
    zero_indexed: bool,
) BoolEvalResult {
    in_scan = true;
    defer in_scan = false;
    var state: ActiveFrameState = .{
        .abi = env.abi,
        .snapshot = snapshot,
        .io = io,
        .gpa = gpa,
        .zero_indexed = zero_indexed,
    };
    var prepared = switch (PreparedScan.init(env, gpa, &state, target)) {
        .ok => |p| p,
        .err => |f| {
            state.deinitCache();
            return .{ .failed = f };
        },
    };
    defer prepared.deinit(&state);

    if (frame_index >= snapshot.frame_count) {
        return .{ .failed = ScanFailure.static(frame_index, "IndexError: frame index out of range") };
    }

    var eval = FrameEval.init(snapshot, frame_index);
    defer eval.deinit(gpa);

    state.active = &eval;
    const res = prepared.evalCurrent();
    state.active = null;

    const py_val = res orelse return .{ .failed = failFromPy(env.abi, gpa, frame_index) };
    defer env.abi.decRef(py_val);

    const matched = coerceBool(env.abi, py_val) orelse return .{ .failed = failFromPy(env.abi, gpa, frame_index) };
    return .{ .ok = .{ .matched = matched, .stale = eval.touched_stale } };
}

// ------------------------------------------------------------------- tests

const testing = std.testing;
const runtime_mod = @import("runtime.zig");

const ScalarCollector = struct {
    gpa: Allocator,
    values: std.ArrayList(f64) = .empty,
    stale: std.ArrayList(bool) = .empty,
    chunks: usize = 0,

    fn deinit(c: *ScalarCollector) void {
        c.values.deinit(c.gpa);
        c.stale.deinit(c.gpa);
    }

    fn sink(c: *ScalarCollector) ScalarSink {
        return .{ .ctx = c, .on_chunk = onChunk };
    }

    fn onChunk(ctx: ?*anyopaque, chunk: ScalarChunk) void {
        const self: *ScalarCollector = @ptrCast(@alignCast(ctx.?));
        self.chunks += 1;
        self.values.appendSlice(self.gpa, chunk.values) catch @panic("oom");
        self.stale.appendSlice(self.gpa, chunk.stale) catch @panic("oom");
    }
};

test "Slice 1: scalar expression evaluates d, a, t, energy, frame, lazy props with 1-based and 0-based indexing" {
    const gpa = testing.allocator;
    const io = testing.io;
    const xyz_data =
        \\4
        \\energy=-10.5 Lattice="10 0 0 0 10 0 0 0 10" pbc="T T F"
        \\C 0.0 1.0 0.0
        \\C 0.0 0.0 0.0
        \\C 1.0 0.0 0.0
        \\C 1.0 0.0 1.0
        \\4
        \\energy=-8.25
        \\C 0.0 2.0 0.0
        \\C 0.0 0.0 0.0
        \\C 2.0 0.0 0.0
        \\C 2.0 0.0 2.0
        \\
    ;
    var opened = try cv.source.openBytes(gpa, xyz_data);
    defer opened.source.deinit(io, gpa);
    opened.source.memory[0].pbc = .{ true, true, false };

    var session = cv.edit.EditSession.init(gpa);
    defer session.deinit();

    var snap = try ScanSnapshot.capture(gpa, null, &opened.source, &session, &.{});
    defer snap.deinit(gpa);

    const rt = runtime_mod.Runtime.init(io, gpa, .{}) catch |err| {
        if (@import("builtin").os.tag == .windows and err == error.PythonNotFound) return error.SkipZigTest;
        return err;
    };
    defer rt.deinit();

    // Distance d(1, 2) (1-based): frame 0 -> 1.0, frame 1 -> 2.0
    {
        var col: ScalarCollector = .{ .gpa = gpa };
        defer col.deinit();
        var out = rt.eval(.{ .scan_scalar = .{ .snapshot = &snap, .target = .{ .expr = "d(1, 2)" }, .sink = col.sink() } }).scan;
        defer out.deinit(gpa);
        try testing.expectEqual(ScanOutcome.done, out);
        try testing.expectEqual(@as(usize, 2), col.values.items.len);
        try testing.expectApproxEqAbs(@as(f64, 1.0), col.values.items[0], 1e-6);
        try testing.expectApproxEqAbs(@as(f64, 2.0), col.values.items[1], 1e-6);
        try testing.expect(!col.stale.items[0]);
        try testing.expect(!col.stale.items[1]);
    }

    // Angle a(1, 2, 3) -> 90°, dihedral t(1, 2, 3, 4) -> +90° (IUPAC)
    {
        var col: ScalarCollector = .{ .gpa = gpa };
        defer col.deinit();
        var out = rt.eval(.{ .scan_scalar = .{ .snapshot = &snap, .target = .{ .expr = "a(1, 2, 3) + t(1, 2, 3, 4)" }, .sink = col.sink() } }).scan;
        defer out.deinit(gpa);
        try testing.expectEqual(ScanOutcome.done, out);
        try testing.expectApproxEqAbs(@as(f64, 180.0), col.values.items[0], 1e-4);
        try testing.expectApproxEqAbs(@as(f64, 180.0), col.values.items[1], 1e-4);
    }

    // 0-based indexing: d(0, 1) and frame
    {
        var col: ScalarCollector = .{ .gpa = gpa };
        defer col.deinit();
        var out = rt.eval(.{ .scan_scalar = .{ .snapshot = &snap, .target = .{ .expr = "d(0, 1) + frame * 10" }, .opts = .{ .zero_indexed = true }, .sink = col.sink() } }).scan;
        defer out.deinit(gpa);
        try testing.expectEqual(ScanOutcome.done, out);
        try testing.expectApproxEqAbs(@as(f64, 1.0), col.values.items[0], 1e-6);
        try testing.expectApproxEqAbs(@as(f64, 12.0), col.values.items[1], 1e-6);
    }

    // Out-of-range atom index raises IndexError
    {
        var col: ScalarCollector = .{ .gpa = gpa };
        defer col.deinit();
        var out = rt.eval(.{ .scan_scalar = .{ .snapshot = &snap, .target = .{ .expr = "d(0, 1)" }, .opts = .{ .zero_indexed = false }, .sink = col.sink() } }).scan;
        defer out.deinit(gpa);
        try testing.expect(out == .failed);
        try testing.expectEqual(@as(?usize, 0), out.failed.frame_index);
        try testing.expect(std.mem.indexOf(u8, out.failed.message, "IndexError") != null);
    }

    // Lazy properties: positions, numbers, cell, pbc, energy
    {
        test_positions_built.store(0, .monotonic);
        var col: ScalarCollector = .{ .gpa = gpa };
        defer col.deinit();
        var out = rt.eval(.{ .scan_scalar = .{ .snapshot = &snap, .target = .{ .expr = "d(1, 2) + a(1, 2, 3) + t(1, 2, 3, 4)" }, .sink = col.sink() } }).scan;
        defer out.deinit(gpa);
        try testing.expectEqual(ScanOutcome.done, out);
        // Geometry helpers MUST NOT allocate Python positions lists!
        try testing.expectEqual(@as(usize, 0), test_positions_built.load(.monotonic));
    }
    {
        test_positions_built.store(0, .monotonic);
        var col: ScalarCollector = .{ .gpa = gpa };
        defer col.deinit();
        const expr = "positions[0][1] + numbers[0] + (cell[0][0] if cell is not None else 0) + (1 if pbc[0] and not pbc[2] else 0) + energy";
        var out = rt.eval(.{ .scan_scalar = .{ .snapshot = &snap, .target = .{ .expr = expr }, .sink = col.sink() } }).scan;
        defer out.deinit(gpa);
        try testing.expectEqual(ScanOutcome.done, out);
        try testing.expectEqual(@as(usize, 2), test_positions_built.load(.monotonic));
        // Frame 0: pos[0][1]=1 + C=6 + cell[0][0]=10 + pbc(T,T,F)=1 + energy=-10.5 => 7.5
        try testing.expectApproxEqAbs(@as(f64, 7.5), col.values.items[0], 1e-6);
        // Frame 1: pos[0][1]=2 + C=6 + cell=0 + pbc(F,F,F)=0 + energy=-8.25 => -0.25
        try testing.expectApproxEqAbs(@as(f64, -0.25), col.values.items[1], 1e-6);
    }
}

const BoolCollector = struct {
    gpa: Allocator,
    matches: std.ArrayList(usize) = .empty,
    chunks: usize = 0,
    last_end: usize = 0,

    fn deinit(c: *BoolCollector) void {
        c.matches.deinit(c.gpa);
    }

    fn sink(c: *BoolCollector) BoolSink {
        return .{ .ctx = c, .on_chunk = onChunk };
    }

    fn onChunk(ctx: ?*anyopaque, chunk: BoolChunk) void {
        const self: *BoolCollector = @ptrCast(@alignCast(ctx.?));
        self.chunks += 1;
        self.last_end = chunk.end_frame;
        self.matches.appendSlice(self.gpa, chunk.matches) catch @panic("oom");
    }
};

fn runRuntimeSnippet(rt: *runtime_mod.Runtime, code: []const u8) !void {
    try rt.submit(code, .file, "<scan_test>");
    rt.waitIdle();
    try testing.expect(!rt.lastJobFailed());
}

test "Slice 2: Console globals, precedence without mutation, comprehensions, callables, and stashed-Frame UAF safety" {
    const gpa = testing.allocator;
    const io = testing.io;
    const xyz_data =
        \\3
        \\energy=-5.0
        \\C 0 0 0
        \\C 1 0 0
        \\C 3 0 0
        \\3
        \\energy=-4.0
        \\C 0 0 0
        \\C 2 0 0
        \\C 5 0 0
        \\
    ;
    var opened = try cv.source.openBytes(gpa, xyz_data);
    defer opened.source.deinit(io, gpa);
    var session = cv.edit.EditSession.init(gpa);
    defer session.deinit();
    var snap = try ScanSnapshot.capture(gpa, null, &opened.source, &session, &.{});
    defer snap.deinit(gpa);

    const rt = runtime_mod.Runtime.init(io, gpa, .{}) catch |err| {
        if (@import("builtin").os.tag == .windows and err == error.PythonNotFound) return error.SkipZigTest;
        return err;
    };
    defer rt.deinit();

    // Populate Console globals, including names `d` and `energy` that per-frame helpers must shadow without mutating.
    try runRuntimeSnippet(rt,
        \\import math
        \\offset = 10.0
        \\d = 999
        \\energy = 888
        \\def scale(x):
        \\    return x * 2.0 + offset
        \\stashed = []
        \\def my_callable(f):
        \\    stashed.append(f)
        \\    return f.d(1, 2) + f.energy + offset
    );

    // 1. String expression uses Console globals + helper fn + shadows `d`/`energy`, and supports comprehensions + leading spaces.
    {
        var col: ScalarCollector = .{ .gpa = gpa };
        defer col.deinit();
        var out = rt.eval(.{ .scan_scalar = .{ .snapshot = &snap, .target = .{ .expr = "  scale(sum([d(1, i) for i in (2, 3)])) + energy  " }, .sink = col.sink() } }).scan;
        defer out.deinit(gpa);
        try testing.expectEqual(ScanOutcome.done, out);
        // Frame 0: d(1,2)=1, d(1,3)=3 -> sum=4 -> scale(4)=18 -> + (-5) = 13
        try testing.expectApproxEqAbs(@as(f64, 13.0), col.values.items[0], 1e-6);
        // Frame 1: d(1,2)=2, d(1,3)=5 -> sum=7 -> scale(7)=24 -> + (-4) = 20
        try testing.expectApproxEqAbs(@as(f64, 20.0), col.values.items[1], 1e-6);
    }

    // Verify Console globals `d` and `energy` were NOT mutated!
    try runRuntimeSnippet(rt, "assert d == 999 and energy == 888");

    // 2. Python callable receives `f` directly and stashes `f`.
    {
        const env = rt.scanEnvLocked().?;
        const gstate = env.abi.PyGILState_Ensure();
        const fn_obj = env.abi.PyDict_GetItemString(env.user_ns, "my_callable").?;
        env.abi.incRef(fn_obj);
        env.abi.PyGILState_Release(gstate);
        defer {
            const gs = env.abi.PyGILState_Ensure();
            env.abi.decRef(fn_obj);
            env.abi.PyGILState_Release(gs);
        }

        var col: ScalarCollector = .{ .gpa = gpa };
        defer col.deinit();
        var out = rt.eval(.{ .scan_scalar = .{ .snapshot = &snap, .target = .{ .callable = fn_obj }, .sink = col.sink() } }).scan;
        defer out.deinit(gpa);
        try testing.expectEqual(ScanOutcome.done, out);
        // Frame 0: 1 + (-5) + 10 = 6; Frame 1: 2 + (-4) + 10 = 8
        try testing.expectApproxEqAbs(@as(f64, 6.0), col.values.items[0], 1e-6);
        try testing.expectApproxEqAbs(@as(f64, 8.0), col.values.items[1], 1e-6);
    }

    // 3. Accessing stashed `f` outside the scan MUST raise RuntimeError (zero UAF!).
    try runRuntimeSnippet(rt,
        \\assert len(stashed) == 2
        \\for op in (
        \\    lambda: stashed[0].d(1, 2),
        \\    lambda: stashed[0].a(1, 2, 3),
        \\    lambda: stashed[0].energy,
        \\    lambda: stashed[0].frame,
        \\    lambda: stashed[0].positions,
        \\    lambda: stashed[0].numbers,
        \\    lambda: stashed[0].cell,
        \\    lambda: stashed[0].pbc,
        \\    lambda: stashed[0].data("COLVAR", "cv1"),
        \\):
        \\    try:
        \\        op()
        \\        assert False, "expected RuntimeError on stashed Frame"
        \\    except RuntimeError:
        \\        pass
    );
}

test "Slice 3: data(source, variable) strict paths, alignment None, and dynamic staleness on edited frames" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io, "sim/sub");
    try tmp.dir.createDirPath(io, "outside");
    const xyz_3 =
        \\2
        \\energy=-10.0
        \\H 0 0 0
        \\H 0 0 1.0
        \\2
        \\energy=-20.0
        \\H 0 0 0
        \\H 0 0 2.0
        \\2
        \\energy=-30.0
        \\H 0 0 0
        \\H 0 0 3.0
        \\
    ;
    const colvar =
        \\#! FIELDS time cv1
        \\0.0 100.0
        \\1.0 200.0
        \\2.0 300.0
        \\
    ;
    const sub_colvar =
        \\#! FIELDS time cv1
        \\0.0 5.0
        \\1.0 6.0
        \\
    ;
    try tmp.dir.writeFile(io, .{ .sub_path = "sim/run.xyz", .data = xyz_3 });
    try tmp.dir.writeFile(io, .{ .sub_path = "sim/COLVAR", .data = colvar });
    try tmp.dir.writeFile(io, .{ .sub_path = "sim/sub/COLVAR", .data = sub_colvar });
    try tmp.dir.writeFile(io, .{ .sub_path = "outside/EXT", .data = colvar });

    var rel_buf: [256]u8 = undefined;
    const doc_abs = try Io.Dir.cwd().realPathFileAlloc(io, try std.fmt.bufPrint(&rel_buf, ".zig-cache/tmp/{s}/sim/run.xyz", .{&tmp.sub_path}), gpa);
    defer gpa.free(doc_abs);
    const colvar_abs = try Io.Dir.cwd().realPathFileAlloc(io, try std.fmt.bufPrint(&rel_buf, ".zig-cache/tmp/{s}/sim/COLVAR", .{&tmp.sub_path}), gpa);
    defer gpa.free(colvar_abs);
    const sub_abs = try Io.Dir.cwd().realPathFileAlloc(io, try std.fmt.bufPrint(&rel_buf, ".zig-cache/tmp/{s}/sim/sub/COLVAR", .{&tmp.sub_path}), gpa);
    defer gpa.free(sub_abs);
    const ext_abs = try Io.Dir.cwd().realPathFileAlloc(io, try std.fmt.bufPrint(&rel_buf, ".zig-cache/tmp/{s}/outside/EXT", .{&tmp.sub_path}), gpa);
    defer gpa.free(ext_abs);

    var opened = try cv.source.open(io, gpa, .cwd(), doc_abs);
    defer opened.source.deinit(io, gpa);

    // Attach COLVAR (aligned 1:1 from frame 0), sub/COLVAR (aligned starting at frame 1 -> frame 0 is None!), and outside/EXT.
    const a_colvar = try cv.attached.Attached.start(io, gpa, colvar_abs);
    defer a_colvar.deinit();
    const a_sub = try cv.attached.Attached.start(io, gpa, sub_abs);
    defer a_sub.deinit();
    const a_ext = try cv.attached.Attached.start(io, gpa, ext_abs);
    defer a_ext.deinit();
    for ([_]*cv.attached.Attached{ a_colvar, a_sub, a_ext }) |a| {
        for (0..2000) |_| {
            a.lock();
            const done = a.state != .reading;
            a.unlock();
            if (done) break;
            try io.sleep(.fromMilliseconds(1), .awake);
        }
    }
    // Offset sub/COLVAR by 1 frame so frame 0 falls BEFORE its first row -> None!
    a_sub.lock();
    a_sub.alignment = cv.alignment.Alignment.byHand(1.0, 1.0);
    a_sub.unlock();

    // Edit frame 1: stretch H-H distance from 2.0 -> 5.0 (energy dropped on edited atoms, file energy -20.0 preserved).
    var session = cv.edit.EditSession.init(gpa);
    defer session.deinit();
    {
        var tx = try session.begin(1, opened.source.memory[1]);
        defer tx.deinit();
        tx.atoms.positions[1][2] = 5.0;
        try testing.expect(try tx.commit());
    }

    const sources = [_]*cv.attached.Attached{ a_colvar, a_sub, a_ext };
    var snap = try ScanSnapshot.capture(gpa, doc_abs, &opened.source, &session, &sources);
    defer snap.deinit(gpa);

    const rt = runtime_mod.Runtime.init(io, gpa, .{}) catch |err| {
        if (@import("builtin").os.tag == .windows and err == error.PythonNotFound) return error.SkipZigTest;
        return err;
    };
    defer rt.deinit();

    // 1. Geometry helper reads edited frame 1 live (5.0 Å) and is NOT stale!
    {
        var col: ScalarCollector = .{ .gpa = gpa };
        defer col.deinit();
        var out = rt.eval(.{ .scan_scalar = .{ .snapshot = &snap, .target = .{ .expr = "d(1, 2)" }, .sink = col.sink() } }).scan;
        defer out.deinit(gpa);
        try testing.expectEqual(ScanOutcome.done, out);
        try testing.expectApproxEqAbs(@as(f64, 1.0), col.values.items[0], 1e-6);
        try testing.expectApproxEqAbs(@as(f64, 5.0), col.values.items[1], 1e-6);
        try testing.expectApproxEqAbs(@as(f64, 3.0), col.values.items[2], 1e-6);
        try testing.expectEqualSlices(bool, &.{ false, false, false }, col.stale.items);
    }

    // 2. Accessing `energy` returns file energy on edited frame 1 (-20.0) and marks ONLY frame 1 stale!
    {
        var col: ScalarCollector = .{ .gpa = gpa };
        defer col.deinit();
        var out = rt.eval(.{ .scan_scalar = .{ .snapshot = &snap, .target = .{ .expr = "d(1, 2) + energy" }, .sink = col.sink() } }).scan;
        defer out.deinit(gpa);
        try testing.expectEqual(ScanOutcome.done, out);
        try testing.expectApproxEqAbs(@as(f64, -9.0), col.values.items[0], 1e-6);
        try testing.expectApproxEqAbs(@as(f64, -15.0), col.values.items[1], 1e-6);
        try testing.expectApproxEqAbs(@as(f64, -27.0), col.values.items[2], 1e-6);
        try testing.expectEqualSlices(bool, &.{ false, true, false }, col.stale.items);
    }

    // 3. Short-circuit `and`: when `energy` is NOT evaluated on edited frame 1, `stale` stays false!
    {
        var r_short = rt.eval(.{ .bool_frame = .{ .snapshot = &snap, .target = .{ .expr = "d(1, 2) < 2.0 and energy < 0" }, .frame_index = 1 } }).bool_;
        defer r_short.deinit(gpa);
        try testing.expectEqual(BoolSample{ .matched = false, .stale = false }, r_short.ok);

        var r_eval = rt.eval(.{ .bool_frame = .{ .snapshot = &snap, .target = .{ .expr = "d(1, 2) > 2.0 and energy < 0" }, .frame_index = 1 } }).bool_;
        defer r_eval.deinit(gpa);
        try testing.expectEqual(BoolSample{ .matched = true, .stale = true }, r_eval.ok);
    }

    // 4. `data("COLVAR", "cv1")` resolves relative to doc_path, marks edited frame 1 stale.
    {
        var col: ScalarCollector = .{ .gpa = gpa };
        defer col.deinit();
        var out = rt.eval(.{ .scan_scalar = .{ .snapshot = &snap, .target = .{ .expr = "data('COLVAR', 'cv1')" }, .sink = col.sink() } }).scan;
        defer out.deinit(gpa);
        try testing.expectEqual(ScanOutcome.done, out);
        try testing.expectApproxEqAbs(@as(f64, 100.0), col.values.items[0], 1e-6);
        try testing.expectApproxEqAbs(@as(f64, 200.0), col.values.items[1], 1e-6);
        try testing.expectApproxEqAbs(@as(f64, 300.0), col.values.items[2], 1e-6);
        try testing.expectEqualSlices(bool, &.{ false, true, false }, col.stale.items);
    }

    // 5. `data("sub/COLVAR", "cv1")`: frame 0 is outside aligned rows -> None -> NaN; frames 1 & 2 return 5.0 & 6.0.
    {
        var col: ScalarCollector = .{ .gpa = gpa };
        defer col.deinit();
        var out = rt.eval(.{ .scan_scalar = .{ .snapshot = &snap, .target = .{ .expr = "data('sub/COLVAR', 'cv1')" }, .sink = col.sink() } }).scan;
        defer out.deinit(gpa);
        try testing.expectEqual(ScanOutcome.done, out);
        try testing.expect(std.math.isNan(col.values.items[0]));
        try testing.expectApproxEqAbs(@as(f64, 5.0), col.values.items[1], 1e-6);
        try testing.expectApproxEqAbs(@as(f64, 6.0), col.values.items[2], 1e-6);
        try testing.expectEqualSlices(bool, &.{ false, true, false }, col.stale.items);
    }

    // 6. Absolute path works; bare basename "EXT" strictly raises ValueError; unknown variable raises ValueError.
    {
        const abs_expr = try std.fmt.allocPrint(gpa, "data('{s}', 'cv1')", .{ext_abs});
        defer gpa.free(abs_expr);
        var r = rt.eval(.{ .scalar_frame = .{ .snapshot = &snap, .target = .{ .expr = abs_expr }, .frame_index = 0 } }).scalar;
        defer r.deinit(gpa);
        try testing.expectApproxEqAbs(@as(f64, 100.0), r.ok.value, 1e-6);
    }
    for ([_][]const u8{
        "data('EXT', 'cv1')",
        "data('COLVAR', 'no_such_var')",
        "data('', 'cv1')",
    }) |bad_expr| {
        var r = rt.eval(.{ .scalar_frame = .{ .snapshot = &snap, .target = .{ .expr = bad_expr }, .frame_index = 0 } }).scalar;
        defer r.deinit(gpa);
        try testing.expect(r == .failed);
        try testing.expect(std.mem.indexOf(u8, r.failed.message, "ValueError") != null);
    }

    // 7. Unsaved document (`doc_path == null`) strictly rejects relative paths in `data(...)`.
    {
        var unsaved = try ScanSnapshot.capture(gpa, null, &opened.source, &session, &sources);
        defer unsaved.deinit(gpa);
        var r = rt.eval(.{ .scalar_frame = .{ .snapshot = &unsaved, .target = .{ .expr = "data('COLVAR', 'cv1')" }, .frame_index = 0 } }).scalar;
        defer r.deinit(gpa);
        try testing.expect(r == .failed);
        try testing.expect(std.mem.indexOf(u8, r.failed.message, "ValueError") != null);
    }
}

test "Slice 4: bool scans, missing None/NaN/Inf, strict errors with frame number, chunking, cancellation, and streamed files" {
    const gpa = testing.allocator;
    const io = testing.io;

    // Build a 10-frame streamed Indexed XYZ file on disk.
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var xyz_text: Io.Writer.Allocating = .init(gpa);
    defer xyz_text.deinit();
    for (0..10) |i| {
        try xyz_text.writer.print("2\nenergy=-{d}.0\nH 0 0 0\nH 0 0 {d}.0\n", .{ i + 1, i + 1 });
    }
    try tmp.dir.writeFile(io, .{ .sub_path = "stream.xyz", .data = xyz_text.written() });
    const file = try tmp.dir.openFile(io, "stream.xyz", .{});
    var source: cv.source.Source = .{ .xyz = try cv.formats.xyz.Indexed.open(io, gpa, file) };
    defer source.deinit(io, gpa);

    var session = cv.edit.EditSession.init(gpa);
    defer session.deinit();
    var snap = try ScanSnapshot.capture(gpa, null, &source, &session, &.{});
    defer snap.deinit(gpa);

    const rt = runtime_mod.Runtime.init(io, gpa, .{}) catch |err| {
        if (@import("builtin").os.tag == .windows and err == error.PythonNotFound) return error.SkipZigTest;
        return err;
    };
    defer rt.deinit();

    // 1. Syntax error fails immediately before scanning (even on empty range), with frame_index == null.
    {
        var col: ScalarCollector = .{ .gpa = gpa };
        defer col.deinit();
        var out = rt.eval(.{ .scan_scalar = .{ .snapshot = &snap, .target = .{ .expr = "d(1, 2" }, .opts = .{ .start_frame = 5, .end_frame = 5 }, .sink = col.sink() } }).scan;
        defer out.deinit(gpa);
        try testing.expect(out == .failed);
        try testing.expectEqual(@as(?usize, null), out.failed.frame_index);
        try testing.expect(std.mem.indexOf(u8, out.failed.message, "SyntaxError") != null);
    }

    // 2. Scalar None / NaN / +Inf / -Inf all map cleanly to NaN.
    {
        var col: ScalarCollector = .{ .gpa = gpa };
        defer col.deinit();
        const expr = "None if frame == 1 else (float('nan') if frame == 2 else (float('inf') if frame == 3 else (float('-inf') if frame == 4 else d(1, 2))))";
        var out = rt.eval(.{ .scan_scalar = .{ .snapshot = &snap, .target = .{ .expr = expr }, .opts = .{ .chunk_size = 3 }, .sink = col.sink() } }).scan;
        defer out.deinit(gpa);
        try testing.expectEqual(ScanOutcome.done, out);
        try testing.expectEqual(@as(usize, 4), col.chunks); // 3 + 3 + 3 + 1
        try testing.expectEqual(@as(usize, 10), col.values.items.len);
        for (0..4) |i| try testing.expect(std.math.isNan(col.values.items[i]));
        for (4..10) |i| try testing.expectApproxEqAbs(@as(f64, @floatFromInt(i + 1)), col.values.items[i], 1e-6);
    }

    // 3. Boolean scan: None / NaN / Inf / -Inf map cleanly to false; subrange start..end respected.
    {
        var bcol: BoolCollector = .{ .gpa = gpa };
        defer bcol.deinit();
        const expr = "None if frame == 3 else (float('nan') if frame == 4 else (float('inf') if frame == 5 else (d(1, 2) >= 6.0)))";
        var out = rt.eval(.{ .scan_bool = .{ .snapshot = &snap, .target = .{ .expr = expr }, .opts = .{ .start_frame = 2, .end_frame = 8, .chunk_size = 3 }, .sink = bcol.sink() } }).scan;
        defer out.deinit(gpa);
        try testing.expectEqual(ScanOutcome.done, out);
        try testing.expectEqual(@as(usize, 2), bcol.chunks);
        try testing.expectEqual(@as(usize, 8), bcol.last_end);
        // Frames 0-based 2..8 => 1-based 3..8: frames 3,4,5 -> None/nan/inf -> false; frames 6,7,8 (0-based 5,6,7) -> true!
        try testing.expectEqualSlices(usize, &.{ 5, 6, 7 }, bcol.matches.items);
    }

    // 4. Runtime exception aborts immediately with exact 0-based frame_index & 1-based formatUser.
    {
        var col: ScalarCollector = .{ .gpa = gpa };
        defer col.deinit();
        var out = rt.eval(.{ .scan_scalar = .{ .snapshot = &snap, .target = .{ .expr = "1.0 / (frame - 4)" }, .opts = .{ .chunk_size = 2 }, .sink = col.sink() } }).scan;
        defer out.deinit(gpa);
        try testing.expect(out == .failed);
        try testing.expectEqual(@as(?usize, 3), out.failed.frame_index); // 0-based 3 == 1-based frame 4
        const user_msg = try out.failed.formatUser(gpa);
        defer gpa.free(user_msg);
        try testing.expect(std.mem.startsWith(u8, user_msg, "Frame 4: ZeroDivisionError"));
        // Only the first chunk (frames 0, 1) was delivered before aborting on frame 3.
        try testing.expectEqual(@as(usize, 2), col.values.items.len);
    }

    // 5. Atomic cancellation mid-scan stops cleanly after chunk 1.
    {
        const CancelAfterOne = struct {
            cancel: std.atomic.Value(bool) = .init(false),
            seen_frames: usize = 0,

            fn onChunk(ctx: ?*anyopaque, chunk: ScalarChunk) void {
                const self: *@This() = @ptrCast(@alignCast(ctx.?));
                self.seen_frames += chunk.values.len;
                self.cancel.store(true, .release);
            }
        };
        var stopper: CancelAfterOne = .{};
        var out = rt.eval(.{ .scan_scalar = .{
            .snapshot = &snap,
            .target = .{ .expr = "d(1, 2)" },
            .opts = .{ .chunk_size = 3, .cancel = &stopper.cancel },
            .sink = .{ .ctx = &stopper, .on_chunk = CancelAfterOne.onChunk },
        } }).scan;
        defer out.deinit(gpa);
        try testing.expectEqual(ScanOutcome.cancelled, out);
        try testing.expectEqual(@as(usize, 3), stopper.seen_frames);
    }
}
