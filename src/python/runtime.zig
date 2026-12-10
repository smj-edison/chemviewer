//! CPython 3.9+ worker thread, `cv` module bindings, and UI-thread request/reply
//! bridge (D36).
//!
//! Architecture:
//! - One process-wide CPython interpreter (`global_abi`), initialized once on
//!   demand with `Py_InitializeEx(0)` and its GIL immediately released.
//! - Each `Runtime` owns a dedicated `std.Io` worker thread that acquires the
//!   GIL while executing Python snippets, and releases the GIL (`PyEval_SaveThread`)
//!   while waiting for the UI thread to service a `cv.*` command or query.
//! - Every `cv.<cmd>` wrapper is comptime-generated from `cv.commands.Command`
//!   field metadata, guaranteeing 1-to-1 parity with `Command.formatPython`.
const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const cv = @import("chemviewer");
const commands = cv.commands;
const Command = commands.Command;
const AtomId = commands.AtomId;
const FrameId = commands.FrameId;
const abi_mod = @import("abi.zig");
pub const scan = @import("scan.zig");
const Abi = abi_mod.Abi;
const PyObject = abi_mod.PyObject;
const PyMethodDef = abi_mod.PyMethodDef;
const Py_ssize_t = abi_mod.Py_ssize_t;

pub const Query = union(enum) {
    frame: void,
    frame_count: void,
    selected: void,
    sources: void,
    matches: void,
    variables: void,
    variable_values: struct { name: []const u8 },
    positions: struct { frame: ?FrameId = null },
    numbers: struct { frame: ?FrameId = null },
    elements: struct { frame: ?FrameId = null },
    energy: struct { frame: ?FrameId = null },
    cell: struct { frame: ?FrameId = null },
    pbc: struct { frame: ?FrameId = null },
    distance: struct { i: AtomId, j: AtomId, frame: ?FrameId = null },
    angle: struct { i: AtomId, j: AtomId, k: AtomId, frame: ?FrameId = null },
    dihedral: struct { i: AtomId, j: AtomId, k: AtomId, l: AtomId, frame: ?FrameId = null },

    pub fn deinit(q: *Query, gpa: Allocator) void {
        switch (q.*) {
            .variable_values => |v| if (v.name.len > 0) gpa.free(v.name),
            else => {},
        }
        q.* = undefined;
    }
};

pub const AddVariableCallable = struct {
    /// Owned Python callable reference (released with GIL on deinit unless `transferred`).
    callable: *PyObject,
    abi: *const Abi,
    name: []u8,
    unit: ?[]u8 = null,
    plot: bool = true,
    zero_indexed: bool = false,
    transferred: bool = false,

    pub fn deinit(c: *AddVariableCallable, gpa: Allocator) void {
        if (!c.transferred) {
            const gs = c.abi.PyGILState_Ensure();
            defer c.abi.PyGILState_Release(gs);
            c.abi.decRef(c.callable);
        }
        gpa.free(c.name);
        if (c.unit) |u| gpa.free(u);
        c.* = undefined;
    }
};

pub const FindCallable = struct {
    abi: *const Abi,
    callable: *PyObject,
    label: []u8,
    start: ?FrameId = null,
    end: ?FrameId = null,
    zero_indexed: bool = false,

    pub fn deinit(fc: *FindCallable, gpa: Allocator) void {
        const abi = fc.abi;
        const gs = abi.PyGILState_Ensure();
        defer abi.PyGILState_Release(gs);
        abi.decRef(fc.callable);
        gpa.free(fc.label);
        fc.* = undefined;
    }
};

pub const LeaveKind = enum { open, reload, close, paste };

pub const FinishOp = union(enum) {
    goto: usize,
    diff_ref: usize,
    save,
    leaving: struct { document: u64, kind: LeaveKind },
    find,
    computed: u64,
};

pub const Request = union(enum) {
    command: Command,
    query: Query,
    find_callable: FindCallable,
    add_variable_callable: AddVariableCallable,
    /// Sent by the worker after `StepReply.await.signal` fires so the UI reaps/commits.
    finish: FinishOp,

    pub fn deinit(r: *Request, gpa: Allocator) void {
        switch (r.*) {
            .command => |*c| c.deinit(gpa),
            .query => |*q| q.deinit(gpa),
            .find_callable => |*fc| fc.deinit(gpa),
            .add_variable_callable => |*c| c.deinit(gpa),
            .finish => {},
        }
        r.* = undefined;
    }
};

pub const BridgeRequest = struct {
    seq: u64,
    request: Request,
    zero_indexed: bool,

    pub fn deinit(br: *BridgeRequest, gpa: Allocator) void {
        br.request.deinit(gpa);
    }
};

pub const StepReply = union(enum) {
    /// Command or query completed synchronously on the UI thread.
    done: Reply,
    /// Command started an asynchronous operation; the worker waits on `signal`
    /// (racing against `stop()` / shutdown), then sends `.finish` back to the UI.
    /// Ownership of one `Signal` reference transfers to the worker.
    await: struct {
        signal: *cv.Signal,
        finish: FinishOp,
    },

    pub fn deinit(sr: *StepReply, gpa: Allocator) void {
        switch (sr.*) {
            .done => |*r| r.deinit(gpa),
            .await => |a| a.signal.release(gpa),
        }
        sr.* = .{ .done = Reply.okNone() };
    }
};

pub const WaitEvent = union(enum) {
    request: BridgeRequest,
    output: OutputChunk,
};

pub const EvalOp = union(enum) {
    scan_scalar: struct {
        snapshot: *const scan.ScanSnapshot,
        target: scan.Target,
        opts: scan.ScanOptions = .{},
        sink: scan.ScalarSink,
    },
    scan_bool: struct {
        snapshot: *const scan.ScanSnapshot,
        target: scan.Target,
        opts: scan.ScanOptions = .{},
        sink: scan.BoolSink,
    },
    scalar_frame: struct {
        snapshot: *const scan.ScanSnapshot,
        target: scan.Target,
        frame_index: usize,
        zero_indexed: bool = false,
    },
    bool_frame: struct {
        snapshot: *const scan.ScanSnapshot,
        target: scan.Target,
        frame_index: usize,
        zero_indexed: bool = false,
    },
};

pub const EvalResult = union(enum) {
    scan: scan.ScanOutcome,
    scalar: scan.ScalarEvalResult,
    bool_: scan.BoolEvalResult,
};

pub const PyValue = union(enum) {
    none: void,
    int: i64,
    float: f64,
    bool_: bool,
    string: []u8,
    int_list: []i64,
    str_list: [][]u8,
    vec3_list: [][3]f64,
    /// Per-frame floats where non-finite (`NaN`) encodes Python `None`.
    opt_float_list: []f64,
    cell: [3][3]f64,
    pbc: [3]bool,
    /// 1-based index returned to Python (adjusted by -1 when `zero_indexed`).
    index: i64,
    /// 1-based index list returned to Python (each adjusted by -1 when `zero_indexed`).
    index_list: []i64,

    pub fn deinit(v: *PyValue, gpa: Allocator) void {
        switch (v.*) {
            .none, .int, .float, .bool_, .cell, .pbc, .index => {},
            .string => |s| gpa.free(s),
            .int_list => |l| gpa.free(l),
            .index_list => |l| gpa.free(l),
            .str_list => |l| {
                for (l) |s| gpa.free(s);
                gpa.free(l);
            },
            .vec3_list => |l| gpa.free(l),
            .opt_float_list => |l| gpa.free(l),
        }
        v.* = .none;
    }
};

pub const ExcKind = enum {
    runtime,
    value,
    index,
    type_,
    keyboard_interrupt,
};

pub const Reply = union(enum) {
    ok: PyValue,
    err: struct { kind: ExcKind, message: []u8 },

    pub fn okNone() Reply {
        return .{ .ok = .none };
    }

    pub fn makeErr(gpa: Allocator, kind: ExcKind, comptime fmt: []const u8, args: anytype) Allocator.Error!Reply {
        return .{ .err = .{ .kind = kind, .message = try std.fmt.allocPrint(gpa, fmt, args) } };
    }

    pub fn deinit(r: *Reply, gpa: Allocator) void {
        switch (r.*) {
            .ok => |*v| v.deinit(gpa),
            .err => |e| gpa.free(e.message),
        }
        r.* = .{ .ok = .none };
    }
};

pub const OutputChunk = struct {
    is_err: bool,
    text: []u8,
};

pub const JobMode = enum {
    /// Interactive single/multi-line console snippet (prints expression values).
    interactive,
    /// File/script execution (`Py_file_input`, no automatic expression printing).
    file,
    /// Single line fed to the `--repl` `codeop` accumulator.
    repl_line,
    /// EOF signal for `--repl` to execute any buffered incomplete block.
    repl_eof,
};

pub const WakeFn = *const fn (?*anyopaque) void;

pub const Options = struct {
    explicit_python: ?[]const u8 = null,
    remembered_python: []const u8 = "",
    mirror_stdio: bool = false,
    wake_fn: ?WakeFn = null,
    wake_ctx: ?*anyopaque = null,
};

/// Process-wide CPython interpreter state (initialized once; never finalized
/// mid-process so C extensions and sequential unit tests remain safe).
var global_init_mutex: Io.Mutex = .init;
var global_abi: ?Abi = null;
var global_exe: []u8 = &.{};
var global_version: [2]u32 = .{ 0, 0 };

fn ensureGlobalAbi(io: Io, explicit: ?[]const u8, remembered: []const u8) abi_mod.Error!*const Abi {
    global_init_mutex.lockUncancelable(io);
    defer global_init_mutex.unlock(io);
    if (global_abi) |*a| return a;

    // Permanent process-lifetime allocations use page_allocator so unit test
    // leak detectors only track per-Runtime allocations.
    const perm = std.heap.page_allocator;
    var probe = try abi_mod.discover(io, perm, explicit, remembered);
    errdefer probe.deinit(perm);

    var a = try Abi.load(perm, probe.lib_path);
    try a.initInterpreter(&probe);
    // Release the main GIL immediately so worker threads can acquire via PyGILState_Ensure.
    _ = a.PyEval_SaveThread();

    global_abi = a;
    global_exe = probe.exe_path;
    global_version = .{ probe.version_major, probe.version_minor };
    // Free remaining probe slices (keep exe_path).
    perm.free(probe.lib_path);
    perm.free(probe.prefix);
    for (probe.sys_paths) |s| perm.free(s);
    perm.free(probe.sys_paths);
    return &global_abi.?;
}

const CapsuleCtx = struct {
    rt: *Runtime,
    zero_indexed: bool,
};

const capsule_name: [:0]const u8 = "chemviewer.cv";

