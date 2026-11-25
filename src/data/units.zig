//! Time units: of columns, and those a PLUMED run was set to, which are only in its
//! log or its input.
const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Name = @import("align.zig").Name;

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

/// The action a line of PLUMED input starts with, perhaps after a label.
fn actionOf(line: []const u8) ?[]const u8 {
    var it = std.mem.tokenizeAny(u8, line, " \t\r");
    var word = it.next() orelse return null;
    if (std.mem.endsWith(u8, word, ":")) word = it.next() orelse return null;
    if (word.len < 2) return null;
    if (!std.ascii.isUpper(word[0])) return null;
    for (word) |ch| if (!std.ascii.isUpper(ch) and !std.ascii.isDigit(ch) and ch != '_') return null;
    return word;
}

const Kind = enum { log, input };

/// Whether a file that starts like this is PLUMED's log or input, whatever it is called.
fn kindOf(head: []const u8) ?Kind {
    if (std.mem.findScalar(u8, head, 0) != null) return null;
    var lines = std.mem.splitScalar(u8, head, '\n');
    var first: ?[]const u8 = null;
    while (lines.next()) |raw| {
        if (std.mem.startsWith(u8, raw, "PLUMED:")) return .log;
        const line = std.mem.trim(u8, raw, " \t\r");
        if (first == null and line.len > 0 and line[0] != '#') first = line;
    }
    // A script that writes the input to a file starts otherwise.
    return if (actionOf(first orelse return null) != null) .input else null;
}

pub const Origin = enum {
    none,
    header,
    /// PLUMED's log or input, `Found.name`.
    file,
    user,
};

pub const Found = struct {
    unit: ?TimeUnit = null,
    origin: Origin = .none,
    /// The file that says it, or that is the problem.
    name: Name = .{},
    /// Why there is none; after the name, if there is one.
    problem: []const u8 = "",

    /// Where it is from, or why there is none.
    pub fn why(f: *const Found, buf: []u8) []const u8 {
        const name = f.name.text();
        return switch (f.origin) {
            .none => std.fmt.bufPrint(buf, "{s}{s}{s}", .{ name, if (name.len > 0) " " else "", f.problem }),
            .header => std.fmt.bufPrint(buf, "from its header", .{}),
            .file => std.fmt.bufPrint(buf, "from {s}", .{name}),
            .user => std.fmt.bufPrint(buf, "set by you", .{}),
        } catch "";
    }
};

const head_len = 64 * 1024;
/// Not a whole disk.
const most_files = 5000;

/// The time unit of PLUMED's files in a folder, from any log or input of PLUMED's that
/// is there. They are known by what is in them. Those that can't be read say nothing.
pub fn find(io: Io, gpa: Allocator, path: []const u8) error{ OutOfMemory, Canceled }!Found {
    const nothing: Found = .{ .problem = "no PLUMED log or input beside it says" };
    const unreadable: Found = .{ .problem = "its folder can't be read" };
    var dir = Io.Dir.cwd().openDir(io, path, .{ .iterate = true }) catch |e| return if (e == error.Canceled) error.Canceled else unreadable;
    defer dir.close(io);
    const buf = try gpa.alloc(u8, 1 << 20);
    defer gpa.free(buf);
    var found: ?Found = null;
    var it = dir.iterate();
    var looked: usize = 0;
    while (it.next(io) catch |e| return if (e == error.Canceled) error.Canceled else unreadable) |entry| {
        try io.checkCancel();
        if (entry.kind != .file and entry.kind != .sym_link and entry.kind != .unknown) continue;
        looked += 1;
        if (looked > most_files) return .{ .problem = "there are too many files beside it to look at" };
        const name: Name = .of(entry.name);
        switch (try saidBy(io, dir, entry.name, buf)) {
            .nothing => {},
            .unclear => return .{ .name = name, .problem = "isn't clear" },
            .unit => |u| if (found) |f| {
                if (f.unit != u) return .{ .name = f.name, .problem = "and another file beside it disagree" };
            } else {
                found = .{ .unit = u, .origin = .file, .name = name };
            },
        }
    }
    return found orelse nothing;
}

