//! ImGui Console panel and `py.Runtime` lifecycle owner (D36).
//!
//! Command/query execution and Python request bridging live in `dispatch.zig`;
//! this module owns only the Console UI widget, log buffer, clipboard export,
//! and lazy initialization / teardown of the CPython worker thread.
const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const c = @import("c");
const cv = @import("chemviewer");
const Command = cv.commands.Command;
const py = @import("../python/runtime.zig");
const App = @import("App.zig");
const ui = @import("ui.zig");
const computed_mod = @import("computed.zig");
const dispatch_mod = @import("dispatch.zig");

pub const State = struct {
    log: cv.console.Console,
    show: bool = false,
    runtime: ?*py.Runtime = null,
    init_error: ?[]u8 = null,
    explicit_python: ?[]const u8 = null,
    mirror_stdio: bool = false,
    mirror_commands: bool = false,
    use_sdl_wake: bool = false,

    /// Records the in-flight async `FinishOp` awaited by the active Python job
    /// solely so `dispatch.stop(app)` can cancel that exact operation.
    active_await: ?py.FinishOp = null,

    input_buf: [4096]u8 = @splat(0),
    python_path_buf: [512]u8 = @splat(0),
    /// Cached NUL-terminated rendering of `log.entries` for the selectable
    /// read-only multiline log view; rebuilt only when `log.generation` changes.
    log_buf: std.ArrayList(u8) = .empty,
    log_buf_gen: u64 = std.math.maxInt(u64),
    last_gen: u64 = 0,
    scroll_to_bottom: u8 = 0,
    refocus_input: bool = false,
    pending_history: ?[]const u8 = null,

    pub fn init(gpa: Allocator) State {
        return .{ .log = .init(gpa) };
    }

    pub fn deinit(s: *State, gpa: Allocator) void {
        if (s.runtime) |rt| {
            rt.deinit();
            s.runtime = null;
        }
        if (s.init_error) |e| {
            gpa.free(e);
            s.init_error = null;
        }
        s.active_await = null;
        s.log_buf.deinit(gpa);
        s.log.deinit();
    }

    pub fn busy(s: *const State) bool {
        if (s.runtime) |rt| return rt.isRunning();
        return false;
    }
};

pub fn wakeSdl(_: ?*anyopaque) void {
    var ev: c.SDL_Event = .{ .type = c.SDL_EVENT_USER };
    _ = c.SDL_PushEvent(&ev);
}

/// Ensure the CPython worker thread is running (lazily initialized on first
/// Console open, `--script`, `--repl`, Find/Computed, or explicit connect).
pub fn ensureRuntime(app: *App) bool {
    const s = &app.console;
    if (s.runtime != null) return true;
    if (s.init_error != null) return false;
    return startRuntime(app);
}

pub fn startRuntime(app: *App) bool {
    const s = &app.console;
    if (s.runtime != null) return true;
    if (s.init_error) |e| {
        app.gpa.free(e);
        s.init_error = null;
    }
    const rt = py.Runtime.init(app.io, app.gpa, .{
        .explicit_python = s.explicit_python,
        .remembered_python = app.settings.python_path.text(),
        .mirror_stdio = s.mirror_stdio,
        .wake_fn = if (s.use_sdl_wake) wakeSdl else null,
    }) catch |e| {
        const why: []const u8 = switch (e) {
            error.PythonNotFound => "not found",
            error.PythonTooOld => "version < 3.9",
            error.LibraryLoadFailed => "failed to load libpython",
            error.MissingSymbol => "incompatible CPython ABI",
            error.ProbeFailed => "interpreter probe failed",
            else => @errorName(e),
        };
        s.init_error = std.fmt.allocPrint(app.gpa, "Python 3.9+ unavailable ({s}). Set a Python executable path below.", .{why}) catch null;
        return false;
    };
    s.runtime = rt;
    computed_mod.startPending(app);
    return true;
}

/// Append a formatted command echo to the Console log (and stdout if mirrored).
pub fn echoCommand(app: *App, cmd: Command, verbose_step: bool) void {
    const before = app.console.log.generation;
    app.console.log.recordCommand(cmd, verbose_step) catch return;
    if (app.console.mirror_commands and app.console.log.generation != before) {
        if (app.console.log.entries.getLastOrNull()) |entry| {
            const f = Io.File.stdout();
            f.writeStreamingAll(app.io, entry.text) catch {};
            f.writeStreamingAll(app.io, "\n") catch {};
        }
    }
}

/// Append an error message to the Console log (and stderr if mirrored).
pub fn appendError(app: *App, message: []const u8) void {
    app.console.log.append(.err, message, false) catch {};
    if (app.console.mirror_commands) {
        const f = Io.File.stderr();
        f.writeStreamingAll(app.io, message) catch {};
        f.writeStreamingAll(app.io, "\n") catch {};
    }
}

// ------------------------------------------------------------ ImGui panel

