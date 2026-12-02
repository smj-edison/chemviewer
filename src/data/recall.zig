//! What is remembered of each trajectory between runs, so that opening it again brings
//! back its data: which files are attached and how they are lined up, the lanes, the
//! axis and the view window. Kept in the app's config, never beside the data, by
//! absolute path with size and modification time.
//!
//! One file of lines. A trajectory's lines follow its `trajectory` line, newest first;
//! an entry with a line that can't be read is left out, and a file of another version
//! is ignored, as for settings.
const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const alignment = @import("align.zig");
const Alignment = alignment.Alignment;
const Rule = alignment.Rule;
const TimeUnit = @import("units.zig").TimeUnit;

/// The first line. Another one, and nothing in the file is used.
pub const header = "chemviewer remembers 1";
/// Trajectories remembered; the ones opened longest ago are forgotten.
pub const most_entries = 200;

/// Which version of a file it was.
pub const Stamp = struct {
    size: u64,
    /// Nanoseconds since 1970.
    mtime: i128,

    pub fn of(io: Io, path: []const u8) !Stamp {
        const s = try Io.Dir.cwd().statFile(io, path, .{});
        return .{ .size = s.size, .mtime = s.mtime.nanoseconds };
    }
};

pub const Source = struct {
    path: []const u8,
    stamp: Stamp,
    /// Confirmed or set by hand (null = as proposed).
    alignment: ?Alignment = null,
    /// The rule preferred, not confirmed.
    preferred: ?Rule = null,
    /// A time unit the user chose, which may be that it is unknown.
    unit: ?UserUnit = null,
};

pub const UserUnit = union(enum) {
    known: TimeUnit,
    unknown,

    fn parse(word: []const u8) ?UserUnit {
        if (std.mem.eql(u8, word, "unknown")) return .unknown;
        return .{ .known = TimeUnit.parse(word) orelse return null };
    }

    fn name(u: UserUnit) []const u8 {
        return switch (u) {
            .known => |t| @tagName(t),
            .unknown => "unknown",
        };
    }
};

pub const Plot = struct {
    height: f32,
    collapsed: bool = false,
    /// A scale fitted by the user.
    fitted: ?[2]f64 = null,
};

pub const Lane = struct {
    /// Of `Entry.sources`.
    source: usize,
    column: []const u8,
    points: bool = false,
    plot: Plot,
};

pub const Axis = union(enum) {
    frames,
    path,
    column: struct { source: usize, name: []const u8 },
};

pub const Entry = struct {
    path: []const u8,
    stamp: Stamp,
    /// The files beside it were offered once.
    offered: bool = false,
    /// The view window, in frames.
    window: ?[2]f64 = null,
    axis: Axis = .frames,
    show_energy: bool = true,
    energy: ?Plot = null,
    /// The height the panel was dragged to.
    panel: ?f32 = null,
    sources: []const Source = &.{},
    lanes: []const Lane = &.{},

    /// A copy in `arena`.
    pub fn dupe(e: Entry, arena: Allocator) !Entry {
        var copy = e;
        copy.path = try arena.dupe(u8, e.path);
        const sources = try arena.dupe(Source, e.sources);
        for (sources) |*s| s.path = try arena.dupe(u8, s.path);
        copy.sources = sources;
        const lanes = try arena.dupe(Lane, e.lanes);
        for (lanes) |*l| l.column = try arena.dupe(u8, l.column);
        copy.lanes = lanes;
        if (e.axis == .column) copy.axis.column.name = try arena.dupe(u8, e.axis.column.name);
        return copy;
    }

    /// Whether it can be written so that it reads back the same.
    pub fn writable(e: Entry) bool {
        if (!oneLine(e.path)) return false;
        for (e.sources) |s| if (!oneLine(s.path)) return false;
        for (e.lanes) |l| if (!oneLine(l.column) or l.source >= e.sources.len) return false;
        return switch (e.axis) {
            .column => |c| oneLine(c.name) and c.source < e.sources.len,
            else => true,
        };
    }
};

fn oneLine(s: []const u8) bool {
    return s.len > 0 and std.mem.findAny(u8, s, "\r\n") == null;
}