fn saidBy(io: Io, dir: Io.Dir, name: []const u8, buf: []u8) error{Canceled}!Said {
    // Opening a pipe could wait for ever.
    const stat = dir.statFile(io, name, .{}) catch |e| return if (e == error.Canceled) error.Canceled else .nothing;
    if (stat.kind != .file) return .nothing;
    const file = dir.openFile(io, name, .{}) catch |e| return if (e == error.Canceled) error.Canceled else .nothing;
    defer file.close(io);
    const head = file.readPositionalAll(io, buf[0..head_len], 0) catch |e| return if (e == error.Canceled) error.Canceled else .nothing;
    const kind = kindOf(buf[0..head]) orelse return .nothing;
    // Units are set at the start, but a log may begin with other programs' lines.
    const got = if (head < head_len) head else file.readPositionalAll(io, buf, 0) catch |e| return if (e == error.Canceled) error.Canceled else .nothing;
    return switch (kind) {
        .log => fromLog(buf[0..got]),
        .input => fromInput(buf[0..got]),
    };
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

test "PLUMED's files are known by what is in them" {
    try expectEqual(.log, kindOf("GROMACS\nPLUMED: PLUMED is starting\n").?);
    try expectEqual(.input, kindOf("# vim:ft=plumed\n\nd: DISTANCE ATOMS=1,2\n").?);
    try expectEqual(.input, kindOf("UNITS TIME=fs\n").?);
    for ([_][]const u8{
        "",
        "#! FIELDS time cv\n0 1\n",
        "Time[ps] Epot[eV]\n0 1\n",
        "import ase\ninp = \"\"\"\nUNITS TIME=fs\n\"\"\"\n",
        "3\nwater\nO 0 0 0\n",
        "12\nUNITS TIME=fs\n",
        "UNITS\x00",
    }) |text| try expectEqual(null, kindOf(text));
}

test "the unit of a run, from files of any name, and why it is unknown" {
    const File = struct { []const u8, []const u8 };
    const Case = struct { files: []const File, unit: ?TimeUnit = null, why: []const u8 };
    const input = "d: DISTANCE ATOMS=1,2\nUNITS TIME=fs\n";
    const said_nothing = "no PLUMED log or input beside it says";
    for ([_]Case{
        .{ .files = &.{.{ "plumed.log", run_log }}, .unit = .fs, .why = "from plumed.log" },
        .{ .files = &.{.{ "slurm-12.out", "srun: hello\n" ++ run_log }}, .unit = .fs, .why = "from slurm-12.out" },
        .{ .files = &.{.{ "metad.inp", input }}, .unit = .fs, .why = "from metad.inp" },
        .{ .files = &.{}, .why = said_nothing },
        .{ .files = &.{.{ "plumed.log", "PLUMED: Action ENERGY\n" }}, .why = said_nothing },
        .{ .files = &.{.{ "run.py", "import x\nUNITS TIME=fs\n" }}, .why = said_nothing },
        .{ .files = &.{.{ "a", "PLUMED: Action UNITS\nPLUMED: time: x = 2 ps\n" }}, .why = "a isn't clear" },
    }) |case| {
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        for (case.files) |f| try tmp.dir.writeFile(testing.io, .{ .sub_path = f[0], .data = f[1] });
        // Not files, whatever they are called.
        tmp.dir.createDir(testing.io, "plumed.dat", .default_dir) catch {};
        var path: [64]u8 = undefined;
        const got = try find(testing.io, testing.allocator, try std.fmt.bufPrint(&path, ".zig-cache/tmp/{s}", .{&tmp.sub_path}));
        try expectEqual(case.unit, got.unit);
        var buf: [128]u8 = undefined;
        try testing.expectEqualStrings(case.why, got.why(&buf));
    }
    // Two that agree, then two that don't; which comes first isn't known.
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [64]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buf, ".zig-cache/tmp/{s}", .{&tmp.sub_path});
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "x", .data = run_log });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "y", .data = input });
    try expectEqual(.fs, (try find(testing.io, testing.allocator, path)).unit.?);
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "y", .data = "UNITS TIME=ps\n" });
    const got = try find(testing.io, testing.allocator, path);
    try expectEqual(null, got.unit);
    var buf: [128]u8 = undefined;
    try testing.expect(std.mem.endsWith(u8, got.why(&buf), "and another file beside it disagree"));
    try expectEqual(null, (try find(testing.io, testing.allocator, "no/such/folder")).unit);
}
