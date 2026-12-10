//! chemviewer entry point: window, Vulkan device, ImGui, and the main loop.
//!
//! Usage: chemviewer [FILE] [--frame N] [--diff-ref N]
//!                   [--screenshot OUT.png] [--size WxH] [--ui-scale X] [--no-ui] [--light] [--dark] [--cel] [--flat] [--flat-pop] [--aero] [--glass] [--no-liquid]
//!                   [--play] [--interpolate] [--fps N] [--atom-numbers]
//!                   [--no-bg-pattern] [--backdrop none|cells|space] [--bg-blur K]
//!                   [--orbit DX,DY] [--zoom STEPS] [--pan DX,DY] [--profile FRAMES] [--profile-static] [--lock-rotation]
//!                   [--select I,J[,K[,L]]] [--set VALUE] [--save OUT.xyz|.traj]
//!                   [--cut I,J]... [--add FRAGMENT_FILE]
//!                   [--python PATH] [--script FILE] [--repl]
//!
//! `--screenshot` renders once the requested frame is loaded, writes a PNG and
//! exits. It works headless with SDL_VIDEO_DRIVER=offscreen.
const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const c = @import("c");
const cv = @import("chemviewer");
const Gpu = @import("render/Gpu.zig");
const App = @import("app/App.zig");
const data_mod = @import("app/data.zig");
const plot_mod = @import("app/plot.zig");
const py = @import("python/runtime.zig");

pub const std_options: std.Options = .{
    // On Windows Zig's handler sees exceptions before the code that raised
    // them, and ends the program even for ones that would be handled. The file
    // dialog runs other people's code (shell extensions, network drives) in
    // our process, so release builds leave crashes to Windows.
    .enable_segfault_handler = std.debug.default_enable_segfault_handler and
        !(builtin.os.tag == .windows and builtin.mode != .debug),
};

const Args = struct {
    file: ?[]const u8 = null,
    frame: ?usize = null,
    diff_ref: ?usize = null,
    screenshot: ?[]const u8 = null,
    width: c_int = 1400,
    height: c_int = 900,
    size_given: bool = false,
    /// Write what the user does, and the frames' times, to this file.
    record: ?[]const u8 = null,
    /// Do again what this file recorded, then say how long the frames took.
    replay: ?[]const u8 = null,
    ui_scale: ?f32 = null,
    no_ui: bool = false,
    dark: bool = false,
    /// Data files to attach, and columns of theirs to plot.
    data: [16][]const u8 = undefined,
    data_len: usize = 0,
    lanes: [16][]const u8 = undefined,
    lanes_len: usize = 0,
    /// Variable that is the axis, or "path" or "frame".
    axis: ?[]const u8 = null,
    /// First and last visible frame of the timeline, 0-based.
    window: ?[2]f64 = null,
    /// Frames marked on the timeline, from 1, as Shift+drag does.
    range: ?[2]usize = null,
    light: bool = false,
    cel: bool = false,
    flat: bool = false,
    glass: bool = false,
    no_liquid: bool = false,
    aero: bool = false,
    flat_pop: bool = false,
    /// Start playing (optionally interpolated) once the file is open.
    play: bool = false,
    interpolate: bool = false,
    fps: ?f32 = null,
    no_bg_pattern: bool = false,
    bg_blur: ?f32 = null,
    backdrop: ?[]const u8 = null,
    /// Camera pose for scripted screenshots, applied after loading:
    /// orbit by a mouse drag of (dx, dy) pixels, zoom by wheel steps, pan by pixels.
    orbit: ?[2]f32 = null,
    zoom: ?f32 = null,
    /// Render this many frames while orbiting, print GPU time per pass, exit.
    profile: ?u32 = null,
    /// With --profile: keep the camera still (measures cached redraws).
    profile_static: bool = false,
    /// Lock rotation on the first frame, then go to --frame: the frame is
    /// shown in the first frame's orientation.
    lock_rotation: bool = false,
    pan: ?[2]f32 = null,
    atom_numbers: bool = false,
    /// Startup script: select atoms (1-based), set their distance (Å) or
    /// angle/dihedral (degrees), save the frame as XYZ or ASE .traj.
    select: [4]u32 = undefined,
    select_len: usize = 0,
    set_value: ?f64 = null,
    save: ?[]const u8 = null,
    /// Bonds to cut before editing (1-based pairs).
    cuts: [8][2]u32 = undefined,
    cuts_len: usize = 0,
    /// Append this file's first frame as a fragment (like paste).
    add: ?[]const u8 = null,
    /// Embedded Python executable override, batch script file, and stdin/stdout REPL (D36).
    python: ?[]const u8 = null,
    script: ?[]const u8 = null,
    repl: bool = false,
};

fn parseArgs(argv: []const []const u8) !Args {
    var a: Args = .{};
    var i: usize = 1;
    while (i < argv.len) : (i += 1) {
        const arg = argv[i];
        const eql = std.mem.eql;
        if (eql(u8, arg, "--frame") or eql(u8, arg, "--diff-ref") or eql(u8, arg, "--screenshot") or eql(u8, arg, "--size") or eql(u8, arg, "--ui-scale") or
            eql(u8, arg, "--select") or eql(u8, arg, "--set") or eql(u8, arg, "--save") or
            eql(u8, arg, "--cut") or eql(u8, arg, "--add") or eql(u8, arg, "--fps") or
            eql(u8, arg, "--orbit") or eql(u8, arg, "--zoom") or eql(u8, arg, "--pan") or
            eql(u8, arg, "--backdrop") or eql(u8, arg, "--bg-blur") or eql(u8, arg, "--profile") or
            eql(u8, arg, "--window") or eql(u8, arg, "--range") or eql(u8, arg, "--data") or eql(u8, arg, "--lane") or eql(u8, arg, "--axis") or
            eql(u8, arg, "--record") or eql(u8, arg, "--replay") or
            eql(u8, arg, "--python") or eql(u8, arg, "--script"))
        {
            i += 1;
            if (i >= argv.len) return error.MissingArgumentValue;
            const v = argv[i];
            if (eql(u8, arg, "--fps")) {
                a.fps = try std.fmt.parseFloat(f32, v);
            } else if (eql(u8, arg, "--orbit") or eql(u8, arg, "--pan")) {
                var it = std.mem.splitScalar(u8, v, ',');
                const xy: [2]f32 = .{
                    try std.fmt.parseFloat(f32, it.next() orelse return error.BadPose),
                    try std.fmt.parseFloat(f32, it.next() orelse return error.BadPose),
                };
                if (eql(u8, arg, "--orbit")) a.orbit = xy else a.pan = xy;
            } else if (eql(u8, arg, "--data") or eql(u8, arg, "--lane")) {
                const list = if (eql(u8, arg, "--data")) &a.data else &a.lanes;
                const len = if (eql(u8, arg, "--data")) &a.data_len else &a.lanes_len;
                if (len.* == list.len) return error.TooManyDataArguments;
                list[len.*] = v;
                len.* += 1;
            } else if (eql(u8, arg, "--axis")) {
                a.axis = v;
            } else if (eql(u8, arg, "--window")) {
                var it = std.mem.splitScalar(u8, v, ',');
                var ends: [2]f64 = undefined;
                for (&ends) |*e| e.* = try std.fmt.parseFloat(f64, it.next() orelse return error.BadWindow) - 1;
                for (ends) |e| if (!std.math.isFinite(e)) return error.BadWindow;
                a.window = ends;
            } else if (eql(u8, arg, "--range")) {
                var it = std.mem.splitScalar(u8, v, ',');
                var ends: [2]usize = undefined;
                for (&ends) |*e| e.* = (try std.fmt.parseInt(usize, it.next() orelse return error.BadRange, 10)) -| 1;
                a.range = ends;
            } else if (eql(u8, arg, "--zoom")) {
                a.zoom = try std.fmt.parseFloat(f32, v);
            } else if (eql(u8, arg, "--profile")) {
                a.profile = try std.fmt.parseInt(u32, v, 10);
            } else if (eql(u8, arg, "--bg-blur")) {
                a.bg_blur = try std.fmt.parseFloat(f32, v);
            } else if (eql(u8, arg, "--backdrop")) {
                if (!eql(u8, v, "none") and !eql(u8, v, "cells") and !eql(u8, v, "space")) return error.BadBackdrop;
                a.backdrop = v;
            } else if (eql(u8, arg, "--frame")) {
                a.frame = (try std.fmt.parseInt(usize, v, 10)) -| 1;
            } else if (eql(u8, arg, "--diff-ref")) {
                a.diff_ref = (try std.fmt.parseInt(usize, v, 10)) -| 1;
            } else if (eql(u8, arg, "--record")) {
                a.record = v;
            } else if (eql(u8, arg, "--replay")) {
                a.replay = v;
            } else if (eql(u8, arg, "--python")) {
                a.python = v;
            } else if (eql(u8, arg, "--script")) {
                a.script = v;
            } else if (eql(u8, arg, "--screenshot")) {
                a.screenshot = v;
            } else if (eql(u8, arg, "--select")) {
                var it = std.mem.tokenizeAny(u8, v, ", ");
                while (it.next()) |tok| {
                    if (a.select_len == a.select.len) return error.TooManyAtoms;
                    const n = try std.fmt.parseInt(u32, tok, 10);
                    if (n == 0) return error.AtomIndicesStartAtOne;
                    a.select[a.select_len] = n - 1;
                    a.select_len += 1;
                }
            } else if (eql(u8, arg, "--set")) {
                a.set_value = try std.fmt.parseFloat(f64, v);
            } else if (eql(u8, arg, "--save")) {
                a.save = v;
            } else if (eql(u8, arg, "--add")) {
                a.add = v;
            } else if (eql(u8, arg, "--cut")) {
                if (a.cuts_len == a.cuts.len) return error.TooManyCuts;
                var it = std.mem.tokenizeAny(u8, v, ", ");
                var pair: [2]u32 = undefined;
                for (&pair) |*x| {
                    const n = try std.fmt.parseInt(u32, it.next() orelse return error.CutNeedsTwoAtoms, 10);
                    if (n == 0) return error.AtomIndicesStartAtOne;
                    x.* = n - 1;
                }
                a.cuts[a.cuts_len] = pair;
                a.cuts_len += 1;
            } else if (eql(u8, arg, "--ui-scale")) {
                a.ui_scale = try std.fmt.parseFloat(f32, v);
            } else {
                var it = std.mem.splitScalar(u8, v, 'x');
                a.width = try std.fmt.parseInt(c_int, it.next() orelse return error.BadSize, 10);
                a.height = try std.fmt.parseInt(c_int, it.next() orelse return error.BadSize, 10);
                a.size_given = true;
            }
        } else if (eql(u8, arg, "--atom-numbers")) {
            a.atom_numbers = true;
        } else if (eql(u8, arg, "--light")) {
            a.light = true;
        } else if (eql(u8, arg, "--cel")) {
            a.cel = true;
        } else if (eql(u8, arg, "--dark")) {
            a.dark = true;
        } else if (eql(u8, arg, "--aero")) {
            a.aero = true;
        } else if (eql(u8, arg, "--flat-pop")) {
            a.flat_pop = true;
        } else if (eql(u8, arg, "--play")) {
            a.play = true;
        } else if (eql(u8, arg, "--interpolate")) {
            a.interpolate = true;
        } else if (eql(u8, arg, "--flat")) {
            a.flat = true;
        } else if (eql(u8, arg, "--glass")) {
            a.glass = true;
        } else if (eql(u8, arg, "--no-liquid")) {
            a.no_liquid = true;
        } else if (eql(u8, arg, "--no-bg-pattern")) {
            a.no_bg_pattern = true;
        } else if (eql(u8, arg, "--profile-static")) {
            a.profile_static = true;
        } else if (eql(u8, arg, "--lock-rotation")) {
            a.lock_rotation = true;
        } else if (eql(u8, arg, "--no-ui")) {
            a.no_ui = true;
        } else if (eql(u8, arg, "--repl")) {
            a.repl = true;
        } else if (eql(u8, arg, "-h") or eql(u8, arg, "--help")) {
            return error.Help;
        } else {
            a.file = arg;
        }
    }
    return a;
}