// ------------------------------------------------------------ reading and writing

/// The entries of a file's text, newest first. Strings point into `text` or `arena`.
pub fn parse(arena: Allocator, text: []const u8) error{OutOfMemory}![]Entry {
    var entries: std.ArrayList(Entry) = .empty;
    var lines = std.mem.splitScalar(u8, text, '\n');
    const first = lines.next() orelse return &.{};
    if (!std.mem.eql(u8, std.mem.trimEnd(u8, first, "\r"), header)) return &.{};
    var reader: EntryReader = .{ .arena = arena };
    while (lines.next()) |raw| {
        const line = std.mem.trimEnd(u8, raw, "\r");
        if (line.len == 0) continue;
        if (std.mem.startsWith(u8, line, "trajectory ")) {
            if (try reader.finish()) |e| try entries.append(arena, e);
            reader = .{ .arena = arena };
        }
        reader.line(line) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Unreadable => reader.bad = true,
        };
    }
    if (try reader.finish()) |e| try entries.append(arena, e);
    return entries.items;
}

const EntryReader = struct {
    arena: Allocator,
    entry: ?Entry = null,
    sources: std.ArrayList(Source) = .empty,
    lanes: std.ArrayList(Lane) = .empty,
    bad: bool = false,

    const Error = error{ OutOfMemory, Unreadable };

    fn line(r: *EntryReader, text: []const u8) Error!void {
        var f: Fields = .{ .text = text };
        const key = f.next() orelse return error.Unreadable;
        if (std.mem.eql(u8, key, "trajectory")) {
            const stamp = try f.stamp();
            r.entry = .{ .path = try f.rest(), .stamp = stamp };
            return;
        }
        const e = &(r.entry orelse return error.Unreadable);
        if (std.mem.eql(u8, key, "offered")) {
            e.offered = true;
        } else if (std.mem.eql(u8, key, "window")) {
            const lo = try f.float();
            const hi = try f.float();
            if (!(lo < hi)) return error.Unreadable;
            e.window = .{ lo, hi };
        } else if (std.mem.eql(u8, key, "axis")) {
            const what = f.next() orelse return error.Unreadable;
            if (std.mem.eql(u8, what, "path")) {
                e.axis = .path;
            } else if (std.mem.eql(u8, what, "column")) {
                const source = try f.int(usize);
                e.axis = .{ .column = .{ .source = source, .name = try f.rest() } };
            } else return error.Unreadable;
        } else if (std.mem.eql(u8, key, "energy")) {
            e.show_energy = try f.flag();
            e.energy = try f.plot();
        } else if (std.mem.eql(u8, key, "panel")) {
            e.panel = try f.height();
        } else if (std.mem.eql(u8, key, "source")) {
            const stamp = try f.stamp();
            try r.sources.append(r.arena, .{ .stamp = stamp, .path = try f.rest() });
        } else if (std.mem.eql(u8, key, "align")) {
            const s = try r.lastSource();
            const rule = try f.enumOf(Rule);
            const offset = try f.float();
            const per = try f.float();
            const confirmed = try f.flag();
            const matched = try f.int(usize);
            var al = Alignment.byHand(offset, per) orelse return error.Unreadable;
            al.rule = rule;
            al.confirmed = confirmed;
            al.matched = matched;
            if (f.rest()) |name| {
                al.clock = .of(name);
            } else |_| {}
            s.alignment = al;
        } else if (std.mem.eql(u8, key, "prefer")) {
            (try r.lastSource()).preferred = try f.enumOf(Rule);
        } else if (std.mem.eql(u8, key, "unit")) {
            (try r.lastSource()).unit = UserUnit.parse(f.next() orelse return error.Unreadable) orelse return error.Unreadable;
        } else if (std.mem.eql(u8, key, "lane")) {
            const source = try f.int(usize);
            const points = try f.flag();
            const plot = try f.plot();
            try r.lanes.append(r.arena, .{ .source = source, .points = points, .plot = plot, .column = try f.rest() });
        } else return error.Unreadable;
        if (f.next() != null) return error.Unreadable;
    }

    fn lastSource(r: *EntryReader) Error!*Source {
        if (r.sources.items.len == 0) return error.Unreadable;
        return &r.sources.items[r.sources.items.len - 1];
    }

    /// The entry, if it was read whole and makes sense.
    fn finish(r: *EntryReader) error{OutOfMemory}!?Entry {
        var e = r.entry orelse return null;
        if (r.bad) return null;
        e.sources = r.sources.items;
        e.lanes = r.lanes.items;
        return if (e.writable()) e else null;
    }
};

