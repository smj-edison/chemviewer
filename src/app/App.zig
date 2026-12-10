//! Application state and the immediate-mode UI built on top of it.
const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const c = @import("c");
const cv = @import("chemviewer");
const Renderer = @import("../render/Renderer.zig");
const Gpu = @import("../render/Gpu.zig");
const Camera = @import("../render/Camera.zig");
const ui = @import("ui.zig");
const timeline_mod = @import("timeline.zig");
const plot_mod = @import("plot.zig");
const data_mod = @import("data.zig");
const recall_mod = @import("recall.zig");
const measure = @import("measure.zig");
const lasso = @import("lasso.zig");
const drag_mod = @import("drag.zig");
const messages_mod = @import("messages.zig");
pub const console_mod = @import("console.zig");
pub const dispatch_mod = @import("dispatch.zig");
pub const find_mod = @import("find.zig");
pub const computed_mod = @import("computed.zig");
const Frame = cv.Frame;
const Vec3 = cv.math.Vec3;

const App = @This();

/// A loaded file: its source, its background stream and what's on screen.
pub const Document = struct {
    path: []u8,
    format: cv.source.Format,
    /// Heap-allocated so the stream's worker can hold stable pointers.
    source: *cv.source.Source,
    stream: *cv.stream.FrameStream,
    /// If its frames are points on a reaction path.
    reaction_path: ?cv.path.Path = null,
    /// Frame the user asked for (timeline position).
    current: usize = 0,
    /// What is on screen (its frame may lag `current` while that loads).
    display: cv.display.DisplayedGeometry = .{},
    needs_fit: bool = true,
    /// The fit asked for is of the selection, if there is one.
    fit_selection: bool = false,
    /// Its absolute path, if it is a file: what is remembered of it is under this.
    remembered_as: ?[]u8 = null,
    /// Which version of the file it is.
    stamp: cv.recall.Stamp = .{ .size = 0, .mtime = 0 },

    pub fn frameCount(d: *const Document) usize {
        return d.stream.frameCount();
    }
};

io: Io,
gpa: Allocator,
window: *c.SDL_Window,
renderer: Renderer,
camera: Camera = .{},
style: Renderer.Style = .{},
bond_params: cv.bonds.Params = .{},
doc: ?Document = null,
diff: ?cv.diff.Diff = null,
/// Where the data of trajectories is remembered (null = not at all, as in scripted runs).
keeper: ?cv.recall.Keeper = null,

playing: bool = false,
fps: f32 = 15,
loop_playback: bool = true,
/// Right-drag scrubbing on the timeline (null = not scrubbing): pixels moved
/// that don't add up to a whole frame yet.
fine_scrub: ?f32 = null,
/// How far the mouse went, in pixels, while scrubbing finely.
fine_scrub_travel: f32 = 0,
/// The playhead rests this far past a frame. Everything floors: what is shown and edited
/// is the frame's.
rest: ?struct { frame: usize, part: f64 } = null,
/// Frame last scrubbed to by the current drag on the timeline.
plot_drag: ?usize = null,
timeline: plot_mod.State = .{},
data: data_mod.State = .{},
computed: computed_mod.State = .{},
/// Keep the structure's orientation steady across frames (see `cv.lock`).
lock_rotation: bool = false,
rotation_lock: ?cv.lock.RotationLock = null,
/// What the lock followed last (null = nothing).
lock_followed: ?LockFollowed = null,
last_advance: Io.Timestamp = .zero,
/// Interpolated playback: render at the display's frame rate, blending atom
/// positions between steps; pausing goes back to the step played from.
interpolate: bool = false,
/// Fraction of the way from the shown step to the next (0 when not blending).
interp_t: f32 = 0,
/// What the scene was last built from (null = build it again).
scene_key: ?SceneKey = null,
/// Counted to tell documents and diffs apart.
documents_opened: u64 = 0,
diffs_started: u64 = 0,
scene_radius: f32 = 10,
show_inspector: bool = true,
show_diff: bool = false,
show_atom_numbers: bool = false,
/// Element symbols on atoms whose colour another present element shares.
show_element_labels: bool = true,
/// User multiplier on top of the monitor's content scale (View menu).
ui_scale: f32 = 1.0,
/// What the View menu slider shows while it is dragged.
ui_scale_edit: ?f32 = null,
settings: cv.settings.Settings = .{},
/// Changed, but not saved yet.
settings_changed: bool = false,
/// The last attempt to save them failed.
settings_unsaved: bool = false,
/// Whether the window's size is the user's to remember: not during a replay, which
/// resizes it as the recording did.
remembers_window: bool = true,
/// The looks when `rememberLooks` was last there.
looks_seen: ?cv.settings.Settings = null,
/// Where they are kept (null = nowhere).
settings_path: ?[]u8 = null,
/// Font size the panel layout was last placed for; when it changes the
/// panels are re-placed so they scale with the UI.
layout_font_size: f32 = 0,
quit_requested: bool = false,

messages: messages_mod.Messages = .{},
/// What the mouse is on in the view.
hover: ?Target = null,
/// What `hoverGroup` found last, and for what.
hover_group: []u32 = &.{},
hover_key: ?HoverKey = null,
/// When an edit switched Lock rotation off (see `seconds`).
unlocked_at: ?f64 = null,
show_help: bool = false,
/// Frame rate, and what the frames' time goes to, at the top right.
show_frame_times: bool = false,
/// What the panels drawn last covered of the window, so that fitting keeps clear of it.
covered: [8]cv.fit_room.Rect = undefined,
covered_len: usize = 0,
/// Last free-viewport centre (in `Camera.shift` units) seen after `drawUi`, so
/// dragging the timeline or moving/toggling panels shifts the view along with it.
last_room_center: ?[2]f32 = null,
/// View-space depth locked at the start of a pan drag so the grabbed point
/// tracks the cursor 1:1.
pan_depth: ?f32 = null,
/// Smoothly glides `camera.target` to a double-clicked atom without changing zoom.
pivot_anim: ?PivotAnim = null,
/// Timestamp (`seconds()`) when the rotation pivot cue was last shown.
pivot_shown_at: ?f64 = null,
/// True while an orbit, pan, or roll drag is actively held.
pivot_held: bool = false,
frame_times: cv.frame_times.FrameTimes = .{},

/// Path delivered by the (possibly off-thread) SDL file dialog callback.
dialog_path: [4096]u8 = undefined,
dialog_ready: std.atomic.Value(bool) = .init(false),
save_path: [4096]u8 = undefined,
save_filter: std.atomic.Value(i32) = .init(-1),
save_ready: std.atomic.Value(bool) = .init(false),
save_dialog_open: std.atomic.Value(bool) = .init(false),
/// What the save dialog was opened for.
save_what: struct {
    what: cv.saving.What,
    document: u64,
    filter_formats: [2]cv.saving.Format = .{ .xyz, .traj },
} = .{ .what = .all, .document = 0 },
/// Owned snapshot of matching frame indices for a pending save dialog (`save_what.what == .matches`).
save_dialog_matches: ?[]usize = null,
saving: ?*cv.saving.Saving = null,
save_cancelled: bool = false,
last_save_error: ?anyerror = null,
/// What the user is being asked about (see `leave`).
leaving: ?Leaving = null,
leave_signal: ?*cv.Signal = null,
leave_outcome: LeaveOutcome = .none,

/// The selection and cuts of the shown frame.
picks: cv.picks.Picks = .{},
edit_mode: cv.geometry.Mode = .last,
/// The current atoms of every frame, and the undo history.
session: cv.edit.EditSession,
/// Console panel, command log, and Python script worker (D36).
console: console_mod.State,
/// Find frames filter, background boolean scanner, match set, and panel (D37).
find: find_mod.State = .{},
/// Left-button press in the viewport, to tell clicks from drags.
press: ?struct { moved: f32 } = null,
/// Active lasso (Ctrl+left drag): outline in window points.
lasso_points: std.ArrayList(lasso.Point) = .empty,
lasso_active: bool = false,
/// Ctrl+Shift lasso removes from the selection instead of adding.
lasso_remove: bool = false,
/// Active Alt-drag of a fragment, and the edit it makes when released.
drag: ?drag_mod.Drag = null,
drag_edit: ?cv.edit.Transaction = null,
drag_button: u8 = 0,
/// Button of an aborted drag; moving does nothing until it is let go.
aborted_button: ?u8 = null,

/// What was drawn: the displayed geometry, how far blended.
const LockFollowed = struct { changes: u64, blend: f32, held: u64 };
const pairKey = cv.picks.pairKey;

pub fn init(io: Io, gpa: Allocator, window: *c.SDL_Window, gpu: *Gpu) !App {
    return .{ .io = io, .gpa = gpa, .window = window, .renderer = try Renderer.init(gpa, gpu), .session = .init(gpa), .console = .init(gpa) };
}

pub fn deinit(app: *App) void {
    app.deinitState();
    app.renderer.deinit();
}

/// Everything but the renderer.
fn deinitState(app: *App) void {
    // Close document FIRST while `console.runtime`, `computed.vars`, `data`, and
    // `timeline` are all alive so `recall_mod.save(app)` persists computed variables
    // and active scans/callables are cancelled, joined, and decRef'd cleanly before
    // tearing down CPython.
    app.closeDocument();
    app.console.deinit(app.gpa);
    if (app.settings_changed or app.settings_unsaved) app.saveSettings();
    if (app.settings_path) |p| app.gpa.free(p);
    app.setHoverGroup(null, &.{});
    app.timeline.deinit(app.gpa);
    recall_mod.flush(app);
    if (app.keeper) |*k| k.deinit();
    app.find.deinit(app.io, app.gpa);
    app.computed.deinit(app.io, app.gpa);
    app.data.deinit(app.gpa);
    app.session.deinit();
    app.clearSaveDialogMatches();
    app.clearLeaving();
    app.picks.deinit(app.gpa);
    app.lasso_points.deinit(app.gpa);
}

/// Say what was done.
pub fn inform(app: *App, comptime fmt: []const u8, args: anytype) void {
    app.say(.info, fmt, args);
}

/// Say why what the user asked for isn't possible.
pub fn refuse(app: *App, comptime fmt: []const u8, args: anytype) void {
    app.say(.refusal, fmt, args);
}

/// Say what went wrong.
pub fn fail(app: *App, comptime fmt: []const u8, args: anytype) void {
    app.say(.failure, fmt, args);
}

fn say(app: *App, kind: messages_mod.Kind, comptime fmt: []const u8, args: anytype) void {
    var buf: [512]u8 = undefined;
    const s = std.fmt.bufPrint(&buf, fmt, args) catch buf[0..];
    app.messages.add(kind, app.seconds(), s);
    std.log.info("{s}", .{s});
}

/// The time, for messages.
pub fn seconds(app: *const App) f64 {
    return @as(f64, @floatFromInt(Io.Timestamp.now(app.io, .awake).nanoseconds)) / std.time.ns_per_s;
}

// ------------------------------------------------------------ documents

/// Also resets everything about the open file: edits, history, selection,
/// cuts, gestures in progress, playback and diff.
pub fn closeDocument(app: *App) void {
    app.find.resetForDocument(app.io, app.gpa);
    recall_mod.save(app);
    app.stopSavingCancelled();
    // Cancel & join any background computed scans before destroying `doc.source`!
    app.computed.clear(app.io, app.gpa);
    app.data.clear(app.gpa);
    app.endDrag(false);
    app.session.clear();
    app.picks.clear(app.gpa);
    app.press = null;
    app.lasso_active = false;
    app.lasso_points.clearRetainingCapacity();
    if (app.fine_scrub != null) app.endFineScrub();
    app.plot_drag = null;
    app.playing = false;
    app.interp_t = 0;
    app.rest = null;
    app.clearDiff();
    var d = app.doc orelse return;
    d.stream.deinit();
    app.gpa.destroy(d.stream);
    d.source.deinit(app.io, app.gpa);
    app.gpa.destroy(d.source);
    d.display.deinit(app.gpa);
    app.gpa.free(d.path);
    if (d.remembered_as) |p| app.gpa.free(p);
    if (d.reaction_path) |*p| p.deinit(app.gpa);
    app.doc = null;
    app.last_room_center = null;
    app.pan_depth = null;
    app.pivot_anim = null;
    app.pivot_shown_at = null;
    app.pivot_held = false;
    app.unlockRotation();
}

/// With what was remembered of it.
pub fn openFile(app: *App, path: []const u8) void {
    app.openFileWith(path, null);
}

pub fn openFileWith(app: *App, path: []const u8, offer_data: ?bool) void {
    app.openFileAs(path) catch return;
    recall_mod.openedWith(app, offer_data);
}

/// Without what was remembered of it, returning the typed open error after posting a banner.
pub fn openFileAs(app: *App, path: []const u8) !void {
    app.endDrag(false);
    app.openFileInner(path) catch |e| {
        app.fail("Could not open {s}: {t}", .{ std.fs.path.basename(path), e });
        return e;
    };
}

fn openFileInner(app: *App, path: []const u8) !void {
    const full: ?[]u8 = blk: {
        const z = Io.Dir.cwd().realPathFileAlloc(app.io, path, app.gpa) catch break :blk null;
        defer app.gpa.free(z);
        break :blk try app.gpa.dupe(u8, z);
    };
    errdefer if (full) |f| app.gpa.free(f);
    const stamp: cv.recall.Stamp = cv.recall.Stamp.of(app.io, path) catch .{ .size = 0, .mtime = 0 };
    var opened = try cv.source.open(app.io, app.gpa, .cwd(), path);
    errdefer opened.source.deinit(app.io, app.gpa);
    try app.install(opened, path);
    app.doc.?.remembered_as = full;
    app.doc.?.stamp = stamp;
}

/// Make `opened` the current document (takes ownership of its source).
/// `path` is used for display and save suggestions.
pub fn install(app: *App, opened: cv.source.Opened, path: []const u8) !void {
    const gpa = app.gpa;
    if (opened.source.frameCount() == 0) return error.NoFrames;
    const src = try gpa.create(cv.source.Source);
    errdefer gpa.destroy(src);
    src.* = opened.source;

    const stream = try gpa.create(cv.stream.FrameStream);
    errdefer gpa.destroy(stream);
    stream.* = try cv.stream.FrameStream.init(app.io, gpa, src, .{});
    errdefer stream.deinit();
    try stream.start();
    const owned_path = try gpa.dupe(u8, path);
    errdefer gpa.free(owned_path);
    const reaction_path: ?cv.path.Path = if (src.* == .memory) try .of(gpa, src.memory) else null;

    app.closeDocument();
    app.documents_opened += 1;
    app.doc = .{ .path = owned_path, .format = opened.format, .source = src, .stream = stream, .reaction_path = reaction_path };
    // A path is looked at from its top.
    if (reaction_path) |p| {
        app.doc.?.current = p.highest orelse 0;
        if (p.refusal() == null) app.data.axis = .path;
    }
    app.inform("Opened {s} ({s}, {d} frame{s})", .{
        std.fs.path.basename(path),             opened.format.label(), src.frameCount(),
        if (src.frameCount() == 1) "" else "s",
    });
    var title_buf: [512]u8 = undefined;
    const title = ui.printZ(&title_buf, "chemviewer — {s}", .{std.fs.path.basename(path)}) catch "chemviewer";
    _ = c.SDL_SetWindowTitle(app.window, title.ptr);
}

// ------------------------------------------------------------ clipboard

/// Copy the selected atoms (or the whole frame if nothing is selected) to
/// the clipboard as XYZ, with provenance in the comment line.
pub fn copyXyz(app: *App) void {
    app.copyXyzInner() catch |e| app.fail("Copy failed: {t}", .{e});
}

fn copyXyzInner(app: *App) !void {
    const d = app.doc orelse return;
    const f = d.display.real.frame orelse return;
    const text = try app.copyText();
    defer app.gpa.free(text);
    try setClipboardText(text);
    const n = if (app.selected().len == 0) f.len() else app.selected().len;
    app.inform("Copied {d} atom{s} as XYZ", .{ n, if (n == 1) "" else "s" });
}

/// What `copyXyz` copies. Owned by the caller.
fn copyText(app: *App) ![]u8 {
    const gpa = app.gpa;
    const d = app.doc orelse return error.NoDocument;
    const f = d.display.real.frame orelse return error.NoDocument;
    const sel = app.selected();
    const whole = sel.len == 0 or sel.len == f.len();

    var comment: std.Io.Writer.Allocating = .init(gpa);
    defer comment.deinit();
    const cw = &comment.writer;
    try cw.print("chemviewer source=\"{s}\" frame={d}/{d}", .{ std.fs.path.basename(d.path), d.display.real.index + 1, d.frameCount() });
    if (!whole) {
        try cw.writeAll(" atoms=\"");
        try cv.formats.xyz.writeAtomRanges(cw, sel);
        try cw.writeAll("\"");
        if (f.energy) |e| try cw.print(" frame_energy={d}", .{e});
    }
    if (app.session.isEdited(d.display.real.index)) try cw.writeAll(" edited=T");

    var out = if (whole) try f.clone(gpa) else try f.subset(gpa, sel);
    defer out.deinit(gpa);
    if (out.comment.len > 0) gpa.free(out.comment);
    out.comment = try gpa.dupe(u8, comment.written());

    var text: std.Io.Writer.Allocating = .init(gpa);
    defer text.deinit();
    try cv.formats.xyz.write(&text.writer, out);
    return text.toOwnedSlice();
}

/// The most recently copied text. Kept alive until the next copy replaces
/// it; the last one is reclaimed by the OS at exit.
///
/// Why not free it in SDL's cleanup callback: on Wayland, SDL serves
/// clipboard data lazily (when another app pastes), and on the user's
/// compositor SDL 3.4 cancels its own clipboard data (calling cleanup) right
/// after taking ownership while still answering paste requests with the
/// freed pointer, so other apps pasted allocator garbage. Both
/// SDL_SetClipboardText and a cleanup-freed buffer failed that way
/// (confirmed with `wl-paste | od -c`).
var clipboard_blob: ?[]u8 = null;

/// Offer `bytes` as text on the clipboard.
pub fn setClipboardText(bytes: []const u8) !void {
    const S = struct {
        fn provide(userdata: ?*anyopaque, mime_type: [*c]const u8, size: [*c]usize) callconv(.c) ?*const anyopaque {
            _ = mime_type; // every offered type is the same UTF-8 text
            _ = userdata;
            const blob = clipboard_blob orelse {
                size.* = 0;
                return null;
            };
            size.* = blob.len;
            return blob.ptr;
        }

        fn cleanup(userdata: ?*anyopaque) callconv(.c) void {
            _ = userdata; // see `clipboard_blob`: never free here
        }
    };
    const copy = try std.heap.c_allocator.dupe(u8, bytes);
    const old = clipboard_blob;
    clipboard_blob = copy;
    // Same text types SDL_SetClipboardText offers.
    const mime_types = [_][*:0]const u8{ "text/plain;charset=utf-8", "text/plain", "TEXT", "UTF8_STRING", "STRING" };
    if (!c.SDL_SetClipboardData(S.provide, S.cleanup, null, @ptrCast(&mime_types), mime_types.len)) {
        clipboard_blob = old;
        std.heap.c_allocator.free(copy);
        return error.ClipboardUnavailable;
    }
    // The new data is offered; the previous text can no longer be requested.
    if (old) |o| std.heap.c_allocator.free(o);
}

/// Paste the clipboard (XYZ, bare coordinates, or a Gaussian/ORCA input)
/// into the current frame as a new fragment; with nothing open, or with
/// `as_new`, open it as a new structure instead.
pub fn pasteXyz(app: *App, as_new: bool) void {
    app.endDrag(false);
    app.pasteXyzInner(as_new) catch |e| app.refuse("Nothing pasteable on the clipboard ({t})", .{e});
}

fn pasteXyzInner(app: *App, as_new: bool) !void {
    if (!c.SDL_HasClipboardText()) return error.Empty;
    const raw = c.SDL_GetClipboardText() orelse return error.Empty;
    defer c.SDL_free(raw);
    const text = std.mem.span(raw);
    var opened = try cv.source.openBytes(app.gpa, text);
    errdefer opened.source.deinit(app.io, app.gpa);
    const has_frame = if (app.doc) |d| d.display.real.frame != null else false;
    if (!as_new and has_frame) {
        defer opened.source.deinit(app.io, app.gpa);
        try app.appendFragment(opened.source.memory[0]);
        dispatch_mod.echo(app, .{ .paste = .{ .text = text, .as_new = false } }, false);
        return;
    }
    try app.install(opened, "clipboard.xyz");
    dispatch_mod.echo(app, .{ .paste = .{ .text = text, .as_new = true } }, false);
    app.inform("Pasted {d} atom{s} from the clipboard", .{
        opened.source.memory[0].len(), if (opened.source.memory[0].len() == 1) "" else "s",
    });
}

/// Append `frag` to the shown frame (one geometry step). If it would overlap the
/// existing atoms, it is moved beside the structure (to the right on screen).
/// The new atoms become the selection.
pub fn appendFragment(app: *App, frag: Frame) !void {
    const gpa = app.gpa;
    var edit = try app.beginEdit();
    defer edit.deinit();
    const f = &app.doc.?.display.real.frame.?;
    var offset: Vec3 = @splat(0);
    if (f.len() > 0 and frag.len() > 0 and f.len() * frag.len() <= 50_000_000 and f.minDistance(frag) < 1.0) {
        const ca = f.centroid();
        const cb = frag.centroid();
        var ra: f32 = 0;
        for (f.positions) |p| ra = @max(ra, cv.math.length(p - ca));
        var rb: f32 = 0;
        for (frag.positions) |p| rb = @max(rb, cv.math.length(p - cb));
        const right = app.camera.rotation.toMat3().transpose().column(0);
        offset = ca + right * cv.math.splat(ra + rb + 2.5) - cb;
    }
    const first: u32 = @intCast(f.len());
    const pasted = try gpa.alloc(u32, frag.len());
    defer gpa.free(pasted);
    for (pasted, first..) |*atom, i| atom.* = @intCast(i);
    try edit.append(frag, offset);
    if (!try app.commitRenumbering(&edit, pasted)) return app.refuse("No atoms to paste", .{});
    // Re-frame if any pasted atom is off-screen. The background stays put in
    // the world, so it doesn't turn if frames were followed before.
    const sp = app.screenProjector();
    for (f.positions[first..]) |p| {
        if (sp.toScreen(p)) |q| if (q.x >= 0 and q.y >= 0 and q.x <= sp.w and q.y <= sp.h) continue;
        if (app.boundingSphere()) |s| app.camera.reframe(s.center, s.radius, app.room());
        break;
    }
    app.inform("Pasted {d} atom{s} as a fragment{s}", .{
        frag.len(), if (frag.len() == 1) "" else "s", if (offset[0] != 0 or offset[1] != 0 or offset[2] != 0) " (moved beside the structure)" else "",
    });
}

/// Append the first frame of a file as a fragment (File > Add fragment).
pub fn addFragmentFile(app: *App, path: []const u8) !void {
    app.endDrag(false);
    var opened = try cv.source.open(app.io, app.gpa, .cwd(), path);
    defer opened.source.deinit(app.io, app.gpa);
    var frag = try opened.source.loadFrame(app.io, app.gpa, 0);
    defer frag.deinit(app.gpa);
    try app.appendFragment(frag);
}

/// Less than this, in pixels, and a right press is a click: the pointer stays.
const click_travel = 2;

/// Start scrubbing one frame per pixel until the right button is released. Once the
/// mouse moves, the pointer is hidden and captured, so the screen edge doesn't stop it
/// (warping it around isn't possible on Wayland).
pub fn beginFineScrub(app: *App) void {
    if (app.doc == null) return;
    app.fine_scrub = 0;
    app.fine_scrub_travel = 0;
    // Hidden once it moves: a right click that doesn't is a click.
}

fn endFineScrub(app: *App) void {
    const moved = app.fine_scrub_travel >= click_travel;
    app.fine_scrub = null;
    _ = c.SDL_SetWindowRelativeMouseMode(app.window, false);
    if (moved) if (app.doc) |d| dispatch_mod.echo(app, .{ .goto = .{ .frame = .fromZero(d.current) } }, false);
}

fn fineScrubMotion(app: *App, dx: f32) void {
    const was = app.fine_scrub_travel;
    app.fine_scrub_travel += @abs(dx);
    if (was < click_travel and app.fine_scrub_travel >= click_travel) _ = c.SDL_SetWindowRelativeMouseMode(app.window, true);
    const d = app.doc orelse return;
    const moved = app.fine_scrub.? + dx;
    const whole = @trunc(moved);
    app.fine_scrub = moved - whole;
    if (whole == 0) return;
    const last: i64 = @intCast(d.frameCount() - 1);
    const to = @as(i64, @intCast(d.current)) + @as(i64, @intFromFloat(whole));
    const index: usize = @intCast(std.math.clamp(to, 0, last));
    // Pushing on at either end isn't asking for that frame again.
    if (index != d.current) app.setFrame(index) else if (whole < 0) app.rest = null;
}

/// Go to a frame by hand, trying it again if it couldn't be read.
pub fn setFrame(app: *App, index: usize) void {
    const d = &(app.doc orelse return);
    d.stream.retry(@min(index, d.frameCount() - 1));
    app.moveTo(index);
}

/// `setFrame` from a key; held down at either end, it isn't asking again.
fn keyFrame(app: *App, index: usize, held: bool) void {
    const d = app.doc orelse return;
    if (held and @min(index, d.frameCount() - 1) == d.current) return;
    app.setFrame(index);
    dispatch_mod.echo(app, .{ .goto = .{ .frame = .fromZero(d.current) } }, held);
}

/// One frame back; from between two, to the first of them.
pub fn stepBack(app: *App, held: bool) void {
    const d = app.doc orelse return;
    if (app.rest != null) return app.moveTo(d.current);
    app.keyFrame(d.current -| 1, held);
}

/// Go to a frame without retrying it.
pub fn moveTo(app: *App, index: usize) void {
    const d = &(app.doc orelse return);
    const to = @min(index, d.frameCount() - 1);
    if (to != d.current and to != d.display.real.index) app.endDrag(false);
    d.current = to;
    app.rest = null;
    app.interp_t = 0;
    // Ask the loader right away (the UI sets frames mid-frame, after update()).
    d.stream.request(d.current);
}

/// Put the playhead at a position among the frames, perhaps between two.
pub fn goTo(app: *App, position: f64) void {
    const d = &(app.doc orelse return);
    if (d.frameCount() == 0 or !std.math.isFinite(position)) return;
    const at = std.math.clamp(position, 0, @as(f64, @floatFromInt(d.frameCount() - 1)));
    // A whole number but for rounding is one.
    const near = @abs(@round(at) - at) < 1e-6;
    const floor = if (near) @round(at) else @floor(at);
    const frame: usize = @intFromFloat(floor);
    if (!near and app.playing) app.togglePlay();
    if (frame == d.current) app.moveTo(frame) else app.setFrame(frame);
    if (!near) app.rest = .{ .frame = frame, .part = at - floor };
}

pub fn consoleBusy(app: *const App) bool {
    return app.console.busy();
}

/// True when the displayed frame is the requested one, or that one can't be
/// read (the last good frame then stays on screen).
pub fn isSettled(app: *const App) bool {
    const d = app.doc orelse return true;
    if (d.display.real.frame != null and d.display.real.index == d.current) return true;
    return d.stream.state(d.current) == .failed;
}

/// Pull the requested frame from the stream when it's ready. Call once per UI frame.
pub fn update(app: *App) void {
    if (app.dialog_ready.load(.acquire)) {
        const p = std.mem.sliceTo(&app.dialog_path, 0);
        var copy: [4096]u8 = undefined;
        @memcpy(copy[0..p.len], p);
        app.dialog_ready.store(false, .release);
        app.leaveToOpen(copy[0..p.len]);
    }
    app.finishSaveDialog();
    app.pollSaving();
    data_mod.update(app);
    computed_mod.update(app);
    dispatch_mod.pump(app);
    find_mod.update(app);

    const d = &(app.doc orelse return);
    const now = app.seconds();
    app.stepPivotAnim(now);
    if (!app.pivot_held and app.pivot_shown_at != null and app.pivotAlpha(now) <= 0) app.pivot_shown_at = null;
    app.advancePlayback();
    d.stream.request(d.current);
    app.pullFrame();
    app.reportFailures(d);
    app.updateNextFrame();
    app.refreshScene();
}

const PivotAnim = struct {
    from: Vec3,
    to: Vec3,
    started: f64,
    const duration: f64 = 0.18;
};

pub const pivot_hold_seconds: f64 = 0.15;
pub const pivot_fade_seconds: f64 = 0.45;

/// True when any short visual fade or camera glide needs ~60 fps redraws while idle.
pub fn animating(app: *const App) bool {
    const now = app.seconds();
    return app.messages.fading(now) or app.pivot_anim != null or (!app.pivot_held and app.pivotAlpha(now) > 0);
}

/// Opacity in [0, 1] of the rotation-pivot crosshair at `now` seconds.
pub fn pivotAlpha(app: *const App, now: f64) f32 {
    if (app.doc == null) return 0;
    if (app.pivot_held) return 1;
    const shown = app.pivot_shown_at orelse return 0;
    const age = now - shown;
    if (age < pivot_hold_seconds) return 1;
    const u = (age - pivot_hold_seconds) / pivot_fade_seconds;
    if (u >= 1) return 0;
    const t: f32 = @floatCast(1 - u);
    return t * t * (3 - 2 * t);
}

fn showPivot(app: *App, held: bool) void {
    app.pivot_shown_at = app.seconds();
    if (held) app.pivot_held = true;
}

fn stepPivotAnim(app: *App, now: f64) void {
    const a = app.pivot_anim orelse return;
    if (now >= a.started + PivotAnim.duration) {
        app.camera.target = a.to;
        app.pivot_shown_at = now;
        app.pivot_anim = null;
        return;
    }
    const u = std.math.clamp((now - a.started) / PivotAnim.duration, 0, 1);
    const inv = 1 - u;
    const ease: f32 = @floatCast(1 - inv * inv * inv);
    app.camera.target = a.from + (a.to - a.from) * cv.math.splat(ease);
    app.pivot_shown_at = now;
}

fn focusPivot(app: *App, target: Vec3, now: f64) void {
    if (cv.math.length(target - app.camera.target) < 1e-4) {
        app.camera.target = target;
        app.pivot_anim = null;
    } else {
        app.pivot_anim = .{ .from = app.camera.target, .to = target, .started = now };
    }
    app.pivot_shown_at = now;
    app.pivot_held = false;
}

fn pickPanDepth(app: *App, x: f32, y: f32) f32 {
    if (app.hitAt(x, y)) |h| {
        const ws = app.windowSize();
        const r = app.camera.ray(2 * x / ws[0] - 1, 1 - 2 * y / ws[1], ws[0] / ws[1]);
        const p = r.origin + r.dir * cv.math.splat(h.t);
        const depth = -app.camera.view().transformPoint(p)[2];
        if (depth > 0.05) return depth;
    }
    return app.camera.distance;
}

/// The frames of a diff overlay: told apart with any colour vision, and not
/// the red of cut bonds and oxygen.
pub const reference_color: [3]f32 = .{ 1.0, 0.50, 0.0 };
pub const current_color: [3]f32 = .{ 0.10, 0.45, 1.0 };

/// Everything the scene is drawn from. It is built again when this differs.
const SceneKey = struct {
    document: u64 = 0,
    changes: u64 = 0,
    blend: f32 = 0,
    /// Counts the steps held, during a blend.
    held: u64 = 0,
    picks: u64,
    style: Renderer.Style,
    bond_params: cv.bonds.Params,
    /// The reference's bonds are drawn instead of the frame's.
    frozen_bonds: bool = false,
    /// A diff overlay, and the placement of its reference.
    overlay: ?struct { diff: u64, placement: [15]u64 } = null,
};

fn sceneKey(app: *const App) SceneKey {
    var key: SceneKey = .{ .picks = app.picks.hash(), .style = app.style, .bond_params = app.bond_params, .frozen_bonds = app.frozenBonds() };
    // Only matter when drawing it.
    const any: Renderer.Style = .{};
    key.style.outline_px = any.outline_px;
    key.style.flat_pop = any.flat_pop;
    key.style.background_pattern = any.background_pattern;
    key.style.background_blur = any.background_blur;
    key.style.backdrop = any.backdrop;
    const d = app.doc orelse return key;
    key.document = app.documents_opened;
    key.changes = d.display.real.changes;
    key.blend = app.blendTime();
    if (key.blend > 0) key.held = d.display.held_changes;
    if (app.drawnReference() != null)
        key.overlay = .{ .diff = app.diffs_started, .placement = app.diff.?.placement.bits() };
    return key;
}

/// Bring the scene in line with everything else after `drawUi`: fits the camera
/// using the panel rectangles `drawUi` recorded, shifts the view if panels moved
/// or resized, then updates diff, rotation lock, and GPU scene buffers so what
/// the UI changed is never drawn half.
pub fn refresh(app: *App) void {
    app.fitIfAsked();
    app.trackPanelRoom();
    app.refreshScene();
}

fn refreshScene(app: *App) void {
    app.updateDiff();
    app.followRotationLock();
    const key = app.sceneKey();
    if (std.meta.eql(app.scene_key, @as(?SceneKey, key))) return;
    app.scene_key = key;
    app.rebuildScene() catch |e| {
        app.scene_key = null; // try again
        app.fail("Scene build failed: {t}", .{e});
    };
}

/// Shows the requested frame if it's ready.
pub fn pullFrame(app: *App) void {
    const d = &(app.doc orelse return);
    if (d.display.real.frame != null and d.display.real.index == d.current) return;
    app.showFrame(d.current, app.takeFrame(d.current) orelse return);
}

/// Puts another frame on screen (takes ownership of its atoms).
fn showFrame(app: *App, index: usize, frame: Frame) void {
    const d = &app.doc.?;
    app.endDrag(false);
    d.display.real.show(app.gpa, index, frame);
    app.followDisplay();
}

/// An owned copy of the current atoms of a frame, or null if it isn't ready.
fn takeFrame(app: *App, index: usize) ?Frame {
    const d = &(app.doc orelse return null);
    if (app.session.current(index)) |f| return f.clone(app.gpa) catch null;
    const got = d.stream.take(app.gpa, index) catch return null;
    return if (got == .ready) got.ready else null;
}

/// Names the frames that newly couldn't be read, in one message since only
/// a few fit.
fn reportFailures(app: *App, d: *Document) void {
    const first = d.stream.takeFailure() orelse return;
    var buf: [128]u8 = undefined;
    var w: Io.Writer = .fixed(&buf);
    var more: usize = 0;
    while (d.stream.takeFailure()) |f| {
        if (w.buffered().len + 24 > buf.len) {
            more += 1;
        } else w.print(", {d}", .{f.index + 1}) catch {};
    }
    const list = w.buffered();
    if (more > 0) return app.fail("Could not read frames {d}{s} and {d} more: {t}", .{ first.index + 1, list, more, first.err });
    app.fail("Could not read frame{s} {d}{s}: {t}", .{ if (list.len > 0) "s" else "", first.index + 1, list, first.err });
}

fn advancePlayback(app: *App) void {
    const d = &(app.doc orelse return);
    if (!app.playing) return;
    var head: cv.playback.Playhead = .{ .current = d.current, .t = app.interp_t, .last = app.last_advance };
    cv.playback.advance(&head, d.stream, .{
        .now = Io.Timestamp.now(app.io, .awake),
        .fps = app.fps,
        .loop = app.loop_playback,
        .interpolate = app.interpolate,
        .shown = if (d.display.real.frame != null) d.display.real.index else null,
    });
    d.current = head.current;
    app.playing = head.playing;
    app.last_advance = head.last;
    app.interp_t = head.t;
}

/// The step after the shown one is loaded and can be blended with it.
fn nextReady(app: *const App) bool {
    const d = app.doc orelse return false;
    const next = d.display.next orelse return false;
    return d.display.real.frame != null and d.display.real.index == d.current and next.index > d.current and
        app.diff == null and app.numberedAsShown(next);
}

/// Whether atom numbers mean the same atoms in `step` as in the shown frame.
fn numberedAsShown(app: *const App, step: cv.display.DisplayedGeometry.Step) bool {
    const real = app.doc.?.display.real;
    return app.numberingOf(real.index, real.frame.?).eql(app.numberingOf(step.index, step.atoms));
}

/// How the atoms of frame `index`, currently `frame`, are numbered.
fn numberingOf(app: *const App, index: usize, frame: Frame) cv.picks.Numbering {
    return .{ .numbers = frame.numbers, .origins = app.session.origins(index) };
}

/// Keeps the frames around the current step loaded while interpolated
/// playback runs: `next` (required to blend) and `prev`/`next2` (shape the
/// curve; optional). Edits are applied, as for the shown frame.
fn updateNextFrame(app: *App) void {
    const d = &(app.doc orelse return);
    const on = app.interpolate and app.playing;
    const i = d.current;
    // Past frames that failed, so the curve bridges the gap.
    const next = if (on) d.stream.nextPlayable(i, false) else null;
    const next2 = if (next) |k| d.stream.nextPlayable(k, false) else null;
    app.keepFrame(.next, next);
    app.keepFrame(.prev, if (next != null and i >= 1) d.stream.prevPlayable(i, false) else null);
    app.keepFrame(.next2, next2);
}

/// Makes `slot` hold frame `want` (taken from the stream's cache when
/// ready), or nothing.
fn keepFrame(app: *App, slot: cv.display.DisplayedGeometry.Slot, want: ?usize) void {
    const g = &app.doc.?.display;
    if (g.holds(slot, want)) return;
    const atoms = if (want) |w| app.takeFrame(w) else null;
    g.keep(app.gpa, slot, if (atoms) |a| .{ .index = want.?, .atoms = a } else null);
}

/// How far the drawn atoms are from the shown step to the next.
pub fn blendTime(app: *const App) f32 {
    return if (app.nextReady()) app.interp_t else 0;
}

/// Fit the selection, or everything if nothing is selected, once every panel has been
/// drawn, so that it knows what they cover.
pub fn requestFit(app: *App) void {
    if (app.doc) |*d| {
        d.needs_fit = true;
        d.fit_selection = true;
    }
}

/// The fit asked for, once there is a frame to fit.
fn fitIfAsked(app: *App) void {
    const d = &(app.doc orelse return);
    if (!d.needs_fit or d.display.real.frame == null) return;
    d.needs_fit = false;
    if (d.fit_selection) app.fitSelection() else app.fitCamera();
    d.fit_selection = false;
}

pub fn fitCamera(app: *App) void {
    const s = app.boundingSphere() orelse return;
    const r = app.room();
    app.pivot_anim = null;
    app.camera.fit(s.center, s.radius, r);
    if (app.covered_len > 0) app.last_room_center = r.center;
}

/// The least radius a fit of the selection leaves around it: one atom shouldn't fill
/// the window.
pub const least_fit_radius: f32 = 3;

/// Fit the selected atoms, or everything if none are.
pub fn fitSelection(app: *App) void {
    // Also the scene's radius, which the projection needs whatever is fitted.
    const all = app.boundingSphere() orelse return;
    const sel = app.selected();
    const pos = app.drawnPositions() orelse return;
    const f = app.doc.?.display.real.frame orelse return;
    const r = app.room();
    app.pivot_anim = null;
    if (sel.len == 0) {
        app.camera.fit(all.center, all.radius, r);
        if (app.covered_len > 0) app.last_room_center = r.center;
        return;
    }
    var lo: Vec3 = pos[sel[0]];
    var hi: Vec3 = lo;
    for (sel) |i| {
        lo = @min(lo, pos[i]);
        hi = @max(hi, pos[i]);
    }
    const center = (lo + hi) * cv.math.splat(0.5);
    var radius: f32 = least_fit_radius;
    for (sel) |i| radius = @max(radius, cv.math.length(pos[i] - center) + app.style.atomRadius(f.numbers[i]));
    app.camera.fit(center, radius, r);
    if (app.covered_len > 0) app.last_room_center = r.center;
}

/// Shift the view along with changes in the free viewport centre when panels
/// are opened, closed, moved, or resized (e.g. dragging the timeline up/down).
fn trackPanelRoom(app: *App) void {
    app.trackPanelRoomForSize(app.windowSize());
}

fn trackPanelRoomForSize(app: *App, ws: [2]f32) void {
    if (app.covered_len == 0 or app.doc == null) return;
    const cur = roomForSize(ws, app.covered[0..app.covered_len]).center;
    if (app.last_room_center) |prev| {
        app.camera.shift[0] += cur[0] - prev[0];
        app.camera.shift[1] += cur[1] - prev[1];
    }
    app.last_room_center = cur;
}

/// What panels leave free of the window.
fn room(app: *const App) Camera.Room {
    return roomForSize(app.windowSize(), app.covered[0..app.covered_len]);
}

fn roomForSize(ws: [2]f32, covered: []const cv.fit_room.Rect) Camera.Room {
    const r = cv.fit_room.of(ws[0], ws[1], covered);
    const half_h = ws[1] / 2;
    return .{ .center = .{ r.center[0] / half_h, -r.center[1] / half_h }, .half = .{ r.half[0] / half_h, r.half[1] / half_h } };
}

/// The window being drawn covers part of the view. Call between its Begin and End.
pub fn cover(app: *App) void {
    if (app.covered_len == app.covered.len) return;
    const p = c.igGetWindowPos();
    const s = c.igGetWindowSize();
    const o = c.igGetMainViewport().*.Pos;
    app.covered[app.covered_len] = .{ .x0 = p.x - o.x, .y0 = p.y - o.y, .x1 = p.x - o.x + s.x, .y1 = p.y - o.y + s.y };
    app.covered_len += 1;
}

/// Sphere around everything drawn of the shown frame; also sets `scene_radius`.
fn boundingSphere(app: *App) ?struct { center: Vec3, radius: f32 } {
    const d = app.doc orelse return null;
    const f = d.display.real.frame orelse return null;
    var b = f.bounds();
    if (app.style.show_cell) if (f.cell) |cell| {
        for (0..8) |i| {
            var corner: Vec3 = @splat(0);
            for (0..3) |k| if (i & (@as(usize, 1) << @intCast(k)) != 0) {
                corner += cell[k];
            };
            b.min = @min(b.min, corner);
            b.max = @max(b.max, corner);
        }
    };
    const reference: []const Vec3 = app.drawnReference() orelse &.{};
    for (reference) |p| {
        b.min = @min(b.min, p);
        b.max = @max(b.max, p);
    }
    const center = (b.min + b.max) * cv.math.splat(0.5);
    // Bounding sphere around the box centre: farthest atom plus its display radius.
    var radius: f32 = 0;
    for (f.positions, f.numbers) |p, z| {
        radius = @max(radius, cv.math.length(p - center) + app.style.atomRadius(z));
    }
    if (reference.len > 0) for (reference, app.diff.?.numbering().numbers) |p, z| {
        radius = @max(radius, cv.math.length(p - center) + app.style.atomRadius(z));
    };
    if (app.style.show_cell) if (f.cell) |_| {
        radius = @max(radius, cv.math.length(b.max - b.min) * 0.5);
    };
    app.scene_radius = radius;
    return .{ .center = center, .radius = radius };
}

fn rebuildScene(app: *App) !void {
    const r = &app.renderer;
    r.clear();
    const d = app.doc orelse return r.upload();
    const f = d.display.real.frame orelse return r.upload();
    if (app.drawnReference()) |reference| {
        const df = &app.diff.?;
        // Unlocked, it may be far off; don't clip it.
        for (reference) |p| app.scene_radius = @max(app.scene_radius, cv.math.length(p - app.camera.target));
        _ = try r.addStructure(reference, df.numbering().numbers, app.bondsOf(&df.reference), app.style, .{ .color = reference_color }, null);
        const start = try r.addStructure(app.drawnPositions().?, f.numbers, app.bonds(), app.style, .{ .color = current_color }, &app.picks.cuts);
        r.highlight(start, app.selected());
        return r.upload();
    }
    const start = try r.addStructure(app.drawnPositions().?, f.numbers, app.bonds(), app.style, null, &app.picks.cuts);
    r.highlight(start, app.selected());
    if (app.style.show_cell) if (f.cell) |cell| try r.addCell(cell, app.style.theme.cellLine());
    try r.upload();
}

// ------------------------------------------------------------ diff

pub fn setReference(app: *App) void {
    const d = app.doc orelse return;
    const f = d.display.real.frame orelse return;
    const index = d.display.real.index;
    const was_locked = if (app.diff) |df| df.was_locked else app.lock_rotation;
    const new = cv.diff.Diff.init(app.gpa, index, f, app.session.origins(index), was_locked) catch |e|
        return app.fail("Can't set the reference: {t}", .{e});
    if (app.diff) |*old| old.deinit(app.gpa);
    app.diff = new;
    app.diffs_started += 1;
    app.show_diff = true;
    app.setLockRotation(true);
    app.updateDiff();
}

pub fn clearDiff(app: *App) void {
    var df = app.diff orelse return;
    app.diff = null;
    // Without the diff, the lock starts again at the current frame.
    app.setLockRotation(df.was_locked);
    df.deinit(app.gpa);
}

/// Where the reference's atoms are drawn, if they are.
fn drawnReference(app: *const App) ?[]const Vec3 {
    const df = app.diff orelse return null;
    return if (df.overlay and df.result != null) df.placed.items else null;
}

/// Show the reference and the current frame at their file positions.
pub fn resetPlacement(app: *App) void {
    const df = &(app.diff orelse return);
    app.unlockRotation();
    df.place(.identity);
    app.updateDiff();
}

// ------------------------------------------------------- rotation lock

pub fn setLockRotation(app: *App, on: bool) void {
    app.lock_rotation = on;
    app.dropRotationLock();
    if (on) app.followRotationLock();
}

fn dropRotationLock(app: *App) void {
    if (app.rotation_lock) |*l| l.deinit(app.gpa);
    app.rotation_lock = null;
    app.lock_followed = null;
}

/// A geometry edit unlocks. That only stops the updates, so nothing jumps.
fn unlockRotation(app: *App) void {
    if (app.lock_rotation) app.unlocked_at = app.seconds();
    app.lock_rotation = false;
    app.dropRotationLock();
}

/// Starts the lock at what is drawn, or, if that changed, turns the camera by
/// its motion. Blends are followed too, so the view turns evenly between steps
/// instead of correcting at each one. Atoms that don't match the anchor's
/// restart the lock there. While diffing the anchor is the reference: its
/// placement moves with the camera, so on screen it stays still, and other
/// atoms leave both as they are.
fn followRotationLock(app: *App) void {
    if (!app.lock_rotation) return;
    const d = app.doc orelse return;
    const f = d.display.real.frame orelse return;
    const t = app.blendTime();
    const now: LockFollowed = .{ .changes = d.display.real.changes, .blend = t, .held = if (t > 0) d.display.held_changes else 0 };
    if (app.rotation_lock != null and std.meta.eql(app.lock_followed, now)) return;
    const pos = app.drawnPositions() orelse return;
    const numbering = app.numberingOf(d.display.real.index, f);
    if (app.diff) |*df| if (app.rotation_lock == null) {
        // On from where the reference is now.
        app.rotation_lock = cv.lock.RotationLock.init(app.gpa, df.reference.frame.?.positions, df.numbering(), app.selected()) catch return;
        app.rotation_lock.?.current = df.placement.inverse();
    };
    if (app.rotation_lock) |*l| {
        if (l.follow(pos, numbering)) |m| {
            app.pivot_anim = null;
            app.camera.followRigid(m.rot, m.from, m.to);
            app.lock_followed = now;
            if (app.diff) |*df| {
                df.place(l.current.inverse());
                app.updateDiff();
            }
            return;
        }
        if (app.diff != null) {
            app.lock_followed = now;
            return;
        }
        app.dropRotationLock();
    }
    app.rotation_lock = cv.lock.RotationLock.init(app.gpa, pos, numbering, app.selected()) catch return;
    app.lock_followed = now;
}

fn updateDiff(app: *App) void {
    const df = &(app.diff orelse return);
    const d = app.doc orelse return;
    const f = d.display.real.frame orelse return;
    df.update(app.gpa, f.positions, app.numberingOf(d.display.real.index, f), d.display.real.changes);
}

// ------------------------------------------------------------ input

pub fn handleEvent(app: *App, ev: *const c.SDL_Event, want_mouse: bool, want_keyboard: bool) void {
    switch (ev.type) {
        c.SDL_EVENT_QUIT => app.leave(.quit),
        c.SDL_EVENT_DROP_FILE => if (ev.drop.data) |p| data_mod.drop(app, std.mem.span(p)),
        c.SDL_EVENT_MOUSE_BUTTON_DOWN => {
            if (app.aborted_button == ev.button.button) app.aborted_button = null;
            if (want_mouse) return;
            const mods0 = c.SDL_GetModState();
            if ((mods0 & c.SDL_KMOD_ALT) != 0 and app.drag == null) {
                return app.altPress(ev.button.button, (mods0 & c.SDL_KMOD_SHIFT) != 0, ev.button.x, ev.button.y);
            }
            if (ev.button.button == c.SDL_BUTTON_MIDDLE or ev.button.button == c.SDL_BUTTON_RIGHT or
                (ev.button.button == c.SDL_BUTTON_LEFT and (mods0 & c.SDL_KMOD_CTRL) == 0))
            {
                app.pan_depth = app.pickPanDepth(ev.button.x, ev.button.y);
            }
            if (ev.button.button != c.SDL_BUTTON_LEFT) return;
            app.press = .{ .moved = 0 };
            const mods = c.SDL_GetModState();
            if ((mods & c.SDL_KMOD_CTRL) != 0) {
                app.lasso_active = true;
                app.lasso_remove = (mods & c.SDL_KMOD_SHIFT) != 0;
                app.lasso_points.clearRetainingCapacity();
                app.lasso_points.append(app.gpa, .{ .x = ev.button.x, .y = ev.button.y }) catch {};
            }
        },
        c.SDL_EVENT_WINDOW_FOCUS_LOST => {
            if (app.fine_scrub != null) app.endFineScrub();
            app.pan_depth = null;
            app.pivot_held = false;
        },
        c.SDL_EVENT_WINDOW_RESIZED, c.SDL_EVENT_WINDOW_MAXIMIZED, c.SDL_EVENT_WINDOW_RESTORED => app.rememberWindow(),
        c.SDL_EVENT_MOUSE_BUTTON_UP => {
            if (ev.button.button == c.SDL_BUTTON_LEFT or ev.button.button == c.SDL_BUTTON_MIDDLE or ev.button.button == c.SDL_BUTTON_RIGHT) {
                app.pan_depth = null;
                app.pivot_held = false;
            }
            if (app.fine_scrub != null) {
                if (ev.button.button == c.SDL_BUTTON_RIGHT) {
                    // Pressed and let go where it was: a right click, for the timeline's menu.
                    if (app.fine_scrub_travel < click_travel) app.timeline.right_click = true;
                    app.endFineScrub();
                }
                return;
            }
            if (app.aborted_button == ev.button.button) {
                app.aborted_button = null;
                return;
            }
            if (app.drag != null) {
                if (ev.button.button == app.drag_button) app.endDrag(true);
                return;
            }
            if (ev.button.button != c.SDL_BUTTON_LEFT) return;
            const pr = app.press orelse return;
            app.press = null;
            const was_lasso = app.lasso_active;
            app.lasso_active = false;
            // A click (not a drag) picks an atom or bond.
            if (pr.moved < 5) {
                if (!want_mouse) app.clickAt(ev.button.x, ev.button.y, ev.button.clicks);
            } else if (was_lasso) {
                app.applyLasso();
            }
        },
        c.SDL_EVENT_MOUSE_MOTION => {
            if (app.fine_scrub != null) {
                // Released before the UI frame that started the scrub.
                if ((ev.motion.state & c.SDL_BUTTON_RMASK) == 0) return app.endFineScrub();
                return app.fineScrubMotion(ev.motion.xrel);
            }
            if (app.aborted_button) |button| {
                const held = @as(u32, 1) << @intCast(button -| 1);
                if ((ev.motion.state & held) != 0 and app.drag == null) return;
                // Let go where it wasn't seen.
                if ((ev.motion.state & held) == 0) app.aborted_button = null;
            }
            if (app.drag != null) return app.dragMotion(ev.motion.x, ev.motion.y, ev.motion.xrel, ev.motion.yrel);
            if (app.press) |*pr| pr.moved += @abs(ev.motion.xrel) + @abs(ev.motion.yrel);
            if (app.lasso_active) {
                const pts = app.lasso_points.items;
                const last = pts[pts.len - 1];
                const dx = ev.motion.x - last.x;
                const dy = ev.motion.y - last.y;
                if (dx * dx + dy * dy >= 9) app.lasso_points.append(app.gpa, .{ .x = ev.motion.x, .y = ev.motion.y }) catch {};
                return; // no camera movement while lassoing
            }
            if (want_mouse) return;
            const m = ev.motion;
            // GaussView-style: left = rotate, right = roll (horizontal) and
            // zoom (vertical), middle or Shift + any button = translate.
            const shift = (c.SDL_GetModState() & c.SDL_KMOD_SHIFT) != 0;
            const left = (m.state & c.SDL_BUTTON_LMASK) != 0;
            const right = (m.state & c.SDL_BUTTON_RMASK) != 0;
            const middle = (m.state & c.SDL_BUTTON_MMASK) != 0;
            if (middle or (shift and (left or right))) {
                const depth = app.pan_depth orelse blk: {
                    const d = app.pickPanDepth(m.x - m.xrel, m.y - m.yrel);
                    app.pan_depth = d;
                    break :blk d;
                };
                app.pivot_anim = null;
                var h: c_int = 0;
                _ = c.SDL_GetWindowSize(app.window, null, &h);
                app.camera.panAtDepth(m.xrel, m.yrel, @floatFromInt(h), depth);
                app.showPivot(true);
                const k = if (app.camera.distance > 0) depth / app.camera.distance else 1;
                dispatch_mod.echo(app, .{ .pan = .{ .dx = m.xrel * k, .dy = m.yrel * k } }, true);
            } else if (left) {
                app.pan_depth = null;
                app.camera.orbit(m.xrel, m.yrel);
                if (app.press == null or app.press.?.moved >= 5) app.showPivot(true);
                dispatch_mod.echo(app, .{ .orbit = .{ .dx = m.xrel, .dy = m.yrel } }, true);
            } else if (right) {
                app.pan_depth = null;
                app.camera.roll(m.xrel);
                app.camera.dragZoom(m.yrel);
                app.showPivot(true);
            } else {
                app.pan_depth = null;
                app.pivot_held = false;
            }
        },
        c.SDL_EVENT_MOUSE_WHEEL => {
            // Zooming goes by the hand: up is in, natural scrolling or not.
            const up = if (ev.wheel.direction == c.SDL_MOUSEWHEEL_FLIPPED) -ev.wheel.y else ev.wheel.y;
            if (!want_mouse) {
                app.camera.zoom(up);
                dispatch_mod.echo(app, .{ .zoom = .{ .steps = up } }, true);
                return;
            }
            app.timeline.wheel.x += ev.wheel.x;
            app.timeline.wheel.y += ev.wheel.y;
            app.timeline.wheel.up += up;
        },
        c.SDL_EVENT_KEY_DOWN => {
            if (app.leaving != null) {
                if (ev.key.key == c.SDLK_ESCAPE) app.leaveEsc();
                return;
            }
            if (want_keyboard) return;
            if (ev.key.key == c.SDLK_GRAVE and (ev.key.mod & (c.SDL_KMOD_CTRL | c.SDL_KMOD_ALT)) == 0) {
                app.console.show = !app.console.show;
                return;
            }
            // A drag, which is in the hand, comes first.
            if (ev.key.key == c.SDLK_ESCAPE and app.saving != null and app.drag == null) {
                app.stopSavingCancelled();
                return app.inform("Stopped saving", .{});
            }
            const d = &(app.doc orelse return);
            const n = d.frameCount();
            const held = ev.key.repeat;
            switch (ev.key.key) {
                c.SDLK_ESCAPE => if (app.drag != null) {
                    app.endDrag(false);
                } else if (app.timeline.hovered and plot_mod.markedRange(app) != null) {
                    dispatch_mod.ui(app, .{ .clear_range = .{} });
                } else dispatch_mod.ui(app, .{ .clear_selection = .{} }),
                c.SDLK_DELETE, c.SDLK_BACKSPACE => dispatch_mod.ui(app, .{ .delete = .{} }),
                c.SDLK_N => dispatch_mod.ui(app, .{ .atom_numbers = .{ .on = !app.show_atom_numbers } }),
                c.SDLK_SPACE => dispatch_mod.ui(app, if (app.playing) .{ .pause = .{} } else .{ .play = .{} }),
                c.SDLK_RIGHT, c.SDLK_PERIOD => app.keyFrame(d.current + 1, held),
                c.SDLK_LEFT, c.SDLK_COMMA => app.stepBack(held),
                c.SDLK_PAGEDOWN => app.keyFrame(d.current + @max(1, n / 20), held),
                c.SDLK_PAGEUP => app.keyFrame(d.current -| @max(1, n / 20), held),
                c.SDLK_HOME => app.keyFrame(0, held),
                c.SDLK_END => app.keyFrame(n - 1, held),
                c.SDLK_RIGHTBRACKET => find_mod.stepShortcut(app, true),
                c.SDLK_LEFTBRACKET => find_mod.stepShortcut(app, false),
                c.SDLK_F3 => find_mod.stepShortcut(app, (ev.key.mod & c.SDL_KMOD_SHIFT) == 0),
                c.SDLK_F => if ((ev.key.mod & c.SDL_KMOD_CTRL) == 0) dispatch_mod.ui(app, .{ .fit = .{} }),
                c.SDLK_F12 => app.show_frame_times = !app.show_frame_times,
                c.SDLK_F5 => if (!held and d.remembered_as != null) app.leave(.reload),
                c.SDLK_EQUALS, c.SDLK_PLUS, c.SDLK_KP_PLUS => plot_mod.zoomKey(app, 1.5),
                c.SDLK_MINUS, c.SDLK_KP_MINUS => plot_mod.zoomKey(app, 1.0 / 1.5),
                c.SDLK_Z => if ((ev.key.mod & c.SDL_KMOD_CTRL) == 0) {
                    plot_mod.showAll(app, n);
                },
                else => {},
            }
        },
        else => {},
    }
}

pub fn togglePlay(app: *App) void {
    app.rest = null;
    const d = app.doc orelse return;
    if (d.frameCount() < 2) return;
    app.endDrag(false);
    app.playing = !app.playing;
    app.last_advance = Io.Timestamp.now(app.io, .awake);
    // Pausing an interpolated playback floors (D24).
    if (!app.playing and app.interp_t > 0) app.moveTo(d.current);
}

/// Another chemviewer, empty (D35). SDL starts it with the environment as it is now:
/// Zig's copy of it is out of date once SDL has changed it (see `main`).
pub fn newWindow(app: *App) void {
    var buf: [4096:0]u8 = undefined;
    const n = std.process.executablePath(app.io, &buf) catch |e| return app.fail("Could not open a new window: {t}", .{e});
    buf[n] = 0;
    const args = [_:null]?[*:0]const u8{buf[0..n :0].ptr};
    const props = c.SDL_CreateProperties();
    defer c.SDL_DestroyProperties(props);
    _ = c.SDL_SetPointerProperty(props, c.SDL_PROP_PROCESS_CREATE_ARGS_POINTER, @ptrCast(@constCast(&args)));
    // Not waited for, and nothing left behind when it ends.
    _ = c.SDL_SetBooleanProperty(props, c.SDL_PROP_PROCESS_CREATE_BACKGROUND_BOOLEAN, true);
    const process = c.SDL_CreateProcessWithProperties(props) orelse return app.fail("Could not open a new window: {s}", .{c.SDL_GetError()});
    // Only the handle: the window goes on.
    c.SDL_DestroyProcess(process);
}

pub fn openDialog(app: *App) void {
    const filters = [_]c.SDL_DialogFileFilter{
        .{ .name = "Structures", .pattern = "xyz;extxyz;traj;gjf;com;log;out;inp" },
        .{ .name = "All files", .pattern = "*" },
    };
    c.SDL_ShowOpenFileDialog(dialogCallback, app, app.window, &filters, filters.len, null, false);
}

fn dialogCallback(userdata: ?*anyopaque, filelist: [*c]const [*c]const u8, filter: c_int) callconv(.c) void {
    _ = filter;
    const app: *App = @ptrCast(@alignCast(userdata));
    if (filelist == null or filelist[0] == null) return;
    const p = std.mem.span(filelist[0]);
    if (p.len >= app.dialog_path.len) return;
    @memcpy(app.dialog_path[0..p.len], p);
    app.dialog_path[p.len] = 0;
    app.dialog_ready.store(true, .release);
}

// ------------------------------------------------------------ selection

pub fn selected(app: *const App) []const u32 {
    return app.picks.selection.items;
}

pub fn clearSelection(app: *App) void {
    if (app.picks.selection.items.len == 0) return;
    app.picks.selection.clearRetainingCapacity();
}

/// Clear the selection by hand.
pub fn deselect(app: *App) void {
    var before = app.beginGesture() orelse return;
    defer app.endGesture(&before);
    app.clearSelection();
}

/// Replace the selection with the given 1-based atoms in one selection step.
pub fn selectAtomsExact(app: *App, atoms: []const cv.commands.AtomId) void {
    app.picks.selection.ensureTotalCapacity(app.gpa, atoms.len) catch return;
    var before = app.beginGesture() orelse return;
    defer app.endGesture(&before);
    app.picks.selection.clearRetainingCapacity();
    for (atoms) |a| {
        const idx = a.toZero() orelse continue;
        if (app.isSelected(idx) == null) app.picks.selection.appendAssumeCapacity(idx);
    }
}

/// Remove the given 1-based atoms from the selection in one selection step.
pub fn deselectAtoms(app: *App, atoms: []const cv.commands.AtomId) void {
    var before = app.beginGesture() orelse return;
    defer app.endGesture(&before);
    for (atoms) |a| {
        const idx = a.toZero() orelse continue;
        if (app.isSelected(idx)) |k| _ = app.picks.selection.orderedRemove(k);
    }
}

/// Cut or restore a bond by hand.
pub fn cutBond(app: *App, a: u32, b: u32) void {
    var before = app.beginGesture() orelse return;
    defer app.endGesture(&before);
    app.toggleCutPair(a, b);
}

/// Everything the user does to the selection or cuts by hand is between
/// `beginGesture` and `endGesture`, which makes one selection step of it.
fn beginGesture(app: *App) ?cv.picks.Snapshot {
    return app.picks.snapshot(app.gpa) catch |e| {
        app.fail("Can't change the selection: {t}", .{e});
        return null;
    };
}

fn endGesture(app: *App, before: *cv.picks.Snapshot) void {
    defer before.deinit(app.gpa);
    app.session.recordSelection(&app.picks, before.*) catch |e| {
        app.picks.restoreSnapshot(before);
        app.fail("Can't change the selection: {t}", .{e});
    };
}

fn isSelected(app: *const App, atom: u32) ?usize {
    return std.mem.indexOfScalar(u32, app.picks.selection.items, atom);
}

/// Click on an atom: add it to the selection, or remove it if already selected.
pub fn toggleSelect(app: *App, atom: u32) void {
    if (app.isSelected(atom)) |k| {
        _ = app.picks.selection.orderedRemove(k);
    } else {
        app.picks.selection.append(app.gpa, atom) catch return;
    }
}

pub fn isCut(app: *const App, a: u32, b: u32) bool {
    return app.picks.cuts.contains(pairKey(a, b));
}

/// Cut (or restore) the bond between atoms `a` and `b`.
pub fn toggleCutPair(app: *App, a: u32, b: u32) void {
    const key = pairKey(a, b);
    if (app.picks.cuts.remove(key)) {
        app.inform("Restored bond", .{});
    } else {
        app.picks.cuts.put(app.gpa, key, {}) catch return;
        app.inform("Cut bond: ignored when moving groups and selecting molecules", .{});
    }
}

pub fn restoreCuts(app: *App) void {
    var before = app.beginGesture() orelse return;
    defer app.endGesture(&before);
    app.picks.cuts.clearRetainingCapacity();
}

pub fn selectAllGesture(app: *App) void {
    var before = app.beginGesture() orelse return;
    defer app.endGesture(&before);
    app.selectAll();
}

fn selectAll(app: *App) void {
    const d = app.doc orelse return;
    const f = d.display.real.frame orelse return;
    app.picks.selection.clearRetainingCapacity();
    app.picks.selection.ensureTotalCapacity(app.gpa, f.len()) catch return;
    for (0..f.len()) |i| app.picks.selection.appendAssumeCapacity(@intCast(i));
}

/// Ctrl+A: grow the selection to the whole molecules of the selected atoms;
/// if that adds nothing (or nothing is selected), select everything.
pub fn expandSelection(app: *App) void {
    const d = app.doc orelse return;
    const f = d.display.real.frame orelse return;
    var step = app.beginGesture() orelse return;
    defer app.endGesture(&step);
    if (app.picks.selection.items.len == 0) return app.selectAll();
    const gpa = app.gpa;
    var graph = app.drawnGraph() catch |e| return app.fail("Bond search failed: {t}", .{e});
    defer graph.deinit(gpa);
    const mask = gpa.alloc(bool, f.len()) catch return;
    defer gpa.free(mask);
    @memset(mask, false);
    for (app.picks.selection.items) |i| mask[i] = true;
    const before = app.picks.selection.items.len;
    // BFS from the current selection; new atoms are appended in visit order.
    var head: usize = 0;
    while (head < app.picks.selection.items.len) : (head += 1) {
        for (graph.neighbors(app.picks.selection.items[head])) |j| if (!mask[j]) {
            mask[j] = true;
            app.picks.selection.append(gpa, j) catch return;
        };
    }
    if (app.picks.selection.items.len == before) return app.selectAll();
    app.inform("Selected {d} atoms (whole molecules); Ctrl+A again selects all", .{app.picks.selection.items.len});
}

/// Add (or, with Ctrl+Shift, remove) every atom whose projection lies
/// inside the lasso, including atoms hidden behind others.
fn applyLasso(app: *App) void {
    const pts = app.lasso_points.items;
    defer app.lasso_points.clearRetainingCapacity();
    if (pts.len < 3) return;
    var before = app.beginGesture() orelse return;
    defer app.endGesture(&before);
    const pos = app.drawnPositions() orelse return;
    const sp = app.screenProjector();
    const gpa = app.gpa;
    const mask = gpa.alloc(bool, pos.len) catch return;
    defer gpa.free(mask);
    @memset(mask, false);
    for (pos, 0..) |p, i| {
        const q = sp.toScreen(p) orelse continue;
        mask[i] = lasso.contains(pts, .{ .x = q.x, .y = q.y });
    }
    var changed: usize = 0;
    if (app.lasso_remove) {
        var i: usize = 0;
        while (i < app.picks.selection.items.len) {
            if (mask[app.picks.selection.items[i]]) {
                _ = app.picks.selection.orderedRemove(i);
                changed += 1;
            } else i += 1;
        }
    } else {
        for (app.picks.selection.items) |i| mask[i] = false; // already selected
        for (mask, 0..) |m, i| if (m) {
            app.picks.selection.append(gpa, @intCast(i)) catch return;
            changed += 1;
        };
    }
    app.inform("{s} {d} atom{s} ({d} selected)", .{
        if (app.lasso_remove) "Deselected" else "Selected", changed, if (changed == 1) "" else "s", app.picks.selection.items.len,
    });
    if (changed > 0) app.echoSelection();
}

/// Draw the lasso outline while dragging.
pub fn drawLasso(app: *App) void {
    if (!app.lasso_active or app.lasso_points.items.len < 2) return;
    const dl = c.igGetForegroundDrawList_Nil();
    const ac = app.style.theme.accent();
    const pts: [*]const c.ImVec2_c = @ptrCast(app.lasso_points.items.ptr);
    const n: c_int = @intCast(app.lasso_points.items.len);
    if (n >= 3) c.ImDrawList_AddConcavePolyFilled(dl, pts, n, ui.rgba(ac[0], ac[1], ac[2], 0.12));
    c.ImDrawList_AddPolyline(dl, pts, n, ui.rgba(ac[0], ac[1], ac[2], 0.9), 1.5, c.ImDrawFlags_Closed);
}

/// Bonds between the shown atoms. Out of memory, none, saying so.
/// The bonds drawn, and so those moving and selecting go by: the frame's own, or the
/// reference's while they are frozen and the atoms are the reference's (D35).
fn bonds(app: *App) []const cv.bonds.Bond {
    const d = &(app.doc orelse return &.{});
    if (app.frozenBonds()) return app.bondsOf(&app.diff.?.reference);
    return app.bondsOf(&d.display.real);
}

/// Whether the reference's bonds are drawn instead of the frame's own.
fn frozenBonds(app: *const App) bool {
    const df = app.diff orelse return false;
    return df.frozen_bonds and df.result != null;
}

fn bondsOf(app: *App, atoms: *cv.display.BondedAtoms) []const cv.bonds.Bond {
    return atoms.bonds(app.gpa, app.bond_params) catch |e| {
        app.fail("Bond search failed: {t}", .{e});
        app.scene_key = null; // drawn without; try again
        return &.{};
    };
}

/// Connectivity used for moving groups and selecting molecules: exactly the
/// bonds that are drawn, so what moves together is what looks connected,
/// minus the bonds the user cut.
pub fn drawnGraph(app: *App) !cv.geometry.Graph {
    const d = &(app.doc orelse return error.NoDocument);
    const f = d.display.real.frame orelse return error.NoDocument;
    var drawn: std.ArrayList(cv.bonds.Bond) = .empty;
    defer drawn.deinit(app.gpa);
    for (try d.display.real.bonds(app.gpa, app.bond_params)) |b| {
        if (Renderer.isDrawn(app.style, b.character) and !app.isCut(b.a, b.b)) try drawn.append(app.gpa, b);
    }
    return cv.geometry.Graph.init(app.gpa, f.len(), drawn.items, 0);
}

/// Where the drawn atoms are: between steps during a blend. Everything the user sees or points at uses it;
/// edits, saving and copying use `display.real`. Valid until something changes.
pub fn drawnPositions(app: *App) ?[]const Vec3 {
    const d = &(app.doc orelse return null);
    if (d.display.real.frame == null) return null;
    const t = app.blendTime();
    return d.display.positions(app.gpa, t, .{
        .prev = if (d.display.prev) |s| app.numberedAsShown(s) else false,
        .next2 = if (d.display.next2) |s| app.numberedAsShown(s) else false,
    });
}

/// The value of the internal coordinate that is selected, as drawn.
pub fn measured(app: *App) ?Edit {
    const p = app.drawnPositions() orelse return null;
    const sel = app.selected();
    return switch (sel.len) {
        2 => .{ .distance = cv.geometry.distance(p, sel[0], sel[1]) },
        3 => .{ .angle = cv.geometry.angle(p, sel[0], sel[1], sel[2]) },
        4 => .{ .dihedral = cv.geometry.dihedral(p, sel[0], sel[1], sel[2], sel[3]) },
        else => null,
    };
}

fn windowSize(app: *const App) [2]f32 {
    var w: c_int = 0;
    var h: c_int = 0;
    _ = c.SDL_GetWindowSize(app.window, &w, &h);
    return .{ @floatFromInt(@max(w, 1)), @floatFromInt(@max(h, 1)) };
}

const Target = union(enum) { atom: u32, bond: [2]u32 };
const Hit = struct { t: f32, target: Target };

/// The nearest atom or drawn bond under window point (x, y), if any.
fn hitAt(app: *App, x: f32, y: f32) ?Hit {
    const d = app.doc orelse return null;
    const f = d.display.real.frame orelse return null;
    const pos = app.drawnPositions() orelse return null;
    const ws = app.windowSize();
    const r = app.camera.ray(2 * x / ws[0] - 1, 1 - 2 * y / ws[1], ws[0] / ws[1]);
    var best: ?Hit = null;
    for (pos, f.numbers, 0..) |p, z, i| {
        const rad = app.style.atomRadius(z) * 1.1;
        const oc = r.origin - p;
        const b = cv.math.dot(oc, r.dir);
        const disc = b * b - (cv.math.dot(oc, oc) - rad * rad);
        if (disc < 0) continue;
        const t = -b - @sqrt(disc);
        if (t > 0 and (best == null or t < best.?.t)) best = .{ .t = t, .target = .{ .atom = @intCast(i) } };
    }
    // Bonds: closest approach between the ray and the bond segment.
    const grab = @max(app.style.bondRadius() * 1.6, 0.12);
    for (app.bonds()) |bd| {
        if (!Renderer.isDrawn(app.style, bd.character)) continue;
        const p0 = pos[bd.a];
        const e = pos[bd.b] - p0;
        const w0 = r.origin - p0;
        const bb = cv.math.dot(r.dir, e);
        const cc = cv.math.dot(e, e);
        const dd = cv.math.dot(r.dir, w0);
        const ee = cv.math.dot(e, w0);
        const denom = cc - bb * bb; // |dir| = 1
        if (denom < 1e-9) continue;
        const u = std.math.clamp((ee - bb * dd) / denom, 0, 1);
        const s = cv.math.dot(r.dir, p0 + e * cv.math.splat(u) - r.origin);
        if (s <= 0) continue;
        const gap = cv.math.length(r.origin + r.dir * cv.math.splat(s) - (p0 + e * cv.math.splat(u)));
        if (gap < grab and (best == null or s < best.?.t)) best = .{ .t = s, .target = .{ .bond = .{ bd.a, bd.b } } };
    }
    return best;
}

/// A click toggles the atom under the cursor, or clears the selection on
/// empty space. `clicks` is SDL's click count: a double click on an atom
/// centres the rotation pivot on it (without changing zoom); a double click on
/// a bond cuts or restores it.
pub fn clickAt(app: *App, x: f32, y: f32, clicks: u8) void {
    const h = app.hitAt(x, y) orelse return dispatch_mod.ui(app, .{ .clear_selection = .{} });
    switch (h.target) {
        .atom => |atom| if (clicks < 2) {
            var before = app.beginGesture() orelse return;
            defer app.endGesture(&before);
            app.toggleSelect(atom);
            app.echoSelection();
        } else if (clicks == 2) {
            if (app.drawnPositions()) |pos| if (atom < pos.len) app.focusPivot(pos[atom], app.seconds());
        },
        .bond => |pair| if (clicks == 2) dispatch_mod.ui(app, .{ .cut_bond = .{ .i = .fromZero(pair[0]), .j = .fromZero(pair[1]) } }),
    }
}

fn echoSelection(app: *App) void {
    const sel = app.picks.selection.items;
    if (sel.len == 0) return dispatch_mod.echo(app, .{ .clear_selection = .{} }, false);
    const ids = app.gpa.alloc(cv.commands.AtomId, sel.len) catch return;
    defer app.gpa.free(ids);
    for (sel, ids) |a, *dst| dst.* = .fromZero(a);
    dispatch_mod.echo(app, .{ .select = .{ .atoms = ids } }, false);
}

/// Maps world positions to window points for overlays.
pub const ScreenProjector = struct {
    m: cv.math.Mat4,
    w: f32,
    h: f32,
    /// Logical pixels per ImGui unit (for line thickness).
    scale: f32 = 1,

    pub fn toScreen(sp: ScreenProjector, p: Vec3) ?c.ImVec2_c {
        var clip: [4]f32 = undefined;
        for (0..4) |row| clip[row] = sp.m.m[0][row] * p[0] + sp.m.m[1][row] * p[1] + sp.m.m[2][row] * p[2] + sp.m.m[3][row];
        if (clip[3] <= 1e-6) return null;
        return .{ .x = (clip[0] / clip[3] + 1) * 0.5 * sp.w, .y = (1 - clip[1] / clip[3]) * 0.5 * sp.h };
    }
};

pub fn screenProjector(app: *const App) ScreenProjector {
    const ws = app.windowSize();
    const proj = app.camera.projection(ws[0] / ws[1], app.scene_radius);
    return .{ .m = proj.mul(app.camera.view()), .w = ws[0], .h = ws[1] };
}

pub fn bondCharacter(app: *App, a: u32, b: u32) ?f32 {
    for (app.bonds()) |bd| {
        if ((bd.a == a and bd.b == b) or (bd.a == b and bd.b == a)) return bd.character;
    }
    return null;
}

// ------------------------------------------------------------ fragment dragging

/// Camera axes in world space: right, up, and towards the viewer.
pub fn cameraAxes(app: *const App) [3]Vec3 {
    const rt = app.camera.rotation.toMat3().transpose();
    return .{ rt.column(0), rt.column(1), rt.column(2) };
}

/// Start an Alt-drag on the atom under (x, y). See drag.zig for the gestures.
fn beginDrag(app: *App, kind: drag_mod.Kind, x: f32, y: f32) void {
    app.beginDragInner(kind, x, y) catch |e| {
        // Dragging on doesn't turn the camera instead.
        app.aborted_button = app.drag_button;
        switch (e) {
            error.NotAnAtom => app.refuse("Drag an atom, not a bond", .{}),
            error.NotSelected => app.refuse("Drag one of the selected atoms to move the selection", .{}),
            error.NeedsOneBase => app.refuse("To twist, select a single atom and drag another: its branch turns about the line between them", .{}),
            else => app.fail("Can't move that: {t}", .{e}),
        }
    };
}

fn beginDragInner(app: *App, kind: drag_mod.Kind, x: f32, y: f32) !void {
    const h = app.hitAt(x, y) orelse return;
    const handle = switch (h.target) {
        .atom => |a| a,
        .bond => return error.NotAnAtom,
    };
    try app.startDrag(kind, handle);
}

/// A mouse button went down with Alt held.
fn altPress(app: *App, sdl_button: u8, shift: bool, x: f32, y: f32) void {
    const button: drag_mod.Button = switch (sdl_button) {
        c.SDL_BUTTON_LEFT => .left,
        c.SDL_BUTTON_MIDDLE => .middle,
        c.SDL_BUTTON_RIGHT => .right,
        else => return,
    };
    app.drag_button = sdl_button;
    const kind = drag_mod.gesture(button, shift) orelse {
        app.aborted_button = sdl_button;
        return app.refuse("With Alt, Shift only goes with the left button: it rotates", .{});
    };
    app.beginDrag(kind, x, y);
}

fn startDrag(app: *App, kind: drag_mod.Kind, handle: u32) !void {
    const gpa = app.gpa;
    // A refused gesture doesn't pause playback.
    try drag_mod.check(kind, app.selected(), handle);
    var edit = try app.beginEdit();
    errdefer edit.deinit();
    const f = edit.atoms;
    var graph = try app.drawnGraph();
    defer graph.deinit(gpa);
    const choice = try drag_mod.chooseGroup(gpa, graph, kind, app.selected(), handle);
    const pivot = choice.pivot;
    const group = choice.group;
    errdefer gpa.free(group);
    const start = try gpa.alloc(Vec3, group.len);
    errdefer gpa.free(start);
    var centroid: Vec3 = @splat(0);
    for (group, start) |i, *p| {
        p.* = f.positions[i];
        centroid += p.*;
    }
    centroid /= cv.math.splat(@floatFromInt(group.len));
    const center = if (pivot) |pv| f.positions[pv] else centroid;
    const v0 = f.positions[handle] - center;
    const axes = app.cameraAxes();

    edit.what = switch (kind) {
        .translate => .move,
        .twist => .twist,
        .rotate => .rotate,
    };
    app.drag_edit = edit;
    app.drag = .{
        .kind = kind,
        .pivot = pivot,
        .handle = handle,
        .group = group,
        .start = start,
        .center = center,
        .v0 = v0,
        .near_side = cv.math.dot(v0, axes[2]) >= 0,
    };
}

fn dragMotion(app: *App, x: f32, y: f32, dx: f32, dy: f32) void {
    const dr = &(app.drag orelse return);
    const edit = &app.drag_edit.?;
    const axes = app.cameraAxes();
    const ws = app.windowSize();
    switch (dr.kind) {
        .rotate => if (dr.pivot != null and cv.math.length2(dr.v0) > 1e-8) {
            // The grabbed atom follows the cursor on its sphere around the base atom.
            const r = app.camera.ray(2 * x / ws[0] - 1, 1 - 2 * y / ws[1], ws[0] / ws[1]);
            const p = drag_mod.spherePoint(r.origin, r.dir, dr.center, cv.math.length(dr.v0), dr.near_side);
            dr.rotation = cv.math.Quat.fromTo(dr.v0, p - dr.center);
        } else {
            // Trackball about the group centre, same feel as rotating the view.
            const k = 0.008;
            const q = cv.math.Quat.fromAxisAngle(axes[1], dx * k).mul(cv.math.Quat.fromAxisAngle(axes[0], dy * k));
            dr.rotation = q.mul(dr.rotation).normalized();
        },
        .twist => dr.twist -= dx * 0.008,
        .translate => {
            const r = app.camera.ray(0, 0, ws[0] / ws[1]);
            const depth = @max(cv.math.dot(dr.center + dr.offset - r.origin, r.dir), 0.1);
            const wpp = 2 * @tan(app.camera.fovy / 2) * depth / ws[1];
            dr.offset += axes[0] * cv.math.splat(dx * wpp) - axes[1] * cv.math.splat(dy * wpp);
        },
    }
    dr.moved = true;
    app.unlockRotation();
    dr.apply(edit.atoms.positions, axes[2]);
    app.showDragged(edit.atoms);
    if (app.console.log.verbose) echoDrag(app, dr.*, true);
}

fn echoDrag(app: *App, dr: drag_mod.Drag, verbose_step: bool) void {
    const atoms = app.gpa.alloc(cv.commands.AtomId, dr.group.len) catch return;
    defer app.gpa.free(atoms);
    for (dr.group, atoms) |idx, *dst| dst.* = cv.commands.AtomId.fromZero(idx);
    switch (dr.kind) {
        .translate => dispatch_mod.echo(app, .{ .move = .{
            .delta = .{ @floatCast(dr.offset[0]), @floatCast(dr.offset[1]), @floatCast(dr.offset[2]) },
            .atoms = atoms,
        } }, verbose_step),
        .twist => dispatch_mod.echo(app, .{ .twist = .{
            .degrees = std.math.radiansToDegrees(@as(f64, dr.twist)),
            .base = if (dr.pivot) |pv| cv.commands.AtomId.fromZero(pv) else null,
            .grabbed = cv.commands.AtomId.fromZero(dr.handle),
            .atoms = atoms,
        } }, verbose_step),
        .rotate => {
            var q = dr.rotation.normalized();
            if (q.w < 0) {
                q.x = -q.x;
                q.y = -q.y;
                q.z = -q.z;
                q.w = -q.w;
            }
            const sin_half = @sqrt(@as(f64, q.x) * q.x + @as(f64, q.y) * q.y + @as(f64, q.z) * q.z);
            if (sin_half <= 1e-6) return;
            const degrees = std.math.radiansToDegrees(2.0 * std.math.atan2(sin_half, @as(f64, q.w)));
            dispatch_mod.echo(app, .{ .rotate = .{
                .axis = .{ @as(f64, q.x) / sin_half, @as(f64, q.y) / sin_half, @as(f64, q.z) / sin_half },
                .degrees = degrees,
                .pivot = .{ @floatCast(dr.center[0]), @floatCast(dr.center[1]), @floatCast(dr.center[2]) },
                .atoms = atoms,
            } }, verbose_step);
        },
    }
}

/// Show the dragged frame with the positions of these atoms. Whatever puts
/// another frame on screen, or changes this one, ends the drag first.
fn showDragged(app: *App, atoms: Frame) void {
    const d = &app.doc.?;
    std.debug.assert(d.display.real.index == app.drag_edit.?.index);
    d.display.real.move(atoms.positions);
}

/// Finish (commit = true: keep as one geometry step) or cancel the drag.
fn endDrag(app: *App, commit: bool) void {
    var dr = app.drag orelse return;
    defer dr.deinit(app.gpa);
    var edit = app.drag_edit.?;
    defer edit.deinit();
    // Back as they were, unless committed below.
    if (dr.moved) app.showDragged(edit.before());
    app.drag = null;
    app.drag_edit = null;
    if (!commit) app.aborted_button = app.drag_button;
    if (commit and dr.moved) {
        // Whether it changed anything is seen, and isn't said (D17).
        const changed = app.commitEdit(&edit) catch |e| return app.fail("Move failed: {t}", .{e});
        if (changed) echoDrag(app, dr, false);
    }
}

/// Shown in the measurement bar while dragging.
pub fn dragHint(app: *const App, buf: []u8) ?[]const u8 {
    const dr = app.drag orelse return null;
    const f = app.doc.?.display.real.frame.?;
    const verb = switch (dr.kind) {
        .rotate => "Rotating",
        .twist => "Twisting",
        .translate => "Moving",
    };
    const n = dr.group.len;
    if (dr.pivot) |pv| return std.fmt.bufPrint(buf, "{s} {d} atom{s} about {s}{d}  (release to apply, Esc cancels)", .{
        verb, n, if (n == 1) "" else "s", cv.elements.symbol(f.numbers[pv]), pv + 1,
    }) catch null;
    return std.fmt.bufPrint(buf, "{s} {d} atom{s}  (release to apply, Esc cancels)", .{ verb, n, if (n == 1) "" else "s" }) catch null;
}

// ------------------------------------------------------------ editing

pub const Edit = union(enum) {
    /// Å
    distance: f64,
    /// radians
    angle: f64,
    /// radians
    dihedral: f64,
};

/// Change the selected internal coordinate of the current frame.
pub fn applyEdit(app: *App, edit: Edit) void {
    const sel = app.selected();
    switch (edit) {
        .distance => |v| if (sel.len == 2) dispatch_mod.ui(app, .{ .set_distance = .{
            .i = cv.commands.AtomId.fromZero(sel[0]),
            .j = cv.commands.AtomId.fromZero(sel[1]),
            .value = v,
        } }),
        .angle => |v| if (sel.len == 3) dispatch_mod.ui(app, .{ .set_angle = .{
            .i = cv.commands.AtomId.fromZero(sel[0]),
            .j = cv.commands.AtomId.fromZero(sel[1]),
            .k = cv.commands.AtomId.fromZero(sel[2]),
            .value = std.math.radiansToDegrees(v),
        } }),
        .dihedral => |v| if (sel.len == 4) dispatch_mod.ui(app, .{ .set_dihedral = .{
            .i = cv.commands.AtomId.fromZero(sel[0]),
            .j = cv.commands.AtomId.fromZero(sel[1]),
            .k = cv.commands.AtomId.fromZero(sel[2]),
            .l = cv.commands.AtomId.fromZero(sel[3]),
            .value = std.math.radiansToDegrees(v),
        } }),
    }
}

/// Get ready to change or save the shown frame: abort a drag, and pause playback on
/// the step it plays from.
fn stopForEdit(app: *App) void {
    const d = &(app.doc orelse return);
    app.endDrag(false);
    const was_playing = app.playing;
    app.playing = false;
    // Never a step that is still loading.
    if (was_playing and d.display.real.frame != null) app.moveTo(d.display.real.index);
    // The edit may unlock, and the frame it is on should be in place by then.
    app.followRotationLock();
}

/// Every transaction on the shown frame starts here.
pub fn beginEdit(app: *App) !cv.edit.Transaction {
    app.stopForEdit();
    const d = &(app.doc orelse return error.NoDocument);
    return app.session.begin(d.display.real.index, d.display.real.frame orelse return error.NoDocument);
}

/// Commit an edit of the shown frame and show it. On error the frame is as it
/// was.
pub fn commitEdit(app: *App, edit: *cv.edit.Transaction) !bool {
    return app.commitKeeping(edit, null);
}

/// `commitEdit` of an edit that renumbers atoms, and then selects `selection`.
fn commitRenumbering(app: *App, edit: *cv.edit.Transaction, selection: []const u32) !bool {
    try app.picks.selection.ensureTotalCapacity(app.gpa, selection.len);
    var kept: ?cv.picks.Kept = if (app.session.selection_steps) try app.picks.keep(app.gpa, selection) else null;
    errdefer if (kept) |*k| k.deinit(app.gpa);
    if (!try app.commitKeeping(edit, kept)) {
        if (kept) |*k| k.deinit(app.gpa);
        return false;
    }
    app.picks.selection.clearRetainingCapacity();
    app.picks.selection.appendSliceAssumeCapacity(selection);
    return true;
}

fn commitKeeping(app: *App, edit: *cv.edit.Transaction, kept: ?cv.picks.Kept) !bool {
    const d = &(app.doc orelse return error.NoDocument);
    std.debug.assert(d.display.real.index == edit.index);
    // Nothing may fail after the commit.
    try edit.dropEnergy();
    var show = try edit.atoms.clone(app.gpa);
    errdefer show.deinit(app.gpa);
    if (!try edit.commitKeeping(kept)) {
        show.deinit(app.gpa);
        return false;
    }
    app.unlockRotation();
    app.showChanged(edit.index, show);
    find_mod.onFrameEdited(app, edit.index);
    computed_mod.reevaluateFrame(app, edit.index);
    return true;
}

/// Frame `index` now has the atoms in `frame` (takes ownership).
fn showChanged(app: *App, index: usize, frame: Frame) void {
    const d = &app.doc.?;
    d.display.forget(app.gpa, index);
    var new = frame;
    if (d.display.real.index != index) return new.deinit(app.gpa);
    d.display.real.show(app.gpa, index, new);
    app.followDisplay();
}

/// What has atom numbers in it follows the shown frame at once: the picks, and
/// the diff.
fn followDisplay(app: *App) void {
    const d = &app.doc.?;
    app.picks.follow(app.gpa, d.display.real.index, app.numberingOf(d.display.real.index, d.display.real.frame.?));
    app.updateDiff();
}

/// Show a change made to frame `index` by undo, redo or revert.
fn showSessionChange(app: *App, index: usize) void {
    const d = &app.doc.?;
    if (app.takeFrame(index)) |f| {
        app.showChanged(index, f);
    } else if (d.display.real.index == index) {
        // Out of memory: `update` tries again.
        d.display.real.hide(app.gpa);
    }
    computed_mod.reevaluateFrame(app, index);
    find_mod.onFrameEdited(app, index);
}

/// Delete the selected atoms from the current frame (undoable), returning a typed
/// error after posting UI feedback when the deletion is refused or fails.
pub fn deleteSelection(app: *App) !void {
    app.deleteSelectionInner() catch |e| {
        if (e != error.NothingSelected and e != error.CannotDeleteAll) {
            app.fail("Delete failed: {t}", .{e});
        }
        return e;
    };
}

fn deleteSelectionInner(app: *App) !void {
    const gpa = app.gpa;
    app.endDrag(false);
    if (app.selected().len == 0) {
        app.refuse("Select atoms to delete", .{});
        return error.NothingSelected;
    }
    var edit = try app.beginEdit();
    defer edit.deinit();
    const sel = app.selected();
    const n = sel.len;
    if (n >= edit.atoms.len()) {
        app.refuse("Can't delete every atom", .{});
        return error.CannotDeleteAll;
    }

    const remove = try gpa.alloc(bool, edit.atoms.len());
    defer gpa.free(remove);
    @memset(remove, false);
    for (sel) |i| remove[i] = true;
    try edit.delete(remove);
    if (!try app.commitRenumbering(&edit, &.{})) unreachable; // atoms were removed
    app.inform("Deleted {d} atom{s} (Ctrl+Z undoes)", .{ n, if (n == 1) "" else "s" });
}

pub fn undo(app: *App) void {
    app.endDrag(false);
    const crossed = app.session.undo(&app.picks) catch |e| return app.fail("Undo failed: {t}", .{e});
    switch (crossed orelse return) {
        .selection => app.inform("Undid a change of selection or cuts", .{}),
        .geometry => |g| {
            app.jumpToChange(g.index, g.kept, g.side);
            app.inform("Undid the last change to frame {d}", .{g.index + 1});
        },
    }
}

pub fn redo(app: *App) void {
    app.endDrag(false);
    const crossed = app.session.redo(&app.picks) catch |e| return app.fail("Redo failed: {t}", .{e});
    switch (crossed orelse return) {
        .selection => app.inform("Redid a change of selection or cuts", .{}),
        .geometry => |g| {
            app.jumpToChange(g.index, g.kept, g.side);
            app.inform("Redid the change to frame {d}", .{g.index + 1});
        },
    }
}

/// Show what undo or redo did to frame `index`, going there, and the picks
/// that go with it.
fn jumpToChange(app: *App, index: usize, kept: ?cv.picks.Kept, side: cv.picks.Side) void {
    const d = &app.doc.?;
    app.playing = false;
    if (d.display.real.index == index) {
        // In place, as it was, before it changes and unlocks.
        app.interp_t = 0;
        app.followRotationLock();
        app.unlockRotation();
    }
    app.showSessionChange(index);
    if (d.current != index) app.setFrame(index) else app.interp_t = 0;
    app.pullFrame(); // the session has its atoms
    app.followRotationLock(); // if it is another frame
    app.unlockRotation();
    if (d.display.real.frame == null or d.display.real.index != index) return;
    if (kept) |k| app.picks.restore(app.gpa, k, side);
}

pub fn canUndo(app: *const App) bool {
    return app.session.canUndo(&app.picks);
}

pub fn canRedo(app: *const App) bool {
    return app.session.canRedo(&app.picks);
}

pub const HistoryKey = enum { undo, redo };

/// Which of undo and redo a key pressed with Ctrl means.
pub fn historyKey(key: c.SDL_Keycode, mod: c.SDL_Keymod) ?HistoryKey {
    return switch (key) {
        c.SDLK_Z => if ((mod & c.SDL_KMOD_SHIFT) != 0) .redo else .undo,
        c.SDLK_Y => .redo,
        else => null,
    };
}

/// Make the shown frame its file frame again (one geometry step).
pub fn revertFrame(app: *App) void {
    const d = &(app.doc orelse return);
    app.endDrag(false);
    if (!app.session.isEdited(d.display.real.index)) return;
    app.playing = false;
    app.revertShown() catch |e| return app.fail("Revert failed: {t}", .{e});
    app.interp_t = 0;
    app.followRotationLock();
    app.unlockRotation();
    app.showSessionChange(d.display.real.index);
    // The frame asked for may be another one that can't be read.
    app.moveTo(d.display.real.index);
    app.inform("Reverted frame {d} to the file (Ctrl+Z undoes)", .{d.display.real.index + 1});
}

/// The shown frame, which is edited, to its file frame in the session.
fn revertShown(app: *App) !void {
    const index = app.doc.?.display.real.index;
    const renumbers = app.session.origins(index) != null;
    var kept: ?cv.picks.Kept = if (renumbers and app.session.selection_steps) try app.picks.keep(app.gpa, null) else null;
    errdefer if (kept) |*k| k.deinit(app.gpa);
    if (!try app.session.revert(index, kept)) unreachable; // it is edited
}

/// Save the shown frame.
pub fn saveDialog(app: *App) void {
    // So that the frame the dialog names is the one that is saved.
    app.stopForEdit();
    const d = app.doc orelse return;
    if (d.display.real.frame == null) return;
    app.saveDialogFor(.{ .frame = d.display.real.index });
}

fn clearSaveDialogMatches(app: *App) void {
    if (app.save_dialog_matches) |old| {
        app.gpa.free(old);
        app.save_dialog_matches = null;
    }
    if (app.save_what.what == .matches) app.save_what.what = .all;
}

fn captureSaveWhat(app: *App, what: cv.saving.What, order: [2]cv.saving.Format) bool {
    app.clearSaveDialogMatches();
    const stored_what: cv.saving.What = switch (what) {
        .matches => |indices| blk: {
            if (indices.len == 0) {
                app.refuse("No matching frames to save", .{});
                return false;
            }
            const owned = app.gpa.dupe(usize, indices) catch {
                app.fail("Could not prepare matching frames to save: OutOfMemory", .{});
                return false;
            };
            app.save_dialog_matches = owned;
            break :blk .{ .matches = owned };
        },
        else => what,
    };
    app.save_what = .{ .what = stored_what, .document = app.documents_opened, .filter_formats = order };
    return true;
}

pub fn saveDialogFor(app: *App, what: cv.saving.What) void {
    const d = app.doc orelse return;
    app.endDrag(false);
    if (app.saving != null) return app.refuse("Already saving; Esc stops it", .{});
    // One dialog at a time: its answer is for `save_what`.
    if (app.save_dialog_open.swap(true, .acq_rel)) return app.refuse("A save dialog is already open", .{});
    const order = cv.saving.Format.dialogOrder(d.format);
    const filters = [2]c.SDL_DialogFileFilter{
        .{ .name = order[0].label(), .pattern = order[0].extension() },
        .{ .name = order[1].label(), .pattern = order[1].extension() },
    };
    const ext = order[0].extension();
    if (!app.captureSaveWhat(what, order)) {
        app.save_dialog_open.store(false, .release);
        return;
    }
    // Suggest <name>_frameN.<ext> next to the source file.
    var buf: [4096]u8 = undefined;
    const stem = std.fs.path.stem(d.path);
    const dir = std.fs.path.dirname(d.path) orelse ".";
    const suggestion = switch (what) {
        .frame => |i| ui.printZ(&buf, "{s}/{s}_frame{d}.{s}", .{ dir, stem, i + 1, ext }),
        .unsaved => ui.printZ(&buf, "{s}/{s}_edited.{s}", .{ dir, stem, ext }),
        .all => ui.printZ(&buf, "{s}/{s}_all.{s}", .{ dir, stem, ext }),
        .range => |r| ui.printZ(&buf, "{s}/{s}_frames{d}-{d}.{s}", .{ dir, stem, r[0] + 1, r[1] + 1, ext }),
        .matches => ui.printZ(&buf, "{s}/{s}_matches.{s}", .{ dir, stem, ext }),
    } catch null;
    c.SDL_ShowSaveFileDialog(saveCallback, app, app.window, &filters, filters.len, if (suggestion) |s| s.ptr else null);
}

fn saveCallback(userdata: ?*anyopaque, filelist: [*c]const [*c]const u8, filter: c_int) callconv(.c) void {
    const app: *App = @ptrCast(@alignCast(userdata));
    // Cancelled, or no answer that can be used. Otherwise it counts as open
    // until `finishSaveDialog` has taken the answer.
    if (filelist == null or filelist[0] == null) return app.save_dialog_open.store(false, .release);
    const p = std.mem.span(filelist[0]);
    if (p.len >= app.save_path.len) return app.save_dialog_open.store(false, .release);
    @memcpy(app.save_path[0..p.len], p);
    app.save_path[p.len] = 0;
    app.save_filter.store(@intCast(filter), .release);
    app.save_ready.store(true, .release);
}

fn finishSaveDialog(app: *App) void {
    if (!app.save_ready.load(.acquire)) return;
    defer app.clearSaveDialogMatches();
    const p = std.mem.sliceTo(&app.save_path, 0);
    const filter = app.save_filter.load(.acquire);
    var copy: [4096]u8 = undefined;
    @memcpy(copy[0..p.len], p);
    app.save_ready.store(false, .release);
    app.save_dialog_open.store(false, .release);
    // Another file may have been opened meanwhile.
    if (app.save_what.document == app.documents_opened) {
        const path = copy[0..p.len];
        const fmt = cv.saving.resolveDialog(path, filter, app.save_what.filter_formats);
        app.startSavingWith(app.save_what.what, path, fmt, null) catch {};
        if (app.saving != null) {
            const cmd: cv.commands.Command = switch (app.save_what.what) {
                .frame => |idx| .{ .save = .{ .path = path, .what = .frame, .frame = .fromZero(idx) } },
                .unsaved => .{ .save = .{ .path = path, .what = .unsaved } },
                .all => .{ .save = .{ .path = path, .what = .all } },
                .range => |r| .{ .save = .{ .path = path, .what = .range, .range = .{ .fromZero(r[0]), .fromZero(r[1]) } } },
                .matches => .{ .save = .{ .path = path, .what = .matches } },
            };
            dispatch_mod.echo(app, cmd, false);
        }
    }
}

/// Write the shown frame (including edits) as XYZ or ASE .traj, waiting for completion.
pub fn saveFrame(app: *App, path: []const u8) void {
    const d = app.doc orelse return;
    app.startSaving(.{ .frame = d.display.real.index }, path);
    app.waitSaving();
}

pub fn startSaving(app: *App, what: cv.saving.What, path: []const u8) void {
    app.startSavingWith(what, path, cv.saving.formatForPath(path, .xyz), null) catch {};
}

pub fn startSavingWith(
    app: *App,
    what: cv.saving.What,
    path: []const u8,
    format: cv.saving.Format,
    signal: ?*cv.Signal,
) !void {
    const d = app.doc orelse return error.NoDocument;
    if (app.saving != null) {
        app.refuse("Already saving; Esc stops it", .{});
        return error.AlreadySaving;
    }
    app.save_cancelled = false;
    app.last_save_error = null;
    const opts: cv.saving.Options = .{
        .format = format,
        .energy_scale = cv.saving.energyScale(d.format, format),
        .signal = signal,
        .wake_fn = if (app.console.use_sdl_wake) console_mod.wakeSdl else null,
    };
    app.saving = cv.saving.Saving.startWith(app.gpa, app.io, d.source, &app.session, what, path, opts) catch |e| {
        app.fail("Could not save {s}: {t}", .{ std.fs.path.basename(path), e });
        return e;
    };
}

/// Give up on what is being saved. The edits in it stay unsaved.
fn stopSaving(app: *App) void {
    const s = app.saving orelse return;
    s.deinit();
    app.saving = null;
}

/// Abort an in-progress save due to Esc or Console Stop, recording cancellation for scripts.
pub fn stopSavingCancelled(app: *App) void {
    if (app.saving != null) app.save_cancelled = true;
    app.stopSaving();
}

/// Non-blocking check for the UI loop: collect and commit a completed background save.
pub fn pollSaving(app: *App) void {
    const s = app.saving orelse return;
    const res = s.collect() orelse return;
    app.finishSavingResult(s, res);
}

/// Block until an active background save finishes and commit its result on this thread.
pub fn waitSaving(app: *App) void {
    const s = app.saving orelse return;
    const res = s.wait();
    app.finishSavingResult(s, res);
}

fn finishSavingResult(app: *App, s: *cv.saving.Saving, raw: cv.saving.Result) void {
    var res = raw;
    defer res.deinit(app.gpa);
    const name = std.fs.path.basename(s.path);
    switch (res) {
        .ok => |ok| {
            app.last_save_error = null;
            cv.saving.Saving.applySaved(&app.session, ok.written);
            if (ok.skipped > 0) {
                app.fail("Saved {s} without {d} unreadable frame{s}", .{ name, ok.skipped, if (ok.skipped == 1) "" else "s" });
            } else {
                app.inform("Saved {s}", .{name});
            }
        },
        .cancelled => {
            app.save_cancelled = true;
            if (app.leaving != null) app.leave_outcome = .cancelled;
            app.clearLeaving();
        },
        .failed => |e| {
            app.last_save_error = e;
            app.fail("Could not save {s}: {t}", .{ name, e });
            if (app.leaving != null) app.leave_outcome = .{ .failed = e };
            app.clearLeaving(); // it may have been waiting for this
        },
    }
    app.stopSaving();
}

/// Shown in the bar while saving takes more than a moment.
pub fn savingHint(app: *const App, buf: []u8) ?[]const u8 {
    const s = app.saving orelse return null;
    return std.fmt.bufPrint(buf, "Saving {d} of {d} frames  (Esc stops)", .{ s.progress(), s.total }) catch null;
}

// ------------------------------------------------------------ leaving

pub const LeaveOutcome = union(enum) {
    none,
    completed,
    cancelled,
    failed: anyerror,
};

/// Something that discards the edits of the open file.
pub const Leaving = union(enum) {
    quit,
    close,
    /// Opens that file.
    open: struct { buf: [4096]u8, len: usize, offer_data: ?bool = null },
    /// Pastes as a new structure from clipboard.
    paste,
    /// Pastes explicit text as a new structure (from Python `cv.paste(..., as_new=True)`).
    paste_text: []u8,
    /// Reads the file and its data again.
    reload,
};

/// Arrange for `sig` to fire once the active `Leaving` modal/save finishes or cancels.
pub fn watchLeaving(app: *App, sig: *cv.Signal) void {
    app.fireLeaveSignal();
    if (app.leaving == null) {
        sig.fire(app.io);
        return;
    }
    app.leave_signal = sig.acquire();
}

fn fireLeaveSignal(app: *App) void {
    const sig = app.leave_signal orelse return;
    app.leave_signal = null;
    sig.fire(app.io);
    sig.release(app.gpa);
    if (app.console.use_sdl_wake) console_mod.wakeSdl(null);
}

pub fn clearLeaving(app: *App) void {
    const old = app.leaving orelse {
        app.fireLeaveSignal();
        return;
    };
    app.leaving = null;
    if (old == .paste_text) app.gpa.free(old.paste_text);
    if (app.leave_outcome == .none) app.leave_outcome = .cancelled;
    app.fireLeaveSignal();
}

/// Do that, after asking if there are unsaved edits or a save isn't finished.
/// While a question is up, the last one asked for counts.
pub fn leave(app: *App, to: Leaving) void {
    app.endDrag(false);
    app.clearLeaving();
    app.leave_outcome = .none;
    app.leaving = to;
    if (!app.session.anyUnsaved() and app.saving == null) app.leaveNow();
}

pub fn leaveToOpen(app: *App, path: []const u8) void {
    app.leaveToOpenWith(path, null);
}

pub fn leaveToOpenWith(app: *App, path: []const u8, offer_data: ?bool) void {
    var to: Leaving = .{ .open = .{ .buf = undefined, .len = path.len, .offer_data = offer_data } };
    if (path.len > to.open.buf.len) {
        app.leave_outcome = .{ .failed = error.NameTooLong };
        return app.fail("Could not open {s}: the path is too long", .{std.fs.path.basename(path)});
    }
    @memcpy(to.open.buf[0..path.len], path);
    app.leave(to);
}

pub fn leaveToPaste(app: *App, text: []const u8) void {
    const owned = app.gpa.dupe(u8, text) catch {
        app.leave_outcome = .{ .failed = error.OutOfMemory };
        return app.fail("Paste failed: OutOfMemory", .{});
    };
    app.leave(.{ .paste_text = owned });
}

/// Esc while the question is up: stops a save if there is one, else cancels.
fn leaveEsc(app: *App) void {
    if (app.saving != null) {
        app.stopSavingCancelled();
        // With nothing left to ask, going on would look like leaving by Esc.
        if (app.session.anyUnsaved()) return;
    }
    app.clearLeaving();
}

/// Without asking.
fn leaveNow(app: *App) void {
    const to = app.leaving orelse return;
    app.leaving = null;
    const from_script = app.leave_signal != null;
    defer app.fireLeaveSignal();
    switch (to) {
        .quit => {
            app.quit_requested = true;
            app.leave_outcome = .completed;
        },
        .close => {
            app.closeDocument();
            app.leave_outcome = .completed;
            if (!from_script) dispatch_mod.echo(app, .{ .close = .{} }, false);
        },
        .open => |op| {
            const p = op.buf[0..op.len];
            app.openFileAs(p) catch |e| {
                app.leave_outcome = .{ .failed = e };
                return;
            };
            recall_mod.openedWith(app, op.offer_data);
            app.leave_outcome = .completed;
            if (!from_script and app.doc != null) dispatch_mod.echo(app, .{ .open = .{ .path = p, .offer_data = op.offer_data } }, false);
        },
        .paste => {
            app.pasteXyz(true);
            app.leave_outcome = .completed;
        },
        .paste_text => |text| {
            defer app.gpa.free(text);
            var opened = cv.source.openBytes(app.gpa, text) catch |e| {
                app.leave_outcome = .{ .failed = e };
                return app.fail("Paste failed: {t}", .{e});
            };
            app.install(opened, "script.xyz") catch |e| {
                opened.source.deinit(app.io, app.gpa);
                app.leave_outcome = .{ .failed = e };
                return app.fail("Paste failed: {t}", .{e});
            };
            app.leave_outcome = .completed;
        },
        .reload => {
            recall_mod.reload(app) catch |e| {
                app.leave_outcome = .{ .failed = e };
                return;
            };
            app.leave_outcome = .completed;
            if (!from_script) dispatch_mod.echo(app, .{ .reload = .{} }, false);
        },
    }
}

/// The question, in the middle: everything else would discard the edits.
fn leaveQuestion(app: *App) void {
    const title = "Not saved yet";
    const open = c.igIsPopupOpen_Str(title, 0);
    if (app.leaving == null and !open) return;
    if (!open) _ = c.igOpenPopup_Str(title, 0);
    const vp = c.igGetMainViewport();
    c.igSetNextWindowPos(ui.v2(vp.*.Pos.x + vp.*.Size.x / 2, vp.*.Pos.y + vp.*.Size.y / 2), c.ImGuiCond_Always, ui.v2(0.5, 0.5));
    if (!c.igBeginPopupModal(title, null, c.ImGuiWindowFlags_AlwaysAutoResize | c.ImGuiWindowFlags_NoSavedSettings)) return;
    defer c.igEndPopup();
    // Cancelled with Esc.
    if (app.leaving == null) return c.igCloseCurrentPopup();
    const list = app.session.unsaved(app.gpa) catch return;
    defer app.gpa.free(list);
    // All saved meanwhile: go on.
    if (list.len == 0 and app.saving == null) {
        c.igCloseCurrentPopup();
        return app.leaveNow();
    }
    const fs = c.igGetFontSize();
    var buf: [96]u8 = undefined;
    if (list.len > 0) {
        ui.text("{d} frame{s} with edits that aren't saved", .{ list.len, if (list.len == 1) "" else "s" });
        const rows: f32 = @floatFromInt(@min(list.len, 8));
        if (c.igBeginChild_Str("##unsaved", ui.v2(fs * 24, rows * c.igGetFrameHeightWithSpacing() + fs), c.ImGuiChildFlags_Borders, 0)) {
            for (list) |index| {
                c.igPushID_Int(@intCast(index));
                defer c.igPopID();
                c.igAlignTextToFramePadding();
                ui.text("Frame {d}", .{index + 1});
                c.igSameLine(fs * 9, 0);
                if (c.igSmallButton("Save as...")) app.saveDialogFor(.{ .frame = index });
            }
        }
        c.igEndChild();
        if (list.len > 1) {
            const label = ui.printZ(&buf, "Save the {d} edited frames...###edited", .{list.len}) catch "Save the edited frames...###edited";
            if (c.igButton(label.ptr, ui.v2(0, 0))) app.saveDialogFor(.unsaved);
            ui.tooltip("Only these frames, in one file.");
        }
        if (app.doc.?.frameCount() > 1) {
            if (list.len > 1) c.igSameLine(0, -1);
            if (c.igButton("Save the whole trajectory...", ui.v2(0, 0))) app.saveDialogFor(.all);
            ui.tooltip("Every frame of the file, with the edits, in one file.");
        }
    }
    if (app.savingHint(&buf)) |hint| ui.text("{s}", .{hint});
    // Problems are said here, too: the bar may be out of sight.
    if (app.messages.current(app.seconds())) |m| if (m.kind != .info) ui.textWrapped("{s}", .{m.text()});
    const discard: [:0]const u8 = if (list.len == 0) "Stop saving" else if (list.len > 1) "Discard all" else "Discard";
    if (c.igButton(discard.ptr, ui.v2(0, 0))) {
        c.igCloseCurrentPopup();
        return app.leaveNow();
    }
    c.igSameLine(0, -1);
    if (c.igButton("Cancel", ui.v2(0, 0))) {
        c.igCloseCurrentPopup();
        app.clearLeaving();
    }
}

// ------------------------------------------------------------ UI

/// Window placement condition: re-place panels when the UI scale changes.
pub fn layoutCond(app: *App) c_int {
    return if (c.igGetFontSize() != app.layout_font_size) c.ImGuiCond_Always else c.ImGuiCond_FirstUseEver;
}

pub fn drawUi(app: *App) void {
    app.covered_len = 0;
    defer app.layout_font_size = c.igGetFontSize();
    app.updateHover();
    measure.atomLabels(app);
    measure.overlay(app);
    measure.hoverOutline(app);
    measure.pivotCue(app);
    app.drawLasso();
    app.menuBar();
    plot_mod.applyDrag(app);
    const timeline_h = timeline_mod.height(app);
    timeline_mod.draw(app, timeline_h);
    app.timeline.wheel = .{};
    if (app.show_inspector) app.inspector(timeline_h);
    if (app.show_diff) app.diffPanel();
    if (app.data.show_panel) data_mod.panel(app, timeline_h);
    find_mod.draw(app, timeline_h);
    console_mod.draw(app, timeline_h);
    if (app.show_help) app.helpWindow();
    if (app.show_frame_times) app.frameTimes();
    if (app.doc == null) app.emptyView(timeline_h);
    app.leaveQuestion();
    app.rememberLooks(c.igIsAnyItemActive());
}

/// "Undo move (frame 12)", with an id that doesn't change with it.
fn historyLabel(buf: []u8, comptime verb: []const u8, step: ?cv.edit.EditSession.Upcoming) [*:0]const u8 {
    const label = switch (step orelse return verb ++ "###" ++ verb) {
        .geometry => |g| ui.printZ(buf, verb ++ " {t} (frame {d})###" ++ verb, .{ g.what, g.index + 1 }),
        .selection => return verb ++ " selection or cut###" ++ verb,
    } catch return verb ++ "###" ++ verb;
    return label.ptr;
}

fn menuBar(app: *App) void {
    if (!c.igBeginMainMenuBar()) return;
    defer c.igEndMainMenuBar();
    app.cover();
    if (c.igBeginMenu("File", true)) {
        if (c.igMenuItem_Bool("New window", "Ctrl+Shift+N", false, true)) app.newWindow();
        if (c.igMenuItem_Bool("Open...", "Ctrl+O", false, true)) app.openDialog();
        const has_frame = app.doc != null and app.doc.?.display.real.frame != null;
        if (c.igMenuItem_Bool("Save frame...", "Ctrl+S", false, has_frame)) app.saveDialog();
        if (c.igMenuItem_Bool("Save edited frames...", null, false, app.session.anyUnsaved())) app.saveDialogFor(.unsaved);
        ui.tooltip("Only the frames with edits that aren't saved yet, in one file.");
        if (c.igMenuItem_Bool("Save trajectory...", null, false, has_frame and app.doc.?.frameCount() > 1)) app.saveDialogFor(.all);
        ui.tooltip("Every frame, with its edits.");
        const range = plot_mod.markedRange(app);
        if (c.igMenuItem_Bool("Save range...", null, false, range != null)) app.saveDialogFor(.{ .range = range.? });
        ui.tooltip("The frames marked on the timeline with Shift+drag, with their edits.");
        const can_save_matches = app.doc != null and app.find.matchCount() > 0 and !app.find.isScanning();
        if (c.igMenuItem_Bool("Save matching frames...", null, false, can_save_matches)) app.saveDialogFor(.{ .matches = app.find.matches.items() });
        ui.tooltip("Only the frames matching the active Find filter, with their edits.");
        if (c.igMenuItem_Bool("Attach data...", null, false, app.doc != null)) data_mod.fileDialog(app);
        if (c.igMenuItem_Bool("Reload", "F5", false, app.doc != null and app.doc.?.remembered_as != null)) app.leave(.reload);
        ui.tooltip("Read the file and its data again, keeping the lanes, positions and axis.");
        if (c.igMenuItem_Bool("Close", null, false, app.doc != null)) app.leave(.close);
        c.igSeparator();
        if (c.igMenuItem_Bool("Quit", "Ctrl+Q", false, true)) app.leave(.quit);
        c.igEndMenu();
    }
    if (c.igBeginMenu("Edit", true)) {
        var label_buf: [64]u8 = undefined;
        const undo_step = app.session.upcoming(&app.picks, .before);
        if (c.igMenuItem_Bool(historyLabel(&label_buf, "Undo", undo_step), "Ctrl+Z", false, undo_step != null)) dispatch_mod.ui(app, .{ .undo = .{} });
        const redo_step = app.session.upcoming(&app.picks, .after);
        if (c.igMenuItem_Bool(historyLabel(&label_buf, "Redo", redo_step), "Ctrl+Shift+Z", false, redo_step != null)) dispatch_mod.ui(app, .{ .redo = .{} });
        const edited = if (app.doc) |d| app.session.isEdited(d.display.real.index) else false;
        if (c.igMenuItem_Bool("Delete selected atoms", "Del", false, app.picks.selection.items.len > 0)) dispatch_mod.ui(app, .{ .delete = .{} });
        if (c.igMenuItem_Bool("Revert frame to file", null, false, edited)) dispatch_mod.ui(app, .{ .revert_frame = .{} });
        c.igSeparator();
        if (c.igMenuItem_Bool("Restore all cut bonds", null, false, app.picks.cuts.count() > 0)) dispatch_mod.ui(app, .{ .restore_cuts = .{} });
        c.igSeparator();
        if (c.igMenuItem_Bool("Copy as XYZ", "Ctrl+C", false, app.doc != null)) app.copyXyz();
        if (c.igMenuItem_Bool("Paste XYZ as fragment", "Ctrl+V", false, true)) app.pasteXyz(false);
        if (c.igMenuItem_Bool("Paste XYZ as new structure", "Ctrl+Shift+V", false, true)) app.leave(.paste);
        c.igSeparator();
        if (c.igMenuItem_Bool("Select molecule / all", "Ctrl+A", false, app.doc != null)) dispatch_mod.expandSelection(app);
        if (c.igMenuItem_Bool("Clear selection", "Esc", false, app.picks.selection.items.len > 0)) dispatch_mod.ui(app, .{ .clear_selection = .{} });
        c.igEndMenu();
    }
    if (c.igBeginMenu("View", true)) {
        _ = c.igMenuItem_BoolPtr("Inspector", null, &app.show_inspector, true);
        _ = c.igMenuItem_BoolPtr("Diff", null, &app.show_diff, true);
        if (c.igMenuItem_Bool("Find", "Ctrl+F", app.find.show, true)) find_mod.togglePanel(app);
        _ = c.igMenuItem_BoolPtr("Console", "`", &app.console.show, true);
        const has_cell = if (app.doc) |d| (if (d.display.real.frame) |f| f.cell != null else false) else false;
        var show_cell = app.style.show_cell;
        if (c.igMenuItem_BoolPtr("Unit cell box", null, &show_cell, has_cell)) {
            dispatch_mod.ui(app, .{ .unit_cell = .{ .on = show_cell } });
        }
        if (c.igIsItemHovered(c.ImGuiHoveredFlags_AllowWhenDisabled)) {
            const why: [:0]const u8 = if (has_cell) "Draw the periodic box that repeats to fill space." else "This frame has no unit cell.";
            _ = c.igSetTooltip("%s", why.ptr);
        }
        var atom_nums = app.show_atom_numbers;
        if (c.igMenuItem_BoolPtr("Atom numbers", "N", &atom_nums, true)) {
            dispatch_mod.ui(app, .{ .atom_numbers = .{ .on = atom_nums } });
        }
        var show_el = app.show_element_labels;
        if (c.igMenuItem_BoolPtr("Element labels", null, &show_el, true)) {
            dispatch_mod.ui(app, .{ .element_labels = .{ .on = show_el } });
        }
        ui.tooltip("Show element symbols on atoms whose colour could be mistaken for another element in the structure (the rarer of the two).");
        const fit_label: [:0]const u8 = if (app.selected().len > 0) "Fit to selection" else "Fit to view";
        if (c.igMenuItem_Bool(fit_label.ptr, "F", false, app.doc != null)) dispatch_mod.ui(app, .{ .fit = .{} });
        _ = c.igMenuItem_BoolPtr("Frame times", "F12", &app.show_frame_times, true);
        ui.tooltip("Frames per second, and how long the parts of a frame take (medians of the last 60). The app draws only when something changes.");
        c.igSeparator();
        c.igSetNextItemWidth(c.igGetFontSize() * 8);
        // Applied when let go: the slider would move away under the pointer.
        var scale = app.ui_scale_edit orelse app.ui_scale;
        _ = c.igSliderFloat("UI scale", &scale, 0.5, 2.0, "%.2fx", c.ImGuiSliderFlags_AlwaysClamp);
        ui.tooltip("Applied when you let go. Ctrl+click to type a number.");
        if (c.igIsItemActive()) {
            app.ui_scale_edit = scale;
        } else if (app.ui_scale_edit != null) {
            app.ui_scale = scale;
            app.ui_scale_edit = null;
        }
        c.igEndMenu();
    }
    if (c.igBeginMenu("Help", true)) {
        _ = c.igMenuItem_BoolPtr("Mouse & keys", "F1", &app.show_help, true);
        c.igEndMenu();
    }
}

/// What the mouse is on: nothing while it does something else.
fn updateHover(app: *App) void {
    app.hover = null;
    if (app.playing or app.drag != null or app.lasso_active or app.doc == null) return;
    if (c.cvImGuiWantCaptureMouse() or c.igIsAnyMouseDown()) return;
    const at = c.igGetMousePos();
    const ws = app.windowSize();
    if (at.x < 0 or at.y < 0 or at.x >= ws[0] or at.y >= ws[1]) return;
    const h = app.hitAt(at.x, at.y) orelse return;
    app.hover = h.target;
    c.igSetMouseCursor(c.ImGuiMouseCursor_Hand);
}

/// The atoms an Alt-drag of the atom under the mouse would move. Empty if it
/// would be refused, or without memory. Valid until the next call.
pub fn hoverGroup(app: *App) []const u32 {
    const handle = switch (app.hover orelse return &.{}) {
        .atom => |a| a,
        .bond => return &.{},
    };
    const key: HoverKey = .{ .handle = handle, .scene = app.sceneKey() };
    if (app.hover_key) |k| if (std.meta.eql(k, key)) return app.hover_group;
    var graph = app.drawnGraph() catch return &.{};
    defer graph.deinit(app.gpa);
    const choice = drag_mod.chooseGroup(app.gpa, graph, .translate, app.selected(), handle) catch |e| {
        if (e == error.OutOfMemory) return &.{};
        app.setHoverGroup(key, &.{});
        return &.{};
    };
    app.setHoverGroup(key, choice.group);
    return app.hover_group;
}

const HoverKey = struct { handle: u32, scene: SceneKey };

fn setHoverGroup(app: *App, key: ?HoverKey, group: []u32) void {
    app.gpa.free(app.hover_group);
    app.hover_group = group;
    app.hover_key = key;
}

fn inspector(app: *App, timeline_h: f32) void {
    const vp = c.igGetMainViewport();
    const w: f32 = c.igGetFontSize() * 23;
    const cond = app.layoutCond();
    // WorkPos only accounts for the menu bar from the next frame on, so offset explicitly.
    const top = vp.*.Pos.y + c.igGetFrameHeight() + 8;
    c.igSetNextWindowPos(ui.v2(vp.*.WorkPos.x + 8, top), cond, ui.v2(0, 0));
    c.igSetNextWindowSize(ui.v2(w, @max(200, vp.*.Size.y - (top - vp.*.Pos.y) - timeline_h - 8)), cond);
    defer c.igEnd();
    if (!c.igBegin("Inspector", &app.show_inspector, 0)) return;
    app.cover();
    c.igPushItemWidth(c.igGetContentRegionAvail().x * 0.55);
    defer c.igPopItemWidth();

    const before = app.settings;
    if (app.doc) |d| {
        if (ui.section("File", &app.settings.file_open)) app.fileSection(d);
    } else {
        ui.textDisabled("No file open", .{});
    }
    if (ui.section("Bonds", &app.settings.bonds_open)) app.bondsSection();
    if (ui.section("Display", &app.settings.display_open)) app.displaySection();
    if (!std.meta.eql(before, app.settings)) app.saveSettings();
}

fn fileSection(app: *App, d: Document) void {
    {
        ui.selectableText("##path", "{s}", .{std.fs.path.basename(d.path)});
        ui.textDisabled("{s}{s}", .{ d.format.label(), if (d.source.isStreamed()) ", streamed" else "" });
        if (d.display.real.frame) |f| {
            ui.text("Frame {d} / {d}{s}", .{ d.display.real.index + 1, d.frameCount(), if (app.session.isEdited(d.display.real.index)) "  (edited)" else "" });
            if (f.path) |p| {
                const stale = if (app.session.isEdited(d.display.real.index)) " (stale: this frame is edited)" else "";
                if (p.coordinate) |x| ui.textWrapped("Rxn coord {d}{s}{s}", .{ x, if (p.mass_weighted) " " ++ cv.path.mass_weighted_unit else "", stale });
                // Always two lines, so that nothing below moves from frame to frame.
                if (p.number == 0 and p.moved > 0) {
                    ui.textWrapped("point 0, moved {d:.3} A to match the others; geometry {d} of the file", .{ p.moved, p.geometry });
                    ui.tooltip("Gaussian prints where the path starts as it was in the input, and every other point with its centre of mass at the origin. This one was moved there as a whole; nothing within it changed.");
                } else if (p.number == 0) {
                    ui.textWrapped("point 0, where the path starts; geometry {d} of the file", .{p.geometry});
                } else ui.textWrapped("point {d} of the {s} path; geometry {d} of the file", .{ p.number, if (p.reverse) "reverse" else "forward", p.geometry });
            }
            var drawn: usize = 0;
            for (app.bonds()) |b| drawn += @intFromBool(Renderer.isDrawn(app.style, b.character));
            ui.text("{d} atoms, {d} bonds", .{ f.len(), drawn });
            // An edited frame has none of its own; the file's is shown, as stale.
            const edited = app.session.isEdited(d.display.real.index);
            if (f.energy orelse if (edited) d.stream.energy(d.display.real.index) else null) |e| {
                c.igAlignTextToFramePadding();
                if (d.format.energyUnit()) |u| {
                    ui.text("{s} ({s}) =", .{ if (edited) "E (stale)" else "E", u });
                } else {
                    ui.text("{s} =", .{if (edited) "E (stale)" else "E"});
                }
                if (edited) ui.tooltip("The file's energy for this frame, from before it was edited. It isn't saved or copied with the edited atoms.");
                c.igSameLine(0, -1);
                ui.selectableText("##energy", "{d}", .{e});
            }
            if (f.comment.len > 0) ui.selectableText("##comment", "{s}", .{f.comment});
            app.composition(f);
        } else ui.textDisabled("loading...", .{});
    }
}

fn bondsSection(app: *App) void {
    var coloring: c_int = @backingInt(app.style.bond_coloring);
    const coloring_before = coloring;
    _ = c.igRadioButton_IntPtr("Character gradient", &coloring, 0);
    c.igSameLine(0, -1);
    _ = c.igRadioButton_IntPtr("Element", &coloring, 1);
    if (coloring != coloring_before) {
        dispatch_mod.ui(app, .{ .bond_coloring = .{ .mode = if (coloring == 0) .gradient else .element } });
    }
    ui.gradientLegend(app.style.theme, app.style.snap);
    _ = c.igSliderFloat("Colour steps", &app.style.snap, 0, 1, "%.2f", 0);
    if (c.igIsItemDeactivatedAfterEdit()) dispatch_mod.echo(app, .{ .color_steps = .{ .snap = app.style.snap } }, false);
    ui.tooltip("How strongly colours settle on whole bond orders. 0 = linear in bond character, 1 = flat plateaus at single/double/triple.");
    _ = c.igSliderFloat("Longest bond", &app.bond_params.cutoff_factor, 1.0, 1.8, "%.2f x single", 0);
    if (c.igIsItemDeactivatedAfterEdit()) dispatch_mod.echo(app, .{ .longest_bond = .{ .factor = app.bond_params.cutoff_factor } }, false);
    ui.tooltip("Pairs closer than this multiple of their single-bond length are bonded.");
    _ = c.igSliderFloat("Hide weaker", &app.style.min_character, 0, 3, "%.2f", 0);
    if (c.igIsItemDeactivatedAfterEdit()) dispatch_mod.echo(app, .{ .hide_weaker = .{ .min_character = app.style.min_character } }, false);
    ui.tooltip("Hide bonds whose character is below this value (1 = single). Only drawn bonds connect atoms when moving groups or selecting molecules.");
    if (c.igButton("Reset to defaults##bonds", ui.v2(0, 0))) dispatch_mod.ui(app, .{ .reset_bonds = .{} });
}

fn displaySection(app: *App) void {
    var theme: c_int = @backingInt(app.style.theme);
    const theme_before = theme;
    _ = c.igRadioButton_IntPtr("Light", &theme, 0);
    c.igSameLine(0, -1);
    _ = c.igRadioButton_IntPtr("Dark", &theme, 1);
    if (theme != theme_before) {
        dispatch_mod.ui(app, .{ .theme = .{ .name = if (theme == 0) .light else .dark } });
    }
    inline for (.{
        .{ "Cel", Renderer.Shading.cel, false, cv.commands.Style.cel, "Toon bands with outlines." },
        .{ "Flat", .flat, false, .flat, "Inspired by Kurzgesagt's flat illustrations: solid colours, flat drop shadows, depth shown by fading into the background." },
        .{ "Flat+", .flat, true, .flat_pop, "Flat, with blurred drop shadows and a thin dark outline, so the molecule stands out more." },
        .{ "Aero", .aero, false, .aero, "Glossy, in the spirit of Frutiger Aero: glassy atoms with highlight caps." },
        .{ "Glass", .glass, false, .glass, "Experimental: liquid glass. Translucent tinted glass atoms and bonds that refract whatever is behind them, other glass included, with bright rims." },
    }, 0..) |o, i| {
        if (i > 0) ui.sameLineIfFits(o[0]);
        const plus = app.style.shading == .flat and app.style.flat_pop;
        if (c.igRadioButton_Bool(o[0], app.style.shading == o[1] and plus == o[2])) {
            const cmd_style: cv.commands.Style = if (o[3] == .glass and !app.style.liquid) .glass_solid else o[3];
            dispatch_mod.ui(app, .{ .style = .{ .name = cmd_style } });
        }
        ui.tooltip(o[4]);
    }
    if (app.style.shading == .glass) {
        var liq = app.style.liquid;
        if (c.igCheckbox("Liquid", &liq)) {
            dispatch_mod.ui(app, .{ .style = .{ .name = if (liq) .glass else .glass_solid } });
        }
        ui.tooltip("Bonds flow into the atoms, like drops of liquid glass, instead of separate balls and sticks.");
    }
    if (app.style.shading == .cel) {
        _ = c.igSliderFloat("Outline", &app.style.outline_px, 0, 4, "%.1f px", 0);
        if (c.igIsItemDeactivatedAfterEdit()) dispatch_mod.echo(app, .{ .outline = .{ .px = app.style.outline_px } }, false);
    }
    c.igAlignTextToFramePadding();
    ui.text("Background", .{});
    c.igSameLine(0, -1);
    if (c.igRadioButton_Bool("None", !app.style.background_pattern)) {
        dispatch_mod.ui(app, .{ .backdrop = .{ .name = .none } });
    }
    ui.tooltip("Plain solid colour.");
    inline for (.{
        .{ "Space", .space, cv.commands.Backdrop.space, "Glowing bokeh, haze and sparkle stars, out of focus; turns with the camera." },
        .{ "Cells", .cells, .cells, "Blobs with membranes and nuclei, out of focus as if seen up close; turns with the camera." },
    }) |o| {
        c.igSameLine(0, -1);
        if (c.igRadioButton_Bool(o[0], app.style.background_pattern and app.style.backdrop == o[1])) {
            dispatch_mod.ui(app, .{ .backdrop = .{ .name = o[2] } });
        }
        ui.tooltip(o[3]);
    }
    if (app.style.background_pattern) {
        _ = c.igSliderFloat("Background blur", &app.style.background_blur, 0, 2.5, "%.2f", 0);
        if (c.igIsItemDeactivatedAfterEdit()) dispatch_mod.echo(app, .{ .bg_blur = .{ .amount = app.style.background_blur } }, false);
        ui.tooltip("Depth of field: the molecule stays in focus and the backdrop blurs with distance. Zooming in blurs it more.");
    }
    _ = c.igSliderFloat("Atom scale", &app.style.atom_scale, 0.2, 3.0, "%.2f", 0);
    if (c.igIsItemDeactivatedAfterEdit()) dispatch_mod.echo(app, .{ .atom_scale = .{ .scale = app.style.atom_scale } }, false);
    _ = c.igSliderFloat("Bond radius", &app.style.bond_radius, 0.03, 0.3, "%.2f Å", 0);
    if (c.igIsItemDeactivatedAfterEdit()) dispatch_mod.echo(app, .{ .bond_radius = .{ .radius = app.style.bond_radius } }, false);
    const fit_button: [:0]const u8 = if (app.selected().len > 0) "Fit to selection (F)###fit" else "Fit to view (F)###fit";
    if (c.igButton(fit_button.ptr, ui.v2(0, 0))) dispatch_mod.ui(app, .{ .fit = .{} });
    c.igSameLine(0, -1);
    if (c.igButton("Reset to defaults##display", ui.v2(0, 0))) dispatch_mod.ui(app, .{ .reset_display = .{} });
}

const help = .{
    .{ "Camera", .{
        .{ "Left drag", "rotate" },
        .{ "Right drag left/right", "rotate about the viewing axis" },
        .{ "Right drag up/down", "zoom (up = closer)" },
        .{ "Middle drag, or Shift + left or right drag", "translate (keeps grabbed point under cursor)" },
        .{ "Wheel", "zoom" },
        .{ "Double-click an atom", "centre rotation pivot on it" },
        .{ "F", "fit the selection, or everything" },
        .{ "`", "show / hide the Python Console" },
        .{ "F12", "frame rate and times" },
    } },
    .{ "Selecting", .{
        .{ "Left click", "select / deselect an atom; empty space: clear selection" },
        .{ "Ctrl + left drag", "lasso: add atoms inside (including hidden ones)" },
        .{ "Ctrl + Shift + left drag", "lasso: remove atoms inside" },
        .{ "Ctrl+A", "grow selection to whole molecules; again: select all" },
        .{ "Esc", "cancel a fragment drag, else clear selection" },
        .{ "N", "show / hide atom numbers" },
    } },
    .{ "Editing", .{
        .{ "Alt + left drag", "move the selection; with one base atom selected, the branch beyond it; with nothing selected, a molecule" },
        .{ "Alt + right drag", "twist the branch about the line from the base to the grabbed atom" },
        .{ "Alt + middle drag, or Alt + Shift + left drag", "rotate about the base, else about the centre" },
        .{ "Double-click a bond", "cut / restore it (until you leave the frame)" },
        .{ "Delete / Backspace", "delete the selected atoms" },
        .{ "Ctrl+Z", "undo the last edit, selection or cut" },
        .{ "Ctrl+Shift+Z / Ctrl+Y", "redo" },
    } },
    .{ "Timeline", .{
        .{ "Space", "play / pause" },
        .{ "Left / Right, or , .", "previous / next frame" },
        .{ "PgUp / PgDn", "jump 5%" },
        .{ "Home / End", "first / last frame" },
        .{ "Right drag on the timeline", "scrub one frame per pixel" },
        .{ "Wheel on the timeline", "scroll the plots" },
        .{ "Ctrl + wheel on the timeline", "zoom at the mouse" },
        .{ "Shift + wheel, or middle drag, on the timeline", "pan" },
        .{ "Z", "show every frame on the timeline" },
        .{ "+ / -", "zoom the timeline in / out at the playhead" },
        .{ "Ctrl+F", "open / focus the Find frames panel" },
        .{ "] / F3", "jump to the next matching frame (wraps)" },
        .{ "[ / Shift+F3", "jump to the previous matching frame (wraps)" },
    } },
    .{ "Files", .{
        .{ "Ctrl+C", "copy selection (or whole frame) as XYZ" },
        .{ "Ctrl+V", "paste as a fragment into the current structure" },
        .{ "Ctrl+Shift+V", "paste as a new structure" },
        .{ "Ctrl+S", "save current frame (with edits) as XYZ or ASE .traj" },
        .{ "Ctrl+O", "open file (or drop a file on the window)" },
        .{ "Ctrl+Shift+N", "new window" },
        .{ "F5", "reload the file and its data, keeping what was made of them" },
        .{ "Drop a data file or a folder", "attach data to the timeline" },
    } },
    .{ "Console & CLI", .{
        .{ "` (backtick)", "show / hide the Python Console (Enter runs, Shift+Enter newline)" },
        .{ "--python PATH", "choose Python 3.9+ interpreter (venv, conda, pixi, or system)" },
        .{ "--script FILE", "run a Python script after opening FILE and exit" },
        .{ "--repl", "run an interactive or piped Python REPL on stdin/stdout" },
    } },
};

fn helpWindow(app: *App) void {
    const vp = c.igGetMainViewport();
    const fs = c.igGetFontSize();
    const cond = app.layoutCond();
    c.igSetNextWindowPos(ui.v2(vp.*.Pos.x + vp.*.Size.x / 2, vp.*.Pos.y + vp.*.Size.y / 2), cond, ui.v2(0.5, 0.5));
    c.igSetNextWindowSize(ui.v2(@min(fs * 45, vp.*.Size.x - fs), @min(fs * 45, vp.*.Size.y - 4 * fs)), cond);
    defer c.igEnd();
    if (c.igBegin("Mouse & keys", &app.show_help, 0)) mouseAndKeys();
}

/// At the top right, over the view.
fn frameTimes(app: *App) void {
    const s = app.frame_times.summary(60);
    var buf: [192]u8 = undefined;
    const mode = @tagName(@import("builtin").mode);
    const text = (if (s.frames == 0) ui.printZ(&buf, "{s} build", .{mode}) else ui.printZ(
        &buf,
        "{d:.0} fps, slowest {d:.1} ms\nui {d:.1}  scene {d:.1}  wait {d:.1}  draw {d:.1} ms\n{s} build",
        .{ s.fps, s.slowest_interval, s.median[0], s.median[1], s.median[2], s.median[3], mode },
    )) catch return;
    const vp = c.igGetMainViewport();
    const size = c.igCalcTextSize(text.ptr, null, false, -1);
    const pad = c.igGetFontSize() * 0.4;
    const at = ui.v2(vp.*.Pos.x + vp.*.Size.x - size.x - 3 * pad, vp.*.Pos.y + c.igGetFrameHeight() + pad);
    const dl = c.igGetForegroundDrawList_ViewportPtr(vp);
    c.ImDrawList_AddRectFilled(dl, ui.v2(at.x - pad, at.y - pad), ui.v2(at.x + size.x + pad, at.y + size.y + pad), c.igGetColorU32_Col(c.ImGuiCol_WindowBg, 0.9), 3, 0);
    c.ImDrawList_AddText_Vec2(dl, at, c.igGetColorU32_Col(c.ImGuiCol_Text, 1), text.ptr, null);
}

/// What to do when no file is open, in the middle of the view.
fn emptyView(app: *App, timeline_h: f32) void {
    const vp = c.igGetMainViewport();
    c.igSetNextWindowPos(ui.v2(vp.*.Pos.x + vp.*.Size.x / 2, vp.*.Pos.y + (vp.*.Size.y - timeline_h) / 2), c.ImGuiCond_Always, ui.v2(0.5, 0.5));
    const flags = c.ImGuiWindowFlags_NoDecoration | c.ImGuiWindowFlags_NoMove | c.ImGuiWindowFlags_AlwaysAutoResize |
        c.ImGuiWindowFlags_NoSavedSettings | c.ImGuiWindowFlags_NoFocusOnAppearing | c.ImGuiWindowFlags_NoBringToFrontOnFocus;
    defer c.igEnd();
    if (!c.igBegin("##empty", null, flags)) return;
    if (c.igButton("Open...", ui.v2(0, 0))) app.openDialog();
    c.igSameLine(0, -1);
    c.igAlignTextToFramePadding();
    ui.text("or drop a file here", .{});
}

fn mouseAndKeys() void {
    inline for (help) |group| {
        c.igSeparatorText(group[0]);
        if (c.igBeginTable("##" ++ group[0], 2, c.ImGuiTableFlags_RowBg | c.ImGuiTableFlags_SizingStretchProp, ui.v2(0, 0), 0)) {
            c.igTableSetupColumn("input", c.ImGuiTableColumnFlags_WidthStretch, 0.42, 0);
            c.igTableSetupColumn("action", c.ImGuiTableColumnFlags_WidthStretch, 0.58, 0);
            inline for (group[1]) |row| ui.helpRow(row[0], row[1]);
            c.igEndTable();
        }
    }
}

/// Use, and from now on save, the settings kept in `dir`.
pub fn loadSettings(app: *App, dir: []const u8) void {
    app.settings_path = std.fs.path.join(app.gpa, &.{ dir, "settings" }) catch return;
    var buf: [4096]u8 = undefined;
    const text = Io.Dir.cwd().readFile(app.io, app.settings_path.?, &buf) catch return;
    app.settings = .parse(text);
    app.applyLooks(app.settings);
}

/// Copy the remembered looks to where they are used.
fn applyLooks(app: *App, s: cv.settings.Settings) void {
    inline for (@typeInfo(cv.settings.Settings).@"struct".field_names) |name| {
        if (@hasField(Renderer.Style, name)) @field(app.style, name) = styleValue(name, @field(s, name));
    }
    app.bond_params.cutoff_factor = s.cutoff_factor;
    app.ui_scale = s.ui_scale;
    app.console.show = s.console_open;
    app.console.log.verbose = s.console_verbose;
}

fn styleValue(comptime name: []const u8, v: anytype) @FieldType(Renderer.Style, name) {
    return convert(@FieldType(Renderer.Style, name), v);
}

/// `v` as a `T`, which has the same values. Enums are matched by name.
fn convert(comptime T: type, v: anytype) T {
    if (@typeInfo(T) != .@"enum") return v;
    return switch (v) {
        // A value that only one of them has doesn't compile.
        inline else => |tag| @field(T, @tagName(tag)),
    };
}

/// The looks in use now.
fn looks(app: *const App) cv.settings.Settings {
    var s: cv.settings.Settings = .{};
    inline for (@typeInfo(cv.settings.Settings).@"struct".field_names) |name| {
        if (@hasField(Renderer.Style, name)) {
            @field(s, name) = convert(@FieldType(cv.settings.Settings, name), @field(app.style, name));
        }
    }
    s.cutoff_factor = app.bond_params.cutoff_factor;
    s.ui_scale = app.ui_scale;
    s.console_open = app.console.show;
    s.console_verbose = app.console.log.verbose;
    s.python_path = app.settings.python_path;
    return s;
}

/// Remember the looks the user changed. What the command line set for this
/// run isn't a change. Saved once nothing is `held` any more (a slider).
fn rememberLooks(app: *App, held: bool) void {
    const now = app.looks();
    defer app.looks_seen = now;
    const seen = app.looks_seen orelse return;
    inline for (@typeInfo(cv.settings.Settings).@"struct".field_names) |name| {
        if (!cv.settings.fieldEql(@field(now, name), @field(seen, name))) {
            @field(app.settings, name) = @field(now, name);
            app.settings_changed = true;
        }
    }
    if (app.settings_changed and !held) {
        app.settings_changed = false;
        app.saveSettings();
    }
}

/// The named looks as they were at first.
pub fn resetLooks(app: *App, comptime names: []const []const u8) void {
    var s = app.looks();
    const default: cv.settings.Settings = .{};
    inline for (names) |name| @field(s, name) = @field(default, name);
    app.applyLooks(s);
}

/// The window's size and whether it is maximized, for the next run (D35). Its size is
/// kept only while it isn't maximized, so that un-maximizing then gives it back. Saved
/// with the next change or at the end, not with each step of a resize.
fn rememberWindow(app: *App) void {
    if (!app.remembers_window) return;
    const flags = c.SDL_GetWindowFlags(app.window);
    const maximized = (flags & c.SDL_WINDOW_MAXIMIZED) != 0;
    var s = app.settings;
    s.maximized = maximized;
    if (!maximized and (flags & c.SDL_WINDOW_FULLSCREEN) == 0) {
        var w: c_int = 0;
        var h: c_int = 0;
        if (c.SDL_GetWindowSize(app.window, &w, &h)) {
            s.window_width = @floatFromInt(w);
            s.window_height = @floatFromInt(h);
        }
    }
    if (std.meta.eql(s, app.settings)) return;
    app.settings = s;
    app.settings_unsaved = true;
}

fn saveSettings(app: *App) void {
    const path = app.settings_path orelse return;
    var buf: [4096]u8 = undefined;
    var w: Io.Writer = .fixed(&buf);
    app.settings.write(&w) catch return;
    if (Io.Dir.cwd().writeFile(app.io, .{ .sub_path = path, .data = w.buffered() })) {
        app.settings_unsaved = false;
    } else |e| {
        // Tried again with the next change, and at the end.
        app.settings_unsaved = true;
        app.fail("Could not save settings: {t}", .{e});
    }
}

/// Element key: a colour swatch and count per element present, in Hill
/// order (C, H, then alphabetical). Wraps to the panel width.
fn composition(app: *App, f: Frame) void {
    _ = app;
    var counts: [256]u32 = @splat(0);
    for (f.numbers) |z| counts[z] += 1;
    var order: [256]u8 = undefined;
    var n: usize = 0;
    for ([_]u8{ 6, 1 }) |z| if (counts[z] > 0) {
        order[n] = z;
        n += 1;
    };
    const first = n;
    for (counts, 0..) |k, z| if (k > 0 and z != 6 and z != 1) {
        order[n] = @intCast(z);
        n += 1;
    };
    std.mem.sort(u8, order[first..n], {}, struct {
        fn lt(_: void, a: u8, b: u8) bool {
            return std.mem.lessThan(u8, cv.elements.symbol(a), cv.elements.symbol(b));
        }
    }.lt);

    const fs = c.igGetFontSize();
    const swatch = fs * 0.75;
    const right = c.igGetCursorScreenPos().x + c.igGetContentRegionAvail().x;
    for (order[0..n], 0..) |z, i| {
        var buf: [24]u8 = undefined;
        const t = ui.printZ(&buf, "{d} {s}", .{ counts[z], cv.elements.symbol(z) }) catch continue;
        const w = swatch + fs * 0.3 + c.igCalcTextSize(t.ptr, null, false, -1).x;
        if (i > 0) {
            c.igSameLine(0, fs * 0.8);
            if (c.igGetCursorScreenPos().x + w > right) c.igNewLine();
        }
        c.igAlignTextToFramePadding();
        ui.swatch(cv.elements.displayColor(z), swatch);
        c.igSameLine(0, fs * 0.3);
        ui.text("{s}", .{t});
    }
}

fn diffPanel(app: *App) void {
    const vp = c.igGetMainViewport();
    const fs = c.igGetFontSize();
    const cond = app.layoutCond();
    const w = fs * 30;
    const h = @min(fs * 17, @max(fs * 10, vp.*.WorkSize.y - fs * 4));
    c.igSetNextWindowPos(ui.v2(vp.*.WorkPos.x + vp.*.WorkSize.x - w - 8, vp.*.Pos.y + c.igGetFrameHeight() + 8), cond, ui.v2(0, 0));
    c.igSetNextWindowSize(ui.v2(w, h), cond);
    defer c.igEnd();
    if (!c.igBegin("Diff", &app.show_diff, 0)) return;
    app.cover();

    if (app.doc == null) {
        ui.textDisabled("Open a file first.", .{});
        return;
    }
    ui.textWrapped("Line up a reference frame with the current one (same atoms, same order).", .{});
    if (c.igButton("Use current frame as reference", ui.v2(-1, 0))) dispatch_mod.ui(app, .{ .diff_ref = .{} });
    const df = &(app.diff orelse return);
    c.igAlignTextToFramePadding();
    ui.text("Reference: frame {d}", .{df.reference.index + 1});
    c.igSameLine(0, -1);
    if (c.igSmallButton("Jump to it")) dispatch_mod.ui(app, .{ .goto = .{ .frame = .fromZero(df.reference.index) } });
    c.igSameLine(0, -1);
    if (c.igSmallButton("Clear")) {
        dispatch_mod.ui(app, .{ .clear_diff = .{} });
        return;
    }
    // What of the reference is drawn: both start off.
    var ov = df.overlay;
    if (c.igCheckbox("Overlay", &ov)) dispatch_mod.ui(app, .{ .overlay = .{ .on = ov } });
    ui.tooltip("Draw the reference frame over the current one, lined up with it.");
    c.igSameLine(0, fs);
    var rb = df.frozen_bonds;
    if (c.igCheckbox("Bonds of the reference", &rb)) dispatch_mod.ui(app, .{ .ref_bonds = .{ .on = rb } });
    ui.tooltip("Draw the reference frame's bonds on every frame, in the colours they had there: only their length and direction follow the atoms. Shows whether the bonds from before still make sense. Moving and selecting go by them too.");
    if (df.overlay) {
        inline for (.{ .{ "reference", reference_color }, .{ "current", current_color } }, 0..) |o, k| {
            if (k > 0) c.igSameLine(0, fs);
            ui.swatch(o[1], fs * 0.75);
            c.igSameLine(0, fs * 0.3);
            ui.text(o[0], .{});
        }
    }
    if (c.igSmallButton("Show unaligned")) dispatch_mod.ui(app, .{ .show_unaligned = .{} });
    ui.tooltip("Show both frames where the file has them, without lining the reference up with the current one. This switches Lock rotation off; switching it on lines them up again.");
    if (app.frozenBonds()) {
        const d = &app.doc.?;
        // Of those that are drawn, on both sides: one too weak to be drawn in the
        // reference has formed since too.
        var lists: [2]std.ArrayList(cv.bonds.Bond) = .{ .empty, .empty };
        defer for (&lists) |*l| l.deinit(app.gpa);
        for ([_][]const cv.bonds.Bond{ app.bondsOf(&df.reference), app.bondsOf(&d.display.real) }, &lists) |all, *l| {
            for (all) |b| if (Renderer.isDrawn(app.style, b.character)) l.append(app.gpa, b) catch break;
        }
        const new = cv.diff.Diff.newBonds(app.gpa, lists[0].items, lists[1].items) catch 0;
        if (new > 0) {
            c.igSameLine(0, fs);
            ui.textDisabled("{d} bond{s} formed since, not drawn", .{ new, if (new == 1) "" else "s" });
        }
    }
    const res = df.result orelse {
        if (df.followed == null) ui.textWrapped("Out of memory.", .{}) else ui.textWrapped("Current frame has different atoms than the reference, or numbers them differently, so they can't be compared.", .{});
        return;
    };
    c.igSeparator();
    ui.text("RMSD  {d:.4} Å", .{res.rmsd});
    if (df.deviations.items.len > 0) {
        const i = res.worst;
        const z = df.numbering().numbers[i];
        ui.text("Max   {d:.4} Å  ({s}{d})", .{ df.deviations.items[i], cv.elements.symbol(z), i + 1 });
    }
}

// --------------------------------------------------------------- tests

/// An app with a file open, without a window or GPU: SDL ignores the window
/// and nothing is drawn.
const TestApp = struct {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    app: App,

    /// Three H atoms in a row per frame, with the frame number as energy.
    fn init(frames: usize) !TestApp {
        var t: TestApp = .{ .app = .{ .io = io, .gpa = gpa, .window = @ptrFromInt(64), .renderer = undefined, .session = .init(gpa), .console = .init(gpa) } };
        // Whatever the constant says; some tests switch it off.
        t.app.session.selection_steps = true;
        errdefer t.deinit();
        try t.open(frames);
        return t;
    }

    fn deinit(t: *TestApp) void {
        t.app.deinitState();
    }

    fn open(t: *TestApp, frames: usize) !void {
        var text: Io.Writer.Allocating = .init(gpa);
        defer text.deinit();
        for (0..frames) |i| try text.writer.print("3\nenergy={d}\nH 0 0 0\nH 0 0 1\nH 0 0 2\n", .{i});
        try t.openText(text.written());
    }

    fn openText(t: *TestApp, text: []const u8) !void {
        var opened = try cv.source.openBytes(gpa, text);
        errdefer opened.source.deinit(io, gpa);
        try t.app.install(opened, "test.xyz");
    }

    /// Goes to a frame and waits until it is shown.
    fn show(t: *TestApp, index: usize) !void {
        t.app.setFrame(index);
        try t.settle();
    }

    fn settle(t: *TestApp) !void {
        const d = &t.app.doc.?;
        while (true) {
            d.stream.request(d.current);
            t.app.pullFrame();
            if (d.display.real.frame != null and d.display.real.index == d.current) return;
            switch (d.stream.state(d.current)) {
                .failed => return error.FrameUnavailable,
                .ready => {
                    t.app.pullFrame();
                    if (d.display.real.frame != null and d.display.real.index == d.current) return;
                    return error.FrameUnavailable;
                },
                .pending => {},
            }
            const sig = try cv.Signal.create(gpa);
            defer sig.release(gpa);
            d.stream.watch(d.current, sig, null, null);
            sig.waitUncancelable(io);
        }
    }

    fn setDistance(t: *TestApp, v: f64) void {
        t.app.picks.selection.clearRetainingCapacity();
        t.app.toggleSelect(0);
        t.app.toggleSelect(1);
        t.app.applyEdit(.{ .distance = v });
    }

    fn select(t: *TestApp, atoms: []const u32) void {
        t.app.clearSelection();
        for (atoms) |a| t.app.toggleSelect(a);
    }

    fn deleteAtom(t: *TestApp, atom: u32) !void {
        const n = t.app.doc.?.display.real.frame.?.len();
        t.select(&.{atom});
        try t.app.deleteSelection();
        try expectEqual(n - 1, t.app.doc.?.display.real.frame.?.len());
    }

    fn pasteAtom(t: *TestApp) !void {
        var frag = try t.app.doc.?.display.real.frame.?.subset(gpa, &.{0});
        defer frag.deinit(gpa);
        try t.app.appendFragment(frag);
    }

    /// Whether groups and molecules go through the bond between `a` and `b`.
    fn expectBonded(t: *TestApp, a: u32, b: u32, want: bool) !void {
        var graph = try t.app.drawnGraph();
        defer graph.deinit(gpa);
        try expectEqual(want, std.mem.findScalar(u32, graph.neighbors(a), b) != null);
    }

    fn expectSelected(t: *TestApp, want: []const u32) !void {
        try std.testing.expectEqualSlices(u32, want, t.app.selected());
    }

    fn expectCuts(t: *TestApp, want: []const [2]u32) !void {
        try expectEqual(want.len, t.app.picks.cuts.count());
        for (want) |w| try expect(t.app.isCut(w[0], w[1]));
    }

    /// `frames` frames of three H atoms, far enough apart to click on.
    fn openRow(t: *TestApp, frames: usize) !void {
        var text: Io.Writer.Allocating = .init(gpa);
        defer text.deinit();
        for (0..frames) |_| try text.writer.writeAll("3\n\nH 0 0 0\nH 3 0 0\nH 6 0 0\n");
        try t.openText(text.written());
        try t.show(0);
        t.app.fitCamera();
    }

    fn click(t: *TestApp, atom: u32) !void {
        const at = t.app.screenProjector().toScreen(t.app.doc.?.display.real.frame.?.positions[atom]).?;
        const was = t.app.selected().len;
        t.app.clickAt(at.x, at.y, 1);
        try expect(t.app.selected().len != was);
    }

    /// A lasso around everything, or around nothing.
    fn lassoAll(t: *TestApp, everything: bool) !void {
        const x: f32 = if (everything) -10 else 100;
        const corners = [_]lasso.Point{ .{ .x = x, .y = -10 }, .{ .x = x + 20, .y = -10 }, .{ .x = x + 20, .y = 10 }, .{ .x = x, .y = 10 } };
        t.app.lasso_points.clearRetainingCapacity();
        try t.app.lasso_points.appendSlice(gpa, &corners);
        t.app.applyLasso();
    }

    fn esc(t: *TestApp) void {
        var ev: c.SDL_Event = std.mem.zeroes(c.SDL_Event);
        ev.type = c.SDL_EVENT_KEY_DOWN;
        ev.key.key = c.SDLK_ESCAPE;
        t.app.handleEvent(&ev, false, false);
    }

    /// Starts an Alt-drag of atom 1, as if it had been grabbed.
    fn startDrag(t: *TestApp) !void {
        try t.app.startDrag(.translate, 1);
    }

    /// A drag of atom 1 on the shown frame that has moved it.
    fn dragSome(t: *TestApp) !void {
        try t.startDrag();
        t.app.dragMotion(0, 0, 0.1, 0);
        try expect(t.app.doc.?.display.real.frame.?.positions[1][0] != 0);
    }

    /// No drag is going on, and it left nothing behind in frame 0.
    fn expectAborted(t: *TestApp) !void {
        try expect(t.app.drag == null);
        // The release that follows does nothing.
        t.app.endDrag(true);
        try expect(!t.app.session.isEdited(0));
        try expect(!t.app.canUndo());
        const d = &t.app.doc.?;
        if (d.display.real.index == 0) try expectEqual(Vec3{ 0, 0, 1 }, d.display.real.frame.?.positions[1]);
    }

    /// Two steps apart in y, playing with interpolation at `at` between them.
    fn playBlend(t: *TestApp, at: f32) !void {
        try t.playBlendOf("2\n\nH 0 0 0\nH 10 0 0\n" ++ "2\n\nH 0 2 0\nH 10 2 0\n", at);
    }

    fn playBlendOf(t: *TestApp, text: []const u8, at: f32) !void {
        try t.openText(text);
        try t.show(0);
        t.app.fitCamera();
        t.app.interpolate = true;
        t.app.playing = true;
        t.app.interp_t = at;
        try t.waitForNext();
    }

    /// Waits until the shown step can be blended with the next one.
    fn waitForNext(t: *TestApp) !void {
        for (0..2000) |_| {
            t.app.updateNextFrame();
            if (t.app.nextReady()) return;
            try io.sleep(.fromMilliseconds(1), .awake);
        }
        return error.TestTimeout;
    }

    fn distance(t: *TestApp) f64 {
        return cv.geometry.distance(t.app.doc.?.display.real.frame.?.positions, 0, 1);
    }

    fn expectCopyEdited(t: *TestApp, want: bool) !void {
        const text = try t.app.copyText();
        defer gpa.free(text);
        try std.testing.expectEqual(want, std.mem.find(u8, text, "edited=T") != null);
    }
};

const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

test "undoing a frame's last edit makes it its file frame again" {
    var t: TestApp = try .init(2);
    defer t.deinit();
    try t.show(1);
    t.setDistance(1.5);
    t.setDistance(1.7);
    try expectEqual(null, t.app.doc.?.display.real.frame.?.energy);
    t.app.undo();
    try t.expectCopyEdited(true);
    t.app.undo();
    try t.settle();
    try expectEqual(1, t.distance());
    try expectEqual(1, t.app.doc.?.display.real.frame.?.energy);
    try t.expectCopyEdited(false);
}

test "revert can be undone, and leaves other frames' history alone" {
    var t: TestApp = try .init(2);
    defer t.deinit();
    try t.show(0);
    t.setDistance(1.5);
    try t.show(1);
    t.setDistance(1.7);
    t.app.revertFrame();
    try t.settle();
    try expectEqual(1, t.distance());
    try t.expectCopyEdited(false);
    t.app.undo();
    try t.settle();
    try std.testing.expectApproxEqAbs(1.7, t.distance(), 1e-5);
    try t.expectCopyEdited(true);
    t.app.undo(); // frame 2's edit
    t.app.undo(); // frame 1's, jumping there
    try t.settle();
    try expectEqual(0, t.app.doc.?.display.real.index);
    try expectEqual(1, t.distance());
    try expectEqual(0, t.app.doc.?.display.real.frame.?.energy);
}

test "closing or opening a file resets everything about the old one" {
    for ([_]bool{ false, true }) |reopen| {
        var t: TestApp = try .init(2);
        defer t.deinit();
        try t.show(0);
        t.setDistance(1.5);
        t.app.toggleCutPair(0, 1);
        t.app.lasso_active = true;
        try t.startDrag();
        t.app.playing = true;
        t.app.interp_t = 0.5;
        if (reopen) try t.open(2) else t.app.closeDocument();
        try expectEqual(0, t.app.picks.selection.items.len);
        try expectEqual(0, t.app.picks.cuts.count());
        try expect(!t.app.playing);
        try expectEqual(0, t.app.interp_t);
        try expect(!t.app.lasso_active);
        try expect(t.app.drag == null);
        if (!reopen) try t.open(2);
        try t.show(0);
        t.app.undo(); // nothing left to undo
        try expectEqual(1, t.distance());
        try t.expectCopyEdited(false);
    }
}

test "cuts end when the frame is left, and don't come back" {
    const Way = enum { step, playback, undo };
    for ([_]Way{ .step, .playback, .undo }) |way| {
        errdefer std.debug.print("by {t}\n", .{way});
        var t: TestApp = try .init(2);
        defer t.deinit();
        try t.show(1);
        t.setDistance(1.5); // for undo to go back to
        try t.show(0);
        t.app.toggleCutPair(0, 1);
        switch (way) {
            .step => t.app.setFrame(1),
            .playback => t.app.doc.?.current = 1, // as `advancePlayback` does
            .undo => t.app.undo(),
        }
        try t.settle();
        try t.expectCuts(&.{});
        try t.show(0);
        try t.expectCuts(&.{});
    }
}

test "pausing a blend stays on the frame and keeps its cuts" {
    var t: TestApp = try .init(1);
    defer t.deinit();
    try t.playBlend(0.7);
    t.app.toggleCutPair(0, 1);
    t.app.togglePlay();
    try t.expectCuts(&.{.{ 0, 1 }});
}

test "cuts stay while the frame is shown, whatever is edited" {
    var t: TestApp = try .init(2);
    defer t.deinit();
    try t.show(0);
    t.app.toggleCutPair(1, 2);
    t.setDistance(1.5);
    t.setDistance(1.7);
    try t.expectCuts(&.{.{ 1, 2 }});
    t.app.toggleCutPair(0, 1);
    t.app.undo();
    t.app.revertFrame();
    t.app.undo();
    try t.expectCuts(&.{ .{ 1, 2 }, .{ 0, 1 } });
}

test "the selection carries over between frames with the same numbering" {
    var t: TestApp = try .init(2);
    defer t.deinit();
    try t.show(0);
    t.setDistance(1.5); // edited, but numbered as in the file
    try t.show(1);
    try t.expectSelected(&.{ 0, 1 });
    try t.show(0);
    try t.expectSelected(&.{ 0, 1 });
}

test "the selection is cleared between frames with different numberings" {
    var t: TestApp = try .init(1);
    defer t.deinit();
    // Same numbers of atoms, but other elements.
    try t.openText("3\n\nH 0 0 0\nH 0 0 1\nO 0 0 2\n" ++ "3\n\nO 0 0 0\nH 0 0 1\nH 0 0 2\n");
    try t.show(0);
    t.app.toggleSelect(0);
    try t.show(1);
    try t.expectSelected(&.{});
}

test "moving to or from a frame with deleted or pasted atoms clears the selection" {
    const Edits = enum { delete, paste, replace };
    for ([_]Edits{ .delete, .paste, .replace }) |edits| {
        errdefer std.debug.print("{t}\n", .{edits});
        var t: TestApp = try .init(2);
        defer t.deinit();
        try t.show(0);
        // Replacing an H by an H looks like the file's atoms, but isn't.
        if (edits != .paste) try t.deleteAtom(0);
        if (edits != .delete) try t.pasteAtom();
        t.select(&.{0});
        try t.show(1);
        try t.expectSelected(&.{});
        t.select(&.{0});
        try t.show(0);
        try t.expectSelected(&.{});
    }
}

test "deleting what was pasted gives the file's numbering back" {
    var t: TestApp = try .init(2);
    defer t.deinit();
    try t.show(0);
    try t.pasteAtom();
    try t.deleteAtom(3);
    t.select(&.{1});
    try t.show(1);
    try t.expectSelected(&.{1});
}

test "undo to another frame keeps the selection if the numbering is the same" {
    var t: TestApp = try .init(2);
    defer t.deinit();
    try t.show(1);
    t.setDistance(1.5);
    try t.show(0);
    t.select(&.{2});
    t.app.undo();
    try t.settle();
    try expectEqual(1, t.app.doc.?.display.real.index);
    try t.expectSelected(&.{2});
}

test "steps with different numberings aren't blended, so an edit stays on the shown one" {
    var t: TestApp = try .init(1);
    defer t.deinit();
    try t.openText("2\n\nO 0 0 0\nH 0 0 1\n" ++ "2\n\nH 0 0 0\nO 0 0 1\n");
    try t.show(0);
    t.app.interpolate = true;
    t.app.playing = true;
    t.app.interp_t = 0.7;
    const d = &t.app.doc.?;
    for (0..2000) |_| {
        t.app.updateNextFrame();
        if (d.display.next != null) break;
        try TestApp.io.sleep(.fromMilliseconds(1), .awake);
    }
    try expect(d.display.next != null);
    try expect(!t.app.nextReady());
    t.setDistance(1.5);
    try expect(t.app.session.isEdited(0));
    try t.expectSelected(&.{ 0, 1 });
}

test "a typed value right after adding a fragment moves what is attached in it" {
    var t: TestApp = try .init(1);
    defer t.deinit();
    try t.show(0);
    var water = try cv.source.openBytes(TestApp.gpa, "3\n\nO 0 0 0\nH 0.96 0 0\nH -0.24 0.93 0\n");
    defer water.source.deinit(TestApp.io, TestApp.gpa);
    try t.app.appendFragment(water.source.memory[0]);
    t.select(&.{ 4, 3 });
    t.app.applyEdit(.{ .distance = 1.5 });
    const p = t.app.doc.?.display.real.frame.?.positions;
    try std.testing.expectApproxEqAbs(1.5, cv.geometry.distance(p, 4, 3), 1e-4);
    try std.testing.expectApproxEqAbs(0.9605, cv.geometry.distance(p, 3, 5), 1e-3);
}

test "bonds follow edits, drags, undo, redo, revert and the cut-off at once" {
    var t: TestApp = try .init(1);
    defer t.deinit();
    try t.openText("2\n\nH 0 0 0\nH 0.74 0 0\n");
    try t.show(0);
    try t.expectBonded(0, 1, true);
    t.setDistance(3);
    try t.expectBonded(0, 1, false);
    t.app.undo();
    try t.expectBonded(0, 1, true);
    t.app.redo();
    try t.expectBonded(0, 1, false);
    t.app.revertFrame();
    try t.expectBonded(0, 1, true);

    t.app.clearSelection();
    t.app.toggleSelect(0); // the base: only atom 1 is dragged
    t.app.toggleCutPair(0, 1);
    try t.app.startDrag(.translate, 1);
    t.app.restoreCuts();
    t.app.dragMotion(0, 0, 50, 0);
    try t.expectBonded(0, 1, false);
    t.app.endDrag(false);
    try t.expectBonded(0, 1, true);

    t.app.bond_params.cutoff_factor = 1;
    try t.expectBonded(0, 1, false);
}

test "a delete followed at once by a click, Ctrl+A or an edit uses the new bonds" {
    const Next = enum { click, ctrl_a, set };
    for ([_]Next{ .click, .ctrl_a, .set }) |next| {
        var t: TestApp = try .init(1);
        defer t.deinit();
        try t.openText("5\n\nO 9 0 0\nH 0 0 0\nH 0.74 0 0\nH 1.48 0 0\nO 0 9 0\n");
        try t.show(0);
        t.app.fitCamera();
        try t.expectBonded(2, 3, true);
        try t.deleteAtom(0);
        switch (next) {
            .click => try t.click(0),
            .ctrl_a => {
                t.select(&.{0});
                t.app.expandSelection();
                try t.expectSelected(&.{ 0, 1, 2 }); // not the far one
            },
            .set => {
                t.setDistance(1);
                try std.testing.expectApproxEqAbs(1.74, t.app.doc.?.display.real.frame.?.positions[2][0], 1e-4);
            },
        }
    }
}

test "a delete followed at once by a click in a diff overlay" {
    var t: TestApp = try .init(1);
    defer t.deinit();
    try t.openRow(1);
    t.app.setReference();
    t.app.diff.?.overlay = true;
    try t.deleteAtom(0);
    try t.click(1);
    try t.expectSelected(&.{1});
    t.app.undo(); // the click
    t.app.undo();
    try t.click(2);
}

test "an edit fails, changing nothing, if its bonds can't be found" {
    var t: TestApp = try .init(1);
    defer t.deinit();
    try t.openText("2\n\nH 0 0 0\nH 0.74 0 0\n");
    try t.show(0);
    var failing: std.testing.FailingAllocator = .init(TestApp.gpa, .{ .fail_index = 0 });
    t.select(&.{ 0, 1 });
    t.app.gpa = failing.allocator();
    t.app.applyEdit(.{ .distance = 2 });
    t.app.gpa = TestApp.gpa;
    try expect(!t.app.session.isEdited(0));
    try expect(!t.app.canUndo());
    try std.testing.expectApproxEqAbs(0.74, t.distance(), 1e-6);
    try t.expectSelected(&.{ 0, 1 });
    t.app.applyEdit(.{ .distance = 2 });
    try expect(t.app.session.isEdited(0));
}

test "a drag that never moved, redraws and cuts don't search for bonds again" {
    var t: TestApp = try .init(1);
    defer t.deinit();
    try t.openText("2\n\nH 0 0 0\nH 0.74 0 0\n");
    try t.show(0);
    t.app.setReference();
    const d = &t.app.doc.?;
    const ref = &t.app.diff.?.reference;
    try expectEqual(1, t.app.bonds().len);
    try expectEqual(1, (try ref.bonds(TestApp.gpa, t.app.bond_params)).len);
    t.app.diff.?.overlay = false;
    const changes = d.display.real.changes;
    try t.startDrag();
    t.app.endDrag(true);
    try t.startDrag();
    t.app.endDrag(false);
    t.app.toggleCutPair(0, 1);
    try expectEqual(changes, d.display.real.changes);
    // A search would need memory.
    var failing: std.testing.FailingAllocator = .init(TestApp.gpa, .{ .fail_index = 0 });
    t.app.gpa = failing.allocator();
    defer t.app.gpa = TestApp.gpa;
    for (0..2) |_| try expectEqual(1, t.app.bonds().len);
    for (0..2) |_| try expectEqual(1, (try ref.bonds(t.app.gpa, t.app.bond_params)).len);
}

test "a cut changes what a typed value moves" {
    for ([_]bool{ false, true }) |cut| {
        var t: TestApp = try .init(1);
        defer t.deinit();
        try t.openText("3\n\nH 0 0 0\nH 0.74 0 0\nH 1.48 0 0\n");
        try t.show(0);
        const d = &t.app.doc.?;
        if (cut) t.app.toggleCutPair(1, 2);
        t.setDistance(1);
        const x: f32 = if (cut) 1.48 else 1.74;
        try std.testing.expectApproxEqAbs(x, d.display.real.frame.?.positions[2][0], 1e-4);
    }
}

test "delete translates cuts and its undo translates them and the selection back" {
    var t: TestApp = try .init(1);
    defer t.deinit();
    t.app.session.selection_steps = false;
    try t.openText("5\n\nH 0 0 0\nH 0 0 1\nH 0 0 2\nH 0 0 3\nH 0 0 4\n");
    try t.show(0);
    t.app.toggleCutPair(0, 1);
    t.app.toggleCutPair(2, 3);
    try t.deleteAtom(1);
    try t.expectCuts(&.{.{ 1, 2 }}); // was 2-3
    t.app.toggleCutPair(2, 3); // was 3-4
    t.select(&.{ 3, 0 });
    t.app.undo();
    // Back where they were; the cut on the deleted atom stays gone.
    try t.expectCuts(&.{ .{ 2, 3 }, .{ 3, 4 } });
    try t.expectSelected(&.{ 4, 0 });
}

test "a selection on deleted atoms stays gone when that is undone" {
    var t: TestApp = try .init(1);
    defer t.deinit();
    t.app.session.selection_steps = false;
    try t.show(0);
    try t.deleteAtom(1);
    try t.expectSelected(&.{});
    t.app.undo();
    try t.expectSelected(&.{});
}

test "revert translates cuts and selection, even past the undo limit" {
    for ([_]bool{ false, true }) |past| {
        var t: TestApp = try .init(1);
        defer t.deinit();
        try t.show(0);
        try t.deleteAtom(0);
        if (past) for (0..cv.edit.max_steps) |i| t.setDistance(2 + 0.01 * @as(f64, @floatFromInt(i)));
        t.app.toggleCutPair(0, 1);
        t.select(&.{1});
        t.app.revertFrame();
        try t.expectCuts(&.{.{ 1, 2 }});
        try t.expectSelected(&.{2});
        t.app.undo();
        try t.expectCuts(&.{.{ 0, 1 }});
        try t.expectSelected(&.{1});
    }
}

test "undoing a paste drops cuts and selection on the pasted atoms only" {
    var t: TestApp = try .init(1);
    defer t.deinit();
    t.app.session.selection_steps = false;
    try t.show(0);
    t.app.toggleCutPair(0, 1);
    try t.pasteAtom();
    try t.expectSelected(&.{3});
    t.app.toggleCutPair(2, 3);
    t.app.toggleSelect(1);
    t.app.undo();
    try t.expectCuts(&.{.{ 0, 1 }});
    try t.expectSelected(&.{1});
}

test "redo restores each kind of edit exactly, and the edited state" {
    const Kind = enum { set, drag, paste, delete, revert };
    for ([_]Kind{ .set, .drag, .paste, .delete, .revert }) |kind| {
        errdefer std.debug.print("{t}\n", .{kind});
        var t: TestApp = try .init(1);
        defer t.deinit();
        try t.show(0);
        if (kind == .revert) t.setDistance(1.9);
        switch (kind) {
            .set => t.setDistance(1.5),
            .drag => {
                try t.dragSome();
                t.app.endDrag(true);
            },
            .paste => try t.pasteAtom(),
            .delete => try t.deleteAtom(1),
            .revert => t.app.revertFrame(),
        }
        const d = &t.app.doc.?;
        var after = try d.display.real.frame.?.clone(TestApp.gpa);
        defer after.deinit(TestApp.gpa);
        const origins: ?[]u32 = if (t.app.session.origins(0)) |o| try TestApp.gpa.dupe(u32, o) else null;
        defer if (origins) |o| TestApp.gpa.free(o);
        for (0..2) |_| {
            t.app.undo();
            try t.expectCopyEdited(kind == .revert);
            t.app.redo();
            try t.expectCopyEdited(kind != .revert);
            try std.testing.expectEqualSlices(Vec3, after.positions, d.display.real.frame.?.positions);
            try std.testing.expectEqualSlices(u8, after.numbers, d.display.real.frame.?.numbers);
            try expectEqual(after.energy, d.display.real.frame.?.energy);
            try std.testing.expectEqualDeep(@as(?[]const u32, origins), t.app.session.origins(0));
        }
    }
}

test "redo jumps to the frame it changed and translates cuts and selection" {
    var t: TestApp = try .init(2);
    defer t.deinit();
    t.app.session.selection_steps = false;
    try t.show(1);
    try t.deleteAtom(0);
    t.app.undo();
    t.app.toggleCutPair(1, 2);
    t.select(&.{ 0, 2 });
    t.app.redo();
    try t.expectCuts(&.{.{ 0, 1 }});
    try t.expectSelected(&.{1});

    t.app.undo();
    try t.show(0);
    t.app.redo();
    try t.settle();
    try expectEqual(1, t.app.doc.?.display.real.index);
    try expectEqual(2, t.app.doc.?.display.real.frame.?.len());
}

test "redo aborts a drag and pauses playback" {
    var t: TestApp = try .init(2);
    defer t.deinit();
    try t.show(0);
    try t.dragSome();
    t.app.redo(); // nothing to redo
    try t.expectAborted();
    t.setDistance(1.5);
    t.app.undo();
    try t.dragSome();
    t.app.playing = true;
    t.app.interp_t = 0.2;
    t.app.redo();
    try expect(t.app.drag == null);
    try expect(!t.app.playing);
    try expectEqual(0, t.app.interp_t);
    try std.testing.expectApproxEqAbs(1.5, t.distance(), 1e-5);
}

test "a cancelled drag keeps what can be redone, a completed one doesn't" {
    var t: TestApp = try .init(1);
    defer t.deinit();
    try t.show(0);
    t.setDistance(1.5);
    t.app.undo();
    try t.dragSome();
    t.app.endDrag(false);
    try expect(t.app.canRedo());
    try t.dragSome();
    t.app.endDrag(true);
    try expect(!t.app.canRedo());
}

test "undo and redo keys" {
    try expectEqual(.undo, historyKey(c.SDLK_Z, c.SDL_KMOD_LCTRL));
    try expectEqual(.redo, historyKey(c.SDLK_Z, c.SDL_KMOD_LCTRL | c.SDL_KMOD_RSHIFT));
    try expectEqual(.redo, historyKey(c.SDLK_Y, c.SDL_KMOD_RCTRL));
    try expectEqual(null, historyKey(c.SDLK_X, c.SDL_KMOD_LCTRL));
}

test "each click, lasso, Ctrl+A and clear is one step" {
    var t: TestApp = try .init(1);
    defer t.deinit();
    try t.openRow(1);
    try t.click(2);
    try t.click(0);
    try t.click(2); // deselects it
    try t.lassoAll(true);
    t.esc();
    t.app.expandSelection();
    t.app.clickAt(100, 100, 1); // empty space
    const states = [_][]const u32{ &.{}, &.{2}, &.{ 2, 0 }, &.{0}, &.{ 0, 1, 2 }, &.{}, &.{ 0, 1, 2 }, &.{} };
    for (0..2) |_| {
        var i = states.len;
        while (i > 0) {
            i -= 1;
            try t.expectSelected(states[i]);
            t.app.undo();
        }
        try t.expectSelected(&.{});
        for (states) |state| {
            try t.expectSelected(state);
            t.app.redo();
        }
    }
    try expect(!t.app.session.isEdited(0));
    try t.expectCopyEdited(false);
}

test "cutting, restoring and restoring all cuts are one step each" {
    var t: TestApp = try .init(1);
    defer t.deinit();
    try t.show(0);
    t.app.cutBond(0, 1);
    t.app.cutBond(1, 2);
    t.app.cutBond(0, 1); // restores it
    t.app.cutBond(0, 1);
    t.app.restoreCuts();
    t.app.undo();
    try t.expectCuts(&.{ .{ 0, 1 }, .{ 1, 2 } });
    t.app.undo();
    try t.expectCuts(&.{.{ 1, 2 }});
    t.app.undo();
    try t.expectCuts(&.{ .{ 0, 1 }, .{ 1, 2 } });
    t.app.redo();
    t.app.redo();
    t.app.redo();
    try t.expectCuts(&.{});
    try expect(!t.app.session.isEdited(0));
}

test "gestures that change nothing, frame changes, playback and the camera aren't steps" {
    var t: TestApp = try .init(1);
    defer t.deinit();
    try t.openRow(2);
    try t.click(1);
    try t.lassoAll(false);
    t.app.restoreCuts();
    try t.show(1);
    t.app.togglePlay();
    t.app.togglePlay();
    t.app.camera.orbit(10, 5);
    t.app.fitCamera();
    try t.show(0);
    t.app.undo();
    try t.expectSelected(&.{});
    t.esc();
    t.app.redo();
    try t.expectSelected(&.{1});
}

test "paste and delete are one step that restores the selection and cuts" {
    var t: TestApp = try .init(1);
    defer t.deinit();
    try t.openRow(1);
    try t.click(2);
    try t.click(1);
    t.app.cutBond(1, 2);
    t.app.cutBond(0, 1);
    try t.app.deleteSelection();
    try t.expectCuts(&.{});
    t.app.undo();
    try t.expectSelected(&.{ 2, 1 });
    try t.expectCuts(&.{ .{ 1, 2 }, .{ 0, 1 } });
    t.app.redo();
    try t.expectSelected(&.{});
    try t.expectCuts(&.{});
    t.app.undo();

    try t.pasteAtom();
    try t.expectSelected(&.{3});
    t.app.undo();
    try t.expectSelected(&.{ 2, 1 });
    try t.expectCuts(&.{ .{ 1, 2 }, .{ 0, 1 } });
    t.app.redo();
    try t.expectSelected(&.{3});
    try t.expectCuts(&.{ .{ 1, 2 }, .{ 0, 1 } });
}

test "undoing a delete made before its frame was left restores the selection only" {
    var t: TestApp = try .init(1);
    defer t.deinit();
    try t.openRow(2);
    try t.click(1);
    t.app.cutBond(0, 1);
    try t.app.deleteSelection();
    try t.show(1);
    t.app.undo();
    try t.settle();
    try expectEqual(0, t.app.doc.?.display.real.index);
    try t.expectSelected(&.{1});
    try t.expectCuts(&.{});
}

test "selection steps stay on the frame and don't pause playback, geometry steps jump" {
    var t: TestApp = try .init(1);
    defer t.deinit();
    try t.openRow(2);
    t.setDistance(4);
    t.app.clearSelection();
    try t.click(2);
    try t.show(1);
    try t.click(1);
    t.app.playing = true;
    t.app.undo();
    try t.expectSelected(&.{2});
    t.app.undo();
    try t.expectSelected(&.{});
    try expectEqual(1, t.app.doc.?.current);
    try expect(t.app.playing);
    t.app.undo();
    try t.settle();
    try expectEqual(0, t.app.doc.?.display.real.index);
    try expect(!t.app.playing);
}

test "steps that no longer apply are skipped" {
    var t: TestApp = try .init(1);
    defer t.deinit();
    try t.openText("2\n\nH 0 0 0\nH 3 0 0\n" ++ "2\n\nO 0 0 0\nH 3 0 0\n");
    try t.show(0);
    t.app.fitCamera();
    try t.click(1);
    t.app.cutBond(0, 1);
    try t.show(1); // other numbering; the cut ends
    try t.click(0);
    t.app.undo();
    try t.expectSelected(&.{});
    t.app.undo(); // nothing applies here
    try t.expectSelected(&.{});
    try expect(!t.app.canUndo());
    try t.show(0);
    try t.expectCuts(&.{});
    try expect(!t.app.canUndo()); // nothing selected any more, as before the click
    // Nothing is lost: what applies can still be redone.
    t.app.redo();
    try t.expectCuts(&.{});
    try t.click(1);
    t.app.undo();
    try t.expectSelected(&.{});
}

test "a step that was skipped gives way to one that has an effect" {
    var t: TestApp = try .init(1);
    defer t.deinit();
    try t.openRow(2);
    try t.click(1);
    t.app.cutBond(0, 1);
    try t.show(1);
    t.app.undo(); // past the cut
    try t.expectSelected(&.{});
    try expectEqual(1, t.app.doc.?.display.real.index);
    t.app.redo();
    try t.expectSelected(&.{1});
    try expect(!t.app.canRedo()); // the cut ended
}

test "a hundred geometry steps and a thousand in total" {
    var t: TestApp = try .init(1);
    defer t.deinit();
    try t.openRow(1);
    // Enough to drop the oldest, kept apart from geometry steps.
    for (0..cv.edit.max_total + 50) |_| try t.click(0);
    for (0..cv.edit.max_steps + 1) |i| {
        t.setDistance(4 + 0.01 * @as(f64, @floatFromInt(i)));
        t.app.clearSelection();
    }
    var n: usize = 0;
    while (t.app.session.isEdited(0)) : (n += 1) {
        if (n == cv.edit.max_steps) break;
        t.app.undo();
    }
    // The first geometry step is gone, so it stays edited; the rest are selection steps.
    try expectEqual(cv.edit.max_steps, n);
    try std.testing.expectApproxEqAbs(4, t.distance(), 1e-5);
    while (t.app.canUndo()) : (n += 1) t.app.undo();
    try expectEqual(cv.edit.max_total, n);
    try expect(t.app.session.isEdited(0));
}

test "the oldest selection steps go before any geometry step" {
    var t: TestApp = try .init(1);
    defer t.deinit();
    try t.openRow(1);
    t.setDistance(4);
    t.app.clearSelection();
    for (0..cv.edit.max_total + 5) |_| try t.click(0);
    var n: usize = 0;
    while (t.app.canUndo()) : (n += 1) t.app.undo();
    try expectEqual(cv.edit.max_total, n);
    try expect(!t.app.session.isEdited(0));
}

test "undoing a revert restores the selection and cuts it dropped" {
    var t: TestApp = try .init(1);
    defer t.deinit();
    try t.openRow(1);
    try t.pasteAtom();
    try t.click(0);
    t.app.cutBond(2, 3);
    t.app.revertFrame();
    try t.expectSelected(&.{0});
    try t.expectCuts(&.{});
    t.app.undo();
    try t.expectSelected(&.{ 3, 0 });
    try t.expectCuts(&.{.{ 2, 3 }});
    t.app.redo();
    try t.expectSelected(&.{0});
    try t.expectCuts(&.{});
}

test "steps skipped on the way to a geometry step can be redone" {
    var t: TestApp = try .init(1);
    defer t.deinit();
    try t.openText("3\n\nH 0 0 0\nH 3 0 0\nH 6 0 0\n" ++ "3\n\nO 0 0 0\nH 3 0 0\nH 6 0 0\n");
    try t.show(0);
    t.app.fitCamera();
    t.setDistance(4);
    t.app.clearSelection();
    try t.click(2);
    try t.show(1);
    t.app.undo(); // past the click
    try t.settle();
    try expect(!t.app.session.isEdited(0));
    try t.expectSelected(&.{});
    t.app.redo();
    try expect(t.app.session.isEdited(0));
    t.app.redo();
    try t.expectSelected(&.{2});
}

test "a gesture that can't be recorded changes nothing" {
    var t: TestApp = try .init(1);
    defer t.deinit();
    try t.openRow(1);
    try t.click(2);
    t.app.cutBond(0, 1);
    var failing: std.testing.FailingAllocator = .init(TestApp.gpa, .{ .fail_index = 0 });
    for ([_]bool{ false, true }) |record| {
        const gpa = if (record) &t.app.session.gpa else &t.app.gpa;
        gpa.* = failing.allocator();
        t.app.deselect();
        t.app.cutBond(0, 1);
        t.app.restoreCuts();
        gpa.* = TestApp.gpa;
        try t.expectSelected(&.{2});
        try t.expectCuts(&.{.{ 0, 1 }});
    }
    t.app.undo();
    try t.expectCuts(&.{}); // the last one that was recorded
}

test "a delete or paste that fails changes nothing" {
    for ([_]bool{ false, true }) |paste| for ([_]bool{ false, true }) |in_session| {
        var fail_index: usize = 0;
        while (true) : (fail_index += 1) {
            var t: TestApp = try .init(1);
            defer t.deinit();
            try t.openRow(1);
            try t.click(2);
            t.app.cutBond(0, 1);
            var frag = try t.app.doc.?.display.real.frame.?.subset(TestApp.gpa, &.{0});
            defer frag.deinit(TestApp.gpa);
            var failing: std.testing.FailingAllocator = .init(TestApp.gpa, .{ .fail_index = fail_index });
            const gpa = if (in_session) &t.app.session.gpa else &t.app.gpa;
            gpa.* = failing.allocator();
            if (paste) t.app.appendFragment(frag) catch {} else t.app.deleteSelection() catch {};
            gpa.* = TestApp.gpa;
            if (t.app.session.isEdited(0)) break;
            try expectEqual(3, t.app.doc.?.display.real.frame.?.len());
            try t.expectSelected(&.{2});
            try t.expectCuts(&.{.{ 0, 1 }});
        }
        try expect(fail_index > 0);
    };
}

test "with selection steps off, only geometry is undone" {
    var t: TestApp = try .init(1);
    defer t.deinit();
    t.app.session.selection_steps = false;
    try t.openRow(1);
    t.setDistance(4);
    t.app.clearSelection();
    try t.click(2);
    t.app.cutBond(1, 2);
    t.app.undo();
    try t.expectSelected(&.{2});
    try t.expectCuts(&.{.{ 1, 2 }});
    try expect(!t.app.session.isEdited(0));
    try t.click(0); // doesn't clear what can be redone
    t.app.redo();
    try expect(t.app.session.isEdited(0));
    try expect(!t.app.canRedo());
    try t.app.deleteSelection();
    t.app.undo();
    try t.expectSelected(&.{});
    try t.expectCuts(&.{});
}

test "asking for another frame aborts a drag" {
    var t: TestApp = try .init(2);
    defer t.deinit();
    try t.show(0);
    try t.dragSome();
    t.app.setFrame(0); // already there
    try expect(t.app.drag != null);
    t.app.setFrame(1);
    try t.expectAborted();
    try t.settle();
    try expectEqual(1, t.distance());
}

test "a frame with fewer atoms arriving aborts a drag" {
    var t: TestApp = try .init(1);
    defer t.deinit();
    try t.openText("3\n\nH 0 0 0\nH 0 0 1\nH 0 0 2\n" ++ "1\n\nH 5 5 5\n");
    try t.show(0);
    t.app.setFrame(1); // asked for, but frame 0 is still shown
    try t.dragSome();
    try t.settle();
    try t.expectAborted();
    t.app.dragMotion(0, 0, 0.1, 0);
    try expectEqual(1, t.app.doc.?.display.real.frame.?.len());
    try expectEqual(Vec3{ 5, 5, 5 }, t.app.doc.?.display.real.frame.?.positions[0]);
}

test "starting playback aborts a drag" {
    var t: TestApp = try .init(2);
    defer t.deinit();
    try t.show(0);
    try t.dragSome();
    t.app.togglePlay();
    try t.expectAborted();
    try expect(t.app.playing);
}

test "opening a file that can't be read aborts a drag" {
    var t: TestApp = try .init(2);
    defer t.deinit();
    try t.show(0);
    try t.dragSome();
    t.app.openFile("no/such/file.xyz");
    try t.expectAborted();
}

test "undo and revert abort a drag, then go ahead" {
    for ([_]bool{ false, true }) |revert| {
        var t: TestApp = try .init(1);
        defer t.deinit();
        try t.show(0);
        t.setDistance(1.5);
        try t.startDrag();
        t.app.dragMotion(0, 0, 0.1, 0);
        if (revert) t.app.revertFrame() else t.app.undo();
        try expect(t.app.drag == null);
        try expect(!t.app.session.isEdited(0));
        try expectEqual(1, t.distance());
        if (revert) t.app.undo();
        if (revert) t.app.undo();
        try t.expectAborted();
    }
}

test "undo with nothing to undo aborts a drag" {
    var t: TestApp = try .init(1);
    defer t.deinit();
    try t.show(0);
    try t.dragSome();
    t.app.undo();
    try t.expectAborted();
}

test "paste and delete abort a drag, then go ahead on the atoms as they were" {
    for ([_]bool{ false, true }) |delete| {
        var t: TestApp = try .init(1);
        defer t.deinit();
        try t.show(0);
        t.app.toggleSelect(2);
        try t.dragSome();
        if (delete) {
            try t.app.deleteSelection();
        } else {
            var frag = try t.app.doc.?.display.real.frame.?.subset(TestApp.gpa, &.{0});
            defer frag.deinit(TestApp.gpa);
            try t.app.appendFragment(frag);
        }
        try expect(t.app.drag == null);
        const f = t.app.doc.?.display.real.frame.?;
        try expectEqual(@as(usize, if (delete) 2 else 4), f.len());
        try expectEqual(Vec3{ 0, 0, 1 }, f.positions[1]);
        t.app.undo();
        try t.expectAborted();
    }
}

test "closing aborts a drag" {
    var t: TestApp = try .init(1);
    defer t.deinit();
    try t.show(0);
    try t.dragSome();
    t.app.closeDocument();
    try expect(t.app.drag == null);
    try expect(!t.app.canUndo());
}

test "a completed drag is one geometry step, a cancelled one none" {
    var t: TestApp = try .init(1);
    defer t.deinit();
    try t.show(0);
    try t.dragSome();
    t.app.dragMotion(0, 0, 0.1, 0);
    t.app.endDrag(false);
    try t.expectAborted();
    try t.dragSome();
    t.app.dragMotion(0, 0, 0.1, 0);
    t.app.endDrag(true);
    try t.expectCopyEdited(true);
    try expectEqual(null, t.app.doc.?.display.real.frame.?.energy);
    t.app.undo();
    try t.expectAborted();
}

test "an edit during interpolated playback pauses it and applies to the step it plays from" {
    const Kind = enum { drag, set, paste, delete };
    for ([_]Kind{ .drag, .set, .paste, .delete }) |kind| for ([_]f32{ 0.3, 0.7 }) |at| {
        errdefer std.debug.print("{t} at {d}\n", .{ kind, at });
        var t: TestApp = try .init(1);
        defer t.deinit();
        try t.playBlend(at);
        t.app.picks.selection.clearRetainingCapacity();
        switch (kind) {
            .drag => {
                try t.startDrag();
                t.app.dragMotion(0, 0, 0.1, 0);
                t.app.endDrag(true);
            },
            .set => t.setDistance(5),
            .paste => {
                var frag = try t.app.doc.?.display.real.frame.?.subset(TestApp.gpa, &.{0});
                defer frag.deinit(TestApp.gpa);
                try t.app.appendFragment(frag);
            },
            .delete => {
                t.app.toggleSelect(1);
                try t.app.deleteSelection();
            },
        }
        const d = &t.app.doc.?;
        try expect(!t.app.playing);
        try expectEqual(0, t.app.interp_t);
        try expectEqual(0, d.current);
        try expectEqual(0, d.display.real.index);
        try expect(t.app.session.isEdited(0));
        try expect(!t.app.session.isEdited(1));
        // Atom 0 is where that step has it (none of these move it).
        try expectEqual(Vec3{ 0, 0, 0 }, d.display.real.frame.?.positions[0]);
    };
}

test "an edit while playback waits for the next frame applies to the one on screen" {
    var t: TestApp = try .init(3);
    defer t.deinit();
    try t.show(0);
    t.app.playing = true;
    t.app.doc.?.current = 1; // not loaded yet
    t.setDistance(1.5);
    try expect(!t.app.playing);
    try expectEqual(0, t.app.doc.?.current);
    try expect(t.app.session.isEdited(0));
}

test "undo and revert during playback pause it" {
    for ([_]bool{ false, true }) |revert| {
        var t: TestApp = try .init(2);
        defer t.deinit();
        try t.show(1);
        t.setDistance(1.5);
        t.app.playing = true;
        t.app.interp_t = 0.2;
        if (revert) t.app.revertFrame() else t.app.undo();
        try expect(!t.app.playing);
        try expectEqual(0, t.app.interp_t);
        try expectEqual(1, t.app.doc.?.current);
        try expect(!t.app.session.isEdited(1));
    }
}

test "revert during a blend reverts the frame it is offered for" {
    var t: TestApp = try .init(1);
    defer t.deinit();
    try t.playBlend(0);
    t.setDistance(5);
    t.app.playing = true;
    t.app.interp_t = 0.7;
    for (0..2000) |_| {
        t.app.updateNextFrame();
        if (t.app.nextReady()) break;
        try TestApp.io.sleep(.fromMilliseconds(1), .awake);
    }
    try expect(t.app.nextReady());
    t.app.revertFrame();
    try expect(!t.app.session.isEdited(0));
    try expectEqual(0, t.app.doc.?.current);
    try expectEqual(0, t.app.interp_t);
    try expect(!t.app.playing);
}

test "pausing floors, however near the next step is, and playing goes on from there" {
    for ([_]f32{ 0.3, 0.7, 0.99 }) |at| {
        var t: TestApp = try .init(1);
        defer t.deinit();
        try t.playBlend(at);
        t.app.togglePlay();
        try expectEqual(0, t.app.doc.?.current);
        try expectEqual(0, t.app.doc.?.display.real.index);
        try expectEqual(0, t.app.interp_t);
        try expectEqual(0, t.app.drawnPositions().?[0][1]);
        t.app.togglePlay();
        try expectEqual(0, t.app.doc.?.current);
        try expectEqual(0, t.app.interp_t);
    }
}

test "data is attached, given lanes, removed, and goes with the file" {
    var t: TestApp = try .init(101);
    defer t.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(TestApp.io, .{ .sub_path = "COLVAR", .data = "#! FIELDS time cv metad.bias\n0 1 2\n10 3 4\n20 5 6\n30 7 8\n40 9 10\n50 11 12\n60 1 1\n70 1 1\n80 1 1\n90 1 1\n100 13 14\n" });
    try tmp.dir.writeFile(TestApp.io, .{ .sub_path = "HILLS", .data = "#! FIELDS time height\n0 1\n" });
    try tmp.dir.writeFile(TestApp.io, .{ .sub_path = "notes.txt", .data = "just words\n" });
    try tmp.dir.writeFile(TestApp.io, .{ .sub_path = "mol.xyz", .data = "1\n\nH 0 0 0\n" });
    var buf: [128]u8 = undefined;
    const dir = try std.fmt.bufPrint(&buf, ".zig-cache/tmp/{s}", .{&tmp.sub_path});
    var path_buf: [160]u8 = undefined;
    const colvar = try std.fmt.bufPrint(&path_buf, "{s}/COLVAR", .{dir});
    const s = &t.app.data;

    data_mod.drop(&t.app, colvar);
    try expectEqual(1, s.sources.items.len);
    data_mod.attach(&t.app, colvar); // again
    try expectEqual(1, s.sources.items.len);
    try expectEqual(.refusal, t.app.messages.last.?.kind);
    for (0..5000) |_| {
        if (!s.reading()) break;
        try TestApp.io.sleep(.fromMilliseconds(1), .awake);
    }
    try expect(try s.addLane(TestApp.gpa, "cv"));
    try expect(try s.addLane(TestApp.gpa, "metad.bias"));
    try expect(!try s.addLane(TestApp.gpa, "nothing"));
    try expectEqual(2, s.lanes.items.len);
    // 10 frames per row: values floor.
    const lanes_mod = @import("lanes.zig");
    try expectEqual(1, lanes_mod.valueAt(&t.app, s.lanes.items[0], 9.9).?);
    try expectEqual(3, lanes_mod.valueAt(&t.app, s.lanes.items[0], 10).?);
    try expectEqual(13, lanes_mod.valueAt(&t.app, s.lanes.items[0], 100).?);
    try s.toggleLane(TestApp.gpa, s.sources.items[0], 1);
    try expectEqual(1, s.lanes.items.len);

    // A folder offers what it has that isn't attached, and attaches nothing.
    data_mod.drop(&t.app, dir);
    try expectEqual(1, s.offered.items.len);
    try expectEqual(1, s.sources.items.len);
    try expect(t.app.leaving == null);
    s.detach(0);
    data_mod.drop(&t.app, dir);
    try expectEqual(2, s.offered.items.len);
    // Attached some other way, by another spelling: no longer offered.
    const hills = try std.fmt.bufPrint(&path_buf, "{s}/./HILLS", .{dir});
    data_mod.drop(&t.app, hills);
    try expectEqual(1, s.offered.items.len);
    try expect(std.mem.endsWith(u8, s.offered.items[0], "COLVAR"));
    s.detach(0);
    try expectEqual(0, s.sources.items.len);
    try expectEqual(0, s.lanes.items.len);

    const notes = try std.fmt.bufPrint(&path_buf, "{s}/notes.txt", .{dir});
    data_mod.attach(&t.app, notes);
    for (0..5000) |_| {
        if (!s.reading()) break;
        try TestApp.io.sleep(.fromMilliseconds(1), .awake);
    }
    // A structure is opened, and takes the data with it.
    const mol = try std.fmt.bufPrint(&path_buf, "{s}/mol.xyz", .{dir});
    data_mod.drop(&t.app, mol);
    try expectEqual(1, t.app.doc.?.frameCount());
    try expectEqual(0, s.sources.items.len);
    try expectEqual(0, s.offered.items.len);
    t.app.closeDocument();
    data_mod.attach(&t.app, mol);
    try expectEqual(.refusal, t.app.messages.last.?.kind);
}

test "attaching that fails says why and leaves everything as it was" {
    var t: TestApp = try .init(11);
    defer t.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(TestApp.io, .{ .sub_path = "good", .data = "a b\n1 2\n3 4\n" });
    try tmp.dir.writeFile(TestApp.io, .{ .sub_path = "notes.txt", .data = "Some words here.\nAnd some more.\n" });
    try tmp.dir.writeFile(TestApp.io, .{ .sub_path = "half", .data = "#! FIELDS time x\n0 1\n#! FIELDS time y\n" });
    var buf: [128]u8 = undefined;
    const dir = try std.fmt.bufPrint(&buf, ".zig-cache/tmp/{s}", .{&tmp.sub_path});
    var path_buf: [160]u8 = undefined;
    const s = &t.app.data;

    data_mod.attach(&t.app, try std.fmt.bufPrint(&path_buf, "{s}/notes.txt", .{dir}));
    try expectEqual(.refusal, t.app.messages.last.?.kind);
    data_mod.attach(&t.app, dir);
    try expectEqual(.refusal, t.app.messages.last.?.kind);
    data_mod.attach(&t.app, "no/such/file");
    try expectEqual(.failure, t.app.messages.last.?.kind);
    try expectEqual(0, s.sources.items.len);

    // A file that fails later is named, once.
    data_mod.attach(&t.app, try std.fmt.bufPrint(&path_buf, "{s}/half", .{dir}));
    for (0..5000) |_| {
        if (!s.reading()) break;
        try TestApp.io.sleep(.fromMilliseconds(1), .awake);
    }
    data_mod.update(&t.app);
    try expectEqual(.failure, t.app.messages.last.?.kind);
    try std.testing.expectEqualStrings("half: its variables change halfway (1 sample read)", t.app.messages.last.?.text());
    t.app.messages = .{};
    data_mod.update(&t.app);
    try expect(t.app.messages.last == null);
    s.detach(0);

    // Running out of memory anywhere.
    const good = try std.fmt.bufPrint(&path_buf, "{s}/good", .{dir});
    data_mod.drop(&t.app, dir);
    const offered = s.offered.items.len;
    try expect(offered > 0);
    var fail_index: usize = 0;
    while (true) : (fail_index += 1) {
        var failing: std.testing.FailingAllocator = .init(TestApp.gpa, .{ .fail_index = fail_index });
        t.app.gpa = failing.allocator();
        data_mod.drop(&t.app, dir);
        t.app.gpa = TestApp.gpa;
        try expectEqual(offered, s.offered.items.len);
        if (!failing.has_induced_failure) break;
    }
    var attached = false;
    for (0..20) |i| {
        var failing: std.testing.FailingAllocator = .init(TestApp.gpa, .{ .fail_index = i });
        t.app.gpa = failing.allocator();
        data_mod.attach(&t.app, good);
        if (s.sources.items.len > 0) {
            for (0..5000) |_| {
                if (!s.reading()) break;
                try TestApp.io.sleep(.fromMilliseconds(1), .awake);
            }
            s.detach(0);
            attached = true;
        } else try expectEqual(.failure, t.app.messages.last.?.kind);
        t.app.gpa = TestApp.gpa;
    }
    try expect(attached);

    data_mod.attach(&t.app, good);
    var failing: std.testing.FailingAllocator = .init(TestApp.gpa, .{ .fail_index = 0 });
    s.lanes.clearAndFree(TestApp.gpa);
    try std.testing.expectError(error.OutOfMemory, s.toggleLane(failing.allocator(), s.sources.items[0], 1));
    try expectEqual(0, s.lanes.items.len);
}

test "a data dialog's answer isn't for a file opened meanwhile" {
    var t: TestApp = try .init(11);
    defer t.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(TestApp.io, .{ .sub_path = "good", .data = "a b\n1 2\n" });
    const s = &t.app.data;
    for ([_]bool{ false, true }) |reopened| {
        s.dialog_document = t.app.documents_opened;
        const path = try std.fmt.bufPrint(&s.dialog_paths, ".zig-cache/tmp/{s}/good\x00", .{&tmp.sub_path});
        s.dialog_len = path.len;
        s.dialog_open.store(true, .release);
        s.dialog_ready.store(true, .release);
        if (reopened) try t.open(5);
        data_mod.update(&t.app);
        try expectEqual(@as(usize, if (reopened) 0 else 1), s.sources.items.len);
        try expect(!s.dialog_open.load(.acquire));
    }
}

test "the timeline's window: a new file's, following, and pans that hold" {
    const Window = cv.window.Window;
    var t: TestApp = try .init(100);
    defer t.deinit();
    const s = &t.app.timeline;
    s.initial = .{ 20, 30 };
    try t.show(0);
    s.follow(&t.app, &t.app.doc.?);
    try expectEqual(Window{ .lo = 20, .hi = 30 }, s.window);
    // Steps and jumps bring the playhead into view; scrubbing doesn't scroll.
    try t.show(60);
    s.follow(&t.app, &t.app.doc.?);
    try expect(s.window.contains(60));
    t.app.plot_drag = 64;
    const held = s.window;
    try t.show(64);
    s.follow(&t.app, &t.app.doc.?);
    try expectEqual(held, s.window);
    t.app.plot_drag = null;
    // Panned away while playing between two frames, then paused.
    t.app.interpolate = true;
    t.app.playing = true;
    t.app.interp_t = 0.7;
    try t.waitForNext();
    s.follow(&t.app, &t.app.doc.?);
    s.window = .between(0, 10, 100);
    t.app.togglePlay();
    s.follow(&t.app, &t.app.doc.?);
    try expectEqual(Window{ .lo = 0, .hi = 10 }, s.window);
    // Another file has its own.
    try t.open(50);
    try t.show(0);
    s.follow(&t.app, &t.app.doc.?);
    try expectEqual(Window.all(50), s.window);
}

test "the playhead rests between frames, and everything floors" {
    var t: TestApp = try .init(20);
    defer t.deinit();
    const d = &t.app.doc.?;
    t.app.goTo(2.25);
    try t.settle();
    try expectEqual(2, d.current);
    try expectEqual(2.25, plot_mod.playhead(&t.app, d));
    try expectEqual(2, d.display.real.index);
    // Editing edits that frame.
    t.setDistance(3);
    try expect(t.app.session.isEdited(2));
    // Any other way to a frame is to the frame itself, also back to this one.
    t.app.goTo(2.25);
    t.app.setFrame(2);
    try expectEqual(2, plot_mod.playhead(&t.app, d));
    t.app.goTo(2.25);
    d.current = 5; // as playback does
    try expectEqual(5, plot_mod.playhead(&t.app, d));
    t.app.goTo(2.25);
    t.app.togglePlay();
    t.app.togglePlay();
    try expectEqual(@floor(plot_mod.playhead(&t.app, d)), plot_mod.playhead(&t.app, d));
    t.app.goTo(99.5);
    try expectEqual(19, plot_mod.playhead(&t.app, d));
    t.app.goTo(-3);
    try expectEqual(0, plot_mod.playhead(&t.app, d));
    t.app.goTo(std.math.nan(f64));
    try expectEqual(0, plot_mod.playhead(&t.app, d));
    t.app.goTo(6.9999999999);
    try expectEqual(7, plot_mod.playhead(&t.app, d));
    // Another file starts at its beginning.
    t.app.goTo(0.5);
    try t.open(5);
    try expectEqual(0, plot_mod.playhead(&t.app, &t.app.doc.?));
}

test "back from between two frames is to the first of them, and playing goes on at a whole frame" {
    var t: TestApp = try .init(20);
    defer t.deinit();
    const d = &t.app.doc.?;
    t.app.goTo(2.25);
    t.app.stepBack(false);
    try expectEqual(2, plot_mod.playhead(&t.app, d));
    t.app.stepBack(false);
    try expectEqual(1, plot_mod.playhead(&t.app, d));
    t.app.playing = true;
    t.app.goTo(6);
    try expect(t.app.playing);
    t.app.goTo(6.5);
    try expect(!t.app.playing);
}

test "plots from the top: the energy, if shown, then the lanes" {
    var t: TestApp = try .init(5);
    defer t.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(TestApp.io, .{ .sub_path = "d", .data = "a b\n1 2\n3 4\n" });
    var buf: [128]u8 = undefined;
    const s = &t.app.data;
    data_mod.attach(&t.app, try std.fmt.bufPrint(&buf, ".zig-cache/tmp/{s}/d", .{&tmp.sub_path}));
    try expectEqual(&s.energy_slot, s.slot(0).?);
    try expect(s.slot(1) == null);
    try expect(try s.addLane(TestApp.gpa, "a") and try s.addLane(TestApp.gpa, "b"));
    try expectEqual(&s.lanes.items[1].slot, s.slot(2).?);
    s.show_energy = false;
    try expectEqual(&s.lanes.items[0].slot, s.slot(0).?);
    try expect(s.slot(2) == null);
    // Heights go with their lane, and a new file starts afresh.
    s.lanes.items[1].slot.resize(9);
    try s.toggleLane(TestApp.gpa, s.sources.items[0], 0);
    try expectEqual(9, s.slot(0).?.height);
    s.energy_slot.collapsed = true;
    try t.open(3);
    try expect(s.show_energy and !s.energy_slot.collapsed);
}

test "F fits the selection, with room around one atom, or everything without one" {
    var t: TestApp = try .init(1);
    defer t.deinit();
    try t.show(0);
    t.app.fitSelection();
    const all = t.app.camera;
    // Atoms at z = 0, 1, 2: everything is around the middle one.
    try std.testing.expectApproxEqAbs(1, all.target[2], 1e-4);
    t.select(&.{2});
    t.app.fitSelection();
    try std.testing.expectApproxEqAbs(2, t.app.camera.target[2], 1e-4);
    // One atom is no smaller on screen than the least radius.
    var least = t.app.camera;
    least.fit(.{ 0, 0, 2 }, least_fit_radius, t.app.room());
    try std.testing.expectApproxEqAbs(least.distance, t.app.camera.distance, 1e-4);
    // As asked for: once, then everything again when nothing is selected.
    t.app.clearSelection();
    t.app.requestFit();
    t.app.fitIfAsked();
    try expect(!t.app.doc.?.needs_fit);
    try std.testing.expectApproxEqAbs(all.distance, t.app.camera.distance, 1e-4);
    try expect(!t.app.doc.?.fit_selection);
}

test "a right press let go where it was is a click, for the timeline's menu; a right drag isn't" {
    var t: TestApp = try .init(20);
    defer t.deinit();
    var up = std.mem.zeroes(c.SDL_Event);
    up.type = c.SDL_EVENT_MOUSE_BUTTON_UP;
    up.button.button = c.SDL_BUTTON_RIGHT;
    var move = std.mem.zeroes(c.SDL_Event);
    move.type = c.SDL_EVENT_MOUSE_MOTION;
    move.motion.state = c.SDL_BUTTON_RMASK;
    for ([_]f32{ 0, 0.5, 5 }) |dx| {
        t.app.timeline.right_click = false;
        t.app.fine_scrub = 0;
        t.app.fine_scrub_travel = 0;
        move.motion.xrel = dx;
        if (dx > 0) t.app.handleEvent(&move, true, false);
        t.app.handleEvent(&up, true, false);
        try expect(t.app.fine_scrub == null);
        try expectEqual(dx < 2, t.app.timeline.right_click);
    }
}

test "the reference's bonds, frozen, are the ones drawn, in the colours they had there" {
    var t: TestApp = try .init(2);
    defer t.deinit();
    try t.show(0);
    const before = t.app.bonds();
    try expect(before.len > 0);
    const kept = before[0];
    t.app.setReference();
    try t.show(1);
    // Pulled apart here.
    t.select(&.{ kept.a, kept.b });
    t.app.applyEdit(.{ .distance = 4 });
    t.app.clearSelection();
    t.app.updateDiff();
    const has = struct {
        fn f(list: []const cv.bonds.Bond, a: u32, b: u32) ?cv.bonds.Bond {
            for (list) |x| if (@min(x.a, x.b) == @min(a, b) and @max(x.a, x.b) == @max(a, b)) return x;
            return null;
        }
    }.f;
    try expectEqual(null, has(t.app.bonds(), kept.a, kept.b));
    t.app.diff.?.frozen_bonds = true;
    try expectEqual(kept.character, has(t.app.bonds(), kept.a, kept.b).?.character);
    t.app.diff.?.frozen_bonds = false;
    try expectEqual(null, has(t.app.bonds(), kept.a, kept.b));
}

test "a marked range has the min and max of each lane's samples in it, and is the open file's" {
    var f: RecallFiles = try .init();
    defer f.deinit();
    // 11 rows of b = 2 * i, a row per frame.
    try f.table("colvar", "time b");
    var t: TestApp = try .init(1);
    defer t.deinit();
    t.app.openFile(try f.path("run.xyz"));
    data_mod.attach(&t.app, try f.path("colvar"));
    try readAll(&t.app);
    try expect(try t.app.data.addLane(TestApp.gpa, "b"));
    const lane = t.app.data.lanes.items[0];
    const over = @import("lanes.zig").rangeOver(&t.app, lane, .{ 3, 7 });
    try expectEqual(6, over.lo);
    try expectEqual(14, over.hi);
    // As marked: none until it spans frames, and not another file's.
    const s = &t.app.timeline;
    s.range = .{ 4, 4 };
    s.range_document = t.app.documents_opened;
    try expectEqual(null, plot_mod.markedRange(&t.app));
    s.range = .{ 3, 7 };
    try expectEqual([2]usize{ 3, 7 }, plot_mod.markedRange(&t.app).?);
    t.app.openFile(try f.path("run.xyz"));
    try expectEqual(null, plot_mod.markedRange(&t.app));
}

test "the timeline's tooltip names a frame by its title, without its energy" {
    var t: TestApp = try .init(1);
    defer t.deinit();
    try t.openText("1\nscan step 1 energy=-3\nH 0 0 0\n1\nLattice=\"1 0 0 0 1 0 0 0 1\" scan step 2\nH 0 0 0\n1\nenergy=-1\nH 0 0 0\n");
    const d = &t.app.doc.?;
    try std.testing.expectEqualStrings("scan step 1", plot_mod.frameTitle(&t.app, d, 0));
    try std.testing.expectEqualStrings("scan step 2", plot_mod.frameTitle(&t.app, d, 1));
    try std.testing.expectEqualStrings("", plot_mod.frameTitle(&t.app, d, 2));
    // Another file, another title for the same frame number.
    try t.openText("1\nother\nH 0 0 0\n");
    try std.testing.expectEqualStrings("other", plot_mod.frameTitle(&t.app, &t.app.doc.?, 0));
}

test "+ and - zoom the timeline at the playhead, if it is in view" {
    var t: TestApp = try .init(101);
    defer t.deinit();
    const s = &t.app.timeline;
    s.window = .all(101);
    try t.show(80);
    plot_mod.zoomKey(&t.app, 2);
    try expectEqual(50, s.window.span());
    try expect(s.window.containsAt(80));
    plot_mod.zoomKey(&t.app, 0.5);
    try expectEqual(100, s.window.span());
    // Out of view, at the middle.
    s.window = .between(0, 20, 101);
    plot_mod.zoomKey(&t.app, 2);
    try expectEqual([2]f64{ 5, 15 }, [2]f64{ s.window.lo, s.window.hi });
}

/// Files for remembering tests, in a folder of their own.
const RecallFiles = struct {
    tmp: std.testing.TmpDir,
    bufs: [8][160]u8 = undefined,
    used: usize = 0,

    fn init() !RecallFiles {
        var f: RecallFiles = .{ .tmp = std.testing.tmpDir(.{}) };
        errdefer f.tmp.cleanup();
        var text: Io.Writer.Allocating = .init(TestApp.gpa);
        defer text.deinit();
        for (0..11) |i| try text.writer.print("3\nenergy={d}\nH 0 0 0\nH 0 0 1\nH 0 0 2\n", .{i});
        try f.tmp.dir.writeFile(TestApp.io, .{ .sub_path = "run.xyz", .data = text.written() });
        return f;
    }

    fn deinit(f: *RecallFiles) void {
        f.tmp.cleanup();
    }

    /// A table of 11 rows with these columns.
    fn table(f: *RecallFiles, name: []const u8, header: []const u8) !void {
        var text: Io.Writer.Allocating = .init(TestApp.gpa);
        defer text.deinit();
        try text.writer.print("{s}\n", .{header});
        const columns = std.mem.count(u8, header, " ") + 1;
        for (0..11) |i| {
            for (0..columns) |k| try text.writer.print("{s}{d}", .{ if (k > 0) " " else "", i * (k + 1) });
            try text.writer.writeAll("\n");
        }
        try f.tmp.dir.writeFile(TestApp.io, .{ .sub_path = name, .data = text.written() });
    }

    fn path(f: *RecallFiles, name: []const u8) ![]const u8 {
        defer f.used = (f.used + 1) % f.bufs.len;
        return std.fmt.bufPrint(&f.bufs[f.used], ".zig-cache/tmp/{s}/{s}", .{ &f.tmp.sub_path, name });
    }

    fn keeper(f: *RecallFiles) !cv.recall.Keeper {
        return .init(TestApp.io, TestApp.gpa, try f.path("remembered"));
    }
};

fn readAll(app: *App) !void {
    for (0..5000) |_| {
        // As each UI frame does.
        data_mod.update(app);
        if (!app.data.reading()) return;
        try TestApp.io.sleep(.fromMilliseconds(1), .awake);
    }
    return error.TestTimeout;
}

fn sourceNamed(app: *App, name: []const u8) ?*cv.attached.Attached {
    for (app.data.sources.items) |a| if (std.mem.eql(u8, std.fs.path.basename(a.path), name)) return a;
    return null;
}

test "a trajectory brings back its data, lanes, axis and window; a changed file is unconfirmed, a missing one keeps its place" {
    var f: RecallFiles = try .init();
    defer f.deinit();
    try f.table("colvar", "time d1");
    try f.table("hills", "time height");
    try f.table("gone", "time g");
    var t: TestApp = try .init(1);
    defer t.deinit();
    t.app.keeper = try f.keeper();

    t.app.openFile(try f.path("run.xyz"));
    try expectEqual(11, t.app.doc.?.frameCount());
    // Offered in the Data panel, which opens for them; not attached.
    try expectEqual(3, t.app.data.offered.items.len);
    try expect(t.app.data.found_beside and t.app.data.show_panel);
    try expectEqual(0, t.app.data.sources.items.len);
    for ([_][]const u8{ "colvar", "hills", "gone" }) |name| data_mod.attach(&t.app, try f.path(name));
    try expectEqual(0, t.app.data.offered.items.len);
    try readAll(&t.app);
    const s = &t.app.data;
    for ([_][]const u8{ "d1", "height", "g" }) |name| try expect(try s.addLane(TestApp.gpa, name));
    s.lanes.items[0].slot.resize(7);
    s.lanes.items[1].points = true;
    try expect(s.chooseAxis("d1"));
    for (s.sources.items) |a| {
        a.lock();
        defer a.unlock();
        a.confirm(11);
    }
    t.app.timeline.initial = .{ 2, 8 };
    // The user said its unit isn't known, which is a choice too.
    sourceNamed(&t.app, "hills").?.unit = .{ .origin = .user };
    t.app.closeDocument();

    // Since: one changed, one gone.
    try f.table("hills", "time height more");
    try f.tmp.dir.deleteFile(TestApp.io, "gone");
    t.app.openFile(try f.path("run.xyz"));
    try readAll(&t.app);
    try expectEqual(2, s.sources.items.len);
    try expectEqual(1, s.missing.items.len);
    try expectEqual(2, s.missing.items[0].place);
    try expectEqual(1, s.missing.items[0].lanes.len);
    // Not offered again.
    try expectEqual(0, s.offered.items.len);
    const colvar = sourceNamed(&t.app, "colvar").?;
    const hills = sourceNamed(&t.app, "hills").?;
    try expect(colvar.aligned(11).confirmed and !colvar.changed);
    try expect(!hills.aligned(11).confirmed and hills.changed);
    try expect(hills.unit.origin == .user and hills.unit.unit == null);
    try expectEqual(2, s.lanes.items.len);
    try expectEqual(7, s.lanes.items[0].slot.height);
    try expect(s.lanes.items[1].points);
    try std.testing.expectEqualDeep(data_mod.AxisChoice{ .variable = .{ .source = colvar, .column = 1 } }, s.axis.?);
    try expectEqual([2]f64{ 2, 8 }, t.app.timeline.initial.?);
    try expectEqual(.refusal, t.app.messages.last.?.kind);

    // Kept while missing, through another close.
    t.app.closeDocument();
    t.app.openFile(try f.path("run.xyz"));
    try readAll(&t.app);
    try expectEqual(1, s.missing.items.len);
    try expectEqual(2, s.lanes.items.len);
    // Found somewhere else: its lane is back, where it was.
    try f.table("found", "time g");
    recall_mod.locate(&t.app, 0, try f.path("found"));
    try readAll(&t.app);
    try expectEqual(0, s.missing.items.len);
    try expectEqual(3, s.sources.items.len);
    try expectEqual(3, s.lanes.items.len);
    try std.testing.expectEqualStrings("g", s.lanes.items[2].source.table.columns[s.lanes.items[2].column].name);
    // Not the file that was remembered.
    try expect(!s.lanes.items[2].source.aligned(11).confirmed);

    // The trajectory changed: none of them is surely in its place.
    for (s.sources.items) |a| {
        a.lock();
        defer a.unlock();
        a.confirm(11);
    }
    t.app.closeDocument();
    var text: Io.Writer.Allocating = .init(TestApp.gpa);
    defer text.deinit();
    for (0..12) |i| try text.writer.print("3\nenergy={d}\nH 0 0 0\nH 0 0 1\nH 0 0 2\n", .{i});
    try f.tmp.dir.writeFile(TestApp.io, .{ .sub_path = "run.xyz", .data = text.written() });
    t.app.openFile(try f.path("run.xyz"));
    try readAll(&t.app);
    try expectEqual(3, s.sources.items.len);
    for (s.sources.items) |a| try expect(a.changed and !a.aligned(12).confirmed);
}

test "reload keeps what still exists, says what doesn't, and what was confirmed stays so" {
    var f: RecallFiles = try .init();
    defer f.deinit();
    try f.table("colvar", "time d1 d2");
    var t: TestApp = try .init(1);
    defer t.deinit();
    // Without remembering, as in scripted runs.
    t.app.openFile(try f.path("run.xyz"));
    try expect(t.app.doc.?.remembered_as != null);
    try expectEqual(0, t.app.data.offered.items.len);
    data_mod.attach(&t.app, try f.path("colvar"));
    try readAll(&t.app);
    const s = &t.app.data;
    try expect(try s.addLane(TestApp.gpa, "d1"));
    try expect(try s.addLane(TestApp.gpa, "d2"));
    s.sources.items[0].confirm(11);
    try t.show(4);

    try f.table("colvar", "time d2 d3");
    t.app.leave(.reload);
    try readAll(&t.app);
    try expectEqual(1, s.sources.items.len);
    try expectEqual(1, s.lanes.items.len);
    try std.testing.expectEqualStrings("d2", s.lanes.items[0].source.table.columns[s.lanes.items[0].column].name);
    try expect(s.sources.items[0].aligned(11).confirmed and !s.sources.items[0].changed);
    try expectEqual(4, t.app.doc.?.current);
    try expectEqual(.refusal, t.app.messages.last.?.kind);
    try expect(std.mem.indexOf(u8, t.app.messages.last.?.text(), "d1 of colvar") != null);
}

test "remembering that fails says so, and is done with the next" {
    var f: RecallFiles = try .init();
    defer f.deinit();
    try f.table("colvar", "time d1");
    var t: TestApp = try .init(1);
    defer t.deinit();
    t.app.keeper = try .init(TestApp.io, TestApp.gpa, try f.path("later/remembered"));
    t.app.openFile(try f.path("run.xyz"));
    data_mod.attach(&t.app, try f.path("colvar"));
    try readAll(&t.app);
    t.app.closeDocument();
    try expectEqual(.failure, t.app.messages.last.?.kind);
    try f.tmp.dir.createDir(TestApp.io, "later", .default_dir);
    t.app.openFile(try f.path("run.xyz"));
    try readAll(&t.app);
    // Still known, from what is pending.
    try expectEqual(1, t.app.data.sources.items.len);
    t.app.closeDocument();
    try expectEqual(0, t.app.keeper.?.pending.items.len);
    var again: cv.recall.Keeper = try .init(TestApp.io, TestApp.gpa, try f.path("later/remembered"));
    defer again.deinit();
    var arena: std.heap.ArenaAllocator = .init(TestApp.gpa);
    defer arena.deinit();
    const run = try Io.Dir.cwd().realPathFileAlloc(TestApp.io, try f.path("run.xyz"), arena.allocator());
    const e = (try again.recall(arena.allocator(), run)).?;
    try expectEqual(1, e.sources.len);
}

test "stale values: of edited frames, at once through undo, redo and revert; never saved or copied" {
    var t: TestApp = try .init(11);
    defer t.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var text: Io.Writer.Allocating = .init(TestApp.gpa);
    defer text.deinit();
    try text.writer.writeAll("a b\n");
    for (0..11) |i| try text.writer.print("{d} {d}\n", .{ i, 10 * i });
    try tmp.dir.writeFile(TestApp.io, .{ .sub_path = "d", .data = text.written() });
    var buf: [128]u8 = undefined;
    data_mod.attach(&t.app, try std.fmt.bufPrint(&buf, ".zig-cache/tmp/{s}/d", .{&tmp.sub_path}));
    const s = &t.app.data;
    for (0..5000) |_| {
        if (!s.reading()) break;
        try TestApp.io.sleep(.fromMilliseconds(1), .awake);
    }
    try expect(try s.addLane(TestApp.gpa, "b"));
    const lane = s.lanes.items[0];
    const lanes_mod = @import("lanes.zig");
    try t.show(2);
    try expect(!lanes_mod.staleAt(&t.app, lane, 2));
    t.setDistance(3);
    try expect(lanes_mod.staleAt(&t.app, lane, 2));
    try expect(!lanes_mod.staleAt(&t.app, lane, 1) and !lanes_mod.staleAt(&t.app, lane, 3));
    // The value is kept.
    try expectEqual(20, lanes_mod.valueAt(&t.app, lane, 2).?);
    t.app.undo();
    try expect(!lanes_mod.staleAt(&t.app, lane, 2));
    t.app.redo();
    try expect(lanes_mod.staleAt(&t.app, lane, 2));
    // Copied and saved without the file's energy, which the frame had.
    const copied = try t.app.copyText();
    defer TestApp.gpa.free(copied);
    try expect(std.mem.indexOf(u8, copied, "energy") == null);
    const path = try std.fmt.bufPrint(&buf, ".zig-cache/tmp/{s}/out.xyz", .{&tmp.sub_path});
    t.app.startSaving(.{ .frame = 2 }, path);
    t.app.waitSaving();
    try expect(t.app.saving == null);
    const saved = try tmp.dir.readFileAlloc(TestApp.io, "out.xyz", TestApp.gpa, .limited(1 << 20));
    defer TestApp.gpa.free(saved);
    try expect(std.mem.indexOf(u8, saved, "energy") == null);
    // An unedited frame keeps its energy, both ways.
    try t.show(3);
    const plain = try t.app.copyText();
    defer TestApp.gpa.free(plain);
    try expect(std.mem.indexOf(u8, plain, "energy") != null);
    try t.show(2);
    t.app.revertFrame();
    try expect(!lanes_mod.staleAt(&t.app, lane, 2));
}

test "a reaction path starts at its top, and offers its coordinate" {
    var t: TestApp = try .init(1);
    defer t.deinit();
    var text: Io.Writer.Allocating = .init(TestApp.gpa);
    defer text.deinit();
    for ([_]f64{ -1, -1.1, -1.3, -1.2 }, [_]u32{ 0, 1, 2, 1 }, [_]u32{ 1, 1, 1, 2 }, [_]f64{ 0, 0.25, 0.5, 0.3 }) |e, number, path, net| {
        try text.writer.print(" Input orientation:\n ---\n h\n h\n ---\n 1 1 0 {d} 0.0 0.0\n -----\n SCF Done:  E(R) =  {d}  A.U.\n Point Number: {d}  Path Number: {d}\n", .{ net, e, number, path });
        if (number > 0) try text.writer.print(" NET REACTION COORDINATE UP TO THIS POINT = {d}\n", .{net});
    }
    const s = &t.app.timeline;
    // Whole, and cut off before the last coordinate.
    for ([_]bool{ true, false }) |whole| {
        const log = if (whole) text.written() else text.written()[0..std.mem.findLast(u8, text.written(), " NET").?];
        const frames = try cv.formats.gaussian.parseOutput(TestApp.gpa, log);
        var opened: cv.source.Opened = .{ .format = .gaussian_output, .source = .{ .memory = frames } };
        t.app.install(opened, "irc.log") catch |e| {
            opened.source.deinit(TestApp.io, TestApp.gpa);
            return e;
        };
        const d = &t.app.doc.?;
        try expectEqual(1, d.current); // -0.3, 0, 0.25, 0.5
        try t.settle();
        s.follow(&t.app, d);
        // At once, if it can be.
        try expectEqual(whole, t.app.data.axis != null);
        t.app.data.axis = .path;
        s.updateCoord(&t.app, d);
        if (!whole) {
            try expect(s.coord == null and t.app.data.axis == null);
            try std.testing.expectEqualStrings("The reaction coordinate can't be the axis: 1 frame has none", t.app.messages.last.?.text());
            continue;
        }
        for ([_]f64{ -0.3, 0, 0.25, 0.5 }, 0..) |x, i| try expectEqual(x, s.coord.?.valueAt(@floatFromInt(i)).?);
        try expectEqual(null, plot_mod.coordUnit(&t.app));
    }
    // Two in one file: each turns back to its start.
    {
        const twice = try std.mem.concat(TestApp.gpa, u8, &.{ text.written(), " Entering Link 1 = l1.exe\n", text.written() });
        defer TestApp.gpa.free(twice);
        try t.app.install(.{ .format = .gaussian_output, .source = .{ .memory = try cv.formats.gaussian.parseOutput(TestApp.gpa, twice) } }, "two.log");
        try expect(t.app.data.axis == null);
        try expect(t.app.doc.?.reaction_path.?.refusal() != null);
    }
    // --window is in frames, whatever the axis.
    try t.app.install(.{ .format = .gaussian_output, .source = .{ .memory = try cv.formats.gaussian.parseOutput(TestApp.gpa, text.written()) } }, "irc.log");
    s.initial = .{ 0, 2 };
    s.updateCoord(&t.app, &t.app.doc.?);
    s.follow(&t.app, &t.app.doc.?);
    try expect(s.opened_with == null);
    try std.testing.expectApproxEqAbs(0.25, s.coord.?.valueOf(s.window.hi), 1e-9);
    // Out of memory: the old file stays.
    var installed = false;
    var failing: std.testing.FailingAllocator = undefined;
    for (0..40) |i| {
        const frames = try cv.formats.gaussian.parseOutput(TestApp.gpa, text.written());
        var opened: cv.source.Opened = .{ .format = .gaussian_output, .source = .{ .memory = frames } };
        failing = .init(TestApp.gpa, .{ .fail_index = i });
        t.app.gpa = failing.allocator();
        const old = t.app.documents_opened;
        const result = t.app.install(opened, "irc.log");
        t.app.gpa = TestApp.gpa;
        if (result) |_| {
            installed = true;
            t.app.closeDocument();
            break;
        } else |e| {
            opened.source.deinit(TestApp.io, TestApp.gpa);
            try expectEqual(error.OutOfMemory, e);
            try expectEqual(old, t.app.documents_opened);
            try expect(t.app.doc.?.reaction_path != null);
        }
    }
    try expect(installed);
    // Other files have none.
    try t.open(3);
    try expect(t.app.doc.?.reaction_path == null and t.app.doc.?.current == 0);
}

test "a variable as the axis: chosen, kept up, refused, and gone with its file" {
    var t: TestApp = try .init(41);
    defer t.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(TestApp.io, .{ .sub_path = "rc", .data = "s up_down\n0 1\n1 2\n4 1\n5 3\n6 1\n" });
    var buf: [128]u8 = undefined;
    const s = &t.app.timeline;
    const data = &t.app.data;
    const d = &t.app.doc.?;
    try t.show(0);
    s.follow(&t.app, d);
    data_mod.attach(&t.app, try std.fmt.bufPrint(&buf, ".zig-cache/tmp/{s}/rc", .{&tmp.sub_path}));
    try expect(data.chooseAxis("s") and !data.chooseAxis("nothing"));
    for (0..5000) |_| {
        if (!data.reading()) break;
        try TestApp.io.sleep(.fromMilliseconds(1), .awake);
    }
    s.window = .between(5, 20, 41);
    s.updateCoord(&t.app, d);
    try expect(s.window.isAll(41));
    // 10 frames per row: frame 25 is at row 2.
    var text: [128]u8 = undefined;
    try std.testing.expectEqualStrings("4.5, estimated between the samples at frames 21 and 31", s.coord.?.describe(25, plot_mod.coordUnit(&t.app), &text));
    try std.testing.expectEqualStrings("4, of the sample at frame 21", s.coord.?.describe(20, plot_mod.coordUnit(&t.app), &text));
    const changes = s.coord_changes;
    s.updateCoord(&t.app, d);
    try expectEqual(changes, s.coord_changes);
    // Zoomed in, it stays so when the alignment changes, and follows the playhead.
    s.window = .between(0, 11, 41);
    data.sources.items[0].alignment = .byHand(5, 8);
    s.updateCoord(&t.app, d);
    try expectEqual([2]f64{ 0, 11 }, [2]f64{ s.window.lo, s.window.hi });
    try expectEqual(5, s.coord.?.first);
    s.follow(&t.app, d); // frame 0 has no place
    try expectEqual([2]f64{ 0, 11 }, [2]f64{ s.window.lo, s.window.hi });
    try t.show(40);
    s.follow(&t.app, d);
    try expect(s.window.containsAt(s.coord.?.place(40).?));
    // What can't be: frames again, and it says why.
    try expect(data.chooseAxis("up_down"));
    s.updateCoord(&t.app, d);
    try expect(s.coord == null and data.axis == null);
    try std.testing.expectEqualStrings("up_down can't be the axis: turns back at sample 3", t.app.messages.last.?.text());
    // Out of memory: as it was.
    try expect(data.chooseAxis("s"));
    var failing: std.testing.FailingAllocator = .init(TestApp.gpa, .{ .fail_index = 0 });
    t.app.gpa = failing.allocator();
    s.updateCoord(&t.app, d);
    t.app.gpa = TestApp.gpa;
    try expect(s.coord == null and data.axis == null);
    try expectEqual(.failure, t.app.messages.last.?.kind);
    // Its unit is unknown again; without, it is refused, once.
    data.sources.items[0].table.time = 0;
    data.sources.items[0].unit = .{ .unit = .fs, .origin = .user };
    try expect(data.chooseAxis("s"));
    s.updateCoord(&t.app, d);
    try expect(s.coord != null);
    data.sources.items[0].unit = .{};
    s.updateCoord(&t.app, d);
    try expect(s.coord == null and data.axis == null);
    data.sources.items[0].table.time = null;
    // Out of memory while there is another: that one stays.
    try expect(data.chooseAxis("s"));
    s.updateCoord(&t.app, d);
    const was = data.axis.?;
    data.axis = .{ .variable = .{ .source = was.variable.source, .column = 1 } };
    data.sources.items[0].table.columns[1].values.items[3] = 1;
    data.sources.items[0].table.columns[1].values.items[4] = 0;
    data.sources.items[0].table.columns[1].values.items[0] = 2;
    failing = .init(TestApp.gpa, .{ .fail_index = 0 });
    t.app.gpa = failing.allocator();
    s.updateCoord(&t.app, d);
    t.app.gpa = TestApp.gpa;
    try expectEqual(was, data.axis.?);
    try expect(s.coord != null);
    // Removed.
    try expect(data.chooseAxis("s"));
    s.updateCoord(&t.app, d);
    try expect(s.coord != null);
    data.detach(0);
    s.updateCoord(&t.app, d);
    try expect(s.coord == null);
    try expect(s.window.isAll(41));
}

test "saving during a blend saves the step it plays from" {
    var t: TestApp = try .init(1);
    defer t.deinit();
    try t.playBlend(0.7);
    t.app.stopForEdit(); // as `saveDialog` does
    try expectEqual(0, t.app.doc.?.display.real.index);
    try expectEqual(0, t.app.doc.?.current);
}

test "an edit during a blend uses the bonds of the step it plays from" {
    var t: TestApp = try .init(1);
    defer t.deinit();
    try t.playBlendOf("3\n\nH 0 0 0\nH 0.74 0 0\nH 2.7 0 0\n" ++ "3\n\nH 0 0 0\nH 2 0 0\nH 2.74 0 0\n", 0.7);
    t.setDistance(3);
    // Atom 2 is bonded to atom 1 in the next step only, and stays.
    try std.testing.expectApproxEqAbs(2.7, t.app.doc.?.display.real.frame.?.positions[2][0], 1e-4);
}

test "delete with nothing selected and pasting as new abort a drag" {
    for ([_]bool{ false, true }) |delete| {
        var t: TestApp = try .init(1);
        defer t.deinit();
        try t.show(0);
        try t.dragSome();
        if (delete) {
            t.app.deleteSelection() catch {};
            try t.expectAborted();
        } else {
            try t.open(1);
            try expect(t.app.drag == null);
        }
    }
}

test "paste with nothing on the clipboard and a missing fragment file abort a drag" {
    for ([_]bool{ false, true }) |file| {
        var t: TestApp = try .init(1);
        defer t.deinit();
        try t.show(0);
        try t.dragSome();
        if (file) try std.testing.expectError(error.FileNotFound, t.app.addFragmentFile("no/such/file.xyz")) else t.app.pasteXyz(false);
        try t.expectAborted();
    }
}

test "Esc cancels a drag" {
    var t: TestApp = try .init(1);
    defer t.deinit();
    try t.show(0);
    try t.dragSome();
    var ev: c.SDL_Event = std.mem.zeroes(c.SDL_Event);
    ev.type = c.SDL_EVENT_KEY_DOWN;
    ev.key.key = c.SDLK_ESCAPE;
    t.app.handleEvent(&ev, false, false);
    try t.expectAborted();
}

test "going back to the shown frame before another arrives keeps the drag" {
    var t: TestApp = try .init(2);
    defer t.deinit();
    try t.show(0);
    t.app.setFrame(1);
    try t.dragSome();
    t.app.setFrame(0);
    try expect(t.app.drag != null);
}

test "a drag that can't start or be committed leaves the frame as it was" {
    var t: TestApp = try .init(1);
    defer t.deinit();
    try t.show(0);
    var failing: std.testing.FailingAllocator = .init(TestApp.gpa, .{ .fail_index = 0 });
    t.app.gpa = failing.allocator();
    const started = t.app.startDrag(.translate, 1);
    t.app.gpa = TestApp.gpa;
    try std.testing.expectError(error.OutOfMemory, started);
    try t.expectAborted();

    try t.dragSome();
    t.app.gpa = failing.allocator();
    t.app.endDrag(true);
    t.app.gpa = TestApp.gpa;
    try t.expectAborted();
}

test "during a blend, the drawn atoms are between the steps, and the bonds the base step's" {
    var t: TestApp = try .init(1);
    defer t.deinit();
    // Bonded in the first step only.
    try t.playBlendOf("2\n\nH 0 0 0\nH 0.74 0 0\n" ++ "2\n\nH 0 0 0\nH 2.74 0 0\n", 0.7);
    const p = t.app.drawnPositions().?;
    try expect(p[1][0] > 2 and p[1][0] < 2.6);
    try expectEqual(1, t.app.bonds().len);
    t.app.interp_t = 0;
    try expectEqual(0.74, t.app.drawnPositions().?[1][0]);
}

test "the lasso selects atoms where they are drawn during a blend" {
    var t: TestApp = try .init(1);
    defer t.deinit();
    try t.playBlend(0.7);
    const p = t.app.drawnPositions().?[1];
    const real = t.app.doc.?.display.real.frame.?.positions[1];
    const sp = t.app.screenProjector();
    for ([_]Vec3{ real, p }, [_]usize{ 0, 1 }) |around, want| {
        const at = sp.toScreen(around).?;
        const r = 0.01;
        const corners = [_]lasso.Point{ .{ .x = at.x - r, .y = at.y - r }, .{ .x = at.x + r, .y = at.y - r }, .{ .x = at.x + r, .y = at.y + r }, .{ .x = at.x - r, .y = at.y + r } };
        t.app.clearSelection();
        t.app.lasso_points.clearRetainingCapacity();
        try t.app.lasso_points.appendSlice(TestApp.gpa, &corners);
        t.app.applyLasso();
        try expectEqual(want, t.app.selected().len);
    }
}

test "a click during a blend hits what is drawn, not the real step" {
    var t: TestApp = try .init(1);
    defer t.deinit();
    try t.playBlend(0.7);
    const p = t.app.drawnPositions().?[1];
    const sp = t.app.screenProjector();
    const real = sp.toScreen(t.app.doc.?.display.real.frame.?.positions[1]).?;
    t.app.clickAt(real.x, real.y, 1);
    try t.expectSelected(&.{});
    const drawn = sp.toScreen(p).?;
    t.app.clickAt(drawn.x, drawn.y, 1);
    try t.expectSelected(&.{1});
}

test "steps with other atoms don't shape a blend, even if they look alike" {
    for ([_]bool{ false, true }) |replaced| {
        var t: TestApp = try .init(1);
        defer t.deinit();
        const file = "2\n\nH 0 0 0\nH 5 1 0\n" ++ "2\n\nH 0 0 0\nH 5 0 0\n" ++ "2\n\nH 0 0 0\nH 5 1 0\n";
        try t.openText(file);
        try t.show(0);
        if (replaced) {
            // The same elements as before, but atom 1 is another one.
            try t.deleteAtom(1);
            var frag = try t.app.doc.?.display.real.frame.?.subset(TestApp.gpa, &.{0});
            defer frag.deinit(TestApp.gpa);
            frag.positions[0] = .{ 5, -1, 0 };
            try t.app.appendFragment(frag);
        }
        t.app.interpolate = true;
        t.app.playing = true;
        t.app.interp_t = 0.25;
        t.app.doc.?.current = 1;
        try t.settle();
        for (0..2000) |_| {
            t.app.updateNextFrame();
            if (t.app.nextReady() and t.app.doc.?.display.prev != null) break;
            try TestApp.io.sleep(.fromMilliseconds(1), .awake);
        }
        // Flat at frame 1: it is a turn (1, 0, 1), or has no neighbour. The
        // pasted atom (-1, 0, 1) would make it start rising.
        const y = t.app.drawnPositions().?[1][1];
        try std.testing.expectApproxEqAbs(0.15625, y, 1e-4);
    }
}

test "measured values during a blend are those of what is drawn" {
    var t: TestApp = try .init(1);
    defer t.deinit();
    try t.playBlendOf("2\n\nH 0 0 0\nH 3 0 0\n" ++ "2\n\nH 0 0 0\nH 5 0 0\n", 0.5);
    t.select(&.{ 0, 1 });
    const value = t.app.measured().?.distance;
    try expect(value > 3.5 and value < 4.5);
    t.app.togglePlay();
    try std.testing.expectApproxEqAbs(3, t.app.measured().?.distance, 1e-6);
}

test "copying during a blend takes the real step being played from" {
    var t: TestApp = try .init(1);
    defer t.deinit();
    try t.playBlendOf("2\n\nH 0 0 0\nH 3 0 0\n" ++ "2\n\nH 0 0 0\nH 5 0 0\n", 0.7);
    try expect(t.app.drawnPositions().?[1][0] != 3);
    const text = try t.app.copyText();
    defer TestApp.gpa.free(text);
    try expect(std.mem.find(u8, text, "frame=1/2") != null);
    try expect(std.mem.find(u8, text, "3.00000000") != null);
}

test "a diff isn't blended" {
    var t: TestApp = try .init(1);
    defer t.deinit();
    try t.playBlend(0.7);
    t.app.setReference();
    t.app.diff.?.overlay = false;
    try expectEqual(t.app.doc.?.display.real.frame.?.positions[1], t.app.drawnPositions().?[1]);
}

/// Five atoms, turned by `angle` about z and moved, as frame text.
fn turnedFrame(buf: []u8, angle: f32) []const u8 {
    const atoms = [_]Vec3{ .{ 0, 0, 0 }, .{ 3, 0, 0 }, .{ 0, 4, 1 }, .{ -3, 1, 2 }, .{ 1, -3, -2 } };
    const q = cv.math.Quat.fromAxisAngle(.{ 0, 0, 1 }, angle);
    var w: Io.Writer = .fixed(buf);
    w.writeAll("5\n\n") catch unreachable;
    for (atoms) |a| {
        const p = q.rotate(a) + Vec3{ angle, -2 * angle, 0 };
        w.print("H {d:.6} {d:.6} {d:.6}\n", .{ p[0], p[1], p[2] }) catch unreachable;
    }
    return w.buffered();
}

/// Frames turning by 0.2 each, the first one shown and locked.
fn lockedTest(frames: usize) !TestApp {
    var t: TestApp = try .init(1);
    errdefer t.deinit();
    var text: Io.Writer.Allocating = .init(TestApp.gpa);
    defer text.deinit();
    var buf: [512]u8 = undefined;
    for (0..frames) |i| try text.writer.writeAll(turnedFrame(&buf, 0.2 * @as(f32, @floatFromInt(i))));
    try t.openText(text.written());
    try t.show(0);
    t.app.fitCamera();
    return t;
}

/// The drawn atoms and a point of the background, in view space.
fn onScreen(t: *TestApp) [6]Vec3 {
    var out: [6]Vec3 = undefined;
    const p = t.app.drawnPositions().?;
    for (out[0..5], p[0..5]) |*o, q| o.* = t.app.camera.view().transformPoint(q);
    out[5] = t.app.camera.bgView().transformPoint(.{ 1, 2, 3 });
    return out;
}

fn expectOnScreen(t: *TestApp, want: [6]Vec3) !void {
    for (want, onScreen(t)) |a, b| try expect(cv.math.length(a - b) < 2e-3);
}

test "while locked, molecule and background stay still on screen, by any path" {
    var t = try lockedTest(6);
    defer t.deinit();
    t.app.setLockRotation(true);
    const first = onScreen(&t);
    for ([_]usize{ 1, 2, 5, 3, 0, 4, 1 }) |i| {
        try t.show(i);
        t.app.followRotationLock();
        try expectOnScreen(&t, first);
    }
    // The user's own rotations are kept.
    t.app.camera.orbit(30, 12);
    const turned = onScreen(&t);
    for ([_]usize{ 4, 0 }) |i| {
        try t.show(i);
        t.app.followRotationLock();
        try expectOnScreen(&t, turned);
    }
}

test "while locked, a blend stays still on screen" {
    var t = try lockedTest(2);
    defer t.deinit();
    t.app.setLockRotation(true);
    const first = onScreen(&t);
    t.app.interpolate = true;
    t.app.playing = true;
    try t.waitForNext();
    for ([_]f32{ 0.3, 0.8, 0.5 }) |at| {
        t.app.interp_t = at;
        t.app.followRotationLock();
        // A straight blend of a turn shrinks it a little.
        for (first[0..5], onScreen(&t)[0..5]) |a, b| try expect(cv.math.length(a - b) < 0.1);
        try expect(cv.math.length(first[5] - onScreen(&t)[5]) < 2e-3);
    }
}

test "each geometry edit unlocks, without moving view or background" {
    const Kind = enum { drag, set, paste, delete, undo, redo, revert };
    for (std.enums.values(Kind)) |kind| {
        errdefer std.debug.print("{t}\n", .{kind});
        var t = try lockedTest(3);
        defer t.deinit();
        try t.show(2);
        if (kind == .undo or kind == .redo or kind == .revert) t.setDistance(3.5);
        if (kind == .redo) t.app.undo();
        try t.show(0);
        t.app.setLockRotation(true);
        try t.show(2);
        t.app.followRotationLock();
        const view = t.app.camera;
        switch (kind) {
            .drag => {
                try t.startDrag();
                try expect(t.app.lock_rotation); // not moved yet
                t.app.dragMotion(0, 0, 0.1, 0);
                try expect(!t.app.lock_rotation);
                t.app.endDrag(true);
            },
            .set => t.setDistance(3.5),
            .paste => {
                t.app.scene_radius = 1000;
                try t.pasteAtom();
            },
            .delete => try t.deleteAtom(1),
            .undo => t.app.undo(),
            .redo => t.app.redo(),
            .revert => t.app.revertFrame(),
        }
        try expect(!t.app.lock_rotation);
        t.app.followRotationLock();
        // Pasting may zoom out to show the fragment, but doesn't turn.
        if (kind != .paste) try std.testing.expectEqualDeep(view, t.app.camera);
        try std.testing.expectEqualDeep(view.rotation, t.app.camera.rotation);
        try std.testing.expectEqualDeep(view.bg_rotation, t.app.camera.bg_rotation);
        if (kind != .undo) t.app.undo() else t.app.redo();
        try expect(!t.app.lock_rotation);
        const after = t.app.camera;
        try t.show(1);
        t.app.followRotationLock();
        try std.testing.expectEqualDeep(after, t.app.camera);
    }
}

test "undo, redo and revert during a blend or of another frame follow it before unlocking" {
    const Kind = enum { undo, redo, revert, undo_elsewhere };
    for (std.enums.values(Kind)) |kind| {
        errdefer std.debug.print("{t}\n", .{kind});
        var t = try lockedTest(3);
        defer t.deinit();
        const edited: usize = if (kind == .undo_elsewhere) 2 else 1;
        try t.show(edited);
        t.setDistance(3.5); // moves atom 1 only
        if (kind == .redo) t.app.undo();
        try t.show(0);
        t.app.setLockRotation(true);
        const first = onScreen(&t);
        try t.show(1);
        t.app.followRotationLock();
        t.app.interpolate = true;
        t.app.playing = true;
        t.app.interp_t = 0.4;
        try t.waitForNext();
        t.app.followRotationLock();
        switch (kind) {
            .undo, .undo_elsewhere => t.app.undo(),
            .redo => t.app.redo(),
            .revert => t.app.revertFrame(),
        }
        try expect(!t.app.lock_rotation);
        try expectEqual(edited, t.app.doc.?.display.real.index);
        // Atom 1 pulls the fit a little.
        const now = onScreen(&t);
        for ([_]usize{ 0, 2, 3, 4 }) |i| try expect(cv.math.length(first[i] - now[i]) < 0.3);
        try expect(cv.math.length(first[5] - now[5]) < 2e-3);
    }
}

test "pasting out of sight re-frames without turning the background" {
    var t = try lockedTest(3);
    defer t.deinit();
    t.app.setLockRotation(true);
    try t.show(2);
    t.app.followRotationLock();
    const before = t.app.camera;
    var frag = try t.app.doc.?.display.real.frame.?.subset(TestApp.gpa, &.{0});
    defer frag.deinit(TestApp.gpa);
    frag.positions[0] = .{ 500, 500, 0 };
    try t.app.appendFragment(frag);
    try expect(t.app.camera.distance > before.distance);
    try std.testing.expectEqualDeep(before.bg_rotation, t.app.camera.bg_rotation);
    try std.testing.expectEqualDeep(before.bg_offset, t.app.camera.bg_offset);
}

test "the lock is off for a file that is opened" {
    var t = try lockedTest(2);
    defer t.deinit();
    t.app.setLockRotation(true);
    try t.open(2);
    try expect(!t.app.lock_rotation);
}

test "in a diff overlay the current structure is drawn at its own coordinates" {
    var t = try lockedTest(3);
    defer t.deinit();
    t.app.setReference();
    try t.show(2);
    t.app.followRotationLock();
    for (t.app.doc.?.display.real.frame.?.positions, t.app.drawnPositions().?) |p, q| try expectEqual(p, q);
}

test "starting a diff locks, and ending it restores the lock" {
    for ([_]bool{ false, true }) |before| {
        var t = try lockedTest(3);
        defer t.deinit();
        t.app.setLockRotation(before);
        t.app.setReference();
        try expect(t.app.lock_rotation);
        t.app.setReference(); // again
        t.app.clearDiff();
        try expectEqual(before, t.app.lock_rotation);
    }
}

/// The reference as drawn and a point of the background, in view space.
fn referenceOnScreen(t: *TestApp) [6]Vec3 {
    var out = onScreen(t);
    for (out[0..5], t.app.diff.?.placed.items) |*o, p| o.* = t.app.camera.view().transformPoint(p);
    return out;
}

fn expectReference(t: *TestApp, want: [6]Vec3) !void {
    for (want, referenceOnScreen(t)) |a, b| try expect(cv.math.length(a - b) < 2e-3);
}

test "while locked, a diff's reference and background stay still on screen, and the frames line up" {
    var t = try lockedTest(6);
    defer t.deinit();
    try t.show(2);
    t.app.setReference();
    const first = referenceOnScreen(&t);
    for ([_]usize{ 1, 5, 0, 2, 4 }) |i| {
        try t.show(i);
        t.app.followRotationLock();
        try expectReference(&t, first);
        try expect(t.app.diff.?.result.?.rmsd < 1e-4);
        try expectOnScreen(&t, first); // turned frames are the same shape
    }
    // Neither's atoms were moved to do it.
    var file = try t.app.doc.?.source.loadFrame(TestApp.io, TestApp.gpa, 2);
    defer file.deinit(TestApp.gpa);
    try std.testing.expectEqualSlices(Vec3, file.positions, t.app.diff.?.reference.frame.?.positions);
    var current = try t.app.doc.?.source.loadFrame(TestApp.io, TestApp.gpa, 4);
    defer current.deinit(TestApp.gpa);
    try std.testing.expectEqualSlices(Vec3, current.positions, t.app.doc.?.display.real.frame.?.positions);
}

test "an edit in a diff unlocks, with the reference in place and deviations live" {
    var t = try lockedTest(3);
    defer t.deinit();
    t.app.setReference();
    try t.show(2);
    t.app.followRotationLock();
    const before = referenceOnScreen(&t);
    try t.app.startDrag(.translate, 4);
    t.app.dragMotion(0, 0, 0.1, 0);
    t.app.updateDiff();
    const df = &t.app.diff.?;
    try expectEqual(4, df.result.?.worst);
    const halfway = df.deviations.items[4];
    try expect(halfway > 0.01);
    t.app.dragMotion(0, 0, 0.1, 0);
    t.app.updateDiff();
    try std.testing.expectApproxEqAbs(2 * halfway, df.deviations.items[4], 1e-2);
    t.app.endDrag(true);
    t.app.followRotationLock();
    try expectReference(&t, before);
    for (df.deviations.items[0..4]) |dev| try expect(dev < 1e-3);

    // Unlocked, another frame keeps the placement, and nothing turns.
    const view = t.app.camera;
    const placement = df.placement;
    try t.show(1);
    t.app.followRotationLock();
    try std.testing.expectEqualDeep(view, t.app.camera);
    try std.testing.expectEqualDeep(placement, t.app.diff.?.placement);
    try expect(t.app.diff.?.result.?.rmsd > 0.1);

    // Locking refits, without moving the reference on screen.
    t.app.setLockRotation(true);
    try expect(t.app.diff.?.result.?.rmsd < 1e-4);
    try expectReference(&t, before);
}

test "resetting a diff shows both frames at their file positions" {
    var t = try lockedTest(3);
    defer t.deinit();
    t.app.setReference();
    try t.show(2);
    t.app.followRotationLock();
    const view = t.app.camera;
    t.app.resetPlacement();
    try expect(!t.app.lock_rotation);
    try std.testing.expectEqualDeep(view, t.app.camera);
    const df = &t.app.diff.?;
    try std.testing.expectEqualSlices(Vec3, df.reference.frame.?.positions, df.placed.items);
    try expect(df.result.?.rmsd > 0.1);
    // And lines up again.
    const reset = referenceOnScreen(&t);
    t.app.setLockRotation(true);
    try expect(t.app.diff.?.result.?.rmsd < 1e-4);
    try expectReference(&t, reset);
}

test "a frame with other atoms leaves a diff's placement and view as they are" {
    var t: TestApp = try .init(1);
    defer t.deinit();
    var buf: [2][512]u8 = undefined;
    const text = try std.mem.concat(TestApp.gpa, u8, &.{ turnedFrame(&buf[0], 0), "2\n\nO 0 0 0\nO 0 0 5\n", turnedFrame(&buf[1], 0.4) });
    defer TestApp.gpa.free(text);
    try t.openText(text);
    try t.show(0);
    t.app.setReference();
    const first = referenceOnScreen(&t);
    const view = t.app.camera;
    try t.show(1);
    t.app.followRotationLock();
    try expect(t.app.diff.?.result == null);
    try std.testing.expectEqualDeep(view, t.app.camera);
    try t.show(2);
    t.app.followRotationLock();
    try expectReference(&t, first);
}

test "ending a diff that was unlocked by an edit moves nothing" {
    for ([_]bool{ false, true }) |before| {
        var t = try lockedTest(3);
        defer t.deinit();
        t.app.setLockRotation(before);
        t.app.setReference();
        try t.show(2);
        t.app.followRotationLock();
        t.setDistance(3.5);
        const view = t.app.camera;
        t.app.clearDiff();
        t.app.followRotationLock();
        try std.testing.expectEqualDeep(view, t.app.camera);
        try expectEqual(before, t.app.lock_rotation);
    }
}

test "ending a diff locks again at the frame shown then, not the next one" {
    var t = try lockedTest(3);
    defer t.deinit();
    t.app.setLockRotation(true);
    t.app.setReference();
    const before = onScreen(&t);
    t.app.clearDiff();
    try t.show(2); // arrives before the next update
    t.app.followRotationLock();
    try expectOnScreen(&t, before);
}

test "a reference that can't be set leaves the diff as it was" {
    var t = try lockedTest(3);
    defer t.deinit();
    t.app.setLockRotation(true);
    t.app.setReference();
    try t.show(2);
    t.app.followRotationLock();
    var fail_index: usize = 0;
    while (true) : (fail_index += 1) {
        var failing: std.testing.FailingAllocator = .init(TestApp.gpa, .{ .fail_index = fail_index });
        t.app.gpa = failing.allocator();
        t.app.setReference();
        t.app.gpa = TestApp.gpa;
        if (t.app.diff.?.reference.index == 2) break;
        try expectEqual(0, t.app.diff.?.reference.index);
        try expect(t.app.lock_rotation);
        try expect(t.app.rotation_lock != null);
    }
    try expect(fail_index > 0);
    t.app.clearDiff();
    try expect(t.app.lock_rotation); // as before the first one
}

test "fitting a diff overlay includes the reference" {
    var t: TestApp = try .init(1);
    defer t.deinit();
    try t.openText("3\n\nH 0 0 0\nH 3 0 0\nH 0 4 0\n" ++ "3\n\nH 50 0 0\nH 53 0 0\nH 50 4 0\n");
    try t.show(0);
    t.app.setReference();
    t.app.diff.?.overlay = true;
    try t.show(1);
    t.app.resetPlacement();
    t.app.fitCamera();
    try expect(t.app.scene_radius > 25);
    t.app.diff.?.overlay = false;
    t.app.fitCamera();
    try expect(t.app.scene_radius < 10);
}

test "whatever changes what is drawn makes a new scene, and nothing else does" {
    const run = struct {
        fn run(t: *TestApp, what: usize) !bool {
            const app = &t.app;
            switch (what) {
                0 => t.select(&.{0}),
                1 => t.select(&.{1}),
                2 => app.toggleCutPair(0, 1),
                3 => app.toggleCutPair(1, 2),
                4 => app.restoreCuts(),
                5 => t.setDistance(4),
                6 => app.undo(),
                7 => app.redo(),
                8 => app.revertFrame(),
                9 => try t.pasteAtom(),
                10 => try t.deleteAtom(0),
                11 => try t.dragSome(),
                12 => app.endDrag(false),
                13 => {
                    app.revertFrame();
                    try t.show(1);
                },
                14 => app.style.shading = .flat,
                15 => app.style.theme = .dark,
                16 => app.style.show_cell = false,
                17 => app.style.atom_scale = 2,
                18 => app.bond_params.cutoff_factor = 1.25,
                19 => {
                    try t.show(0);
                    app.setReference();
                    app.diff.?.overlay = true;
                },
                20 => app.diff.?.overlay = false,
                21 => app.diff.?.overlay = true,
                22 => app.diff.?.place(.{ .rot = cv.align_.Transform.identity.rot, .from_center = @splat(0), .to_center = @splat(1) }),
                // The same frame again, but another diff.
                23 => {
                    app.setReference();
                    app.diff.?.overlay = true;
                },
                24 => app.clearDiff(),
                25 => {
                    app.interpolate = true;
                    app.playing = true;
                    app.interp_t = 0.3;
                    try t.waitForNext();
                },
                26 => app.interp_t = 0.4,
                27 => app.closeDocument(),
                28 => try t.open(2),
                29 => try t.show(0),
                else => return false,
            }
            return true;
        }
    }.run;
    var t: TestApp = try .init(2);
    defer t.deinit();
    try t.show(0);
    var what: usize = 0;
    var key = t.app.sceneKey();
    while (try run(&t, what)) : (what += 1) {
        errdefer std.debug.print("change {d}\n", .{what});
        const now = t.app.sceneKey();
        try expect(!std.meta.eql(key, now));
        // Looking, redrawing and doing nothing isn't a change.
        t.app.camera.orbit(3, 4);
        t.app.updateDiff();
        if (t.app.doc != null) t.app.updateNextFrame();
        _ = t.app.drawnPositions();
        _ = t.app.bonds();
        key = t.app.sceneKey();
        try std.testing.expectEqualDeep(now, key);
    }
}

test "what is only drawn differently doesn't make a new scene" {
    var t: TestApp = try .init(2);
    defer t.deinit();
    try t.show(0);
    t.app.setReference();
    t.app.diff.?.overlay = false;
    const key = t.app.sceneKey();
    const s = &t.app.style;
    s.background_blur = 2;
    s.background_pattern = false;
    s.backdrop = .cells;
    s.outline_px = 3;
    s.flat_pop = true;
    t.app.diff.?.place(.{ .rot = cv.align_.Transform.identity.rot, .from_center = @splat(0), .to_center = @splat(1) });
    try expect(std.meta.eql(key, t.app.sceneKey()));
}

test "a scene with a coordinate that isn't a number is built once" {
    var t: TestApp = try .init(1);
    defer t.deinit();
    try t.openText("3\n\nH 0 0 0\nH nan 0 0\nH 0 4 0\n" ++ "3\n\nH 0 0 0\nH nan 0 0\nH 0 5 0\n");
    try t.show(0);
    t.app.setReference();
    try t.show(1);
    t.app.followRotationLock();
    try expect(std.meta.eql(t.app.sceneKey(), t.app.sceneKey()));
}

test "a scene drawn without bonds, for want of memory, is built again" {
    var t: TestApp = try .init(1);
    defer t.deinit();
    try t.openText("2\n\nH 0 0 0\nH 0.74 0 0\n");
    try t.show(0);
    t.app.scene_key = t.app.sceneKey();
    var failing: std.testing.FailingAllocator = .init(TestApp.gpa, .{ .fail_index = 0 });
    t.app.gpa = failing.allocator();
    try expectEqual(0, t.app.bonds().len);
    t.app.gpa = TestApp.gpa;
    try expect(t.app.scene_key == null);
}

test "while locked, a blend that gets another shape is followed" {
    var t = try lockedTest(4);
    defer t.deinit();
    try t.show(1);
    t.app.setLockRotation(true);
    t.app.interpolate = true;
    t.app.playing = true;
    t.app.interp_t = 0.4;
    try t.waitForNext();
    const d = &t.app.doc.?;
    d.display.keep(TestApp.gpa, .prev, null);
    d.display.keep(TestApp.gpa, .next2, null);
    t.app.followRotationLock();
    const before = t.app.camera;
    // One atom's curve changes a lot with a neighbour on it.
    var prev = try d.source.loadFrame(TestApp.io, TestApp.gpa, 0);
    prev.positions[1] += Vec3{ 0, 1.5, 0 };
    d.display.keep(TestApp.gpa, .prev, .{ .index = 0, .atoms = prev });
    t.app.followRotationLock();
    try expect(!std.meta.eql(before, t.app.camera));
}

/// A mouse event with the left button down, or going down or up.
fn leftButton(t: *TestApp, kind: enum { move, up }, down: bool) void {
    var ev: c.SDL_Event = std.mem.zeroes(c.SDL_Event);
    switch (kind) {
        .move => {
            ev.type = c.SDL_EVENT_MOUSE_MOTION;
            ev.motion.xrel = 20;
            ev.motion.yrel = 10;
            if (down) ev.motion.state = c.SDL_BUTTON_LMASK;
        },
        .up => {
            ev.type = c.SDL_EVENT_MOUSE_BUTTON_UP;
            ev.button.button = c.SDL_BUTTON_LEFT;
        },
    }
    t.app.handleEvent(&ev, false, false);
}

test "after a drag is aborted, the held button doesn't turn the camera" {
    // It is let go where the app sees it, or not.
    for ([_]bool{ false, true }) |seen| {
        var t: TestApp = try .init(2);
        defer t.deinit();
        try t.show(0);
        t.app.drag_button = c.SDL_BUTTON_LEFT;
        try t.dragSome();
        t.esc();
        const view = t.app.camera;
        leftButton(&t, .move, true);
        leftButton(&t, .move, true);
        try std.testing.expectEqualDeep(view, t.app.camera);
        if (seen) leftButton(&t, .up, false) else leftButton(&t, .move, false);
        leftButton(&t, .move, true); // pressed again
        try expect(!std.meta.eql(view, t.app.camera));
    }
}

test "after a completed drag, the button turns the camera as usual" {
    var t: TestApp = try .init(2);
    defer t.deinit();
    try t.show(0);
    t.app.drag_button = c.SDL_BUTTON_LEFT;
    try t.dragSome();
    leftButton(&t, .up, false);
    try expect(t.app.drag == null);
    const view = t.app.camera;
    leftButton(&t, .move, true);
    try expect(!std.meta.eql(view, t.app.camera));
}

test "a refused Alt-drag says so and does nothing, not even turn the camera" {
    const Case = struct { sel: []const u32, button: u8, shift: bool = false };
    for ([_]Case{
        .{ .sel = &.{ 0, 2 }, .button = c.SDL_BUTTON_LEFT },
        .{ .sel = &.{ 0, 2 }, .button = c.SDL_BUTTON_MIDDLE },
        .{ .sel = &.{ 0, 2 }, .button = c.SDL_BUTTON_RIGHT },
        .{ .sel = &.{ 0, 1 }, .button = c.SDL_BUTTON_RIGHT },
        .{ .sel = &.{1}, .button = c.SDL_BUTTON_RIGHT },
        .{ .sel = &.{}, .button = c.SDL_BUTTON_RIGHT },
        // Not gestures.
        .{ .sel = &.{1}, .button = c.SDL_BUTTON_RIGHT, .shift = true },
        .{ .sel = &.{1}, .button = c.SDL_BUTTON_MIDDLE, .shift = true },
    }) |case| {
        var t: TestApp = try .init(1);
        defer t.deinit();
        try t.openRow(2);
        t.select(case.sel);
        t.app.messages = .{};
        t.app.playing = true;
        const at = t.app.screenProjector().toScreen(t.app.drawnPositions().?[1]).?;
        t.app.altPress(case.button, case.shift, at.x, at.y);
        try expect(t.app.drag == null);
        try expect(t.app.playing);
        try expectEqual(case.button, t.app.aborted_button.?);
        try expectEqual(.refusal, t.app.messages.last.?.kind);
    }
}

test "the looks remembered by default are the defaults, and come back when applied" {
    var t: TestApp = try .init(1);
    defer t.deinit();
    try std.testing.expectEqualDeep(cv.settings.Settings{}, t.app.looks());
    const s: cv.settings.Settings = .{ .theme = .dark, .shading = .aero, .backdrop = .cells, .snap = 0.2, .cutoff_factor = 1.3, .ui_scale = 1.25 };
    t.app.applyLooks(s);
    try std.testing.expectEqualDeep(s, t.app.looks());
    t.app.resetLooks(&.{ "snap", "cutoff_factor" });
    try expectEqual(.dark, t.app.style.theme);
    try expectEqual((Renderer.Style{}).snap, t.app.style.snap);
    try expectEqual((cv.bonds.Params{}).cutoff_factor, t.app.bond_params.cutoff_factor);
}

test "leaving asks only about unsaved edits, and cancelling keeps them" {
    for ([_]std.meta.Tag(Leaving){ .quit, .close }) |tag| {
        const to: Leaving = if (tag == .quit) .quit else .close;
        var t: TestApp = try .init(2);
        defer t.deinit();
        try t.show(0);
        t.setDistance(3);
        t.app.leave(to);
        try expect(t.app.leaving != null);
        try expect(!t.app.quit_requested);
        try expect(t.app.session.isEdited(0));
        t.esc();
        try expect(t.app.leaving == null);
        try expect(t.app.session.isEdited(0));
        // Nothing but Esc reaches the app while it asks.
        t.app.leave(to);
        var ev: c.SDL_Event = std.mem.zeroes(c.SDL_Event);
        ev.type = c.SDL_EVENT_KEY_DOWN;
        ev.key.key = c.SDLK_DELETE;
        t.app.handleEvent(&ev, false, false);
        try expectEqual(3, t.app.doc.?.display.real.frame.?.len());
        t.esc();
        // Undone, there is nothing to ask about.
        t.app.undo();
        t.app.leave(to);
        try expect(t.app.leaving == null);
        try expect(if (to == .quit) t.app.quit_requested else t.app.doc == null);
    }
}

test "leaving waits for a save; Esc stops the save and stays" {
    for ([_]bool{ false, true }) |edited| {
        var t: TestApp = try .init(3);
        defer t.deinit();
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var buf: [128]u8 = undefined;
        const path = try std.fmt.bufPrint(&buf, ".zig-cache/tmp/{s}/out.xyz", .{&tmp.sub_path});
        try t.show(0);
        if (edited) t.setDistance(3);
        t.app.startSaving(.all, path);
        t.app.leave(.quit);
        try expect(t.app.leaving != null and !t.app.quit_requested);
        t.esc();
        try expect(t.app.saving == null);
        try expect(!t.app.quit_requested);
        // Still asking, if there is something to ask.
        try expectEqual(edited, t.app.leaving != null);
    }
}

test "Esc during a drag cancels the drag, and a save goes on" {
    var t: TestApp = try .init(3);
    defer t.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [128]u8 = undefined;
    const path = try std.fmt.bufPrint(&buf, ".zig-cache/tmp/{s}/out.xyz", .{&tmp.sub_path});
    try t.show(0);
    t.app.startSaving(.all, path);
    try t.dragSome();
    t.esc();
    try t.expectAborted();
    try expect(t.app.saving != null);
    // A second save doesn't end the first.
    const first = t.app.saving.?;
    t.app.startSaving(.{ .frame = 0 }, "other.xyz");
    try expectEqual(first, t.app.saving.?);
    t.esc();
    try expect(t.app.saving == null);
}

test "a save that fails keeps the app from leaving" {
    var t: TestApp = try .init(1);
    defer t.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var in_buf: [128]u8 = undefined;
    const bad_in = try std.fmt.bufPrint(&in_buf, ".zig-cache/tmp/{s}/bad.xyz", .{&tmp.sub_path});
    try std.Io.Dir.cwd().writeFile(TestApp.io, .{ .sub_path = bad_in, .data = "1\nbad\nH x 0 0\n" });
    const file = try std.Io.Dir.cwd().openFile(TestApp.io, bad_in, .{});
    const d = &(t.app.doc.?);
    d.stream.deinit();
    d.source.deinit(TestApp.io, TestApp.gpa);
    d.source.* = .{ .xyz = try cv.formats.xyz.Indexed.open(TestApp.io, TestApp.gpa, file) };
    d.stream.* = try cv.stream.FrameStream.init(TestApp.io, TestApp.gpa, d.source, .{});

    var out_buf: [128]u8 = undefined;
    const out_path = try std.fmt.bufPrint(&out_buf, ".zig-cache/tmp/{s}/out.xyz", .{&tmp.sub_path});
    t.app.startSaving(.all, out_path);
    try expect(t.app.saving != null);
    t.app.leave(.quit);
    t.app.waitSaving();
    try expect(t.app.leaving == null);
    try expect(!t.app.quit_requested);
    try expectEqual(.failure, t.app.messages.last.?.kind);
}

test "only looks the user changes are remembered, and a failed save is tried again" {
    var t: TestApp = try .init(1);
    defer t.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [128]u8 = undefined;
    const dir = try std.fmt.bufPrint(&buf, ".zig-cache/tmp/{s}", .{&tmp.sub_path});
    t.app.loadSettings(dir);
    t.app.style.theme = .dark; // as by the command line
    t.app.rememberLooks(false);
    t.app.style.snap = 0.2;
    t.app.rememberLooks(true);
    try expect(t.app.settings_changed); // a slider is held
    t.app.rememberLooks(false);
    try expect(!t.app.settings_changed);
    try expectEqual(0.2, t.app.settings.snap);
    try expectEqual(.light, t.app.settings.theme);
    var text_buf: [256]u8 = undefined;
    const text = try tmp.dir.readFile(TestApp.io, "settings", &text_buf);
    try expectEqual(t.app.settings, cv.settings.Settings.parse(text));

    TestApp.gpa.free(t.app.settings_path.?);
    t.app.settings_path = try TestApp.gpa.dupe(u8, "no/such/dir/settings");
    t.app.style.snap = 0.3;
    t.app.rememberLooks(false);
    try expect(t.app.settings_unsaved);
    try expectEqual(.failure, t.app.messages.last.?.kind);
    TestApp.gpa.free(t.app.settings_path.?);
    t.app.settings_path = try std.fs.path.join(TestApp.gpa, &.{ dir, "settings" });
    t.app.style.snap = 0.4;
    t.app.rememberLooks(false);
    try expect(!t.app.settings_unsaved);
}

test "the atoms an Alt-drag would move follow the selection and the frame" {
    var t: TestApp = try .init(1);
    defer t.deinit();
    try t.openText("3\n\nC 0 0 0\nC 1.5 0 0\nC 3 0 0\n");
    try t.show(0);
    t.app.hover = .{ .atom = 2 };
    try expectEqual(3, t.app.hoverGroup().len);
    t.select(&.{1});
    try std.testing.expectEqualSlices(u32, &.{2}, t.app.hoverGroup());
    t.select(&.{ 0, 1 });
    try expectEqual(0, t.app.hoverGroup().len); // refused
    t.app.clearSelection();
    t.app.toggleCutPair(1, 2);
    try expectEqual(1, t.app.hoverGroup().len);
    t.app.hover = .{ .bond = .{ 0, 1 } };
    try expectEqual(0, t.app.hoverGroup().len);
    t.app.hover = null;
    try expectEqual(0, t.app.hoverGroup().len);
}

test "discarding edits leaves; a file that can't be opened keeps them" {
    var t: TestApp = try .init(1);
    defer t.deinit();
    try t.show(0);
    t.setDistance(3);
    t.app.leaveToOpen("no/such/file.xyz");
    try expect(t.app.leaving != null);
    t.app.leaveNow();
    try expect(t.app.leaving == null);
    try expect(t.app.session.isEdited(0));
    t.app.leave(.close);
    t.app.leaveNow();
    try expect(t.app.doc == null);
}

test "a frame that was saved isn't asked about, and one that couldn't be is" {
    var t: TestApp = try .init(1);
    defer t.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [128]u8 = undefined;
    const path = try std.fmt.bufPrint(&buf, ".zig-cache/tmp/{s}/out.xyz", .{&tmp.sub_path});
    try t.show(0);
    t.setDistance(3);
    t.app.saveFrame("no/such/dir/out.xyz");
    try expectEqual(.failure, t.app.messages.last.?.kind);
    try expect(t.app.session.anyUnsaved());
    t.app.saveFrame(path);
    try expectEqual(.info, t.app.messages.last.?.kind);
    try expect(!t.app.session.anyUnsaved());
    t.app.leave(.quit);
    try expect(t.app.quit_requested);
}

test "saving as ASE .traj writes a readable trajectory and honours dialog filter" {
    var t: TestApp = try .init(2);
    defer t.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf1: [128]u8 = undefined;
    const traj_path = try std.fmt.bufPrint(&buf1, ".zig-cache/tmp/{s}/out.traj", .{&tmp.sub_path});
    try t.show(0);
    t.setDistance(3.5);
    t.app.saveFrame(traj_path);
    try expectEqual(.info, t.app.messages.last.?.kind);
    try expect(!t.app.session.anyUnsaved());

    // Reopen the saved .traj and confirm format and edited geometry.
    t.app.openFile(traj_path);
    try expectEqual(cv.source.Format.ase_traj, t.app.doc.?.format);
    try t.show(0);
    const pos = t.app.doc.?.display.real.frame.?.positions;
    try std.testing.expectApproxEqAbs(@as(f32, 3.5), cv.math.length(pos[1] - pos[0]), 1e-5);

    // Switching the dialog filter to ASE trajectory honours the filter even if the path kept ".xyz".
    var buf2: [128]u8 = undefined;
    const switched = try ui.printZ(&buf2, ".zig-cache/tmp/{s}/chosen.xyz", .{&tmp.sub_path});
    t.app.save_what = .{ .what = .all, .document = t.app.documents_opened, .filter_formats = .{ .xyz, .traj } };
    var list = [_][*c]const u8{ switched.ptr, null };
    saveCallback(&t.app, &list, 1);
    t.app.finishSaveDialog();
    t.app.waitSaving();
    // Open via content magic (confirming ULM v3 bytes were written).
    const saved_bytes = try std.Io.Dir.cwd().readFileAlloc(TestApp.io, switched, TestApp.gpa, .unlimited);
    defer TestApp.gpa.free(saved_bytes);
    try expect(std.mem.startsWith(u8, saved_bytes, "- of Ulm"));
}

test "Console and Python worker drive core commands with identical undo and error paths" {
    var t: TestApp = try .init(3);
    defer t.deinit();
    try t.show(0);

    // 1. UI actions echo runnable Python commands.
    dispatch_mod.ui(&t.app, .{ .cut_bond = .{ .i = .fromZero(0), .j = .fromZero(1) } });
    try expect(t.app.isCut(0, 1));
    dispatch_mod.ui(&t.app, .{ .restore_cuts = .{} });
    try expect(!t.app.isCut(0, 1));
    dispatch_mod.ui(&t.app, .{ .undo = .{} });
    try expect(t.app.isCut(0, 1));
    dispatch_mod.ui(&t.app, .{ .redo = .{} });
    try expect(!t.app.isCut(0, 1));
    try expectEqual(@as(usize, 4), t.app.console.log.entries.items.len);
    try std.testing.expectEqualStrings("cv.cut_bond(1, 2)", t.app.console.log.entries.items[0].text);
    try std.testing.expectEqualStrings("cv.restore_cuts()", t.app.console.log.entries.items[1].text);
    try std.testing.expectEqualStrings("cv.undo()", t.app.console.log.entries.items[2].text);
    try std.testing.expectEqualStrings("cv.redo()", t.app.console.log.entries.items[3].text);

    // 2. Python script runs on worker thread and drives the same dispatcher.
    const script =
        \\cv.select([1, 3])
        \\assert cv.selected() == [1, 3]
        \\cv.goto(2)
        \\assert cv.frame() == 2
        \\cv0 = cv.zero_indexed()
        \\assert cv0.frame() == 1
        \\assert cv0.selected() == [0, 2]
        \\cv.cut_bond(1, 2)
        \\cv.fps(-15)
        \\cv.loop(on=False)
        \\try:
        \\    cv.select([1, 99])
        \\    assert False, "expected IndexError"
        \\except IndexError:
        \\    pass
        \\assert cv.selected() == [1, 3]
    ;
    try startTestRuntime(&t.app);
    try t.app.console.runtime.?.submit(script, .file, "<test_core>");
    dispatch_mod.driveUntilIdle(&t.app);
    try expect(!t.app.console.runtime.?.lastJobFailed());
    try std.testing.expectEqualSlices(u32, &.{ 0, 2 }, t.app.selected());
    try expectEqual(@as(usize, 1), t.app.doc.?.current);
    try expect(t.app.isCut(0, 1));
    try expectEqual(@as(f32, -15), t.app.fps);
    try expect(!t.app.loop_playback);

    // Undo from UI undoes the cut made by Python.
    t.app.undo();
    try expect(!t.app.isCut(0, 1));
}

test "Alt-dragging a bond is refused" {
    for ([_][]const u32{ &.{}, &.{0}, &.{ 0, 1 } }) |sel| {
        for ([_]u8{ c.SDL_BUTTON_LEFT, c.SDL_BUTTON_MIDDLE, c.SDL_BUTTON_RIGHT }) |button| {
            var t: TestApp = try .init(1);
            defer t.deinit();
            try t.openText("2\n\nC 0 0 0\nC 1.5 0 0\n");
            try t.show(0);
            t.app.fitCamera();
            t.select(sel);
            t.app.messages = .{};
            const at = t.app.screenProjector().toScreen(.{ 0.75, 0, 0 }).?;
            t.app.altPress(button, false, at.x, at.y);
            try expect(t.app.drag == null);
            try expectEqual(button, t.app.aborted_button.?);
            try std.testing.expectEqualStrings("Drag an atom, not a bond", t.app.messages.last.?.text());
        }
    }
}

test "the buttons of an Alt-drag, and what moves" {
    const Case = struct { sel: []const u32, button: u8, shift: bool = false, kind: drag_mod.Kind, pivot: ?u32 = null };
    for ([_]Case{
        .{ .sel = &.{}, .button = c.SDL_BUTTON_LEFT, .kind = .translate },
        .{ .sel = &.{ 0, 1 }, .button = c.SDL_BUTTON_LEFT, .kind = .translate },
        .{ .sel = &.{ 0, 1 }, .button = c.SDL_BUTTON_MIDDLE, .kind = .rotate },
        .{ .sel = &.{0}, .button = c.SDL_BUTTON_LEFT, .kind = .translate, .pivot = 0 },
        .{ .sel = &.{0}, .button = c.SDL_BUTTON_RIGHT, .kind = .twist, .pivot = 0 },
        .{ .sel = &.{0}, .button = c.SDL_BUTTON_LEFT, .shift = true, .kind = .rotate, .pivot = 0 },
        .{ .sel = &.{1}, .button = c.SDL_BUTTON_MIDDLE, .kind = .rotate, .pivot = 1 },
    }) |case| {
        var t: TestApp = try .init(1);
        defer t.deinit();
        try t.openRow(1);
        t.select(case.sel);
        const at = t.app.screenProjector().toScreen(t.app.drawnPositions().?[1]).?;
        t.app.altPress(case.button, case.shift, at.x, at.y);
        const drag = t.app.drag orelse return error.TestUnexpectedResult;
        try expectEqual(1, drag.handle);
        try expectEqual(case.kind, drag.kind);
        try expectEqual(case.pivot, drag.pivot);
        try expectEqual(@as(usize, if (case.sel.len == 2) 2 else 1), drag.group.len);
    }
}

test "Alt-drag works in a diff overlay" {
    var t = try lockedTest(3);
    defer t.deinit();
    t.app.setReference();
    try t.show(1);
    t.app.followRotationLock();
    const at = t.app.screenProjector().toScreen(t.app.drawnPositions().?[4]).?;
    t.app.beginDrag(.translate, at.x, at.y);
    try expectEqual(4, (t.app.drag orelse return error.TestUnexpectedResult).handle);
    t.app.dragMotion(0, 0, 0.1, 0);
    try expect(!t.app.lock_rotation);
    t.app.endDrag(true);
    try expect(t.app.session.isEdited(1));
}

test "a long way round brings back the same view" {
    var t = try lockedTest(8);
    defer t.deinit();
    t.app.setLockRotation(true);
    const first = onScreen(&t);
    for (0..1000) |_| for (0..8) |i| {
        t.app.moveTo(i);
        try t.settle();
        t.app.followRotationLock();
    };
    for (first, onScreen(&t)) |a, b| try expect(cv.math.length(a - b) < 0.02);
}

test "an edit that changes nothing, a click and a selection step keep the lock" {
    var t = try lockedTest(1);
    defer t.deinit();
    t.app.setLockRotation(true);
    const d = t.distance();
    t.setDistance(d);
    t.app.deselect();
    t.app.undo();
    try t.startDrag();
    t.app.endDrag(true);
    try expect(t.app.lock_rotation);
}

test "an edit during a blend turns back to the step it plays from before unlocking" {
    var t = try lockedTest(2);
    defer t.deinit();
    t.app.setLockRotation(true);
    const first = onScreen(&t);
    t.app.interpolate = true;
    t.app.playing = true;
    t.app.interp_t = 0.7;
    try t.waitForNext();
    t.app.followRotationLock();
    t.setDistance(3.5); // moves atom 1
    try expectEqual(0, t.app.doc.?.display.real.index);
    try expect(!t.app.lock_rotation);
    const now = onScreen(&t);
    for ([_]usize{ 0, 2, 3, 4, 5 }) |i| try expect(cv.math.length(first[i] - now[i]) < 2e-3);
}

test "locking by hand refits from the current frame" {
    var t = try lockedTest(3);
    defer t.deinit();
    t.app.setLockRotation(true);
    t.setDistance(3.5);
    try t.show(1);
    t.app.setLockRotation(true);
    const here = onScreen(&t);
    try t.show(2);
    t.app.followRotationLock();
    try expectOnScreen(&t, here);
}

test "a frame with other atoms restarts the lock there" {
    var t: TestApp = try .init(1);
    defer t.deinit();
    var buf: [3][512]u8 = undefined;
    var other = std.mem.zeroes([512]u8);
    const last = turnedFrame(&buf[2], 0.9);
    @memcpy(other[0..last.len], last);
    const text = try std.mem.concat(TestApp.gpa, u8, &.{ turnedFrame(&buf[0], 0), "2\n\nO 0 0 0\nO 0 0 5\n", turnedFrame(&buf[1], 0.4), other[0..last.len] });
    defer TestApp.gpa.free(text);
    try t.openText(text);
    try t.show(0);
    t.app.setLockRotation(true);
    const view = t.app.camera;
    try t.show(1);
    t.app.followRotationLock();
    try std.testing.expectEqualDeep(view, t.app.camera);
    try t.show(2); // again
    t.app.followRotationLock();
    try std.testing.expectEqualDeep(view, t.app.camera);
    const here = onScreen(&t);
    try t.show(3);
    t.app.followRotationLock();
    try expectOnScreen(&t, here);
}

test "a drag grabs the atom that was drawn under the cursor" {
    var t: TestApp = try .init(1);
    defer t.deinit();
    try t.playBlend(0.7);
    const p = t.app.drawnPositions().?[1];
    try expect(p[1] > 1 and p[1] < 1.9);
    const at = t.app.screenProjector().toScreen(p).?;
    t.app.beginDrag(.translate, at.x, at.y);
    try expectEqual(0, t.app.doc.?.display.real.index);
    const drag = t.app.drag orelse return error.TestUnexpectedResult;
    try expectEqual(1, drag.handle);
}

fn pumpPython(t: *TestApp) !void {
    dispatch_mod.driveUntilIdle(&t.app);
}

fn startTestRuntime(app: *App) !void {
    if (!console_mod.startRuntime(app)) {
        if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
        return error.TestUnexpectedResult;
    }
}

fn ensureTestRuntime(app: *App) !void {
    if (!console_mod.ensureRuntime(app)) {
        if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
        return error.TestUnexpectedResult;
    }
}

fn runPython(t: *TestApp, script: []const u8) !void {
    try startTestRuntime(&t.app);
    try t.app.console.runtime.?.submit(script, .file, "<test>");
    try pumpPython(t);
    if (t.app.console.runtime.?.lastJobFailed()) {
        for (t.app.console.log.entries.items) |e| {
            if (e.kind == .err) std.debug.print("PY ERR: {s}\n", .{e.text});
        }
        return error.TestUnexpectedResult;
    }
}

test "Ticket 04: Python editing commands, undo parity, save, streamed goto, modals, and Stop" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    // Build a multi-frame trajectory file on disk to test streamed goto, reload, and save.
    var traj_path_buf: [256]u8 = undefined;
    const traj_path = try std.fmt.bufPrint(&traj_path_buf, ".zig-cache/tmp/{s}/multi.xyz", .{&tmp.sub_path});
    var xyz_out_buf: [256]u8 = undefined;
    const xyz_out = try std.fmt.bufPrint(&xyz_out_buf, ".zig-cache/tmp/{s}/saved.xyz", .{&tmp.sub_path});
    var ase_out_buf: [256]u8 = undefined;
    const ase_out = try std.fmt.bufPrint(&ase_out_buf, ".zig-cache/tmp/{s}/saved.traj", .{&tmp.sub_path});

    const multi_xyz =
        \\4
        \\E = -10.5
        \\C 0.0 0.0 0.0
        \\C 1.5 0.0 0.0
        \\C 2.5 1.0 0.0
        \\C 2.5 1.0 1.5
        \\4
        \\E = -9.25
        \\C 0.0 0.0 0.0
        \\C 1.8 0.0 0.0
        \\C 2.8 1.0 0.0
        \\C 2.8 1.0 1.5
        \\4
        \\E = -8.0
        \\C 0.0 0.0 0.0
        \\C 2.1 0.0 0.0
        \\C 3.1 1.0 0.0
        \\C 3.1 1.0 1.5
        \\
    ;
    try tmp.dir.writeFile(TestApp.io, .{ .sub_path = "multi.xyz", .data = multi_xyz });

    var t: TestApp = try .init(1);
    defer t.deinit();
    try t.app.openFileAs(traj_path);
    try t.show(0);

    // 1. Geometry edits + undo parity + fragment paste + delete + revert + save (.xyz & .traj).
    var script_buf: [4096]u8 = undefined;
    const edit_script = try std.fmt.bufPrint(&script_buf,
        \\cv.set_distance(1, 2, 2.0)
        \\assert abs(cv.distance(1, 2) - 2.0) < 1e-4
        \\cv.set_angle(1, 2, 3, 120.0)
        \\assert abs(cv.angle(1, 2, 3) - 120.0) < 1e-3
        \\cv.set_dihedral(1, 2, 3, 4, 60.0)
        \\assert abs(cv.dihedral(1, 2, 3, 4) - 60.0) < 1e-3
        \\cv.move([0.5, 0.0, 0.0], atoms=[4])
        \\cv.rotate([0.0, 0.0, 1.0], 15.0, atoms=[3, 4])
        \\cv.twist(10.0, base=2, grabbed=3, atoms=[3, 4])
        \\cv.paste("1\n\nO 5.0 0.0 0.0\n", as_new=False)
        \\assert len(cv.numbers()) == 5
        \\cv.select([5])
        \\cv.delete()
        \\assert len(cv.numbers()) == 4
        \\cv.undo()
        \\assert len(cv.numbers()) == 5
        \\cv.redo()
        \\assert len(cv.numbers()) == 4
        \\cv.save("{s}")
        \\cv.save("{s}", what="all")
        \\cv.goto(3)
        \\assert cv.frame() == 3
        \\assert abs(cv.distance(1, 2) - 2.1) < 1e-4
        \\cv.goto(1)
        \\cv.revert_frame()
        \\assert abs(cv.distance(1, 2) - 1.5) < 1e-4
    , .{ xyz_out, ase_out });
    try runPython(&t, edit_script);
    try expect(!t.app.session.isEdited(0));

    // Verify saved .xyz and .traj files are readable and carry the edited frame 1.
    var saved_traj = try cv.source.open(TestApp.io, TestApp.gpa, .cwd(), ase_out);
    defer saved_traj.source.deinit(TestApp.io, TestApp.gpa);
    try expectEqual(@as(usize, 3), saved_traj.source.frameCount());
    var f0 = try saved_traj.source.loadFrame(TestApp.io, TestApp.gpa, 0);
    defer f0.deinit(TestApp.gpa);
    try expect(@abs(cv.geometry.distance(f0.positions, 0, 1) - 2.0) < 1e-3);

    // 2. Unsaved edits + modal Cancel on cv.close() / cv.open() / cv.paste(as_new=True), then discard=True.
    try runPython(&t, "cv.set_distance(1, 2, 1.9)");
    try expect(t.app.session.anyUnsaved());

    // Start cv.paste(..., as_new=True) -> parks on "Not saved yet" modal, Cancel raises RuntimeError.
    try t.app.console.runtime.?.submit(
        \\try:
        \\    cv.paste("1\n\nH 0 0 0\n", as_new=True)
        \\    assert False, "expected cancel error"
        \\except RuntimeError:
        \\    pass
    , .file, "<modal_cancel>");
    while (t.app.console.busy()) {
        dispatch_mod.pump(&t.app);
        if (t.app.leaving != null) t.app.clearLeaving(); // simulate user clicking Cancel
        try TestApp.io.sleep(.fromMilliseconds(1), .awake);
    }
    try expect(!t.app.console.runtime.?.lastJobFailed());
    try expect(t.app.session.anyUnsaved());

    // 3. Stop during parked modal wait interrupts cleanly and keeps worker usable.
    try t.app.console.runtime.?.submit("cv.close()", .file, "<stop_parked>");
    while (t.app.leaving == null and t.app.console.busy()) {
        dispatch_mod.pump(&t.app);
        try TestApp.io.sleep(.fromMilliseconds(1), .awake);
    }
    try expect(t.app.leaving != null);
    dispatch_mod.stop(&t.app);
    try pumpPython(&t);
    try expect(t.app.console.active_await == null);
    try expect(t.app.leaving == null);
    try expect(t.app.doc != null); // close was cancelled

    // discard=True bypasses the modal cleanly.
    try runPython(&t, "cv.paste('2\\n\\nH 0 0 0\\nH 0 0 0.74\\n', as_new=True, discard=True)\nassert len(cv.numbers()) == 2");
    try expectEqual(@as(usize, 2), t.app.doc.?.display.real.frame.?.len());
}

test "Ticket 05: Display, diff, camera, range, data commands and Verbose filtering" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const colvar =
        \\#! FIELDS time d1 bias
        \\0.0 1.2 0.1
        \\1.0 1.5 0.2
        \\2.0 1.8 0.3
        \\
    ;
    try tmp.dir.writeFile(TestApp.io, .{ .sub_path = "COLVAR", .data = colvar });
    try tmp.dir.writeFile(TestApp.io, .{ .sub_path = "HILLS", .data = colvar });
    try tmp.dir.createDirPath(TestApp.io, "alt");
    try tmp.dir.writeFile(TestApp.io, .{ .sub_path = "alt/COLVAR", .data = colvar });
    var colvar_buf: [256]u8 = undefined;
    const colvar_rel = try std.fmt.bufPrint(&colvar_buf, ".zig-cache/tmp/{s}/COLVAR", .{&tmp.sub_path});
    const colvar_path = try Io.Dir.cwd().realPathFileAlloc(TestApp.io, colvar_rel, TestApp.gpa);
    defer TestApp.gpa.free(colvar_path);
    var hills_buf: [256]u8 = undefined;
    const hills_rel = try std.fmt.bufPrint(&hills_buf, ".zig-cache/tmp/{s}/HILLS", .{&tmp.sub_path});
    const hills_path = try Io.Dir.cwd().realPathFileAlloc(TestApp.io, hills_rel, TestApp.gpa);
    defer TestApp.gpa.free(hills_path);
    var alt_buf: [256]u8 = undefined;
    const alt_colvar_rel = try std.fmt.bufPrint(&alt_buf, ".zig-cache/tmp/{s}/alt/COLVAR", .{&tmp.sub_path});
    const alt_colvar_path = try Io.Dir.cwd().realPathFileAlloc(TestApp.io, alt_colvar_rel, TestApp.gpa);
    defer TestApp.gpa.free(alt_colvar_path);

    var t: TestApp = try .init(3);
    defer t.deinit();
    try t.show(0);

    // Verbose off: camera echoes are filtered out; Verbose on: camera echoes are kept.
    t.app.console.log.verbose = false;
    dispatch_mod.echo(&t.app, .{ .orbit = .{ .dx = 10, .dy = 5 } }, true);
    try expectEqual(@as(usize, 0), t.app.console.log.entries.items.len);
    t.app.console.log.verbose = true;
    dispatch_mod.echo(&t.app, .{ .orbit = .{ .dx = 10, .dy = 5 } }, true);
    try expectEqual(@as(usize, 1), t.app.console.log.entries.items.len);
    t.app.console.log.clear();

    var script_buf: [2048]u8 = undefined;
    const script = try std.fmt.bufPrint(&script_buf,
        \\cv.diff_ref(1)
        \\cv.overlay(on=True)
        \\cv.ref_bonds(on=True)
        \\cv.style("aero")
        \\cv.theme("dark")
        \\cv.backdrop("cells")
        \\cv.atom_numbers(on=True)
        \\cv.fit()
        \\cv.orbit(12.0, -4.0)
        \\cv.pan(2.0, 3.0)
        \\cv.zoom(1.5)
        \\cv.mark_range(1, 3)
        \\cv.view_window(1.0, 3.0)
        \\cv.attach_data("{s}")
        \\cv.attach_data("{s}")
        \\try:
        \\    cv.style("bogus")
        \\    assert False
        \\except ValueError:
        \\    pass
        \\try:
        \\    cv.add_lane("d1")  # missing required source
        \\    assert False
        \\except TypeError:
        \\    pass
        \\try:
        \\    cv.add_lane("{s}", "nonexistent_col")
        \\    assert False
        \\except ValueError:
        \\    pass
    , .{ colvar_path, hills_path, colvar_path });
    try runPython(&t, script);

    try expect(t.app.diff != null);
    try expect(t.app.diff.?.overlay);
    try expect(t.app.diff.?.frozen_bonds);
    try expectEqual(Renderer.Shading.aero, t.app.style.shading);
    try expectEqual(Renderer.Theme.dark, t.app.style.theme);
    try expect(t.app.style.background_pattern);
    try expectEqual(.cells, t.app.style.backdrop);
    try expect(t.app.show_atom_numbers);
    try expectEqual([2]usize{ 0, 2 }, t.app.timeline.range.?);

    // Wait for attached COLVAR + HILLS background readers, then test canonical-path add_lane and set_axis.
    for (t.app.data.sources.items) |a| {
        while (true) {
            a.lock();
            const reading = a.state == .reading;
            a.unlock();
            if (!reading) break;
            try TestApp.io.sleep(.fromMilliseconds(1), .awake);
        }
    }
    var lane_buf: [2048]u8 = undefined;
    const lane_script = try std.fmt.bufPrint(&lane_buf,
        \\# Bare basenames are NOT accepted (no fuzzy matching).
        \\try:
        \\    cv.add_lane("HILLS", "d1")
        \\    assert False
        \\except ValueError:
        \\    pass
        \\cv.add_lane("{s}", "d1")
        \\cv.add_lane("{s}", "d1")
        \\cv.set_axis("time", source="{s}")
        \\try:
        \\    cv.set_axis("time")  # variable axis requires source=
        \\    assert False
        \\except ValueError:
        \\    pass
        \\cv.clear_range()
        \\cv.clear_diff()
    , .{ colvar_path, hills_path, hills_path });
    try runPython(&t, lane_script);
    try expectEqual(@as(usize, 2), t.app.data.lanes.items.len);
    try expect(t.app.data.lanes.items[0].source != t.app.data.lanes.items[1].source);
    try expect(t.app.data.axis != null and t.app.data.axis.? == .variable);
    try expect(std.mem.endsWith(u8, t.app.data.axis.?.variable.source.path, "HILLS"));
    try expect(t.app.timeline.range == null);
    try expect(t.app.diff == null);

    // A second COLVAR in another directory has its own distinct canonical path — never ambiguous.
    var amb_buf: [1024]u8 = undefined;
    const amb_script = try std.fmt.bufPrint(&amb_buf, "cv.attach_data(\"{s}\")", .{alt_colvar_path});
    try runPython(&t, amb_script);
    for (t.app.data.sources.items) |a| {
        while (true) {
            a.lock();
            const reading = a.state == .reading;
            a.unlock();
            if (!reading) break;
            try TestApp.io.sleep(.fromMilliseconds(1), .awake);
        }
    }
    const alt_check = try std.fmt.bufPrint(&amb_buf, "cv.add_lane(\"{s}\", \"bias\")", .{alt_colvar_path});
    try runPython(&t, alt_check);
    try expectEqual(@as(usize, 3), t.app.data.lanes.items.len);
    try expectEqual(t.app.data.sources.items[2], t.app.data.lanes.items[2].source);
}

test "Ticket 06: Read-only queries, fast frame= reads without playhead move, and zero_indexed()" {
    var t: TestApp = try .init(1);
    defer t.deinit();
    const xyz =
        \\3
        \\Lattice="10.0 0.0 0.0 0.0 10.0 0.0 0.0 0.0 10.0" pbc="T T F" energy=-1.5
        \\O 0.0 0.0 0.0
        \\H 1.0 0.0 0.0
        \\H 0.0 1.0 0.0
        \\3
        \\Lattice="10.0 0.0 0.0 0.0 10.0 0.0 0.0 0.0 10.0" pbc="T T F" energy=-2.5
        \\O 0.0 0.0 0.0
        \\H 2.0 0.0 0.0
        \\H 0.0 2.0 0.0
        \\3
        \\Lattice="10.0 0.0 0.0 0.0 10.0 0.0 0.0 0.0 10.0" pbc="T T F" energy=-3.5
        \\O 0.0 0.0 0.0
        \\H 3.0 0.0 0.0
        \\H 0.0 3.0 0.0
        \\
    ;
    try t.openText(xyz);
    try t.show(0);

    // Edit frame 2 so we verify frame=2 reads edited positions from EditSession.
    try t.show(1);
    t.select(&.{ 0, 1 });
    t.setDistance(2.4);
    try t.show(0);
    t.app.console.log.clear();

    try runPython(&t,
        \\assert cv.frame() == 1
        \\assert cv.frame_count() == 3
        \\assert cv.elements() == ["O", "H", "H"]
        \\assert cv.numbers() == [8, 1, 1]
        \\assert abs(cv.energy() - (-1.5)) < 1e-6
        \\assert cv.pbc() == [True, True, True]
        \\assert abs(cv.cell()[0][0] - 10.0) < 1e-6
        \\assert abs(cv.distance(1, 2) - 1.0) < 1e-5
        \\assert abs(cv.angle(2, 1, 3) - 90.0) < 1e-4
        \\# Fast frame= reads: frame 2 (edited) and frame 3 (unedited) without moving playhead!
        \\assert abs(cv.distance(1, 2, frame=2) - 2.4) < 1e-4
        \\assert cv.energy(frame=2) is None
        \\assert abs(cv.distance(1, 2, frame=3) - 3.0) < 1e-4
        \\assert abs(cv.energy(frame=3) - (-3.5)) < 1e-6
        \\assert len(cv.positions(frame=3)) == 3
        \\# 0-based view
        \\cv0 = cv.zero_indexed()
        \\assert cv0.frame() == 0
        \\assert abs(cv0.distance(0, 1, frame=2) - 3.0) < 1e-4
        \\# Out-of-range raises IndexError
        \\for bad in (lambda: cv.distance(1, 9), lambda: cv.positions(frame=9), lambda: cv0.positions(frame=3)):
        \\    try:
        \\        bad()
        \\        assert False
        \\    except IndexError:
        \\        pass
    );

    // Playhead must NOT have moved during frame= scans, and queries must NOT echo to Console.
    try expectEqual(@as(usize, 0), t.app.doc.?.current);
    try expectEqual(@as(usize, 0), t.app.doc.?.display.real.index);
    try expectEqual(@as(usize, 0), t.app.console.log.entries.items.len);
}

test "D36 review regressions: streamed open/diff_ref settling, save Esc cancel, finiteness, move.base, view_window" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var cancel_out_buf: [256]u8 = undefined;
    const cancel_out = try std.fmt.bufPrint(&cancel_out_buf, ".zig-cache/tmp/{s}/cancel.traj", .{&tmp.sub_path});

    var t: TestApp = try .init(1);
    defer t.deinit();

    // 1. Streamed cv.open() immediately followed by cv.positions() and cv.diff_ref(15) settle cleanly.
    try runPython(&t,
        \\cv.open("src/testdata/ethanol.traj", discard=True)
        \\assert len(cv.positions()) == 9
        \\cv.diff_ref(15)
        \\assert cv.frame() == 15
    );
    try expectEqual(@as(usize, 14), t.app.diff.?.reference.index);

    // 2. NaN/Inf, duplicate dihedral atoms, invalid move.base rejected before mutating state.
    try runPython(&t,
        \\for bad in (
        \\    lambda: cv.move([float("nan"), 0, 0]),
        \\    lambda: cv.rotate([float("nan"), 0, 0], 10.0),
        \\    lambda: cv.orbit(float("inf"), 0.0),
        \\    lambda: cv.pan(0.0, float("nan")),
        \\    lambda: cv.zoom(float("nan")),
        \\):
        \\    try:
        \\        bad()
        \\        assert False
        \\    except ValueError:
        \\        pass
        \\for bad_idx in (
        \\    lambda: cv.set_dihedral(1, 2, 2, 3, 90.0),
        \\    lambda: cv.move([1, 0, 0], base=999),
        \\):
        \\    try:
        \\        bad_idx()
        \\        assert False
        \\    except IndexError:
        \\        pass
        \\# zero_indexed().view_window(0, 10) maps to 0-based [0, 10]
        \\cv.zero_indexed().view_window(0, 10)
    );
    try expectEqual(@as(f64, 0), t.app.timeline.window.lo);
    try expectEqual(@as(f64, 10), t.app.timeline.window.hi);

    // 3. Esc cancelling an in-progress cv.save() raises RuntimeError instead of returning None.
    var save_script_buf: [512]u8 = undefined;
    const save_script = try std.fmt.bufPrint(&save_script_buf,
        \\try:
        \\    cv.save("{s}", what="all")
        \\    assert False, "expected save cancellation error"
        \\except RuntimeError:
        \\    pass
    , .{cancel_out});
    try t.app.console.runtime.?.submit(save_script, .file, "<save_cancel>");
    try expect(dispatch_mod.stepOneRequest(&t.app));
    try expect(t.app.saving != null);
    t.app.stopSavingCancelled(); // simulate Esc during save
    dispatch_mod.driveUntilIdle(&t.app);
    try expect(!t.app.console.runtime.?.lastJobFailed());
}

test "cv.open offer_data kwarg controls Data panel auto-open when companion files exist" {
    var f: RecallFiles = try .init();
    defer f.deinit();
    try f.table("COLVAR", "time d1");
    const run_path = try f.path("run.xyz");

    var t: TestApp = try .init(1);
    defer t.deinit();
    t.app.keeper = try f.keeper();

    // 1. offer_data=False suppresses auto-opening the Data panel even on first open.
    var buf: [512]u8 = undefined;
    const s_false = try std.fmt.bufPrint(&buf, "cv.open(\"{s}\", discard=True, offer_data=False)", .{run_path});
    try runPython(&t, s_false);
    try expect(!t.app.data.show_panel);
    try expectEqual(@as(usize, 0), t.app.data.offered.items.len);

    // 2. offer_data=True scans beside the trajectory and opens the Data panel when files are found.
    const s_true = try std.fmt.bufPrint(&buf, "cv.open(\"{s}\", discard=True, offer_data=True)", .{run_path});
    try runPython(&t, s_true);
    try expect(t.app.data.show_panel);
    try expectEqual(@as(usize, 1), t.app.data.offered.items.len);

    // 3. After closing (saving offered=true in recall), reopening with default offer_data=None
    //    rescans the folder (deferring to current disk state) without re-opening the Data panel.
    t.app.data.show_panel = false;
    t.app.closeDocument();
    var buf2: [512]u8 = undefined;
    const s_default = try std.fmt.bufPrint(&buf2, "cv.open(\"{s}\", discard=True)", .{run_path});
    try runPython(&t, s_default);
    try expect(!t.app.data.show_panel);
    try expectEqual(@as(usize, 1), t.app.data.offered.items.len);

    // 4. Manually opening the Data panel (`+ Data`) rescans beside the trajectory: picks up
    //    newly created files and drops files that moved out of the folder.
    t.app.data.show_panel = false;
    try f.table("HILLS", "time height");
    data_mod.togglePanel(&t.app);
    try expect(t.app.data.show_panel);
    try expectEqual(@as(usize, 2), t.app.data.offered.items.len);

    t.app.data.show_panel = false;
    try f.tmp.dir.deleteFile(TestApp.io, "COLVAR");
    try f.tmp.dir.deleteFile(TestApp.io, "HILLS");
    data_mod.togglePanel(&t.app);
    try expect(t.app.data.show_panel);
    try expectEqual(@as(usize, 0), t.app.data.offered.items.len);

    // 5. offer_data=True when NO companion data files exist does NOT open the Data panel.
    t.app.data.show_panel = false;
    try runPython(&t, "cv.open(\"src/testdata/ethanol.traj\", discard=True, offer_data=True)");
    try expect(!t.app.data.show_panel);
    try expectEqual(@as(usize, 0), t.app.data.offered.items.len);
}

test "Data panel commands: remove_lane, lane_dots, show_energy, time unit, alignment, detach_data" {
    var f: RecallFiles = try .init();
    defer f.deinit();
    try f.table("COLVAR", "time d1");
    try f.tmp.dir.createDirPath(TestApp.io, "other");
    try f.table("other/ALT_COLVAR", "time d2");
    const run_path = try f.path("run.xyz");
    const colvar_path = try Io.Dir.cwd().realPathFileAlloc(TestApp.io, try f.path("COLVAR"), TestApp.gpa);
    defer TestApp.gpa.free(colvar_path);
    const alt_path = try Io.Dir.cwd().realPathFileAlloc(TestApp.io, try f.path("other/ALT_COLVAR"), TestApp.gpa);
    defer TestApp.gpa.free(alt_path);

    var t: TestApp = try .init(1);
    defer t.deinit();

    var script_buf: [2048]u8 = undefined;
    const script = try std.fmt.bufPrint(&script_buf,
        \\cv.open("{s}", discard=True, offer_data=False)
        \\cv.attach_data("{s}")
        \\cv.attach_data("{s}")
        \\cv.add_lane("{s}", "d1")
        \\cv.lane_dots("{s}", "d1", True)
        \\cv.show_energy(False)
        \\cv.set_time_unit("{s}", "ns")
        \\cv.set_alignment("{s}", offset=1.5, frames_per_sample=2.0)
        \\cv.confirm_alignment("{s}")
    , .{ run_path, colvar_path, alt_path, colvar_path, colvar_path, colvar_path, colvar_path, colvar_path });
    try runPython(&t, script);

    try expectEqual(@as(usize, 2), t.app.data.sources.items.len);
    try expectEqual(@as(usize, 1), t.app.data.lanes.items.len);
    try expect(t.app.data.lanes.items[0].points);
    try expect(!t.app.data.show_energy);
    const src = t.app.data.sources.items[0];
    try expectEqual(@as(?cv.units.TimeUnit, .ns), src.unit.unit);
    try expect(src.alignment != null);
    try expectEqual(@as(f64, 1.5), src.alignment.?.offset);
    try expectEqual(@as(f64, 2.0), src.alignment.?.frames_per_row);
    try expect(src.alignment.?.confirmed);

    // Reset alignment, switch rule, remove lane, detach sources, and verify strict errors:
    // bare "ALT_COLVAR" does NOT match "other/ALT_COLVAR" (zero fuzzy matching), while
    // relative "COLVAR" resolves strictly to the COLVAR beside run.xyz.
    const script2 = try std.fmt.bufPrint(&script_buf,
        \\cv.reset_alignment("{s}")
        \\cv.set_alignment_rule("{s}", "whole")
        \\cv.set_time_unit("{s}", "unknown")
        \\cv.remove_lane("{s}", "d1")
        \\cv.show_energy(True)
        \\for bad in (
        \\    lambda: cv.remove_lane("{s}", "d1"),
        \\    lambda: cv.set_alignment("{s}", offset=0.0, frames_per_sample=0.0),
        \\    lambda: cv.set_alignment("{s}", offset=float("nan"), frames_per_sample=1.0),
        \\    lambda: cv.detach_data("ALT_COLVAR"),
        \\):
        \\    try:
        \\        bad()
        \\        assert False
        \\    except ValueError:
        \\        pass
        \\cv.detach_data("COLVAR")
        \\cv.detach_data("other/ALT_COLVAR")
    , .{ colvar_path, colvar_path, colvar_path, colvar_path, colvar_path, colvar_path, colvar_path });
    try runPython(&t, script2);

    try expectEqual(@as(usize, 0), t.app.data.lanes.items.len);
    try expectEqual(@as(usize, 0), t.app.data.sources.items.len);
    try expect(t.app.data.show_energy);
}

test "Bonds, Display, Diff, Edit-mode, Scale commands and selectable Console log buffer" {
    var t: TestApp = try .init(4);
    defer t.deinit();

    try runPython(&t,
        \\cv.edit_mode("last")
        \\cv.bond_coloring("element")
        \\cv.color_steps(0.5)
        \\cv.longest_bond(1.4)
        \\cv.hide_weaker(0.75)
        \\cv.outline(2.5)
        \\cv.bg_blur(1.25)
        \\cv.atom_scale(1.5)
        \\cv.bond_radius(0.18)
        \\cv.unit_cell(False)
        \\cv.element_labels(True)
        \\cv.diff_ref(2)
        \\cv.show_unaligned()
        \\cv.fit_scales()
    );

    try expectEqual(cv.geometry.Mode.last, t.app.edit_mode);
    try expectEqual(Renderer.BondColoring.element, t.app.style.bond_coloring);
    try expectEqual(@as(f32, 0.5), t.app.style.snap);
    try expectEqual(@as(f32, 1.4), t.app.bond_params.cutoff_factor);
    try expectEqual(@as(f32, 0.75), t.app.style.min_character);
    try expectEqual(@as(f32, 2.5), t.app.style.outline_px);
    try expectEqual(@as(f32, 1.25), t.app.style.background_blur);
    try expectEqual(@as(f32, 1.5), t.app.style.atom_scale);
    try expectEqual(@as(f32, 0.18), t.app.style.bond_radius);
    try expect(!t.app.style.show_cell);
    try expect(t.app.show_element_labels);
    try expect(!t.app.lock_rotation);

    // Out-of-range checks and resets.
    try runPython(&t,
        \\for bad in (
        \\    lambda: cv.color_steps(-0.1),
        \\    lambda: cv.color_steps(1.1),
        \\    lambda: cv.longest_bond(0.5),
        \\    lambda: cv.hide_weaker(4.0),
        \\    lambda: cv.outline(5.0),
        \\    lambda: cv.bg_blur(-1.0),
        \\    lambda: cv.atom_scale(0.1),
        \\    lambda: cv.bond_radius(0.5),
        \\):
        \\    try:
        \\        bad()
        \\        assert False
        \\    except ValueError:
        \\        pass
        \\cv.reset_bonds()
        \\cv.reset_display()
        \\cv.reset_scales()
    );
    const defaults: Renderer.Style = .{};
    const default_bonds: cv.bonds.Params = .{};
    try expectEqual(defaults.bond_coloring, t.app.style.bond_coloring);
    try expectEqual(defaults.snap, t.app.style.snap);
    try expectEqual(default_bonds.cutoff_factor, t.app.bond_params.cutoff_factor);
    try expectEqual(defaults.atom_scale, t.app.style.atom_scale);
    try expectEqual(defaults.bond_radius, t.app.style.bond_radius);
    try expect(t.app.timeline.fitted == null);

    // Console log buffer renders inputs with `>>> ` and echoed UI commands cleanly, NUL-terminated.
    try t.app.console.log.recordInput("1 + 1");
    dispatch_mod.ui(&t.app, .{ .reset_bonds = .{} });
    console_mod.syncLogBuf(&t.app);
    const items = t.app.console.log_buf.items;
    try expect(items.len > 1);
    try expectEqual(@as(u8, 0), items[items.len - 1]);
    const text = items[0 .. items.len - 1];
    try expect(std.mem.indexOf(u8, text, ">>> 1 + 1") != null);
    try expect(std.mem.indexOf(u8, text, "cv.reset_bonds()") != null);
}

test "D37 Ticket 01: cv.sources() returns canonical paths of attached sources without echoing" {
    var f: RecallFiles = try .init();
    defer f.deinit();
    try f.table("COLVAR", "time d1");
    try f.table("HILLS", "time height");
    const run_path = try f.path("run.xyz");
    const colvar_abs = try Io.Dir.cwd().realPathFileAlloc(TestApp.io, try f.path("COLVAR"), TestApp.gpa);
    defer TestApp.gpa.free(colvar_abs);
    const hills_abs = try Io.Dir.cwd().realPathFileAlloc(TestApp.io, try f.path("HILLS"), TestApp.gpa);
    defer TestApp.gpa.free(hills_abs);

    var t: TestApp = try .init(1);
    defer t.deinit();
    t.app.openFileWith(run_path, false);
    t.app.console.log.clear();

    var script_buf: [2048]u8 = undefined;
    const script = try std.fmt.bufPrint(&script_buf,
        \\assert cv.sources() == []
        \\assert cv.zero_indexed().sources() == []
        \\cv.attach_data("{s}")
        \\cv.attach_data("{s}")
        \\assert cv.sources() == ["{s}", "{s}"]
        \\assert cv.zero_indexed().sources() == ["{s}", "{s}"]
        \\try:
        \\    cv.sources("unexpected")
        \\    assert False
        \\except TypeError:
        \\    pass
    , .{ colvar_abs, hills_abs, colvar_abs, hills_abs, colvar_abs, hills_abs });
    try runPython(&t, script);

    // Read-only query must not echo to Console.
    try expectEqual(@as(usize, 0), t.app.console.log.entries.items.len);
}

test "D37 Ticket 01: document-relative paths across all data commands, strict rejection, and UI echoing" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const xyz_3 =
        \\3
        \\energy=0
        \\H 0 0 0
        \\H 0 0 1
        \\H 0 0 2
        \\3
        \\energy=1
        \\H 0 0 0
        \\H 0 0 1
        \\H 0 0 2
        \\3
        \\energy=2
        \\H 0 0 0
        \\H 0 0 1
        \\H 0 0 2
        \\
    ;
    const colvar =
        \\#! FIELDS time d1 bias
        \\0.0 1.2 0.1
        \\1.0 1.5 0.2
        \\2.0 1.8 0.3
        \\
    ;
    try tmp.dir.createDirPath(TestApp.io, "sim/sub");
    try tmp.dir.createDirPath(TestApp.io, "outside");
    try tmp.dir.writeFile(TestApp.io, .{ .sub_path = "sim/run.xyz", .data = xyz_3 });
    try tmp.dir.writeFile(TestApp.io, .{ .sub_path = "sim/COLVAR", .data = colvar });
    try tmp.dir.writeFile(TestApp.io, .{ .sub_path = "sim/sub/COLVAR", .data = colvar });
    try tmp.dir.writeFile(TestApp.io, .{ .sub_path = "outside/OTHER", .data = colvar });

    var rel_buf: [256]u8 = undefined;
    const run_rel = try std.fmt.bufPrint(&rel_buf, ".zig-cache/tmp/{s}/sim/run.xyz", .{&tmp.sub_path});
    const run_abs = try Io.Dir.cwd().realPathFileAlloc(TestApp.io, run_rel, TestApp.gpa);
    defer TestApp.gpa.free(run_abs);

    const colvar_rel = try std.fmt.bufPrint(&rel_buf, ".zig-cache/tmp/{s}/sim/COLVAR", .{&tmp.sub_path});
    const colvar_cwd_rel = try TestApp.gpa.dupe(u8, colvar_rel);
    defer TestApp.gpa.free(colvar_cwd_rel);
    const colvar_abs = try Io.Dir.cwd().realPathFileAlloc(TestApp.io, colvar_rel, TestApp.gpa);
    defer TestApp.gpa.free(colvar_abs);

    const sub_rel = try std.fmt.bufPrint(&rel_buf, ".zig-cache/tmp/{s}/sim/sub/COLVAR", .{&tmp.sub_path});
    const sub_abs = try Io.Dir.cwd().realPathFileAlloc(TestApp.io, sub_rel, TestApp.gpa);
    defer TestApp.gpa.free(sub_abs);

    const outside_rel = try std.fmt.bufPrint(&rel_buf, ".zig-cache/tmp/{s}/outside/OTHER", .{&tmp.sub_path});
    const outside_abs = try Io.Dir.cwd().realPathFileAlloc(TestApp.io, outside_rel, TestApp.gpa);
    defer TestApp.gpa.free(outside_abs);

    var t: TestApp = try .init(1);
    defer t.deinit();

    // 1. Open on-disk document, attach nested relative and outside absolute first.
    var script_buf: [4096]u8 = undefined;
    const s1 = try std.fmt.bufPrint(&script_buf,
        \\cv.open("{s}", discard=True, offer_data=False)
        \\cv.attach_data("sub/COLVAR")
        \\cv.attach_data("{s}")
        \\assert cv.sources() == ["{s}", "{s}"]
        \\# Zero fuzzy matching: bare "COLVAR" does NOT match "sub/COLVAR", and bare "OTHER" does NOT match outside/OTHER!
        \\for bad in (
        \\    lambda: cv.add_lane("COLVAR", "d1"),
        \\    lambda: cv.add_lane("OTHER", "d1"),
        \\    lambda: cv.detach_data("COLVAR"),
        \\    lambda: cv.detach_data("OTHER"),
        \\):
        \\    try:
        \\        bad()
        \\        assert False
        \\    except ValueError:
        \\        pass
        \\# Now attach document-directory "COLVAR" by relative path and exercise all 11 data commands.
        \\cv.attach_data("COLVAR")
        \\assert cv.sources() == ["{s}", "{s}", "{s}"]
    , .{ run_abs, outside_abs, sub_abs, outside_abs, sub_abs, outside_abs, colvar_abs });
    try runPython(&t, s1);
    try readAll(&t.app);

    const s2 = try std.fmt.bufPrint(&script_buf,
        \\cv.add_lane("COLVAR", "d1")
        \\cv.add_lane("sub/COLVAR", "bias")
        \\cv.add_lane("{s}", "d1")
        \\cv.lane_dots("COLVAR", "d1", True)
        \\cv.set_axis("time", source="sub/COLVAR")
        \\cv.set_time_unit("COLVAR", "ps")
        \\cv.set_alignment("COLVAR", offset=0.5, frames_per_sample=1.0)
        \\cv.confirm_alignment("COLVAR")
        \\cv.reset_alignment("COLVAR")
        \\cv.set_alignment_rule("COLVAR", "whole")
        \\cv.remove_lane("COLVAR", "d1")
        \\cv.detach_data("COLVAR")
        \\cv.detach_data("sub/COLVAR")
        \\cv.detach_data("{s}")
        \\assert cv.sources() == []
    , .{ outside_abs, outside_abs });
    try runPython(&t, s2);
    try expectEqual(@as(usize, 0), t.app.data.sources.items.len);
    try expectEqual(@as(usize, 0), t.app.data.lanes.items.len);

    // 2. UI actions echo clean relative paths inside document dir, canonical path outside.
    t.app.console.log.clear();
    data_mod.attach(&t.app, colvar_abs);
    data_mod.attach(&t.app, sub_abs);
    data_mod.attach(&t.app, outside_abs);
    try expectEqual(@as(usize, 3), t.app.console.log.entries.items.len);
    try std.testing.expectEqualStrings("cv.attach_data(\"COLVAR\")", t.app.console.log.entries.items[0].text);
    try std.testing.expectEqualStrings("cv.attach_data(\"sub/COLVAR\")", t.app.console.log.entries.items[1].text);
    const want_outside_echo = try std.fmt.allocPrint(TestApp.gpa, "cv.attach_data(\"{s}\")", .{outside_abs});
    defer TestApp.gpa.free(want_outside_echo);
    try std.testing.expectEqualStrings(want_outside_echo, t.app.console.log.entries.items[2].text);

    // 3. Unsaved/pasted document: relative paths (even valid CWD-relative ones) strictly fail; absolute paths succeed.
    const s3 = try std.fmt.bufPrint(&script_buf,
        \\cv.paste("1\n\nH 0 0 0\n", as_new=True, discard=True)
        \\assert cv.sources() == []
        \\for bad_rel in ("COLVAR", "{s}"):
        \\    try:
        \\        cv.attach_data(bad_rel)
        \\        assert False, f"expected ValueError for relative path {{bad_rel}} on unsaved doc"
        \\    except ValueError:
        \\        pass
        \\cv.attach_data("{s}")
        \\assert cv.sources() == ["{s}"]
        \\for bad_rel in ("COLVAR", "{s}"):
        \\    try:
        \\        cv.detach_data(bad_rel)
        \\        assert False
        \\    except ValueError:
        \\        pass
        \\cv.detach_data("{s}")
        \\assert cv.sources() == []
    , .{ colvar_cwd_rel, colvar_abs, colvar_abs, colvar_cwd_rel, colvar_abs });
    try runPython(&t, s3);

    // UI echo on unsaved document uses canonical absolute path.
    t.app.console.log.clear();
    data_mod.attach(&t.app, colvar_abs);
    const want_unsaved_echo = try std.fmt.allocPrint(TestApp.gpa, "cv.attach_data(\"{s}\")", .{colvar_abs});
    defer TestApp.gpa.free(want_unsaved_echo);
    try std.testing.expectEqualStrings(want_unsaved_echo, t.app.console.log.entries.items[0].text);
}

test "D37 Ticket 02: TestApp + CPython worker scanner parity, Console globals, zero_indexed, data(), staleness, errors, and cancel" {
    const scan = @import("../python/scan.zig");
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const traj_xyz =
        \\4
        \\energy=-10.5
        \\C 0.0 0.0 0.0
        \\C 1.5 0.0 0.0
        \\C 2.5 1.0 0.0
        \\C 2.5 1.0 1.5
        \\4
        \\energy=-9.25
        \\C 0.0 0.0 0.0
        \\C 2.0 0.0 0.0
        \\C 3.0 1.2 0.0
        \\C 3.0 1.2 1.8
        \\4
        \\energy=-8.0
        \\C 0.0 0.0 0.0
        \\C 2.5 0.0 0.0
        \\C 3.2 1.5 0.0
        \\C 3.2 1.5 -1.4
        \\4
        \\energy=-7.5
        \\C 0.0 0.0 0.0
        \\C 3.0 0.0 0.0
        \\C 4.0 1.8 0.0
        \\C 4.0 1.8 2.0
        \\
    ;
    const colvar =
        \\#! FIELDS time cv1
        \\0.0 10.0
        \\1.0 20.0
        \\2.0 30.0
        \\3.0 40.0
        \\
    ;
    try tmp.dir.writeFile(TestApp.io, .{ .sub_path = "traj.xyz", .data = traj_xyz });
    try tmp.dir.writeFile(TestApp.io, .{ .sub_path = "COLVAR", .data = colvar });

    var rel_buf: [256]u8 = undefined;
    const traj_abs = try Io.Dir.cwd().realPathFileAlloc(TestApp.io, try std.fmt.bufPrint(&rel_buf, ".zig-cache/tmp/{s}/traj.xyz", .{&tmp.sub_path}), TestApp.gpa);
    defer TestApp.gpa.free(traj_abs);

    var t: TestApp = try .init(1);
    defer t.deinit();

    // Open trajectory, attach COLVAR by document-relative path, and capture cv.distance/angle/dihedral reference values in Console globals.
    var script_buf: [4096]u8 = undefined;
    const setup_py = try std.fmt.bufPrint(&script_buf,
        \\cv.open("{s}", discard=True, offer_data=False)
        \\cv.attach_data("COLVAR")
        \\cv0 = cv.zero_indexed()
        \\ref_d = [cv.distance(1, 2, frame=k) for k in range(1, 5)]
        \\ref_a = [cv.angle(1, 2, 3, frame=k) for k in range(1, 5)]
        \\ref_t = [cv.dihedral(1, 2, 3, 4, frame=k) for k in range(1, 5)]
        \\ref_d0 = [cv0.distance(0, 1, frame=k) for k in range(0, 4)]
        \\bias_k = 2.5
        \\def custom_fn(f):
        \\    return f.d(1, 2) * bias_k + f.data("COLVAR", "cv1")
    , .{traj_abs});
    try runPython(&t, setup_py);
    try readAll(&t.app);

    const rt = t.app.console.runtime.?;
    const doc = &t.app.doc.?;

    // Helper to collect scalar scan chunks into owned slices.
    const ScalarCollect = struct {
        gpa: Allocator,
        vals: std.ArrayList(f64) = .empty,
        stale: std.ArrayList(bool) = .empty,
        fn deinit(self: *@This()) void {
            self.vals.deinit(self.gpa);
            self.stale.deinit(self.gpa);
        }
        fn onChunk(ctx: ?*anyopaque, ch: scan.ScalarChunk) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.vals.appendSlice(self.gpa, ch.values) catch @panic("oom");
            self.stale.appendSlice(self.gpa, ch.stale) catch @panic("oom");
        }
    };

    // 1. Capture snapshot and verify bit-exact parity of d/a/t with cv.distance/angle/dihedral + zero_indexed + Console globals + data().
    {
        var snap = try scan.ScanSnapshot.capture(TestApp.gpa, data_mod.docPath(&t.app), doc.source, &t.app.session, t.app.data.sources.items);
        defer snap.deinit(TestApp.gpa);

        // Compare d(1,2) vs ref_d[frame - 1], a(1,2,3) vs ref_a[frame - 1], t(1,2,3,4) vs ref_t[frame - 1] inside Python!
        var diff_col: ScalarCollect = .{ .gpa = TestApp.gpa };
        defer diff_col.deinit();
        var out = rt.eval(.{ .scan_scalar = .{
            .snapshot = &snap,
            .target = .{ .expr = "abs(d(1, 2) - ref_d[frame - 1]) + abs(a(1, 2, 3) - ref_a[frame - 1]) + abs(t(1, 2, 3, 4) - ref_t[frame - 1])" },
            .opts = .{ .chunk_size = 2 },
            .sink = .{ .ctx = &diff_col, .on_chunk = ScalarCollect.onChunk },
        } }).scan;
        defer out.deinit(TestApp.gpa);
        try expectEqual(scan.ScanOutcome.done, out);
        try expectEqual(@as(usize, 4), diff_col.vals.items.len);
        for (diff_col.vals.items, diff_col.stale.items) |err_sum, st| {
            try std.testing.expectApproxEqAbs(@as(f64, 0.0), err_sum, 1e-12);
            try expect(!st);
        }

        // Verify zero_indexed parity with cv.zero_indexed().distance(0, 1, frame=k).
        var z_col: ScalarCollect = .{ .gpa = TestApp.gpa };
        defer z_col.deinit();
        var z_out = rt.eval(.{ .scan_scalar = .{
            .snapshot = &snap,
            .target = .{ .expr = "abs(d(0, 1) - ref_d0[frame])" },
            .opts = .{ .zero_indexed = true },
            .sink = .{ .ctx = &z_col, .on_chunk = ScalarCollect.onChunk },
        } }).scan;
        defer z_out.deinit(TestApp.gpa);
        try expectEqual(scan.ScanOutcome.done, z_out);
        for (z_col.vals.items) |e| try std.testing.expectApproxEqAbs(@as(f64, 0.0), e, 1e-12);

        // Verify callable from Console namespace + data("COLVAR", "cv1") + Console global bias_k.
        const env = rt.scanEnvLocked().?;
        const gs = env.abi.PyGILState_Ensure();
        const py_fn = env.abi.PyDict_GetItemString(env.user_ns, "custom_fn").?;
        env.abi.incRef(py_fn);
        env.abi.PyGILState_Release(gs);
        defer {
            const gs2 = env.abi.PyGILState_Ensure();
            env.abi.decRef(py_fn);
            env.abi.PyGILState_Release(gs2);
        }
        var fn_col: ScalarCollect = .{ .gpa = TestApp.gpa };
        defer fn_col.deinit();
        var fn_out = rt.eval(.{ .scan_scalar = .{ .snapshot = &snap, .target = .{ .callable = py_fn }, .sink = .{ .ctx = &fn_col, .on_chunk = ScalarCollect.onChunk } } }).scan;
        defer fn_out.deinit(TestApp.gpa);
        try expectEqual(scan.ScanOutcome.done, fn_out);
        // Frame 0: 1.5*2.5 + 10 = 13.75; Frame 1: 2.0*2.5 + 20 = 25.0; Frame 2: 2.5*2.5 + 30 = 36.25; Frame 3: 3.0*2.5 + 40 = 47.5
        try std.testing.expectApproxEqAbs(@as(f64, 13.75), fn_col.vals.items[0], 1e-6);
        try std.testing.expectApproxEqAbs(@as(f64, 25.0), fn_col.vals.items[1], 1e-6);
        try std.testing.expectApproxEqAbs(@as(f64, 36.25), fn_col.vals.items[2], 1e-6);
        try std.testing.expectApproxEqAbs(@as(f64, 47.5), fn_col.vals.items[3], 1e-6);
        try std.testing.expectEqualSlices(bool, &.{ false, false, false, false }, fn_col.stale.items);
    }

    // 2. Edit frame 2 (0-based 1) via cv.goto(2) + cv.set_distance(1, 2, 4.2) and verify live geometry vs dynamic staleness!
    try runPython(&t, "cv.goto(2)\ncv.set_distance(1, 2, 4.2)");
    {
        var single = try scan.ScanSnapshot.captureSingleFrame(TestApp.gpa, data_mod.docPath(&t.app), doc.source, 1, &t.app.session, t.app.data.sources.items);
        defer single.deinit(TestApp.gpa);

        var r_dist = rt.eval(.{ .scalar_frame = .{ .snapshot = &single, .target = .{ .expr = "d(1, 2)" }, .frame_index = 1 } }).scalar;
        defer r_dist.deinit(TestApp.gpa);
        try std.testing.expectApproxEqAbs(@as(f64, 4.2), r_dist.ok.value, 1e-5);
        try expect(!r_dist.ok.stale);

        var r_energy = rt.eval(.{ .scalar_frame = .{ .snapshot = &single, .target = .{ .expr = "energy" }, .frame_index = 1 } }).scalar;
        defer r_energy.deinit(TestApp.gpa);
        try std.testing.expectApproxEqAbs(@as(f64, -9.25), r_energy.ok.value, 1e-9);
        try expect(r_energy.ok.stale);

        var r_data = rt.eval(.{ .scalar_frame = .{ .snapshot = &single, .target = .{ .expr = "data('COLVAR', 'cv1')" }, .frame_index = 1 } }).scalar;
        defer r_data.deinit(TestApp.gpa);
        try std.testing.expectApproxEqAbs(@as(f64, 20.0), r_data.ok.value, 1e-9);
        try expect(r_data.ok.stale);

        var r_find = rt.eval(.{ .bool_frame = .{ .snapshot = &single, .target = .{ .expr = "d(1, 2) > 4.0" }, .frame_index = 1 } }).bool_;
        defer r_find.deinit(TestApp.gpa);
        try expectEqual(scan.BoolSample{ .matched = true, .stale = false }, r_find.ok);
    }

    // 3. Undo edit -> single-frame re-eval sees original distance (2.0) and stale == false on energy/data again!
    try runPython(&t, "cv.undo()");
    {
        var single = try scan.ScanSnapshot.captureSingleFrame(TestApp.gpa, data_mod.docPath(&t.app), doc.source, 1, &t.app.session, t.app.data.sources.items);
        defer single.deinit(TestApp.gpa);

        var r_dist = rt.eval(.{ .scalar_frame = .{ .snapshot = &single, .target = .{ .expr = "d(1, 2)" }, .frame_index = 1 } }).scalar;
        defer r_dist.deinit(TestApp.gpa);
        try std.testing.expectApproxEqAbs(@as(f64, 2.0), r_dist.ok.value, 1e-6);
        try expect(!r_dist.ok.stale);

        var r_energy = rt.eval(.{ .scalar_frame = .{ .snapshot = &single, .target = .{ .expr = "energy" }, .frame_index = 1 } }).scalar;
        defer r_energy.deinit(TestApp.gpa);
        try std.testing.expectApproxEqAbs(@as(f64, -9.25), r_energy.ok.value, 1e-9);
        try expect(!r_energy.ok.stale);
    }

    // 4. Redo + revert_frame -> stale clears cleanly, plus verify missing values, strict error abort, and cancellation.
    try runPython(&t, "cv.redo()\ncv.revert_frame()");
    {
        var snap = try scan.ScanSnapshot.capture(TestApp.gpa, data_mod.docPath(&t.app), doc.source, &t.app.session, t.app.data.sources.items);
        defer snap.deinit(TestApp.gpa);

        var r_energy = rt.eval(.{ .scalar_frame = .{ .snapshot = &snap, .target = .{ .expr = "energy" }, .frame_index = 1 } }).scalar;
        defer r_energy.deinit(TestApp.gpa);
        try expect(!r_energy.ok.stale);

        // Missing values (None / NaN / Inf) in bool scan -> false; valid frame 4 -> matched!
        const BoolCollect = struct {
            gpa: Allocator,
            matches: std.ArrayList(usize) = .empty,
            fn deinit(self: *@This()) void {
                self.matches.deinit(self.gpa);
            }
            fn onChunk(ctx: ?*anyopaque, ch: scan.BoolChunk) void {
                const self: *@This() = @ptrCast(@alignCast(ctx.?));
                self.matches.appendSlice(self.gpa, ch.matches) catch @panic("oom");
            }
        };
        var bcol: BoolCollect = .{ .gpa = TestApp.gpa };
        defer bcol.deinit();
        var bout = rt.eval(.{ .scan_bool = .{
            .snapshot = &snap,
            .target = .{ .expr = "None if frame == 1 else (float('nan') if frame == 2 else (float('inf') if frame == 3 else True))" },
            .sink = .{ .ctx = &bcol, .on_chunk = BoolCollect.onChunk },
        } }).scan;
        defer bout.deinit(TestApp.gpa);
        try expectEqual(scan.ScanOutcome.done, bout);
        try std.testing.expectEqualSlices(usize, &.{3}, bcol.matches.items);

        // Strict error abort with exact 1-based frame number.
        var err_col: ScalarCollect = .{ .gpa = TestApp.gpa };
        defer err_col.deinit();
        var err_out = rt.eval(.{ .scan_scalar = .{ .snapshot = &snap, .target = .{ .expr = "d(1, 99) if frame == 3 else d(1, 2)" }, .sink = .{ .ctx = &err_col, .on_chunk = ScalarCollect.onChunk } } }).scan;
        defer err_out.deinit(TestApp.gpa);
        try expect(err_out == .failed);
        try expectEqual(@as(?usize, 2), err_out.failed.frame_index);
        const msg = try err_out.failed.formatUser(TestApp.gpa);
        defer TestApp.gpa.free(msg);
        try expect(std.mem.startsWith(u8, msg, "Frame 3: IndexError"));

        // Pre-cancelled scan exits immediately without evaluating frames.
        var cancel = std.atomic.Value(bool).init(true);
        var cancel_col: ScalarCollect = .{ .gpa = TestApp.gpa };
        defer cancel_col.deinit();
        var c_out = rt.eval(.{ .scan_scalar = .{ .snapshot = &snap, .target = .{ .expr = "1 / 0" }, .opts = .{ .cancel = &cancel }, .sink = .{ .ctx = &cancel_col, .on_chunk = ScalarCollect.onChunk } } }).scan;
        defer c_out.deinit(TestApp.gpa);
        try expectEqual(scan.ScanOutcome.cancelled, c_out);
        try expectEqual(@as(usize, 0), cancel_col.vals.items.len);
    }
}

test "D37 Ticket 04: Find frames end-to-end (expr, callable, zero_indexed, range, stepping/wrap, live edit re-eval, stats, errors, UI scan & echo)" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const traj_xyz =
        \\4
        \\energy=-10.5
        \\C 0.0 0.0 0.0
        \\C 1.5 0.0 0.0
        \\C 2.5 1.0 0.0
        \\C 2.5 1.0 1.5
        \\4
        \\energy=-9.25
        \\C 0.0 0.0 0.0
        \\C 2.0 0.0 0.0
        \\C 3.0 1.2 0.0
        \\C 3.0 1.2 1.8
        \\4
        \\energy=-8.0
        \\C 0.0 0.0 0.0
        \\C 2.5 0.0 0.0
        \\C 3.2 1.5 0.0
        \\C 3.2 1.5 -1.4
        \\4
        \\energy=-7.5
        \\C 0.0 0.0 0.0
        \\C 3.0 0.0 0.0
        \\C 4.0 1.8 0.0
        \\C 4.0 1.8 2.0
        \\
    ;
    const colvar =
        \\#! FIELDS time cv1
        \\0.0 10.0
        \\1.0 20.0
        \\2.0 30.0
        \\3.0 40.0
        \\
    ;
    try tmp.dir.writeFile(TestApp.io, .{ .sub_path = "traj.xyz", .data = traj_xyz });
    try tmp.dir.writeFile(TestApp.io, .{ .sub_path = "COLVAR", .data = colvar });

    var rel_buf: [256]u8 = undefined;
    const traj_abs = try Io.Dir.cwd().realPathFileAlloc(TestApp.io, try std.fmt.bufPrint(&rel_buf, ".zig-cache/tmp/{s}/traj.xyz", .{&tmp.sub_path}), TestApp.gpa);
    defer TestApp.gpa.free(traj_abs);

    var t: TestApp = try .init(1);
    defer t.deinit();

    var script_buf: [4096]u8 = undefined;
    const setup_py = try std.fmt.bufPrint(&script_buf,
        \\cv.open("{s}", discard=True, offer_data=False)
        \\cv.attach_data("COLVAR")
        \\cv.add_lane("COLVAR", "cv1")
    , .{traj_abs});
    try runPython(&t, setup_py);
    try readAll(&t.app);

    // 1. String expr, range scoping, zero_indexed, cv.matches(), and playhead does NOT auto-move.
    try runPython(&t,
        \\assert cv.frame() == 1
        \\m1 = cv.find("d(1, 2) >= 2.0 and energy < -7.8")
        \\assert m1 == [2, 3], f"got {m1}"
        \\assert cv.matches() == [2, 3]
        \\assert cv.zero_indexed().matches() == [1, 2]
        \\assert cv.frame() == 1
        \\m0 = cv.zero_indexed().find("d(0, 1) >= 2.5", start=1, end=3)
        \\assert m0 == [2, 3], f"got {m0}"
        \\assert cv.matches() == [3, 4]
        \\assert cv.zero_indexed().matches() == [2, 3]
    );
    try expectEqual(@as(usize, 0), t.app.doc.?.current);

    // 2. Python callable overload + Console globals + data("COLVAR", "cv1").
    try runPython(&t,
        \\thresh = 25.0
        \\def pred(f):
        \\    return f.data("COLVAR", "cv1") >= thresh
        \\assert cv.find(pred) == [3, 4]
        \\assert cv.find(pred, start=1, end=3) == [3]
        \\assert cv.zero_indexed().find(lambda f: f.d(0, 1) <= 2.0, start=0, end=2) == [0, 1]
    );
    try expect(t.app.find.target == .callable);

    // 3. Stepping & wrap-around via Python commands AND keyboard shortcuts (], [, F3, Shift+F3) while N stays atom_numbers!
    try runPython(&t,
        \\assert cv.find("frame in (2, 4)") == [2, 4]
        \\cv.goto(1)
        \\cv.next_match()
        \\assert cv.frame() == 2
        \\assert abs(cv.distance(1, 2) - 2.0) < 1e-5
        \\cv.next_match()
        \\assert cv.frame() == 4
        \\assert abs(cv.distance(1, 2) - 3.0) < 1e-5
        \\cv.next_match()
        \\assert cv.frame() == 2
    );
    try std.testing.expectEqualStrings("Wrapped to first match", t.app.find.currentNote(t.app.seconds()).?);

    try runPython(&t,
        \\cv.prev_match()
        \\assert cv.frame() == 4
    );
    try std.testing.expectEqualStrings("Wrapped to last match", t.app.find.currentNote(t.app.seconds()).?);

    try runPython(&t,
        \\cv.prev_match()
        \\assert cv.frame() == 2
    );
    try expectEqual(@as(?[]const u8, null), t.app.find.currentNote(t.app.seconds()));

    // Keyboard shortcuts: ], [, F3, Shift+F3, and N still toggles atom_numbers.
    const sendKey = struct {
        fn f(app: *App, key: c.SDL_Keycode, mod: c.SDL_Keymod) void {
            var ev: c.SDL_Event = .{ .type = c.SDL_EVENT_KEY_DOWN };
            ev.key = .{ .type = c.SDL_EVENT_KEY_DOWN, .key = key, .mod = mod, .down = true, .repeat = false };
            app.handleEvent(&ev, false, false);
        }
    }.f;
    sendKey(&t.app, c.SDLK_RIGHTBRACKET, 0);
    try expectEqual(@as(usize, 3), t.app.doc.?.current);
    sendKey(&t.app, c.SDLK_LEFTBRACKET, 0);
    try expectEqual(@as(usize, 1), t.app.doc.?.current);
    sendKey(&t.app, c.SDLK_F3, 0);
    try expectEqual(@as(usize, 3), t.app.doc.?.current);
    sendKey(&t.app, c.SDLK_F3, c.SDL_KMOD_SHIFT);
    try expectEqual(@as(usize, 1), t.app.doc.?.current);
    const nums_before = t.app.show_atom_numbers;
    sendKey(&t.app, c.SDLK_N, 0);
    try expectEqual(!nums_before, t.app.show_atom_numbers);
    try expectEqual(@as(usize, 1), t.app.doc.?.current);

    // 4. Live single-frame re-evaluation on edit, undo, redo, revert (string expr + callable + scoped).
    try runPython(&t,
        \\assert cv.find("d(1, 2) > 2.2") == [3, 4]
        \\cv.goto(2)
        \\cv.set_distance(1, 2, 4.0)
        \\assert cv.matches() == [2, 3, 4]
        \\cv.undo()
        \\assert cv.matches() == [3, 4]
        \\cv.redo()
        \\assert cv.matches() == [2, 3, 4]
        \\cv.revert_frame()
        \\assert cv.matches() == [3, 4]
        \\assert cv.find(lambda f: f.d(1, 2) > 2.2) == [3, 4]
        \\cv.set_distance(1, 2, 4.0)
        \\assert cv.matches() == [2, 3, 4]
        \\cv.undo()
        \\assert cv.matches() == [3, 4]
        \\assert cv.find("d(1, 2) > 2.2", start=3, end=4) == [3, 4]
        \\cv.set_distance(1, 2, 4.0)
        \\assert cv.matches() == [3, 4]
        \\cv.undo()
    );

    // 5. Filtered lane min/max stats over matches and marked range intersection (energy + attached lane).
    try runPython(&t,
        \\assert cv.find("frame in (1, 3, 4)") == [1, 3, 4]
        \\cv.mark_range(2, 3)
    );
    const energies = [_]f64{ -10.5, -9.25, -8.0, -7.5 };
    const e_matches = find_mod.rangeOverMatchesPerFrame(t.app.find.matches.items(), null, &energies);
    try std.testing.expectApproxEqAbs(@as(f64, -10.5), e_matches.lo, 1e-9);
    try std.testing.expectApproxEqAbs(@as(f64, -7.5), e_matches.hi, 1e-9);
    const e_inter = find_mod.rangeOverMatchesPerFrame(t.app.find.matches.items(), plot_mod.markedRange(&t.app), &energies);
    try std.testing.expectApproxEqAbs(@as(f64, -8.0), e_inter.lo, 1e-9);
    try std.testing.expectApproxEqAbs(@as(f64, -8.0), e_inter.hi, 1e-9);

    const lane = t.app.data.lanes.items[0];
    lane.source.lock();
    const al = lane.source.aligned(t.app.doc.?.frameCount());
    const col_vals = lane.source.table.columns[lane.column].values.items;
    const l_matches = find_mod.rangeOverMatchesAligned(t.app.find.matches.items(), null, col_vals, al);
    const l_inter = find_mod.rangeOverMatchesAligned(t.app.find.matches.items(), plot_mod.markedRange(&t.app), col_vals, al);
    lane.source.unlock();
    try std.testing.expectApproxEqAbs(@as(f64, 10.0), l_matches.lo, 1e-9);
    try std.testing.expectApproxEqAbs(@as(f64, 40.0), l_matches.hi, 1e-9);
    try std.testing.expectApproxEqAbs(@as(f64, 30.0), l_inter.lo, 1e-9);
    try std.testing.expectApproxEqAbs(@as(f64, 30.0), l_inter.hi, 1e-9);

    // 6. Failure paths preserve prior matches, and syntax/runtime errors report exact frame.
    try runPython(&t,
        \\try:
        \\    cv.find("True", start=4, end=2)
        \\    assert False
        \\except ValueError:
        \\    pass
        \\assert cv.matches() == [1, 3, 4]
        \\try:
        \\    cv.find("True", start=99)
        \\    assert False
        \\except IndexError:
        \\    pass
        \\assert cv.matches() == [1, 3, 4]
        \\try:
        \\    cv.find("d(1, ")
        \\    assert False
        \\except ValueError as e:
        \\    assert "SyntaxError" in str(e), str(e)
        \\try:
        \\    cv.find("d(1, 99) < 2.0 if frame == 3 else False")
        \\    assert False
        \\except RuntimeError as e:
        \\    assert str(e).startswith("Frame 3: IndexError"), str(e)
        \\cv.clear_find()
        \\assert cv.matches() == []
        \\try:
        \\    cv.next_match()
        \\    assert False
        \\except RuntimeError:
        \\    pass
    );

    // 7. UI-initiated async background scan, replacement cancellation, clear_find, and Console echoing.
    t.app.console.log.clear();
    dispatch_mod.ui(&t.app, .{ .find = .{ .expr = "d(1, 2) > 2.2" } });
    // Immediately start a replacement Find to verify cancel & join safety.
    dispatch_mod.ui(&t.app, .{ .find = .{ .expr = "d(1, 2) < 2.2", .start = .fromZero(0), .end = .fromZero(2) } });
    while (t.app.find.isScanning()) {
        find_mod.update(&t.app);
        try TestApp.io.sleep(.fromMilliseconds(1), .awake);
    }
    try expectEqual(find_mod.Status.done, t.app.find.status);
    try std.testing.expectEqualSlices(usize, &.{ 0, 1 }, t.app.find.matches.items());

    dispatch_mod.ui(&t.app, .{ .clear_find = .{} });
    try expectEqual(@as(usize, 0), t.app.find.matchCount());
    try expect(!t.app.find.isActive());

    // Check Console echoed UI commands cleanly.
    var saw_find_echo = false;
    var saw_clear_echo = false;
    for (t.app.console.log.entries.items) |entry| {
        if (entry.kind == .command) {
            if (std.mem.eql(u8, entry.text, "cv.find(\"d(1, 2) < 2.2\", start=1, end=3)")) saw_find_echo = true;
            if (std.mem.eql(u8, entry.text, "cv.clear_find()")) saw_clear_echo = true;
        }
    }
    try expect(saw_find_echo);
    try expect(saw_clear_echo);

    // Closing document while a scan is in flight cancels/joins cleanly with zero leaks.
    dispatch_mod.ui(&t.app, .{ .find = .{ .expr = "True" } });
    t.app.closeDocument();
    try expect(!t.app.find.isScanning());
    try expect(!t.app.find.isActive());
}

fn waitComputedDone(app: *App) !void {
    computed_mod.update(app);
    for (app.computed.vars.items) |v| {
        const sig = try cv.Signal.create(app.gpa);
        defer sig.release(app.gpa);
        v.watchScan(app.io, app.gpa, sig);
        try sig.wait(app.io);
    }
    computed_mod.update(app);
}

test "D37 Ticket 03: computed variables API, callables, zero_indexed, live edit re-eval, X-axis, one-click Plot, and errors" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const traj_xyz =
        \\4
        \\energy=-10.5
        \\C 0.0 0.0 0.0
        \\C 1.5 0.0 0.0
        \\C 2.5 1.0 0.0
        \\C 2.5 1.0 1.5
        \\4
        \\energy=-9.25
        \\C 0.0 0.0 0.0
        \\C 2.0 0.0 0.0
        \\C 3.0 1.2 0.0
        \\C 3.0 1.2 1.8
        \\4
        \\energy=-8.0
        \\C 0.0 0.0 0.0
        \\C 2.5 0.0 0.0
        \\C 3.2 1.5 0.0
        \\C 3.2 1.5 -1.4
        \\4
        \\energy=-7.5
        \\C 0.0 0.0 0.0
        \\C 3.0 0.0 0.0
        \\C 4.0 1.8 0.0
        \\C 4.0 1.8 2.0
        \\
    ;
    const colvar =
        \\#! FIELDS time cv1
        \\0.0 10.0
        \\1.0 20.0
        \\2.0 30.0
        \\3.0 40.0
        \\
    ;
    try tmp.dir.writeFile(TestApp.io, .{ .sub_path = "traj.xyz", .data = traj_xyz });
    try tmp.dir.writeFile(TestApp.io, .{ .sub_path = "COLVAR", .data = colvar });

    var rel_buf: [256]u8 = undefined;
    const traj_abs = try Io.Dir.cwd().realPathFileAlloc(TestApp.io, try std.fmt.bufPrint(&rel_buf, ".zig-cache/tmp/{s}/traj.xyz", .{&tmp.sub_path}), TestApp.gpa);
    defer TestApp.gpa.free(traj_abs);

    var t: TestApp = try .init(1);
    defer t.deinit();

    // 1. Open trajectory, attach COLVAR, and verify synchronous Python API:
    //    expressions, callables, auto-units, unit overrides, missing values, zero_indexed, strict errors.
    var script_buf: [8192]u8 = undefined;
    const s1 = try std.fmt.bufPrint(&script_buf,
        \\cv.open("{s}", discard=True, offer_data=False)
        \\cv.attach_data("COLVAR")
    , .{traj_abs});
    try runPython(&t, s1);
    try readAll(&t.app);

    const s2 =
        \\assert cv.variables() == []
        \\cv.add_variable("d(1, 2)")
        \\cv.add_variable("a(1, 2, 3)", name="ang", plot=False)
        \\cv.add_variable("t(1, 2, 3, 4)", name="dih", unit="deg")
        \\cv.add_variable("energy", name="e")
        \\cv.add_variable("data('COLVAR', 'cv1')", name="cv1")
        \\cv.add_variable("None if frame == 2 else (float('nan') if frame == 3 else d(1, 2))", name="sparse")
        \\cv.add_variable(lambda f: f.d(1, 2) * 10.0, name="cb10", unit="pm")
        \\def named_fn(f):
        \\    return f.d(1, 2) + 1.0
        \\cv.add_variable(named_fn)
        \\cv0 = cv.zero_indexed()
        \\cv0.add_variable("d(0, 1) + frame", name="z_expr")
        \\cv0.add_variable(lambda f: f.d(0, 1) + f.frame, name="z_fn")
        \\assert cv.variables() == ["d(1, 2)", "ang", "dih", "e", "cv1", "sparse", "cb10", "named_fn", "z_expr", "z_fn"]
        \\vals_d = cv.variable_values("d(1, 2)")
        \\assert len(vals_d) == 4
        \\assert all(abs(a - b) < 1e-6 for a, b in zip(vals_d, [1.5, 2.0, 2.5, 3.0]))
        \\vals_sp = cv.variable_values("sparse")
        \\assert vals_sp[0] is not None and abs(vals_sp[0] - 1.5) < 1e-6
        \\assert vals_sp[1] is None and vals_sp[2] is None
        \\assert vals_sp[3] is not None and abs(vals_sp[3] - 3.0) < 1e-6
        \\vals_cb = cv.variable_values("cb10")
        \\assert all(abs(a - b) < 1e-5 for a, b in zip(vals_cb, [15.0, 20.0, 25.0, 30.0]))
        \\vals_nf = cv.variable_values("named_fn")
        \\assert all(abs(a - b) < 1e-6 for a, b in zip(vals_nf, [2.5, 3.0, 3.5, 4.0]))
        \\assert all(abs(a - b) < 1e-6 for a, b in zip(cv.variable_values("z_expr"), [1.5, 3.0, 4.5, 6.0]))
        \\assert all(abs(a - b) < 1e-6 for a, b in zip(cv.variable_values("z_fn"), [1.5, 3.0, 4.5, 6.0]))
        \\
        \\# Strict error paths must leave cv.variables() unchanged!
        \\before = list(cv.variables())
        \\for bad_fn, exc in (
        \\    (lambda: cv.add_variable("d(1, 2)"), ValueError),  # duplicate name
        \\    (lambda: cv.add_variable(lambda f: 1.0), ValueError),  # anonymous lambda without name=
        \\    (lambda: cv.add_variable("d(1,"), ValueError),  # syntax error
        \\    (lambda: cv.add_variable("d(1, 99) if frame == 3 else d(1, 2)", name="oom_idx"), RuntimeError),  # frame 3 error
        \\    (lambda: cv.add_variable("cv.frame()", name="reentrant"), RuntimeError),  # cv.* inside scan
        \\    (lambda: cv.variable_values("nope"), ValueError),
        \\    (lambda: cv.variable_lane("nope", True), ValueError),
        \\    (lambda: cv.variable_dots("nope", True), ValueError),
        \\    (lambda: cv.remove_variable("nope"), ValueError),
        \\):
        \\    try:
        \\        bad_fn()
        \\        assert False, "expected exception"
        \\    except exc as ex:
        \\        if "oom_idx" in repr(bad_fn):
        \\            assert "Frame 3:" in str(ex)
        \\assert cv.variables() == before
        \\
        \\# Verify Frame 3 error message explicitly
        \\try:
        \\    cv.add_variable("d(1, 99) if frame == 3 else d(1, 2)", name="bad_f3")
        \\    assert False
        \\except RuntimeError as ex:
        \\    assert "Frame 3:" in str(ex) and "IndexError" in str(ex)
        \\assert "bad_f3" not in cv.variables()
    ;
    try runPython(&t, s2);

    // Check auto-inferred & explicit units and plot flags on Zig state.
    const v_d = t.app.computed.findByName("d(1, 2)").?;
    try std.testing.expectEqualStrings("Å", v_d.unit.?);
    try expect(v_d.has_lane);
    const v_ang = t.app.computed.findByName("ang").?;
    try std.testing.expectEqualStrings("°", v_ang.unit.?);
    try expect(!v_ang.has_lane);
    const v_dih = t.app.computed.findByName("dih").?;
    try std.testing.expectEqualStrings("deg", v_dih.unit.?);
    const v_e = t.app.computed.findByName("e").?;
    const v_cv1 = t.app.computed.findByName("cv1").?;
    const v_cb = t.app.computed.findByName("cb10").?;

    // 2. Toggle lanes, dots, and fit/reset scales.
    try runPython(&t, "cv.variable_lane('ang', True)\ncv.variable_dots('d(1, 2)', True)");
    try expect(v_ang.has_lane);
    try expect(v_d.points);
    plot_mod.fitScales(&t.app);
    try expect(v_d.fitted != null);
    plot_mod.resetScales(&t.app);
    try expect(v_d.fitted == null);

    // 3. Live edit re-evaluation (edit, undo, redo, revert) + dynamic D32 staleness + pyramid update!
    try runPython(&t, "cv.goto(2)\ncv.set_distance(1, 2, 4.5)");
    {
        const s_d = computed_mod.sampleAt(&t.app, v_d, 1);
        try std.testing.expectApproxEqAbs(@as(f64, 4.5), s_d.value.?, 1e-4);
        try expect(!s_d.stale);
        const sc_d = computed_mod.scaleOf(&t.app, v_d).?;
        try std.testing.expectApproxEqAbs(@as(f64, 4.5), sc_d.hi, 1e-4);

        const s_cb = computed_mod.sampleAt(&t.app, v_cb, 1);
        try std.testing.expectApproxEqAbs(@as(f64, 45.0), s_cb.value.?, 1e-3);
        try expect(!s_cb.stale);

        const s_e = computed_mod.sampleAt(&t.app, v_e, 1);
        try std.testing.expectApproxEqAbs(@as(f64, -9.25), s_e.value.?, 1e-9);
        try expect(s_e.stale);

        const s_cv1 = computed_mod.sampleAt(&t.app, v_cv1, 1);
        try std.testing.expectApproxEqAbs(@as(f64, 20.0), s_cv1.value.?, 1e-9);
        try expect(s_cv1.stale);
    }

    // Undo restores distance 2.0, clears staleness, and updates pyramid hi back to 3.0.
    try runPython(&t, "cv.undo()");
    {
        const s_d = computed_mod.sampleAt(&t.app, v_d, 1);
        try std.testing.expectApproxEqAbs(@as(f64, 2.0), s_d.value.?, 1e-5);
        try expect(!s_d.stale);
        const sc_d = computed_mod.scaleOf(&t.app, v_d).?;
        try std.testing.expectApproxEqAbs(@as(f64, 3.0), sc_d.hi, 1e-5);
        try expect(!computed_mod.sampleAt(&t.app, v_e, 1).stale);
        try expect(!computed_mod.sampleAt(&t.app, v_cv1, 1).stale);
    }

    // Redo re-applies edit and staleness; revert_frame restores file frame and clears staleness.
    try runPython(&t, "cv.redo()");
    try std.testing.expectApproxEqAbs(@as(f64, 4.5), computed_mod.sampleAt(&t.app, v_d, 1).value.?, 1e-4);
    try expect(computed_mod.sampleAt(&t.app, v_e, 1).stale);
    try runPython(&t, "cv.revert_frame()");
    try std.testing.expectApproxEqAbs(@as(f64, 2.0), computed_mod.sampleAt(&t.app, v_d, 1).value.?, 1e-5);
    try expect(!computed_mod.sampleAt(&t.app, v_e, 1).stale);
    try expect(!computed_mod.sampleAt(&t.app, v_cv1, 1).stale);

    // 4. Monotonic computed variable as X-axis; non-monotonic refused cleanly; removal resets axis.
    try runPython(&t,
        \\cv.add_variable("abs(frame - 2.5)", name="vshape")
        \\try:
        \\    cv.set_axis("vshape")
        \\    assert False
        \\except ValueError:
        \\    pass
        \\cv.set_axis("d(1, 2)")
    );
    try expect(t.app.data.axis != null and t.app.data.axis.? == .computed);
    try expectEqual(v_d.id, t.app.data.axis.?.computed);
    t.app.timeline.updateCoord(&t.app, &t.app.doc.?);
    try expect(t.app.timeline.coord != null);
    try std.testing.expectEqualStrings("Å", plot_mod.coordUnit(&t.app).?);

    // Removing the variable resets X-axis back to frames cleanly.
    try runPython(&t, "cv.remove_variable('d(1, 2)')");
    try expect(t.app.data.axis == null);
    t.app.timeline.updateCoord(&t.app, &t.app.doc.?);
    try expect(t.app.timeline.coord == null);

    // 5. One-click measurement bar Plot: creates d/a/t, turns lane back on without duplicating/erroring.
    t.app.console.log.clear();
    t.app.selectAtomsExact(&.{ .fromZero(0), .fromZero(1) });
    computed_mod.plotSelection(&t.app);
    try waitComputedDone(&t.app);
    const plotted_d = t.app.computed.findByName("d(1, 2)").?;
    try expect(plotted_d.has_lane);
    try std.testing.expectEqualStrings("Å", plotted_d.unit.?);
    try std.testing.expectEqualStrings("cv.add_variable(\"d(1, 2)\")", t.app.console.log.entries.items[0].text);

    // Turn lane off, click Plot again -> turns lane back on without creating duplicate!
    const count_before = t.app.computed.vars.items.len;
    plotted_d.has_lane = false;
    computed_mod.plotSelection(&t.app);
    try expectEqual(count_before, t.app.computed.vars.items.len);
    try expect(plotted_d.has_lane);

    // Click Plot again while already on -> idempotent, no duplicate, no error.
    computed_mod.plotSelection(&t.app);
    try expectEqual(count_before, t.app.computed.vars.items.len);

    // Select 3 atoms whose expression "a(1, 2, 3)" already exists under name "ang": turns its lane on without duplicating!
    v_ang.has_lane = false;
    t.app.selectAtomsExact(&.{ .fromZero(0), .fromZero(1), .fromZero(2) });
    computed_mod.plotSelection(&t.app);
    try expectEqual(count_before, t.app.computed.vars.items.len);
    try expect(v_ang.has_lane);

    // Select 3 and 4 atoms with fresh expressions -> creates a(1, 3, 4) and t(4, 3, 2, 1) with ° units.
    t.app.selectAtomsExact(&.{ .fromZero(0), .fromZero(2), .fromZero(3) });
    computed_mod.plotSelection(&t.app);
    try waitComputedDone(&t.app);
    try std.testing.expectEqualStrings("°", t.app.computed.findByName("a(1, 3, 4)").?.unit.?);

    t.app.selectAtomsExact(&.{ .fromZero(3), .fromZero(2), .fromZero(1), .fromZero(0) });
    computed_mod.plotSelection(&t.app);
    try waitComputedDone(&t.app);
    try std.testing.expectEqualStrings("°", t.app.computed.findByName("t(4, 3, 2, 1)").?.unit.?);

    // 6. Clean cancellation & closeDocument with active background scan (zero leaks).
    _ = try computed_mod.addExpr(&t.app, "d(1, 2) + d(2, 3)", "to_cancel", null, true, false);
    t.app.closeDocument();
    try expectEqual(@as(usize, 0), t.app.computed.vars.items.len);
}

test "D37 Ticket 05: save matching frames (XYZ & .traj, edits omit energy, strict empty error, dialog snapshot & echo)" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var in_path_buf: [256]u8 = undefined;
    const in_path = try std.fmt.bufPrint(&in_path_buf, ".zig-cache/tmp/{s}/traj.xyz", .{&tmp.sub_path});
    var out_xyz_buf: [256]u8 = undefined;
    const out_xyz = try std.fmt.bufPrint(&out_xyz_buf, ".zig-cache/tmp/{s}/matches.xyz", .{&tmp.sub_path});
    var out_traj_buf: [256]u8 = undefined;
    const out_traj = try std.fmt.bufPrint(&out_traj_buf, ".zig-cache/tmp/{s}/matches.traj", .{&tmp.sub_path});
    var dialog_traj_buf: [256]u8 = undefined;
    const dialog_traj = try ui.printZ(&dialog_traj_buf, ".zig-cache/tmp/{s}/dialog_matches.traj", .{&tmp.sub_path});

    const input_xyz =
        \\2
        \\f1 energy=-10.0
        \\H 0.0 0.0 0.0
        \\H 1.0 0.0 0.0
        \\2
        \\f2 energy=-20.0
        \\H 0.0 0.0 0.0
        \\H 2.0 0.0 0.0
        \\2
        \\f3 energy=-30.0
        \\H 0.0 0.0 0.0
        \\H 3.0 0.0 0.0
        \\2
        \\f4 energy=-40.0
        \\H 0.0 0.0 0.0
        \\H 1.5 0.0 0.0
        \\2
        \\f5 energy=-50.0
        \\H 0.0 0.0 0.0
        \\H 3.5 0.0 0.0
        \\
    ;
    try std.Io.Dir.cwd().writeFile(TestApp.io, .{ .sub_path = in_path, .data = input_xyz });

    var t: TestApp = try .init(1);
    defer t.deinit();
    t.app.openFile(in_path);
    try t.show(0);

    // 1. Strict error when no Find has been run, and when Find yields 0 matches (no file created).
    var s_buf: [2048]u8 = undefined;
    const s_empty = try std.fmt.bufPrint(&s_buf,
        \\import os
        \\try:
        \\    cv.save("{s}", what="matches")
        \\    assert False, "expected ValueError before find"
        \\except ValueError:
        \\    pass
        \\assert not os.path.exists("{s}")
        \\assert cv.find("d(1, 2) > 99.0") == []
        \\try:
        \\    cv.save("{s}", what="matches")
        \\    assert False, "expected ValueError on empty matches"
        \\except ValueError:
        \\    pass
        \\assert not os.path.exists("{s}")
    , .{ out_xyz, out_xyz, out_xyz, out_xyz });
    try runPython(&t, s_empty);

    // 2. Find matching frames [2, 3, 5], edit frame 3 (omitting its energy per D32),
    //    and save matches to both .xyz and .traj, waiting synchronously until atomic write completes.
    const s_save = try std.fmt.bufPrint(&s_buf,
        \\import os
        \\assert cv.find("d(1, 2) > 1.8") == [2, 3, 5]
        \\cv.goto(3)
        \\cv.set_distance(1, 2, 4.2)
        \\assert cv.matches() == [2, 3, 5]
        \\cv.save("{s}", what="matches")
        \\assert os.path.exists("{s}")
        \\cv.save("{s}", what="matches")
        \\assert os.path.exists("{s}")
    , .{ out_xyz, out_xyz, out_traj, out_traj });
    try runPython(&t, s_save);

    // 3. Verify saved XYZ: exact count 3, preserved frame order, edited frame 3 geometry & omitted energy.
    {
        const text = try std.Io.Dir.cwd().readFileAlloc(TestApp.io, out_xyz, TestApp.gpa, .unlimited);
        defer TestApp.gpa.free(text);
        const frames = try cv.formats.xyz.parseAll(TestApp.gpa, text);
        defer {
            for (frames) |*f| f.deinit(TestApp.gpa);
            TestApp.gpa.free(frames);
        }
        try expectEqual(@as(usize, 3), frames.len);
        try std.testing.expectApproxEqAbs(@as(f32, 2.0), cv.geometry.distance(frames[0].positions, 0, 1), 1e-4);
        try std.testing.expectApproxEqAbs(@as(f64, -20.0), frames[0].energy.?, 1e-9);
        try std.testing.expectApproxEqAbs(@as(f32, 4.2), cv.geometry.distance(frames[1].positions, 0, 1), 1e-4);
        try expectEqual(@as(?f64, null), frames[1].energy);
        try expect(std.mem.indexOf(u8, frames[1].comment, "energy") == null);
        try std.testing.expectApproxEqAbs(@as(f32, 3.5), cv.geometry.distance(frames[2].positions, 0, 1), 1e-4);
        try std.testing.expectApproxEqAbs(@as(f64, -50.0), frames[2].energy.?, 1e-9);
    }

    // 4. Verify saved ASE .traj: exact count 3, preserved frame order, edited frame 3 geometry & omitted energy.
    {
        var opened = try cv.source.open(TestApp.io, TestApp.gpa, .cwd(), out_traj);
        defer opened.source.deinit(TestApp.io, TestApp.gpa);
        try expectEqual(cv.source.Format.ase_traj, opened.format);
        try expectEqual(@as(usize, 3), opened.source.frameCount());

        var f0 = try opened.source.loadFrame(TestApp.io, TestApp.gpa, 0);
        defer f0.deinit(TestApp.gpa);
        var f1 = try opened.source.loadFrame(TestApp.io, TestApp.gpa, 1);
        defer f1.deinit(TestApp.gpa);
        var f2 = try opened.source.loadFrame(TestApp.io, TestApp.gpa, 2);
        defer f2.deinit(TestApp.gpa);

        try std.testing.expectApproxEqAbs(@as(f32, 2.0), cv.geometry.distance(f0.positions, 0, 1), 1e-4);
        try std.testing.expectApproxEqAbs(@as(f64, -20.0), f0.energy.?, 1e-9);
        try std.testing.expectApproxEqAbs(@as(f32, 4.2), cv.geometry.distance(f1.positions, 0, 1), 1e-4);
        try expectEqual(@as(?f64, null), f1.energy);
        try std.testing.expectApproxEqAbs(@as(f32, 3.5), cv.geometry.distance(f2.positions, 0, 1), 1e-4);
        try std.testing.expectApproxEqAbs(@as(f64, -50.0), f2.energy.?, 1e-9);
    }

    // 5. Verify UI dialog path snapshots matches, survives clearing Find while dialog is open,
    //    writes the exact matching frames, echoes cv.save(..., what="matches"), and frees cleanly on cancel.
    t.app.console.log.clear();
    try expect(t.app.captureSaveWhat(.{ .matches = t.app.find.matches.items() }, .{ .xyz, .traj }));
    // Clear Find while dialog is "open": the dialog snapshot must still save all 3 frames!
    dispatch_mod.ui(&t.app, .{ .clear_find = .{} });
    try expectEqual(@as(usize, 0), t.app.find.matchCount());
    var list = [_][*c]const u8{ dialog_traj.ptr, null };
    saveCallback(&t.app, &list, -1);
    t.app.finishSaveDialog();
    t.app.waitSaving();

    // Check dialog-saved .traj has all 3 snapshotted frames.
    {
        var opened = try cv.source.open(TestApp.io, TestApp.gpa, .cwd(), dialog_traj);
        defer opened.source.deinit(TestApp.io, TestApp.gpa);
        try expectEqual(cv.source.Format.ase_traj, opened.format);
        try expectEqual(@as(usize, 3), opened.source.frameCount());
    }

    // Check Console echoed cv.save("<path>", what="matches").
    var want_echo_buf: [320]u8 = undefined;
    const want_echo = try std.fmt.bufPrint(&want_echo_buf, "cv.save(\"{s}\", what=\"matches\")", .{dialog_traj});
    var saw_echo = false;
    for (t.app.console.log.entries.items) |entry| {
        if (entry.kind == .command and std.mem.eql(u8, entry.text, want_echo)) saw_echo = true;
    }
    try expect(saw_echo);

    // Empty snapshot is refused cleanly; cancelled snapshot is freed on deinit with zero leaks.
    try expect(!t.app.captureSaveWhat(.{ .matches = &.{} }, .{ .xyz, .traj }));
    try runPython(&t, "assert cv.find('frame in (1, 5)') == [1, 5]");
    try expect(t.app.captureSaveWhat(.{ .matches = t.app.find.matches.items() }, .{ .xyz, .traj }));
    // Simulate user cancelling dialog (no finishSaveDialog); TestApp.deinit checks for leaks.
    saveCallback(&t.app, null, -1);
}

test "D37 Ticket 06: close and reopen restores expression computed variables, layout, fitted scale, X-axis, and omits callables" {
    var f: RecallFiles = try .init();
    defer f.deinit();
    {
        var xyz: Io.Writer.Allocating = .init(TestApp.gpa);
        defer xyz.deinit();
        for (0..5) |i| {
            const x = 1.0 + @as(f64, @floatFromInt(i)) * 0.5;
            try xyz.writer.print("2\nenergy={d}\nH 0 0 0\nH {d} 0 0\n", .{ -10.0 + @as(f64, @floatFromInt(i)), x });
        }
        try f.tmp.dir.writeFile(TestApp.io, .{ .sub_path = "run.xyz", .data = xyz.written() });
        try f.tmp.dir.writeFile(TestApp.io, .{
            .sub_path = "colvar",
            .data = "time cv1\n0 0\n1 10\n2 20\n3 30\n4 40\n",
        });
    }

    var t: TestApp = try .init(1);
    defer t.deinit();
    t.app.keeper = try f.keeper();

    t.app.openFile(try f.path("run.xyz"));
    data_mod.attach(&t.app, try f.path("colvar"));
    try readAll(&t.app);
    t.app.data.sources.items[0].confirm(5);

    try runPython(&t,
        \\cv.add_variable("d(1, 2)")
        \\cv.add_variable('data("colvar", "cv1") + 1', name="shifted", unit="kJ/mol", plot=False)
        \\cv0 = cv.zero_indexed()
        \\cv0.add_variable("d(0, 1)", name="zero_d", unit="")
        \\cv.add_variable(lambda f: f.d(1, 2) * 100.0, name="session_cb")
        \\cv.set_axis("d(1, 2)")
    );
    try expectEqual(@as(usize, 4), t.app.computed.vars.items.len);

    // Customize lane layout, dots, collapsed state, and fitted scale before closing.
    const orig_d = t.app.computed.findByName("d(1, 2)").?;
    orig_d.slot.resize(7.5);
    orig_d.points = true;
    orig_d.fitted = .{ .lo = 0.5, .hi = 4.0 };
    const orig_shifted = t.app.computed.findByName("shifted").?;
    orig_shifted.slot.collapsed = true;

    t.app.closeDocument();
    try expectEqual(@as(usize, 0), t.app.computed.vars.items.len);

    // Reopen: string expressions, layout, and computed X-axis come back and re-evaluate; callable is omitted.
    t.app.openFile(try f.path("run.xyz"));
    try readAll(&t.app);
    computed_mod.update(&t.app);
    try waitComputedDone(&t.app);

    try expectEqual(@as(usize, 3), t.app.computed.vars.items.len);
    try expect(t.app.computed.findByName("session_cb") == null);

    const v_d = t.app.computed.findByName("d(1, 2)").?;
    try expect(v_d.has_lane);
    try expect(v_d.points);
    try expectEqual(@as(f32, 7.5), v_d.slot.height);
    try expect(!v_d.slot.collapsed);
    try expectEqual(@as(?cv.scale.Scale, .{ .lo = 0.5, .hi = 4.0 }), v_d.fitted);
    try std.testing.expectEqualStrings("Å", v_d.unit.?);
    try std.testing.expectApproxEqAbs(@as(f64, 1.0), computed_mod.sampleAt(&t.app, v_d, 0).value.?, 1e-6);
    try std.testing.expectApproxEqAbs(@as(f64, 3.0), computed_mod.sampleAt(&t.app, v_d, 4).value.?, 1e-6);

    const v_shifted = t.app.computed.findByName("shifted").?;
    try expect(!v_shifted.has_lane);
    try expect(v_shifted.slot.collapsed);
    try std.testing.expectEqualStrings("kJ/mol", v_shifted.unit.?);
    try std.testing.expectApproxEqAbs(@as(f64, 1.0), computed_mod.sampleAt(&t.app, v_shifted, 0).value.?, 1e-6);
    try std.testing.expectApproxEqAbs(@as(f64, 41.0), computed_mod.sampleAt(&t.app, v_shifted, 4).value.?, 1e-6);

    const v_zero = t.app.computed.findByName("zero_d").?;
    try expect(v_zero.zero_indexed);
    try expect(v_zero.unit == null);
    try std.testing.expectApproxEqAbs(@as(f64, 2.0), computed_mod.sampleAt(&t.app, v_zero, 2).value.?, 1e-6);

    // Computed X-axis was restored and resolves to a working coordinate.
    try expect(t.app.data.axis != null and t.app.data.axis.? == .computed);
    try expectEqual(v_d.id, t.app.data.axis.?.computed);
    t.app.timeline.updateCoord(&t.app, &t.app.doc.?);
    try expect(t.app.timeline.coord != null);
    try std.testing.expectEqualStrings("Å", plot_mod.coordUnit(&t.app).?);

    // If the active X-axis was a session-only callable, reopening falls back cleanly to frames.
    try runPython(&t,
        \\cv.add_variable(lambda f: float(f.frame), name="cb_axis")
        \\cv.set_axis("cb_axis")
    );
    t.app.closeDocument();
    t.app.openFile(try f.path("run.xyz"));
    try readAll(&t.app);
    computed_mod.update(&t.app);
    try waitComputedDone(&t.app);

    try expect(t.app.computed.findByName("cb_axis") == null);
    try expectEqual(@as(usize, 3), t.app.computed.vars.items.len);
    try expect(t.app.data.axis == null);
}

test "D37 Ticket 06: reopening without Python keeps computed variables pending and evaluates once Python connects" {
    var f: RecallFiles = try .init();
    defer f.deinit();
    {
        var xyz: Io.Writer.Allocating = .init(TestApp.gpa);
        defer xyz.deinit();
        for (0..4) |i| {
            const x = 1.0 + @as(f64, @floatFromInt(i));
            try xyz.writer.print("2\nenergy=0\nH 0 0 0\nH {d} 0 0\n", .{x});
        }
        try f.tmp.dir.writeFile(TestApp.io, .{ .sub_path = "run.xyz", .data = xyz.written() });
    }

    // First session: create and remember a computed variable + computed X-axis.
    {
        var t1: TestApp = try .init(1);
        defer t1.deinit();
        t1.app.keeper = try f.keeper();
        t1.app.openFile(try f.path("run.xyz"));
        try runPython(&t1,
            \\cv.add_variable("d(1, 2)")
            \\cv.set_axis("d(1, 2)")
        );
        t1.app.closeDocument();
    }

    // Second session: Python is initially unavailable -> restored cleanly as .pending without crashing.
    var t2: TestApp = try .init(1);
    defer t2.deinit();
    t2.app.keeper = try f.keeper();
    t2.app.console.init_error = try TestApp.gpa.dupe(u8, "Python 3.9+ unavailable");
    t2.app.openFile(try f.path("run.xyz"));

    try expectEqual(@as(usize, 1), t2.app.computed.vars.items.len);
    const v_pending = t2.app.computed.findByName("d(1, 2)").?;
    try expect(t2.app.console.init_error != null);
    try expect(t2.app.console.runtime == null);
    try expect(!t2.app.computed.anyScanning(t2.app.io));
    try expect(t2.app.data.axis != null and t2.app.data.axis.? == .computed);
    try expectEqual(v_pending.id, t2.app.data.axis.?.computed);
    // Updating coord while pending does not wipe the restored computed X-axis.
    t2.app.timeline.updateCoord(&t2.app, &t2.app.doc.?);
    try expect(t2.app.data.axis != null and t2.app.data.axis.? == .computed);
    try expect(t2.app.timeline.coord == null);

    // Closing without ever connecting Python still preserves the remembered variable and axis.
    t2.app.closeDocument();
    t2.app.openFile(try f.path("run.xyz"));
    try expectEqual(@as(usize, 1), t2.app.computed.vars.items.len);
    try expect(t2.app.data.axis != null and t2.app.data.axis.? == .computed);

    // Once Python connects, pending computed variables automatically start and finish evaluating.
    try startTestRuntime(&t2.app);
    try expect(t2.app.computed.anyScanning(t2.app.io) or t2.app.computed.findByName("d(1, 2)").?.state == .done);
    try waitComputedDone(&t2.app);

    const v_done = t2.app.computed.findByName("d(1, 2)").?;
    try std.testing.expectApproxEqAbs(@as(f64, 1.0), computed_mod.sampleAt(&t2.app, v_done, 0).value.?, 1e-6);
    try std.testing.expectApproxEqAbs(@as(f64, 4.0), computed_mod.sampleAt(&t2.app, v_done, 3).value.?, 1e-6);
    t2.app.timeline.updateCoord(&t2.app, &t2.app.doc.?);
    try expect(t2.app.timeline.coord != null);
    try std.testing.expectEqualStrings("Å", plot_mod.coordUnit(&t2.app).?);
}

test "D37 Ticket 06: F5 reload preserves active computed variables (expr and callable), layout, and X-axis and re-evaluates on reloaded trajectory" {
    var f: RecallFiles = try .init();
    defer f.deinit();
    {
        var xyz: Io.Writer.Allocating = .init(TestApp.gpa);
        defer xyz.deinit();
        for (0..4) |i| {
            const x = 1.0 + @as(f64, @floatFromInt(i));
            try xyz.writer.print("2\nenergy=0\nH 0 0 0\nH {d} 0 0\n", .{x});
        }
        try f.tmp.dir.writeFile(TestApp.io, .{ .sub_path = "run.xyz", .data = xyz.written() });
        try f.tmp.dir.writeFile(TestApp.io, .{
            .sub_path = "colvar",
            .data = "time cv1\n0 0\n1 10\n2 20\n3 30\n",
        });
    }

    var t: TestApp = try .init(1);
    defer t.deinit();
    t.app.openFile(try f.path("run.xyz"));
    data_mod.attach(&t.app, try f.path("colvar"));
    try readAll(&t.app);
    t.app.data.sources.items[0].confirm(4);

    try runPython(&t,
        \\cv.add_variable("d(1, 2)")
        \\cv.add_variable(lambda f: f.d(1, 2) * 10.0, name="cb10", unit="pm")
        \\cv.add_variable('data("colvar", "cv1") + 5', name="col_plus")
        \\cv.set_axis("cb10")
    );
    const d_before = t.app.computed.findByName("d(1, 2)").?;
    d_before.slot.resize(6.0);
    d_before.points = true;
    d_before.fitted = .{ .lo = 0.5, .hi = 9.0 };
    t.app.computed.findByName("cb10").?.slot.collapsed = true;

    // Update trajectory & colvar on disk: 6 frames with shifted coordinates.
    {
        var xyz: Io.Writer.Allocating = .init(TestApp.gpa);
        defer xyz.deinit();
        for (0..6) |i| {
            const x = 1.5 + @as(f64, @floatFromInt(i));
            try xyz.writer.print("2\nenergy=0\nH 0 0 0\nH {d} 0 0\n", .{x});
        }
        try f.tmp.dir.writeFile(TestApp.io, .{ .sub_path = "run.xyz", .data = xyz.written() });
        try f.tmp.dir.writeFile(TestApp.io, .{
            .sub_path = "colvar",
            .data = "time cv1\n0 0\n1 10\n2 20\n3 30\n4 40\n5 50\n",
        });
    }

    // F5 reload preserves all three variables in order and re-evaluates against the 6 reloaded frames.
    t.app.leave(.reload);
    try readAll(&t.app);
    computed_mod.update(&t.app);
    try waitComputedDone(&t.app);

    try expectEqual(@as(usize, 6), t.app.doc.?.frameCount());
    try expectEqual(@as(usize, 3), t.app.computed.vars.items.len);
    try std.testing.expectEqualStrings("d(1, 2)", t.app.computed.vars.items[0].name);
    try std.testing.expectEqualStrings("cb10", t.app.computed.vars.items[1].name);
    try std.testing.expectEqualStrings("col_plus", t.app.computed.vars.items[2].name);

    const v_d = t.app.computed.vars.items[0];
    try expectEqual(@as(f32, 6.0), v_d.slot.height);
    try expect(v_d.points);
    try expectEqual(@as(?cv.scale.Scale, .{ .lo = 0.5, .hi = 9.0 }), v_d.fitted);
    try std.testing.expectApproxEqAbs(@as(f64, 1.5), computed_mod.sampleAt(&t.app, v_d, 0).value.?, 1e-6);
    try std.testing.expectApproxEqAbs(@as(f64, 6.5), computed_mod.sampleAt(&t.app, v_d, 5).value.?, 1e-6);

    const v_cb = t.app.computed.vars.items[1];
    try expect(v_cb.slot.collapsed);
    try std.testing.expectEqualStrings("pm", v_cb.unit.?);
    try std.testing.expectApproxEqAbs(@as(f64, 15.0), computed_mod.sampleAt(&t.app, v_cb, 0).value.?, 1e-6);
    try std.testing.expectApproxEqAbs(@as(f64, 65.0), computed_mod.sampleAt(&t.app, v_cb, 5).value.?, 1e-6);

    const v_col = t.app.computed.vars.items[2];
    try std.testing.expectApproxEqAbs(@as(f64, 5.0), computed_mod.sampleAt(&t.app, v_col, 0).value.?, 1e-6);
    try std.testing.expectApproxEqAbs(@as(f64, 55.0), computed_mod.sampleAt(&t.app, v_col, 5).value.?, 1e-6);

    // Callable X-axis stayed active across reload and resolves cleanly.
    try expect(t.app.data.axis != null and t.app.data.axis.? == .computed);
    try expectEqual(v_cb.id, t.app.data.axis.?.computed);
    t.app.timeline.updateCoord(&t.app, &t.app.doc.?);
    try expect(t.app.timeline.coord != null);

    // Expression X-axis also survives reload cleanly.
    try runPython(&t, "cv.set_axis('d(1, 2)')");
    t.app.leave(.reload);
    try readAll(&t.app);
    computed_mod.update(&t.app);
    try waitComputedDone(&t.app);
    const v_d2 = t.app.computed.findByName("d(1, 2)").?;
    try expect(t.app.data.axis != null and t.app.data.axis.? == .computed);
    try expectEqual(v_d2.id, t.app.data.axis.?.computed);

    // Failed reload (missing file on disk) leaves existing state intact with zero leaks.
    try f.tmp.dir.deleteFile(TestApp.io, "run.xyz");
    t.app.leave(.reload);
    try expectEqual(@as(usize, 3), t.app.computed.vars.items.len);
    try expect(t.app.computed.findByName("cb10") != null);
}

test "D37 code-review regressions: quit persists recall, zero_indexed plot dedup, callable arg error leaks" {
    var f: RecallFiles = try .init();
    defer f.deinit();
    try f.tmp.dir.writeFile(TestApp.io, .{
        .sub_path = "run.xyz",
        .data = "3\nenergy=-1.0\nH 0 0 0\nH 1.5 0 0\nH 3.5 0 0\n3\nenergy=-2.0\nH 0 0 0\nH 2.0 0 0\nH 5.0 0 0\n",
    });
    const run_path = try f.path("run.xyz");

    // 1. Quitting directly via deinit() (WITHOUT closeDocument() first) must still persist
    //    computed variables and `.computed` X-axis to `remembered`.
    {
        var t1: TestApp = try .init(1);
        defer t1.deinit();
        t1.app.keeper = try f.keeper();
        var buf: [512]u8 = undefined;
        try runPython(&t1, try std.fmt.bufPrint(&buf,
            \\cv.open("{s}", discard=True, offer_data=False)
            \\cv.add_variable("d(1, 3)", name="hh")
            \\cv.set_axis("hh")
            \\# Callable arg validation errors must not leak owned_name/owned_unit!
            \\for bad in (
            \\    lambda: cv.add_variable(lambda f: 1.0, name="leak1", unit=123),
            \\    lambda: cv.add_variable(lambda f: 1.0, name="leak2", unit="A", plot="notbool"),
            \\):
            \\    try:
            \\        bad()
            \\        assert False
            \\    except TypeError:
            \\        pass
        , .{run_path}));
        // Intentionally do NOT call t1.app.closeDocument() before t1.deinit()!
    }

    // Reopen in a fresh TestApp and verify "hh" and its X-axis were saved on quit.
    {
        var t2: TestApp = try .init(1);
        defer t2.deinit();
        t2.app.keeper = try f.keeper();
        t2.app.openFile(run_path);
        try readAll(&t2.app);
        try ensureTestRuntime(&t2.app);
        computed_mod.update(&t2.app);
        try waitComputedDone(&t2.app);
        const v_hh = t2.app.computed.findByName("hh").?;
        try expect(t2.app.data.axis != null and t2.app.data.axis.? == .computed);
        try expectEqual(v_hh.id, t2.app.data.axis.?.computed);

        // 2. One-click Plot (1-based) must NOT reuse a 0-based computed variable with the same expr!
        try runPython(&t2, "cv.zero_indexed().add_variable('d(1, 2)', name='z_d12', plot=False)");
        const z_v = t2.app.computed.findByName("z_d12").?;
        try expect(!z_v.has_lane);
        t2.app.selectAtomsExact(&.{ .fromZero(0), .fromZero(1) });
        computed_mod.plotSelection(&t2.app);
        try waitComputedDone(&t2.app);
        // Should have created a fresh 1-based "d(1, 2)" rather than turning on z_d12!
        try expect(!z_v.has_lane);
        const v1 = t2.app.computed.findByName("d(1, 2)").?;
        try expect(!v1.zero_indexed);
        try expect(v1.has_lane);
        try std.testing.expectApproxEqAbs(@as(f64, 1.5), computed_mod.sampleAt(&t2.app, v1, 0).value.?, 1e-5);
    }
}

test "dispatch: typed error returns independent of app.messages and Stop cancels async Find/Computed" {
    var t: TestApp = try .init(3);
    defer t.deinit();
    try t.show(0);

    // 1. Pre-populate app.messages with an unrelated failure, then verify dispatch.exec
    //    returns typed errors directly (never scraping app.messages.last!).
    t.app.fail("unrelated sentinel message", .{});
    {
        var r_del = dispatch_mod.exec(&t.app, .{ .delete = .{} }, .script);
        defer r_del.deinit(TestApp.gpa);
        try expect(r_del == .err);
        try expect(std.mem.indexOf(u8, r_del.err.message, "Select atoms") != null);
    }
    t.app.fail("unrelated sentinel message", .{});
    {
        var r_open = dispatch_mod.exec(&t.app, .{ .open = .{ .path = "/no/such/chemviewer_missing.xyz", .discard = true } }, .script);
        defer r_open.deinit(TestApp.gpa);
        try expect(r_open == .err);
        try expect(std.mem.indexOf(u8, r_open.err.message, "FileNotFound") != null);
    }
    t.app.fail("unrelated sentinel message", .{});
    {
        var r_save = dispatch_mod.exec(&t.app, .{ .save = .{ .path = "out.xyz", .what = .unsaved } }, .script);
        defer r_save.deinit(TestApp.gpa);
        try expect(r_save == .err);
        try expect(std.mem.indexOf(u8, r_save.err.message, "Nothing to save") != null);
    }
    t.app.fail("unrelated sentinel message", .{});
    {
        var r_reload = dispatch_mod.exec(&t.app, .{ .reload = .{ .discard = true } }, .script);
        defer r_reload.deinit(TestApp.gpa);
        try expect(r_reload == .err);
        try expect(std.mem.indexOf(u8, r_reload.err.message, "no file on disk") != null);
    }
    // Successful command succeeds even when app.messages.last holds a prior failure!
    t.app.fail("unrelated sentinel message", .{});
    {
        var r_ok = dispatch_mod.exec(&t.app, .{ .loop = .{ .on = false } }, .script);
        defer r_ok.deinit(TestApp.gpa);
        try expect(r_ok == .ok);
        try expect(!t.app.loop_playback);
    }

    // 2. Stopping an in-flight cv.add_variable() removes the half-scanned variable and keeps worker usable.
    try startTestRuntime(&t.app);
    try runPython(&t, "import time");
    try t.app.console.runtime.?.submit(
        \\try:
        \\    cv.add_variable("time.sleep(0.05) or d(1, 2)", name="slow_v")
        \\    assert False, "expected KeyboardInterrupt"
        \\except KeyboardInterrupt:
        \\    pass
    , .file, "<stop_computed>");
    try expect(dispatch_mod.stepOneRequest(&t.app));
    try expect(t.app.console.active_await != null);
    dispatch_mod.stop(&t.app);
    dispatch_mod.driveUntilIdle(&t.app);
    try expect(!t.app.console.runtime.?.lastJobFailed());
    try expect(t.app.computed.findByName("slow_v") == null);

    // 3. Stopping an in-flight cv.find() cancels cleanly and keeps worker usable.
    try t.app.console.runtime.?.submit(
        \\try:
        \\    cv.find("time.sleep(0.05) or True")
        \\    assert False, "expected KeyboardInterrupt"
        \\except KeyboardInterrupt:
        \\    pass
    , .file, "<stop_find>");
    try expect(dispatch_mod.stepOneRequest(&t.app));
    try expect(t.app.console.active_await != null);
    dispatch_mod.stop(&t.app);
    dispatch_mod.driveUntilIdle(&t.app);
    try expect(!t.app.console.runtime.?.lastJobFailed());
    // Worker remains completely healthy afterwards.
    try runPython(&t, "assert cv.frame() == 1");

    // 4. Cancelling a Leaving prompt while a background save is running wakes cv.close() without deadlock.
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pbuf: [std.fs.max_path_bytes]u8 = undefined;
    const dir_len = try tmp.dir.realPath(TestApp.io, &pbuf);
    const save_path = try std.fmt.allocPrint(TestApp.gpa, "{s}/bg.xyz", .{pbuf[0..dir_len]});
    defer TestApp.gpa.free(save_path);

    t.app.startSaving(.all, save_path);
    try t.app.console.runtime.?.submit(
        \\try:
        \\    cv.close()
        \\    assert False, "expected cancel error"
        \\except RuntimeError:
        \\    pass
    , .file, "<leave_cancel_while_saving>");
    try expect(dispatch_mod.stepOneRequest(&t.app));
    try expect(t.app.leaving != null);
    t.app.clearLeaving(); // user cancels Leaving prompt while background save may still be active
    dispatch_mod.driveUntilIdle(&t.app);
    t.app.waitSaving();
    try expect(!t.app.console.runtime.?.lastJobFailed());

    // 5. Closing the document during an in-flight cv.save() raises RuntimeError instead of returning None.
    var sbuf: [512]u8 = undefined;
    const close_save_script = try std.fmt.bufPrint(&sbuf,
        \\try:
        \\    cv.save("{s}", what="all")
        \\    assert False, "expected RuntimeError on close mid-save"
        \\except RuntimeError:
        \\    pass
    , .{save_path});
    try t.app.console.runtime.?.submit(close_save_script, .file, "<close_mid_save>");
    try expect(dispatch_mod.stepOneRequest(&t.app));
    try expect(t.app.saving != null);
    t.app.closeDocument();
    dispatch_mod.driveUntilIdle(&t.app);
    try expect(!t.app.console.runtime.?.lastJobFailed());
}

test "dragging the timeline or opening panels shifts the camera live and returns when restored" {
    var t: TestApp = try .init(1);
    defer t.deinit();
    const ws = [2]f32{ 1400, 900 };
    const menu: cv.fit_room.Rect = .{ .x0 = 0, .y0 = 0, .x1 = 1400, .y1 = 20 };

    // Initial layout: timeline at y = 650..900.
    t.app.covered[0] = menu;
    t.app.covered[1] = .{ .x0 = 0, .y0 = 650, .x1 = 1400, .y1 = 900 };
    t.app.covered_len = 2;
    t.app.camera.shift = roomForSize(ws, t.app.covered[0..2]).center;
    t.app.trackPanelRoomForSize(ws);
    const shift0 = t.app.camera.shift;

    // Drag timeline up past halfway (y = 320..900): view shifts upward by (650 - 320) / 2 / 450.
    t.app.covered[1] = .{ .x0 = 0, .y0 = 320, .x1 = 1400, .y1 = 900 };
    t.app.trackPanelRoomForSize(ws);
    try std.testing.expectApproxEqAbs(shift0[0], t.app.camera.shift[0], 1e-5);
    try std.testing.expectApproxEqAbs(shift0[1] + 165.0 / 450.0, t.app.camera.shift[1], 1e-5);

    // Open Inspector on the left (x = 8..308): view shifts right by 308 / 2 / 450.
    t.app.covered[2] = .{ .x0 = 8, .y0 = 30, .x1 = 308, .y1 = 310 };
    t.app.covered_len = 3;
    t.app.trackPanelRoomForSize(ws);
    try std.testing.expectApproxEqAbs(shift0[0] + 154.0 / 450.0, t.app.camera.shift[0], 1e-5);

    // Close Inspector and restore timeline: shift returns cleanly to shift0.
    t.app.covered[1] = .{ .x0 = 0, .y0 = 650, .x1 = 1400, .y1 = 900 };
    t.app.covered_len = 2;
    t.app.trackPanelRoomForSize(ws);
    try std.testing.expectApproxEqAbs(shift0[0], t.app.camera.shift[0], 1e-5);
    try std.testing.expectApproxEqAbs(shift0[1], t.app.camera.shift[1], 1e-5);
}

test "double-click atom glides pivot without changing zoom, pivot cue fades, and pan depth matches hit" {
    var t: TestApp = try .init(1);
    defer t.deinit();
    try t.settle();
    t.app.fitCamera();
    const dist_before = t.app.camera.distance;
    const rot_before = t.app.camera.rotation;

    // Project atom 2 (at z = 2, off-centre from target at z = 1).
    const pos = t.app.drawnPositions().?;
    const at = t.app.screenProjector().toScreen(pos[2]).?;
    // Grab-point pan depth on atom 2 is closer than `camera.distance` (atom 2 is in front of target z=1).
    const atom_depth = t.app.pickPanDepth(at.x, at.y);
    try expect(atom_depth < t.app.camera.distance - 0.5);
    // Empty space falls back to `camera.distance`.
    try std.testing.expectApproxEqAbs(t.app.camera.distance, t.app.pickPanDepth(0, 0), 1e-4);

    // Double-click atom 2: starts smooth pivot glide without altering zoom or rotation.
    t.app.clickAt(at.x, at.y, 2);
    try expect(t.app.pivot_anim != null);
    const t0 = t.app.pivot_anim.?.started;
    try std.testing.expectEqual(dist_before, t.app.camera.distance);
    try std.testing.expectEqual(rot_before, t.app.camera.rotation);
    try std.testing.expectEqual(@as(f32, 1), t.app.pivotAlpha(t0));

    // Halfway through the glide, target is strictly between start and atom 2.
    t.app.stepPivotAnim(t0 + PivotAnim.duration * 0.5);
    try expect(t.app.pivot_anim != null);
    try expect(cv.math.length(t.app.camera.target - pos[2]) > 0.05);

    // At the end of the glide, target arrives cleanly at pos[2].
    const t_done = t0 + PivotAnim.duration;
    t.app.stepPivotAnim(t_done);
    try expect(t.app.pivot_anim == null);
    try expect(cv.math.length(t.app.camera.target - pos[2]) < 1e-5);
    try std.testing.expectEqual(dist_before, t.app.camera.distance);

    // Pivot cue holds briefly, fades smoothly, then reaches zero.
    try std.testing.expectEqual(@as(f32, 1), t.app.pivotAlpha(t_done + pivot_hold_seconds * 0.5));
    const mid_fade = t.app.pivotAlpha(t_done + pivot_hold_seconds + pivot_fade_seconds * 0.5);
    try expect(mid_fade > 0.1 and mid_fade < 0.9);
    try std.testing.expectEqual(@as(f32, 0), t.app.pivotAlpha(t_done + pivot_hold_seconds + pivot_fade_seconds + 0.01));

    // Holding a drag keeps the cue visible regardless of timestamp.
    t.app.pivot_held = true;
    try std.testing.expectEqual(@as(f32, 1), t.app.pivotAlpha(t_done + 100));
}
