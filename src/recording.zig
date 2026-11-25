//! A recording of what the user did, and how long the frames took meanwhile, so that
//! a problem can be seen again: one event per line, as text that can be read.
const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Event = union(enum) {
    motion: struct { x: f32, y: f32 },
    button: struct { down: bool, button: u8, clicks: u8, x: f32, y: f32 },
    wheel: struct { x: f32, y: f32, mouse_x: f32, mouse_y: f32 },
    key: struct { down: bool, key: u32, scancode: u32, mod: u16, repeat: bool },
    /// Typed text, and dropped files. Owned by whatever holds the event.
    text: []const u8,
    drop: []const u8,
    resize: struct { w: i32, h: i32 },
    focus: bool,
    /// Microseconds: since the frame before, and in its parts.
    frame: struct { interval: u32, ui: u32, scene: u32, wait: u32, draw: u32 },
};

pub const Timed = struct {
    /// Microseconds since recording began.
    t: u64,
    event: Event,
};

pub const magic = "chemviewer recording 1";

/// The window it was made in.
pub const Header = struct { width: i32, height: i32 };

pub fn writeHeader(w: *std.Io.Writer, h: Header) !void {
    try w.print("{s}\nwindow {d} {d}\n", .{ magic, h.width, h.height });
}

pub fn write(w: *std.Io.Writer, e: Timed) !void {
    try w.print("{d} ", .{e.t});
    switch (e.event) {
        .motion => |m| try w.print("motion {d} {d}", .{ m.x, m.y }),
        .button => |b| try w.print("button {d} {d} {d} {d} {d}", .{ @intFromBool(b.down), b.button, b.clicks, b.x, b.y }),
        .wheel => |m| try w.print("wheel {d} {d} {d} {d}", .{ m.x, m.y, m.mouse_x, m.mouse_y }),
        .key => |k| try w.print("key {d} {d} {d} {d} {d}", .{ @intFromBool(k.down), k.key, k.scancode, k.mod, @intFromBool(k.repeat) }),
        inline .text, .drop => |s, tag| try w.print("{t} {x}", .{ tag, s }),
        .resize => |r| try w.print("resize {d} {d}", .{ r.w, r.h }),
        .focus => |f| try w.print("focus {d}", .{@intFromBool(f)}),
        .frame => |f| try w.print("frame {d} {d} {d} {d} {d}", .{ f.interval, f.ui, f.scene, f.wait, f.draw }),
    }
    try w.writeByte('\n');
}

pub const Recording = struct {
    header: Header,
    events: []Timed,
    /// The text of the events' strings.
    arena: std.heap.ArenaAllocator,

    pub fn deinit(r: *Recording) void {
        r.arena.deinit();
        r.* = undefined;
    }
};

pub const ParseError = error{ NotARecording, BadLine, OutOfMemory };

pub fn parse(gpa: Allocator, text: []const u8) ParseError!Recording {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    errdefer arena.deinit();
    const a = arena.allocator();
    var lines = std.mem.splitScalar(u8, text, '\n');
    if (!std.mem.eql(u8, std.mem.trimEnd(u8, lines.next() orelse "", "\r"), magic)) return error.NotARecording;
    var header: Header = .{ .width = 0, .height = 0 };
    var events: std.ArrayList(Timed) = .empty;
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \r");
        if (line.len == 0) continue;
        var it = std.mem.tokenizeScalar(u8, line, ' ');
        const first = it.next().?;
        if (std.mem.eql(u8, first, "window")) {
            header = .{ .width = try int(i32, &it), .height = try int(i32, &it) };
            continue;
        }
        const t = std.fmt.parseInt(u64, first, 10) catch return error.BadLine;
        const kind = it.next() orelse return error.BadLine;
        const tag = std.meta.stringToEnum(std.meta.Tag(Event), kind) orelse return error.BadLine;
        const event: Event = switch (tag) {
            .motion => .{ .motion = .{ .x = try float(&it), .y = try float(&it) } },
            .button => .{ .button = .{ .down = try flag(&it), .button = try int(u8, &it), .clicks = try int(u8, &it), .x = try float(&it), .y = try float(&it) } },
            .wheel => .{ .wheel = .{ .x = try float(&it), .y = try float(&it), .mouse_x = try float(&it), .mouse_y = try float(&it) } },
            .key => .{ .key = .{ .down = try flag(&it), .key = try int(u32, &it), .scancode = try int(u32, &it), .mod = try int(u16, &it), .repeat = try flag(&it) } },
            inline .text, .drop => |which| @unionInit(Event, @tagName(which), try hex(a, it.next() orelse "")),
            .resize => .{ .resize = .{ .w = try int(i32, &it), .h = try int(i32, &it) } },
            .focus => .{ .focus = try flag(&it) },
            .frame => .{ .frame = .{ .interval = try int(u32, &it), .ui = try int(u32, &it), .scene = try int(u32, &it), .wait = try int(u32, &it), .draw = try int(u32, &it) } },
        };
        try events.append(a, .{ .t = t, .event = event });
    }
    return .{ .header = header, .events = events.items, .arena = arena };
}

const Tokens = std.mem.TokenIterator(u8, .scalar);

fn int(comptime T: type, it: *Tokens) ParseError!T {
    return std.fmt.parseInt(T, it.next() orelse return error.BadLine, 10) catch error.BadLine;
}

