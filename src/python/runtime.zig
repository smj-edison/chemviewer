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
const Abi = abi_mod.Abi;
const PyObject = abi_mod.PyObject;
const PyMethodDef = abi_mod.PyMethodDef;
const Py_ssize_t = abi_mod.Py_ssize_t;

pub const Query = union(enum) {
    frame: void,
    frame_count: void,
    selected: void,
    positions: struct { frame: ?FrameId = null },
    numbers: struct { frame: ?FrameId = null },
    elements: struct { frame: ?FrameId = null },
    energy: struct { frame: ?FrameId = null },
    cell: struct { frame: ?FrameId = null },
    pbc: struct { frame: ?FrameId = null },
    distance: struct { i: AtomId, j: AtomId, frame: ?FrameId = null },
    angle: struct { i: AtomId, j: AtomId, k: AtomId, frame: ?FrameId = null },
    dihedral: struct { i: AtomId, j: AtomId, k: AtomId, l: AtomId, frame: ?FrameId = null },
};

pub const Request = union(enum) {
    command: Command,
    query: Query,

    pub fn deinit(r: *Request, gpa: Allocator) void {
        switch (r.*) {
            .command => |*c| c.deinit(gpa),
            .query => {},
        }
        r.* = undefined;
    }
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
    try a.initInterpreter(probe.sys_paths);
    // Release the main GIL immediately so worker threads can acquire via PyGILState_Ensure.
    _ = a.PyEval_SaveThread();

    global_abi = a;
    global_exe = probe.exe_path;
    global_version = .{ probe.version_major, probe.version_minor };
    // Free remaining probe slices (keep exe_path).
    perm.free(probe.lib_path);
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

    /// Worker thread & job queue synchronization.
    mutex: Io.Mutex = .init,
    job_cond: Io.Condition = .init,
    done_cond: Io.Condition = .init,
    reply_cond: Io.Condition = .init,

    worker: ?Io.Future(void) = null,
    stopping: bool = false,
    worker_tid: std.atomic.Value(c_ulong) = .init(0),

    /// Pending Python snippet submitted to the worker thread.
    pending_job: ?Job = null,
    running: bool = false,
    last_job_failed: bool = false,
    repl_more: bool = false,
    cancel_requested: bool = false,

    /// Pending `cv.*` request waiting for the UI thread to execute and reply.
    pending_req: ?Request = null,
    pending_reply: ?Reply = null,

    /// Captured stdout/stderr chunks waiting for the UI thread to drain into Console.
    output_queue: std.ArrayList(OutputChunk) = .empty,

    const Job = struct {
        code: []u8,
        mode: JobMode,
        filename: []u8,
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
        rt.worker = try io.concurrent(workerMain, .{rt});
        return rt;
    }

    pub fn deinit(rt: *Runtime) void {
        rt.stop();
        {
            rt.mutex.lockUncancelable(rt.io);
            defer rt.mutex.unlock(rt.io);
            rt.stopping = true;
            rt.job_cond.broadcast(rt.io);
            rt.done_cond.broadcast(rt.io);
            rt.reply_cond.broadcast(rt.io);
        }
        if (rt.worker) |*w| w.await(rt.io);
        if (rt.pending_job) |j| {
            rt.gpa.free(j.code);
            rt.gpa.free(j.filename);
        }
        if (rt.pending_req) |*r| r.deinit(rt.gpa);
        if (rt.pending_reply) |*r| r.deinit(rt.gpa);
        for (rt.output_queue.items) |chunk| rt.gpa.free(chunk.text);
        rt.output_queue.deinit(rt.gpa);
        rt.gpa.destroy(rt);
    }

    pub fn pythonExe() []const u8 {
        return global_exe;
    }

    pub fn pythonVersion() [2]u32 {
        return global_version;
    }

    pub fn isRunning(rt: *Runtime) bool {
        rt.mutex.lockUncancelable(rt.io);
        defer rt.mutex.unlock(rt.io);
        return rt.running or rt.pending_job != null;
    }

    pub fn isCancelRequested(rt: *Runtime) bool {
        rt.mutex.lockUncancelable(rt.io);
        defer rt.mutex.unlock(rt.io);
        return rt.cancel_requested;
    }

    pub fn lastJobFailed(rt: *Runtime) bool {
        rt.mutex.lockUncancelable(rt.io);
        defer rt.mutex.unlock(rt.io);
        return rt.last_job_failed;
    }

    pub fn replNeedsMore(rt: *Runtime) bool {
        rt.mutex.lockUncancelable(rt.io);
        defer rt.mutex.unlock(rt.io);
        return rt.repl_more;
    }

    /// Block the calling thread until no job is pending or running (or Runtime is stopping).
    pub fn waitIdle(rt: *Runtime) void {
        rt.mutex.lockUncancelable(rt.io);
        defer rt.mutex.unlock(rt.io);
        while ((rt.running or rt.pending_job != null) and !rt.stopping) {
            rt.done_cond.waitUncancelable(rt.io, &rt.mutex);
        }
    }

    /// Submit a Python snippet to run asynchronously on the worker thread.
    /// Returns `error.Busy` if a script is already running.
    pub fn submit(rt: *Runtime, code: []const u8, mode: JobMode, filename: []const u8) error{ Busy, OutOfMemory }!void {
        const owned_code = try rt.gpa.dupe(u8, code);
        errdefer rt.gpa.free(owned_code);
        const owned_file = try rt.gpa.dupe(u8, filename);
        errdefer rt.gpa.free(owned_file);

        rt.mutex.lockUncancelable(rt.io);
        defer rt.mutex.unlock(rt.io);
        if (rt.running or rt.pending_job != null) return error.Busy;
        if (rt.pending_reply) |*old| {
            old.deinit(rt.gpa);
            rt.pending_reply = null;
        }
        rt.cancel_requested = false;
        rt.last_job_failed = false;
        rt.pending_job = .{ .code = owned_code, .mode = mode, .filename = owned_file };
        rt.job_cond.signal(rt.io);
    }

    /// Interrupt a running script (aborts any parked UI wait and injects
    /// `KeyboardInterrupt` into the worker thread).
    pub fn stop(rt: *Runtime) void {
        {
            rt.mutex.lockUncancelable(rt.io);
            defer rt.mutex.unlock(rt.io);
            rt.cancel_requested = true;
            rt.reply_cond.broadcast(rt.io);
        }
        const tid = rt.worker_tid.load(.acquire);
        if (tid != 0) {
            const gstate = rt.abi.PyGILState_Ensure();
            defer rt.abi.PyGILState_Release(gstate);
            _ = rt.abi.PyThreadState_SetAsyncExc(tid, rt.abi.keyboard_interrupt);
        }
    }

    /// Take a pending `cv.*` request for the UI thread to execute, if any.
    pub fn takeRequest(rt: *Runtime) ?Request {
        rt.mutex.lockUncancelable(rt.io);
        defer rt.mutex.unlock(rt.io);
        const req = rt.pending_req orelse return null;
        rt.pending_req = null;
        return req;
    }

    /// Deliver the reply for the request previously taken via `takeRequest`.
    pub fn deliverReply(rt: *Runtime, reply: Reply) void {
        rt.mutex.lockUncancelable(rt.io);
        defer rt.mutex.unlock(rt.io);
        if (rt.pending_reply) |*old| old.deinit(rt.gpa);
        rt.pending_reply = reply;
        rt.reply_cond.signal(rt.io);
    }

    /// Drain captured stdout/stderr chunks into `out` (caller frees each `.text`).
    pub fn drainOutput(rt: *Runtime, out: *std.ArrayList(OutputChunk)) Allocator.Error!void {
        rt.mutex.lockUncancelable(rt.io);
        defer rt.mutex.unlock(rt.io);
        if (rt.output_queue.items.len == 0) return;
        try out.appendSlice(rt.gpa, rt.output_queue.items);
        rt.output_queue.clearRetainingCapacity();
    }

    fn wake(rt: *Runtime) void {
        if (rt.wake_fn) |f| f(rt.wake_ctx);
    }

    fn pushOutput(rt: *Runtime, is_err: bool, text: []const u8) void {
        if (text.len == 0) return;
        if (rt.mirror_stdio) {
            const f = if (is_err) Io.File.stderr() else Io.File.stdout();
            f.writeStreamingAll(rt.io, text) catch {};
        }
        rt.mutex.lockUncancelable(rt.io);
        defer rt.mutex.unlock(rt.io);
        const copy = rt.gpa.dupe(u8, text) catch return;
        rt.output_queue.append(rt.gpa, .{ .is_err = is_err, .text = copy }) catch {
            rt.gpa.free(copy);
            return;
        };
        rt.wake();
    }

    /// Called on the Python worker thread while holding the GIL.
    /// Releases the GIL, submits `req` to the UI thread, waits for reply or
    /// cancellation, and reacquires the GIL before returning.
    fn roundTripUi(rt: *Runtime, req: Request) Reply {
        const tstate = rt.abi.PyEval_SaveThread();
        defer rt.abi.PyEval_RestoreThread(tstate);

        rt.mutex.lockUncancelable(rt.io);
        defer rt.mutex.unlock(rt.io);

        if (rt.cancel_requested or rt.stopping) {
            var r = req;
            r.deinit(rt.gpa);
            return Reply.makeErr(rt.gpa, .keyboard_interrupt, "Interrupted", .{}) catch .{ .ok = .none };
        }

        rt.pending_req = req;
        rt.wake();

        while (rt.pending_reply == null and !rt.cancel_requested and !rt.stopping) {
            rt.reply_cond.waitUncancelable(rt.io, &rt.mutex);
        }

        if (rt.pending_reply) |reply| {
            rt.pending_reply = null;
            return reply;
        }
        if (rt.pending_req) |*leftover| {
            leftover.deinit(rt.gpa);
            rt.pending_req = null;
        }
        return Reply.makeErr(rt.gpa, .keyboard_interrupt, "Interrupted", .{}) catch .{ .ok = .none };
    }

    fn workerMain(rt: *Runtime) void {
        // Initialize this Runtime's Python namespace and `cv` module once.
        const globals = rt.setupNamespace() orelse return;
        defer {
            const gstate = rt.abi.PyGILState_Ensure();
            defer rt.abi.PyGILState_Release(gstate);
            rt.abi.decRef(globals);
        }

        while (true) {
            const job: Job = blk: {
                rt.mutex.lockUncancelable(rt.io);
                defer rt.mutex.unlock(rt.io);
                while (rt.pending_job == null and !rt.stopping) {
                    rt.job_cond.waitUncancelable(rt.io, &rt.mutex);
                }
                if (rt.stopping) return;
                const j = rt.pending_job.?;
                rt.pending_job = null;
                rt.running = true;
                break :blk j;
            };
            defer {
                rt.gpa.free(job.code);
                rt.gpa.free(job.filename);
            }

            const outcome = rt.executeJob(globals, job);

            rt.mutex.lockUncancelable(rt.io);
            rt.running = false;
            rt.last_job_failed = outcome.failed;
            rt.repl_more = outcome.more;
            rt.done_cond.broadcast(rt.io);
            rt.mutex.unlock(rt.io);
            rt.wake();
        }
    }

    fn setupNamespace(rt: *Runtime) ?*PyObject {
        const abi = rt.abi;
        const gstate = abi.PyGILState_Ensure();
        defer abi.PyGILState_Release(gstate);

        const globals = abi.PyDict_New() orelse return null;
        errdefer abi.decRef(globals);

        const builtins = abi.PyImport_ImportModule("builtins") orelse return null;
        defer abi.decRef(builtins);
        _ = abi.PyDict_SetItemString(globals, "__builtins__", builtins);

        const cv_mod = rt.createCvModule(&rt.ctx_one, "chemviewer") orelse return null;
        defer abi.decRef(cv_mod);
        _ = abi.PyDict_SetItemString(globals, "cv", cv_mod);

        // Register in sys.modules so `import chemviewer as cv` also works.
        if (abi.PyImport_GetModuleDict()) |modules| {
            _ = abi.PyDict_SetItemString(modules, "chemviewer", cv_mod);
        }

        // Install stream writer callback for stdout/stderr capture.
        const cap = abi.PyCapsule_New(&rt.ctx_one, capsule_name.ptr, null) orelse return null;
        defer abi.decRef(cap);
        const mod_name = abi.PyUnicode_FromString("chemviewer") orelse return null;
        defer abi.decRef(mod_name);
        const write_fn = abi.PyCFunction_NewEx(&stream_write_def, cap, mod_name) orelse return null;
        defer abi.decRef(write_fn);
        _ = abi.PyDict_SetItemString(globals, "_cv_write_stream", write_fn);

        const r = abi.PyRun_StringFlags(bootstrap_py, abi_mod.Py_file_input, globals, globals, null);
        if (r == null) {
            abi.PyErr_Clear();
            return null;
        }
        abi.decRef(r);
        return globals;
    }

    const JobOutcome = struct { failed: bool, more: bool = false };

    fn executeJob(rt: *Runtime, globals: *PyObject, job: Job) JobOutcome {
        const abi = rt.abi;
        const gstate = abi.PyGILState_Ensure();
        defer abi.PyGILState_Release(gstate);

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

        const res = abi.PyObject_CallObject(runner, args);
        if (res == null) {
            abi.PyErr_Clear();
            return .{ .failed = true };
        }
        defer abi.decRef(res);
        // `_cv_exec` returns 0 on ok, 1 on error, 2 when `--repl` needs more lines.
        const code = abi.PyLong_AsLongLong(res);
        if (abi.PyErr_Occurred() != null) {
            abi.PyErr_Clear();
            return .{ .failed = true };
        }
        return .{ .failed = code == 1, .more = code == 2 };
    }

    fn createCvModule(rt: *Runtime, ctx: *CapsuleCtx, name: [:0]const u8) ?*PyObject {
        const abi = rt.abi;
        const mod = abi.PyModule_New(name.ptr) orelse return null;
        errdefer abi.decRef(mod);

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
    \\    def write(self, s):
    \\        if s:
    \\            self._fn(self._is_err, str(s))
    \\        return len(s)
    \\    def flush(self):
    \\        pass
    \\    def isatty(self):
    \\        return False
    \\
    \\_cv_stdout = _CvStream(_cv_write_stream, False)
    \\_cv_stderr = _CvStream(_cv_write_stream, True)
    \\_cv_repl_buf = []
    \\
    \\def _cv_activate_streams():
    \\    sys.stdout = _cv_stdout
    \\    sys.stderr = _cv_stderr
    \\
    \\_cv_activate_streams()
    \\
    \\def _cv_run_code(src, interactive, filename):
    \\    ns = globals()
    \\    try:
    \\        if interactive:
    \\            try:
    \\                code = compile(src, filename, "single")
    \\            except SyntaxError:
    \\                code = compile(src, filename, "exec")
    \\        else:
    \\            code = compile(src, filename, "exec")
    \\        exec(code, ns, ns)
    \\        return 0
    \\    except BaseException:
    \\        traceback.print_exc()
    \\        return 1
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
    \\            return 1
    \\        if code is None:
    \\            return 2
    \\        _cv_repl_buf.clear()
    \\        ns = globals()
    \\        try:
    \\            exec(code, ns, ns)
    \\            return 0
    \\        except BaseException:
    \\            traceback.print_exc()
    \\            return 1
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
    const abi = ctx.rt.abi;
    if (args == null or abi.PyTuple_Size(args) != 2) return abi.newNone();
    const is_err = abi.PyObject_IsTrue(abi.PyTuple_GetItem(args, 0)) == 1;
    const text = abi.strSlice(abi.PyTuple_GetItem(args, 1)) orelse return abi.newNone();
    ctx.rt.pushOutput(is_err, text);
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
            const rt = ctx.rt;
            const payload = parseStructPayload(rt.abi, rt.gpa, Payload, @tagName(tag), args, kwargs, ctx.zero_indexed) orelse return null;
            const cmd = @unionInit(Command, @tagName(tag), payload);
            var reply = rt.roundTripUi(.{ .command = cmd });
            defer reply.deinit(rt.gpa);
            return replyToPy(rt.abi, &reply, ctx.zero_indexed);
        }
    };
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
                const payload = parseStructPayload(rt.abi, rt.gpa, Payload, @tagName(tag), args, kwargs, ctx.zero_indexed) orelse return null;
                break :blk @unionInit(Query, @tagName(tag), payload);
            };
            var reply = rt.roundTripUi(.{ .query = q });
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

