//! Runtime-loaded CPython 3.9+ Stable ABI bindings (D36).
//!
//! Loads `libpython` dynamically at runtime (`dlopen` with `RTLD_GLOBAL` on
//! POSIX so C extensions resolve Python symbols; `LoadLibraryW` on Windows).
//! Uses only Stable ABI functions and `builtins` object lookups — zero
//! compile-time Python headers/libraries and zero global data-symbol lookups.
const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const Allocator = std.mem.Allocator;

pub const PyObject = opaque {};
pub const PyThreadState = opaque {};
pub const PyGILState_STATE = c_int;
pub const Py_ssize_t = isize;

pub const METH_VARARGS: c_int = 0x0001;
pub const METH_KEYWORDS: c_int = 0x0002;
pub const Py_single_input: c_int = 256;
pub const Py_file_input: c_int = 257;
pub const Py_eval_input: c_int = 258;

pub const PyCFunction = *const fn (?*PyObject, ?*PyObject) callconv(.c) ?*PyObject;
pub const PyCFunctionWithKeywords = *const fn (?*PyObject, ?*PyObject, ?*PyObject) callconv(.c) ?*PyObject;
pub const PyCapsule_Destructor = *const fn (?*PyObject) callconv(.c) void;

pub const PyMethodDef = extern struct {
    ml_name: ?[*:0]const u8,
    ml_meth: ?*const anyopaque,
    ml_flags: c_int,
    ml_doc: ?[*:0]const u8,
};

pub const Error = error{
    PythonNotFound,
    PythonTooOld,
    LibraryLoadFailed,
    MissingSymbol,
    ProbeFailed,
    OutOfMemory,
};

const win32 = if (builtin.os.tag == .windows) struct {
    const windows = std.os.windows;
    extern "kernel32" fn LoadLibraryW(lpLibFileName: windows.LPCWSTR) callconv(.winapi) ?windows.HMODULE;
    extern "kernel32" fn GetProcAddress(hModule: windows.HMODULE, lpProcName: windows.LPCSTR) callconv(.winapi) ?windows.FARPROC;
} else struct {};

pub const SharedLib = struct {
    handle: *anyopaque,

    pub fn open(gpa: Allocator, path: []const u8) Error!SharedLib {
        if (builtin.os.tag == .windows) {
            const wpath = std.unicode.utf8ToUtf16LeAllocZ(gpa, path) catch return error.OutOfMemory;
            defer gpa.free(wpath);
            const h = win32.LoadLibraryW(wpath.ptr) orelse return error.LibraryLoadFailed;
            return .{ .handle = @ptrCast(h) };
        } else {
            const zpath = try gpa.dupeSentinel(u8, path, 0);
            defer gpa.free(zpath);
            const h = std.c.dlopen(zpath.ptr, .{ .LAZY = true, .GLOBAL = true }) orelse return error.LibraryLoadFailed;
            return .{ .handle = h };
        }
    }

    pub fn lookup(lib: SharedLib, comptime T: type, name: [:0]const u8) Error!T {
        const ptr: ?*anyopaque = if (builtin.os.tag == .windows)
            @ptrCast(win32.GetProcAddress(@ptrCast(lib.handle), name.ptr))
        else
            std.c.dlsym(lib.handle, name.ptr);
        const p = ptr orelse return error.MissingSymbol;
        return @ptrCast(@alignCast(p));
    }
};

/// Information gathered once by running a `python` executable.
pub const Probe = struct {
    exe_path: []u8,
    lib_path: []u8,
    version_major: u32,
    version_minor: u32,
    prefix: []u8,
    sys_paths: [][]u8,

    pub fn deinit(p: *Probe, gpa: Allocator) void {
        gpa.free(p.exe_path);
        gpa.free(p.lib_path);
        gpa.free(p.prefix);
        for (p.sys_paths) |s| gpa.free(s);
        gpa.free(p.sys_paths);
        p.* = undefined;
    }
};