fn inputCallback(data: [*c]c.ImGuiInputTextCallbackData) callconv(.c) c_int {
    const app: *App = @ptrCast(@alignCast(data.*.UserData));
    const s = &app.console;
    if (s.pending_history) |rep| {
        s.pending_history = null;
        c.ImGuiInputTextCallbackData_DeleteChars(data, 0, data.*.BufTextLen);
        c.ImGuiInputTextCallbackData_InsertChars(data, 0, rep.ptr, rep.ptr + rep.len);
    }
    ui.refineDoubleClickSelection(data);
    return 0;
}

/// Floating Console panel (`View > Console` or `` ` ``).
pub fn draw(app: *App, timeline_h: f32) void {
    const s = &app.console;
    if (!s.show) return;
    _ = ensureRuntime(app);

    const vp = c.igGetMainViewport();
    const fs = c.igGetFontSize();
    const pad = fs * 0.7;
    const width = @min(fs * 34, @max(fs * 18, vp.*.Size.x * 0.42));
    const height = @min(fs * 18, @max(fs * 10, vp.*.Size.y * 0.32));
    const cond = app.layoutCond();
    c.igSetNextWindowPos(
        ui.v2(vp.*.Pos.x + vp.*.Size.x - width - pad, vp.*.Pos.y + vp.*.Size.y - timeline_h - height - pad),
        cond,
        ui.v2(0, 0),
    );
    c.igSetNextWindowSize(ui.v2(width, height), cond);
    if (!c.igBegin("Console", &s.show, 0)) {
        c.igEnd();
        return;
    }
    defer c.igEnd();
    app.cover();

    // Top controls row: Verbose, Copy, Clear, Stop/status.
    _ = c.igCheckbox("Verbose", &s.log.verbose);
    ui.tooltip("Also echo camera moves and intermediate gesture steps.");
    c.igSameLine(0, fs * 0.6);
    if (c.igSmallButton("Copy")) copyScriptToClipboard(app);
    ui.tooltip("Copy echoed commands as a Python script.");
    c.igSameLine(0, fs * 0.4);
    if (c.igSmallButton("Clear")) s.log.clear();

    const running = if (s.runtime) |rt| rt.isRunning() else false;
    c.igSameLine(0, fs * 0.6);
    if (running) {
        if (c.igSmallButton("Stop")) dispatch_mod.stop(app);
        c.igSameLine(0, fs * 0.4);
        ui.textDisabled("Running...", .{});
    } else if (s.runtime != null) {
        const ver = py.Runtime.pythonVersion();
        ui.textDisabled("Python {d}.{d}", .{ ver[0], ver[1] });
    } else {
        ui.textDisabled("No Python", .{});
    }

    // If Python failed to initialize, show a clear inline picker.
    if (s.init_error) |msg| {
        ui.textWrapped("{s}", .{msg});
        c.igSetNextItemWidth(-fs * 5.5);
        _ = c.igInputTextWithHint("##py_path", "/path/to/python3", &s.python_path_buf, s.python_path_buf.len, 0, null, null);
        c.igSameLine(0, fs * 0.3);
        if (c.igSmallButton("Connect")) {
            const p = std.mem.sliceTo(&s.python_path_buf, 0);
            if (p.len > 0) {
                app.settings.python_path = cv.settings.Path.of(p);
                app.settings_changed = true;
                s.explicit_python = null;
                _ = startRuntime(app);
            }
        }
    }

    c.igSeparator();

    // Scrollable, selectable log region (drag-select + Ctrl+C, or right-click menu).
    syncLogBuf(app);
    const cur_text = std.mem.sliceTo(&s.input_buf, 0);
    var line_count: usize = 1;
    for (cur_text) |ch| if (ch == '\n') {
        line_count += 1;
    };
    const vis_lines: f32 = @floatFromInt(@min(line_count, 5));
    const input_h = c.igGetTextLineHeight() * vis_lines + c.igGetStyle().*.FramePadding.y * 2;
    const footer_h = input_h + c.igGetStyle().*.ItemSpacing.y * 2 + fs * 0.3;
    if (s.last_gen != s.log.generation) {
        s.last_gen = s.log.generation;
        s.scroll_to_bottom = 2;
    }
    if (s.scroll_to_bottom > 0) {
        c.igSetNextWindowScroll(ui.v2(-1, 1e9));
        s.scroll_to_bottom -= 1;
    }
    c.igPushStyleColor_U32(c.ImGuiCol_FrameBg, 0);
    c.igPushStyleVar_Vec2(c.ImGuiStyleVar_FramePadding, ui.v2(2, 2));
    var empty_buf = [1]u8{0};
    const log_ptr: [*c]u8 = if (s.log_buf.items.len > 0) s.log_buf.items.ptr else &empty_buf;
    const log_cap: usize = if (s.log_buf.items.len > 0) s.log_buf.items.len else empty_buf.len;
    _ = c.igInputTextMultiline("##console_log", log_ptr, log_cap, ui.v2(-1, -footer_h), c.ImGuiInputTextFlags_ReadOnly, null, null);
    c.igPopStyleVar(1);
    c.igPopStyleColor(1);
    if (c.igBeginPopupContextItem("##console_log_ctx", c.ImGuiPopupFlags_MouseButtonRight)) {
        const has_entries = s.log.entries.items.len > 0;
        if (c.igMenuItem_Bool("Copy log", null, false, has_entries)) copyLogToClipboard(app);
        if (c.igMenuItem_Bool("Copy commands as script", null, false, has_entries)) copyScriptToClipboard(app);
        c.igSeparator();
        if (c.igMenuItem_Bool("Clear", null, false, has_entries)) s.log.clear();
        c.igEndPopup();
    }

    c.igSeparator();

    // Multi-line input prompt at bottom: Enter runs, Shift+Enter inserts newline,
    // Up/Down on single-line (or Alt+Up/Down) cycles history.
    if (s.refocus_input) {
        c.igSetKeyboardFocusHere(0);
        s.refocus_input = false;
    }
    const input_w = @max(fs * 6, c.igGetContentRegionAvail().x - fs * 3.8);
    const flags = c.ImGuiInputTextFlags_EnterReturnsTrue |
        c.ImGuiInputTextFlags_CtrlEnterForNewLine |
        c.ImGuiInputTextFlags_CallbackAlways;
    const submitted_enter = c.igInputTextMultiline("##console_in", &s.input_buf, s.input_buf.len, ui.v2(input_w, input_h), flags, inputCallback, app);
    if (c.igIsItemActive()) {
        const single_line = std.mem.findScalar(u8, std.mem.sliceTo(&s.input_buf, 0), '\n') == null;
        const alt = (c.SDL_GetModState() & c.SDL_KMOD_ALT) != 0;
        if (single_line or alt) {
            if (c.igIsKeyPressed_Bool(c.ImGuiKey_UpArrow, true)) {
                s.pending_history = s.log.historyPrev(std.mem.sliceTo(&s.input_buf, 0)) catch null;
            } else if (c.igIsKeyPressed_Bool(c.ImGuiKey_DownArrow, true)) {
                s.pending_history = s.log.historyNext();
            }
        }
    }
    ui.tooltip("Enter runs, Shift+Enter inserts a newline, Up/Down cycles history.");
    c.igSameLine(0, fs * 0.3);
    const submitted_btn = c.igButton("Run", ui.v2(-1, input_h));
    if (submitted_enter or submitted_btn) {
        const text = std.mem.sliceTo(&s.input_buf, 0);
        submitConsoleInput(app, text);
        s.input_buf[0] = 0;
        s.refocus_input = true;
    }
}