/// The words of a line, and the rest of it, which may have spaces.
const Fields = struct {
    text: []const u8,
    at: usize = 0,

    fn next(f: *Fields) ?[]const u8 {
        if (f.at >= f.text.len) return null;
        const end = std.mem.findScalarPos(u8, f.text, f.at, ' ') orelse f.text.len;
        const word = f.text[f.at..end];
        f.at = end + 1;
        return word;
    }

    fn rest(f: *Fields) error{Unreadable}![]const u8 {
        if (f.at >= f.text.len) return error.Unreadable;
        const s = f.text[f.at..];
        f.at = f.text.len;
        return s;
    }

    fn int(f: *Fields, comptime T: type) error{Unreadable}!T {
        return std.fmt.parseInt(T, f.next() orelse return error.Unreadable, 10) catch error.Unreadable;
    }

    fn float(f: *Fields) error{Unreadable}!f64 {
        const v = std.fmt.parseFloat(f64, f.next() orelse return error.Unreadable) catch return error.Unreadable;
        return if (std.math.isFinite(v)) v else error.Unreadable;
    }

    fn flag(f: *Fields) error{Unreadable}!bool {
        const w = f.next() orelse return error.Unreadable;
        if (std.mem.eql(u8, w, "1")) return true;
        if (std.mem.eql(u8, w, "0")) return false;
        return error.Unreadable;
    }

    fn enumOf(f: *Fields, comptime T: type) error{Unreadable}!T {
        return std.meta.stringToEnum(T, f.next() orelse return error.Unreadable) orelse error.Unreadable;
    }

    fn stamp(f: *Fields) error{Unreadable}!Stamp {
        return .{ .size = try f.int(u64), .mtime = try f.int(i128) };
    }

    fn height(f: *Fields) error{Unreadable}!f32 {
        const h = try f.float();
        return if (h > 0 and h < 1e4) @floatCast(h) else error.Unreadable;
    }

    /// Height, collapsed, and the fitted scale or "-".
    fn plot(f: *Fields) error{Unreadable}!Plot {
        var p: Plot = .{ .height = try f.height(), .collapsed = try f.flag() };
        const lo = f.next() orelse return error.Unreadable;
        if (std.mem.eql(u8, lo, "-")) return p;
        f.at -= lo.len + 1;
        const a = try f.float();
        const b = try f.float();
        if (!(a < b)) return error.Unreadable;
        p.fitted = .{ a, b };
        return p;
    }
};

/// Entries that can't be written whole are left out.
pub fn write(entries: []const Entry, w: *Io.Writer) Io.Writer.Error!void {
    try w.print("{s}\n", .{header});
    for (entries) |e| if (e.writable()) try writeEntry(e, w);
}