/// The settings kept in `dir`, or the defaults.
fn readSettings(io: Io, dir: []const u8) cv.settings.Settings {
    var path_buf: [4096]u8 = undefined;
    const path = std.fmt.bufPrint(&path_buf, "{s}{s}settings", .{ dir, if (std.mem.endsWith(u8, dir, std.fs.path.sep_str)) "" else std.fs.path.sep_str }) catch return .{};
    var buf: [4096]u8 = undefined;
    const text = Io.Dir.cwd().readFile(io, path, &buf) catch return .{};
    return .parse(text);
}

fn sdlFail(what: []const u8) error{SdlError} {
    std.log.err("{s}: {s}", .{ what, c.SDL_GetError() });
    return error.SdlError;
}

pub fn main(init: std.process.Init) !u8 {
    const io = init.io;
    const gpa = init.gpa;
    // Ignore SIGPIPE so desktop launches with closed/broken stdout/stderr never crash
    // when mirrored Python output or --repl writes to a closed pipe (D36).
    if (builtin.os.tag != .windows) {
        std.posix.sigaction(std.posix.SIG.PIPE, &.{
            .handler = .{ .handler = std.posix.SIG.IGN },
            .mask = std.posix.sigemptyset(),
            .flags = 0,
        }, null);
    }
    // Zig's I/O looks through the environment the first time stderr is locked, as it
    // was when the process started. SDL takes XDG_ACTIVATION_TOKEN out of it on
    // Wayland, which leaves a hole there: an app opened from the desktop would panic
    // at its first log line, and again while saying so. So it looks now, before SDL.
    _ = std.debug.lockStderr(&.{});
    std.debug.unlockStderr();
    if (io.lockStderr(&.{}, null)) |_| io.unlockStderr() else |_| {}
    const argv = try init.minimal.args.toSlice(init.arena.allocator());
    var args = parseArgs(argv) catch |e| {
        const help_text =
            \\Usage: chemviewer [FILE] [OPTIONS]
            \\
            \\Input & playback:
            \\  --frame N                 Jump to 1-based frame N
            \\  --diff-ref N              Compare against 1-based reference frame N
            \\  --play                    Start playback immediately
            \\  --interpolate             Smoothly blend between frames at display refresh rate
            \\  --fps N                   Playback speed in frames/s (negative plays backward)
            \\  --lock-rotation           Remove global tumbling relative to frame 1 (or diff ref)
            \\
            \\Data & timeline:
            \\  --data FILE               Attach a companion data file (repeatable)
            \\  --lane VARIABLE           Plot VARIABLE from attached data (repeatable)
            \\  --axis VAR|path|frame     Set timeline horizontal axis
            \\  --window A,B              Show frame window A..B (1-based)
            \\  --range A,B               Mark frame range A..B (1-based)
            \\
            \\Display, camera & screenshots:
            \\  --screenshot OUT.png      Render once loaded, write PNG, and exit
            \\  --size WxH                Window / screenshot size in pixels (default 1400x900)
            \\  --ui-scale X              UI scale multiplier (0.5..2.0)
            \\  --no-ui                   Hide UI panels (structure only)
            \\  --light | --dark          Theme
            \\  --cel | --flat | --flat-pop | --aero | --glass
            \\                            Shading style (--no-liquid for separate glass balls/sticks)
            \\  --backdrop none|cells|space
            \\                            Background pattern (--no-bg-pattern = none)
            \\  --bg-blur K               Backdrop depth-of-field blur (default 0.6)
            \\  --atom-numbers            Show 1-based atom numbers
            \\  --orbit DX,DY             Orbit camera by mouse drag pixels
            \\  --pan DX,DY               Pan camera by mouse drag pixels
            \\  --zoom STEPS              Zoom camera by wheel steps
            \\
            \\Scripted editing & export (1-based atom indices; Å / degrees):
            \\  --select I,J[,K[,L]]      Select 2-4 atoms
            \\  --set VALUE               Set selected distance (Å), angle, or dihedral (°)
            \\  --cut I,J                 Cut bond between atoms I and J (repeatable)
            \\  --add FILE                Insert FILE as a fragment
            \\  --save OUT.xyz|.traj      Save edited structure and exit
            \\
            \\Python & diagnostics:
            \\  --python PATH             Use a specific Python 3.9+ interpreter
            \\  --script FILE             Run Python script FILE after opening input and exit
            \\  --repl                    Run an interactive or piped Python REPL on stdin/stdout
            \\  --record FILE             Record inputs and frame times to FILE
            \\  --replay FILE             Replay recorded inputs and compare frame times
            \\  --profile N               Render N orbiting frames and print GPU timings
            \\  --profile-static          Keep camera still during --profile
            \\  -h, --help                Show this help and exit
            \\
        ;
        if (e == error.Help) {
            Io.File.stdout().writeStreamingAll(io, help_text) catch {};
            return 0;
        }
        std.debug.print("error: {t}\nRun `chemviewer --help` for usage.\n", .{e});
        return e;
    };

    // The app ID (Wayland) and window class (X11) match packaging/chemviewer.desktop,
    // so the desktop shows its icon on the window.
    _ = c.SDL_SetAppMetadata("chemviewer", null, "chemviewer");
    // Ctrl+C in the terminal and SIGTERM end the app; as quit events they would
    // only bring up the question about unsaved edits.
    _ = c.SDL_SetHint(c.SDL_HINT_NO_SIGNAL_HANDLERS, "1");
    if (!c.SDL_Init(c.SDL_INIT_VIDEO)) return sdlFail("SDL_Init");
    defer c.SDL_Quit();

    // In the window it was made in.
    var replay: ?cv.recording.Recording = if (args.replay) |path| blk: {
        const text = Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(1 << 30)) catch |e| {
            std.log.err("could not read {s}: {t}", .{ path, e });
            return e;
        };
        defer gpa.free(text);
        break :blk cv.recording.parse(gpa, text) catch |e| {
            std.log.err("{s} isn't a recording that can be read: {t}", .{ path, e });
            return e;
        };
    } else null;
    defer if (replay) |*r| r.deinit();
    if (replay) |r| if (!args.size_given and r.header.width > 0 and r.header.height > 0) {
        args.width = r.header.width;
        args.height = r.header.height;
    };
    var player: ?cv.recording.Player = if (replay) |r| .{ .events = r.events } else null;

    // Not for scripted runs, which look the same everywhere.
    const pref_dir: ?[*:0]u8 = if (args.screenshot == null and args.profile == null) c.SDL_GetPrefPath(null, "chemviewer") else null;
    defer if (pref_dir) |p| c.SDL_free(p);
    var win_flags = c.SDL_WINDOW_VULKAN | c.SDL_WINDOW_RESIZABLE | c.SDL_WINDOW_HIGH_PIXEL_DENSITY |
        (if (args.screenshot != null or args.profile != null or (args.script != null and !args.repl)) c.SDL_WINDOW_HIDDEN else 0);
    // As the user left it, unless the command line or a replay says otherwise.
    if (pref_dir) |p| if (!args.size_given and args.replay == null) {
        const s = readSettings(io, std.mem.span(p));
        if (s.windowSize()) |size| {
            args.width = size[0];
            args.height = size[1];
        }
        if (s.maximized) win_flags |= c.SDL_WINDOW_MAXIMIZED;
    };
    const window = c.SDL_CreateWindow("chemviewer", args.width, args.height, win_flags) orelse
        return sdlFail("SDL_CreateWindow");
    defer c.SDL_DestroyWindow(window);
    const gpu = try Gpu.init(gpa, window);
    defer gpu.deinit();

    // ---- Dear ImGui
    c.cvImGuiCreateContext();
    defer c.cvImGuiDestroyContext();
    c.igStyleColorsDark(null);
    const style = c.igGetStyle();
    style.*.WindowRounding = 4;
    style.*.FrameRounding = 3;
    var ui_scale: UiScale = .{ .base = style.* };
    // ImGui colours follow the theme, and aero has its own glassy set.
    const ThemeKey = struct { theme: @import("render/Renderer.zig").Theme, aero: bool };
    var applied_theme: ?ThemeKey = null;
    if (!c.ImGui_ImplSDL3_InitForVulkan(window)) return error.ImGuiInit;
    defer c.ImGui_ImplSDL3_Shutdown();
    // Route all ImGui Ctrl+C copies (Console log, Inspector fields, value boxes)
    // through App.setClipboardText so Wayland clipboard ownership stays valid (D15).
    const ClipboardBridge = struct {
        fn set(text: [*c]const u8) callconv(.c) void {
            if (text == null) return;
            App.setClipboardText(std.mem.span(text)) catch {};
        }
    };
    c.cvImGuiSetClipboardFn(ClipboardBridge.set);
    if (!c.cvImGuiVulkanInit(&.{
        .api_version = @bitCast(Gpu.api_version),
        .get_instance_proc_addr = @constCast(gpu.getInstanceProcAddr()),
        .instance = @ptrCast(gpu.instance.handle),
        .physical_device = @ptrCast(gpu.pdev),
        .device = @ptrCast(gpu.dev.handle),
        .queue = @ptrCast(gpu.queue),
        .queue_family = gpu.queue_family,
        .image_count = gpu.imageCount(),
        .color_format = @intCast(@backingInt(gpu.surface_format.format)),
    })) return error.ImGuiInit;
    defer c.cvImGuiVulkanShutdown();
    // Runs first: nothing may be in flight when ImGui and the app free GPU objects.
    defer gpu.waitIdle();

    // ---- App
    var app = try App.init(io, gpa, window, gpu);
    defer app.deinit();
    app.console.use_sdl_wake = true;
    app.console.mirror_stdio = true;
    app.console.mirror_commands = args.repl;
    app.console.explicit_python = args.python;
    var repl_reader: ReplReader = .{ .io = io, .gpa = gpa };
    defer repl_reader.stopAndJoin(&app);
    app.remembers_window = args.replay == null;
    if (pref_dir) |dir| {
        app.loadSettings(std.mem.span(dir));
        // Nor replays: what a trajectory brings back would make them differ.
        if (args.replay == null) {
            const path = try std.fs.path.join(gpa, &.{ std.mem.span(dir), "remembered" });
            defer gpa.free(path);
            app.keeper = try .init(io, gpa, path);
        }
    }
    if (args.ui_scale) |u| app.ui_scale = u;
    if (args.light) app.style.theme = .light;
    if (args.dark) app.style.theme = .dark;
    // The flags say it all, whatever was remembered.
    if (args.cel) app.style.shading = .cel;
    if (args.flat) {
        app.style.shading = .flat;
        app.style.flat_pop = false;
    }
    if (args.glass) app.style.shading = .glass;
    if (args.no_liquid) app.style.liquid = false;
    if (args.aero) app.style.shading = .aero;
    if (args.flat_pop) app.style.flat_pop = true;
    app.interpolate = args.interpolate;
    if (args.fps) |v| app.fps = v;
    if (args.backdrop) |b| {
        app.style.background_pattern = !std.mem.eql(u8, b, "none");
        app.style.backdrop = if (std.mem.eql(u8, b, "cells")) .cells else .space;
    }
    if (args.no_bg_pattern) app.style.background_pattern = false;
    if (args.bg_blur) |b| app.style.background_blur = b;
    app.timeline.initial = args.window;
    app.show_atom_numbers = args.atom_numbers;
    if (args.file) |f| app.openFile(f);
    if (args.range) |r| {
        app.timeline.range = .{ @min(r[0], r[1]), @max(r[0], r[1]) };
        app.timeline.range_document = app.documents_opened;
    }
    for (args.data[0..args.data_len]) |path| data_mod.attach(&app, path);
    for (args.lanes[0..args.lanes_len]) |name| if (!try app.data.addLane(gpa, name)) {
        std.log.err("no variable {s} in the data", .{name});
        return error.NoSuchVariable;
    };

    // A variable of that name comes first.
    if (args.axis) |name| if (app.data.chooseAxis(name)) {} else if (std.mem.eql(u8, name, "path") and app.doc != null and app.doc.?.reaction_path != null) {
        app.data.axis = .path;
    } else if (std.mem.eql(u8, name, "frame")) {
        app.data.axis = null;
    } else {
        std.log.err("no variable {s} in the data", .{name});
        return error.NoSuchVariable;
    };

    var startup: Startup = .{ .args = args, .start = Io.Timestamp.now(io, .awake) };
    if (args.profile != null and args.lanes_len > 0) startup.timeline = .{ .gpa = gpa, .io = io };
    defer if (startup.timeline) |*t| t.frames.deinit(gpa);
    if (args.file != null) {
        if (args.diff_ref) |r| app.setFrame(r) else if (args.frame) |f| if (!args.lock_rotation) app.setFrame(f);
        if (args.play) app.togglePlay();
    }

    var recorder: Recorder = .{};
    defer recorder.finish(io);
    var replay_from: ?Io.Timestamp = null;
    var replay_done: ?Io.Timestamp = null;
    var reported = false;
    var replayed: Frames = .{};
    defer replayed.deinit(gpa);
    var last_start: ?Io.Timestamp = null;
    var exit_code: u8 = 0;
    while (!app.quit_requested) {
        if (args.repl and startup.phase == .done and !repl_reader.started) {
            if (!App.console_mod.startRuntime(&app)) {
                const msg = app.console.init_error orelse "Python 3.9+ unavailable";
                std.log.err("{s}", .{msg});
                exit_code = 1;
                break;
            }
            try repl_reader.start(app.console.runtime.?);
        }
        if (repl_reader.started and repl_reader.eof.load(.acquire) and !app.consoleBusy()) {
            break;
        }
        var ev: c.SDL_Event = undefined;
        // From when it is ready, as recording does; a screenshot waits for the end.
        if (startup.phase == .done or startup.phase == .settle) {
            if (args.record) |path| if (recorder.file == null) recorder.start(io, path, window) catch |e| {
                std.log.err("could not record to {s}: {t}", .{ path, e });
                return e;
            };
            if (player) |*p| {
                const from = replay_from orelse Io.Timestamp.now(io, .awake);
                replay_from = from;
                const t: u64 = @intCast(@max(@divTrunc(from.durationTo(Io.Timestamp.now(io, .awake)).nanoseconds, 1000), 0));
                for (p.due(t)) |e| pushRecorded(window, e.event);
                if (p.done() and replay_done == null) replay_done = Io.Timestamp.now(io, .awake);
            }
        }
        if (replay_done) |t| if (!reported and t.durationTo(Io.Timestamp.now(io, .awake)).nanoseconds > std.time.ns_per_s) {
            reportReplay(gpa, replay.?, &replayed);
            reported = true;
            if (args.screenshot == null) break;
        };
        const idle = !app.playing and app.saving == null and !app.data.reading() and !app.computed.anyScanning(io) and !app.find.isScanning() and !app.consoleBusy() and app.isSettled() and startup.phase == .done;
        var wait_ms: i32 = if (app.animating()) 16 else 100;
        // Not past the next event of a replay, as the user's wasn't.
        if (player) |*p| if (replay_from) |from| {
            const until = p.untilNext(@intCast(@max(@divTrunc(from.durationTo(Io.Timestamp.now(io, .awake)).nanoseconds, 1000), 0)));
            wait_ms = @intCast(@min(@as(u64, @intCast(wait_ms)), (until orelse 0) / 1000));
        };
        if (idle and c.SDL_WaitEventTimeout(&ev, wait_ms)) {
            recorder.event(io, &ev);
            handleEvent(&app, &ev);
        }
        while (c.SDL_PollEvent(&ev)) {
            recorder.event(io, &ev);
            handleEvent(&app, &ev);
        }

        const t_start = Io.Timestamp.now(io, .awake);
        defer last_start = t_start;
        app.update();
        ui_scale.apply(window, app.ui_scale);
        const want_theme: ThemeKey = .{ .theme = app.style.theme, .aero = app.style.shading == .aero };
        if (applied_theme == null or applied_theme.?.theme != want_theme.theme or applied_theme.?.aero != want_theme.aero) {
            applied_theme = want_theme;
            if (want_theme.aero) aeroImGuiColors(app.style.theme == .dark) else switch (app.style.theme) {
                .light => lightImGuiColors(),
                .dark => darkImGuiColors(),
            }
            // No dimming: at a fractional display scale ImGui draws it
            // anti-aliased, and asserts that it didn't.
            for ([_]usize{ c.ImGuiCol_ModalWindowDimBg, c.ImGuiCol_NavWindowingDimBg }) |col| style.*.Colors[col].w = 0;
        }

        c.cvImGuiVulkanNewFrame();
        c.ImGui_ImplSDL3_NewFrame();
        c.igNewFrame();
        app.drawUi();
        c.igRender();
        const t_ui = Io.Timestamp.now(io, .awake);
        app.refresh();
        const t_scene = Io.Timestamp.now(io, .awake);

        // Nothing to draw into while minimized.
        const frame = try gpu.beginFrame() orelse continue;
        const t_wait = Io.Timestamp.now(io, .awake);
        const w: c_int = @intCast(frame.extent.width);
        const h: c_int = @intCast(frame.extent.height);
        const aspect = @as(f32, @floatFromInt(w)) / @as(f32, @floatFromInt(@max(h, 1)));
        try app.renderer.draw(frame, .{
            .view = app.camera.view(),
            .proj = app.camera.projection(aspect, app.scene_radius),
            .width = w,
            .height = h,
            .fovy = app.camera.fovy,
            .pixel_density = @max(c.SDL_GetWindowPixelDensity(window), 1),
            .style = app.style,
            .bg_view = app.camera.bgView(),
            .bg_anchor = app.camera.bg_anchor,
            .bg_radius = app.camera.bg_radius,
        });
        gpu.beginUiPass(frame);
        if (!args.no_ui) c.cvImGuiVulkanRender(@ptrCast(frame.cmd.handle));
        gpu.endUiPass(frame);

        startup.replaying = replay_from != null and !reported;
        var action = try startup.step(&app, io, w, h);
        // A screenshot of how the replay ends.
        if (action == .screenshot and player != null and !reported) action = .none;
        try gpu.endFrame(frame, action == .screenshot);
        const t_end = Io.Timestamp.now(io, .awake);
        const parts = [_]u32{ micros(t_start, t_ui), micros(t_ui, t_scene), micros(t_scene, t_wait), micros(t_wait, t_end) };
        const interval = if (last_start) |l| micros(l, t_start) else 0;
        app.frame_times.add(interval, parts);
        if (startup.timeline) |*t| t.measured(&app, interval, parts);
        if (replay_from != null and replay_done == null) replayed.add(gpa, interval, parts);
        recorder.frame(io, interval, parts);
        switch (action) {
            .none => {},
            .exit => break,
            .exit_err => {
                exit_code = 1;
                break;
            },
            .screenshot => {
                try savePng(io, gpu, args.screenshot.?, frame.extent);
                break;
            },
        }
    }
    return exit_code;
}