pub const Runtime = struct {
    io: Io,
    gpa: Allocator,
    abi: *const Abi,
    mirror_stdio: bool,
    wake_fn: ?WakeFn,
    wake_ctx: ?*anyopaque,

    /// Heap-allocated contexts stored inside Python capsules for 1-based and 0-based `cv`.
    ctx_one: CapsuleCtx = undefined,
    ctx_zero: CapsuleCtx = undefined,

    /// Compact shared state guarded by `state_mu`; blocking waits use `std.Io`
    /// queues (`jobs`, `requests`, `replies`, `outputs`) and one-shot events/signals.
    state_mu: Io.Mutex = .init,
    ready_ev: Io.Event = .unset,
    init_ok: bool = false,
    stopping: bool = false,
    stopping_atomic: std.atomic.Value(bool) = .init(false),
    worker_tid: std.atomic.Value(c_ulong) = .init(0),
    active_scans: usize = 0,
    scans_drained: Io.Event = .unset,
    scan_env: ?scan.ScanEnv = null,

    worker: ?Io.Future(void) = null,

    /// Active job state (guarded by `state_mu`).
    running: bool = false,
    last_job_failed: bool = false,
    repl_more: bool = false,
    cancel_requested: bool = false,
    job_cancel: ?*cv.Signal = null,
    job_done: ?*cv.Signal = null,

    /// In-flight UI round-trip tracking (guarded by `state_mu`).
    next_seq: u64 = 1,
    active_req_seq: u64 = 0,
    in_round_trip: bool = false,

    /// `std.Io` queues (buffers live inline on heap-allocated `Runtime`).
    job_buf: [1]Job = undefined,
    jobs: Io.Queue(Job) = undefined,
    req_buf: [1]BridgeRequest = undefined,
    requests: Io.Queue(BridgeRequest) = undefined,
    reply_buf: [4]ReplyEnvelope = undefined,
    replies: Io.Queue(ReplyEnvelope) = undefined,
    output_buf: [512]OutputChunk = undefined,
    outputs: Io.Queue(OutputChunk) = undefined,

    const Job = struct {
        code: []u8,
        mode: JobMode,
        filename: []u8,
    };

    const ReplyEnvelope = union(enum) {
        reply: struct { seq: u64, step: StepReply },
        interrupted: u64,
    };

    pub fn init(io: Io, gpa: Allocator, opts: Options) !*Runtime {
        const a = try ensureGlobalAbi(io, opts.explicit_python, opts.remembered_python);
        const rt = try gpa.create(Runtime);
        errdefer gpa.destroy(rt);
        rt.* = .{
            .io = io,
            .gpa = gpa,
            .abi = a,
            .mirror_stdio = opts.mirror_stdio,
            .wake_fn = opts.wake_fn,
            .wake_ctx = opts.wake_ctx,
        };
        rt.ctx_one = .{ .rt = rt, .zero_indexed = false };
        rt.ctx_zero = .{ .rt = rt, .zero_indexed = true };
        rt.jobs = .init(&rt.job_buf);
        rt.requests = .init(&rt.req_buf);
        rt.replies = .init(&rt.reply_buf);
        rt.outputs = .init(&rt.output_buf);
        rt.worker = try io.concurrent(workerMain, .{rt});

        // Wait until the worker finishes initializing its Python namespace.
        rt.ready_ev.waitUncancelable(io);
        if (!rt.init_ok) {
            rt.deinit();
            return error.ProbeFailed;
        }
        return rt;
    }

    /// Permanently mark this Runtime as shutting down so no new jobs can be
    /// submitted and any blocked queues, signals, or `waitIdle` calls unblock.
    pub fn beginShutdown(rt: *Runtime) void {
        rt.stopping_atomic.store(true, .release);
        const sigs = blk: {
            rt.state_mu.lockUncancelable(rt.io);
            defer rt.state_mu.unlock(rt.io);
            rt.stopping = true;
            rt.cancel_requested = true;
            rt.active_req_seq = 0;
            const cs = if (rt.job_cancel) |s| s.acquire() else null;
            const ds = if (rt.job_done) |s| s.acquire() else null;
            break :blk .{ cs, ds };
        };
        if (sigs[0]) |s| {
            defer s.release(rt.gpa);
            s.fire(rt.io);
        }
        if (sigs[1]) |s| {
            defer s.release(rt.gpa);
            s.fire(rt.io);
        }
        rt.jobs.close(rt.io);
        rt.requests.close(rt.io);
        rt.replies.close(rt.io);
        rt.outputs.close(rt.io);
        rt.injectKeyboardInterrupt();
    }

    pub fn deinit(rt: *Runtime) void {
        rt.beginShutdown();
        if (rt.worker) |*w| w.await(rt.io);

        // Drain any remaining queued items after the worker has exited.
        var jb: [1]Job = undefined;
        while ((rt.jobs.getUncancelable(rt.io, &jb, 0) catch 0) == 1) {
            rt.gpa.free(jb[0].code);
            rt.gpa.free(jb[0].filename);
        }
        var rb: [1]BridgeRequest = undefined;
        while ((rt.requests.getUncancelable(rt.io, &rb, 0) catch 0) == 1) {
            rb[0].deinit(rt.gpa);
        }
        var env_b: [4]ReplyEnvelope = undefined;
        while (true) {
            const n = rt.replies.getUncancelable(rt.io, &env_b, 0) catch 0;
            if (n == 0) break;
            for (env_b[0..n]) |*env| switch (env.*) {
                .reply => |*r| r.step.deinit(rt.gpa),
                .interrupted => {},
            };
        }
        var ob: [32]OutputChunk = undefined;
        while (true) {
            const n = rt.outputs.getUncancelable(rt.io, &ob, 0) catch 0;
            if (n == 0) break;
            for (ob[0..n]) |chunk| rt.gpa.free(chunk.text);
        }
        if (rt.job_cancel) |s| s.release(rt.gpa);
        if (rt.job_done) |s| s.release(rt.gpa);
        rt.gpa.destroy(rt);
    }

    pub fn pythonExe() []const u8 {
        return global_exe;
    }

    pub fn pythonVersion() [2]u32 {
        return global_version;
    }

    pub fn isRunning(rt: *Runtime) bool {
        rt.state_mu.lockUncancelable(rt.io);
        defer rt.state_mu.unlock(rt.io);
        return rt.running;
    }

    pub fn isCancelRequested(rt: *Runtime) bool {
        rt.state_mu.lockUncancelable(rt.io);
        defer rt.state_mu.unlock(rt.io);
        return rt.cancel_requested;
    }

    pub fn lastJobFailed(rt: *Runtime) bool {
        rt.state_mu.lockUncancelable(rt.io);
        defer rt.state_mu.unlock(rt.io);
        return rt.last_job_failed;
    }

    pub fn replNeedsMore(rt: *Runtime) bool {
        rt.state_mu.lockUncancelable(rt.io);
        defer rt.state_mu.unlock(rt.io);
        return rt.repl_more;
    }

    /// Block the calling thread until no job is pending or running (or Runtime is stopping).
    pub fn waitIdle(rt: *Runtime) void {
        const done_sig: ?*cv.Signal = blk: {
            rt.state_mu.lockUncancelable(rt.io);
            defer rt.state_mu.unlock(rt.io);
            if (!rt.running or rt.stopping) break :blk null;
            break :blk if (rt.job_done) |s| s.acquire() else null;
        };
        if (done_sig) |s| {
            defer s.release(rt.gpa);
            s.waitUncancelable(rt.io);
        }
    }

    /// Submit a Python snippet to run asynchronously on the worker thread.
    /// Returns `error.Busy` if a script is already running, or `error.Stopping` during shutdown.
    pub fn submit(rt: *Runtime, code: []const u8, mode: JobMode, filename: []const u8) error{ Busy, Stopping, OutOfMemory }!void {
        const owned_code = try rt.gpa.dupe(u8, code);
        errdefer rt.gpa.free(owned_code);
        const owned_file = try rt.gpa.dupe(u8, filename);
        errdefer rt.gpa.free(owned_file);
        const cancel_sig = try cv.Signal.create(rt.gpa);
        errdefer cancel_sig.release(rt.gpa);
        const done_sig = try cv.Signal.create(rt.gpa);
        errdefer done_sig.release(rt.gpa);

        const old_sigs = blk: {
            rt.state_mu.lockUncancelable(rt.io);
            defer rt.state_mu.unlock(rt.io);
            if (rt.stopping) return error.Stopping;
            if (rt.running) return error.Busy;
            const prev_cancel = rt.job_cancel;
            const prev_done = rt.job_done;
            rt.job_cancel = cancel_sig;
            rt.job_done = done_sig;
            rt.running = true;
            rt.cancel_requested = false;
            rt.last_job_failed = false;
            break :blk .{ prev_cancel, prev_done };
        };
        if (old_sigs[0]) |s| s.release(rt.gpa);
        if (old_sigs[1]) |s| s.release(rt.gpa);

        rt.jobs.putOneUncancelable(rt.io, .{
            .code = owned_code,
            .mode = mode,
            .filename = owned_file,
        }) catch {
            // `beginShutdown()` raced with submit and closed `jobs`.
            rt.gpa.free(owned_code);
            rt.gpa.free(owned_file);
            const ds: ?*cv.Signal = blk: {
                rt.state_mu.lockUncancelable(rt.io);
                defer rt.state_mu.unlock(rt.io);
                rt.running = false;
                break :blk if (rt.job_done) |s| s.acquire() else null;
            };
            if (ds) |s| {
                defer s.release(rt.gpa);
                s.fire(rt.io);
            }
            return error.Stopping;
        };
    }

    /// Interrupt a running script (aborts any active UI wait or `.await` signal,
    /// and injects `KeyboardInterrupt` into the worker thread if executing Python).
    pub fn stop(rt: *Runtime) void {
        const res = blk: {
            rt.state_mu.lockUncancelable(rt.io);
            defer rt.state_mu.unlock(rt.io);
            rt.cancel_requested = true;
            const cs = if (rt.job_cancel) |s| s.acquire() else null;
            const seq = rt.active_req_seq;
            rt.active_req_seq = 0;
            const inject_async = !rt.in_round_trip;
            break :blk .{ cs, seq, inject_async };
        };
        if (res[0]) |s| {
            defer s.release(rt.gpa);
            s.fire(rt.io);
        }
        if (res[1] != 0) {
            rt.replies.putOneUncancelable(rt.io, .{ .interrupted = res[1] }) catch {};
        }
        if (res[2]) rt.injectKeyboardInterrupt();
    }

    fn injectKeyboardInterrupt(rt: *Runtime) void {
        const tid = rt.worker_tid.load(.acquire);
        if (tid != 0) {
            const gstate = rt.abi.PyGILState_Ensure();
            defer rt.abi.PyGILState_Release(gstate);
            _ = rt.abi.PyThreadState_SetAsyncExc(tid, rt.abi.keyboard_interrupt);
        }
    }

    /// Non-blocking pop of the pending `cv.*` request for the UI thread to execute.
    pub fn takeRequest(rt: *Runtime) ?BridgeRequest {
        var buf: [1]BridgeRequest = undefined;
        const n = rt.requests.getUncancelable(rt.io, &buf, 0) catch return null;
        return if (n == 1) buf[0] else null;
    }

    /// Deliver a `StepReply` (`.done` or `.await`) for `seq` obtained from `takeRequest`
    /// or `waitEvents`. Silently frees `step` if `seq` was already interrupted or closed.
    pub fn deliverStepReply(rt: *Runtime, seq: u64, step: StepReply) void {
        const accept = blk: {
            rt.state_mu.lockUncancelable(rt.io);
            defer rt.state_mu.unlock(rt.io);
            if (rt.stopping or rt.active_req_seq != seq) break :blk false;
            rt.active_req_seq = 0;
            break :blk true;
        };
        if (!accept) {
            var owned = step;
            owned.deinit(rt.gpa);
            return;
        }
        rt.replies.putOneUncancelable(rt.io, .{ .reply = .{ .seq = seq, .step = step } }) catch {
            var owned = step;
            owned.deinit(rt.gpa);
        };
    }

    /// Shorthand for synchronous completion (`StepReply.done`).
    pub fn deliverReply(rt: *Runtime, seq: u64, reply: Reply) void {
        rt.deliverStepReply(seq, .{ .done = reply });
    }

    /// Non-blocking drain of captured stdout/stderr chunks into `out` (caller frees each `.text`).
    pub fn drainOutput(rt: *Runtime, out: *std.ArrayList(OutputChunk)) Allocator.Error!void {
        var buf: [32]OutputChunk = undefined;
        while (true) {
            const n = rt.outputs.getUncancelable(rt.io, &buf, 0) catch break;
            if (n == 0) break;
            out.appendSlice(rt.gpa, buf[0..n]) catch |e| {
                for (buf[0..n]) |chunk| rt.gpa.free(chunk.text);
                return e;
            };
        }
    }

    /// Event-driven wait for headless drivers and tests (`driveUntilIdle`).
    /// Blocks until a `cv.*` request arrives, an output chunk arrives (when
    /// `include_outputs` is true), or the active job finishes (`return 0`).
    /// Captures all concurrently completed `Io.Select` branches so no queued
    /// item is ever dropped or leaked.
    pub fn waitEvents(rt: *Runtime, out_buf: *[3]WaitEvent, include_outputs: bool) usize {
        var req_b: [1]BridgeRequest = undefined;
        if ((rt.requests.getUncancelable(rt.io, &req_b, 0) catch 0) == 1) {
            out_buf[0] = .{ .request = req_b[0] };
            return 1;
        }
        var out_b: [1]OutputChunk = undefined;
        if (include_outputs and (rt.outputs.getUncancelable(rt.io, &out_b, 0) catch 0) == 1) {
            out_buf[0] = .{ .output = out_b[0] };
            return 1;
        }
        const done_sig: *cv.Signal = blk: {
            rt.state_mu.lockUncancelable(rt.io);
            defer rt.state_mu.unlock(rt.io);
            if (!rt.running or rt.stopping) return 0;
            const ds = rt.job_done orelse return 0;
            break :blk ds.acquire();
        };
        defer done_sig.release(rt.gpa);

        if (done_sig.isSet()) {
            var count: usize = 0;
            if ((rt.requests.getUncancelable(rt.io, &req_b, 0) catch 0) == 1) {
                out_buf[count] = .{ .request = req_b[0] };
                count += 1;
            }
            if (include_outputs and (rt.outputs.getUncancelable(rt.io, &out_b, 0) catch 0) == 1) {
                out_buf[count] = .{ .output = out_b[0] };
                count += 1;
            }
            return count;
        }

        const Waiters = struct {
            fn getReq(q: *Io.Queue(BridgeRequest), io: Io) ?BridgeRequest {
                return q.getOne(io) catch null;
            }
            fn getOut(q: *Io.Queue(OutputChunk), io: Io) ?OutputChunk {
                return q.getOne(io) catch null;
            }
            fn waitDone(s: *cv.Signal, io: Io) bool {
                s.wait(io) catch return false;
                return true;
            }
        };
        const Choice = union(enum) {
            req: ?BridgeRequest,
            out: ?OutputChunk,
            done: bool,
        };
        var sel_buf: [3]Choice = undefined;
        var sel: Io.Select(Choice) = .init(rt.io, &sel_buf);

        var count: usize = 0;
        const record = struct {
            fn push(choice: Choice, dest: *[3]WaitEvent, n: *usize) void {
                switch (choice) {
                    .req => |mb| if (mb) |r| {
                        dest[n.*] = .{ .request = r };
                        n.* += 1;
                    },
                    .out => |mo| if (mo) |o| {
                        dest[n.*] = .{ .output = o };
                        n.* += 1;
                    },
                    .done => {},
                }
            }
        }.push;

        const spawned = blk: {
            sel.concurrent(.req, Waiters.getReq, .{ &rt.requests, rt.io }) catch break :blk false;
            if (include_outputs) {
                sel.concurrent(.out, Waiters.getOut, .{ &rt.outputs, rt.io }) catch break :blk false;
            }
            sel.concurrent(.done, Waiters.waitDone, .{ done_sig, rt.io }) catch break :blk false;
            break :blk true;
        };
        if (spawned) {
            if (sel.await()) |first| {
                record(first, out_buf, &count);
            } else |_| {}
        }
        while (sel.cancel()) |extra| {
            record(extra, out_buf, &count);
        }
        if (count > 0) return count;

        // `.done` fired: pick up any last item that landed before idle.
        if ((rt.requests.getUncancelable(rt.io, &req_b, 0) catch 0) == 1) {
            out_buf[count] = .{ .request = req_b[0] };
            count += 1;
        }
        if (include_outputs and (rt.outputs.getUncancelable(rt.io, &out_b, 0) catch 0) == 1) {
            out_buf[count] = .{ .output = out_b[0] };
            count += 1;
        }
        return count;
    }

    /// Borrowed `ScanEnv` for callers ALREADY holding the CPython GIL (e.g. worker-thread
    /// synchronous `cv.add_variable` / `cv.find` wrappers). Returns null if Runtime is stopping.
    pub fn scanEnvLocked(rt: *Runtime) ?scan.ScanEnv {
        rt.state_mu.lockUncancelable(rt.io);
        defer rt.state_mu.unlock(rt.io);
        if (rt.stopping or !rt.init_ok) return null;
        return rt.scan_env;
    }

    fn beginScan(rt: *Runtime) ?scan.ScanEnv {
        rt.state_mu.lockUncancelable(rt.io);
        defer rt.state_mu.unlock(rt.io);
        if (rt.stopping or !rt.init_ok) return null;
        const env = rt.scan_env orelse return null;
        rt.active_scans += 1;
        return env;
    }

    fn endScan(rt: *Runtime) void {
        const fire_drained = blk: {
            rt.state_mu.lockUncancelable(rt.io);
            defer rt.state_mu.unlock(rt.io);
            rt.active_scans -= 1;
            break :blk rt.stopping and rt.active_scans == 0;
        };
        if (fire_drained) rt.scans_drained.set(rt.io);
    }

    /// Single GIL + shutdown-barrier choke point for chunked scans and single-frame
    /// evaluations against this Runtime's Console namespace.
    pub fn eval(rt: *Runtime, op: EvalOp) EvalResult {
        const env = rt.beginScan() orelse return switch (op) {
            .scan_scalar, .scan_bool => .{ .scan = .cancelled },
            .scalar_frame => .{ .scalar = .{ .failed = scan.ScanFailure.static(null, "Python runtime is shutting down") } },
            .bool_frame => .{ .bool_ = .{ .failed = scan.ScanFailure.static(null, "Python runtime is shutting down") } },
        };
        defer rt.endScan();
        const gstate = rt.abi.PyGILState_Ensure();
        defer rt.abi.PyGILState_Release(gstate);
        return switch (op) {
            .scan_scalar => |s| blk: {
                var o = s.opts;
                o.secondary_cancel = &rt.stopping_atomic;
                break :blk .{ .scan = scan.scanScalar(env, rt.io, rt.gpa, s.snapshot, s.target, o, s.sink) };
            },
            .scan_bool => |s| blk: {
                var o = s.opts;
                o.secondary_cancel = &rt.stopping_atomic;
                break :blk .{ .scan = scan.scanBool(env, rt.io, rt.gpa, s.snapshot, s.target, o, s.sink) };
            },
            .scalar_frame => |s| .{ .scalar = scan.evalScalarFrame(env, rt.io, rt.gpa, s.snapshot, s.target, s.frame_index, s.zero_indexed) },
            .bool_frame => |s| .{ .bool_ = scan.evalBoolFrame(env, rt.io, rt.gpa, s.snapshot, s.target, s.frame_index, s.zero_indexed) },
        };
    }

    /// True when the worker thread is actively executing Python (not parked waiting
    /// on a UI-thread `cv.*` reply or async `Signal` where the GIL has been released).
    pub fn isExecutingPython(rt: *Runtime) bool {
        rt.state_mu.lockUncancelable(rt.io);
        defer rt.state_mu.unlock(rt.io);
        return rt.running and !rt.in_round_trip;
    }

    fn wake(rt: *Runtime) void {
        if (rt.wake_fn) |f| f(rt.wake_ctx);
    }

    fn enqueueConsoleLine(rt: *Runtime, is_err: bool, text: []const u8) void {
        if (text.len == 0) return;
        const copy = rt.gpa.dupe(u8, text) catch return;
        const chunk: OutputChunk = .{ .is_err = is_err, .text = copy };
        const n = rt.outputs.putUncancelable(rt.io, &.{chunk}, 0) catch {
            rt.gpa.free(copy);
            return;
        };
        if (n == 1) {
            rt.wake();
            return;
        }
        // Bounded queue full: wake UI and block with GIL released until drained or closed.
        rt.wake();
        const tstate = rt.abi.PyEval_SaveThread();
        defer rt.abi.PyEval_RestoreThread(tstate);
        rt.outputs.putOneUncancelable(rt.io, chunk) catch {
            rt.gpa.free(copy);
        };
    }

    fn clearActiveSeq(rt: *Runtime, seq: u64) void {
        rt.state_mu.lockUncancelable(rt.io);
        defer rt.state_mu.unlock(rt.io);
        if (rt.active_req_seq == seq) rt.active_req_seq = 0;
    }

    fn drainUnclaimedRequest(rt: *Runtime) void {
        var rb: [1]BridgeRequest = undefined;
        if ((rt.requests.getUncancelable(rt.io, &rb, 0) catch 0) == 1) {
            rb[0].deinit(rt.gpa);
        }
    }

    fn setInRoundTrip(rt: *Runtime, active: bool) void {
        rt.state_mu.lockUncancelable(rt.io);
        defer rt.state_mu.unlock(rt.io);
        rt.in_round_trip = active;
    }

    fn awaitSignalOrCancel(rt: *Runtime, sig: *cv.Signal) bool {
        const cancel_sig: *cv.Signal = blk: {
            rt.state_mu.lockUncancelable(rt.io);
            defer rt.state_mu.unlock(rt.io);
            if (rt.cancel_requested or rt.stopping) return false;
            const cs = rt.job_cancel orelse return false;
            break :blk cs.acquire();
        };
        defer cancel_sig.release(rt.gpa);

        // Zero-spawn fast path when already settled.
        if (cancel_sig.isSet()) return false;
        if (sig.isSet()) return !cancel_sig.isSet();

        const Waiter = struct {
            fn waitSig(s: *cv.Signal, io: Io) bool {
                s.wait(io) catch return false;
                return true;
            }
        };
        const Choice = union(enum) {
            done: bool,
            cancelled: bool,
        };
        var sel_buf: [2]Choice = undefined;
        var sel: Io.Select(Choice) = .init(rt.io, &sel_buf);
        defer sel.cancelDiscard();
        sel.concurrent(.done, Waiter.waitSig, .{ sig, rt.io }) catch {
            sig.waitUncancelable(rt.io);
            return !cancel_sig.isSet();
        };
        sel.concurrent(.cancelled, Waiter.waitSig, .{ cancel_sig, rt.io }) catch {
            sig.waitUncancelable(rt.io);
            return !cancel_sig.isSet();
        };
        const chosen = sel.await() catch return false;
        return switch (chosen) {
            .done => !cancel_sig.isSet(),
            .cancelled => false,
        };
    }

    /// Called on the Python worker thread while holding the GIL.
    /// Releases the GIL, submits `initial_req` to the UI thread, awaits either a
    /// synchronous `.done` reply (zero task spawns) or `.await(signal, finish)`
    /// via `Io.Select`, and reacquires the GIL before returning.
    fn roundTripUi(rt: *Runtime, initial_req: Request, zero_indexed: bool) Reply {
        if (scan.in_scan) {
            var r = initial_req;
            r.deinit(rt.gpa);
            return Reply.makeErr(
                rt.gpa,
                .runtime,
                "cv.* commands cannot be called inside a scan; use Frame helpers (d, a, t, energy, data, ...)",
                .{},
            ) catch .{ .ok = .none };
        }
        const tstate = rt.abi.PyEval_SaveThread();
        defer rt.abi.PyEval_RestoreThread(tstate);

        rt.setInRoundTrip(true);
        var exit_reply: Reply = blk: {
            var cur_req = initial_req;
            while (true) {
                const seq = seq_blk: {
                    rt.state_mu.lockUncancelable(rt.io);
                    defer rt.state_mu.unlock(rt.io);
                    if (rt.cancel_requested or rt.stopping) {
                        cur_req.deinit(rt.gpa);
                        break :blk Reply.makeErr(rt.gpa, .keyboard_interrupt, "Interrupted", .{}) catch .{ .ok = .none };
                    }
                    const s = rt.next_seq;
                    rt.next_seq += 1;
                    rt.active_req_seq = s;
                    break :seq_blk s;
                };

                const br: BridgeRequest = .{
                    .seq = seq,
                    .request = cur_req,
                    .zero_indexed = zero_indexed,
                };
                rt.requests.putOneUncancelable(rt.io, br) catch {
                    var owned = br.request;
                    owned.deinit(rt.gpa);
                    rt.clearActiveSeq(seq);
                    break :blk Reply.makeErr(rt.gpa, .keyboard_interrupt, "Interrupted", .{}) catch .{ .ok = .none };
                };
                rt.wake();

                const step_reply: StepReply = wait_loop: while (true) {
                    const env = rt.replies.getOneUncancelable(rt.io) catch {
                        rt.clearActiveSeq(seq);
                        rt.drainUnclaimedRequest();
                        break :blk Reply.makeErr(rt.gpa, .keyboard_interrupt, "Interrupted", .{}) catch .{ .ok = .none };
                    };
                    switch (env) {
                        .interrupted => |iseq| {
                            if (iseq == seq) {
                                rt.clearActiveSeq(seq);
                                rt.drainUnclaimedRequest();
                                break :blk Reply.makeErr(rt.gpa, .keyboard_interrupt, "Interrupted", .{}) catch .{ .ok = .none };
                            }
                        },
                        .reply => |r| {
                            if (r.seq == seq) {
                                rt.clearActiveSeq(seq);
                                break :wait_loop r.step;
                            }
                            var stale = r.step;
                            stale.deinit(rt.gpa);
                        },
                    }
                };

                switch (step_reply) {
                    .done => |reply| break :blk reply,
                    .await => |aw| {
                        defer aw.signal.release(rt.gpa);
                        if (!rt.awaitSignalOrCancel(aw.signal)) {
                            break :blk Reply.makeErr(rt.gpa, .keyboard_interrupt, "Interrupted", .{}) catch .{ .ok = .none };
                        }
                        cur_req = .{ .finish = aw.finish };
                    },
                }
            }
        };

        // Atomically leave round-trip and honour any `stop()` that skipped async
        // exception injection because `in_round_trip` was still true.
        const cancelled_on_exit = blk: {
            rt.state_mu.lockUncancelable(rt.io);
            defer rt.state_mu.unlock(rt.io);
            rt.in_round_trip = false;
            break :blk rt.cancel_requested or rt.stopping;
        };
        if (cancelled_on_exit and !(exit_reply == .err and exit_reply.err.kind == .keyboard_interrupt)) {
            exit_reply.deinit(rt.gpa);
            return Reply.makeErr(rt.gpa, .keyboard_interrupt, "Interrupted", .{}) catch .{ .ok = .none };
        }
        return exit_reply;
    }

    fn workerMain(rt: *Runtime) void {
        // Initialize this Runtime's Python namespace and `cv` module once.
        const globals = rt.setupNamespace();
        {
            rt.state_mu.lockUncancelable(rt.io);
            defer rt.state_mu.unlock(rt.io);
            rt.init_ok = globals != null;
            if (globals == null) rt.stopping = true;
        }
        rt.ready_ev.set(rt.io);

        const g = globals orelse return;
        defer {
            const need_wait = blk: {
                rt.state_mu.lockUncancelable(rt.io);
                defer rt.state_mu.unlock(rt.io);
                if (rt.active_scans == 0) {
                    rt.scan_env = null;
                    break :blk false;
                }
                break :blk true;
            };
            if (need_wait) {
                rt.scans_drained.waitUncancelable(rt.io);
                rt.state_mu.lockUncancelable(rt.io);
                rt.scan_env = null;
                rt.state_mu.unlock(rt.io);
            }
            const gstate = rt.abi.PyGILState_Ensure();
            defer rt.abi.PyGILState_Release(gstate);
            // Restore process sys.stdout/sys.stderr and unregister `chemviewer` from
            // sys.modules BEFORE `Runtime.deinit` destroys `rt`, preventing capsule UAF.
            if (rt.abi.PyDict_GetItemString(g, "_cv_teardown")) |td| {
                const tup = rt.abi.PyTuple_New(0);
                if (tup != null) {
                    const r = rt.abi.PyObject_CallObject(td, tup);
                    rt.abi.decRef(r);
                    rt.abi.decRef(tup);
                    if (rt.abi.PyErr_Occurred() != null) rt.abi.PyErr_Clear();
                }
            }
            rt.abi.decRef(g);
        }

        while (true) {
            const job = rt.jobs.getOneUncancelable(rt.io) catch return;
            defer {
                rt.gpa.free(job.code);
                rt.gpa.free(job.filename);
            }

            const outcome = rt.executeJob(g, job);

            const done_sig: ?*cv.Signal = blk: {
                rt.state_mu.lockUncancelable(rt.io);
                defer rt.state_mu.unlock(rt.io);
                rt.running = false;
                rt.last_job_failed = outcome.failed;
                rt.repl_more = outcome.more;
                break :blk if (rt.job_done) |s| s.acquire() else null;
            };
            if (done_sig) |s| {
                defer s.release(rt.gpa);
                s.fire(rt.io);
            }
            rt.wake();
        }
    }

    fn setupNamespace(rt: *Runtime) ?*PyObject {
        const abi = rt.abi;
        const gstate = abi.PyGILState_Ensure();
        defer abi.PyGILState_Release(gstate);

        const globals = abi.PyDict_New() orelse {
            if (abi.PyErr_Occurred() != null) abi.PyErr_Clear();
            return null;
        };
        var ok = false;
        defer if (!ok) {
            if (abi.PyErr_Occurred() != null) abi.PyErr_Clear();
            abi.decRef(globals);
        };

        const builtins = abi.PyImport_ImportModule("builtins") orelse return null;
        defer abi.decRef(builtins);
        if (abi.PyDict_SetItemString(globals, "__builtins__", builtins) != 0) return null;

        const cv_mod = rt.createCvModule(&rt.ctx_one, "chemviewer") orelse return null;
        defer abi.decRef(cv_mod);
        if (abi.PyDict_SetItemString(globals, "cv", cv_mod) != 0) return null;

        // Register in sys.modules so `import chemviewer as cv` also works.
        if (abi.PyImport_GetModuleDict()) |modules| {
            if (abi.PyDict_SetItemString(modules, "chemviewer", cv_mod) != 0) return null;
        }

        // Install stream writer callback for stdout/stderr capture.
        const cap = abi.PyCapsule_New(&rt.ctx_one, capsule_name.ptr, null) orelse return null;
        defer abi.decRef(cap);
        const mod_name = abi.PyUnicode_FromString("chemviewer") orelse return null;
        defer abi.decRef(mod_name);
        const write_fn = abi.PyCFunction_NewEx(&stream_write_def, cap, mod_name) orelse return null;
        defer abi.decRef(write_fn);
        if (abi.PyDict_SetItemString(globals, "_cv_write_stream", write_fn) != 0) return null;

        const r = abi.PyRun_StringFlags(bootstrap_py, abi_mod.Py_file_input, globals, globals, null) orelse return null;
        abi.decRef(r);
        const user_ns = abi.PyDict_GetItemString(globals, "_cv_user_ns") orelse return null;
        const frame_cls = abi.PyDict_GetItemString(globals, "_CvFrame") orelse return null;
        const globals_cls = abi.PyDict_GetItemString(globals, "_CvFrameGlobals") orelse return null;
        rt.scan_env = .{
            .abi = abi,
            .user_ns = user_ns,
            .frame_cls = frame_cls,
            .globals_cls = globals_cls,
        };
        ok = true;
        return globals;
    }

    const JobOutcome = struct { failed: bool, more: bool = false };

    fn executeJob(rt: *Runtime, globals: *PyObject, job: Job) JobOutcome {
        const abi = rt.abi;
        const gstate = abi.PyGILState_Ensure();
        defer abi.PyGILState_Release(gstate);
        defer if (abi.PyErr_Occurred() != null) abi.PyErr_Clear();

        rt.worker_tid.store(abi.PyThread_get_thread_ident(), .release);
        defer rt.worker_tid.store(0, .release);

        // Re-bind active stream redirector to this Runtime's writer callback
        // (supports multiple sequential Runtimes in tests cleanly).
        if (abi.PyDict_GetItemString(globals, "_cv_activate_streams")) |act| {
            const tup = abi.PyTuple_New(0);
            if (tup != null) {
                const ar = abi.PyObject_CallObject(act, tup);
                abi.decRef(ar);
                abi.decRef(tup);
                if (abi.PyErr_Occurred() != null) abi.PyErr_Clear();
            }
        }

        const runner = abi.PyDict_GetItemString(globals, "_cv_exec") orelse return .{ .failed = true };
        const py_code = abi.PyUnicode_FromStringAndSize(job.code.ptr, @intCast(job.code.len)) orelse return .{ .failed = true };
        defer abi.decRef(py_code);
        const mode_str: [:0]const u8 = switch (job.mode) {
            .interactive => "interactive",
            .file => "file",
            .repl_line => "repl_line",
            .repl_eof => "repl_eof",
        };
        const py_mode = abi.PyUnicode_FromString(mode_str.ptr) orelse return .{ .failed = true };
        defer abi.decRef(py_mode);
        const py_file = abi.PyUnicode_FromStringAndSize(job.filename.ptr, @intCast(job.filename.len)) orelse return .{ .failed = true };
        defer abi.decRef(py_file);

        const args = abi.PyTuple_New(3) orelse return .{ .failed = true };
        defer abi.decRef(args);
        abi.incRef(py_code);
        abi.incRef(py_mode);
        abi.incRef(py_file);
        _ = abi.PyTuple_SetItem(args, 0, py_code);
        _ = abi.PyTuple_SetItem(args, 1, py_mode);
        _ = abi.PyTuple_SetItem(args, 2, py_file);

        const res = abi.PyObject_CallObject(runner, args) orelse return .{ .failed = true };
        defer abi.decRef(res);
        // `_cv_exec` returns 0 on ok, 1 on error, 2 when `--repl` needs more lines.
        const code = abi.PyLong_AsLongLong(res);
        if (abi.PyErr_Occurred() != null) return .{ .failed = true };
        return .{ .failed = code == 1, .more = code == 2 };
    }

    fn createCvModule(rt: *Runtime, ctx: *CapsuleCtx, name: [:0]const u8) ?*PyObject {
        const abi = rt.abi;
        const mod = abi.PyModule_New(name.ptr) orelse return null;
        var ok = false;
        defer if (!ok) {
            if (abi.PyErr_Occurred() != null) abi.PyErr_Clear();
            abi.decRef(mod);
        };

        const cap = abi.PyCapsule_New(ctx, capsule_name.ptr, null) orelse return null;
        defer abi.decRef(cap);
        const mod_name = abi.PyUnicode_FromString(name.ptr) orelse return null;
        defer abi.decRef(mod_name);

        // Register every comptime-generated Command wrapper.
        inline for (std.enums.values(Command.Tag), 0..) |tag, idx| {
            const fn_obj = abi.PyCFunction_NewEx(&command_method_defs[idx], cap, mod_name) orelse return null;
            if (abi.PyModule_AddObject(mod, @tagName(tag), fn_obj) != 0) {
                abi.decRef(fn_obj);
                return null;
            }
        }
        // Register every Query wrapper.
        inline for (std.enums.values(std.meta.Tag(Query)), 0..) |tag, idx| {
            const fn_obj = abi.PyCFunction_NewEx(&query_method_defs[idx], cap, mod_name) orelse return null;
            if (abi.PyModule_AddObject(mod, @tagName(tag), fn_obj) != 0) {
                abi.decRef(fn_obj);
                return null;
            }
        }
        // Register `zero_indexed()`.
        const zi_fn = abi.PyCFunction_NewEx(&zero_indexed_def, cap, mod_name) orelse return null;
        if (abi.PyModule_AddObject(mod, "zero_indexed", zi_fn) != 0) {
            abi.decRef(zi_fn);
            return null;
        }
        ok = true;
        return mod;
    }
};