fn writeEntry(e: Entry, w: *Io.Writer) Io.Writer.Error!void {
    try w.print("trajectory {d} {d} {s}\n", .{ e.stamp.size, e.stamp.mtime, e.path });
    if (e.offered) try w.writeAll("offered\n");
    if (e.window) |r| try w.print("window {d} {d}\n", .{ r[0], r[1] });
    switch (e.axis) {
        .frames => {},
        .path => try w.writeAll("axis path\n"),
        .column => |c| try w.print("axis column {d} {s}\n", .{ c.source, c.name }),
    }
    if (e.energy != null or !e.show_energy) {
        try w.print("energy {d} ", .{@intFromBool(e.show_energy)});
        try writePlot(e.energy orelse .{ .height = 4.3 }, w);
        try w.writeByte('\n');
    }
    if (e.panel) |h| try w.print("panel {d}\n", .{h});
    for (e.sources) |s| {
        try w.print("source {d} {d} {s}\n", .{ s.stamp.size, s.stamp.mtime, s.path });
        if (s.alignment) |al| {
            try w.print("align {t} {d} {d} {d} {d}", .{ al.rule, al.offset, al.frames_per_row, @intFromBool(al.confirmed), al.matched });
            if (al.clock.len > 0 and oneLine(al.clock.text())) try w.print(" {s}", .{al.clock.text()});
            try w.writeByte('\n');
        }
        if (s.preferred) |rule| try w.print("prefer {t}\n", .{rule});
        if (s.unit) |u| try w.print("unit {s}\n", .{u.name()});
    }
    for (e.lanes) |l| {
        try w.print("lane {d} {d} ", .{ l.source, @intFromBool(l.points) });
        try writePlot(l.plot, w);
        try w.print(" {s}\n", .{l.column});
    }
}

fn writePlot(p: Plot, w: *Io.Writer) Io.Writer.Error!void {
    try w.print("{d} {d}", .{ p.height, @intFromBool(p.collapsed) });
    if (p.fitted) |r| try w.print(" {d} {d}", .{ r[0], r[1] }) else try w.writeAll(" -");
}

/// The entry of a trajectory, by its path.
pub fn find(entries: []const Entry, path: []const u8) ?Entry {
    for (entries) |e| if (std.mem.eql(u8, e.path, path)) return e;
    return null;
}

/// `entries` with `e` first, in place of any of its path, and without the oldest
/// past `most_entries`. Allocated in `arena`.
pub fn put(arena: Allocator, entries: []const Entry, e: Entry) error{OutOfMemory}![]Entry {
    var list: std.ArrayList(Entry) = try .initCapacity(arena, @min(entries.len + 1, most_entries));
    list.appendAssumeCapacity(e);
    for (entries) |other| {
        if (list.items.len == most_entries) break;
        if (!std.mem.eql(u8, other.path, e.path)) list.appendAssumeCapacity(other);
    }
    return list.items;
}

// ------------------------------------------------------------ the file

/// The file entries are kept in. Entries that couldn't be written are kept, and
/// written with the next.
pub const Keeper = struct {
    io: Io,
    gpa: Allocator,
    path: []u8,
    /// Not written yet, oldest first.
    pending: std.ArrayList(Pending) = .empty,

    const Pending = struct { arena: std.heap.ArenaAllocator, entry: Entry };

    /// Biggest file read.
    const most_bytes = 16 << 20;

    /// Keeps its entries in `path`.
    pub fn init(io: Io, gpa: Allocator, path: []const u8) !Keeper {
        return .{ .io = io, .gpa = gpa, .path = try gpa.dupe(u8, path) };
    }

    pub fn deinit(k: *Keeper) void {
        for (k.pending.items) |*p| p.arena.deinit();
        k.pending.deinit(k.gpa);
        k.gpa.free(k.path);
    }

    /// Remember `e`, now or, if writing fails, with the next: the error says why
    /// it wasn't written yet. Out of memory, it isn't remembered.
    pub fn remember(k: *Keeper, e: Entry) !void {
        {
            var arena: std.heap.ArenaAllocator = .init(k.gpa);
            errdefer arena.deinit();
            const copy = try e.dupe(arena.allocator());
            try k.pending.append(k.gpa, .{ .arena = arena, .entry = copy });
        }
        try k.flush();
    }

    /// Write what is pending. On error it stays pending.
    pub fn flush(k: *Keeper) !void {
        if (k.pending.items.len == 0) return;
        var arena: std.heap.ArenaAllocator = .init(k.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        var entries = try k.readAll(a);
        for (k.pending.items) |p| entries = try put(a, entries, p.entry);
        var out: Io.Writer.Allocating = .init(a);
        try write(entries, &out.writer);
        // Whole or not at all, even if another window writes too.
        const tmp = try std.fmt.allocPrint(a, "{s}.new", .{k.path});
        try Io.Dir.cwd().writeFile(k.io, .{ .sub_path = tmp, .data = out.written() });
        try Io.Dir.cwd().rename(tmp, Io.Dir.cwd(), k.path, k.io);
        for (k.pending.items) |*p| p.arena.deinit();
        k.pending.clearRetainingCapacity();
    }

    /// The entry of a trajectory, allocated in `arena`: the newest of the file and what
    /// is pending.
    pub fn recall(k: *Keeper, arena: Allocator, path: []const u8) !?Entry {
        var i = k.pending.items.len;
        while (i > 0) {
            i -= 1;
            const e = k.pending.items[i].entry;
            if (std.mem.eql(u8, e.path, path)) return try e.dupe(arena);
        }
        return find(try k.readAll(arena), path);
    }

    /// A missing or damaged file has none.
    fn readAll(k: *Keeper, arena: Allocator) error{OutOfMemory}![]Entry {
        const text = Io.Dir.cwd().readFileAlloc(k.io, k.path, arena, .limited(most_bytes)) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return &.{},
        };
        return parse(arena, text);
    }
};