/// Reads Python lines from stdin on a worker thread for `--repl` and feeds the
/// shared `py.Runtime` worker thread via `codeop` accumulation (D36).
const ReplReader = struct {
    io: Io,
    gpa: std.mem.Allocator,
    rt: ?*py.Runtime = null,
    task: ?Io.Future(void) = null,
    started: bool = false,
    stopping: std.atomic.Value(bool) = .init(false),
    eof: std.atomic.Value(bool) = .init(false),

    fn start(r: *ReplReader, rt: *py.Runtime) !void {
        r.rt = rt;
        r.started = true;
        r.task = try r.io.concurrent(run, .{r});
    }

    fn stopAndJoin(r: *ReplReader, app: *App) void {
        r.stopping.store(true, .release);
        if (r.started) {
            App.dispatch_mod.stop(app);
            if (app.console.runtime) |rt| rt.beginShutdown();
        }
        if (r.task) |*t| {
            t.cancel(r.io);
            r.task = null;
        }
    }

    fn submitAndWait(r: *ReplReader, rt: *py.Runtime, text: []const u8, mode: py.JobMode) void {
        while (!r.stopping.load(.acquire)) {
            rt.submit(text, mode, "<stdin>") catch |e| switch (e) {
                error.Busy => {
                    rt.waitIdle();
                    continue;
                },
                error.Stopping, error.OutOfMemory => return,
            };
            rt.waitIdle();
            return;
        }
    }

    fn writePrompt(r: *ReplReader, rt: *py.Runtime) void {
        const prompt = if (rt.replNeedsMore()) "... " else ">>> ";
        Io.File.stdout().writeStreamingAll(r.io, prompt) catch {};
    }

    fn run(r: *ReplReader) void {
        const rt = r.rt orelse return;
        const stdin = Io.File.stdin();
        const is_tty = stdin.isTty(r.io) catch false;
        var line: std.ArrayList(u8) = .empty;
        defer line.deinit(r.gpa);
        var buf: [1024]u8 = undefined;

        if (is_tty) r.writePrompt(rt);

        while (!r.stopping.load(.acquire)) {
            if (builtin.os.tag != .windows) {
                var pfds = [_]std.posix.pollfd{.{
                    .fd = stdin.handle,
                    .events = std.posix.POLL.IN,
                    .revents = 0,
                }};
                const ready = std.posix.poll(&pfds, 50) catch 0;
                if (ready == 0) continue;
            }
            const n = stdin.readStreaming(r.io, &.{&buf}) catch break;
            if (n == 0) break; // EOF

            for (buf[0..n]) |ch| {
                if (ch == '\n') {
                    const raw = line.items;
                    const trimmed = if (raw.len > 0 and raw[raw.len - 1] == '\r') raw[0 .. raw.len - 1] else raw;
                    r.submitAndWait(rt, trimmed, .repl_line);
                    line.clearRetainingCapacity();
                    if (is_tty and !r.stopping.load(.acquire)) r.writePrompt(rt);
                } else {
                    line.append(r.gpa, ch) catch return;
                }
            }
        }

        if (!r.stopping.load(.acquire)) {
            if (line.items.len > 0) {
                const raw = line.items;
                const trimmed = if (raw[raw.len - 1] == '\r') raw[0 .. raw.len - 1] else raw;
                r.submitAndWait(rt, trimmed, .repl_line);
            }
            r.submitAndWait(rt, "", .repl_eof);
            if (is_tty) Io.File.stdout().writeStreamingAll(r.io, "\n") catch {};
            r.eof.store(true, .release);
            App.console_mod.wakeSdl(null);
        }
    }
};