const bootstrap_py: [:0]const u8 =
    \\import codeop, sys, traceback
    \\
    \\class _CvStream:
    \\    def __init__(self, fn, is_err):
    \\        self._fn = fn
    \\        self._is_err = is_err
    \\        self._buf = ""
    \\    def write(self, s):
    \\        if not s:
    \\            return 0
    \\        text = str(s)
    \\        # Mirror immediately to process stdout/stderr (flushed for pipes/terminals).
    \\        self._fn(self._is_err, text, True)
    \\        # Line-buffer for the Console panel so `print("a =", 1)` stays on one line.
    \\        self._buf += text
    \\        while "\n" in self._buf:
    \\            line, self._buf = self._buf.split("\n", 1)
    \\            self._fn(self._is_err, line.rstrip("\r") + "\n", False)
    \\        return len(text)
    \\    def flush(self):
    \\        pass
    \\    def flush_console(self):
    \\        if self._buf:
    \\            self._fn(self._is_err, self._buf, False)
    \\            self._buf = ""
    \\    def isatty(self):
    \\        return False
    \\
    \\_cv_stdout = _CvStream(_cv_write_stream, False)
    \\_cv_stderr = _CvStream(_cv_write_stream, True)
    \\_cv_repl_buf = []
    \\_cv_mod_ref = cv
    \\_cv_user_ns = {"__builtins__": __builtins__, "__name__": "__main__", "cv": cv}
    \\
    \\class _CvFrame:
    \\    __slots__ = ("_cap", "d", "a", "t", "data", "_energy", "_frame", "_positions", "_numbers", "_cell", "_pbc")
    \\    def __init__(self, cap, d, a, t, data, energy, frame, positions, numbers, cell, pbc):
    \\        self._cap = cap
    \\        self.d = d
    \\        self.a = a
    \\        self.t = t
    \\        self.data = data
    \\        self._energy = energy
    \\        self._frame = frame
    \\        self._positions = positions
    \\        self._numbers = numbers
    \\        self._cell = cell
    \\        self._pbc = pbc
    \\    @property
    \\    def energy(self):
    \\        return self._energy()
    \\    @property
    \\    def frame(self):
    \\        return self._frame()
    \\    @property
    \\    def positions(self):
    \\        return self._positions()
    \\    @property
    \\    def numbers(self):
    \\        return self._numbers()
    \\    @property
    \\    def cell(self):
    \\        return self._cell()
    \\    @property
    \\    def pbc(self):
    \\        return self._pbc()
    \\
    \\class _CvFrameGlobals(dict):
    \\    __slots__ = ("_frame",)
    \\    def __init__(self, base, frame_obj):
    \\        super().__init__(base)
    \\        self._frame = frame_obj
    \\        for k in ("energy", "frame", "positions", "numbers", "cell", "pbc"):
    \\            self.pop(k, None)
    \\        self["d"] = frame_obj.d
    \\        self["a"] = frame_obj.a
    \\        self["t"] = frame_obj.t
    \\        self["data"] = frame_obj.data
    \\    def __missing__(self, key):
    \\        f = self._frame
    \\        if key == "energy":
    \\            return f._energy()
    \\        if key == "frame":
    \\            return f._frame()
    \\        if key == "positions":
    \\            return f._positions()
    \\        if key == "numbers":
    \\            return f._numbers()
    \\        if key == "cell":
    \\            return f._cell()
    \\        if key == "pbc":
    \\            return f._pbc()
    \\        raise KeyError(key)
    \\
    \\def _cv_activate_streams():
    \\    sys.stdout = _cv_stdout
    \\    sys.stderr = _cv_stderr
    \\
    \\def _cv_flush_streams():
    \\    _cv_stdout.flush_console()
    \\    _cv_stderr.flush_console()
    \\
    \\def _cv_teardown():
    \\    _cv_flush_streams()
    \\    if sys.stdout is _cv_stdout:
    \\        sys.stdout = sys.__stdout__
    \\    if sys.stderr is _cv_stderr:
    \\        sys.stderr = sys.__stderr__
    \\    if sys.modules.get("chemviewer") is _cv_mod_ref:
    \\        del sys.modules["chemviewer"]
    \\    _cv_user_ns.clear()
    \\
    \\_cv_activate_streams()
    \\
    \\def _cv_run_code(src, interactive, filename):
    \\    try:
    \\        if interactive:
    \\            try:
    \\                code = compile(src, filename, "single")
    \\            except SyntaxError:
    \\                code = compile(src, filename, "exec")
    \\        else:
    \\            code = compile(src, filename, "exec")
    \\        exec(code, _cv_user_ns, _cv_user_ns)
    \\        return 0
    \\    except BaseException:
    \\        traceback.print_exc()
    \\        return 1
    \\    finally:
    \\        _cv_flush_streams()
    \\
    \\def _cv_exec(src, mode, filename):
    \\    if mode == "repl_eof":
    \\        if not _cv_repl_buf:
    \\            return 0
    \\        joined = "\n".join(_cv_repl_buf)
    \\        _cv_repl_buf.clear()
    \\        return _cv_run_code(joined, True, filename)
    \\    if mode == "repl_line":
    \\        if _cv_repl_buf and src == "":
    \\            joined = "\n".join(_cv_repl_buf)
    \\            _cv_repl_buf.clear()
    \\            return _cv_run_code(joined, True, filename)
    \\        if not _cv_repl_buf and not src.strip():
    \\            return 0
    \\        _cv_repl_buf.append(src)
    \\        joined = "\n".join(_cv_repl_buf)
    \\        try:
    \\            code = codeop.compile_command(joined, filename, "single")
    \\        except (OverflowError, SyntaxError, ValueError):
    \\            _cv_repl_buf.clear()
    \\            traceback.print_exc()
    \\            _cv_flush_streams()
    \\            return 1
    \\        if code is None:
    \\            return 2
    \\        _cv_repl_buf.clear()
    \\        try:
    \\            exec(code, _cv_user_ns, _cv_user_ns)
    \\            return 0
    \\        except BaseException:
    \\            traceback.print_exc()
    \\            return 1
    \\        finally:
    \\            _cv_flush_streams()
    \\    return _cv_run_code(src, mode == "interactive", filename)
    \\