pub fn submitConsoleInput(app: *App, raw: []const u8) void {
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    if (trimmed.len == 0) return;
    app.console.log.recordInput(trimmed) catch {};
    if (!ensureRuntime(app)) {
        app.console.log.append(.err, app.console.init_error orelse "Python unavailable", false) catch {};
        return;
    }
    app.console.runtime.?.submit(trimmed, .interactive, "<console>") catch |e| switch (e) {
        error.Busy => app.console.log.append(.err, "A script is already running; click Stop first", false) catch {},
        error.Stopping => {},
        error.OutOfMemory => app.console.log.append(.err, "Out of memory", false) catch {},
    };
}

pub fn syncLogBuf(app: *App) void {
    const s = &app.console;
    if (s.log_buf_gen == s.log.generation) return;
    s.log_buf.clearRetainingCapacity();
    for (s.log.entries.items, 0..) |entry, i| {
        if (i > 0) s.log_buf.append(app.gpa, '\n') catch return;
        if (entry.kind == .input) s.log_buf.appendSlice(app.gpa, ">>> ") catch return;
        s.log_buf.appendSlice(app.gpa, entry.text) catch return;
    }
    s.log_buf.append(app.gpa, 0) catch return;
    s.log_buf_gen = s.log.generation;
}

fn copyLogToClipboard(app: *App) void {
    syncLogBuf(app);
    const items = app.console.log_buf.items;
    const text = if (items.len > 1) items[0 .. items.len - 1] else "";
    if (text.len == 0) return app.inform("Nothing in console log to copy", .{});
    App.setClipboardText(text) catch |e| return app.fail("Could not copy log: {t}", .{e});
    app.inform("Copied console log", .{});
}

fn copyScriptToClipboard(app: *App) void {
    var out: Io.Writer.Allocating = .init(app.gpa);
    defer out.deinit();
    app.console.log.writeScript(&out.writer) catch return app.fail("Could not copy script: out of memory", .{});
    const text = out.written();
    if (text.len == 0) return app.inform("No commands to copy", .{});
    App.setClipboardText(text) catch |e| return app.fail("Could not copy script: {t}", .{e});
    app.inform("Copied commands as Python script", .{});
}