/// Writes what the user does, and how long frames take, from when the app is ready.
const Recorder = struct {
    file: ?Io.File = null,
    buf: [64 * 1024]u8 = undefined,
    writer: Io.File.Writer = undefined,
    from: Io.Timestamp = undefined,
    failed: bool = false,

    fn start(r: *Recorder, io: Io, path: []const u8, window: *c.SDL_Window) !void {
        const file = try Io.Dir.cwd().createFile(io, path, .{});
        r.file = file;
        r.writer = file.writer(io, &r.buf);
        r.from = Io.Timestamp.now(io, .awake);
        var w: c_int = 0;
        var h: c_int = 0;
        _ = c.SDL_GetWindowSize(window, &w, &h);
        r.put(cv.recording.writeHeader(&r.writer.interface, .{ .width = w, .height = h }));
        std.log.info("recording to {s}: what is typed is in it too", .{path});
    }

    fn put(r: *Recorder, result: anyerror!void) void {
        result catch |e| if (!r.failed) {
            r.failed = true;
            std.log.err("recording stopped: {t}", .{e});
        };
    }

    fn now(r: *const Recorder, io: Io) u64 {
        return @intCast(@max(@divTrunc(r.from.durationTo(Io.Timestamp.now(io, .awake)).nanoseconds, 1000), 0));
    }

    fn event(r: *Recorder, io: Io, ev: *const c.SDL_Event) void {
        if (r.file == null or r.failed) return;
        const e: cv.recording.Event = switch (ev.type) {
            c.SDL_EVENT_MOUSE_MOTION => .{ .motion = .{ .x = ev.motion.x, .y = ev.motion.y } },
            c.SDL_EVENT_MOUSE_BUTTON_DOWN, c.SDL_EVENT_MOUSE_BUTTON_UP => .{ .button = .{ .down = ev.button.down, .button = ev.button.button, .clicks = ev.button.clicks, .x = ev.button.x, .y = ev.button.y } },
            c.SDL_EVENT_MOUSE_WHEEL => .{ .wheel = .{ .x = ev.wheel.x, .y = ev.wheel.y, .mouse_x = ev.wheel.mouse_x, .mouse_y = ev.wheel.mouse_y } },
            c.SDL_EVENT_KEY_DOWN, c.SDL_EVENT_KEY_UP => .{ .key = .{ .down = ev.key.down, .key = ev.key.key, .scancode = ev.key.scancode, .mod = ev.key.mod, .repeat = ev.key.repeat } },
            c.SDL_EVENT_TEXT_INPUT => .{ .text = std.mem.span(ev.text.text) },
            c.SDL_EVENT_DROP_FILE => .{ .drop = if (ev.drop.data) |p| std.mem.span(p) else "" },
            c.SDL_EVENT_WINDOW_RESIZED => .{ .resize = .{ .w = ev.window.data1, .h = ev.window.data2 } },
            c.SDL_EVENT_WINDOW_FOCUS_GAINED, c.SDL_EVENT_WINDOW_FOCUS_LOST => .{ .focus = ev.type == c.SDL_EVENT_WINDOW_FOCUS_GAINED },
            else => return,
        };
        r.put(cv.recording.write(&r.writer.interface, .{ .t = r.now(io), .event = e }));
    }

    fn frame(r: *Recorder, io: Io, interval: u32, parts: [4]u32) void {
        if (r.file == null or r.failed) return;
        r.put(cv.recording.write(&r.writer.interface, .{ .t = r.now(io), .event = .{ .frame = .{ .interval = interval, .ui = parts[0], .scene = parts[1], .wait = parts[2], .draw = parts[3] } } }));
    }

    fn finish(r: *Recorder, io: Io) void {
        const file = r.file orelse return;
        r.put(r.writer.interface.flush());
        file.close(io);
    }
};