;

var stream_write_def: PyMethodDef = .{
    .ml_name = "_cv_write_stream",
    .ml_meth = @ptrCast(&pyWriteStream),
    .ml_flags = abi_mod.METH_VARARGS,
    .ml_doc = null,
};

fn pyWriteStream(self_cap: ?*PyObject, args: ?*PyObject) callconv(.c) ?*PyObject {
    const ctx = getCapsuleCtx(self_cap) orelse return null;
    const rt = ctx.rt;
    const abi = rt.abi;
    if (args == null or abi.PyTuple_Size(args) != 3) return abi.newNone();
    const is_err = abi.PyObject_IsTrue(abi.PyTuple_GetItem(args, 0)) == 1;
    const str_obj = abi.PyTuple_GetItem(args, 1) orelse return abi.newNone();
    const mirror_only = abi.PyObject_IsTrue(abi.PyTuple_GetItem(args, 2)) == 1;
    const text = abi.strSlice(str_obj) orelse return abi.newNone();
    if (text.len == 0) return abi.newNone();

    if (mirror_only) {
        if (rt.mirror_stdio) {
            // Release the GIL across potentially blocking pipe writes so `Stop` never freezes the UI.
            abi.incRef(str_obj);
            defer abi.decRef(str_obj);
            const tstate = abi.PyEval_SaveThread();
            defer abi.PyEval_RestoreThread(tstate);
            const f = if (is_err) Io.File.stderr() else Io.File.stdout();
            f.writeStreamingAll(rt.io, text) catch {};
        }
    } else {
        rt.enqueueConsoleLine(is_err, text);
    }
    return abi.newNone();
}

