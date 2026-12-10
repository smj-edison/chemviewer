//! Single command & query execution seam shared by UI panels, hotkeys, and
//! the embedded Python worker (D36, D37).
//!
//! Architecture:
//! - UI actions call `dispatch.ui(app, cmd)` (executes + echoes on success) or
//!   `dispatch.echo(app, cmd, verbose)` strictly for post-gesture commits
//!   (drags, scrubs, slider deactivation) and mutations performed under an
//!   `Attached` source lock.
//! - Python `cv.*` requests arrive over `py.Runtime.requests`, run through the
//!   exact same `exec` switch, and return `py.StepReply`: `.done(reply)` for
//!   synchronous commands, or `.await(.{ .signal, .finish })` for async
//!   operations (`FrameStream`, `Saving`, `Leaving`, `Find`, `Computed`).
//!   When the one-shot `cv.Signal` fires, the worker sends `.finish(op)` back
//!   to `finish(app, op)` on the UI thread — eliminating polled `Parked` state.
const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const c = @import("c");
const cv = @import("chemviewer");
const Command = cv.commands.Command;
const AtomId = cv.commands.AtomId;
const FrameId = cv.commands.FrameId;
const py = @import("../python/runtime.zig");
const App = @import("App.zig");
const console_mod = @import("console.zig");
const plot_mod = @import("plot.zig");
const data_mod = @import("data.zig");
const find_mod = @import("find.zig");
const computed_mod = @import("computed.zig");
const recall_mod = @import("recall.zig");
const drag_mod = @import("drag.zig");

pub const Origin = enum { ui, script };

/// Execute a command from the UI, posting any error to the status bar and
/// echoing the Python equivalent to the Console log on success.
pub fn ui(app: *App, cmd: Command) void {
    runUiOpts(app, cmd, false);
}

/// Same as `ui`, marked verbose (shown in Console only when Verbose is on).
pub fn uiVerbose(app: *App, cmd: Command) void {
    runUiOpts(app, cmd, true);
}

fn runUiOpts(app: *App, cmd: Command, verbose: bool) void {
    var rep = exec(app, cmd, .ui);
    defer rep.deinit(app.gpa);
    switch (rep) {
        .ok => echo(app, cmd, verbose),
        .err => |e| console_mod.appendError(app, e.message),
    }
}

/// Echo a command that was already applied by an interactive UI gesture (e.g.
/// drag/scrub commit, slider deactivation, or locked `Attached` source edit).
pub fn echo(app: *App, cmd: Command, verbose: bool) void {
    console_mod.echoCommand(app, cmd, verbose);
}

/// Ctrl+A UI helper: expands selection via `app.expandSelection()` and echoes
/// either `cv.select_all()` or `cv.select_molecule()`.
pub fn expandSelection(app: *App) void {
    const d = app.doc orelse return;
    const f = d.display.real.frame orelse return;
    const before = app.picks.selection.items.len;
    app.expandSelection();
    if (before == 0 or app.picks.selection.items.len == f.len()) {
        echo(app, .{ .select_all = .{} }, false);
    } else {
        echo(app, .{ .select_molecule = .{} }, false);
    }
}

/// Stop any running Python script and abort the specific async operation it
/// was awaiting (if any).
pub fn stop(app: *App) void {
    const s = &app.console;
    if (s.active_await) |op| {
        s.active_await = null;
        switch (op) {
            .save => app.stopSavingCancelled(),
            .leaving => app.clearLeaving(),
            .find => find_mod.stop(app),
            .computed => |var_id| computed_mod.removeById(app, var_id),
            .goto, .diff_ref => {},
        }
    }
    if (s.runtime) |rt| rt.stop();
}