/// As if the user did it.
fn pushRecorded(window: *c.SDL_Window, e: cv.recording.Event) void {
    var ev: c.SDL_Event = std.mem.zeroes(c.SDL_Event);
    const id = c.SDL_GetWindowID(window);
    switch (e) {
        .motion => |m| {
            ev.type = c.SDL_EVENT_MOUSE_MOTION;
            ev.motion = .{ .type = ev.type, .windowID = id, .x = m.x, .y = m.y };
        },
        .button => |b| {
            ev.type = if (b.down) c.SDL_EVENT_MOUSE_BUTTON_DOWN else c.SDL_EVENT_MOUSE_BUTTON_UP;
            ev.button = .{ .type = ev.type, .windowID = id, .button = b.button, .down = b.down, .clicks = b.clicks, .x = b.x, .y = b.y };
        },
        .wheel => |m| {
            ev.type = c.SDL_EVENT_MOUSE_WHEEL;
            ev.wheel = .{ .type = ev.type, .windowID = id, .x = m.x, .y = m.y, .mouse_x = m.mouse_x, .mouse_y = m.mouse_y, .direction = c.SDL_MOUSEWHEEL_NORMAL };
        },
        .key => |k| {
            // The app asks SDL which are held, as for the user's keys.
            c.SDL_SetModState(k.mod);
            ev.type = if (k.down) c.SDL_EVENT_KEY_DOWN else c.SDL_EVENT_KEY_UP;
            ev.key = .{ .type = ev.type, .windowID = id, .key = k.key, .scancode = k.scancode, .mod = k.mod, .down = k.down, .repeat = k.repeat };
        },
        .text => |s| {
            ev.type = c.SDL_EVENT_TEXT_INPUT;
            ev.text = .{ .type = ev.type, .windowID = id, .text = s.ptr };
        },
        .drop => |s| {
            ev.type = c.SDL_EVENT_DROP_FILE;
            ev.drop = .{ .type = ev.type, .windowID = id, .data = s.ptr };
        },
        .resize => |r| {
            _ = c.SDL_SetWindowSize(window, r.w, r.h);
            return;
        },
        .focus => |f| ev.type = if (f) c.SDL_EVENT_WINDOW_FOCUS_GAINED else c.SDL_EVENT_WINDOW_FOCUS_LOST,
        .frame => return,
    }
    ev.common.timestamp = c.SDL_GetTicksNS();
    _ = c.SDL_PushEvent(&ev);
}

/// The frames of a replay, all of them.
const Frames = struct {
    intervals: std.ArrayList(u32) = .empty,
    parts: std.ArrayList([cv.frame_times.parts_len]u32) = .empty,

    fn add(f: *Frames, gpa: std.mem.Allocator, interval: u32, parts: [cv.frame_times.parts_len]u32) void {
        f.intervals.append(gpa, interval) catch return;
        f.parts.append(gpa, parts) catch {
            _ = f.intervals.pop();
        };
    }

    fn deinit(f: *Frames, gpa: std.mem.Allocator) void {
        f.intervals.deinit(gpa);
        f.parts.deinit(gpa);
    }

    fn summary(f: *const Frames, gpa: std.mem.Allocator) ?cv.frame_times.Summary {
        const buf = gpa.alloc(u32, f.intervals.items.len) catch return null;
        defer gpa.free(buf);
        return cv.frame_times.summarize(f.intervals.items, f.parts.items, buf);
    }
};

/// How long frames took when recorded, and now.
fn reportReplay(gpa: std.mem.Allocator, r: cv.recording.Recording, now: *const Frames) void {
    var then: Frames = .{};
    defer then.deinit(gpa);
    for (r.events) |e| if (e.event == .frame) {
        const f = e.event.frame;
        then.add(gpa, f.interval, .{ f.ui, f.scene, f.wait, f.draw });
    };
    for ([_]struct { []const u8, *const Frames }{ .{ "recorded", &then }, .{ "replayed", now } }) |x| {
        const s = x[1].summary(gpa) orelse continue;
        std.debug.print("{s}: {d} frames, {d:.0} fps, slowest {d:.1} ms; medians ui {d:.2} scene {d:.2} wait {d:.2} draw {d:.2} ms\n", .{ x[0], s.frames, s.fps, s.slowest_interval, s.median[0], s.median[1], s.median[2], s.median[3] });
    }
}

fn micros(a: Io.Timestamp, b: Io.Timestamp) u32 {
    return @intCast(std.math.clamp(@divTrunc(a.durationTo(b).nanoseconds, 1000), 0, std.math.maxInt(u32)));
}

/// Keeps ImGui's style and font scale in sync with the monitor's content
/// scale times the user's preference.
///
/// SDL's display scale = pixel density × content scale. The ImGui SDL3 backend
/// already handles pixel density (framebuffer scale, fonts rasterised at full
/// resolution), so only the content scale is applied here. On Wayland at 150%
/// with high-pixel-density windows, density is 1.5 and content scale is 1.0;
/// on Windows at 150%, density is 1.0 and content scale is 1.5.
const UiScale = struct {
    base: c.ImGuiStyle,
    current: f32 = 0,

    fn contentScale(window: *c.SDL_Window) f32 {
        const display = c.SDL_GetWindowDisplayScale(window);
        const density = c.SDL_GetWindowPixelDensity(window);
        if (display <= 0 or density <= 0) return 1;
        return display / density;
    }

    fn apply(u: *UiScale, window: *c.SDL_Window, user: f32) void {
        const s = std.math.clamp(contentScale(window) * user, 0.5, 4);
        if (@abs(s - u.current) < 1e-3) return;
        u.current = s;
        const style = c.igGetStyle();
        const colors = style.*.Colors; // theme colours are managed separately
        style.* = u.base;
        style.*.Colors = colors;
        c.ImGuiStyle_ScaleAllSizes(style, s);
        style.*.FontScaleDpi = s;
    }
};