var zero_indexed_def: PyMethodDef = .{
    .ml_name = "zero_indexed",
    .ml_meth = @ptrCast(&pyZeroIndexed),
    .ml_flags = abi_mod.METH_VARARGS,
    .ml_doc = "Return a 0-based view of cv.",
};

fn pyZeroIndexed(self_cap: ?*PyObject, args: ?*PyObject) callconv(.c) ?*PyObject {
    const ctx = getCapsuleCtx(self_cap) orelse return null;
    const abi = ctx.rt.abi;
    if (args != null and abi.PyTuple_Size(args) != 0) {
        abi.PyErr_SetString(abi.type_error, "zero_indexed() takes no arguments");
        return null;
    }
    return ctx.rt.createCvModule(&ctx.rt.ctx_zero, "chemviewer.zero_indexed");
}

fn getCapsuleCtx(cap: ?*PyObject) ?*CapsuleCtx {
    const abi = &(global_abi orelse return null);
    const raw = abi.PyCapsule_GetPointer(cap, capsule_name.ptr) orelse return null;
    return @ptrCast(@alignCast(raw));
}

// ------------------------------------------------ comptime command wrappers

const command_tags = std.enums.values(Command.Tag);
var command_method_defs: [command_tags.len]PyMethodDef = initCommandMethodDefs();

fn initCommandMethodDefs() [command_tags.len]PyMethodDef {
    var defs: [command_tags.len]PyMethodDef = undefined;
    for (command_tags, 0..) |tag, i| {
        defs[i] = .{
            .ml_name = @tagName(tag),
            .ml_meth = @ptrCast(&makeCommandWrapper(tag).call),
            .ml_flags = abi_mod.METH_VARARGS | abi_mod.METH_KEYWORDS,
            .ml_doc = null,
        };
    }
    return defs;
}

fn makeCommandWrapper(comptime tag: Command.Tag) type {
    const Payload = @FieldType(Command, @tagName(tag));
    return struct {
        fn call(self_cap: ?*PyObject, args: ?*PyObject, kwargs: ?*PyObject) callconv(.c) ?*PyObject {
            const ctx = getCapsuleCtx(self_cap) orelse return null;
            if (tag == .find) return callFind(ctx, args, kwargs);
            const rt = ctx.rt;
            if (comptime tag == .add_variable) {
                if (tryCallAddVariableCallable(ctx, args, kwargs)) |res| return res;
                if (rt.abi.PyErr_Occurred() != null) return null;
            }
            var payload = parseStructPayload(rt.abi, rt.gpa, Payload, @tagName(tag), args, kwargs, ctx.zero_indexed) catch return null;
            if (tag == .view_window and ctx.zero_indexed) {
                payload.start += 1;
                payload.end += 1;
            }
            const cmd = @unionInit(Command, @tagName(tag), payload);
            var reply = rt.roundTripUi(.{ .command = cmd }, ctx.zero_indexed);
            defer reply.deinit(rt.gpa);
            return replyToPy(rt.abi, &reply, ctx.zero_indexed);
        }
    };
}

fn callFind(ctx: *CapsuleCtx, args: ?*PyObject, kwargs: ?*PyObject) ?*PyObject {
    const rt = ctx.rt;
    const abi = rt.abi;
    const nargs: usize = if (args != null) @intCast(@max(0, abi.PyTuple_Size(args))) else 0;
    const pos0: ?*PyObject = if (nargs >= 1) abi.PyTuple_GetItem(args, 0) else null;
    const kw0: ?*PyObject = if (kwargs != null) abi.PyDict_GetItemString(kwargs, "expr") else null;
    if (pos0 != null and kw0 != null) {
        abi.PyErr_SetString(abi.type_error, "find() got multiple values for argument 'expr'");
        return null;
    }
    if (pos0 orelse kw0) |expr_obj| {
        if (!abi.isStr(expr_obj)) {
            if (abi.PyCallable_Check(expr_obj) != 0) {
                return callFindCallable(ctx, expr_obj, args, kwargs, nargs);
            }
            abi.PyErr_SetString(abi.type_error, "'expr' must be a str or callable");
            return null;
        }
    }
    const payload = parseStructPayload(abi, rt.gpa, @FieldType(Command, "find"), "find", args, kwargs, ctx.zero_indexed) catch return null;
    var reply = rt.roundTripUi(.{ .command = .{ .find = payload } }, ctx.zero_indexed);
    defer reply.deinit(rt.gpa);
    return replyToPy(abi, &reply, ctx.zero_indexed);
}

fn callFindCallable(ctx: *CapsuleCtx, fn_obj: *PyObject, args: ?*PyObject, kwargs: ?*PyObject, nargs: usize) ?*PyObject {
    const rt = ctx.rt;
    const abi = rt.abi;
    if (nargs > 3) {
        abi.setErrorFmt(abi.type_error, "find() takes at most 3 positional argument(s) ({d} given)", .{nargs});
        return null;
    }
    if (kwargs != null) {
        var pos: Py_ssize_t = 0;
        var k: ?*PyObject = null;
        var v: ?*PyObject = null;
        while (abi.PyDict_Next(kwargs, &pos, &k, &v) != 0) {
            const kstr = abi.strSlice(k) orelse {
                abi.PyErr_SetString(abi.type_error, "find() keywords must be strings");
                return null;
            };
            if (!std.mem.eql(u8, kstr, "expr") and !std.mem.eql(u8, kstr, "start") and !std.mem.eql(u8, kstr, "end")) {
                abi.setErrorFmt(abi.type_error, "find() got an unexpected keyword argument '{s}'", .{kstr});
                return null;
            }
        }
    }

    const start: ?FrameId = blk: {
        const pos1: ?*PyObject = if (nargs >= 2) abi.PyTuple_GetItem(args, 1) else null;
        const kw1: ?*PyObject = if (kwargs != null) abi.PyDict_GetItemString(kwargs, "start") else null;
        if (pos1 != null and kw1 != null) {
            abi.PyErr_SetString(abi.type_error, "find() got multiple values for argument 'start'");
            return null;
        }
        const obj = pos1 orelse kw1 orelse break :blk null;
        break :blk parsePyValue(abi, rt.gpa, ?FrameId, "start", obj, ctx.zero_indexed) catch return null;
    };

    const end: ?FrameId = blk: {
        const pos2: ?*PyObject = if (nargs >= 3) abi.PyTuple_GetItem(args, 2) else null;
        const kw2: ?*PyObject = if (kwargs != null) abi.PyDict_GetItemString(kwargs, "end") else null;
        if (pos2 != null and kw2 != null) {
            abi.PyErr_SetString(abi.type_error, "find() got multiple values for argument 'end'");
            return null;
        }
        const obj = pos2 orelse kw2 orelse break :blk null;
        break :blk parsePyValue(abi, rt.gpa, ?FrameId, "end", obj, ctx.zero_indexed) catch return null;
    };

    const raw_label: []const u8 = blk: {
        const name_obj = abi.PyObject_GetAttrString(fn_obj, "__name__") orelse {
            if (abi.PyErr_Occurred() != null) abi.PyErr_Clear();
            break :blk "<callable>";
        };
        defer abi.decRef(name_obj);
        break :blk abi.strSlice(name_obj) orelse "<callable>";
    };
    const label = rt.gpa.dupe(u8, raw_label) catch {
        abi.PyErr_SetString(abi.runtime_error, "out of memory");
        return null;
    };
    abi.incRef(fn_obj);
    var reply = rt.roundTripUi(.{ .find_callable = .{
        .abi = abi,
        .callable = fn_obj,
        .label = label,
        .start = start,
        .end = end,
        .zero_indexed = ctx.zero_indexed,
    } }, ctx.zero_indexed);
    defer reply.deinit(rt.gpa);
    return replyToPy(abi, &reply, ctx.zero_indexed);
}

