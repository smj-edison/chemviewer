//! Console panel, shared Command dispatcher, and Python worker bridge (D36).
//!
//! Both UI actions (`runCommand`) and Python `cv.*` calls (`update` draining
//! `py.Runtime`) execute through `execute()`, guaranteeing one behavioral path.
const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const c = @import("c");
const cv = @import("chemviewer");
const commands = cv.commands;
const Command = commands.Command;
const AtomId = commands.AtomId;
const FrameId = commands.FrameId;
const py = @import("../python/runtime.zig");
const App = @import("App.zig");
const ui = @import("ui.zig");
const plot_mod = @import("plot.zig");

pub const Origin = enum { ui, script };

pub const State = struct {
    log: cv.console.Console,
    show: bool = false,
    runtime: ?*py.Runtime = null,
    init_error: ?[]u8 = null,
    explicit_python: ?[]const u8 = null,
    mirror_stdio: bool = false,
    use_sdl_wake: bool = false,

    input_buf: [4096]u8 = @splat(0),
    python_path_buf: [512]u8 = @splat(0),
    last_gen: u64 = 0,
    refocus_input: bool = false,

    /// Parked async operation waiting for streamed frame load, saving, or modal.
    parked: ?Parked = null,

    pub const Parked = union(enum) {
        goto: struct { index: usize },
        save: void,
        leave: struct { document: u64, kind: LeaveKind },
    };

    pub const LeaveKind = enum { open, reload, close, paste };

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
        s.log.deinit();
    }

    pub fn busy(s: *const State) bool {
        if (s.parked != null) return true;
        if (s.runtime) |rt| return rt.isRunning();
        return false;
    }
};

fn wakeSdl(_: ?*anyopaque) void {
    var ev: c.SDL_Event = .{ .type = c.SDL_EVENT_USER };
    _ = c.SDL_PushEvent(&ev);
}

/// Ensure the CPython worker thread is running (lazily initialized on first
/// Console open, `--script`, `--repl`, or explicit connect).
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
        s.init_error = std.fmt.allocPrint(app.gpa, "Python 3.9+ unavailable ({t}). Set a python executable path below.", .{e}) catch null;
        return false;
    };
    s.runtime = rt;
    return true;
}

/// Execute a UI-initiated command on the UI thread (never touches the Python GIL)
/// and echo it into the Console log.
pub fn runUi(app: *App, cmd: Command) void {
    runUiOpts(app, cmd, false);
}

pub fn runUiOpts(app: *App, cmd: Command, verbose_step: bool) void {
    var reply = executeCommand(app, cmd, .ui);
    defer reply.deinit(app.gpa);
    app.console.log.recordCommand(cmd, verbose_step) catch {};
    switch (reply) {
        .ok => {},
        .err => |e| app.console.log.append(.err, e.message, false) catch {},
    }
}

/// Record an already-performed UI action as an echoed command (used where the
/// UI interaction itself mutated state incrementally and commits one command).
pub fn echoUi(app: *App, cmd: Command, verbose_step: bool) void {
    app.console.log.recordCommand(cmd, verbose_step) catch {};
}

/// Drain Python output chunks, advance any parked async reply, and service
/// incoming `cv.*` requests from the script worker thread (up to ~4 ms/frame).
pub fn update(app: *App) void {
    const s = &app.console;
    const rt = s.runtime orelse return;

    // 1. Drain stdout/stderr into Console log.
    var chunks: std.ArrayList(py.OutputChunk) = .empty;
    defer {
        for (chunks.items) |ch| app.gpa.free(ch.text);
        chunks.deinit(app.gpa);
    }
    rt.drainOutput(&chunks) catch {};
    for (chunks.items) |ch| {
        const trimmed = std.mem.trimEnd(u8, ch.text, "\r\n");
        if (trimmed.len == 0) continue;
        s.log.append(if (ch.is_err) .err else .output, trimmed, false) catch {};
    }

    // 2. Check if a parked async operation has finished.
    if (s.parked) |parked| {
        if (checkParked(app, parked)) |reply| {
            s.parked = null;
            rt.deliverReply(reply);
        } else return; // still waiting for async op to finish
    }

    // 3. Service queued script requests within a short time budget so rendering stays smooth.
    const start = Io.Timestamp.now(app.io, .awake);
    while (rt.takeRequest()) |req| {
        var r = req;
        defer r.deinit(app.gpa);
        const outcome = handleScriptRequest(app, r);
        switch (outcome) {
            .reply => |rep| rt.deliverReply(rep),
            .park => |p| {
                s.parked = p;
                return;
            },
        }
        const elapsed_ns = start.durationTo(Io.Timestamp.now(app.io, .awake)).nanoseconds;
        if (elapsed_ns >= 4 * std.time.ns_per_ms) break;
    }
}