fn float(it: *Tokens) ParseError!f32 {
    const v = std.fmt.parseFloat(f32, it.next() orelse return error.BadLine) catch return error.BadLine;
    return if (std.math.isFinite(v)) v else error.BadLine;
}

fn flag(it: *Tokens) ParseError!bool {
    return (try int(u1, it)) == 1;
}

fn hex(a: Allocator, s: []const u8) ParseError![]const u8 {
    if (s.len % 2 != 0) return error.BadLine;
    // Ended by a 0, for SDL.
    const out = try a.allocSentinel(u8, s.len / 2, 0);
    _ = std.fmt.hexToBytes(out, s) catch return error.BadLine;
    return out;
}

/// Hands out the events of a recording as their time comes.
pub const Player = struct {
    events: []const Timed,
    next: usize = 0,

    /// Those due at `t` microseconds that haven't been handed out.
    pub fn due(p: *Player, t: u64) []const Timed {
        const from = p.next;
        while (p.next < p.events.len and p.events[p.next].t <= t) p.next += 1;
        return p.events[from..p.next];
    }

    /// Microseconds from `t` to the next event, or null if there is none.
    pub fn untilNext(p: *const Player, t: u64) ?u64 {
        if (p.next == p.events.len) return null;
        return p.events[p.next].t -| t;
    }

    pub fn done(p: *const Player) bool {
        return p.next == p.events.len;
    }
};

const testing = std.testing;

test "what is written is read back, strings of any bytes too" {
    const gpa = testing.allocator;
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    const events = [_]Timed{
        .{ .t = 0, .event = .{ .motion = .{ .x = 10.5, .y = -3 } } },
        .{ .t = 16_000, .event = .{ .button = .{ .down = true, .button = 1, .clicks = 2, .x = 4, .y = 5 } } },
        .{ .t = 17_000, .event = .{ .wheel = .{ .x = 0, .y = -1.25, .mouse_x = 7, .mouse_y = 8 } } },
        .{ .t = 18_000, .event = .{ .key = .{ .down = false, .key = 1073741893, .scancode = 69, .mod = 64, .repeat = true } } },
        .{ .t = 19_000, .event = .{ .text = "é 2\nx" } },
        .{ .t = 20_000, .event = .{ .drop = "/home/u/my run/COLVAR" } },
        .{ .t = 21_000, .event = .{ .text = "" } },
        .{ .t = 22_000, .event = .{ .resize = .{ .w = 1280, .h = 720 } } },
        .{ .t = 23_000, .event = .{ .focus = false } },
        .{ .t = 24_000, .event = .{ .frame = .{ .interval = 16_700, .ui = 900, .scene = 0, .wait = 14_000, .draw = 1200 } } },
    };
    try writeHeader(&out.writer, .{ .width = 1920, .height = 1200 });
    for (events) |e| try write(&out.writer, e);
    var r = try parse(gpa, out.written());
    defer r.deinit();
    try testing.expectEqual(Header{ .width = 1920, .height = 1200 }, r.header);
    try testing.expectEqual(events.len, r.events.len);
    for (events, r.events) |want, got| {
        try testing.expectEqual(want.t, got.t);
        switch (want.event) {
            inline .text, .drop => |s| try testing.expectEqualStrings(s, switch (got.event) {
                .text, .drop => |g| g,
                else => return error.TestUnexpectedResult,
            }),
            else => try testing.expectEqualDeep(want.event, got.event),
        }
    }
}

test "what isn't a recording, or a line that can't be read, is refused" {
    const gpa = testing.allocator;
    try testing.expectError(error.NotARecording, parse(gpa, "3\nwater\n"));
    for ([_][]const u8{ "x motion 1 2", "5 motion 1", "5 bounce 1 2", "5 text abc", "5 key 2 1 1 1 0", "5 motion nan 1", "window 3" }) |line| {
        var buf: [64]u8 = undefined;
        try testing.expectError(error.BadLine, parse(gpa, try std.fmt.bufPrint(&buf, magic ++ "\n{s}\n", .{line})));
    }
    var empty = try parse(gpa, magic ++ "\r\n");
    defer empty.deinit();
    try testing.expectEqual(0, empty.events.len);
}

test "events are handed out as their time comes" {
    const events = [_]Timed{ .{ .t = 0, .event = .{ .focus = true } }, .{ .t = 10, .event = .{ .focus = false } }, .{ .t = 10, .event = .{ .focus = true } }, .{ .t = 50, .event = .{ .focus = true } } };
    var p: Player = .{ .events = &events };
    try testing.expectEqual(1, p.due(5).len);
    try testing.expectEqual(0, p.due(9).len);
    try testing.expectEqual(2, p.due(10).len);
    try testing.expect(!p.done());
    try testing.expectEqual(1, p.due(1000).len);
    try testing.expect(p.done());
    try testing.expectEqual(null, p.untilNext(0));
    var q: Player = .{ .events = &events };
    try testing.expectEqual(0, q.untilNext(5));
    _ = q.due(5);
    try testing.expectEqual(5, q.untilNext(5));
    try testing.expectEqual(0, q.untilNext(70));
}

test "running out of memory while reading one leaks nothing" {
    const run = struct {
        fn run(gpa: Allocator) !void {
            var r = parse(gpa, magic ++ "\n5 text 6869\n6 motion 1 2\n") catch |e| return if (e == error.OutOfMemory) e else error.TestUnexpectedResult;
            r.deinit();
        }
    }.run;
    try testing.checkAllAllocationFailures(testing.allocator, run, .{});
}