/// Handle the Python callable overload `cv.add_variable(fn, name=None, unit=None, plot=True)`.
/// Returns `null` with no Python error set if the first argument is a `str` (so the
/// standard `Command.add_variable` parser handles it).
fn tryCallAddVariableCallable(ctx: *CapsuleCtx, args: ?*PyObject, kwargs: ?*PyObject) ?*PyObject {
    const rt = ctx.rt;
    const a = rt.abi;
    const nargs: usize = if (args != null) @intCast(@max(0, a.PyTuple_Size(args))) else 0;
    const pos_expr: ?*PyObject = if (nargs > 0) a.PyTuple_GetItem(args, 0) else null;
    const kw_expr: ?*PyObject = if (kwargs != null) a.PyDict_GetItemString(kwargs, "expr") else null;
    if (pos_expr != null and kw_expr != null) return null; // let standard parser raise duplicate error
    const expr_obj = pos_expr orelse kw_expr orelse return null; // let standard parser raise missing error
    if (a.isStr(expr_obj)) return null;
    if (a.PyCallable_Check(expr_obj) == 0) {
        a.PyErr_SetString(a.type_error, "'expr' must be a str or callable");
        return null;
    }

    if (nargs > 4) {
        a.setErrorFmt(a.type_error, "add_variable() takes at most 4 positional argument(s) ({d} given)", .{nargs});
        return null;
    }
    if (kwargs != null) {
        var pos: Py_ssize_t = 0;
        var k: ?*PyObject = null;
        var v: ?*PyObject = null;
        while (a.PyDict_Next(kwargs, &pos, &k, &v) != 0) {
            const kstr = a.strSlice(k) orelse {
                a.PyErr_SetString(a.type_error, "add_variable() keywords must be strings");
                return null;
            };
            if (!std.mem.eql(u8, kstr, "expr") and
                !std.mem.eql(u8, kstr, "name") and
                !std.mem.eql(u8, kstr, "unit") and
                !std.mem.eql(u8, kstr, "plot"))
            {
                a.setErrorFmt(a.type_error, "add_variable() got an unexpected keyword argument '{s}'", .{kstr});
                return null;
            }
        }
    }

    const optArg = struct {
        fn get(ab: *const Abi, ar: ?*PyObject, kw: ?*PyObject, n: usize, idx: usize, kw_name: [:0]const u8) ParseError!?*PyObject {
            const p: ?*PyObject = if (idx < n) ab.PyTuple_GetItem(ar, @intCast(idx)) else null;
            const q: ?*PyObject = if (kw != null) ab.PyDict_GetItemString(kw, kw_name.ptr) else null;
            if (p != null and q != null) {
                ab.setErrorFmt(ab.type_error, "add_variable() got multiple values for argument '{s}'", .{kw_name});
                return error.PyError;
            }
            return p orelse q;
        }
    }.get;

    const name_obj = optArg(a, args, kwargs, nargs, 1, "name") catch return null;
    const unit_obj = optArg(a, args, kwargs, nargs, 2, "unit") catch return null;
    const plot_obj = optArg(a, args, kwargs, nargs, 3, "plot") catch return null;

    var owned_name: ?[]u8 = null;
    defer if (owned_name) |s| rt.gpa.free(s);
    if (name_obj) |obj| {
        if (!a.isNone(obj)) {
            const s = a.strSlice(obj) orelse {
                a.PyErr_SetString(a.type_error, "'name' must be a str or None");
                return null;
            };
            const trimmed = std.mem.trim(u8, s, " \t\r\n");
            if (trimmed.len == 0) {
                a.PyErr_SetString(a.value_error, "variable name must not be empty");
                return null;
            }
            owned_name = rt.gpa.dupe(u8, trimmed) catch {
                a.PyErr_SetString(a.runtime_error, "out of memory");
                return null;
            };
        }
    }
    if (owned_name == null) {
        const attr = a.PyObject_GetAttrString(expr_obj, "__name__");
        defer a.decRef(attr);
        if (a.PyErr_Occurred() != null) a.PyErr_Clear();
        const inferred = if (attr != null) a.strSlice(attr) else null;
        if (inferred) |s| {
            const trimmed = std.mem.trim(u8, s, " \t\r\n");
            if (trimmed.len > 0 and !std.mem.eql(u8, trimmed, "<lambda>")) {
                owned_name = rt.gpa.dupe(u8, trimmed) catch {
                    a.PyErr_SetString(a.runtime_error, "out of memory");
                    return null;
                };
            }
        }
        if (owned_name == null) {
            a.PyErr_SetString(a.value_error, "add_variable() requires name=... for anonymous/lambda callables");
            return null;
        }
    }

    var owned_unit: ?[]u8 = null;
    defer if (owned_unit) |u| rt.gpa.free(u);
    if (unit_obj) |obj| {
        if (!a.isNone(obj)) {
            const s = a.strSlice(obj) orelse {
                a.PyErr_SetString(a.type_error, "'unit' must be a str or None");
                return null;
            };
            if (s.len > 0) {
                owned_unit = rt.gpa.dupe(u8, s) catch {
                    a.PyErr_SetString(a.runtime_error, "out of memory");
                    return null;
                };
            }
        }
    }

    var plot_flag: bool = true;
    if (plot_obj) |obj| {
        plot_flag = parsePyValue(a, rt.gpa, bool, "plot", obj, ctx.zero_indexed) catch return null;
    }

    a.incRef(expr_obj);
    const req: Request = .{ .add_variable_callable = .{
        .callable = expr_obj,
        .abi = a,
        .name = owned_name.?,
        .unit = owned_unit,
        .plot = plot_flag,
        .zero_indexed = ctx.zero_indexed,
    } };
    owned_name = null;
    owned_unit = null;
    var reply = rt.roundTripUi(req, ctx.zero_indexed);
    defer reply.deinit(rt.gpa);
    return replyToPy(a, &reply, ctx.zero_indexed);
}

// -------------------------------------------------- comptime query wrappers

const query_tags = std.enums.values(std.meta.Tag(Query));
var query_method_defs: [query_tags.len]PyMethodDef = initQueryMethodDefs();

fn initQueryMethodDefs() [query_tags.len]PyMethodDef {
    var defs: [query_tags.len]PyMethodDef = undefined;
    for (query_tags, 0..) |tag, i| {
        defs[i] = .{
            .ml_name = @tagName(tag),
            .ml_meth = @ptrCast(&makeQueryWrapper(tag).call),
            .ml_flags = abi_mod.METH_VARARGS | abi_mod.METH_KEYWORDS,
            .ml_doc = null,
        };
    }
    return defs;
}

fn makeQueryWrapper(comptime tag: std.meta.Tag(Query)) type {
    const Payload = @FieldType(Query, @tagName(tag));
    return struct {
        fn call(self_cap: ?*PyObject, args: ?*PyObject, kwargs: ?*PyObject) callconv(.c) ?*PyObject {
            const ctx = getCapsuleCtx(self_cap) orelse return null;
            const rt = ctx.rt;
            const q: Query = if (Payload == void) blk: {
                if ((args != null and rt.abi.PyTuple_Size(args) != 0) or (kwargs != null and hasAnyDictItems(rt.abi, kwargs))) {
                    rt.abi.setErrorFmt(rt.abi.type_error, "{s}() takes no arguments", .{@tagName(tag)});
                    return null;
                }
                break :blk @unionInit(Query, @tagName(tag), {});
            } else blk: {
                const payload = parseStructPayload(rt.abi, rt.gpa, Payload, @tagName(tag), args, kwargs, ctx.zero_indexed) catch return null;
                break :blk @unionInit(Query, @tagName(tag), payload);
            };
            var reply = rt.roundTripUi(.{ .query = q }, ctx.zero_indexed);
            defer reply.deinit(rt.gpa);
            return replyToPy(rt.abi, &reply, ctx.zero_indexed);
        }
    };
}

fn hasAnyDictItems(abi: *const Abi, dict: ?*PyObject) bool {
    var pos: Py_ssize_t = 0;
    var k: ?*PyObject = null;
    var v: ?*PyObject = null;
    return abi.PyDict_Next(dict, &pos, &k, &v) != 0;
}

// ----------------------------------------- comptime Python -> Zig arg parser

const ParseError = error{PyError};

fn parseStructPayload(
    abi: *const Abi,
    gpa: Allocator,
    comptime Payload: type,
    comptime fn_name: []const u8,
    args: ?*PyObject,
    kwargs: ?*PyObject,
    zero_indexed: bool,
) ParseError!Payload {
    const info = @typeInfo(Payload).@"struct";
    const nargs: usize = if (args != null) @intCast(@max(0, abi.PyTuple_Size(args))) else 0;
    if (nargs > info.field_names.len) {
        abi.setErrorFmt(abi.type_error, "{s}() takes at most {d} positional argument(s) ({d} given)", .{ fn_name, info.field_names.len, nargs });
        return error.PyError;
    }

    // Reject unknown keyword arguments up front.
    if (kwargs != null) {
        var pos: Py_ssize_t = 0;
        var k: ?*PyObject = null;
        var v: ?*PyObject = null;
        while (abi.PyDict_Next(kwargs, &pos, &k, &v) != 0) {
            const kstr = abi.strSlice(k) orelse {
                abi.setErrorFmt(abi.type_error, "{s}() keywords must be strings", .{fn_name});
                return error.PyError;
            };
            var known = false;
            inline for (info.field_names) |fname| {
                if (std.mem.eql(u8, kstr, fname)) known = true;
            }
            if (!known) {
                abi.setErrorFmt(abi.type_error, "{s}() got an unexpected keyword argument '{s}'", .{ fn_name, kstr });
                return error.PyError;
            }
        }
    }

    var out: Payload = undefined;
    var parsed_count: usize = 0;
    errdefer freeUpTo(gpa, Payload, &out, parsed_count);

    inline for (info.field_names, info.field_types, info.field_attrs, 0..) |fname, T, attrs, idx| {
        const pos_obj: ?*PyObject = if (idx < nargs) abi.PyTuple_GetItem(args, @intCast(idx)) else null;
        const kw_obj: ?*PyObject = if (kwargs != null) abi.PyDict_GetItemString(kwargs, fname) else null;

        if (pos_obj != null and kw_obj != null) {
            abi.setErrorFmt(abi.type_error, "{s}() got multiple values for argument '{s}'", .{ fn_name, fname });
            return error.PyError;
        }
        const obj = pos_obj orelse kw_obj;
        if (obj) |py_val| {
            @field(out, fname) = try parsePyValue(abi, gpa, T, fname, py_val, zero_indexed);
        } else if (attrs.defaultValue(T)) |def| {
            @field(out, fname) = def;
        } else {
            abi.setErrorFmt(abi.type_error, "{s}() missing required argument: '{s}'", .{ fn_name, fname });
            return error.PyError;
        }
        parsed_count = idx + 1;
    }

    return out;
}

fn freeUpTo(gpa: Allocator, comptime Payload: type, out: *Payload, count: usize) void {
    const info = @typeInfo(Payload).@"struct";
    inline for (info.field_names, info.field_types, 0..) |fname, T, idx| {
        if (idx < count) freeParsedField(gpa, T, @field(out.*, fname));
    }
}

fn freeParsedField(gpa: Allocator, comptime T: type, v: T) void {
    if (T == []const u8) {
        if (v.len > 0) gpa.free(v);
    } else if (T == []const AtomId) {
        if (v.len > 0) gpa.free(v);
    } else if (@typeInfo(T) == .optional) {
        const child = @typeInfo(T).optional.child;
        if (v) |inner| freeParsedField(gpa, child, inner);
    }
}