const probe_script =
    \\import os, sys, sysconfig
    \\print(f"{sys.version_info[0]}.{sys.version_info[1]}")
    \\cands = []
    \\libdir = sysconfig.get_config_var("LIBDIR") or ""
    \\ldlib = sysconfig.get_config_var("LDLIBRARY") or ""
    \\inst = sysconfig.get_config_var("INSTSONAME") or ""
    \\fw = sysconfig.get_config_var("PYTHONFRAMEWORKPREFIX") or ""
    \\if os.name == "nt":
    \\    ver = f"{sys.version_info[0]}{sys.version_info[1]}"
    \\    for base in (sys.base_prefix, sys.prefix, os.path.dirname(sys.executable)):
    \\        cands.append(os.path.join(base, f"python{ver}.dll"))
    \\else:
    \\    for name in (inst, ldlib):
    \\        if not name or name.endswith(".a"):
    \\            continue
    \\        if os.path.isabs(name): cands.append(name)
    \\        if libdir: cands.append(os.path.join(libdir, name))
    \\        if fw: cands.append(os.path.join(fw, name))
    \\        cands.append(os.path.join(sys.base_prefix, "lib", name))
    \\        cands.append(os.path.join(sys.prefix, "lib", name))
    \\    if sys.platform == "darwin":
    \\        cands.append(os.path.join(sys.base_prefix, "Python"))
    \\lib = next((c for c in cands if c and os.path.isfile(c)), "")
    \\print(lib)
    \\print(sys.prefix)
    \\print(sys.executable)
    \\for p in sys.path:
    \\    if p: print(p)
;

/// Snapshot libc's live `environ` into an `Environ.Map` on POSIX.
///
/// On Wayland, `SDL_Init` removes `XDG_ACTIVATION_TOKEN` via `unsetenv`, which
/// leaves a trailing NULL inside Zig's pre-SDL `io.environ` slice; passing a
/// fresh `environ_map` avoids dereferencing that hole inside `std.process.run`.
fn liveEnvironMap(gpa: Allocator) Allocator.Error!?std.process.Environ.Map {
    if (builtin.os.tag == .windows) return null;
    var map: std.process.Environ.Map = .init(gpa);
    errdefer map.deinit();
    var i: usize = 0;
    while (std.c.environ[i]) |raw| : (i += 1) {
        const entry = std.mem.span(raw);
        const eq = std.mem.findScalar(u8, entry, '=') orelse continue;
        try map.put(entry[0..eq], entry[eq + 1 ..]);
    }
    return map;
}

/// Probe a Python executable (`python3`, `.venv/bin/python`, conda/pixi python)
/// to locate its shared `libpython`, verify version >= 3.9, and collect `sys.path`.
pub fn probeExecutable(io: Io, gpa: Allocator, exe_path: []const u8) Error!Probe {
    var live_env = try liveEnvironMap(gpa);
    defer if (live_env) |*m| m.deinit();

    const res = std.process.run(gpa, io, .{
        .argv = &.{ exe_path, "-S", "-c", "import site; site.main()\n" ++ probe_script },
        .environ_map = if (live_env) |*m| m else null,
        .stdout_limit = .limited(256 * 1024),
        .stderr_limit = .limited(64 * 1024),
    }) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.PythonNotFound,
    };
    defer gpa.free(res.stdout);
    defer gpa.free(res.stderr);
    switch (res.term) {
        .exited => |code| if (code != 0) return error.ProbeFailed,
        else => return error.ProbeFailed,
    }

    var lines = std.mem.splitScalar(u8, res.stdout, '\n');
    const ver_line = std.mem.trim(u8, lines.next() orelse return error.ProbeFailed, " \t\r");
    const dot = std.mem.findScalar(u8, ver_line, '.') orelse return error.ProbeFailed;
    const major = std.fmt.parseInt(u32, ver_line[0..dot], 10) catch return error.ProbeFailed;
    const minor = std.fmt.parseInt(u32, ver_line[dot + 1 ..], 10) catch return error.ProbeFailed;
    if (major < 3 or (major == 3 and minor < 9)) return error.PythonTooOld;

    const lib_line = std.mem.trim(u8, lines.next() orelse return error.ProbeFailed, " \t\r");
    if (lib_line.len == 0) return error.LibraryLoadFailed;

    const prefix_line = std.mem.trim(u8, lines.next() orelse return error.ProbeFailed, " \t\r");
    const resolved_exe = std.mem.trim(u8, lines.next() orelse exe_path, " \t\r");

    const owned_exe = try gpa.dupe(u8, if (resolved_exe.len > 0) resolved_exe else exe_path);
    errdefer gpa.free(owned_exe);
    const owned_lib = try gpa.dupe(u8, lib_line);
    errdefer gpa.free(owned_lib);
    const owned_prefix = try gpa.dupe(u8, prefix_line);
    errdefer gpa.free(owned_prefix);

    var paths: std.ArrayList([]u8) = .empty;
    errdefer {
        for (paths.items) |s| gpa.free(s);
        paths.deinit(gpa);
    }
    while (lines.next()) |raw| {
        const p = std.mem.trim(u8, raw, " \t\r");
        if (p.len == 0) continue;
        try paths.append(gpa, try gpa.dupe(u8, p));
    }

    return .{
        .exe_path = owned_exe,
        .lib_path = owned_lib,
        .version_major = major,
        .version_minor = minor,
        .prefix = owned_prefix,
        .sys_paths = try paths.toOwnedSlice(gpa),
    };
}