/// Service console output and queued Python worker requests for one UI frame.
/// Called once per frame from `App.update()`.
pub fn pump(app: *App) void {
    const rt = app.console.runtime orelse return;
    drainRuntimeOutput(app, rt);

    const start = Io.Timestamp.now(app.io, .awake);
    while (rt.takeRequest()) |item| {
        serviceBridgeRequest(app, rt, item);
        const elapsed_ns = start.durationTo(Io.Timestamp.now(app.io, .awake)).nanoseconds;
        if (elapsed_ns >= 4 * std.time.ns_per_ms) break;
    }
}

/// Event-driven headless driver for `TestApp` and batch scripts: blocks on
/// `Runtime.waitEvents` (no sleep-polling) until the active Python job finishes,
/// servicing all `cv.*` requests, async `.finish` completions, and output chunks.
pub fn driveUntilIdle(app: *App) void {
    const rt = app.console.runtime orelse return;
    var evs: [3]py.WaitEvent = undefined;
    while (true) {
        const n = rt.waitEvents(&evs, true);
        if (n == 0) break;
        for (evs[0..n]) |ev| switch (ev) {
            .request => |item| serviceBridgeRequest(app, rt, item),
            .output => |ch| appendOutputChunk(app, ch),
        };
    }
    drainRuntimeOutput(app, rt);
    computed_mod.update(app);
    find_mod.update(app);
    app.pollSaving();
}

fn drainRuntimeOutput(app: *App, rt: *py.Runtime) void {
    var chunks: std.ArrayList(py.OutputChunk) = .empty;
    defer {
        for (chunks.items) |ch| app.gpa.free(ch.text);
        chunks.deinit(app.gpa);
    }
    rt.drainOutput(&chunks) catch {};
    for (chunks.items) |ch| {
        const trimmed = std.mem.trimEnd(u8, ch.text, "\r\n");
        if (trimmed.len == 0) continue;
        app.console.log.append(if (ch.is_err) .err else .output, trimmed, false) catch {};
    }
}

fn appendOutputChunk(app: *App, ch: py.OutputChunk) void {
    defer app.gpa.free(ch.text);
    const trimmed = std.mem.trimEnd(u8, ch.text, "\r\n");
    if (trimmed.len == 0) return;
    app.console.log.append(if (ch.is_err) .err else .output, trimmed, false) catch {};
}

fn serviceBridgeRequest(app: *App, rt: *py.Runtime, item: py.BridgeRequest) void {
    var r = item.request;
    defer r.deinit(app.gpa);
    if (r == .finish) app.console.active_await = null;
    const step = handleScriptRequest(app, &r, item.zero_indexed);
    if (step == .await) app.console.active_await = step.await.finish;
    rt.deliverStepReply(item.seq, step);
}

// ------------------------------------------------ async signal helpers

fn makeSignal(app: *App) ?*cv.Signal {
    return cv.Signal.create(app.gpa) catch null;
}

fn wakeFnFor(app: *const App) ?*const fn (?*anyopaque) void {
    return if (app.console.use_sdl_wake) console_mod.wakeSdl else null;
}

fn awaitFrame(app: *App, idx: usize, comptime op_tag: enum { goto, diff_ref }) py.StepReply {
    const d = &(app.doc orelse return .{ .done = errReply(app, .runtime, "No document is open", .{}) });
    d.stream.request(idx);
    app.pullFrame();
    if (d.display.real.frame != null and d.display.real.index == idx) {
        if (op_tag == .diff_ref) app.setReference();
        return .{ .done = py.Reply.okNone() };
    }
    if (d.stream.state(idx) == .failed) {
        return .{ .done = errReply(app, .runtime, "Frame {d} could not be read", .{idx + 1}) };
    }
    const sig = makeSignal(app) orelse return .{ .done = errReply(app, .runtime, "out of memory", .{}) };
    d.stream.watch(idx, sig, wakeFnFor(app), null);
    const finish_op: py.FinishOp = switch (op_tag) {
        .goto => .{ .goto = idx },
        .diff_ref => .{ .diff_ref = idx },
    };
    return .{ .await = .{ .signal = sig, .finish = finish_op } };
}

