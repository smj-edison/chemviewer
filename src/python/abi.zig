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

pub const SharedLib = struct {
    handle: *anyopaque,

    pub fn open(gpa: Allocator, path: []const u8) Error!SharedLib {
        if (builtin.os.tag == .windows) {
            const wpath = std.unicode.utf8ToUtf16LeAllocZ(gpa, path) catch return error.OutOfMemory;
            defer gpa.free(wpath);
            const h = std.os.windows.kernel32.LoadLibraryW(wpath.ptr) orelse return error.LibraryLoadFailed;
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
            @ptrCast(std.os.windows.kernel32.GetProcAddress(@ptrCast(lib.handle), name.ptr))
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
    sys_paths: [][]u8,

    pub fn deinit(p: *Probe, gpa: Allocator) void {
        gpa.free(p.exe_path);
        gpa.free(p.lib_path);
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
    \\if os.name == "nt":
    \\    ver = f"{sys.version_info[0]}{sys.version_info[1]}"
    \\    for base in (sys.base_prefix, sys.prefix, os.path.dirname(sys.executable)):
    \\        cands.append(os.path.join(base, f"python{ver}.dll"))
    \\else:
    \\    for name in (ldlib, inst):
    \\        if name:
    \\            if os.path.isabs(name): cands.append(name)
    \\            if libdir: cands.append(os.path.join(libdir, name))
    \\            cands.append(os.path.join(sys.base_prefix, "lib", name))
    \\            cands.append(os.path.join(sys.prefix, "lib", name))
    \\lib = next((c for c in cands if c and os.path.isfile(c)), "")
    \\print(lib)
    \\for p in sys.path:
    \\    if p: print(p)
;

/// Probe a Python executable (`python3`, `.venv/bin/python`, conda/pixi python)
/// to locate its shared `libpython`, verify version >= 3.9, and collect `sys.path`.
pub fn probeExecutable(io: Io, gpa: Allocator, exe_path: []const u8) Error!Probe {
    const res = std.process.run(gpa, io, .{
        .argv = &.{ exe_path, "-I", "-c", probe_script },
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

    // Also run without -I so venv/site-packages appear in sys.path.
    const site_res = std.process.run(gpa, io, .{
        .argv = &.{ exe_path, "-c", "import sys\nfor p in sys.path:\n if p: print(p)\n" },
        .stdout_limit = .limited(256 * 1024),
        .stderr_limit = .limited(64 * 1024),
    }) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => null,
    };
    defer if (site_res) |sr| {
        gpa.free(sr.stdout);
        gpa.free(sr.stderr);
    };

    var lines = std.mem.splitScalar(u8, res.stdout, '\n');
    const ver_line = std.mem.trim(u8, lines.next() orelse return error.ProbeFailed, " \t\r");
    const dot = std.mem.findScalar(u8, ver_line, '.') orelse return error.ProbeFailed;
    const major = std.fmt.parseInt(u32, ver_line[0..dot], 10) catch return error.ProbeFailed;
    const minor = std.fmt.parseInt(u32, ver_line[dot + 1 ..], 10) catch return error.ProbeFailed;
    if (major < 3 or (major == 3 and minor < 9)) return error.PythonTooOld;

    const lib_line = std.mem.trim(u8, lines.next() orelse return error.ProbeFailed, " \t\r");
    if (lib_line.len == 0) return error.LibraryLoadFailed;

    const owned_exe = try gpa.dupe(u8, exe_path);
    errdefer gpa.free(owned_exe);
    const owned_lib = try gpa.dupe(u8, lib_line);
    errdefer gpa.free(owned_lib);

    var paths: std.ArrayList([]u8) = .empty;
    errdefer {
        for (paths.items) |s| gpa.free(s);
        paths.deinit(gpa);
    }
    const path_source = if (site_res) |sr| switch (sr.term) {
        .exited => |c| if (c == 0) sr.stdout else "",
        else => "",
    } else "";
    if (path_source.len > 0) {
        var pl = std.mem.splitScalar(u8, path_source, '\n');
        while (pl.next()) |raw| {
            const p = std.mem.trim(u8, raw, " \t\r");
            if (p.len == 0) continue;
            try paths.append(gpa, try gpa.dupe(u8, p));
        }
    } else {
        while (lines.next()) |raw| {
            const p = std.mem.trim(u8, raw, " \t\r");
            if (p.len == 0) continue;
            try paths.append(gpa, try gpa.dupe(u8, p));
        }
    }

    return .{
        .exe_path = owned_exe,
        .lib_path = owned_lib,
        .version_major = major,
        .version_minor = minor,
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

    const bin_sub = if (builtin.os.tag == .windows) "Scripts/python.exe" else "bin/python";
    const env_vars = [_][:0]const u8{ "VIRTUAL_ENV", "CONDA_PREFIX", "PIXI_ENVIRONMENT_PREFIX" };
    for (env_vars) |env_name| {
        if (std.c.getenv(env_name.ptr)) |raw| {
            const prefix = std.mem.span(raw);
            if (prefix.len == 0) continue;
            const joined = try std.fs.path.join(gpa, &.{ prefix, bin_sub });
            defer gpa.free(joined);
            if (probeExecutable(io, gpa, joined)) |probe| return probe else |_| {}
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
    PySys_GetObject: *const fn ([*:0]const u8) callconv(.c) ?*PyObject,
    PySys_SetObject: *const fn ([*:0]const u8, ?*PyObject) callconv(.c) c_int,
    PyErr_Occurred: *const fn () callconv(.c) ?*PyObject,
    PyErr_Clear: *const fn () callconv(.c) void,
    PyErr_SetString: *const fn (?*PyObject, [*:0]const u8) callconv(.c) void,
    PyErr_Print: *const fn () callconv(.c) void,
    PyErr_ExceptionMatches: *const fn (?*PyObject) callconv(.c) c_int,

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
    pub fn initInterpreter(abi: *Abi, sys_paths: []const []const u8) Error!void {
        if (abi.Py_IsInitialized() == 0) {
            abi.Py_InitializeEx(0); // 0 = do not install Python signal handlers
        }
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

        // Prepend/append probed sys.path entries (e.g. venv site-packages) if not present.
        if (sys_paths.len > 0) {
            if (abi.PySys_GetObject("path")) |py_path| {
                const append_fn = abi.PyObject_GetAttrString(py_path, "append");
                defer abi.decRef(append_fn);
                if (append_fn != null) {
                    for (sys_paths) |p| {
                        const s = abi.PyUnicode_FromStringAndSize(p.ptr, @intCast(p.len)) orelse continue;
                        defer abi.decRef(s);
                        const tup = abi.PyTuple_New(1) orelse continue;
                        defer abi.decRef(tup);
                        abi.incRef(s);
                        _ = abi.PyTuple_SetItem(tup, 0, s);
                        const r = abi.PyObject_CallObject(append_fn, tup);
                        abi.decRef(r);
                        if (abi.PyErr_Occurred() != null) abi.PyErr_Clear();
                    }
                }
            }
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
        const msg = std.fmt.bufPrint(buf[0 .. buf.len - 1], fmt, args) catch "internal error";
        if (msg.ptr == &buf) {
            buf[msg.len] = 0;
            abi.PyErr_SetString(exc, @ptrCast(&buf));
        } else {
            abi.PyErr_SetString(exc, "internal error");
        }
    }
};

const testing = std.testing;

test "probeExecutable fails cleanly on nonexistent interpreter" {
    try testing.expectError(error.PythonNotFound, probeExecutable(testing.io, testing.allocator, "/no/such/python-chemviewer-test"));
}

test "discover locates a usable Python 3.9+ interpreter on this machine" {
    var probe = try discover(testing.io, testing.allocator, null, "");
    defer probe.deinit(testing.allocator);
    try testing.expect(probe.version_major >= 3);
    if (probe.version_major == 3) try testing.expect(probe.version_minor >= 9);
    try testing.expect(probe.lib_path.len > 0);
}