fn handleEvent(app: *App, ev: *const c.SDL_Event) void {
    // Scrubbing finely, the mouse stays where it is for the UI.
    if (ev.type != c.SDL_EVENT_MOUSE_MOTION or app.fine_scrub == null) _ = c.ImGui_ImplSDL3_ProcessEvent(ev);
    // Shortcuts yield only while a text field is being edited.
    const typing = c.cvImGuiWantTextInput();
    // Clipboard / select-all keys also belong to any active widget (e.g. a
    // read-only field the user clicked to copy the energy): ImGui handles
    // Ctrl+C there, and handling it here too would overwrite its copy.
    const widget_active = typing or c.igIsAnyItemActive();
    if (ev.type == c.SDL_EVENT_KEY_DOWN and ev.key.key == c.SDLK_F1 and !ev.key.repeat) app.show_help = !app.show_help;
    if (ev.type == c.SDL_EVENT_KEY_DOWN and app.leaving == null) {
        if ((ev.key.mod & c.SDL_KMOD_CTRL) != 0 and ev.key.key == c.SDLK_F and !ev.key.repeat) {
            app.find.open();
            return;
        }
        if (ev.key.key == c.SDLK_F3) {
            App.find_mod.stepShortcut(app, (ev.key.mod & c.SDL_KMOD_SHIFT) == 0);
            return;
        }
    }
    if (ev.type == c.SDL_EVENT_KEY_DOWN and (ev.key.mod & c.SDL_KMOD_CTRL) != 0 and !typing and app.leaving == null) {
        switch (ev.key.key) {
            c.SDLK_C => if (!widget_active) return app.copyXyz(),
            c.SDLK_V => if (!widget_active) {
                return if ((ev.key.mod & c.SDL_KMOD_SHIFT) != 0) app.leave(.paste) else app.pasteXyz(false);
            },
            c.SDLK_A => if (!widget_active) return App.dispatch_mod.expandSelection(app),
            c.SDLK_O => return app.openDialog(),
            c.SDLK_N => if ((ev.key.mod & c.SDL_KMOD_SHIFT) != 0 and !ev.key.repeat) return app.newWindow(),
            c.SDLK_S => return app.saveDialog(),
            c.SDLK_Q => {
                return app.leave(.quit);
            },
            else => |key| if (App.historyKey(key, ev.key.mod)) |h| switch (h) {
                .undo => return App.dispatch_mod.ui(app, .{ .undo = .{} }),
                .redo => return App.dispatch_mod.ui(app, .{ .redo = .{} }),
            },
        }
    }
    app.handleEvent(ev, c.cvImGuiWantCaptureMouse(), typing);
}

/// Startup script: optionally sets a diff reference, waits for the target
/// frame, applies --select / --set / --save, then (with --screenshot) lets the
/// UI settle for a few frames, saves a PNG and asks to exit.
const Startup = struct {
    args: Args,
    start: Io.Timestamp,
    phase: enum { reference, target, py_script, settle, done } = .reference,
    settle_frames: u32 = 0,
    script_submitted: bool = false,

    /// A replay is running, which may take longer than starting.
    replaying: bool = false,
    /// With --profile and lanes.
    timeline: ?TimelineProfile = null,
    const Action = enum { none, exit, exit_err, screenshot };

    /// Whether anything here acts on a particular frame and then reports back.
    fn isScripted(s: *const Startup) bool {
        const a = s.args;
        return a.screenshot != null or a.profile != null or a.save != null or a.set_value != null or
            a.add != null or a.select_len > 0 or a.cuts_len > 0 or a.diff_ref != null or a.script != null;
    }

    /// The frame asked for is on screen, not a stand-in for one that can't be read.
    fn isShown(app: *const App) bool {
        const d = app.doc orelse return true;
        return d.display.real.frame != null and d.display.real.index == d.current;
    }

    /// Called once per frame before it is submitted.
    fn step(s: *Startup, app: *App, io: Io, w: c_int, h: c_int) !Action {
        if (s.phase == .done) return .none;
        if (!s.replaying and s.phase != .py_script and s.start.untilNow(io, .awake).toSeconds() > 30) {
            std.log.err("startup: timed out waiting for frame", .{});
            return error.Timeout;
        }
        if (app.doc == null and (s.phase == .reference or s.phase == .target)) {
            if (s.args.file != null) return error.OpenFailed;
            s.phase = .py_script;
        }
        switch (s.phase) {
            .reference => {
                if (s.args.diff_ref == null and !s.args.lock_rotation) {
                    s.phase = .target;
                } else if (app.isSettled()) {
                    if (!isShown(app) and s.isScripted()) return error.FrameNotReadable;
                    // First, so that ending the diff leaves it on.
                    if (s.args.lock_rotation) app.setLockRotation(true);
                    if (s.args.diff_ref != null) app.setReference();
                    app.setFrame(s.args.frame orelse 0);
                    s.phase = .target;
                }
            },
            .target => if (app.isSettled()) {
                if (!isShown(app)) {
                    if (app.playing) return .none; // about to skip it
                    if (s.isScripted()) return error.FrameNotReadable;
                    s.phase = .done; // the user has been told
                    return .none;
                }
                try s.script(app);
                s.phase = .py_script;
            },
            .py_script => {
                const path = s.args.script orelse {
                    s.phase = .settle;
                    return .none;
                };
                if (!s.script_submitted) {
                    const src = Io.Dir.cwd().readFileAlloc(io, path, app.gpa, .limited(64 << 20)) catch |e| {
                        std.log.err("could not read script {s}: {t}", .{ path, e });
                        return .exit_err;
                    };
                    defer app.gpa.free(src);
                    if (!App.console_mod.startRuntime(app)) {
                        std.log.err("{s}", .{app.console.init_error orelse "Python 3.9+ unavailable"});
                        return .exit_err;
                    }
                    app.console.runtime.?.submit(src, .file, path) catch |e| {
                        std.log.err("could not start script {s}: {t}", .{ path, e });
                        return .exit_err;
                    };
                    s.script_submitted = true;
                    return .none;
                }
                if (app.consoleBusy()) return .none;
                App.dispatch_mod.pump(app);
                if (app.console.runtime.?.lastJobFailed()) return .exit_err;
                if (s.args.screenshot != null or s.args.repl) {
                    s.start = Io.Timestamp.now(io, .awake);
                    s.phase = .settle;
                    return .none;
                }
                return .exit;
            },
            .settle => {
                if (s.args.profile) |n| return if (s.profile(app, n, w, h)) .exit else .none;
                if (s.args.screenshot == null) {
                    s.phase = .done;
                    return .none;
                }
                if (app.data.reading() or app.computed.anyScanning(io) or app.find.isScanning()) return .none;
                // A few frames for ImGui windows to size themselves and the scene to rebuild.
                s.settle_frames += 1;
                if (s.settle_frames >= 4) return .screenshot;
            },
            .done => {},
        }
        return .none;
    }

    /// Orbits the camera a little every frame (so nothing can be cached) and
    /// reports the mean GPU time of the background pass and the rest. With lanes,
    /// the timeline instead: see `TimelineProfile`.
    fn profile(s: *Startup, app: *App, n: u32, w: c_int, h: c_int) bool {
        if (s.timeline) |*t| return t.step(app, n);
        const Renderer = @import("render/Renderer.zig");
        s.settle_frames += 1;
        if (s.settle_frames == 4) Renderer.Profile.begin(&app.renderer);
        if (s.settle_frames <= 4) return false;
        if (!s.args.profile_static) app.camera.orbit(4, 1);
        const prof = app.renderer.profile orelse return true; // no timestamps: logged
        if (prof.frames < n) return false;
        // The pool is freed with the renderer: this frame still writes to it.
        const ms = struct {
            fn f(ns: u64, frames: u32) f64 {
                return @as(f64, @floatFromInt(ns)) / 1e6 / @as(f64, @floatFromInt(frames));
            }
        }.f;
        const motif = if (app.style.background_pattern) @tagName(app.style.backdrop) else "none";
        std.debug.print("{d}x{d} {s}/{s}: background {d:.3} ms, scene {d:.3} ms ({d} frames)\n", .{
            w, h, @tagName(app.style.shading), motif, ms(prof.background_ns, prof.frames), ms(prof.scene_ns, prof.frames), prof.frames,
        });
        return true;
    }

    fn script(s: *Startup, app: *App) !void {
        if (s.args.orbit) |o| app.camera.orbit(o[0], o[1]);
        if (s.args.zoom) |z| app.camera.zoom(z);
        if (s.args.pan) |d| app.camera.pan(d[0], d[1], @floatFromInt(s.args.height));
        if (s.args.add) |path| try app.addFragmentFile(path);
        for (s.args.cuts[0..s.args.cuts_len]) |pair| app.toggleCutPair(pair[0], pair[1]);
        app.clearSelection();
        const sel = s.args.select[0..s.args.select_len];
        const n = app.doc.?.display.real.frame.?.len();
        for (sel) |i| {
            if (i >= n) return error.SelectedAtomOutOfRange;
            app.toggleSelect(i);
        }
        if (s.args.set_value) |v| switch (sel.len) {
            2 => app.applyEdit(.{ .distance = v }),
            3 => app.applyEdit(.{ .angle = std.math.degreesToRadians(v) }),
            4 => app.applyEdit(.{ .dihedral = std.math.degreesToRadians(v) }),
            else => return error.SetNeedsTwoToFourSelectedAtoms,
        };
        // Bring the scene in line with the edit.
        app.update();
        if (s.args.save) |path| app.saveFrame(path);
    }
};