fn parsePyValue(
    abi: *const Abi,
    gpa: Allocator,
    comptime T: type,
    comptime fname: []const u8,
    obj: *PyObject,
    zero_indexed: bool,
) ParseError!T {
    if (T == bool) {
        if (!abi.isBool(obj)) {
            abi.setErrorFmt(abi.type_error, "'{s}' must be a bool", .{fname});
            return error.PyError;
        }
        return abi.PyObject_IsTrue(obj) == 1;
    }
    if (T == f64) {
        if (!abi.isFloatOrInt(obj)) {
            abi.setErrorFmt(abi.type_error, "'{s}' must be a number", .{fname});
            return error.PyError;
        }
        const v = abi.PyFloat_AsDouble(obj);
        if (abi.PyErr_Occurred() != null) return error.PyError;
        return v;
    }
    if (T == []const u8) {
        const s = abi.strSlice(obj) orelse {
            abi.setErrorFmt(abi.type_error, "'{s}' must be a str", .{fname});
            return error.PyError;
        };
        if (s.len == 0) return "";
        return gpa.dupe(u8, s) catch {
            abi.PyErr_SetString(abi.runtime_error, "out of memory");
            return error.PyError;
        };
    }
    if (T == AtomId or T == FrameId) {
        if (!abi.isInt(obj)) {
            abi.setErrorFmt(abi.type_error, "'{s}' must be an int", .{fname});
            return error.PyError;
        }
        const raw = abi.PyLong_AsLongLong(obj);
        if (abi.PyErr_Occurred() != null) return error.PyError;
        const one_based: i64 = if (zero_indexed)
            std.math.add(i64, raw, 1) catch {
                abi.setErrorFmt(abi.index_error, "'{s}' index out of range", .{fname});
                return error.PyError;
            }
        else
            raw;
        if (one_based <= 0) {
            if (zero_indexed) {
                abi.setErrorFmt(abi.index_error, "'{s}' index {d} must be >= 0", .{ fname, raw });
            } else {
                abi.setErrorFmt(abi.index_error, "'{s}' index {d} must be >= 1 (1-based)", .{ fname, raw });
            }
            return error.PyError;
        }
        const Backing = @typeInfo(T).@"enum".tag_type;
        if (one_based > std.math.maxInt(Backing)) {
            abi.setErrorFmt(abi.index_error, "'{s}' index out of range", .{fname});
            return error.PyError;
        }
        return @fromBackingInt(@intCast(@as(Backing, @intCast(one_based))));
    }
    if (T == []const AtomId) {
        if (abi.isStr(obj)) {
            abi.setErrorFmt(abi.type_error, "'{s}' must be a sequence of atom indices, not str", .{fname});
            return error.PyError;
        }
        const n_raw = abi.PySequence_Size(obj);
        if (n_raw < 0) {
            abi.PyErr_Clear();
            abi.setErrorFmt(abi.type_error, "'{s}' must be a sequence of atom indices", .{fname});
            return error.PyError;
        }
        const n: usize = @intCast(n_raw);
        if (n == 0) return &.{};
        const slice = gpa.alloc(AtomId, n) catch {
            abi.PyErr_SetString(abi.runtime_error, "out of memory");
            return error.PyError;
        };
        errdefer gpa.free(slice);
        for (0..n) |i| {
            const item = abi.PySequence_GetItem(obj, @intCast(i)) orelse return error.PyError;
            defer abi.decRef(item);
            slice[i] = try parsePyValue(abi, gpa, AtomId, fname, item, zero_indexed);
        }
        return slice;
    }
    switch (@typeInfo(T)) {
        .optional => |opt| {
            if (abi.isNone(obj)) return null;
            return try parsePyValue(abi, gpa, opt.child, fname, obj, zero_indexed);
        },
        .array => |arr| {
            if (abi.isStr(obj)) {
                abi.setErrorFmt(abi.type_error, "'{s}' must be a sequence of length {d}", .{ fname, arr.len });
                return error.PyError;
            }
            const n_raw = abi.PySequence_Size(obj);
            if (n_raw != arr.len) {
                if (abi.PyErr_Occurred() != null) abi.PyErr_Clear();
                abi.setErrorFmt(abi.value_error, "'{s}' must have length {d}", .{ fname, arr.len });
                return error.PyError;
            }
            var res: T = undefined;
            for (0..arr.len) |i| {
                const item = abi.PySequence_GetItem(obj, @intCast(i)) orelse return error.PyError;
                defer abi.decRef(item);
                res[i] = try parsePyValue(abi, gpa, arr.child, fname, item, zero_indexed);
            }
            return res;
        },
        .@"enum" => {
            const s = abi.strSlice(obj) orelse {
                abi.setErrorFmt(abi.type_error, "'{s}' must be a str", .{fname});
                return error.PyError;
            };
            return std.meta.stringToEnum(T, s) orelse {
                abi.setErrorFmt(abi.value_error, "invalid value '{s}' for '{s}'", .{ s, fname });
                return error.PyError;
            };
        },
        else => @compileError("unsupported Python parameter type: " ++ @typeName(T)),
    }
}

fn replyToPy(abi: *const Abi, reply: *const Reply, zero_indexed: bool) ?*PyObject {
    switch (reply.*) {
        .err => |e| {
            const exc = switch (e.kind) {
                .runtime => abi.runtime_error,
                .value => abi.value_error,
                .index => abi.index_error,
                .type_ => abi.type_error,
                .keyboard_interrupt => abi.keyboard_interrupt,
            };
            abi.setErrorFmt(exc, "{s}", .{e.message});
            return null;
        },
        .ok => |val| return pyValueToPy(abi, val, zero_indexed),
    }
}

fn pyValueToPy(abi: *const Abi, val: PyValue, zero_indexed: bool) ?*PyObject {
    switch (val) {
        .none => return abi.newNone(),
        .int => |v| return abi.PyLong_FromLongLong(v),
        .index => |v| return abi.PyLong_FromLongLong(if (zero_indexed) v - 1 else v),
        .float => |v| return abi.PyFloat_FromDouble(v),
        .bool_ => |v| return abi.PyBool_FromLong(if (v) 1 else 0),
        .string => |s| return abi.PyUnicode_FromStringAndSize(s.ptr, @intCast(s.len)),
        .int_list => |list| {
            const out = abi.PyList_New(@intCast(list.len)) orelse return null;
            for (list, 0..) |v, i| {
                const item = abi.PyLong_FromLongLong(v) orelse {
                    abi.decRef(out);
                    return null;
                };
                _ = abi.PyList_SetItem(out, @intCast(i), item);
            }
            return out;
        },
        .index_list => |list| {
            const out = abi.PyList_New(@intCast(list.len)) orelse return null;
            for (list, 0..) |v, i| {
                const adj = if (zero_indexed) v - 1 else v;
                const item = abi.PyLong_FromLongLong(adj) orelse {
                    abi.decRef(out);
                    return null;
                };
                _ = abi.PyList_SetItem(out, @intCast(i), item);
            }
            return out;
        },
        .str_list => |list| {
            const out = abi.PyList_New(@intCast(list.len)) orelse return null;
            for (list, 0..) |s, i| {
                const item = abi.PyUnicode_FromStringAndSize(s.ptr, @intCast(s.len)) orelse {
                    abi.decRef(out);
                    return null;
                };
                _ = abi.PyList_SetItem(out, @intCast(i), item);
            }
            return out;
        },
        .vec3_list => |list| {
            const out = abi.PyList_New(@intCast(list.len)) orelse return null;
            for (list, 0..) |v, i| {
                const row = abi.PyList_New(3) orelse {
                    abi.decRef(out);
                    return null;
                };
                inline for (0..3) |k| {
                    const f = abi.PyFloat_FromDouble(v[k]) orelse {
                        abi.decRef(row);
                        abi.decRef(out);
                        return null;
                    };
                    _ = abi.PyList_SetItem(row, @intCast(k), f);
                }
                _ = abi.PyList_SetItem(out, @intCast(i), row);
            }
            return out;
        },
        .opt_float_list => |list| {
            const out = abi.PyList_New(@intCast(list.len)) orelse return null;
            for (list, 0..) |v, i| {
                const item = (if (std.math.isFinite(v)) abi.PyFloat_FromDouble(v) else abi.newNone()) orelse {
                    abi.decRef(out);
                    return null;
                };
                _ = abi.PyList_SetItem(out, @intCast(i), item);
            }
            return out;
        },
        .cell => |c| {
            const out = abi.PyList_New(3) orelse return null;
            for (0..3) |r| {
                const row = abi.PyList_New(3) orelse {
                    abi.decRef(out);
                    return null;
                };
                for (0..3) |k| {
                    const f = abi.PyFloat_FromDouble(c[r][k]) orelse {
                        abi.decRef(row);
                        abi.decRef(out);
                        return null;
                    };
                    _ = abi.PyList_SetItem(row, @intCast(k), f);
                }
                _ = abi.PyList_SetItem(out, @intCast(r), row);
            }
            return out;
        },
        .pbc => |p| {
            const out = abi.PyList_New(3) orelse return null;
            for (0..3) |k| {
                const b = abi.PyBool_FromLong(if (p[k]) 1 else 0) orelse {
                    abi.decRef(out);
                    return null;
                };
                _ = abi.PyList_SetItem(out, @intCast(k), b);
            }
            return out;
        },
    }
}

// ------------------------------------------------------------------- tests

const testing = std.testing;

/// Helper: drive the runtime until the submitted job finishes via event-driven
/// `waitEvents` (no sleep-polling), servicing requests through `handler`.
fn pumpUntilDone(
    rt: *Runtime,
    ctx: anytype,
    comptime handler: fn (@TypeOf(ctx), Request) Reply,
) !void {
    var evs: [3]WaitEvent = undefined;
    while (true) {
        const n = rt.waitEvents(&evs, false);
        if (n == 0) break;
        for (evs[0..n]) |ev| switch (ev) {
            .request => |br| {
                var r = br.request;
                defer r.deinit(rt.gpa);
                rt.deliverReply(br.seq, handler(ctx, r));
            },
            .output => |chunk| rt.gpa.free(chunk.text),
        };
    }
}

test "exhaustive CPython round-trip: every Command.formatPython decodes identically" {
    const rt = try Runtime.init(testing.io, testing.allocator, .{});
    defer rt.deinit();

    const Recorder = struct {
        gpa: Allocator,
        got: ?Command = null,
        fn handle(self: *@This(), req: Request) Reply {
            switch (req) {
                .command => |c| {
                    if (self.got) |*old| old.deinit(self.gpa);
                    self.got = c.clone(self.gpa) catch return .{ .ok = .none };
                    return Reply.okNone();
                },
                .query, .find_callable, .add_variable_callable, .finish => return Reply.okNone(),
            }
        }
    };

    var rec: Recorder = .{ .gpa = testing.allocator };
    defer if (rec.got) |*g| g.deinit(testing.allocator);

    var buf: [512]u8 = undefined;
    for (std.enums.values(Command.Tag)) |tag| {
        const sample = commands.sampleForTag(tag);
        var w: Io.Writer = .fixed(&buf);
        try sample.formatPython(&w);
        const py_src = w.buffered();

        if (rec.got) |*old| {
            old.deinit(testing.allocator);
            rec.got = null;
        }
        try rt.submit(py_src, .file, "<roundtrip>");
        try pumpUntilDone(rt, &rec, Recorder.handle);
        try testing.expect(!rt.lastJobFailed());
        try testing.expect(rec.got != null);
        if (!sample.eql(rec.got.?)) {
            var got_buf: [512]u8 = undefined;
            var gw: Io.Writer = .fixed(&got_buf);
            try rec.got.?.formatPython(&gw);
            std.debug.print("round-trip mismatch for {s}:\n  want: {s}\n  got:  {s}\n", .{ @tagName(tag), py_src, gw.buffered() });
            return error.TestUnexpectedResult;
        }
    }

    // Also round-trip SaveWhat.matches explicitly (sampleForTag(.save) exercises .range).
    const save_matches: Command = .{ .save = .{ .path = "matches.traj", .what = .matches } };
    {
        var w: Io.Writer = .fixed(&buf);
        try save_matches.formatPython(&w);
        if (rec.got) |*old| {
            old.deinit(testing.allocator);
            rec.got = null;
        }
        try rt.submit(w.buffered(), .file, "<roundtrip-save-matches>");
        try pumpUntilDone(rt, &rec, Recorder.handle);
        try testing.expect(!rt.lastJobFailed());
        try testing.expect(rec.got != null);
        try testing.expect(save_matches.eql(rec.got.?));
    }
}

test "cv.zero_indexed() converts 0-based indices without mutating cv" {
    const rt = try Runtime.init(testing.io, testing.allocator, .{});
    defer rt.deinit();

    const Handler = struct {
        gpa: Allocator,
        last_cmd: ?Command = null,
        fn handle(self: *@This(), req: Request) Reply {
            switch (req) {
                .command => |c| {
                    if (self.last_cmd) |*old| old.deinit(self.gpa);
                    self.last_cmd = c.clone(self.gpa) catch return .{ .ok = .none };
                    return Reply.okNone();
                },
                .query => |q| switch (q) {
                    .frame => return .{ .ok = .{ .index = 1 } },
                    .selected => {
                        const list = self.gpa.dupe(i64, &.{ 1, 5 }) catch return .{ .ok = .none };
                        return .{ .ok = .{ .index_list = list } };
                    },
                    else => return Reply.okNone(),
                },
                .find_callable, .add_variable_callable, .finish => return Reply.okNone(),
            }
        }
    };

    var h: Handler = .{ .gpa = testing.allocator };
    defer if (h.last_cmd) |*c| c.deinit(testing.allocator);

    const script =
        \\cv0 = cv.zero_indexed()
        \\assert cv.frame() == 1
        \\assert cv0.frame() == 0
        \\assert cv.selected() == [1, 5]
        \\assert cv0.selected() == [0, 4]
        \\cv0.set_distance(0, 1, 1.8)
        \\try:
        \\    cv.goto(0)
        \\    assert False, "expected IndexError for 1-based 0"
        \\except IndexError:
        \\    pass
        \\try:
        \\    cv0.goto(-1)
        \\    assert False, "expected IndexError for 0-based -1"
        \\except IndexError:
        \\    pass
    ;
    try rt.submit(script, .file, "<zero_indexed>");
    try pumpUntilDone(rt, &h, Handler.handle);
    try testing.expect(!rt.lastJobFailed());
    const expected: Command = .{ .set_distance = .{ .i = AtomId.fromZero(0), .j = AtomId.fromZero(1), .value = 1.8 } };
    try testing.expect(expected.eql(h.last_cmd.?));
}