fn settleDocumentFrame(app: *App) py.StepReply {
    const d = &(app.doc orelse return .{ .done = py.Reply.okNone() });
    return awaitFrame(app, d.current, .goto);
}

fn finishOrAwaitComputedScan(app: *App, v: *computed_mod.ComputedVariable) py.StepReply {
    if (!v.collectIfDone(app.io, app.gpa)) {
        const sig = makeSignal(app) orelse return .{ .done = errReply(app, .runtime, "out of memory", .{}) };
        v.watchScan(app.io, app.gpa, sig);
        return .{ .await = .{ .signal = sig, .finish = .{ .computed = v.id } } };
    }
    v.mutex.lockUncancelable(app.io);
    const st = v.state;
    const err_frame = v.error_frame;
    v.mutex.unlock(app.io);
    switch (st) {
        .pending, .scanning => {
            const sig = makeSignal(app) orelse return .{ .done = errReply(app, .runtime, "out of memory", .{}) };
            v.watchScan(app.io, app.gpa, sig);
            return .{ .await = .{ .signal = sig, .finish = .{ .computed = v.id } } };
        },
        .done => return .{ .done = py.Reply.okNone() },
        .cancelled => {
            computed_mod.removeById(app, v.id);
            return .{ .done = errReply(app, .keyboard_interrupt, "Interrupted", .{}) };
        },
        .failed => |msg| {
            const rep = errReply(app, if (err_frame == null) .value else .runtime, "{s}", .{msg orelse "Scan failed"});
            computed_mod.removeById(app, v.id);
            return .{ .done = rep };
        },
    }
}

fn awaitLeaving(app: *App, doc_id: u64, kind: py.LeaveKind) py.StepReply {
    if (app.leaving != null or app.saving != null) {
        const sig = makeSignal(app) orelse return .{ .done = errReply(app, .runtime, "out of memory", .{}) };
        app.watchLeaving(sig);
        return .{ .await = .{ .signal = sig, .finish = .{ .leaving = .{ .document = doc_id, .kind = kind } } } };
    }
    return finishLeaving(app, doc_id, kind);
}

fn finishLeaving(app: *App, doc_id: u64, kind: py.LeaveKind) py.StepReply {
    if (app.leaving != null or app.saving != null) {
        return awaitLeaving(app, doc_id, kind);
    }
    switch (app.leave_outcome) {
        .failed => |e| return .{ .done = errReply(app, .runtime, "Operation failed: {t}", .{e}) },
        .cancelled => return .{ .done = errReply(app, .runtime, "Cancelled by user", .{}) },
        .completed, .none => {},
    }
    const completed = switch (kind) {
        .open, .paste, .reload => app.documents_opened != doc_id,
        .close => app.doc == null,
    };
    if (!completed) return .{ .done = errReply(app, .runtime, "Cancelled by user", .{}) };
    if (kind != .close) return settleDocumentFrame(app);
    return .{ .done = py.Reply.okNone() };
}

