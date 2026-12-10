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
const data_mod = @import("data.zig");
const find_mod = @import("find.zig");
const computed_mod = @import("computed.zig");
const recall_mod = @import("recall.zig");
const drag_mod = @import("drag.zig");

pub const Origin = enum { ui, script };

pub const State = struct {
    log: cv.console.Console,
    show: bool = false,
    runtime: ?*py.Runtime = null,
    init_error: ?[]u8 = null,
    explicit_python: ?[]const u8 = null,
    mirror_stdio: bool = false,
    mirror_commands: bool = false,
    use_sdl_wake: bool = false,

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

    /// Parked async operation waiting for streamed frame load, saving, or modal.
    parked: ?Parked = null,
    parked_seq: u64 = 0,

    pub const Parked = union(enum) {
        goto: struct { index: usize },
        diff_ref: struct { index: usize },
        save: void,
        leave: struct { document: u64, kind: LeaveKind },
        find: void,
        computed_scan: struct { var_id: u64 },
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
        s.log_buf.deinit(gpa);
        s.log.deinit();
    }

    pub fn busy(s: *const State) bool {
        if (s.parked != null) return true;
        if (s.runtime) |rt| return rt.isRunning();
        return false;
    }
};

pub fn wakeSdl(_: ?*anyopaque) void {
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
    computed_mod.startPending(app);
    return true;
}

/// Interrupt a running script and drop any parked UI wait.
pub fn stop(app: *App) void {
    const s = &app.console;
    if (s.parked) |p| {
        switch (p) {
            .leave => app.clearLeaving(),
            .save => app.stopSavingCancelled(),
            .find => find_mod.stop(app),
            .computed_scan => |cs| computed_mod.removeById(app, cs.var_id),
            .goto, .diff_ref => {},
        }
        s.parked = null;
    }
    if (s.runtime) |rt| rt.stop();
}

/// Execute a UI-initiated command on the UI thread (never touches the Python GIL)
/// and echo it into the Console log.
pub fn runUi(app: *App, cmd: Command) void {
    runUiOpts(app, cmd, false);
}

pub fn runUiOpts(app: *App, cmd: Command, verbose_step: bool) void {
    var reply = executeCommand(app, cmd, .ui);
    defer reply.deinit(app.gpa);
    switch (reply) {
        .ok => echoUi(app, cmd, verbose_step),
        .err => |e| {
            app.console.log.append(.err, e.message, false) catch {};
            if (app.console.mirror_commands) {
                const f = Io.File.stderr();
                f.writeStreamingAll(app.io, e.message) catch {};
                f.writeStreamingAll(app.io, "\n") catch {};
            }
        },
    }
}

