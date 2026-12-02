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
const recall_mod = @import("recall.zig");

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
    return true;
}

/// Interrupt a running script and drop any parked UI wait.
pub fn stop(app: *App) void {
    const s = &app.console;
    if (s.parked) |p| {
        if (p == .leave) app.clearLeaving();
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
    echoUi(app, cmd, verbose_step);
    switch (reply) {
        .ok => {},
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
            s.parked = null;
        } else if (checkParked(app, parked)) |reply| {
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
                .save => |sv| {
                    const what = resolveSaveWhat(app, sv) catch |e| return .{ .reply = errReply(app, .index, "{t}", .{e}) };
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
                        app.leaveToOpen(op.path);
                        if (app.leaving != null) return .{ .park = .{ .leave = .{ .document = doc_id, .kind = .open } } };
                        if (app.messages.last) |m| if (m.kind == .failure or m.kind == .refusal) return .{ .reply = errReply(app, .runtime, "{s}", .{m.text()}) };
                        return .{ .reply = py.Reply.okNone() };
                    }
                    return .{ .reply = executeCommand(app, cmd, .script) };
                },
                .reload => |rl| {
                    const d = app.doc orelse return .{ .reply = errReply(app, .runtime, "No document is open", .{}) };
                    if (d.remembered_as == null) return .{ .reply = errReply(app, .runtime, "Current structure has no file on disk to reload", .{}) };
                    if (!rl.discard and (app.session.anyUnsaved() or app.saving != null)) {
                        const doc_id = app.documents_opened;
                        app.messages = .{};
                        app.leave(.reload);
                        if (app.leaving != null) return .{ .park = .{ .leave = .{ .document = doc_id, .kind = .reload } } };
                        return .{ .reply = py.Reply.okNone() };
                    }
                    return .{ .reply = executeCommand(app, cmd, .script) };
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
                        return .{ .reply = py.Reply.okNone() };
                    }
                    return .{ .reply = executeCommand(app, cmd, .script) };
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
    };
}

fn errReply(app: *App, kind: py.ExcKind, comptime fmt: []const u8, args: anytype) py.Reply {
    return py.Reply.makeErr(app.gpa, kind, fmt, args) catch py.Reply.okNone();
}