fn parseStructPayload(
    abi: *const Abi,
    gpa: Allocator,
    comptime Payload: type,
    comptime fn_name: []const u8,
    args: ?*PyObject,
    kwargs: ?*PyObject,
    zero_indexed: bool,
) ?Payload {
    const info = @typeInfo(Payload).@"struct";
    const nargs: usize = if (args != null) @intCast(@max(0, abi.PyTuple_Size(args))) else 0;
    if (nargs > info.field_names.len) {
        abi.setErrorFmt(abi.type_error, "{s}() takes at most {d} positional argument(s) ({d} given)", .{ fn_name, info.field_names.len, nargs });
        return null;
    }

    // Reject unknown keyword arguments up front.
    if (kwargs != null) {
        var pos: Py_ssize_t = 0;
        var k: ?*PyObject = null;
        var v: ?*PyObject = null;
        while (abi.PyDict_Next(kwargs, &pos, &k, &v) != 0) {
            const kstr = abi.strSlice(k) orelse {
                abi.setErrorFmt(abi.type_error, "{s}() keywords must be strings", .{fn_name});
                return null;
            };
            var known = false;
            inline for (info.field_names) |fname| {
                if (std.mem.eql(u8, kstr, fname)) known = true;
            }
            if (!known) {
                abi.setErrorFmt(abi.type_error, "{s}() got an unexpected keyword argument '{s}'", .{ fn_name, kstr });
                return null;
            }
        }
    }

    var out: Payload = undefined;
    var parsed_count: usize = 0;
    errdefer {
        inline for (info.field_names, info.field_types, 0..) |fname, T, idx| {
            if (idx < parsed_count) freeParsedField(gpa, T, @field(out, fname));
        }
    }

    inline for (info.field_names, info.field_types, info.field_attrs, 0..) |fname, T, attrs, idx| {
        const pos_obj: ?*PyObject = if (idx < nargs) abi.PyTuple_GetItem(args, @intCast(idx)) else null;
        const kw_obj: ?*PyObject = if (kwargs != null) abi.PyDict_GetItemString(kwargs, fname) else null;

        if (pos_obj != null and kw_obj != null) {
            abi.setErrorFmt(abi.type_error, "{s}() got multiple values for argument '{s}'", .{ fn_name, fname });
            freeUpTo(gpa, Payload, &out, parsed_count);
            return null;
        }
        const obj = pos_obj orelse kw_obj;
        if (obj) |py_val| {
            const val = parsePyValue(abi, gpa, T, fname, py_val, zero_indexed) orelse {
                freeUpTo(gpa, Payload, &out, parsed_count);
                return null;
            };
            @field(out, fname) = val;
        } else if (attrs.defaultValue(T)) |def| {
            @field(out, fname) = def;
        } else {
            abi.setErrorFmt(abi.type_error, "{s}() missing required argument: '{s}'", .{ fn_name, fname });
            freeUpTo(gpa, Payload, &out, parsed_count);
            return null;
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
    } else if (T == ?[]const AtomId) {
        if (v) |s| if (s.len > 0) gpa.free(s);
    }
}

fn parsePyValue(
    abi: *const Abi,
    gpa: Allocator,
    comptime T: type,
    comptime fname: []const u8,
    obj: *PyObject,
    zero_indexed: bool,
) ?T {
    if (T == bool) {
        if (!abi.isBool(obj)) {
            abi.setErrorFmt(abi.type_error, "'{s}' must be a bool", .{fname});
            return null;
        }
        return abi.PyObject_IsTrue(obj) == 1;
    }
    if (T == f64) {
        if (!abi.isFloatOrInt(obj)) {
            abi.setErrorFmt(abi.type_error, "'{s}' must be a number", .{fname});
            return null;
        }
        const v = abi.PyFloat_AsDouble(obj);
        if (abi.PyErr_Occurred() != null) return null;
        return v;
    }
    if (T == []const u8) {
        const s = abi.strSlice(obj) orelse {
            abi.setErrorFmt(abi.type_error, "'{s}' must be a str", .{fname});
            return null;
        };
        if (s.len == 0) return "";
        return gpa.dupe(u8, s) catch {
            abi.PyErr_SetString(abi.runtime_error, "out of memory");
            return null;
        };
    }
    if (T == AtomId or T == FrameId) {
        if (!abi.isInt(obj)) {
            abi.setErrorFmt(abi.type_error, "'{s}' must be an int", .{fname});
            return null;
        }
        const raw = abi.PyLong_AsLongLong(obj);
        if (abi.PyErr_Occurred() != null) return null;
        const one_based: i64 = if (zero_indexed) raw + 1 else raw;
        if (one_based <= 0) {
            if (zero_indexed) {
                abi.setErrorFmt(abi.index_error, "'{s}' index {d} must be >= 0", .{ fname, raw });
            } else {
                abi.setErrorFmt(abi.index_error, "'{s}' index {d} must be >= 1 (1-based)", .{ fname, raw });
            }
            return null;
        }
        const Backing = @typeInfo(T).@"enum".tag_type;
        if (one_based > std.math.maxInt(Backing)) {
            abi.setErrorFmt(abi.index_error, "'{s}' index out of range", .{fname});
            return null;
        }
        return @fromBackingInt(@intCast(@as(Backing, @intCast(one_based))));
    }
    if (T == []const AtomId) {
        if (abi.isStr(obj)) {
            abi.setErrorFmt(abi.type_error, "'{s}' must be a sequence of atom indices, not str", .{fname});
            return null;
        }
        const n_raw = abi.PySequence_Size(obj);
        if (n_raw < 0) {
            abi.PyErr_Clear();
            abi.setErrorFmt(abi.type_error, "'{s}' must be a sequence of atom indices", .{fname});
            return null;
        }
        const n: usize = @intCast(n_raw);
        if (n == 0) return &.{};
        const slice = gpa.alloc(AtomId, n) catch {
            abi.PyErr_SetString(abi.runtime_error, "out of memory");
            return null;
        };
        errdefer gpa.free(slice);
        for (0..n) |i| {
            const item = abi.PySequence_GetItem(obj, @intCast(i)) orelse {
                gpa.free(slice);
                return null;
            };
            defer abi.decRef(item);
            slice[i] = parsePyValue(abi, gpa, AtomId, fname, item, zero_indexed) orelse {
                gpa.free(slice);
                return null;
            };
        }
        return slice;
    }
    switch (@typeInfo(T)) {
        .optional => |opt| {
            if (abi.isNone(obj)) return null;
            return parsePyValue(abi, gpa, opt.child, fname, obj, zero_indexed);
        },
        .array => |arr| {
            if (abi.isStr(obj)) {
                abi.setErrorFmt(abi.type_error, "'{s}' must be a sequence of length {d}", .{ fname, arr.len });
                return null;
            }
            const n_raw = abi.PySequence_Size(obj);
            if (n_raw != arr.len) {
                if (abi.PyErr_Occurred() != null) abi.PyErr_Clear();
                abi.setErrorFmt(abi.value_error, "'{s}' must have length {d}", .{ fname, arr.len });
                return null;
            }
            var res: T = undefined;
            for (0..arr.len) |i| {
                const item = abi.PySequence_GetItem(obj, @intCast(i)) orelse return null;
                defer abi.decRef(item);
                res[i] = parsePyValue(abi, gpa, arr.child, fname, item, zero_indexed) orelse return null;
            }
            return res;
        },
        .@"enum" => {
            const s = abi.strSlice(obj) orelse {
                abi.setErrorFmt(abi.type_error, "'{s}' must be a str", .{fname});
                return null;
            };
            return std.meta.stringToEnum(T, s) orelse {
                abi.setErrorFmt(abi.value_error, "invalid value '{s}' for '{s}'", .{ s, fname });
                return null;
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

/// Helper: pump the runtime until the submitted job finishes, servicing
/// requests through `handler`.
fn pumpUntilDone(
    rt: *Runtime,
    ctx: anytype,
    comptime handler: fn (@TypeOf(ctx), Request) Reply,
) !void {
    while (rt.isRunning()) {
        if (rt.takeRequest()) |req| {
            var r = req;
            defer r.deinit(rt.gpa);
            rt.deliverReply(handler(ctx, r));
        } else {
            try rt.io.sleep(.fromMilliseconds(1), .awake);
        }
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
                .query => return Reply.okNone(),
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
