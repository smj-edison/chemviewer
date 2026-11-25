//! Time units: of columns, and those a PLUMED run was set to, which are only in its
//! log or its input.
const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;

pub const TimeUnit = enum {
    fs,
    ps,
    ns,
    us,

    /// In one.
    pub fn picoseconds(u: TimeUnit) f64 {
        return switch (u) {
            .fs => 1e-3,
            .ps => 1,
            .ns => 1e3,
            .us => 1e6,
        };
    }

    pub fn parse(name: []const u8) ?TimeUnit {
        return std.meta.stringToEnum(TimeUnit, name);
    }

    fn fromPs(v: f64) ?TimeUnit {
        for (std.enums.values(TimeUnit)) |u| if (@abs(v - u.picoseconds()) <= 1e-9 * u.picoseconds()) return u;
        return null;
    }
};

/// What a file says: nothing, one unit, or something that can't be used.
const Said = union(enum) {
    nothing,
    unit: TimeUnit,
    unclear,

    fn also(s: *Said, unit: ?TimeUnit) void {
        const u = unit orelse {
            s.* = .unclear;
            return;
        };
        s.* = switch (s.*) {
            .nothing => .{ .unit = u },
            .unit => |old| if (old == u) s.* else .unclear,
            .unclear => .unclear,
        };
    }
};

/// "PLUMED:   time: fs = 0.001 ps", after "Action UNITS".
fn fromLog(text: []const u8) Said {
    var said: Said = .nothing;
    var in_units = false;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, if (std.mem.startsWith(u8, raw, "PLUMED:")) raw["PLUMED:".len..] else raw, " \t\r");
        if (std.mem.startsWith(u8, line, "Action ")) in_units = std.mem.eql(u8, line, "Action UNITS");
        if (!in_units or !std.mem.startsWith(u8, line, "time:")) continue;
        const equals = std.mem.findScalar(u8, line, '=') orelse {
            said.also(null);
            continue;
        };
        var it = std.mem.tokenizeAny(u8, line[equals + 1 ..], " \t");
        const v = std.fmt.parseFloat(f64, it.next() orelse "") catch std.math.nan(f64);
        const in_ps = std.mem.eql(u8, it.next() orelse "", "ps");
        said.also(if (in_ps) TimeUnit.fromPs(v) else null);
    }
    return said;
}

/// "UNITS LENGTH=A TIME=fs", perhaps continued over lines with "...".
fn fromInput(text: []const u8) Said {
    var said: Said = .nothing;
    var continued = false;
    var in_units = false;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw| {
        const line = raw[0 .. std.mem.findScalar(u8, raw, '#') orelse raw.len];
        var it = std.mem.tokenizeAny(u8, line, " \t\r");
        var first = true;
        if (!continued) in_units = false;
        while (it.next()) |word| {
            defer first = false;
            if (std.mem.eql(u8, word, "...")) {
                continued = !continued;
                // The action's name may come again after the last dots.
                if (first) break;
                continue;
            }
            if (!continued and std.mem.eql(u8, word, "ENDPLUMED")) return said;
            if (first and std.mem.endsWith(u8, word, ":")) {
                // A label; the action comes next.
                if (it.next()) |action| {
                    if (!continued) in_units = std.mem.eql(u8, action, "UNITS");
                }
                continue;
            }
            if (first and !continued) in_units = std.mem.eql(u8, word, "UNITS");
            if (!in_units or !std.mem.startsWith(u8, word, "TIME=")) continue;
            const value = word["TIME=".len..];
            said.also(TimeUnit.parse(value) orelse TimeUnit.fromPs(std.fmt.parseFloat(f64, value) catch std.math.nan(f64)));
        }
    }
    return said;
}

pub const Origin = enum {
    none,
    header,
    plumed_log,
    plumed_dat,
    user,

    pub fn label(o: Origin) []const u8 {
        return switch (o) {
            .none => "",
            .header => "from its header",
            .plumed_log => "from plumed.log",
            .plumed_dat => "from plumed.dat",
            .user => "set by you",
        };
    }
};

pub const Found = struct {
    unit: ?TimeUnit = null,
    origin: Origin = .none,
    /// Why there is none.
    problem: []const u8 = "",
};

/// The time unit of PLUMED's files in a folder.
pub fn find(io: Io, gpa: Allocator, dir: []const u8) error{OutOfMemory}!Found {
    const log = try readSaid(io, gpa, dir, "plumed.log", fromLog);
    const dat = try readSaid(io, gpa, dir, "plumed.dat", fromInput);
    if (log == .said and log.said == .unclear) return .{ .problem = "plumed.log's isn't clear" };
    if (dat == .said and dat.said == .unclear) return .{ .problem = "plumed.dat's isn't clear" };
    const a: ?TimeUnit = if (log == .said and log.said == .unit) log.said.unit else null;
    const b: ?TimeUnit = if (dat == .said and dat.said == .unit) dat.said.unit else null;
    if (a != null and b != null and a.? != b.?) return .{ .problem = "plumed.log and plumed.dat disagree" };
    if (a) |u| return .{ .unit = u, .origin = .plumed_log };
    if (b) |u| return .{ .unit = u, .origin = .plumed_dat };
    if (dat == .unreadable) return .{ .problem = "plumed.dat can't be read" };
    return .{ .problem = switch (log) {
        .missing => "there is no plumed.log beside it",
        .unreadable => "plumed.log can't be read",
        .said => "plumed.log doesn't say",
    } };
}