const DispatchOutcome = union(enum) {
    reply: py.Reply,
    park: State.Parked,
};

fn checkParked(app: *App, parked: State.Parked) ?py.Reply {
    switch (parked) {
        .goto => |g| {
            const d = &(app.doc orelse return errReply(app, .runtime, "No document is open", .{}));
            d.stream.request(g.index);
            app.pullFrame();
            if (d.display.real.frame != null and d.display.real.index == g.index) {
                return py.Reply.okNone();
            }
            if (app.isSettled()) {
                return errReply(app, .runtime, "Frame {d} could not be read", .{g.index + 1});
            }
            return null;
        },
        .save => {
            if (app.saving != null) return null;
            if (app.messages.last) |m| {
                if (m.kind == .failure or m.kind == .refusal) {
                    return errReply(app, .runtime, "{s}", .{m.text()});
                }
            }
            return py.Reply.okNone();
        },
        .leave => |lv| {
            if (app.leaving != null or app.saving != null) return null;
            if (app.messages.last) |m| {
                if (m.kind == .failure or m.kind == .refusal) {
                    return errReply(app, .runtime, "{s}", .{m.text()});
                }
            }
            const completed = switch (lv.kind) {
                .open, .paste => app.documents_opened != lv.document,
                .close => app.doc == null,
                .reload => app.documents_opened != lv.document or !app.session.anyUnsaved(),
            };
            if (!completed) return errReply(app, .runtime, "Cancelled by user", .{});
            return py.Reply.okNone();
        },
    }
}

fn handleScriptRequest(app: *App, req: py.Request) DispatchOutcome {
    switch (req) {
        .query => |q| return .{ .reply = executeQuery(app, q) },
        .command => |cmd| {
            // Commands that may complete asynchronously when invoked from Python.
            switch (cmd) {
                .goto => |g| {
                    const d = &(app.doc orelse return .{ .reply = errReply(app, .runtime, "No document is open", .{}) });
                    const idx = g.frame.toZero() orelse return .{ .reply = errReply(app, .index, "Frame index must be >= 1", .{}) };
                    if (idx >= d.frameCount()) return .{ .reply = errReply(app, .index, "Frame {d} out of range (1..{d})", .{ idx + 1, d.frameCount() }) };
                    app.setFrame(idx);
                    app.pullFrame();
                    if (d.display.real.frame != null and d.display.real.index == idx) return .{ .reply = py.Reply.okNone() };
                    return .{ .park = .{ .goto = .{ .index = idx } } };
                },
                else => return .{ .reply = executeCommand(app, cmd, .script) },
            }
        },
    }
}

fn errReply(app: *App, kind: py.ExcKind, comptime fmt: []const u8, args: anytype) py.Reply {
    return py.Reply.makeErr(app.gpa, kind, fmt, args) catch py.Reply.okNone();
}