test "stdout/stderr capture and Stop interrupts an infinite Python loop" {
    const rt = try Runtime.init(testing.io, testing.allocator, .{});
    defer rt.deinit();

    const Dummy = struct {
        fn handle(_: *const @This(), _: Request) Reply {
            return Reply.okNone();
        }
    };
    const d: Dummy = .{};

    // 1. Capture stdout expression and stderr traceback.
    try rt.submit("print('hello from py')\n1 + 2", .interactive, "<console>");
    try pumpUntilDone(rt, &d, Dummy.handle);
    try testing.expect(!rt.lastJobFailed());

    var out: std.ArrayList(OutputChunk) = .empty;
    defer {
        for (out.items) |c| testing.allocator.free(c.text);
        out.deinit(testing.allocator);
    }
    try rt.drainOutput(&out);
    var combined: std.ArrayList(u8) = .empty;
    defer combined.deinit(testing.allocator);
    for (out.items) |c| try combined.appendSlice(testing.allocator, c.text);
    try testing.expect(std.mem.indexOf(u8, combined.items, "hello from py") != null);

    // 2. Interrupt an infinite loop with Stop.
    try rt.submit("while True:\n    pass\n", .file, "<loop>");
    try testing.io.sleep(.fromMilliseconds(25), .awake);
    try testing.expect(rt.isRunning());
    rt.stop();
    try pumpUntilDone(rt, &d, Dummy.handle);
    try testing.expect(rt.lastJobFailed());

    // 3. Worker remains usable after interruption.
    try rt.submit("x = 42", .file, "<after_stop>");
    try pumpUntilDone(rt, &d, Dummy.handle);
    try testing.expect(!rt.lastJobFailed());
}

test "REPL line mode accumulates multi-line codeop blocks and recovers from syntax errors" {
    const rt = try Runtime.init(testing.io, testing.allocator, .{});
    defer rt.deinit();

    const Dummy = struct {
        fn handle(_: *const @This(), _: Request) Reply {
            return Reply.okNone();
        }
    };
    const d: Dummy = .{};

    // Multi-line loop: first two lines ask for more input, blank line executes.
    try rt.submit("total = 0", .repl_line, "<stdin>");
    try pumpUntilDone(rt, &d, Dummy.handle);
    try testing.expect(!rt.lastJobFailed());
    try testing.expect(!rt.replNeedsMore());

    try rt.submit("for k in range(4):", .repl_line, "<stdin>");
    try pumpUntilDone(rt, &d, Dummy.handle);
    try testing.expect(!rt.lastJobFailed());
    try testing.expect(rt.replNeedsMore());

    try rt.submit("    total += k", .repl_line, "<stdin>");
    try pumpUntilDone(rt, &d, Dummy.handle);
    try testing.expect(!rt.lastJobFailed());
    try testing.expect(rt.replNeedsMore());

    try rt.submit("", .repl_line, "<stdin>");
    try pumpUntilDone(rt, &d, Dummy.handle);
    try testing.expect(!rt.lastJobFailed());
    try testing.expect(!rt.replNeedsMore());

    // Syntax error resets buffer cleanly; next statement succeeds.
    try rt.submit("def (", .repl_line, "<stdin>");
    try pumpUntilDone(rt, &d, Dummy.handle);
    try testing.expect(rt.lastJobFailed());
    try testing.expect(!rt.replNeedsMore());

    // Buffered block without trailing blank line flushes on repl_eof.
    try rt.submit("if total == 6:", .repl_line, "<stdin>");
    try pumpUntilDone(rt, &d, Dummy.handle);
    try testing.expect(rt.replNeedsMore());

    try rt.submit("    print('ok_eof')", .repl_line, "<stdin>");
    try pumpUntilDone(rt, &d, Dummy.handle);
    try testing.expect(rt.replNeedsMore());

    try rt.submit("", .repl_eof, "<stdin>");
    try pumpUntilDone(rt, &d, Dummy.handle);
    try testing.expect(!rt.lastJobFailed());
    try testing.expect(!rt.replNeedsMore());

    var out: std.ArrayList(OutputChunk) = .empty;
    defer {
        for (out.items) |c| testing.allocator.free(c.text);
        out.deinit(testing.allocator);
    }
    try rt.drainOutput(&out);
    var combined: std.ArrayList(u8) = .empty;
    defer combined.deinit(testing.allocator);
    for (out.items) |c| try combined.appendSlice(testing.allocator, c.text);
    try testing.expect(std.mem.indexOf(u8, combined.items, "ok_eof") != null);
}

test "optional None, invalid optional arg, maxInt overflow, line-buffered print, and clean globals" {
    const rt = try Runtime.init(testing.io, testing.allocator, .{});
    defer rt.deinit();

    const Tracker = struct {
        calls: usize = 0,
        fn handle(self: *@This(), _: Request) Reply {
            self.calls += 1;
            return Reply.okNone();
        }
    };
    var tr: Tracker = .{};

    // 1. Explicit None on optional args succeeds cleanly (no SystemError).
    try rt.submit("cv.positions(frame=None)\ncv.move([1, 0, 0], atoms=None, base=None)", .file, "<opt_none>");
    try pumpUntilDone(rt, &tr, Tracker.handle);
    try testing.expect(!rt.lastJobFailed());
    try testing.expectEqual(@as(usize, 2), tr.calls);

    // 2. Invalid value on optional arg raises TypeError and does NOT dispatch to UI!
    tr.calls = 0;
    try rt.submit(
        \\try:
        \\    cv.move([1, 0, 0], atoms="bad")
        \\    assert False
        \\except TypeError:
        \\    pass
        \\try:
        \\    cv.zero_indexed().goto((1 << 63) - 1)
        \\    assert False
        \\except IndexError:
        \\    pass
        \\assert "_cv_exec" not in globals()
        \\assert "cv" in globals()
    , .file, "<opt_err>");
    try pumpUntilDone(rt, &tr, Tracker.handle);
    try testing.expect(!rt.lastJobFailed());
    try testing.expectEqual(@as(usize, 0), tr.calls);

    // 3. Single print() with multiple args emits ONE line chunk to Console.
    try rt.submit("print('a =', 1, 2)", .file, "<print_line>");
    try pumpUntilDone(rt, &tr, Tracker.handle);
    try testing.expect(!rt.lastJobFailed());

    var out: std.ArrayList(OutputChunk) = .empty;
    defer {
        for (out.items) |c| testing.allocator.free(c.text);
        out.deinit(testing.allocator);
    }
    try rt.drainOutput(&out);
    try testing.expectEqual(@as(usize, 1), out.items.len);
    try testing.expectEqualStrings("a = 1 2\n", out.items[0].text);
}

test "cv.find callable overload, zero_indexed, and cv.matches query round-trip cleanly" {
    const rt = try Runtime.init(testing.io, testing.allocator, .{});
    defer rt.deinit();

    const Handler = struct {
        gpa: Allocator,
        saw_callable: bool = false,
        saw_label_ok: bool = false,
        saw_zero_callable: bool = false,
        saw_matches_query: usize = 0,
        fn handle(self: *@This(), req: Request) Reply {
            switch (req) {
                .find_callable => |fc| {
                    self.saw_callable = true;
                    if (std.mem.eql(u8, fc.label, "my_pred")) self.saw_label_ok = true;
                    if (fc.zero_indexed) {
                        self.saw_zero_callable = true;
                        // Expect start=0 -> FrameId(1), end=2 -> FrameId(3)
                        if (fc.start == null or fc.start.?.toZero().? != 0) return Reply.makeErr(self.gpa, .value, "bad start", .{}) catch Reply.okNone();
                        if (fc.end == null or fc.end.?.toZero().? != 2) return Reply.makeErr(self.gpa, .value, "bad end", .{}) catch Reply.okNone();
                    }
                    const list = self.gpa.dupe(i64, &.{ 1, 3 }) catch return Reply.okNone();
                    return .{ .ok = .{ .index_list = list } };
                },
                .query => |q| switch (q) {
                    .matches => {
                        self.saw_matches_query += 1;
                        const list = self.gpa.dupe(i64, &.{ 2, 4 }) catch return Reply.okNone();
                        return .{ .ok = .{ .index_list = list } };
                    },
                    else => return Reply.okNone(),
                },
                .command, .add_variable_callable, .finish => return Reply.okNone(),
            }
        }
    };

    var h: Handler = .{ .gpa = testing.allocator };
    const script =
        \\def my_pred(f):
        \\    return True
        \\assert cv.find(my_pred) == [1, 3]
        \\assert cv.zero_indexed().find(lambda f: True, start=0, end=2) == [0, 2]
        \\assert cv.matches() == [2, 4]
        \\assert cv.zero_indexed().matches() == [1, 3]
        \\try:
        \\    cv.find(123)
        \\    assert False, "expected TypeError"
        \\except TypeError:
        \\    pass
    ;
    try rt.submit(script, .file, "<find_callable>");
    try pumpUntilDone(rt, &h, Handler.handle);
    try testing.expect(!rt.lastJobFailed());
    try testing.expect(h.saw_callable);
    try testing.expect(h.saw_label_ok);
    try testing.expect(h.saw_zero_callable);
    try testing.expectEqual(@as(usize, 2), h.saw_matches_query);
}

test "StepReply.await wakes on Signal to send .finish, and stop() interrupts .await cleanly" {
    const rt = try Runtime.init(testing.io, testing.allocator, .{});
    defer rt.deinit();

    // 1. Async completion via Signal -> follow-up .finish(.save) -> ok reply.
    const sig = try cv.Signal.create(testing.allocator);
    defer sig.release(testing.allocator);
    try rt.submit("assert cv.frame() == 7", .file, "<await_ok>");

    var evs: [3]WaitEvent = undefined;
    const n1 = rt.waitEvents(&evs, false);
    try testing.expectEqual(@as(usize, 1), n1);
    var br1 = evs[0].request;
    try testing.expect(br1.request == .query);
    br1.deinit(testing.allocator);
    // Reply with .await (transferring one acquired ref to the worker).
    rt.deliverStepReply(br1.seq, .{ .await = .{ .signal = sig.acquire(), .finish = .save } });

    // Fire the signal from a background task and wait for the worker's `.finish(.save)` request.
    const fireTask = struct {
        fn run(s: *cv.Signal, io: Io, gpa: Allocator) void {
            defer s.release(gpa);
            s.fire(io);
        }
    }.run;
    var fut = try testing.io.concurrent(fireTask, .{ sig.acquire(), testing.io, testing.allocator });
    defer fut.await(testing.io);

    const n2 = rt.waitEvents(&evs, false);
    try testing.expectEqual(@as(usize, 1), n2);
    var br2 = evs[0].request;
    try testing.expectEqual(FinishOp.save, br2.request.finish);
    br2.deinit(testing.allocator);
    rt.deliverReply(br2.seq, .{ .ok = .{ .index = 7 } });

    try testing.expectEqual(@as(usize, 0), rt.waitEvents(&evs, false));
    try testing.expect(!rt.lastJobFailed());

    // 2. Interrupting an unsettled .await via rt.stop() raises KeyboardInterrupt with zero leaks.
    const stuck_sig = try cv.Signal.create(testing.allocator);
    defer stuck_sig.release(testing.allocator);
    try rt.submit(
        \\try:
        \\    cv.frame()
        \\    assert False, "expected KeyboardInterrupt"
        \\except KeyboardInterrupt:
        \\    pass
    , .file, "<await_cancel>");
    const n3 = rt.waitEvents(&evs, false);
    try testing.expectEqual(@as(usize, 1), n3);
    var br3 = evs[0].request;
    br3.deinit(testing.allocator);
    rt.deliverStepReply(br3.seq, .{ .await = .{ .signal = stuck_sig.acquire(), .finish = .{ .goto = 0 } } });
    // Cancel without ever firing `stuck_sig`.
    rt.stop();
    try testing.expectEqual(@as(usize, 0), rt.waitEvents(&evs, false));
    try testing.expect(!rt.lastJobFailed());
}