/// Record an already-performed UI action as an echoed command (used where the
/// UI interaction itself mutated state incrementally and commits one command).
pub fn echoUi(app: *App, cmd: Command, verbose_step: bool) void {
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

    // 2. Check if a parked async operation has finished (or was cancelled by Stop).
    if (s.parked) |parked| {
        if (rt.isCancelRequested() or !rt.isRunning()) {
            if (parked == .computed_scan) computed_mod.removeById(app, parked.computed_scan.var_id);
            s.parked = null;
        } else switch (checkParked(app, parked)) {
            .still_waiting => return,
            .transition => |next| {
                s.parked = next;
                return;
            },
            .done => |reply| {
                const seq = s.parked_seq;
                s.parked = null;
                s.parked_seq = 0;
                rt.deliverReply(seq, reply);
            },
        }
    }

    // 3. Service queued script requests within a short time budget so rendering stays smooth.
    const start = Io.Timestamp.now(app.io, .awake);
    while (rt.takeRequest()) |item| {
        var r = item.request;
        defer r.deinit(app.gpa);
        const outcome = handleScriptRequest(app, &r, item.zero_indexed);
        switch (outcome) {
            .reply => |rep| rt.deliverReply(item.seq, rep),
            .park => |p| {
                s.parked = p;
                s.parked_seq = item.seq;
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

const ParkProgress = union(enum) {
    still_waiting,
    transition: State.Parked,
    done: py.Reply,
};

fn settleDocumentFrame(app: *App) DispatchOutcome {
    const d = &(app.doc orelse return .{ .reply = py.Reply.okNone() });
    d.stream.request(d.current);
    app.pullFrame();
    if (d.display.real.frame != null and d.display.real.index == d.current) {
        return .{ .reply = py.Reply.okNone() };
    }
    if (d.stream.state(d.current) == .failed) {
        return .{ .reply = errReply(app, .runtime, "Frame {d} could not be read", .{d.current + 1}) };
    }
    return .{ .park = .{ .goto = .{ .index = d.current } } };
}

fn checkParked(app: *App, parked: State.Parked) ParkProgress {
    switch (parked) {
        .goto => |g| {
            const d = &(app.doc orelse return .{ .done = errReply(app, .runtime, "No document is open", .{}) });
            d.stream.request(g.index);
            app.pullFrame();
            if (d.display.real.frame != null and d.display.real.index == g.index) {
                return .{ .done = py.Reply.okNone() };
            }
            if (d.stream.state(g.index) == .failed) {
                return .{ .done = errReply(app, .runtime, "Frame {d} could not be read", .{g.index + 1}) };
            }
            return .still_waiting;
        },
        .diff_ref => |g| {
            const d = &(app.doc orelse return .{ .done = errReply(app, .runtime, "No document is open", .{}) });
            d.stream.request(g.index);
            app.pullFrame();
            if (d.display.real.frame != null and d.display.real.index == g.index) {
                app.setReferenceCore();
                return .{ .done = py.Reply.okNone() };
            }
            if (d.stream.state(g.index) == .failed) {
                return .{ .done = errReply(app, .runtime, "Frame {d} could not be read", .{g.index + 1}) };
            }
            return .still_waiting;
        },
        .save => {
            if (app.saving != null) return .still_waiting;
            if (app.save_cancelled) {
                app.save_cancelled = false;
                return .{ .done = errReply(app, .runtime, "Save cancelled", .{}) };
            }
            if (app.messages.last) |m| {
                if (m.kind == .failure or m.kind == .refusal) {
                    return .{ .done = errReply(app, .runtime, "{s}", .{m.text()}) };
                }
            }
            return .{ .done = py.Reply.okNone() };
        },
        .leave => |lv| {
            if (app.leaving != null or app.saving != null) return .still_waiting;
            if (app.messages.last) |m| {
                if (m.kind == .failure or m.kind == .refusal) {
                    return .{ .done = errReply(app, .runtime, "{s}", .{m.text()}) };
                }
            }
            const completed = switch (lv.kind) {
                .open, .paste, .reload => app.documents_opened != lv.document,
                .close => app.doc == null,
            };
            if (!completed) return .{ .done = errReply(app, .runtime, "Cancelled by user", .{}) };
            if (lv.kind != .close) {
                switch (settleDocumentFrame(app)) {
                    .reply => |rep| return .{ .done = rep },
                    .park => |next| return .{ .transition = next },
                }
            }
            return .{ .done = py.Reply.okNone() };
        },
        .find => {
            find_mod.update(app);
            if (app.find.isScanning()) return .still_waiting;
            return .{ .done = switch (app.find.status) {
                .done => matchesReply(app),
                .cancelled => errReply(app, .keyboard_interrupt, "Find cancelled", .{}),
                .failed => errReply(
                    app,
                    if (app.find.error_frame == null) .value else .runtime,
                    "{s}",
                    .{app.find.error_msg orelse "Find failed"},
                ),
                .idle, .scanning => errReply(app, .runtime, "Find aborted", .{}),
            } };
        },
        .computed_scan => |cs| {
            const v = app.computed.findById(cs.var_id) orelse
                return .{ .done = errReply(app, .runtime, "Computed variable was removed", .{}) };
            if (!v.collectIfDone(app.io, app.gpa)) return .still_waiting;
            v.mutex.lockUncancelable(app.io);
            const st = v.state;
            const err_frame = v.error_frame;
            v.mutex.unlock(app.io);
            switch (st) {
                .pending, .scanning => return .still_waiting,
                .done => return .{ .done = py.Reply.okNone() },
                .cancelled => {
                    computed_mod.removeById(app, cs.var_id);
                    return .{ .done = errReply(app, .keyboard_interrupt, "Interrupted", .{}) };
                },
                .failed => |msg| {
                    const rep = errReply(app, if (err_frame == null) .value else .runtime, "{s}", .{msg orelse "Scan failed"});
                    computed_mod.removeById(app, cs.var_id);
                    return .{ .done = rep };
                },
            }
        },
    }
}

fn addVariableErrReply(app: *App, e: computed_mod.AddError, name: []const u8) py.Reply {
    return switch (e) {
        error.NoDocument => errReply(app, .runtime, "No document is open", .{}),
        error.PythonUnavailable => errReply(app, .runtime, "Python 3.9+ is not available", .{}),
        error.EmptyExpression => errReply(app, .value, "Expression must not be empty", .{}),
        error.EmptyName => errReply(app, .value, "Variable name must not be empty", .{}),
        error.DuplicateName => errReply(app, .value, "Computed variable '{s}' already exists", .{name}),
        error.OutOfMemory => errReply(app, .runtime, "out of memory", .{}),
    };
}

fn finishOrParkComputedScan(app: *App, v: *computed_mod.ComputedVariable) DispatchOutcome {
    if (!v.collectIfDone(app.io, app.gpa)) return .{ .park = .{ .computed_scan = .{ .var_id = v.id } } };
    v.mutex.lockUncancelable(app.io);
    const st = v.state;
    const err_frame = v.error_frame;
    v.mutex.unlock(app.io);
    switch (st) {
        .pending, .scanning => return .{ .park = .{ .computed_scan = .{ .var_id = v.id } } },
        .done => return .{ .reply = py.Reply.okNone() },
        .cancelled => {
            computed_mod.removeById(app, v.id);
            return .{ .reply = errReply(app, .keyboard_interrupt, "Interrupted", .{}) };
        },
        .failed => |msg| {
            const rep = errReply(app, if (err_frame == null) .value else .runtime, "{s}", .{msg orelse "Scan failed"});
            computed_mod.removeById(app, v.id);
            return .{ .reply = rep };
        },
    }
}

fn matchesReply(app: *App) py.Reply {
    const items = app.find.matches.items();
    const list = app.gpa.alloc(i64, items.len) catch return errReply(app, .runtime, "out of memory", .{});
    for (items, list) |f, *dst| dst.* = @intCast(f + 1);
    return .{ .ok = .{ .index_list = list } };
}

fn findStartErrReply(app: *App, e: find_mod.StartError) py.Reply {
    return switch (e) {
        error.NoDocument => errReply(app, .runtime, "No document is open", .{}),
        error.FrameOutOfRange => errReply(app, .index, "Frame index out of range", .{}),
        error.InvalidRange => errReply(app, .value, "Find start frame must be <= end frame", .{}),
        error.NoPython => errReply(app, .runtime, "{s}", .{app.console.init_error orelse "Python 3.9+ unavailable"}),
        error.OutOfMemory => errReply(app, .runtime, "Find failed: OutOfMemory", .{}),
        error.ConcurrencyUnavailable => errReply(app, .runtime, "Find failed: ConcurrencyUnavailable", .{}),
    };
}

fn findStepErrReply(app: *App, e: find_mod.StepError) py.Reply {
    return switch (e) {
        error.NoDocument => errReply(app, .runtime, "No document is open", .{}),
        error.NoMatches => errReply(app, .runtime, "No matching frames", .{}),
    };
}

fn saveWhatErrReply(app: *App, e: anyerror) py.Reply {
    return switch (e) {
        error.FrameOutOfRange => errReply(app, .index, "Frame index out of range", .{}),
        error.NoDocument => errReply(app, .runtime, "No document is open", .{}),
        error.NoFrame => errReply(app, .runtime, "No frame is shown", .{}),
        error.NoRangeMarked => errReply(app, .value, "No timeline range is marked", .{}),
        error.NoMatches => errReply(app, .value, "No matching frames to save", .{}),
        error.FindInProgress => errReply(app, .runtime, "Find scan is still in progress", .{}),
        else => errReply(app, .runtime, "{t}", .{e}),
    };
}

fn handleScriptRequest(app: *App, req: *py.Request, zero_indexed: bool) DispatchOutcome {
    switch (req.*) {
        .query => |q| return .{ .reply = executeQuery(app, q) },
        .finish => return .{ .reply = py.Reply.okNone() },
        .find_callable => |fc| {
            find_mod.startScan(
                app,
                .{ .callable = .{ .abi = fc.abi, .obj = fc.callable, .label = fc.label } },
                fc.start,
                fc.end,
                fc.zero_indexed,
            ) catch |e| return .{ .reply = findStartErrReply(app, e) };
            return .{ .park = .find };
        },
        .add_variable_callable => |*cb| {
            const v = computed_mod.addCallable(app, cb.callable, cb.abi, cb.name, cb.unit, cb.plot, cb.zero_indexed) catch |e|
                return .{ .reply = addVariableErrReply(app, e, cb.name) };
            cb.transferred = true;
            return finishOrParkComputedScan(app, v);
        },
        .command => |cmd| {
            // Commands that may complete asynchronously when invoked from Python.
            switch (cmd) {
                .find => |f| {
                    find_mod.startScan(app, .{ .expr = f.expr }, f.start, f.end, zero_indexed) catch |e| {
                        return .{ .reply = findStartErrReply(app, e) };
                    };
                    return .{ .park = .find };
                },
                .next_match, .prev_match => {
                    const idx = find_mod.stepMatch(app, cmd == .next_match) catch |e| {
                        return .{ .reply = findStepErrReply(app, e) };
                    };
                    const d = &app.doc.?;
                    app.pullFrame();
                    if (d.display.real.frame != null and d.display.real.index == idx) return .{ .reply = py.Reply.okNone() };
                    return .{ .park = .{ .goto = .{ .index = idx } } };
                },
                .add_variable => |av| {
                    const v = computed_mod.addExpr(app, av.expr, av.name, av.unit, av.plot, zero_indexed) catch |e|
                        return .{ .reply = addVariableErrReply(app, e, av.name orelse av.expr) };
                    return finishOrParkComputedScan(app, v);
                },
                .goto => |g| {
                    const d = &(app.doc orelse return .{ .reply = errReply(app, .runtime, "No document is open", .{}) });
                    const idx = g.frame.toZero() orelse return .{ .reply = errReply(app, .index, "Frame index must be >= 1", .{}) };
                    if (idx >= d.frameCount()) return .{ .reply = errReply(app, .index, "Frame {d} out of range (1..{d})", .{ idx + 1, d.frameCount() }) };
                    app.setFrame(idx);
                    app.pullFrame();
                    if (d.display.real.frame != null and d.display.real.index == idx) return .{ .reply = py.Reply.okNone() };
                    return .{ .park = .{ .goto = .{ .index = idx } } };
                },
                .diff_ref => |dr| {
                    const d = &(app.doc orelse return .{ .reply = errReply(app, .runtime, "No document is open", .{}) });
                    if (dr.frame) |fid| {
                        const idx = fid.toZero() orelse return .{ .reply = errReply(app, .index, "Frame index must be >= 1", .{}) };
                        if (idx >= d.frameCount()) return .{ .reply = errReply(app, .index, "Frame {d} out of range (1..{d})", .{ idx + 1, d.frameCount() }) };
                        app.setFrame(idx);
                        app.pullFrame();
                        if (d.display.real.frame != null and d.display.real.index == idx) {
                            app.setReferenceCore();
                            return .{ .reply = py.Reply.okNone() };
                        }
                        return .{ .park = .{ .diff_ref = .{ .index = idx } } };
                    }
                    if (d.display.real.frame == null) return .{ .reply = errReply(app, .runtime, "No frame is shown", .{}) };
                    app.setReferenceCore();
                    return .{ .reply = py.Reply.okNone() };
                },
                .save => |sv| {
                    const what = resolveSaveWhat(app, sv) catch |e| return .{ .reply = saveWhatErrReply(app, e) };
                    app.messages = .{};
                    app.startSaving(what, sv.path);
                    if (app.saving == null) {
                        if (app.messages.last) |m| return .{ .reply = errReply(app, .runtime, "{s}", .{m.text()}) };
                        return .{ .reply = errReply(app, .runtime, "Could not start saving", .{}) };
                    }
                    return .{ .park = .save };
                },
                .open => |op| {
                    if (!op.discard and (app.session.anyUnsaved() or app.saving != null)) {
                        const doc_id = app.documents_opened;
                        app.messages = .{};
                        app.leaveToOpenWith(op.path, op.offer_data);
                        if (app.leaving != null) return .{ .park = .{ .leave = .{ .document = doc_id, .kind = .open } } };
                        if (app.messages.last) |m| if (m.kind == .failure or m.kind == .refusal) return .{ .reply = errReply(app, .runtime, "{s}", .{m.text()}) };
                        return settleDocumentFrame(app);
                    }
                    const rep = executeCommand(app, cmd, .script);
                    if (rep == .err) return .{ .reply = rep };
                    return settleDocumentFrame(app);
                },
                .reload => |rl| {
                    const d = app.doc orelse return .{ .reply = errReply(app, .runtime, "No document is open", .{}) };
                    if (d.remembered_as == null) return .{ .reply = errReply(app, .runtime, "Current structure has no file on disk to reload", .{}) };
                    if (!rl.discard and (app.session.anyUnsaved() or app.saving != null)) {
                        const doc_id = app.documents_opened;
                        app.messages = .{};
                        app.leave(.reload);
                        if (app.leaving != null) return .{ .park = .{ .leave = .{ .document = doc_id, .kind = .reload } } };
                        if (app.messages.last) |m| if (m.kind == .failure or m.kind == .refusal) return .{ .reply = errReply(app, .runtime, "{s}", .{m.text()}) };
                        return settleDocumentFrame(app);
                    }
                    const rep = executeCommand(app, cmd, .script);
                    if (rep == .err) return .{ .reply = rep };
                    return settleDocumentFrame(app);
                },
                .close => |cl| {
                    if (app.doc == null) return .{ .reply = py.Reply.okNone() };
                    if (!cl.discard and (app.session.anyUnsaved() or app.saving != null)) {
                        const doc_id = app.documents_opened;
                        app.messages = .{};
                        app.leave(.close);
                        if (app.leaving != null) return .{ .park = .{ .leave = .{ .document = doc_id, .kind = .close } } };
                        return .{ .reply = py.Reply.okNone() };
                    }
                    return .{ .reply = executeCommand(app, cmd, .script) };
                },
                .paste => |p| {
                    const has_frame = if (app.doc) |d| d.display.real.frame != null else false;
                    if ((p.as_new or !has_frame) and !p.discard and (app.session.anyUnsaved() or app.saving != null)) {
                        // Validate structure before popping the modal so bad input raises immediately.
                        var probe = cv.source.openBytes(app.gpa, p.text) catch |e|
                            return .{ .reply = errReply(app, .value, "Could not parse pasted structure ({t})", .{e}) };
                        probe.source.deinit(app.io, app.gpa);
                        const doc_id = app.documents_opened;
                        app.messages = .{};
                        app.leaveToPaste(p.text);
                        if (app.leaving != null) return .{ .park = .{ .leave = .{ .document = doc_id, .kind = .paste } } };
                        if (app.messages.last) |m| if (m.kind == .failure or m.kind == .refusal) return .{ .reply = errReply(app, .runtime, "{s}", .{m.text()}) };
                        return settleDocumentFrame(app);
                    }
                    const rep = executeCommand(app, cmd, .script);
                    if (rep == .err) return .{ .reply = rep };
                    if (p.as_new or !has_frame) return settleDocumentFrame(app);
                    return .{ .reply = rep };
                },
                else => return .{ .reply = executeCommand(app, cmd, .script) },
            }
        },
    }
}

fn resolveSaveWhat(app: *const App, sv: @FieldType(Command, "save")) !cv.saving.What {
    const d = app.doc orelse return error.NoDocument;
    const n = d.frameCount();
    return switch (sv.what) {
        .frame => blk: {
            if (sv.frame) |fid| {
                const idx = fid.toZero() orelse return error.FrameOutOfRange;
                if (idx >= n) return error.FrameOutOfRange;
                break :blk .{ .frame = idx };
            }
            if (d.display.real.frame == null) return error.NoFrame;
            break :blk .{ .frame = d.display.real.index };
        },
        .unsaved => .unsaved,
        .all => .all,
        .range => blk: {
            if (sv.range) |r| {
                const a = r[0].toZero() orelse return error.FrameOutOfRange;
                const b = r[1].toZero() orelse return error.FrameOutOfRange;
                if (a >= n or b >= n) return error.FrameOutOfRange;
                break :blk .{ .range = .{ @min(a, b), @max(a, b) } };
            }
            const marked = plot_mod.markedRange(app) orelse return error.NoRangeMarked;
            break :blk .{ .range = marked };
        },
        .matches => blk: {
            if (app.find.isScanning()) return error.FindInProgress;
            const items = app.find.matches.items();
            if (items.len == 0) return error.NoMatches;
            break :blk .{ .matches = items };
        },
    };
}

fn errReply(app: *App, kind: py.ExcKind, comptime fmt: []const u8, args: anytype) py.Reply {
    return py.Reply.makeErr(app.gpa, kind, fmt, args) catch py.Reply.okNone();
}

/// Single command execution path shared by UI and Python scripts.
pub fn executeCommand(app: *App, cmd: Command, origin: Origin) py.Reply {
    switch (cmd) {
        // ---- File (Ticket 04)
        .open => |op| {
            app.messages = .{};
            if (!app.openFileAs(op.path)) {
                if (app.messages.last) |m| return errReply(app, .runtime, "{s}", .{m.text()});
                return errReply(app, .runtime, "Could not open {s}", .{op.path});
            }
            recall_mod.openedWith(app, op.offer_data);
            return py.Reply.okNone();
        },
        .save => |sv| {
            const what = resolveSaveWhat(app, sv) catch |e| return saveWhatErrReply(app, e);
            app.messages = .{};
            app.startSaving(what, sv.path);
            if (app.saving == null) {
                if (app.messages.last) |m| return errReply(app, .runtime, "{s}", .{m.text()});
                return errReply(app, .runtime, "Could not start saving", .{});
            }
            return py.Reply.okNone();
        },
        .reload => {
            const d = app.doc orelse return errReply(app, .runtime, "No document is open", .{});
            if (d.remembered_as == null) return errReply(app, .runtime, "Current structure has no file on disk to reload", .{});
            app.messages = .{};
            recall_mod.reload(app);
            if (app.messages.last) |m| if (m.kind == .failure or m.kind == .refusal) return errReply(app, .runtime, "{s}", .{m.text()});
            return py.Reply.okNone();
        },
        .close => {
            app.closeDocument();
            return py.Reply.okNone();
        },

        // ---- Navigation & playback (Ticket 03 & 05)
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
        .mark_range => |mr| {
            const d = app.doc orelse return errReply(app, .runtime, "No document is open", .{});
            const a = mr.start.toZero() orelse return errReply(app, .index, "Frame index must be >= 1", .{});
            const b = mr.end.toZero() orelse return errReply(app, .index, "Frame index must be >= 1", .{});
            if (a >= d.frameCount() or b >= d.frameCount()) return errReply(app, .index, "Range out of bounds (1..{d})", .{d.frameCount()});
            app.timeline.range = .{ @min(a, b), @max(a, b) };
            app.timeline.range_document = app.documents_opened;
            return py.Reply.okNone();
        },
        .clear_range => {
            app.timeline.range = null;
            return py.Reply.okNone();
        },

        // ---- Selection & cuts (Ticket 03)
        .select => |s| {
            const d = app.doc orelse return errReply(app, .runtime, "No document is open", .{});
            const f = d.display.real.frame orelse return errReply(app, .runtime, "No frame is shown", .{});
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

        // ---- Editing (Ticket 04)
        .edit_mode => |em| {
            app.edit_mode = em.mode;
            return py.Reply.okNone();
        },
        .set_distance => |e| return applyInternalEdit(app, .{ .distance = .{ e.i, e.j, e.value } }, origin),
        .set_angle => |e| return applyInternalEdit(app, .{ .angle = .{ e.i, e.j, e.k, e.value } }, origin),
        .set_dihedral => |e| return applyInternalEdit(app, .{ .dihedral = .{ e.i, e.j, e.k, e.l, e.value } }, origin),
        .move => |m| return applyRigidEdit(app, .{ .move = m }),
        .twist => |tw| return applyRigidEdit(app, .{ .twist = tw }),
        .rotate => |rot| return applyRigidEdit(app, .{ .rotate = rot }),
        .delete => {
            app.messages = .{};
            app.deleteSelectionCore();
            if (app.messages.last) |m| if (m.kind == .failure or m.kind == .refusal) return errReply(app, .runtime, "{s}", .{m.text()});
            return py.Reply.okNone();
        },
        .paste => |p| return applyPaste(app, p),
        .revert_frame => {
            if (app.doc == null) return errReply(app, .runtime, "No document is open", .{});
            app.revertFrameCore();
            return py.Reply.okNone();
        },
        .undo => {
            app.undoCore();
            return py.Reply.okNone();
        },
        .redo => {
            app.redoCore();
            return py.Reply.okNone();
        },

        // ---- Diff (Ticket 05)
        .diff_ref => |dr| {
            const d = &(app.doc orelse return errReply(app, .runtime, "No document is open", .{}));
            if (dr.frame) |fid| {
                const idx = fid.toZero() orelse return errReply(app, .index, "Frame index must be >= 1", .{});
                if (idx >= d.frameCount()) return errReply(app, .index, "Frame {d} out of range (1..{d})", .{ idx + 1, d.frameCount() });
                app.setFrame(idx);
                app.pullFrame();
            }
            if (d.display.real.frame == null) return errReply(app, .runtime, "No frame is shown", .{});
            app.setReferenceCore();
            return py.Reply.okNone();
        },
        .clear_diff => {
            app.clearDiffCore();
            return py.Reply.okNone();
        },
        .ref_bonds => |rb| {
            const df = &(app.diff orelse return errReply(app, .runtime, "No diff reference is set", .{}));
            df.frozen_bonds = rb.on;
            return py.Reply.okNone();
        },
        .overlay => |ov| {
            const df = &(app.diff orelse return errReply(app, .runtime, "No diff reference is set", .{}));
            df.overlay = ov.on;
            return py.Reply.okNone();
        },
        .show_unaligned => {
            if (app.diff == null) return errReply(app, .runtime, "No diff reference is set", .{});
            app.resetPlacement();
            return py.Reply.okNone();
        },

        // ---- Bonds, display & camera (Ticket 05)
        .bond_coloring => |bc| {
            app.style.bond_coloring = switch (bc.mode) {
                .gradient => .gradient,
                .element => .element,
            };
            return py.Reply.okNone();
        },
        .color_steps => |cs| {
            if (!std.math.isFinite(cs.snap) or cs.snap < 0 or cs.snap > 1) return errReply(app, .value, "color_steps snap must be in [0, 1]", .{});
            app.style.snap = @floatCast(cs.snap);
            return py.Reply.okNone();
        },
        .longest_bond => |lb| {
            if (!std.math.isFinite(lb.factor) or lb.factor < 1.0 or lb.factor > 1.8) return errReply(app, .value, "longest_bond factor must be in [1.0, 1.8]", .{});
            app.bond_params.cutoff_factor = @floatCast(lb.factor);
            return py.Reply.okNone();
        },
        .hide_weaker => |hw| {
            if (!std.math.isFinite(hw.min_character) or hw.min_character < 0 or hw.min_character > 3) return errReply(app, .value, "hide_weaker min_character must be in [0, 3]", .{});
            app.style.min_character = @floatCast(hw.min_character);
            return py.Reply.okNone();
        },
        .reset_bonds => {
            app.resetLooks(&.{ "bond_coloring", "snap", "cutoff_factor", "min_character" });
            return py.Reply.okNone();
        },
        .style => |st| {
            switch (st.name) {
                .cel => app.style.shading = .cel,
                .flat => {
                    app.style.shading = .flat;
                    app.style.flat_pop = false;
                },
                .flat_pop => {
                    app.style.shading = .flat;
                    app.style.flat_pop = true;
                },
                .aero => app.style.shading = .aero,
                .glass => {
                    app.style.shading = .glass;
                    app.style.liquid = true;
                },
                .glass_solid => {
                    app.style.shading = .glass;
                    app.style.liquid = false;
                },
            }
            return py.Reply.okNone();
        },
        .theme => |th| {
            app.style.theme = switch (th.name) {
                .light => .light,
                .dark => .dark,
            };
            return py.Reply.okNone();
        },
        .backdrop => |bd| {
            switch (bd.name) {
                .none => app.style.background_pattern = false,
                .space => {
                    app.style.background_pattern = true;
                    app.style.backdrop = .space;
                },
                .cells => {
                    app.style.background_pattern = true;
                    app.style.backdrop = .cells;
                },
            }
            return py.Reply.okNone();
        },
        .outline => |ol| {
            if (!std.math.isFinite(ol.px) or ol.px < 0 or ol.px > 4) return errReply(app, .value, "outline px must be in [0, 4]", .{});
            app.style.outline_px = @floatCast(ol.px);
            return py.Reply.okNone();
        },
        .bg_blur => |bb| {
            if (!std.math.isFinite(bb.amount) or bb.amount < 0 or bb.amount > 2.5) return errReply(app, .value, "bg_blur amount must be in [0, 2.5]", .{});
            app.style.background_blur = @floatCast(bb.amount);
            return py.Reply.okNone();
        },
        .atom_scale => |as| {
            if (!std.math.isFinite(as.scale) or as.scale < 0.2 or as.scale > 3.0) return errReply(app, .value, "atom_scale must be in [0.2, 3.0]", .{});
            app.style.atom_scale = @floatCast(as.scale);
            return py.Reply.okNone();
        },
        .bond_radius => |br| {
            if (!std.math.isFinite(br.radius) or br.radius < 0.03 or br.radius > 0.3) return errReply(app, .value, "bond_radius must be in [0.03, 0.3]", .{});
            app.style.bond_radius = @floatCast(br.radius);
            return py.Reply.okNone();
        },
        .unit_cell => |uc| {
            app.style.show_cell = uc.on;
            return py.Reply.okNone();
        },
        .atom_numbers => |an| {
            app.show_atom_numbers = an.on;
            return py.Reply.okNone();
        },
        .element_labels => |el| {
            app.show_element_labels = el.on;
            return py.Reply.okNone();
        },
        .reset_display => {
            app.resetLooks(&.{
                "theme",              "shading",  "liquid",   "outline_px",      "atom_scale", "bond_radius",
                "background_pattern", "backdrop", "flat_pop", "background_blur",
            });
            return py.Reply.okNone();
        },
        .fit => {
            if (app.doc == null) return errReply(app, .runtime, "No document is open", .{});
            app.requestFitCore();
            return py.Reply.okNone();
        },
        .orbit => |o| {
            if (!std.math.isFinite(o.dx) or !std.math.isFinite(o.dy)) return errReply(app, .value, "orbit requires finite dx, dy", .{});
            app.camera.orbit(@floatCast(o.dx), @floatCast(o.dy));
            return py.Reply.okNone();
        },
        .pan => |p| {
            if (!std.math.isFinite(p.dx) or !std.math.isFinite(p.dy)) return errReply(app, .value, "pan requires finite dx, dy", .{});
            var h: c_int = 900;
            if (@intFromPtr(app.window) > 4096) _ = c.SDL_GetWindowSize(app.window, null, &h);
            app.camera.pan(@floatCast(p.dx), @floatCast(p.dy), @floatFromInt(@max(h, 1)));
            return py.Reply.okNone();
        },
        .zoom => |z| {
            if (!std.math.isFinite(z.steps)) return errReply(app, .value, "zoom requires finite steps", .{});
            app.camera.zoom(@floatCast(z.steps));
            return py.Reply.okNone();
        },

        // ---- Data & timeline (Ticket 05, D37 Ticket 01)
        .attach_data => |ad| {
            if (app.doc == null) return errReply(app, .runtime, "No document is open", .{});
            const resolved = cv.source_path.resolve(app.io, app.gpa, data_mod.docPath(app), ad.path) catch |e| switch (e) {
                error.NoDocumentDirectory => return errReply(app, .value, "Relative data path '{s}' requires a document on disk (use an absolute path)", .{ad.path}),
                error.EmptyPath => return errReply(app, .value, "Data path must not be empty", .{}),
                else => return errReply(app, .runtime, "Could not attach {s}: {t}", .{ ad.path, e }),
            };
            defer app.gpa.free(resolved);
            _ = data_mod.add(app, resolved, null) catch |e| return errReply(app, .runtime, "Could not attach {s}: {t}", .{ ad.path, e });
            app.data.show_panel = true;
            return py.Reply.okNone();
        },
        .detach_data => |dd| {
            app.data.detachByPath(app.io, app.gpa, data_mod.docPath(app), dd.source) catch {
                return errReply(app, .value, "No attached data source at '{s}'", .{dd.source});
            };
            return py.Reply.okNone();
        },
        .add_lane => |al| {
            app.data.addLaneFrom(app.io, app.gpa, data_mod.docPath(app), al.source, al.variable) catch |e| switch (e) {
                error.SourceNotFound => return errReply(app, .value, "No attached data source at '{s}'", .{al.source}),
                error.ColumnNotFound => return errReply(app, .value, "No variable named '{s}' in '{s}'", .{ al.variable, al.source }),
                error.OutOfMemory => return errReply(app, .runtime, "add_lane failed: OutOfMemory", .{}),
            };
            return py.Reply.okNone();
        },
        .remove_lane => |rl| {
            app.data.removeLaneFrom(app.io, app.gpa, data_mod.docPath(app), rl.source, rl.variable) catch |e| switch (e) {
                error.SourceNotFound => return errReply(app, .value, "No attached data source at '{s}'", .{rl.source}),
                error.ColumnNotFound => return errReply(app, .value, "No variable named '{s}' in '{s}'", .{ rl.variable, rl.source }),
                error.LaneNotFound => return errReply(app, .value, "No active lane for '{s}' in '{s}'", .{ rl.variable, rl.source }),
            };
            return py.Reply.okNone();
        },
        .lane_dots => |ld| {
            app.data.setLaneDots(app.io, app.gpa, data_mod.docPath(app), ld.source, ld.variable, ld.on) catch |e| switch (e) {
                error.SourceNotFound => return errReply(app, .value, "No attached data source at '{s}'", .{ld.source}),
                error.ColumnNotFound => return errReply(app, .value, "No variable named '{s}' in '{s}'", .{ ld.variable, ld.source }),
                error.LaneNotFound => return errReply(app, .value, "No active lane for '{s}' in '{s}'", .{ ld.variable, ld.source }),
            };
            return py.Reply.okNone();
        },
        .show_energy => |se| {
            app.data.show_energy = se.on;
            return py.Reply.okNone();
        },
        .set_time_unit => |su| {
            const a = app.data.findSource(app.io, app.gpa, data_mod.docPath(app), su.source) orelse return errReply(app, .value, "No attached data source at '{s}'", .{su.source});
            a.lock();
            defer a.unlock();
            a.unit = switch (su.unit) {
                .fs => .{ .unit = .fs, .origin = .user },
                .ps => .{ .unit = .ps, .origin = .user },
                .ns => .{ .unit = .ns, .origin = .user },
                .us => .{ .unit = .us, .origin = .user },
                .unknown => .{ .unit = null, .origin = .user },
            };
            return py.Reply.okNone();
        },
        .confirm_alignment => |ca| {
            const d = app.doc orelse return errReply(app, .runtime, "No document is open", .{});
            const a = app.data.findSource(app.io, app.gpa, data_mod.docPath(app), ca.source) orelse return errReply(app, .value, "No attached data source at '{s}'", .{ca.source});
            a.lock();
            defer a.unlock();
            a.confirm(d.frameCount());
            return py.Reply.okNone();
        },
        .reset_alignment => |ra| {
            const a = app.data.findSource(app.io, app.gpa, data_mod.docPath(app), ra.source) orelse return errReply(app, .value, "No attached data source at '{s}'", .{ra.source});
            a.lock();
            defer a.unlock();
            a.unset();
            return py.Reply.okNone();
        },
        .set_alignment_rule => |sr| {
            const d = app.doc orelse return errReply(app, .runtime, "No document is open", .{});
            const a = app.data.findSource(app.io, app.gpa, data_mod.docPath(app), sr.source) orelse return errReply(app, .value, "No attached data source at '{s}'", .{sr.source});
            a.lock();
            defer a.unlock();
            if (a.byRule(sr.rule, d.frameCount()) == null) {
                return errReply(app, .value, "Alignment rule '{s}' is not available for '{s}'", .{ @tagName(sr.rule), sr.source });
            }
            a.prefer(sr.rule);
            return py.Reply.okNone();
        },
        .set_alignment => |sa| {
            const a = app.data.findSource(app.io, app.gpa, data_mod.docPath(app), sa.source) orelse return errReply(app, .value, "No attached data source at '{s}'", .{sa.source});
            const manual = cv.alignment.Alignment.byHand(sa.offset, sa.frames_per_sample) orelse {
                return errReply(app, .value, "set_alignment requires finite offset and positive frames_per_sample", .{});
            };
            a.lock();
            defer a.unlock();
            a.alignment = manual;
            return py.Reply.okNone();
        },
        .set_axis => |sa| {
            if (sa.source) |src| {
                app.data.chooseAxisFrom(app.io, app.gpa, data_mod.docPath(app), src, sa.name) catch |e| switch (e) {
                    error.SourceNotFound => return errReply(app, .value, "No attached data source at '{s}'", .{src}),
                    error.ColumnNotFound => return errReply(app, .value, "No variable named '{s}' in '{s}'", .{ sa.name, src }),
                };
                return py.Reply.okNone();
            }
            if (std.mem.eql(u8, sa.name, "frame")) {
                app.data.axis = null;
                return py.Reply.okNone();
            }
            if (std.mem.eql(u8, sa.name, "path")) {
                if (app.doc != null and app.doc.?.reaction_path != null) {
                    app.data.axis = .path;
                    return py.Reply.okNone();
                }
                return errReply(app, .value, "Current document has no reaction path axis", .{});
            }
            if (app.computed.findByName(sa.name)) |v| {
                const n = if (app.doc) |d| d.frameCount() else 0;
                if (computed_mod.axisRefusal(app, v, n)) |r| {
                    if (r != .reading) {
                        var buf: [64]u8 = undefined;
                        return errReply(app, .value, "Computed variable '{s}' can't be the axis: {s}", .{ sa.name, r.write(&buf) });
                    }
                }
                app.data.axis = .{ .computed = v.id };
                return py.Reply.okNone();
            }
            return errReply(app, .value, "Variable axis '{s}' requires source=... (only 'frame', 'path', and computed variables have no source)", .{sa.name});
        },
        .view_window => |vw| {
            if (!std.math.isFinite(vw.start) or !std.math.isFinite(vw.end) or vw.start >= vw.end) {
                return errReply(app, .value, "view_window requires finite start < end", .{});
            }
            const lo = vw.start - 1;
            const hi = vw.end - 1;
            if (app.doc) |d| {
                const clamped = cv.window.Window.between(lo, hi, d.frameCount());
                app.timeline.window = clamped;
                if (app.timeline.document != app.documents_opened) {
                    app.timeline.initial = .{ clamped.lo, clamped.hi };
                }
            } else {
                app.timeline.window = .{ .lo = lo, .hi = hi };
                app.timeline.initial = .{ lo, hi };
            }
            return py.Reply.okNone();
        },
        .fit_scales => {
            if (app.doc == null) return errReply(app, .runtime, "No document is open", .{});
            plot_mod.fitScales(app);
            return py.Reply.okNone();
        },
        .reset_scales => {
            plot_mod.resetScales(app);
            return py.Reply.okNone();
        },
        // ---- Find frames (D37 Ticket 04)
        .find => |f| {
            find_mod.startScan(app, .{ .expr = f.expr }, f.start, f.end, false) catch |e| return findStartErrReply(app, e);
            return py.Reply.okNone();
        },
        .clear_find => {
            find_mod.clear(app);
            return py.Reply.okNone();
        },
        .next_match => {
            _ = find_mod.stepMatch(app, true) catch |e| return findStepErrReply(app, e);
            return py.Reply.okNone();
        },
        .prev_match => {
            _ = find_mod.stepMatch(app, false) catch |e| return findStepErrReply(app, e);
            return py.Reply.okNone();
        },

        // ---- Computed variables (D37 Ticket 03)
        .add_variable => |av| {
            _ = computed_mod.addExpr(app, av.expr, av.name, av.unit, av.plot, false) catch |e|
                return addVariableErrReply(app, e, av.name orelse av.expr);
            return py.Reply.okNone();
        },
        .remove_variable => |rv| {
            computed_mod.removeByName(app, rv.name) catch
                return errReply(app, .value, "No computed variable named '{s}'", .{rv.name});
            return py.Reply.okNone();
        },
        .variable_lane => |vl| {
            const v = app.computed.findByName(vl.name) orelse
                return errReply(app, .value, "No computed variable named '{s}'", .{vl.name});
            v.has_lane = vl.on;
            return py.Reply.okNone();
        },
        .variable_dots => |vd| {
            const v = app.computed.findByName(vd.name) orelse
                return errReply(app, .value, "No computed variable named '{s}'", .{vd.name});
            v.points = vd.on;
            return py.Reply.okNone();
        },
    }
}

const InternalEdit = union(enum) {
    distance: struct { AtomId, AtomId, f64 },
    angle: struct { AtomId, AtomId, AtomId, f64 },
    dihedral: struct { AtomId, AtomId, AtomId, AtomId, f64 },
};

fn isFiniteVec3(v: [3]f64) bool {
    return std.math.isFinite(v[0]) and std.math.isFinite(v[1]) and std.math.isFinite(v[2]);
}

fn applyInternalEdit(app: *App, edit: InternalEdit, origin: Origin) py.Reply {
    const d = app.doc orelse return errReply(app, .runtime, "No document is open", .{});
    const f = d.display.real.frame orelse return errReply(app, .runtime, "No frame is shown", .{});
    const n = f.len();

    // Validate all parameters BEFORE calling beginEdit() so errors never mutate viewer state.
    const Validated = union(enum) {
        distance: struct { u32, u32, f64 },
        angle: struct { u32, u32, u32, f64 },
        dihedral: struct { u32, u32, u32, u32, f64 },
    };
    const valid: Validated = switch (edit) {
        .distance => |args| blk: {
            if (!std.math.isFinite(args[2]) or args[2] <= 0) return errReply(app, .value, "Distance must be positive", .{});
            const a = args[0].toZero() orelse return errReply(app, .index, "Atom index must be >= 1", .{});
            const b = args[1].toZero() orelse return errReply(app, .index, "Atom index must be >= 1", .{});
            if (a >= n or b >= n or a == b) return errReply(app, .index, "Atom indices out of range (1..{d})", .{n});
            break :blk .{ .distance = .{ a, b, args[2] } };
        },
        .angle => |args| blk: {
            if (!std.math.isFinite(args[3])) return errReply(app, .value, "Angle must be finite", .{});
            const a = args[0].toZero() orelse return errReply(app, .index, "Atom index must be >= 1", .{});
            const b = args[1].toZero() orelse return errReply(app, .index, "Atom index must be >= 1", .{});
            const c_idx = args[2].toZero() orelse return errReply(app, .index, "Atom index must be >= 1", .{});
            if (a >= n or b >= n or c_idx >= n or a == b or b == c_idx or a == c_idx) return errReply(app, .index, "Atom indices out of range (1..{d})", .{n});
            break :blk .{ .angle = .{ a, b, c_idx, args[3] } };
        },
        .dihedral => |args| blk: {
            if (!std.math.isFinite(args[4])) return errReply(app, .value, "Dihedral must be finite", .{});
            const a = args[0].toZero() orelse return errReply(app, .index, "Atom index must be >= 1", .{});
            const b = args[1].toZero() orelse return errReply(app, .index, "Atom index must be >= 1", .{});
            const c_idx = args[2].toZero() orelse return errReply(app, .index, "Atom index must be >= 1", .{});
            const d_idx = args[3].toZero() orelse return errReply(app, .index, "Atom index must be >= 1", .{});
            if (a >= n or b >= n or c_idx >= n or d_idx >= n or
                a == b or a == c_idx or a == d_idx or b == c_idx or b == d_idx or c_idx == d_idx)
            {
                return errReply(app, .index, "Dihedral requires 4 distinct atom indices in 1..{d}", .{n});
            }
            break :blk .{ .dihedral = .{ a, b, c_idx, d_idx, args[4] } };
        },
    };

    var tx = app.beginEdit() catch |e| return errReply(app, .runtime, "Edit failed: {t}", .{e});
    defer tx.deinit();
    var graph = app.drawnGraph() catch |e| return errReply(app, .runtime, "Bond graph failed: {t}", .{e});
    defer graph.deinit(app.gpa);
    const p = tx.atoms.positions;

    switch (valid) {
        .distance => |v| cv.geometry.setDistance(app.gpa, p, graph, v[0], v[1], v[2], app.edit_mode) catch |e| return errReply(app, .runtime, "set_distance failed: {t}", .{e}),
        .angle => |v| cv.geometry.setAngle(app.gpa, p, graph, v[0], v[1], v[2], std.math.degreesToRadians(v[3]), app.edit_mode) catch |e| return errReply(app, .runtime, "set_angle failed: {t}", .{e}),
        .dihedral => |v| cv.geometry.setDihedral(app.gpa, p, graph, v[0], v[1], v[2], v[3], std.math.degreesToRadians(v[4]), app.edit_mode) catch |e| return errReply(app, .runtime, "set_dihedral failed: {t}", .{e}),
    }
    const changed = app.commitEdit(&tx) catch |e| return errReply(app, .runtime, "Commit failed: {t}", .{e});
    if (!changed and origin == .ui) {
        app.refuse("Nothing to change", .{});
        return errReply(app, .runtime, "Nothing to change", .{});
    }
    return py.Reply.okNone();
}

const RigidEdit = union(enum) {
    move: @FieldType(Command, "move"),
    twist: @FieldType(Command, "twist"),
    rotate: @FieldType(Command, "rotate"),
};

fn resolveTargetAtoms(app: *App, n: usize, explicit: ?[]const AtomId) ![]u32 {
    if (explicit) |ids| {
        const out = try app.gpa.alloc(u32, ids.len);
        errdefer app.gpa.free(out);
        for (ids, out) |a, *dst| {
            const idx = a.toZero() orelse return error.IndexOutOfRange;
            if (idx >= n) return error.IndexOutOfRange;
            dst.* = idx;
        }
        return out;
    }
    const sel = app.selected();
    if (sel.len > 0) return app.gpa.dupe(u32, sel);
    const out = try app.gpa.alloc(u32, n);
    for (out, 0..) |*dst, i| dst.* = @intCast(i);
    return out;
}

fn applyRigidEdit(app: *App, edit: RigidEdit) py.Reply {
    const d = app.doc orelse return errReply(app, .runtime, "No document is open", .{});
    const f = d.display.real.frame orelse return errReply(app, .runtime, "No frame is shown", .{});
    const n = f.len();
    const explicit_atoms = switch (edit) {
        .move => |m| m.atoms,
        .twist => |tw| tw.atoms,
        .rotate => |r| r.atoms,
    };

    // Validate all inputs BEFORE calling beginEdit() so invalid arguments never mutate state.
    const pos_ro = f.positions;
    var targets: []u32 = undefined;
    var resolved_from_base = false;
    switch (edit) {
        .move => |m| {
            if (!isFiniteVec3(m.delta)) return errReply(app, .value, "delta must have finite coordinates", .{});
            if (m.base) |b| {
                const base_idx = b.toZero() orelse return errReply(app, .index, "base out of range", .{});
                if (base_idx >= n) return errReply(app, .index, "base out of range (1..{d})", .{n});
                if (m.atoms == null) {
                    const sel = app.selected();
                    const handle: u32 = if (sel.len > 0 and sel[0] != base_idx) sel[0] else blk: {
                        for (0..n) |i| if (i != base_idx) break :blk @intCast(i);
                        break :blk base_idx;
                    };
                    var graph = app.drawnGraph() catch |e| return errReply(app, .runtime, "Bond graph failed: {t}", .{e});
                    defer graph.deinit(app.gpa);
                    const choice = drag_mod.chooseGroup(app.gpa, graph, .translate, &.{base_idx}, handle) catch |e|
                        return errReply(app, .runtime, "move failed: {t}", .{e});
                    targets = choice.group;
                    resolved_from_base = true;
                }
            }
        },
        .twist => |tw| {
            if (!std.math.isFinite(tw.degrees)) return errReply(app, .value, "degrees must be finite", .{});
            if (tw.base) |b| {
                const bi = b.toZero() orelse return errReply(app, .index, "base out of range", .{});
                if (bi >= n) return errReply(app, .index, "base out of range (1..{d})", .{n});
            }
            if (tw.grabbed) |g| {
                const gi = g.toZero() orelse return errReply(app, .index, "grabbed out of range", .{});
                if (gi >= n) return errReply(app, .index, "grabbed out of range (1..{d})", .{n});
            }
        },
        .rotate => |rot| {
            if (!std.math.isFinite(rot.degrees)) return errReply(app, .value, "degrees must be finite", .{});
            if (!isFiniteVec3(rot.axis)) return errReply(app, .value, "axis must have finite coordinates", .{});
            if (rot.pivot) |pv| if (!isFiniteVec3(pv)) return errReply(app, .value, "pivot must have finite coordinates", .{});
            const axis: cv.Vec3 = .{ @floatCast(rot.axis[0]), @floatCast(rot.axis[1]), @floatCast(rot.axis[2]) };
            if (cv.math.length(axis) < 1e-6) return errReply(app, .value, "Rotation axis is zero", .{});
        },
    }

    if (!resolved_from_base) {
        targets = resolveTargetAtoms(app, n, explicit_atoms) catch |e| switch (e) {
            error.IndexOutOfRange => return errReply(app, .index, "Atom index out of range (1..{d})", .{n}),
            error.OutOfMemory => return errReply(app, .runtime, "out of memory", .{}),
        };
    }
    defer app.gpa.free(targets);
    if (targets.len == 0) return py.Reply.okNone();

    // Validate twist axis before beginning the edit transaction.
    if (edit == .twist) {
        const tw = edit.twist;
        const base_idx = if (tw.base) |b| b.toZero().? else targets[0];
        const pivot = pos_ro[base_idx];
        const tip = if (tw.grabbed) |g| pos_ro[g.toZero().?] else centroidOf(pos_ro, targets);
        if (cv.math.length(tip - pivot) < 1e-6) return errReply(app, .value, "Twist axis is degenerate", .{});
    }

    var tx = app.beginEdit() catch |e| return errReply(app, .runtime, "Edit failed: {t}", .{e});
    defer tx.deinit();
    const p = tx.atoms.positions;

    switch (edit) {
        .move => |m| {
            const delta: cv.Vec3 = .{ @floatCast(m.delta[0]), @floatCast(m.delta[1]), @floatCast(m.delta[2]) };
            for (targets) |idx| p[idx] += delta;
        },
        .twist => |tw| {
            const base_idx = if (tw.base) |b| b.toZero().? else targets[0];
            const pivot = p[base_idx];
            const tip = if (tw.grabbed) |g| p[g.toZero().?] else centroidOf(p, targets);
            const axis = tip - pivot;
            const q = cv.math.Quat.fromAxisAngle(cv.math.normalize(axis), @floatCast(std.math.degreesToRadians(tw.degrees)));
            for (targets) |idx| p[idx] = pivot + q.rotate(p[idx] - pivot);
        },
        .rotate => |rot| {
            const axis: cv.Vec3 = .{ @floatCast(rot.axis[0]), @floatCast(rot.axis[1]), @floatCast(rot.axis[2]) };
            const pivot: cv.Vec3 = if (rot.pivot) |pv|
                .{ @floatCast(pv[0]), @floatCast(pv[1]), @floatCast(pv[2]) }
            else
                centroidOf(p, targets);
            const q = cv.math.Quat.fromAxisAngle(cv.math.normalize(axis), @floatCast(std.math.degreesToRadians(rot.degrees)));
            for (targets) |idx| p[idx] = pivot + q.rotate(p[idx] - pivot);
        },
    }
    const changed = app.commitEdit(&tx) catch |e| return errReply(app, .runtime, "Commit failed: {t}", .{e});
    if (!changed) return py.Reply.okNone();
    return py.Reply.okNone();
}

fn centroidOf(p: []const cv.Vec3, indices: []const u32) cv.Vec3 {
    var sum: cv.math.Vec3d = @splat(0);
    for (indices) |idx| sum += @floatCast(p[idx]);
    return @floatCast(sum / @as(cv.math.Vec3d, @splat(@floatFromInt(indices.len))));
}

fn applyPaste(app: *App, p: @FieldType(Command, "paste")) py.Reply {
    var opened = cv.source.openBytes(app.gpa, p.text) catch |e| return errReply(app, .value, "Could not parse pasted structure ({t})", .{e});
    const has_frame = if (app.doc) |d| d.display.real.frame != null else false;
    if (!p.as_new and has_frame) {
        defer opened.source.deinit(app.io, app.gpa);
        app.appendFragment(opened.source.memory[0]) catch |e| return errReply(app, .runtime, "Paste failed: {t}", .{e});
        return py.Reply.okNone();
    }
    if (!p.discard and (app.session.anyUnsaved() or app.saving != null)) {
        opened.source.deinit(app.io, app.gpa);
        return errReply(app, .runtime, "Unsaved edits exist; save first or pass discard=True", .{});
    }
    app.install(opened, "script.xyz") catch |e| {
        opened.source.deinit(app.io, app.gpa);
        return errReply(app, .runtime, "Paste failed: {t}", .{e});
    };
    return py.Reply.okNone();
}

// -------------------------------------------------- Ticket 06: fast queries

const QueryFrame = struct {
    frame: cv.Frame,
    owned: bool,
    fn deinit(qf: *QueryFrame, gpa: Allocator) void {
        if (qf.owned) qf.frame.deinit(gpa);
    }
};

fn loadFrameForQuery(app: *App, frame_opt: ?FrameId) union(enum) { ok: QueryFrame, err: py.Reply } {
    const d = app.doc orelse return .{ .err = errReply(app, .runtime, "No document is open", .{}) };
    if (frame_opt) |fid| {
        const idx = fid.toZero() orelse return .{ .err = errReply(app, .index, "Frame index must be >= 1", .{}) };
        if (idx >= d.frameCount()) return .{ .err = errReply(app, .index, "Frame {d} out of range (1..{d})", .{ idx + 1, d.frameCount() }) };
        if (app.session.current(idx)) |edited| return .{ .ok = .{ .frame = edited, .owned = false } };
        if (d.display.real.frame) |shown| if (d.display.real.index == idx) return .{ .ok = .{ .frame = shown, .owned = false } };
        const loaded = d.source.loadFrame(app.io, app.gpa, idx) catch |e|
            return .{ .err = errReply(app, .runtime, "Could not load frame {d}: {t}", .{ idx + 1, e }) };
        return .{ .ok = .{ .frame = loaded, .owned = true } };
    }
    const shown = d.display.real.frame orelse return .{ .err = errReply(app, .runtime, "No frame is shown", .{}) };
    return .{ .ok = .{ .frame = shown, .owned = false } };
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
        .sources => {
            const items = app.data.sources.items;
            const list = app.gpa.alloc([]u8, items.len) catch return errReply(app, .runtime, "out of memory", .{});
            for (items, list, 0..) |a, *dst, filled| {
                dst.* = app.gpa.dupe(u8, a.path) catch {
                    for (list[0..filled]) |s| app.gpa.free(s);
                    app.gpa.free(list);
                    return errReply(app, .runtime, "out of memory", .{});
                };
            }
            return .{ .ok = .{ .str_list = list } };
        },
        .matches => return matchesReply(app),
        .variables => {
            const items = app.computed.vars.items;
            const list = app.gpa.alloc([]u8, items.len) catch return errReply(app, .runtime, "out of memory", .{});
            for (items, list, 0..) |v, *dst, filled| {
                dst.* = app.gpa.dupe(u8, v.name) catch {
                    for (list[0..filled]) |s| app.gpa.free(s);
                    app.gpa.free(list);
                    return errReply(app, .runtime, "out of memory", .{});
                };
            }
            return .{ .ok = .{ .str_list = list } };
        },
        .variable_values => |vv| {
            const v = app.computed.findByName(vv.name) orelse
                return errReply(app, .value, "No computed variable named '{s}'", .{vv.name});
            const vals = computed_mod.copyValues(app, app.gpa, v) catch
                return errReply(app, .runtime, "out of memory", .{});
            return .{ .ok = .{ .opt_float_list = vals } };
        },
        .positions => |p| {
            var qf = switch (loadFrameForQuery(app, p.frame)) {
                .ok => |f| f,
                .err => |e| return e,
            };
            defer qf.deinit(app.gpa);
            const list = app.gpa.alloc([3]f64, qf.frame.len()) catch return errReply(app, .runtime, "out of memory", .{});
            for (qf.frame.positions, list) |pos, *dst| dst.* = .{ @floatCast(pos[0]), @floatCast(pos[1]), @floatCast(pos[2]) };
            return .{ .ok = .{ .vec3_list = list } };
        },
        .numbers => |p| {
            var qf = switch (loadFrameForQuery(app, p.frame)) {
                .ok => |f| f,
                .err => |e| return e,
            };
            defer qf.deinit(app.gpa);
            const list = app.gpa.alloc(i64, qf.frame.len()) catch return errReply(app, .runtime, "out of memory", .{});
            for (qf.frame.numbers, list) |z, *dst| dst.* = z;
            return .{ .ok = .{ .int_list = list } };
        },
        .elements => |p| {
            var qf = switch (loadFrameForQuery(app, p.frame)) {
                .ok => |f| f,
                .err => |e| return e,
            };
            defer qf.deinit(app.gpa);
            const list = app.gpa.alloc([]u8, qf.frame.len()) catch return errReply(app, .runtime, "out of memory", .{});
            for (qf.frame.numbers, list, 0..) |z, *dst, filled| {
                dst.* = app.gpa.dupe(u8, cv.elements.symbol(z)) catch {
                    for (list[0..filled]) |s| app.gpa.free(s);
                    app.gpa.free(list);
                    return errReply(app, .runtime, "out of memory", .{});
                };
            }
            return .{ .ok = .{ .str_list = list } };
        },
        .energy => |p| {
            const d = app.doc orelse return errReply(app, .runtime, "No document is open", .{});
            if (p.frame) |fid| {
                const idx = fid.toZero() orelse return errReply(app, .index, "Frame index must be >= 1", .{});
                if (idx >= d.frameCount()) return errReply(app, .index, "Frame {d} out of range (1..{d})", .{ idx + 1, d.frameCount() });
                if (app.session.current(idx)) |edited| {
                    return if (edited.energy) |e| .{ .ok = .{ .float = e } } else py.Reply.okNone();
                }
                const e_opt = d.source.loadEnergy(app.io, app.gpa, idx) catch |e|
                    return errReply(app, .runtime, "Could not load energy for frame {d}: {t}", .{ idx + 1, e });
                return if (e_opt) |e| .{ .ok = .{ .float = e } } else py.Reply.okNone();
            }
            const shown = d.display.real.frame orelse return errReply(app, .runtime, "No frame is shown", .{});
            return if (shown.energy) |e| .{ .ok = .{ .float = e } } else py.Reply.okNone();
        },
        .cell => |p| {
            var qf = switch (loadFrameForQuery(app, p.frame)) {
                .ok => |f| f,
                .err => |e| return e,
            };
            defer qf.deinit(app.gpa);
            const cell = qf.frame.cell orelse return py.Reply.okNone();
            var out: [3][3]f64 = undefined;
            for (0..3) |r| {
                out[r] = .{ @floatCast(cell[r][0]), @floatCast(cell[r][1]), @floatCast(cell[r][2]) };
            }
            return .{ .ok = .{ .cell = out } };
        },
        .pbc => |p| {
            var qf = switch (loadFrameForQuery(app, p.frame)) {
                .ok => |f| f,
                .err => |e| return e,
            };
            defer qf.deinit(app.gpa);
            return .{ .ok = .{ .pbc = qf.frame.effectivePbc() } };
        },
        .distance => |args| {
            var qf = switch (loadFrameForQuery(app, args.frame)) {
                .ok => |f| f,
                .err => |e| return e,
            };
            defer qf.deinit(app.gpa);
            const a = args.i.toZero() orelse return errReply(app, .index, "Atom index must be >= 1", .{});
            const b = args.j.toZero() orelse return errReply(app, .index, "Atom index must be >= 1", .{});
            if (a >= qf.frame.len() or b >= qf.frame.len()) return errReply(app, .index, "Atom index out of range (1..{d})", .{qf.frame.len()});
            return .{ .ok = .{ .float = cv.geometry.distance(qf.frame.positions, a, b) } };
        },
        .angle => |args| {
            var qf = switch (loadFrameForQuery(app, args.frame)) {
                .ok => |f| f,
                .err => |e| return e,
            };
            defer qf.deinit(app.gpa);
            const a = args.i.toZero() orelse return errReply(app, .index, "Atom index must be >= 1", .{});
            const b = args.j.toZero() orelse return errReply(app, .index, "Atom index must be >= 1", .{});
            const c_idx = args.k.toZero() orelse return errReply(app, .index, "Atom index must be >= 1", .{});
            if (a >= qf.frame.len() or b >= qf.frame.len() or c_idx >= qf.frame.len()) return errReply(app, .index, "Atom index out of range (1..{d})", .{qf.frame.len()});
            return .{ .ok = .{ .float = std.math.radiansToDegrees(cv.geometry.angle(qf.frame.positions, a, b, c_idx)) } };
        },
        .dihedral => |args| {
            var qf = switch (loadFrameForQuery(app, args.frame)) {
                .ok => |f| f,
                .err => |e| return e,
            };
            defer qf.deinit(app.gpa);
            const a = args.i.toZero() orelse return errReply(app, .index, "Atom index must be >= 1", .{});
            const b = args.j.toZero() orelse return errReply(app, .index, "Atom index must be >= 1", .{});
            const c_idx = args.k.toZero() orelse return errReply(app, .index, "Atom index must be >= 1", .{});
            const d_idx = args.l.toZero() orelse return errReply(app, .index, "Atom index must be >= 1", .{});
            if (a >= qf.frame.len() or b >= qf.frame.len() or c_idx >= qf.frame.len() or d_idx >= qf.frame.len()) return errReply(app, .index, "Atom index out of range (1..{d})", .{qf.frame.len()});
            return .{ .ok = .{ .float = std.math.radiansToDegrees(cv.geometry.dihedral(qf.frame.positions, a, b, c_idx, d_idx)) } };
        },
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
        if (c.igSmallButton("Stop")) stop(app);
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
        if (c.igMenuItem_Bool("Copy all log", null, false, has_entries)) copyLogToClipboard(app);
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
        error.Busy => app.console.log.append(.err, "A script is already running; click Stop first.", false) catch {},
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
    app.console.log.writeScript(&out.writer) catch return app.fail("Could not copy script: OutOfMemory", .{});
    const text = out.written();
    if (text.len == 0) return app.inform("No commands to copy", .{});
    App.setClipboardText(text) catch |e| return app.fail("Could not copy script: {t}", .{e});
    app.inform("Copied commands as Python script", .{});
}