/// Single command execution path shared by UI and Python scripts.
pub fn executeCommand(app: *App, cmd: Command, origin: Origin) py.Reply {
    _ = origin;
    switch (cmd) {
        // ---- Navigation & playback (Ticket 03)
        .goto => |g| {
            const d = app.doc orelse return errReply(app, .runtime, "No document is open", .{});
            const idx = g.frame.toZero() orelse return errReply(app, .index, "Frame index must be >= 1", .{});
            if (idx >= d.frameCount()) return errReply(app, .index, "Frame {d} out of range (1..{d})", .{ idx + 1, d.frameCount() });
            app.setFrame(idx);
            return py.Reply.okNone();
        },
        .play => {
            const d = app.doc orelse return errReply(app, .runtime, "No document is open", .{});
            if (d.frameCount() < 2) return errReply(app, .runtime, "Need at least 2 frames to play", .{});
            if (!app.playing) app.togglePlay();
            return py.Reply.okNone();
        },
        .pause => {
            if (app.playing) app.togglePlay();
            return py.Reply.okNone();
        },
        .fps => |f| {
            if (!std.math.isFinite(f.rate) or f.rate == 0) return errReply(app, .value, "fps must be a non-zero finite number", .{});
            app.fps = @floatCast(std.math.clamp(f.rate, -240.0, 240.0));
            return py.Reply.okNone();
        },
        .loop => |l| {
            app.loop_playback = l.on;
            return py.Reply.okNone();
        },
        .interpolate => |i| {
            app.interpolate = i.on;
            if (!i.on and app.playing) if (app.doc) |d| app.moveTo(d.current);
            return py.Reply.okNone();
        },
        .lock_rotation => |l| {
            if (app.doc == null) return errReply(app, .runtime, "No document is open", .{});
            app.setLockRotation(l.on);
            return py.Reply.okNone();
        },

        // ---- Selection & cuts (Ticket 03)
        .select => |s| {
            const d = app.doc orelse return errReply(app, .runtime, "No document is open", .{});
            const f = d.display.real.frame orelse return errReply(app, .runtime, "No frame is shown", .{});
            // Validate all indices before mutating selection (failure path leaves state unchanged).
            for (s.atoms) |a| {
                const idx = a.toZero() orelse return errReply(app, .index, "Atom index must be >= 1", .{});
                if (idx >= f.len()) return errReply(app, .index, "Atom {d} out of range (1..{d})", .{ idx + 1, f.len() });
            }
            app.selectAtomsExact(s.atoms);
            return py.Reply.okNone();
        },
        .deselect => |s| {
            const d = app.doc orelse return errReply(app, .runtime, "No document is open", .{});
            const f = d.display.real.frame orelse return errReply(app, .runtime, "No frame is shown", .{});
            for (s.atoms) |a| {
                const idx = a.toZero() orelse return errReply(app, .index, "Atom index must be >= 1", .{});
                if (idx >= f.len()) return errReply(app, .index, "Atom {d} out of range (1..{d})", .{ idx + 1, f.len() });
            }
            app.deselectAtoms(s.atoms);
            return py.Reply.okNone();
        },
        .clear_selection => {
            app.deselectCore();
            return py.Reply.okNone();
        },
        .select_molecule => {
            if (app.doc == null) return errReply(app, .runtime, "No document is open", .{});
            app.expandSelectionCore();
            return py.Reply.okNone();
        },
        .select_all => {
            if (app.doc == null) return errReply(app, .runtime, "No document is open", .{});
            app.selectAllGesture();
            return py.Reply.okNone();
        },
        .cut_bond => |b| {
            const d = app.doc orelse return errReply(app, .runtime, "No document is open", .{});
            const f = d.display.real.frame orelse return errReply(app, .runtime, "No frame is shown", .{});
            const i = b.i.toZero() orelse return errReply(app, .index, "Atom index must be >= 1", .{});
            const j = b.j.toZero() orelse return errReply(app, .index, "Atom index must be >= 1", .{});
            if (i >= f.len() or j >= f.len() or i == j) return errReply(app, .index, "Bond atoms ({d}, {d}) out of range (1..{d})", .{ i + 1, j + 1, f.len() });
            app.cutBondCore(i, j);
            return py.Reply.okNone();
        },
        .restore_cuts => {
            app.restoreCutsCore();
            return py.Reply.okNone();
        },

        // ---- History (Ticket 03)
        .undo => {
            app.undoCore();
            return py.Reply.okNone();
        },
        .redo => {
            app.redoCore();
            return py.Reply.okNone();
        },

        // Remaining commands wired in Tickets 04 and 05.
        inline else => |_, tag| return errReply(app, .runtime, "command '{s}' is not yet implemented", .{@tagName(tag)}),
    }
}

fn executeQuery(app: *App, q: py.Query) py.Reply {
    switch (q) {
        .frame => {
            const d = app.doc orelse return errReply(app, .runtime, "No document is open", .{});
            return .{ .ok = .{ .index = @intCast(d.current + 1) } };
        },
        .frame_count => {
            const d = app.doc orelse return .{ .ok = .{ .int = 0 } };
            return .{ .ok = .{ .int = @intCast(d.frameCount()) } };
        },
        .selected => {
            const sel = app.selected();
            const list = app.gpa.alloc(i64, sel.len) catch return errReply(app, .runtime, "out of memory", .{});
            for (sel, list) |a, *dst| dst.* = @intCast(a + 1);
            return .{ .ok = .{ .index_list = list } };
        },
        inline else => |_, tag| return errReply(app, .runtime, "query '{s}' is not yet implemented", .{@tagName(tag)}),
    }
}