/// How long whole frames take while files are read, and then while the timeline pans,
/// zooms and plays, each for as many frames as --profile says; then how much memory
/// the process took at most.
const TimelineProfile = struct {
    gpa: std.mem.Allocator,
    io: Io,
    phase: Phase = .reading,
    frames: Frames = .{},
    /// Of the phase.
    count: u32 = 0,
    zooming_in: bool = true,
    /// While reading: the slowest frame, and which it was.
    slowest: u32 = 0,
    slowest_at: usize = 0,
    seen: usize = 0,

    const Phase = enum { reading, pan, zoom, play, done };
    /// The first frames build pipelines and fonts, whatever is read.
    const warm_up = 5;

    /// Every frame, from the first.
    fn measured(t: *TimelineProfile, app: *App, interval: u32, parts: [cv.frame_times.parts_len]u32) void {
        t.seen += 1;
        if (t.phase == .reading) {
            if (t.seen <= warm_up or !reading(app)) return;
            if (interval > t.slowest) {
                t.slowest = interval;
                t.slowest_at = t.seen;
            }
        }
        if (t.phase != .done) t.frames.add(t.gpa, interval, parts);
    }

    fn reading(app: *App) bool {
        const d = app.doc orelse return false;
        return app.data.reading() or d.stream.energiesScanned() < d.frameCount();
    }

    /// Called in the settle phase. True when it is over.
    fn step(t: *TimelineProfile, app: *App, frames: u32) bool {
        const d = &app.doc.?;
        const n = d.frameCount();
        const tl = &app.timeline;
        switch (t.phase) {
            .reading => if (!reading(app)) {
                t.report(app);
                t.next(app);
            },
            .pan => {
                tl.window = tl.window.panned(tl.window.span() * 0.01, n);
                if (t.count == 0) tl.window = tl.window.zoomed(tl.window.middle(), 20, n);
            },
            .zoom => {
                const w = tl.window.zoomed(tl.window.middle(), if (t.zooming_in) 1.05 else 1.0 / 1.05, n);
                // At either end, back.
                if (w.span() == tl.window.span()) t.zooming_in = !t.zooming_in;
                tl.window = w;
            },
            .play => if (t.count == 0) {
                plot_mod.showAll(app, n);
                app.fps = 60;
                if (!app.playing) app.togglePlay();
            },
            .done => return true,
        }
        if (t.phase == .reading) return false;
        t.count += 1;
        if (t.count < frames) return false;
        t.report(app);
        t.next(app);
        if (t.phase != .done) return false;
        t.memory();
        // How each file was lined up, by itself.
        for (app.data.sources.items) |a| {
            a.lock();
            defer a.unlock();
            const al = a.aligned(n);
            var words: [128]u8 = undefined;
            std.debug.print("{s}: {d} samples, {s}, {d} frames per sample, offset {d}: {s}\n", .{
                std.fs.path.basename(a.path), a.table.rows, al.rule.label(), al.frames_per_row, al.offset, al.evidence(&words),
            });
        }
        return true;
    }

    fn next(t: *TimelineProfile, app: *App) void {
        t.phase = @fromBackingInt(@intCast(@backingInt(t.phase) + 1));
        t.count = 0;
        t.frames.deinit(t.gpa);
        t.frames = .{};
        if (t.phase == .done and app.playing) app.togglePlay();
    }

    fn report(t: *TimelineProfile, app: *const App) void {
        const s = t.frames.summary(t.gpa) orelse return;
        std.debug.print("{t}: {d} frames, {d:.1} fps, slowest {d:.1} ms; median ms: ui {d:.2}, scene {d:.2}, wait {d:.2}, draw {d:.2}\n", .{
            t.phase, s.frames, s.fps, s.slowest_interval, s.median[0], s.median[1], s.median[2], s.median[3],
        });
        if (t.phase == .reading) std.debug.print("reading: slowest frame {d:.1} ms (frame {d}), {d} lanes, {d} frames\n", .{
            @as(f64, @floatFromInt(t.slowest)) / 1000, t.slowest_at, app.data.lanes.items.len, app.doc.?.frameCount(),
        });
    }

    /// The most the process had in memory, and has now.
    fn memory(t: *const TimelineProfile) void {
        var buf: [4096]u8 = undefined;
        const f = std.Io.Dir.cwd().readFile(t.io, "/proc/self/status", &buf) catch return;
        var lines = std.mem.splitScalar(u8, f, '\n');
        while (lines.next()) |line| {
            if (std.mem.startsWith(u8, line, "VmHWM") or std.mem.startsWith(u8, line, "VmRSS")) std.debug.print("{s}\n", .{line});
        }
    }
};

fn savePng(io: Io, gpu: *const Gpu, path: []const u8, extent: @import("vulkan").Extent2D) !void {
    const gpa = std.heap.c_allocator;
    const pixels = try gpu.capturedPixels(gpa, extent);
    defer gpa.free(pixels);
    const w: c_int = @intCast(extent.width);
    const h: c_int = @intCast(extent.height);
    const surface = c.SDL_CreateSurfaceFrom(w, h, c.SDL_PIXELFORMAT_RGBA32, pixels.ptr, w * 4) orelse
        return sdlFail("SDL_CreateSurfaceFrom");
    defer c.SDL_DestroySurface(surface);

    // Encode in memory with SDL, write the file through std.Io.
    const mem = c.SDL_IOFromDynamicMem() orelse return sdlFail("SDL_IOFromDynamicMem");
    defer _ = c.SDL_CloseIO(mem);
    if (!c.SDL_SavePNG_IO(surface, mem, false)) return sdlFail("SDL_SavePNG_IO");
    const size: usize = @intCast(c.SDL_TellIO(mem));
    const ptr: [*]const u8 = @ptrCast(c.SDL_GetPointerProperty(c.SDL_GetIOProperties(mem), c.SDL_PROP_IOSTREAM_DYNAMIC_MEMORY_POINTER, null) orelse
        return sdlFail("dynamic memory pointer"));
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = ptr[0..size] });
    std.log.info("wrote {s} ({d}x{d})", .{ path, w, h });
}

test {
    _ = App;
    _ = @import("render/Camera.zig");
    _ = @import("render/glass_layers.zig");
    _ = @import("render/Renderer.zig");
    _ = @import("app/measure.zig");
    _ = @import("app/lasso.zig");
    _ = @import("app/drag.zig");
    _ = @import("app/messages.zig");
    _ = @import("app/plot.zig");
    _ = @import("app/find.zig");
    _ = @import("app/computed.zig");
    _ = @import("app/occlusion.zig");
    _ = @import("python/abi.zig");
    _ = @import("python/runtime.zig");
    _ = @import("python/scan.zig");
}

/// WCAG contrast of `text` on `under`, each over what is below it.
fn contrast(text: [4]f32, under: []const [4]f32) f32 {
    const luminance = struct {
        fn f(rgb: [3]f32) f32 {
            var sum: f32 = 0;
            for (rgb, [_]f32{ 0.2126, 0.7152, 0.0722 }) |v, w| {
                sum += w * if (v <= 0.04045) v / 12.92 else std.math.pow(f32, (v + 0.055) / 1.055, 2.4);
            }
            return sum;
        }
    }.f;
    var bg: [3]f32 = .{ 0, 0, 0 };
    for (under) |layer| for (&bg, layer[0..3]) |*b, v| {
        b.* = b.* * (1 - layer[3]) + v * layer[3];
    };
    var fg = bg;
    for (&fg, text[0..3]) |*f, v| f.* = f.* * (1 - text[3]) + v * text[3];
    const a = luminance(fg);
    const b = luminance(bg);
    return (@max(a, b) + 0.05) / (@min(a, b) + 0.05);
}

test "text and hints can be read on everything they are drawn on, in every colour set" {
    c.cvImGuiCreateContext();
    defer c.cvImGuiDestroyContext();
    const Theme = @import("render/Renderer.zig").Theme;
    var failed = false;
    for ([_]Theme{ .light, .dark }) |theme| for ([_]bool{ false, true }) |aero| {
        if (aero) aeroImGuiColors(theme == .dark) else if (theme == .dark) darkImGuiColors() else lightImGuiColors();
        const cols = &c.igGetStyle().*.Colors;
        const get = struct {
            fn f(cs: anytype, i: c_int) [4]f32 {
                const v = cs[@intCast(i)];
                return .{ v.x, v.y, v.z, v.w };
            }
        }.f;
        const scene = theme.background();
        const ac = theme.accent();
        const badge = theme.onAccent();
        try std.testing.expect(contrast(.{ badge[0], badge[1], badge[2], 1 }, &.{.{ ac[0], ac[1], ac[2], 1 }}) >= 4.5);
        const panels = [_]c_int{ c.ImGuiCol_WindowBg, c.ImGuiCol_PopupBg, c.ImGuiCol_MenuBarBg };
        const widgets = [_]c_int{
            c.ImGuiCol_FrameBg,       c.ImGuiCol_FrameBgHovered, c.ImGuiCol_FrameBgActive,
            c.ImGuiCol_Button,        c.ImGuiCol_ButtonHovered,  c.ImGuiCol_ButtonActive,
            c.ImGuiCol_Header,        c.ImGuiCol_HeaderHovered,  c.ImGuiCol_HeaderActive,
            c.ImGuiCol_TitleBgActive, c.ImGuiCol_SliderGrab,     c.ImGuiCol_SliderGrabActive,
        };
        for (panels) |panel| {
            // Panels let some of the scene's background through.
            const base = [_][4]f32{ .{ scene[0], scene[1], scene[2], 1 }, get(cols, panel) };
            for ([_]c_int{ c.ImGuiCol_Text, c.ImGuiCol_TextDisabled }) |text| {
                const k = contrast(get(cols, text), &base);
                if (k < 4.5) {
                    failed = true;
                    std.debug.print("{t} aero={}: {s} on panel {d}: {d:.2}\n", .{ theme, aero, std.mem.span(c.igGetStyleColorName(text)), panel, k });
                }
            }
            for (widgets) |w| for ([_]c_int{ c.ImGuiCol_Text, c.ImGuiCol_TextDisabled }) |text| {
                // Hints are drawn on frames (the plot), not on buttons.
                if (text == c.ImGuiCol_TextDisabled and w != c.ImGuiCol_FrameBg) continue;
                const k = contrast(get(cols, text), &(base ++ [_][4]f32{get(cols, w)}));
                if (k < 4.5) {
                    failed = true;
                    std.debug.print("{t} aero={}: {s} on {s}: {d:.2}\n", .{ theme, aero, std.mem.span(c.igGetStyleColorName(text)), std.mem.span(c.igGetStyleColorName(w)), k });
                }
            };
        }
    };
    try std.testing.expect(!failed);
}