const Reading = union(enum) { missing, unreadable, said: Said };

fn readSaid(io: Io, gpa: Allocator, dir: []const u8, name: []const u8, parse: fn ([]const u8) Said) error{OutOfMemory}!Reading {
    const path = try std.fs.path.join(gpa, &.{ dir, name });
    defer gpa.free(path);
    const stat = Io.Dir.cwd().statFile(io, path, .{}) catch |e| return if (e == error.FileNotFound) .missing else .unreadable;
    // Opening a pipe could wait for ever.
    if (stat.kind != .file) return .unreadable;
    const file = Io.Dir.cwd().openFile(io, path, .{}) catch return .unreadable;
    defer file.close(io);
    // Units are set at the start.
    const buf = try gpa.alloc(u8, 1 << 20);
    defer gpa.free(buf);
    const got = file.readPositionalAll(io, buf, 0) catch return .unreadable;
    return .{ .said = parse(buf[0..got]) };
}

const testing = std.testing;
const expectEqual = testing.expectEqual;

const run_log =
    \\PLUMED: Timestep: 0.000500
    \\PLUMED: Action UNITS
    \\PLUMED:   with label @0
    \\PLUMED:   length: A = 0.1 nm
    \\PLUMED:   energy: kcal/mol = 4.184 kj/mol
    \\PLUMED:   time: fs = 0.001 ps
    \\PLUMED: Action ENERGY
    \\PLUMED:   time: something else
    \\
;

test "PLUMED's log says the unit, if it is clear" {
    try expectEqual(Said{ .unit = .fs }, fromLog(run_log));
    try expectEqual(Said{ .unit = .fs }, fromLog(run_log ++ run_log));
    try expectEqual(.nothing, fromLog(""));
    try expectEqual(.nothing, fromLog("PLUMED: Action ENERGY\nPLUMED:   time: fs = 0.001 ps\n"));
    for ([_][]const u8{ "time: x = 0.3 ps", "time: fs", "time: fs = 0.001", "time: x = nan ps", "time: fs = 0.001 ps\ntime: ps = 1 ps" }) |line| {
        var buf: [128]u8 = undefined;
        const text = try std.fmt.bufPrint(&buf, "Action UNITS\n{s}\n", .{line});
        try expectEqual(.unclear, fromLog(text));
    }
}

test "PLUMED's input says the unit, over several lines or with a label too" {
    for ([_][]const u8{
        "UNITS LENGTH=A TIME=fs ENERGY=kcal/mol\n",
        "# TIME=ps\nu: UNITS TIME=0.001 # TIME=ns\r\n",
        "UNITS ...\n  LENGTH=A\n  TIME=fs\n... UNITS\nX TIME=ps\n",
        "UNITS TIME=fs\nENDPLUMED\nUNITS TIME=ps\n",
    }) |text| try expectEqual(Said{ .unit = .fs }, fromInput(text));
    try expectEqual(.nothing, fromInput("UNITS LENGTH=A\nPRINT TIME=fs\n"));
    try expectEqual(.unclear, fromInput("UNITS TIME=fortnight\n"));
    try expectEqual(.unclear, fromInput("UNITS TIME=fs\nUNITS TIME=ps\n"));
}

test "the unit of a run, and why it is unknown" {
    const Case = struct { log: ?[]const u8, dat: ?[]const u8, unit: ?TimeUnit, origin: Origin = .none, problem: []const u8 = "" };
    for ([_]Case{
        .{ .log = run_log, .dat = null, .unit = .fs, .origin = .plumed_log },
        .{ .log = run_log, .dat = "UNITS TIME=fs\n", .unit = .fs, .origin = .plumed_log },
        .{ .log = null, .dat = "UNITS TIME=fs\n", .unit = .fs, .origin = .plumed_dat },
        .{ .log = null, .dat = null, .unit = null, .problem = "there is no plumed.log beside it" },
        .{ .log = "nothing\n", .dat = null, .unit = null, .problem = "plumed.log doesn't say" },
        .{ .log = "Action UNITS\ntime: x = 2 ps\n", .dat = null, .unit = null, .problem = "plumed.log's isn't clear" },
        .{ .log = run_log, .dat = "UNITS TIME=ps\n", .unit = null, .problem = "plumed.log and plumed.dat disagree" },
    }) |case| {
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        if (case.log) |text| try tmp.dir.writeFile(testing.io, .{ .sub_path = "plumed.log", .data = text });
        if (case.dat) |text| try tmp.dir.writeFile(testing.io, .{ .sub_path = "plumed.dat", .data = text });
        var buf: [64]u8 = undefined;
        const got = try find(testing.io, testing.allocator, try std.fmt.bufPrint(&buf, ".zig-cache/tmp/{s}", .{&tmp.sub_path}));
        try expectEqual(case.unit, got.unit);
        try expectEqual(case.origin, got.origin);
        try testing.expectEqualStrings(case.problem, got.problem);
    }
    // A folder in its place.
    for ([_][]const u8{ "plumed.log", "plumed.dat" }) |name| {
        var other = testing.tmpDir(.{});
        defer other.cleanup();
        try other.dir.createDir(testing.io, name, .default_dir);
        var path: [64]u8 = undefined;
        const got = try find(testing.io, testing.allocator, try std.fmt.bufPrint(&path, ".zig-cache/tmp/{s}", .{&other.sub_path}));
        try expectEqual(null, got.unit);
        try testing.expect(std.mem.startsWith(u8, got.problem, name));
    }
}