// ------------------------------------------------------------ tests

const testing = std.testing;

fn example() Entry {
    const S = struct {
        const sources = [_]Source{
            .{ .path = "/runs/a b/COLVAR", .stamp = .{ .size = 120, .mtime = 1_700_000_000_123_456_789 }, .alignment = .{ .rule = .energies, .offset = -2.5, .frames_per_row = 10, .confirmed = true, .matched = 8, .clock = .of("md.log") }, .unit = .{ .known = .fs } },
            .{ .path = "/runs/a b/HILLS", .stamp = .{ .size = 7, .mtime = -3 }, .preferred = .whole, .unit = .unknown },
        };
        const lanes = [_]Lane{
            .{ .source = 0, .column = "d1", .plot = .{ .height = 6.5 } },
            .{ .source = 1, .column = "metad bias", .points = true, .plot = .{ .height = 4.3, .collapsed = true, .fitted = .{ -1, 2.25 } } },
        };
    };
    return .{
        .path = "/runs/a b/metad.traj",
        .stamp = .{ .size = 838_000_000, .mtime = 1_700_000_000_000_000_000 },
        .offered = true,
        .window = .{ 100, 2000.5 },
        .axis = .{ .column = .{ .source = 0, .name = "time" } },
        .show_energy = false,
        .energy = .{ .height = 3, .fitted = .{ -10, -9 } },
        .panel = 20,
        .sources = &S.sources,
        .lanes = &S.lanes,
    };
}

fn written(entries: []const Entry, buf: []u8) ![]const u8 {
    var w: Io.Writer = .fixed(buf);
    try write(entries, &w);
    return w.buffered();
}

test "an entry comes back as it was written" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var buf: [2048]u8 = undefined;
    const plain: Entry = .{ .path = "/x.xyz", .stamp = .{ .size = 1, .mtime = 2 } };
    const text = try written(&.{ example(), plain }, &buf);
    const back = try parse(arena.allocator(), text);
    try testing.expectEqual(2, back.len);
    try testing.expectEqualDeep(example(), back[0]);
    try testing.expectEqualDeep(plain, back[1]);
    // And again, the same.
    var buf2: [2048]u8 = undefined;
    try testing.expectEqualStrings(text, try written(back, &buf2));
}

test "a damaged entry is left out, and a file of another version is ignored" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var buf: [2048]u8 = undefined;
    const good = try written(&.{example()}, &buf);
    const body = good[header.len + 1 ..];
    const damaged = [_][]const u8{
        "window 5 nan\n",
        "window 9 3\n",
        "lane 7 0 4 0 - d1\n", // no such source
        "align energies 0 0 1 0\n", // no frames per row
        "lane 0 0 4 0 d1\n", // no scale
        "unit parsecs\n",
        "panel -1\n",
        "colour red\n", // unknown
        "axis column 0\n",
        "offered please\n",
    };
    for (damaged) |line| {
        const text = try std.mem.concat(a, u8, &.{ header, "\ntrajectory 1 1 /damaged.xyz\nsource 1 1 /d\n", line, body });
        const back = try parse(a, text);
        // Only the good one is left.
        try testing.expectEqual(1, back.len);
        try testing.expectEqualStrings("/runs/a b/metad.traj", back[0].path);
    }
    try testing.expectEqual(0, (try parse(a, "")).len);
    try testing.expectEqual(0, (try parse(a, "junk")).len);
    const old = try std.mem.concat(a, u8, &.{ "chemviewer remembers 0\n", body });
    try testing.expectEqual(0, (try parse(a, old)).len);
    // Lines before any trajectory spoil nothing that follows.
    const stray = try std.mem.concat(a, u8, &.{ header, "\nwindow 1 2\r\n", body });
    try testing.expectEqual(1, (try parse(a, stray)).len);
}