fn finish(app: *App, op: py.FinishOp) py.StepReply {
    switch (op) {
        .goto => |idx| return awaitFrame(app, idx, .goto),
        .diff_ref => |idx| return awaitFrame(app, idx, .diff_ref),
        .save => {
            app.pollSaving();
            if (app.saving != null) {
                app.waitSaving();
            }
            if (app.save_cancelled) {
                app.save_cancelled = false;
                return .{ .done = errReply(app, .runtime, "Save cancelled", .{}) };
            }
            if (app.last_save_error) |e| {
                app.last_save_error = null;
                return .{ .done = errReply(app, .runtime, "Could not save: {t}", .{e}) };
            }
            return .{ .done = py.Reply.okNone() };
        },
        .leaving => |lv| return finishLeaving(app, lv.document, lv.kind),
        .find => {
            find_mod.update(app);
            if (app.find.isScanning()) {
                return .{ .done = errReply(app, .runtime, "Find scan was superseded", .{}) };
            }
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
        .computed => |var_id| {
            const v = app.computed.findById(var_id) orelse
                return .{ .done = errReply(app, .runtime, "Computed variable was removed", .{}) };
            return finishOrAwaitComputedScan(app, v);
        },
    }
}

// ------------------------------------------------ script request dispatch

fn handleScriptRequest(app: *App, req: *py.Request, zero_indexed: bool) py.StepReply {
    switch (req.*) {
        .query => |q| return .{ .done = executeQuery(app, q) },
        .finish => |op| return finish(app, op),
        .find_callable => |fc| {
            const sig = makeSignal(app) orelse return .{ .done = errReply(app, .runtime, "out of memory", .{}) };
            find_mod.startScanWithSignal(
                app,
                .{ .callable = .{ .abi = fc.abi, .obj = fc.callable, .label = fc.label } },
                fc.start,
                fc.end,
                fc.zero_indexed,
                sig,
            ) catch |e| {
                sig.release(app.gpa);
                return .{ .done = findStartErrReply(app, e) };
            };
            return .{ .await = .{ .signal = sig, .finish = .find } };
        },
        .add_variable_callable => |*cb| {
            const v = computed_mod.addCallable(app, cb.callable, cb.abi, cb.name, cb.unit, cb.plot, cb.zero_indexed) catch |e|
                return .{ .done = addVariableErrReply(app, e, cb.name) };
            cb.transferred = true;
            return finishOrAwaitComputedScan(app, v);
        },
        .command => |cmd| {
            switch (cmd) {
                .find => |f| {
                    const sig = makeSignal(app) orelse return .{ .done = errReply(app, .runtime, "out of memory", .{}) };
                    find_mod.startScanWithSignal(app, .{ .expr = f.expr }, f.start, f.end, zero_indexed, sig) catch |e| {
                        sig.release(app.gpa);
                        return .{ .done = findStartErrReply(app, e) };
                    };
                    return .{ .await = .{ .signal = sig, .finish = .find } };
                },
                .next_match, .prev_match => {
                    const idx = find_mod.stepMatch(app, cmd == .next_match) catch |e|
                        return .{ .done = findStepErrReply(app, e) };
                    return awaitFrame(app, idx, .goto);
                },
                .add_variable => |av| {
                    const v = computed_mod.addExpr(app, av.expr, av.name, av.unit, av.plot, zero_indexed) catch |e|
                        return .{ .done = addVariableErrReply(app, e, av.name orelse av.expr) };
                    return finishOrAwaitComputedScan(app, v);
                },
                .goto => |g| {
                    const d = &(app.doc orelse return .{ .done = errReply(app, .runtime, "No document is open", .{}) });
                    const idx = g.frame.toZero() orelse return .{ .done = errReply(app, .index, "Frame index must be >= 1", .{}) };
                    if (idx >= d.frameCount()) return .{ .done = errReply(app, .index, "Frame {d} out of range (1..{d})", .{ idx + 1, d.frameCount() }) };
                    app.setFrame(idx);
                    return awaitFrame(app, idx, .goto);
                },
                .diff_ref => |dr| {
                    const d = &(app.doc orelse return .{ .done = errReply(app, .runtime, "No document is open", .{}) });
                    if (dr.frame) |fid| {
                        const idx = fid.toZero() orelse return .{ .done = errReply(app, .index, "Frame index must be >= 1", .{}) };
                        if (idx >= d.frameCount()) return .{ .done = errReply(app, .index, "Frame {d} out of range (1..{d})", .{ idx + 1, d.frameCount() }) };
                        app.setFrame(idx);
                        return awaitFrame(app, idx, .diff_ref);
                    }
                    if (d.display.real.frame == null) return .{ .done = errReply(app, .runtime, "No frame is shown", .{}) };
                    app.setReference();
                    return .{ .done = py.Reply.okNone() };
                },
                .save => |sv| {
                    const what = resolveSaveWhat(app, sv) catch |e| return .{ .done = saveWhatErrReply(app, e) };
                    const sig = makeSignal(app) orelse return .{ .done = errReply(app, .runtime, "out of memory", .{}) };
                    app.startSavingResult(what, sv.path, cv.saving.formatForPath(sv.path, .xyz), sig) catch |e| {
                        sig.release(app.gpa);
                        return .{ .done = saveStartErrReply(app, sv.path, e) };
                    };
                    return .{ .await = .{ .signal = sig, .finish = .save } };
                },
                .open => |op| {
                    if (!op.discard and (app.session.anyUnsaved() or app.saving != null)) {
                        const doc_id = app.documents_opened;
                        app.leave_outcome = .none;
                        app.leaveToOpenWith(op.path, op.offer_data);
                        return awaitLeaving(app, doc_id, .open);
                    }
                    const rep = exec(app, cmd, .script);
                    if (rep == .err) return .{ .done = rep };
                    return settleDocumentFrame(app);
                },
                .reload => |rl| {
                    const d = app.doc orelse return .{ .done = errReply(app, .runtime, "No document is open", .{}) };
                    if (d.remembered_as == null) return .{ .done = errReply(app, .runtime, "Current structure has no file on disk to reload", .{}) };
                    if (!rl.discard and (app.session.anyUnsaved() or app.saving != null)) {
                        const doc_id = app.documents_opened;
                        app.leave_outcome = .none;
                        app.leave(.reload);
                        return awaitLeaving(app, doc_id, .reload);
                    }
                    const rep = exec(app, cmd, .script);
                    if (rep == .err) return .{ .done = rep };
                    return settleDocumentFrame(app);
                },
                .close => |cl| {
                    if (app.doc == null) return .{ .done = py.Reply.okNone() };
                    if (!cl.discard and (app.session.anyUnsaved() or app.saving != null)) {
                        const doc_id = app.documents_opened;
                        app.leave_outcome = .none;
                        app.leave(.close);
                        return awaitLeaving(app, doc_id, .close);
                    }
                    return .{ .done = exec(app, cmd, .script) };
                },
                .paste => |p| {
                    const has_frame = if (app.doc) |d| d.display.real.frame != null else false;
                    if ((p.as_new or !has_frame) and !p.discard and (app.session.anyUnsaved() or app.saving != null)) {
                        // Validate structure before popping the modal so bad input raises immediately.
                        var probe = cv.source.openBytes(app.gpa, p.text) catch |e|
                            return .{ .done = errReply(app, .value, "Could not parse pasted structure ({t})", .{e}) };
                        probe.source.deinit(app.io, app.gpa);
                        const doc_id = app.documents_opened;
                        app.leave_outcome = .none;
                        app.leaveToPaste(p.text);
                        return awaitLeaving(app, doc_id, .paste);
                    }
                    const rep = exec(app, cmd, .script);
                    if (rep == .err) return .{ .done = rep };
                    if (p.as_new or !has_frame) return settleDocumentFrame(app);
                    return .{ .done = rep };
                },
                else => return .{ .done = exec(app, cmd, .script) },
            }
        },
    }
}

// ------------------------------------------------ error formatting helpers

fn errReply(app: *App, kind: py.ExcKind, comptime fmt: []const u8, args: anytype) py.Reply {
    return py.Reply.makeErr(app.gpa, kind, fmt, args) catch py.Reply.okNone();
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

fn saveStartErrReply(app: *App, path: []const u8, e: anyerror) py.Reply {
    return switch (e) {
        error.NoDocument => errReply(app, .runtime, "No document is open", .{}),
        error.AlreadySaving => errReply(app, .runtime, "Already saving; Esc stops it", .{}),
        error.NothingToSave => errReply(app, .runtime, "Nothing to save", .{}),
        error.FrameOutOfRange => errReply(app, .index, "Frame index out of range", .{}),
        else => errReply(app, .runtime, "Could not save {s}: {t}", .{ std.fs.path.basename(path), e }),
    };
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

// ------------------------------------------------ single command switch

/// Single command execution path shared by UI and Python scripts.
pub fn exec(app: *App, cmd: Command, origin: Origin) py.Reply {
    switch (cmd) {
        // ---- File
        .open => |op| {
            app.openFileResult(op.path) catch |e|
                return errReply(app, .runtime, "Could not open {s}: {t}", .{ std.fs.path.basename(op.path), e });
            recall_mod.openedWith(app, op.offer_data);
            return py.Reply.okNone();
        },
        .save => |sv| {
            const what = resolveSaveWhat(app, sv) catch |e| return saveWhatErrReply(app, e);
            app.startSavingResult(what, sv.path, cv.saving.formatForPath(sv.path, .xyz), null) catch |e|
                return saveStartErrReply(app, sv.path, e);
            return py.Reply.okNone();
        },
        .reload => {
            recall_mod.reloadResult(app) catch |e| return switch (e) {
                error.NoDocument => errReply(app, .runtime, "No document is open", .{}),
                error.NoFileOnDisk => errReply(app, .runtime, "Current structure has no file on disk to reload", .{}),
                else => errReply(app, .runtime, "Could not reload: {t}", .{e}),
            };
            return py.Reply.okNone();
        },
        .close => {
            app.closeDocument();
            return py.Reply.okNone();
        },

        // ---- Navigation & playback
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

        // ---- Selection & cuts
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
            app.deselect();
            return py.Reply.okNone();
        },
        .select_molecule => {
            if (app.doc == null) return errReply(app, .runtime, "No document is open", .{});
            app.expandSelection();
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
            app.cutBond(i, j);
            return py.Reply.okNone();
        },
        .restore_cuts => {
            app.restoreCuts();
            return py.Reply.okNone();
        },

        // ---- Editing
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
            app.deleteSelection() catch |e| return switch (e) {
                error.NothingSelected => errReply(app, .runtime, "Select atoms to delete", .{}),
                error.CannotDeleteAll => errReply(app, .runtime, "Can't delete every atom", .{}),
                else => errReply(app, .runtime, "Delete failed: {t}", .{e}),
            };
            return py.Reply.okNone();
        },
        .paste => |p| return applyPaste(app, p),
        .revert_frame => {
            if (app.doc == null) return errReply(app, .runtime, "No document is open", .{});
            app.revertFrame();
            return py.Reply.okNone();
        },
        .undo => {
            app.undo();
            return py.Reply.okNone();
        },
        .redo => {
            app.redo();
            return py.Reply.okNone();
        },

        // ---- Diff
        .diff_ref => |dr| {
            const d = &(app.doc orelse return errReply(app, .runtime, "No document is open", .{}));
            if (dr.frame) |fid| {
                const idx = fid.toZero() orelse return errReply(app, .index, "Frame index must be >= 1", .{});
                if (idx >= d.frameCount()) return errReply(app, .index, "Frame {d} out of range (1..{d})", .{ idx + 1, d.frameCount() });
                app.setFrame(idx);
                app.pullFrame();
            }
            if (d.display.real.frame == null) return errReply(app, .runtime, "No frame is shown", .{});
            app.setReference();
            return py.Reply.okNone();
        },
        .clear_diff => {
            app.clearDiff();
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

        // ---- Bonds, display & camera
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
            app.requestFit();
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

        // ---- Data & timeline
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

        // ---- Find frames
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

        // ---- Computed variables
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

// ------------------------------------------------ geometry & paste edits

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
    _ = app.commitEdit(&tx) catch |e| return errReply(app, .runtime, "Commit failed: {t}", .{e});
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

// ------------------------------------------------ fast queries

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

pub fn executeQuery(app: *App, q: py.Query) py.Reply {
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