/// Discover a usable Python 3.9+ executable according to D36 precedence:
/// 1. explicit `--python` path
/// 2. remembered `settings.python_path`
/// 3. active environment (`VIRTUAL_ENV`, `CONDA_PREFIX`, `PIXI_ENVIRONMENT_PREFIX`)
/// 4. `python3` / `python` on `PATH`
pub fn discover(io: Io, gpa: Allocator, explicit: ?[]const u8, remembered: []const u8) Error!Probe {
    if (explicit) |p| if (p.len > 0) return probeExecutable(io, gpa, p);
    if (remembered.len > 0) {
        if (probeExecutable(io, gpa, remembered)) |probe| return probe else |_| {}
    }

    const bin_subs: []const []const u8 = if (builtin.os.tag == .windows)
        &.{ "python.exe", "Scripts/python.exe" }
    else
        &.{"bin/python"};
    const env_vars = [_][:0]const u8{ "VIRTUAL_ENV", "CONDA_PREFIX", "PIXI_ENVIRONMENT_PREFIX" };
    for (env_vars) |env_name| {
        if (std.c.getenv(env_name.ptr)) |raw| {
            const prefix = std.mem.span(raw);
            if (prefix.len == 0) continue;
            for (bin_subs) |bin_sub| {
                const joined = try std.fs.path.join(gpa, &.{ prefix, bin_sub });
                defer gpa.free(joined);
                if (probeExecutable(io, gpa, joined)) |probe| return probe else |_| {}
            }
        }
    }

    const defaults = if (builtin.os.tag == .windows)
        [_][]const u8{ "python.exe", "python3.exe" }
    else
        [_][]const u8{ "python3", "python" };
    for (defaults) |name| {
        if (probeExecutable(io, gpa, name)) |probe| return probe else |_| {}
    }
    return error.PythonNotFound;
}