fn setColor(cs: anytype, i: c_int, hex: u24, a: f32) void {
    cs[@intCast(i)] = .{
        .x = @as(f32, @floatFromInt((hex >> 16) & 0xFF)) / 255.0,
        .y = @as(f32, @floatFromInt((hex >> 8) & 0xFF)) / 255.0,
        .z = @as(f32, @floatFromInt(hex & 0xFF)) / 255.0,
        .w = a,
    };
}

// Slider values are drawn over the knob, so in every theme the knob colours
// keep a 4.5:1 contrast with the text (and at least 2:1 with the track).

/// ImGui's dark colours with darker slider knobs.
fn darkImGuiColors() void {
    c.igStyleColorsDark(null);
    const col = &c.igGetStyle().*.Colors;
    setColor(col, c.ImGuiCol_TextDisabled, 0x9C9C9C, 1);
    setColor(col, c.ImGuiCol_ButtonHovered, 0x2F66AE, 1);
    setColor(col, c.ImGuiCol_ButtonActive, 0x255796, 1);
    setColor(col, c.ImGuiCol_HeaderHovered, 0x2F66AE, 1);
    setColor(col, c.ImGuiCol_HeaderActive, 0x255796, 1);
    setColor(col, c.ImGuiCol_FrameBgHovered, 0x2A4568, 1);
    setColor(col, c.ImGuiCol_FrameBgActive, 0x2A4568, 1);
    setColor(col, c.ImGuiCol_SliderGrab, 0x3976C4, 1);
    setColor(col, c.ImGuiCol_SliderGrabActive, 0x7A63D0, 1);
}

/// Light ImGui colours on the blue-grey of the light theme, with violet and
/// pink accents. Dark text sits on every fill, so fills stay light tints.
fn lightImGuiColors() void {
    c.igStyleColorsLight(null);
    const col = &c.igGetStyle().*.Colors;
    setColor(col, c.ImGuiCol_WindowBg, 0xF4F7FA, 0.96);
    setColor(col, c.ImGuiCol_PopupBg, 0xF4F7FA, 0.98);
    setColor(col, c.ImGuiCol_MenuBarBg, 0xE6ECF3, 1);
    setColor(col, c.ImGuiCol_TitleBg, 0xE6ECF3, 1);
    setColor(col, c.ImGuiCol_TitleBgActive, 0xD9D3FF, 1);
    setColor(col, c.ImGuiCol_Border, 0xC8D4E3, 0.8);
    setColor(col, c.ImGuiCol_FrameBg, 0xE3E9F1, 1);
    setColor(col, c.ImGuiCol_FrameBgHovered, 0xD6DFEA, 1);
    setColor(col, c.ImGuiCol_FrameBgActive, 0xD6DFEA, 1);
    setColor(col, c.ImGuiCol_Button, 0xD9D3FF, 1);
    setColor(col, c.ImGuiCol_ButtonHovered, 0xFFCFE2, 1);
    setColor(col, c.ImGuiCol_ButtonActive, 0xFFB0CF, 1);
    setColor(col, c.ImGuiCol_Header, 0xD9D3FF, 1);
    setColor(col, c.ImGuiCol_HeaderHovered, 0xFFCFE2, 1);
    setColor(col, c.ImGuiCol_HeaderActive, 0xFFB0CF, 1);
    setColor(col, c.ImGuiCol_CheckMark, 0x5540F0, 1);
    setColor(col, c.ImGuiCol_SliderGrab, 0x9C8CFA, 1);
    setColor(col, c.ImGuiCol_SliderGrabActive, 0xF9609D, 1);
    setColor(col, c.ImGuiCol_PlotLines, 0x5540F0, 1);
    setColor(col, c.ImGuiCol_PlotHistogram, 0xFF2E7E, 1);
    setColor(col, c.ImGuiCol_Text, 0x2A1F66, 1);
    setColor(col, c.ImGuiCol_TextDisabled, 0x665AA0, 1);
}

/// Aero ImGui colours: frosted sky-glass panels with aqua buttons (light),
/// or deep teal glass with aurora-green accents (dark).
fn aeroImGuiColors(dark: bool) void {
    if (dark) c.igStyleColorsDark(null) else c.igStyleColorsLight(null);
    const col = &c.igGetStyle().*.Colors;
    if (!dark) {
        setColor(col, c.ImGuiCol_WindowBg, 0xEAF6FF, 0.78);
        setColor(col, c.ImGuiCol_PopupBg, 0xF2FAFF, 0.95);
        setColor(col, c.ImGuiCol_MenuBarBg, 0xD4EDFF, 0.9);
        setColor(col, c.ImGuiCol_TitleBg, 0xBFE3FA, 0.9);
        setColor(col, c.ImGuiCol_TitleBgActive, 0x7CC4F0, 0.95);
        setColor(col, c.ImGuiCol_Border, 0xFFFFFF, 0.7);
        setColor(col, c.ImGuiCol_FrameBg, 0xFFFFFF, 0.75);
        setColor(col, c.ImGuiCol_FrameBgHovered, 0xDDF2FF, 0.9);
        setColor(col, c.ImGuiCol_FrameBgActive, 0xDDF2FF, 1);
        setColor(col, c.ImGuiCol_Button, 0xA9DCFA, 0.9);
        setColor(col, c.ImGuiCol_ButtonHovered, 0x7FCBF7, 1);
        setColor(col, c.ImGuiCol_ButtonActive, 0x3FA9EE, 1);
        setColor(col, c.ImGuiCol_Header, 0xA9DCFA, 0.8);
        setColor(col, c.ImGuiCol_HeaderHovered, 0x7FCBF7, 0.9);
        setColor(col, c.ImGuiCol_HeaderActive, 0x3FA9EE, 1);
        setColor(col, c.ImGuiCol_CheckMark, 0x1A7FD4, 1);
        setColor(col, c.ImGuiCol_SliderGrab, 0x48A8EE, 1);
        setColor(col, c.ImGuiCol_SliderGrabActive, 0x58B84A, 1);
        setColor(col, c.ImGuiCol_PlotLines, 0x1A7FD4, 1);
        setColor(col, c.ImGuiCol_PlotHistogram, 0x58B84A, 1);
        setColor(col, c.ImGuiCol_Text, 0x0B3A5B, 1);
        setColor(col, c.ImGuiCol_TextDisabled, 0x426886, 1);
    } else {
        setColor(col, c.ImGuiCol_WindowBg, 0x06222C, 0.80);
        setColor(col, c.ImGuiCol_PopupBg, 0x06222C, 0.95);
        setColor(col, c.ImGuiCol_MenuBarBg, 0x041820, 0.9);
        setColor(col, c.ImGuiCol_TitleBg, 0x08303C, 0.9);
        setColor(col, c.ImGuiCol_TitleBgActive, 0x0F5A66, 0.95);
        setColor(col, c.ImGuiCol_Border, 0x3FD9C0, 0.35);
        setColor(col, c.ImGuiCol_FrameBg, 0x0C3A46, 0.8);
        setColor(col, c.ImGuiCol_FrameBgHovered, 0x0F4552, 0.9);
        setColor(col, c.ImGuiCol_FrameBgActive, 0x0F4552, 1);
        setColor(col, c.ImGuiCol_Button, 0x135A6A, 0.9);
        setColor(col, c.ImGuiCol_ButtonHovered, 0x18757C, 1);
        setColor(col, c.ImGuiCol_ButtonActive, 0x1B7A68, 1);
        setColor(col, c.ImGuiCol_Header, 0x135A6A, 0.8);
        setColor(col, c.ImGuiCol_HeaderHovered, 0x1C7F86, 0.9);
        setColor(col, c.ImGuiCol_HeaderActive, 0x1B7A68, 1);
        setColor(col, c.ImGuiCol_CheckMark, 0x5CF2B0, 1);
        setColor(col, c.ImGuiCol_SliderGrab, 0x147D77, 1);
        setColor(col, c.ImGuiCol_SliderGrabActive, 0x208050, 1);
        setColor(col, c.ImGuiCol_PlotLines, 0x46D6C8, 1);
        setColor(col, c.ImGuiCol_PlotHistogram, 0x7CFF9E, 1);
        setColor(col, c.ImGuiCol_Text, 0xE2FBFF, 1);
        setColor(col, c.ImGuiCol_TextDisabled, 0x7FA9B3, 1);
    }
}