// ------------------------------------------------------------ ImGui panel

fn inputCallback(data: [*c]c.ImGuiInputTextCallbackData) callconv(.c) c_int {
    const app: *App = @ptrCast(@alignCast(data.*.UserData));
    const s = &app.console;
    if (data.*.EventFlag == c.ImGuiInputTextFlags_CallbackHistory) {
        const cur: []const u8 = data.*.Buf[0..@intCast(@max(0, data.*.BufTextLen))];
        const replacement: ?[]const u8 = if (data.*.EventKey == c.ImGuiKey_UpArrow)
            s.log.historyPrev(cur) catch null
        else if (data.*.EventKey == c.ImGuiKey_DownArrow)
            s.log.historyNext()
        else
            null;
        if (replacement) |rep| {
            c.ImGuiInputTextCallbackData_DeleteChars(data, 0, data.*.BufTextLen);
            c.ImGuiInputTextCallbackData_InsertChars(data, 0, rep.ptr, rep.ptr + rep.len);
        }
    }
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
        if (c.igSmallButton("Stop")) if (s.runtime) |rt| rt.stop();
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

    // Scrollable log region.
    const footer_h = c.igGetFrameHeightWithSpacing() + fs * 0.4;
    if (c.igBeginChild_Str("##console_log", ui.v2(0, -footer_h), c.ImGuiChildFlags_None, c.ImGuiWindowFlags_HorizontalScrollbar)) {
        const is_dark = app.style.theme == .dark;
        const err_col = if (is_dark) ui.rgba(1.0, 0.48, 0.45, 1) else ui.rgba(0.70, 0.12, 0.12, 1);
        const in_col = if (is_dark) ui.rgba(0.55, 0.82, 1.0, 1) else ui.rgba(0.08, 0.34, 0.65, 1);
        for (s.log.entries.items) |entry| {
            switch (entry.kind) {
                .command => c.igTextUnformatted(entry.text.ptr, entry.text.ptr + entry.text.len),
                .input => {
                    c.igPushStyleColor_U32(c.ImGuiCol_Text, in_col);
                    ui.text(">>> {s}", .{entry.text});
                    c.igPopStyleColor(1);
                },
                .output => c.igTextUnformatted(entry.text.ptr, entry.text.ptr + entry.text.len),
                .err => {
                    c.igPushStyleColor_U32(c.ImGuiCol_Text, err_col);
                    c.igTextUnformatted(entry.text.ptr, entry.text.ptr + entry.text.len);
                    c.igPopStyleColor(1);
                },
            }
        }
        if (s.last_gen != s.log.generation) {
            c.igSetScrollHereY(1.0);
            s.last_gen = s.log.generation;
        }
    }
    c.igEndChild();

    c.igSeparator();

    // Input prompt at bottom.
    if (s.refocus_input) {
        c.igSetKeyboardFocusHere(0);
        s.refocus_input = false;
    }
    c.igSetNextItemWidth(-fs * 3.8);
    const flags = c.ImGuiInputTextFlags_EnterReturnsTrue | c.ImGuiInputTextFlags_CallbackHistory;
    const submitted_enter = c.igInputTextWithHint("##console_in", "cv.select([1, 2])", &s.input_buf, s.input_buf.len, flags, inputCallback, app);
    c.igSameLine(0, fs * 0.3);
    const submitted_btn = c.igButton("Run", ui.v2(-1, 0));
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
        error.Busy => app.console.log.append(.err, "A script is already running; click Stop first.", false) catch {},
        error.OutOfMemory => app.console.log.append(.err, "Out of memory", false) catch {},
    };
}

fn copyScriptToClipboard(app: *App) void {
    var out: Io.Writer.Allocating = .init(app.gpa);
    defer out.deinit();
    app.console.log.writeScript(&out.writer) catch return app.fail("Could not copy script: OutOfMemory", .{});
    const text = out.written();
    if (text.len == 0) return app.inform("No commands to copy", .{});
    const z = app.gpa.dupeSentinel(u8, text, 0) catch return;
    defer app.gpa.free(z);
    if (!c.SDL_SetClipboardText(z.ptr)) return app.fail("Could not copy script: {s}", .{c.SDL_GetError()});
    app.inform("Copied commands as Python script", .{});
}