/// Loaded CPython Stable ABI function table + cached builtin references.
pub const Abi = struct {
    lib: SharedLib,

    // Lifecycle & GIL
    Py_InitializeEx: *const fn (c_int) callconv(.c) void,
    Py_IsInitialized: *const fn () callconv(.c) c_int,
    Py_IncRef: *const fn (?*PyObject) callconv(.c) void,
    Py_DecRef: *const fn (?*PyObject) callconv(.c) void,
    PyGILState_Ensure: *const fn () callconv(.c) PyGILState_STATE,
    PyGILState_Release: *const fn (PyGILState_STATE) callconv(.c) void,
    PyEval_SaveThread: *const fn () callconv(.c) ?*PyThreadState,
    PyEval_RestoreThread: *const fn (?*PyThreadState) callconv(.c) void,
    PyThread_get_thread_ident: *const fn () callconv(.c) c_ulong,
    PyThreadState_SetAsyncExc: *const fn (c_ulong, ?*PyObject) callconv(.c) c_int,

    // Modules, functions, capsules
    PyModule_New: *const fn ([*:0]const u8) callconv(.c) ?*PyObject,
    PyModule_AddObject: *const fn (?*PyObject, [*:0]const u8, ?*PyObject) callconv(.c) c_int,
    PyCFunction_NewEx: *const fn (*PyMethodDef, ?*PyObject, ?*PyObject) callconv(.c) ?*PyObject,
    PyCapsule_New: *const fn (?*anyopaque, ?[*:0]const u8, ?PyCapsule_Destructor) callconv(.c) ?*PyObject,
    PyCapsule_GetPointer: *const fn (?*PyObject, ?[*:0]const u8) callconv(.c) ?*anyopaque,
    PyCapsule_SetPointer: *const fn (?*PyObject, ?*anyopaque) callconv(.c) c_int,
    PyImport_ImportModule: *const fn ([*:0]const u8) callconv(.c) ?*PyObject,
    PyImport_GetModuleDict: *const fn () callconv(.c) ?*PyObject,

    // Dict, attributes, calls
    PyDict_New: *const fn () callconv(.c) ?*PyObject,
    PyDict_SetItemString: *const fn (?*PyObject, [*:0]const u8, ?*PyObject) callconv(.c) c_int,
    PyDict_GetItemString: *const fn (?*PyObject, [*:0]const u8) callconv(.c) ?*PyObject,
    PyDict_Next: *const fn (?*PyObject, *Py_ssize_t, *?*PyObject, *?*PyObject) callconv(.c) c_int,
    PyObject_GetAttrString: *const fn (?*PyObject, [*:0]const u8) callconv(.c) ?*PyObject,
    PyObject_SetAttrString: *const fn (?*PyObject, [*:0]const u8, ?*PyObject) callconv(.c) c_int,
    PyObject_IsInstance: *const fn (?*PyObject, ?*PyObject) callconv(.c) c_int,
    PyObject_IsTrue: *const fn (?*PyObject) callconv(.c) c_int,
    PyObject_Str: *const fn (?*PyObject) callconv(.c) ?*PyObject,
    PyObject_Repr: *const fn (?*PyObject) callconv(.c) ?*PyObject,
    PyObject_CallObject: *const fn (?*PyObject, ?*PyObject) callconv(.c) ?*PyObject,
    PyCallable_Check: *const fn (?*PyObject) callconv(.c) c_int,

    // Primitives & sequences
    PyLong_FromLongLong: *const fn (c_longlong) callconv(.c) ?*PyObject,
    PyLong_AsLongLong: *const fn (?*PyObject) callconv(.c) c_longlong,
    PyFloat_FromDouble: *const fn (f64) callconv(.c) ?*PyObject,
    PyFloat_AsDouble: *const fn (?*PyObject) callconv(.c) f64,
    PyBool_FromLong: *const fn (c_long) callconv(.c) ?*PyObject,
    PyUnicode_FromStringAndSize: *const fn ([*]const u8, Py_ssize_t) callconv(.c) ?*PyObject,
    PyUnicode_FromString: *const fn ([*:0]const u8) callconv(.c) ?*PyObject,
    PyUnicode_AsUTF8AndSize: *const fn (?*PyObject, *Py_ssize_t) callconv(.c) ?[*]const u8,
    PyList_New: *const fn (Py_ssize_t) callconv(.c) ?*PyObject,
    PyList_SetItem: *const fn (?*PyObject, Py_ssize_t, ?*PyObject) callconv(.c) c_int,
    PyTuple_New: *const fn (Py_ssize_t) callconv(.c) ?*PyObject,
    PyTuple_SetItem: *const fn (?*PyObject, Py_ssize_t, ?*PyObject) callconv(.c) c_int,
    PyTuple_Size: *const fn (?*PyObject) callconv(.c) Py_ssize_t,
    PyTuple_GetItem: *const fn (?*PyObject, Py_ssize_t) callconv(.c) ?*PyObject,
    PySequence_Size: *const fn (?*PyObject) callconv(.c) Py_ssize_t,
    PySequence_GetItem: *const fn (?*PyObject, Py_ssize_t) callconv(.c) ?*PyObject,

    // Execution, sys & errors
    PyRun_StringFlags: *const fn ([*:0]const u8, c_int, ?*PyObject, ?*PyObject, ?*anyopaque) callconv(.c) ?*PyObject,
    Py_CompileString: *const fn ([*:0]const u8, [*:0]const u8, c_int) callconv(.c) ?*PyObject,
    PyEval_EvalCode: *const fn (?*PyObject, ?*PyObject, ?*PyObject) callconv(.c) ?*PyObject,
    PySys_GetObject: *const fn ([*:0]const u8) callconv(.c) ?*PyObject,
    PySys_SetObject: *const fn ([*:0]const u8, ?*PyObject) callconv(.c) c_int,
    PyErr_Occurred: *const fn () callconv(.c) ?*PyObject,
    PyErr_Clear: *const fn () callconv(.c) void,
    PyErr_SetString: *const fn (?*PyObject, [*:0]const u8) callconv(.c) void,
    PyErr_Print: *const fn () callconv(.c) void,
    PyErr_ExceptionMatches: *const fn (?*PyObject) callconv(.c) c_int,
    PyErr_Fetch: *const fn (*?*PyObject, *?*PyObject, *?*PyObject) callconv(.c) void,
    PyErr_NormalizeException: *const fn (*?*PyObject, *?*PyObject, *?*PyObject) callconv(.c) void,

    // Cached builtins populated after `Py_InitializeEx` (owned refs).
    none: ?*PyObject = null,
    int_type: ?*PyObject = null,
    float_type: ?*PyObject = null,
    str_type: ?*PyObject = null,
    bool_type: ?*PyObject = null,
    index_error: ?*PyObject = null,
    value_error: ?*PyObject = null,
    type_error: ?*PyObject = null,
    runtime_error: ?*PyObject = null,
    keyboard_interrupt: ?*PyObject = null,

    pub fn load(gpa: Allocator, lib_path: []const u8) Error!Abi {
        const lib = try SharedLib.open(gpa, lib_path);
        var abi: Abi = undefined;
        abi.lib = lib;
        const info = @typeInfo(Abi).@"struct";
        inline for (info.field_names, info.field_types) |name, T| {
            if (comptime std.mem.startsWith(u8, name, "Py")) {
                @field(abi, name) = try lib.lookup(T, name);
            }
        }
        abi.none = null;
        abi.int_type = null;
        abi.float_type = null;
        abi.str_type = null;
        abi.bool_type = null;
        abi.index_error = null;
        abi.value_error = null;
        abi.type_error = null;
        abi.runtime_error = null;
        abi.keyboard_interrupt = null;
        return abi;
    }

    /// Initialize CPython (if not already initialized) and cache builtin types.
    /// Must be called on the Python thread before releasing the GIL.
    pub fn initInterpreter(abi: *Abi, probe: *const Probe) Error!void {
        const was_init = abi.Py_IsInitialized() != 0;
        if (!was_init) {
            abi.Py_InitializeEx(0); // 0 = do not install Python signal handlers
        }
        errdefer if (!was_init and abi.Py_IsInitialized() != 0) {
            _ = abi.PyEval_SaveThread();
        };

        const builtins = abi.PyImport_ImportModule("builtins") orelse return error.MissingSymbol;
        defer abi.decRef(builtins);

        abi.none = abi.PyObject_GetAttrString(builtins, "None") orelse return error.MissingSymbol;
        abi.int_type = abi.PyObject_GetAttrString(builtins, "int") orelse return error.MissingSymbol;
        abi.float_type = abi.PyObject_GetAttrString(builtins, "float") orelse return error.MissingSymbol;
        abi.str_type = abi.PyObject_GetAttrString(builtins, "str") orelse return error.MissingSymbol;
        abi.bool_type = abi.PyObject_GetAttrString(builtins, "bool") orelse return error.MissingSymbol;
        abi.index_error = abi.PyObject_GetAttrString(builtins, "IndexError") orelse return error.MissingSymbol;
        abi.value_error = abi.PyObject_GetAttrString(builtins, "ValueError") orelse return error.MissingSymbol;
        abi.type_error = abi.PyObject_GetAttrString(builtins, "TypeError") orelse return error.MissingSymbol;
        abi.runtime_error = abi.PyObject_GetAttrString(builtins, "RuntimeError") orelse return error.MissingSymbol;
        abi.keyboard_interrupt = abi.PyObject_GetAttrString(builtins, "KeyboardInterrupt") orelse return error.MissingSymbol;

        // Apply probed environment's sys.path (prepended in order so venv/conda/pixi
        // site-packages take precedence over system site-packages) plus sys.prefix/executable.
        if (abi.PyImport_ImportModule("sys")) |sys_mod| {
            defer abi.decRef(sys_mod);
            if (probe.prefix.len > 0) {
                if (abi.PyUnicode_FromStringAndSize(probe.prefix.ptr, @intCast(probe.prefix.len))) |s| {
                    defer abi.decRef(s);
                    _ = abi.PyObject_SetAttrString(sys_mod, "prefix", s);
                }
            }
            if (probe.exe_path.len > 0) {
                if (abi.PyUnicode_FromStringAndSize(probe.exe_path.ptr, @intCast(probe.exe_path.len))) |s| {
                    defer abi.decRef(s);
                    _ = abi.PyObject_SetAttrString(sys_mod, "executable", s);
                }
            }
            if (probe.sys_paths.len > 0) {
                if (abi.PySys_GetObject("path")) |py_path| {
                    const insert_fn = abi.PyObject_GetAttrString(py_path, "insert");
                    defer abi.decRef(insert_fn);
                    if (insert_fn != null) {
                        var idx: usize = probe.sys_paths.len;
                        while (idx > 0) {
                            idx -= 1;
                            const p = probe.sys_paths[idx];
                            const zero = abi.PyLong_FromLongLong(0) orelse continue;
                            defer abi.decRef(zero);
                            const s = abi.PyUnicode_FromStringAndSize(p.ptr, @intCast(p.len)) orelse continue;
                            defer abi.decRef(s);
                            const tup = abi.PyTuple_New(2) orelse continue;
                            defer abi.decRef(tup);
                            abi.incRef(zero);
                            abi.incRef(s);
                            _ = abi.PyTuple_SetItem(tup, 0, zero);
                            _ = abi.PyTuple_SetItem(tup, 1, s);
                            const r = abi.PyObject_CallObject(insert_fn, tup);
                            abi.decRef(r);
                            if (abi.PyErr_Occurred() != null) abi.PyErr_Clear();
                        }
                    }
                }
            }
            if (abi.PyErr_Occurred() != null) abi.PyErr_Clear();
        }
    }

    pub fn incRef(abi: *const Abi, obj: ?*PyObject) void {
        if (obj != null) abi.Py_IncRef(obj);
    }

    pub fn decRef(abi: *const Abi, obj: ?*PyObject) void {
        if (obj != null) abi.Py_DecRef(obj);
    }

    pub fn newNone(abi: *const Abi) ?*PyObject {
        abi.incRef(abi.none);
        return abi.none;
    }

    pub fn isNone(abi: *const Abi, obj: ?*PyObject) bool {
        return obj == abi.none;
    }

    pub fn isBool(abi: *const Abi, obj: ?*PyObject) bool {
        return obj != null and abi.PyObject_IsInstance(obj, abi.bool_type) == 1;
    }

    pub fn isInt(abi: *const Abi, obj: ?*PyObject) bool {
        // In Python `isinstance(True, int)` is True; exclude bool for integer args.
        return obj != null and !abi.isBool(obj) and abi.PyObject_IsInstance(obj, abi.int_type) == 1;
    }

    pub fn isFloatOrInt(abi: *const Abi, obj: ?*PyObject) bool {
        return obj != null and !abi.isBool(obj) and (abi.PyObject_IsInstance(obj, abi.float_type) == 1 or abi.PyObject_IsInstance(obj, abi.int_type) == 1);
    }

    pub fn isStr(abi: *const Abi, obj: ?*PyObject) bool {
        return obj != null and abi.PyObject_IsInstance(obj, abi.str_type) == 1;
    }

    pub fn strSlice(abi: *const Abi, obj: ?*PyObject) ?[]const u8 {
        if (!abi.isStr(obj)) return null;
        var len: Py_ssize_t = 0;
        const ptr = abi.PyUnicode_AsUTF8AndSize(obj, &len) orelse return null;
        if (len < 0) return null;
        return ptr[0..@intCast(len)];
    }

    pub fn setErrorFmt(abi: *const Abi, exc: ?*PyObject, comptime fmt: []const u8, args: anytype) void {
        var buf: [512]u8 = undefined;
        var w = Io.Writer.fixed(buf[0 .. buf.len - 1]);
        w.print(fmt, args) catch {};
        buf[w.end] = 0;
        abi.PyErr_SetString(exc, @ptrCast(&buf));
    }

    /// Fetch and clear the current Python exception, formatting it as a single
    /// owned string (`"ExcType: message"` or `"ExcType"`).
    pub fn fetchErrorString(abi: *const Abi, gpa: Allocator) Allocator.Error![]u8 {
        var ptype: ?*PyObject = null;
        var pvalue: ?*PyObject = null;
        var ptb: ?*PyObject = null;
        abi.PyErr_Fetch(&ptype, &pvalue, &ptb);
        if (ptype == null) return gpa.dupe(u8, "Python error");
        abi.PyErr_NormalizeException(&ptype, &pvalue, &ptb);
        defer {
            abi.decRef(ptype);
            abi.decRef(pvalue);
            abi.decRef(ptb);
        }

        var type_name: []const u8 = "Exception";
        const name_obj = abi.PyObject_GetAttrString(ptype, "__name__");
        defer abi.decRef(name_obj);
        if (abi.strSlice(name_obj)) |s| type_name = s;

        const msg_obj = if (pvalue != null) abi.PyObject_Str(pvalue) else null;
        defer abi.decRef(msg_obj);
        const msg = abi.strSlice(msg_obj) orelse "";
        if (abi.PyErr_Occurred() != null) abi.PyErr_Clear();

        if (msg.len > 0) {
            return std.fmt.allocPrint(gpa, "{s}: {s}", .{ type_name, msg });
        }
        return gpa.dupe(u8, type_name);
    }
};