test "what can't be written on one line isn't written" {
    var buf: [2048]u8 = undefined;
    var e: Entry = .{ .path = "/a\nb.xyz", .stamp = .{ .size = 1, .mtime = 2 } };
    try testing.expectEqualStrings(header ++ "\n", try written(&.{e}, &buf));
    e.path = "/ok.xyz";
    const sources = [_]Source{.{ .path = "/c\rd", .stamp = .{ .size = 0, .mtime = 0 } }};
    e.sources = &sources;
    try testing.expectEqualStrings(header ++ "\n", try written(&.{e}, &buf));
}

test "the newest entry is first, once per trajectory, and the oldest are forgotten" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var entries: []Entry = &.{};
    var names: [most_entries + 5][16]u8 = undefined;
    for (&names, 0..) |*name, i| {
        const path = try std.fmt.bufPrint(name, "/{d}", .{i});
        entries = try put(a, entries, .{ .path = path, .stamp = .{ .size = 0, .mtime = 0 } });
    }
    try testing.expectEqual(most_entries, entries.len);
    try testing.expectEqualStrings("/204", entries[0].path);
    try testing.expect(find(entries, "/4") == null);
    try testing.expect(find(entries, "/5") != null);
    entries = try put(a, entries, .{ .path = "/100", .stamp = .{ .size = 9, .mtime = 0 } });
    try testing.expectEqual(most_entries, entries.len);
    try testing.expectEqual(9, entries[0].stamp.size);
    var count: usize = 0;
    for (entries) |e| count += @intFromBool(std.mem.eql(u8, e.path, "/100"));
    try testing.expectEqual(1, count);
}

test "the keeper writes entries, keeps what it couldn't write, and writes it later" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [128]u8 = undefined;
    // In a folder that isn't there yet.
    const path = try std.fmt.bufPrint(&buf, ".zig-cache/tmp/{s}/later/remembered", .{&tmp.sub_path});
    var k: Keeper = try .init(testing.io, testing.allocator, path);
    defer k.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try testing.expectEqual(null, try k.recall(a, "/runs/a b/metad.traj"));
    try testing.expectError(error.FileNotFound, k.remember(example()));
    // Pending, it is recalled all the same.
    try testing.expectEqualDeep(example(), (try k.recall(a, "/runs/a b/metad.traj")).?);
    try tmp.dir.createDir(testing.io, "later", .default_dir);
    try k.flush();
    try testing.expectEqual(0, k.pending.items.len);
    try k.remember(.{ .path = "/other.xyz", .stamp = .{ .size = 1, .mtime = 1 } });
    // Both are in the file.
    var again: Keeper = try .init(testing.io, testing.allocator, path);
    defer again.deinit();
    try testing.expectEqualDeep(example(), (try again.recall(a, "/runs/a b/metad.traj")).?);
    try testing.expect(try again.recall(a, "/other.xyz") != null);
}

test "a damaged file is written over with what is remembered now" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "remembered", .data = "\x00\xff garbage\ntrajectory x" });
    var buf: [128]u8 = undefined;
    const path = try std.fmt.bufPrint(&buf, ".zig-cache/tmp/{s}/remembered", .{&tmp.sub_path});
    var k: Keeper = try .init(testing.io, testing.allocator, path);
    defer k.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    try testing.expectEqual(null, try k.recall(arena.allocator(), "x"));
    try k.remember(example());
    try testing.expect(try k.recall(arena.allocator(), "/runs/a b/metad.traj") != null);
}