/// Single command execution path shared by UI and Python scripts.
pub fn executeCommand(app: *App, cmd: Command, origin: Origin) py.Reply {
    _ = origin;
    switch (cmd) {
        // ---- File (Ticket 04)
        .open => |op| {
            app.messages = .{};
            if (!app.openFileAs(op.path)) {
                if (app.messages.last) |m| return errReply(app, .runtime, "{s}", .{m.text()});
                return errReply(app, .runtime, "Could not open {s}", .{op.path});
            }
            return py.Reply.okNone();
        },
        .save => |sv| {
            const what = resolveSaveWhat(app, sv) catch |e| return errReply(app, .index, "{t}", .{e});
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
            recall_mod.reload(app);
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
        .set_distance => |e| return applyInternalEdit(app, .{ .distance = .{ e.i, e.j, e.value } }),
        .set_angle => |e| return applyInternalEdit(app, .{ .angle = .{ e.i, e.j, e.k, e.value } }),
        .set_dihedral => |e| return applyInternalEdit(app, .{ .dihedral = .{ e.i, e.j, e.k, e.l, e.value } }),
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

        // ---- Display & camera (Ticket 05)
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
        .atom_numbers => |an| {
            app.show_atom_numbers = an.on;
            return py.Reply.okNone();
        },
        .fit => {
            if (app.doc == null) return errReply(app, .runtime, "No document is open", .{});
            app.requestFitCore();
            return py.Reply.okNone();
        },
        .orbit => |o| {
            app.camera.orbit(@floatCast(o.dx), @floatCast(o.dy));
            return py.Reply.okNone();
        },
        .pan => |p| {
            var h: c_int = 900;
            if (@intFromPtr(app.window) > 4096) _ = c.SDL_GetWindowSize(app.window, null, &h);
            app.camera.pan(@floatCast(p.dx), @floatCast(p.dy), @floatFromInt(@max(h, 1)));
            return py.Reply.okNone();
        },
        .zoom => |z| {
            app.camera.zoom(@floatCast(z.steps));
            return py.Reply.okNone();
        },

        // ---- Data & timeline (Ticket 05)
        .attach_data => |ad| {
            if (app.doc == null) return errReply(app, .runtime, "No document is open", .{});
            _ = data_mod.add(app, ad.path, null) catch |e| return errReply(app, .runtime, "Could not attach {s}: {t}", .{ ad.path, e });
            app.data.show_panel = true;
            return py.Reply.okNone();
        },
        .add_lane => |al| {
            const added = app.data.addLane(app.gpa, al.variable) catch |e| return errReply(app, .runtime, "add_lane failed: {t}", .{e});
            if (!added) return errReply(app, .value, "No variable named '{s}'", .{al.variable});
            return py.Reply.okNone();
        },
        .set_axis => |sa| {
            if (app.data.chooseAxis(sa.name)) return py.Reply.okNone();
            if (std.mem.eql(u8, sa.name, "path") and app.doc != null and app.doc.?.reaction_path != null) {
                app.data.axis = .path;
                return py.Reply.okNone();
            }
            if (std.mem.eql(u8, sa.name, "frame")) {
                app.data.axis = null;
                return py.Reply.okNone();
            }
            return errReply(app, .value, "No axis named '{s}'", .{sa.name});
        },
        .view_window => |vw| {
            if (!std.math.isFinite(vw.start) or !std.math.isFinite(vw.end) or vw.start >= vw.end) {
                return errReply(app, .value, "view_window requires finite start < end", .{});
            }
            app.timeline.window = .{ .lo = vw.start - 1, .hi = vw.end - 1 };
            return py.Reply.okNone();
        },
    }
}

const InternalEdit = union(enum) {
    distance: struct { AtomId, AtomId, f64 },
    angle: struct { AtomId, AtomId, AtomId, f64 },
    dihedral: struct { AtomId, AtomId, AtomId, AtomId, f64 },
};

fn applyInternalEdit(app: *App, edit: InternalEdit) py.Reply {
    const d = app.doc orelse return errReply(app, .runtime, "No document is open", .{});
    const f = d.display.real.frame orelse return errReply(app, .runtime, "No frame is shown", .{});
    const n = f.len();

    var tx = app.beginEdit() catch |e| return errReply(app, .runtime, "Edit failed: {t}", .{e});
    defer tx.deinit();
    var graph = app.drawnGraph() catch |e| return errReply(app, .runtime, "Bond graph failed: {t}", .{e});
    defer graph.deinit(app.gpa);
    const p = tx.atoms.positions;

    switch (edit) {
        .distance => |args| {
            if (!std.math.isFinite(args[2]) or args[2] <= 0) return errReply(app, .value, "Distance must be positive", .{});
            const a = args[0].toZero() orelse return errReply(app, .index, "Atom index must be >= 1", .{});
            const b = args[1].toZero() orelse return errReply(app, .index, "Atom index must be >= 1", .{});
            if (a >= n or b >= n or a == b) return errReply(app, .index, "Atom indices out of range (1..{d})", .{n});
            cv.geometry.setDistance(app.gpa, p, graph, a, b, args[2], app.edit_mode) catch |e| return errReply(app, .runtime, "set_distance failed: {t}", .{e});
        },
        .angle => |args| {
            if (!std.math.isFinite(args[3])) return errReply(app, .value, "Angle must be finite", .{});
            const a = args[0].toZero() orelse return errReply(app, .index, "Atom index must be >= 1", .{});
            const b = args[1].toZero() orelse return errReply(app, .index, "Atom index must be >= 1", .{});
            const c_idx = args[2].toZero() orelse return errReply(app, .index, "Atom index must be >= 1", .{});
            if (a >= n or b >= n or c_idx >= n or a == b or b == c_idx or a == c_idx) return errReply(app, .index, "Atom indices out of range (1..{d})", .{n});
            cv.geometry.setAngle(app.gpa, p, graph, a, b, c_idx, std.math.degreesToRadians(args[3]), app.edit_mode) catch |e| return errReply(app, .runtime, "set_angle failed: {t}", .{e});
        },
        .dihedral => |args| {
            if (!std.math.isFinite(args[4])) return errReply(app, .value, "Dihedral must be finite", .{});
            const a = args[0].toZero() orelse return errReply(app, .index, "Atom index must be >= 1", .{});
            const b = args[1].toZero() orelse return errReply(app, .index, "Atom index must be >= 1", .{});
            const c_idx = args[2].toZero() orelse return errReply(app, .index, "Atom index must be >= 1", .{});
            const d_idx = args[3].toZero() orelse return errReply(app, .index, "Atom index must be >= 1", .{});
            if (a >= n or b >= n or c_idx >= n or d_idx >= n) return errReply(app, .index, "Atom indices out of range (1..{d})", .{n});
            cv.geometry.setDihedral(app.gpa, p, graph, a, b, c_idx, d_idx, std.math.degreesToRadians(args[4]), app.edit_mode) catch |e| return errReply(app, .runtime, "set_dihedral failed: {t}", .{e});
        },
    }
    _ = app.commitEdit(&tx) catch |e| return errReply(app, .runtime, "Commit failed: {t}", .{e});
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
    const targets = resolveTargetAtoms(app, n, explicit_atoms) catch |e| switch (e) {
        error.IndexOutOfRange => return errReply(app, .index, "Atom index out of range (1..{d})", .{n}),
        error.OutOfMemory => return errReply(app, .runtime, "out of memory", .{}),
    };
    defer app.gpa.free(targets);
    if (targets.len == 0) return py.Reply.okNone();

    var tx = app.beginEdit() catch |e| return errReply(app, .runtime, "Edit failed: {t}", .{e});
    defer tx.deinit();
    const p = tx.atoms.positions;

    switch (edit) {
        .move => |m| {
            const delta: cv.Vec3 = .{ @floatCast(m.delta[0]), @floatCast(m.delta[1]), @floatCast(m.delta[2]) };
            for (targets) |idx| p[idx] += delta;
        },
        .twist => |tw| {
            if (!std.math.isFinite(tw.degrees)) return errReply(app, .value, "degrees must be finite", .{});
            const base_idx = if (tw.base) |b| b.toZero() orelse return errReply(app, .index, "base out of range", .{}) else targets[0];
            if (base_idx >= n) return errReply(app, .index, "base out of range (1..{d})", .{n});
            const pivot = p[base_idx];
            const tip = if (tw.grabbed) |g| blk: {
                const gi = g.toZero() orelse return errReply(app, .index, "grabbed out of range", .{});
                if (gi >= n) return errReply(app, .index, "grabbed out of range (1..{d})", .{n});
                break :blk p[gi];
            } else centroidOf(p, targets);
            const axis = tip - pivot;
            if (cv.math.length(axis) < 1e-6) return errReply(app, .value, "Twist axis is degenerate", .{});
            const q = cv.math.Quat.fromAxisAngle(cv.math.normalize(axis), @floatCast(std.math.degreesToRadians(tw.degrees)));
            for (targets) |idx| p[idx] = pivot + q.rotate(p[idx] - pivot);
        },
        .rotate => |rot| {
            if (!std.math.isFinite(rot.degrees)) return errReply(app, .value, "degrees must be finite", .{});
            const axis: cv.Vec3 = .{ @floatCast(rot.axis[0]), @floatCast(rot.axis[1]), @floatCast(rot.axis[2]) };
            if (cv.math.length(axis) < 1e-6) return errReply(app, .value, "Rotation axis is zero", .{});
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
            var filled: usize = 0;
            errdefer {
                for (list[0..filled]) |s| app.gpa.free(s);
                app.gpa.free(list);
            }
            for (qf.frame.numbers, list) |z, *dst| {
                dst.* = app.gpa.dupe(u8, cv.elements.symbol(z)) catch return errReply(app, .runtime, "out of memory", .{});
                filled += 1;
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