const testing = std.testing;

test "probeExecutable fails cleanly on nonexistent interpreter" {
    try testing.expectError(error.PythonNotFound, probeExecutable(testing.io, testing.allocator, "/no/such/python-chemviewer-test"));
}

test "discover locates a usable Python 3.9+ interpreter on this machine" {
    var probe = discover(testing.io, testing.allocator, null, "") catch |err| {
        if (builtin.os.tag == .windows and err == error.PythonNotFound) return error.SkipZigTest;
        return err;
    };
    defer probe.deinit(testing.allocator);
    try testing.expect(probe.version_major >= 3);
    if (probe.version_major == 3) try testing.expect(probe.version_minor >= 9);
    try testing.expect(probe.lib_path.len > 0);
}

test "probeExecutable survives null hole in io.environ left by SDL unsetenv on KDE Wayland" {
    if (builtin.os.tag == .windows) return;
    var path_entry = "PATH=/usr/local/bin:/usr/bin:/bin".*;
    var token_entry = "XDG_ACTIVATION_TOKEN=kde-plasma-token".*;
    var hole = [_:null]?[*:0]u8{ &path_entry, &token_entry };
    var threaded: Io.Threaded = .init(testing.allocator, .{
        .environ = .{ .block = .{ .slice = hole[0..2 :null] } },
    });
    defer threaded.deinit();
    const io = threaded.io();
    // Same pre-SDL warmup as main.zig, then simulate SDL_Init calling unsetenv("XDG_ACTIVATION_TOKEN").
    if (io.lockStderr(&.{}, null)) |_| io.unlockStderr() else |_| {}
    hole[1] = null;

    var probe = try probeExecutable(io, testing.allocator, "python3");
    defer probe.deinit(testing.allocator);
    try testing.expect(probe.version_major >= 3);
}
