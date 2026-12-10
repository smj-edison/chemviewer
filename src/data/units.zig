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

/// What one file says of the energy unit.
const EnergySaid = union(enum) {
    nothing,
    unit: Name,
    unclear,

    fn also(s: *EnergySaid, unit: []const u8) void {
        const u: Name = .of(energyName(std.mem.trim(u8, unit, " \t\r")));
        s.* = switch (s.*) {
            .nothing => .{ .unit = u },
            .unit => |old| if (std.mem.eql(u8, old.text(), u.text())) s.* else .unclear,
            .unclear => .unclear,
        };
    }
};

/// PLUMED's names, as people write them: its log says "kj/mol".
fn energyName(raw: []const u8) []const u8 {
    const names = [_][2][]const u8{ .{ "kj/mol", "kJ/mol" }, .{ "kcal/mol", "kcal/mol" }, .{ "j/mol", "J/mol" }, .{ "ev", "eV" }, .{ "ha", "Ha" } };
    for (names) |n| if (std.ascii.eqlIgnoreCase(raw, n[0])) return n[1];
    return raw;
}

/// "PLUMED:   energy: kcal/mol = 4.184 kj/mol", after "Action UNITS".
fn energyFromLog(text: []const u8) EnergySaid {
    var said: EnergySaid = .nothing;
    var in_units = false;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, if (std.mem.startsWith(u8, raw, "PLUMED:")) raw["PLUMED:".len..] else raw, " \t\r");
        if (std.mem.startsWith(u8, line, "Action ")) in_units = std.mem.eql(u8, line, "Action UNITS");
        if (!in_units or !std.mem.startsWith(u8, line, "energy:")) continue;
        const rest = line["energy:".len..];
        said.also(rest[0 .. std.mem.findScalar(u8, rest, '=') orelse rest.len]);
    }
    return said;
}

/// "UNITS ENERGY=kcal/mol", perhaps continued over lines with "...".
fn energyFromInput(text: []const u8) EnergySaid {
    var said: EnergySaid = .nothing;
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
                if (first) break;
                continue;
            }
            if (!continued and std.mem.eql(u8, word, "ENDPLUMED")) return said;
            if (first and std.mem.endsWith(u8, word, ":")) {
                if (it.next()) |action| {
                    if (!continued) in_units = std.mem.eql(u8, action, "UNITS");
                }
                continue;
            }
            if (first and !continued) in_units = std.mem.eql(u8, word, "UNITS");
            if (in_units and std.mem.startsWith(u8, word, "ENERGY=")) said.also(word["ENERGY=".len..]);
        }
    }
    return said;
}

/// PLUMED's length unit names, normalized for display.
fn lengthName(raw: []const u8) []const u8 {
    const trimmed = std.mem.trim(u8, raw, " \t\r");
    const names = [_][2][]const u8{
        .{ "a", "Å" },
        .{ "angstrom", "Å" },
        .{ "angstroms", "Å" },
        .{ "nm", "nm" },
        .{ "bohr", "Bohr" },
        .{ "au", "Bohr" },
        .{ "pm", "pm" },
    };
    for (names) |n| if (std.ascii.eqlIgnoreCase(trimmed, n[0])) return n[1];
    if (std.fmt.parseFloat(f64, trimmed)) |v| {
        if (@abs(v - 0.1) <= 1e-9) return "Å";
        if (@abs(v - 1.0) <= 1e-9) return "nm";
    } else |_| {}
    return trimmed;
}

const LengthSaid = union(enum) {
    nothing,
    unit: Name,
    unclear,

    fn also(s: *LengthSaid, unit: []const u8) void {
        const norm = lengthName(unit);
        if (norm.len == 0) {
            s.* = .unclear;
            return;
        }
        const u: Name = .of(norm);
        s.* = switch (s.*) {
            .nothing => .{ .unit = u },
            .unit => |old| if (std.mem.eql(u8, old.text(), u.text())) s.* else .unclear,
            .unclear => .unclear,
        };
    }
};

/// "PLUMED:   length: A = 0.1 nm", after "Action UNITS".
fn lengthFromLog(text: []const u8) LengthSaid {
    var said: LengthSaid = .nothing;
    var in_units = false;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, if (std.mem.startsWith(u8, raw, "PLUMED:")) raw["PLUMED:".len..] else raw, " \t\r");
        if (std.mem.startsWith(u8, line, "Action ")) in_units = std.mem.eql(u8, line, "Action UNITS");
        if (!in_units or !std.mem.startsWith(u8, line, "length:")) continue;
        const rest = line["length:".len..];
        said.also(rest[0 .. std.mem.findScalar(u8, rest, '=') orelse rest.len]);
    }
    return said;
}

/// "UNITS LENGTH=A", perhaps continued over lines with "...".
fn lengthFromInput(text: []const u8) LengthSaid {
    var said: LengthSaid = .nothing;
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
                if (first) break;
                continue;
            }
            if (!continued and std.mem.eql(u8, word, "ENDPLUMED")) return said;
            if (first and std.mem.endsWith(u8, word, ":")) {
                if (it.next()) |action| {
                    if (!continued) in_units = std.mem.eql(u8, action, "UNITS");
                }
                continue;
            }
            if (first and !continued) in_units = std.mem.eql(u8, word, "UNITS");
            if (in_units and std.mem.startsWith(u8, word, "LENGTH=")) said.also(word["LENGTH=".len..]);
        }
    }
    return said;
}

/// The length unit of PLUMED's files in a folder (for DISTANCE, RMSD, POSITION, etc.).
pub const Length = struct {
    /// Empty if none says.
    unit: Name = .{},
    /// The file that says it, or that is unclear.
    file: Name = .{},
    unclear: bool = false,
    disagree: bool = false,

    /// PLUMED's default (`nm`) unless a file says otherwise.
    pub fn name(l: *const Length) []const u8 {
        return if (l.unit.len > 0) l.unit.text() else "nm";
    }
};

/// Physical quantity unambiguously produced by a PLUMED action.
pub const Quantity = enum { length, angle, energy };

pub const LabelQuantity = struct {
    label: Name,
    /// `null` when the action has no fixed physical unit or files disagree.
    kind: ?Quantity,
};

fn actionQuantity(action: []const u8) ?Quantity {
    for ([_][]const u8{
        "DISTANCE",
        "RMSD",
        "DRMSD",
        "GYRATION",
        "MINDIST",
        "MAXDIST",
        "POSITION",
        "DISTANCE_FROM_CONTOUR",
        "PROJECTION_ON_AXIS",
    }) |a| if (std.mem.eql(u8, action, a)) return .length;
    for ([_][]const u8{ "ANGLE", "TORSION" }) |a| if (std.mem.eql(u8, action, a)) return .angle;
    if (std.mem.eql(u8, action, "ENERGY")) return .energy;
    return null;
}

fn recordLabel(gpa: Allocator, list: *std.ArrayList(LabelQuantity), raw_label: []const u8, kind: ?Quantity) Allocator.Error!void {
    const label = std.mem.trim(u8, raw_label, " \t\r");
    if (label.len == 0 or label[0] == '@' or label.len > 40) return;
    for (list.items) |*item| {
        if (std.mem.eql(u8, item.label.text(), label)) {
            if (item.kind != kind) item.kind = null;
            return;
        }
    }
    try list.append(gpa, .{ .label = .of(label), .kind = kind });
}

fn labelsFromLog(gpa: Allocator, text: []const u8, list: *std.ArrayList(LabelQuantity)) Allocator.Error!void {
    var cur_action: ?[]const u8 = null;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, if (std.mem.startsWith(u8, raw, "PLUMED:")) raw["PLUMED:".len..] else raw, " \t\r");
        if (std.mem.startsWith(u8, line, "Action ")) {
            cur_action = std.mem.trim(u8, line["Action ".len..], " \t\r");
            continue;
        }
        if (cur_action) |act| {
            if (std.mem.startsWith(u8, line, "with label ")) {
                const lbl = std.mem.trim(u8, line["with label ".len..], " \t\r");
                try recordLabel(gpa, list, lbl, actionQuantity(act));
                cur_action = null;
            }
        }
    }
}

fn labelsFromInput(gpa: Allocator, text: []const u8, list: *std.ArrayList(LabelQuantity)) Allocator.Error!void {
    var continued = false;
    var cur_action: ?[]const u8 = null;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw| {
        const line = raw[0 .. std.mem.findScalar(u8, raw, '#') orelse raw.len];
        var it = std.mem.tokenizeAny(u8, line, " \t\r");
        var first = true;
        if (!continued) cur_action = null;
        while (it.next()) |word| {
            defer first = false;
            if (std.mem.eql(u8, word, "...")) {
                continued = !continued;
                if (first) break;
                continue;
            }
            if (!continued and std.mem.eql(u8, word, "ENDPLUMED")) return;
            if (first and !continued) {
                if (std.mem.endsWith(u8, word, ":")) {
                    const lbl = word[0 .. word.len - 1];
                    if (it.next()) |action| {
                        cur_action = action;
                        try recordLabel(gpa, list, lbl, actionQuantity(action));
                    }
                    continue;
                }
                cur_action = word;
            }
            if (cur_action) |act| {
                if (std.mem.startsWith(u8, word, "LABEL=")) {
                    try recordLabel(gpa, list, word["LABEL=".len..], actionQuantity(act));
                }
            }
        }
    }
}

/// Physical quantity for a PLUMED COLVAR column name, if unambiguously declared.
pub fn quantityOf(labels: []const LabelQuantity, column_name: []const u8) ?Quantity {
    for (labels) |item| {
        const lbl = item.label.text();
        if (std.mem.eql(u8, lbl, column_name)) return item.kind;
        if (item.kind == .length and column_name.len > lbl.len + 1 and
            std.mem.startsWith(u8, column_name, lbl) and column_name[lbl.len] == '.')
        {
            const suffix = column_name[lbl.len + 1 ..];
            for ([_][]const u8{ "x", "y", "z", "proj", "ext" }) |comp| {
                if (std.mem.eql(u8, suffix, comp)) return .length;
            }
        }
    }
    return null;
}

/// The energy unit of PLUMED's files in a folder: of biases and of HILLS's heights.
pub const Energy = struct {
    /// Empty if none says.
    unit: Name = .{},
    /// The file that says it, or that is unclear.
    file: Name = .{},
    unclear: bool = false,
    /// It and another file say different units.
    disagree: bool = false,

    /// PLUMED's own unless a file says otherwise.
    pub fn name(e: *const Energy) []const u8 {
        return if (e.unit.len > 0) e.unit.text() else "kJ/mol";
    }

    /// Where it is from.
    pub fn why(e: *const Energy, buf: []u8) []const u8 {
        if (e.unclear) return std.fmt.bufPrint(buf, "{s} {s}: PLUMED's default taken", .{ e.file.text(), if (e.disagree) "and another file beside it disagree" else "isn't clear" }) catch "";
        if (e.unit.len > 0) return std.fmt.bufPrint(buf, "from {s}", .{e.file.text()}) catch "";
        return "PLUMED's default";
    }
};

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

/// The units of PLUMED's files in a folder.
pub const Units = struct {
    time: Found,
    energy: Energy = .{},
    length: Length = .{},
    labels: []LabelQuantity = &.{},

    pub fn deinit(u: *Units, gpa: Allocator) void {
        if (u.labels.len > 0) gpa.free(u.labels);
        u.labels = &.{};
    }
};

/// The units of PLUMED's files in a folder, from any log or input of PLUMED's that is
/// there. They are known by what is in them. Those that can't be read say nothing.
pub fn find(io: Io, gpa: Allocator, path: []const u8) error{ OutOfMemory, Canceled }!Units {
    const nothing: Found = .{ .problem = "no PLUMED log or input beside it says" };
    const unreadable: Units = .{ .time = .{ .problem = "its folder can't be read" } };
    var dir = Io.Dir.cwd().openDir(io, path, .{ .iterate = true }) catch |e| return if (e == error.Canceled) error.Canceled else unreadable;
    defer dir.close(io);
    const buf = try gpa.alloc(u8, 1 << 20);
    defer gpa.free(buf);
    var found: ?Found = null;
    // Once it is known that the time unit isn't clear.
    var problem: ?Found = null;
    var energy: Energy = .{};
    var length: Length = .{};
    var labels: std.ArrayList(LabelQuantity) = .empty;
    errdefer labels.deinit(gpa);
    var it = dir.iterate();
    var looked: usize = 0;
    while (it.next(io) catch |e| return if (e == error.Canceled) error.Canceled else unreadable) |entry| {
        try io.checkCancel();
        if (entry.kind != .file and entry.kind != .sym_link and entry.kind != .unknown) continue;
        looked += 1;
        if (looked > most_files) {
            return .{
                .time = .{ .problem = "there are too many files beside it to look at" },
                .energy = energy,
                .length = length,
                .labels = try labels.toOwnedSlice(gpa),
            };
        }
        const name: Name = .of(entry.name);
        const said = try saidBy(io, gpa, dir, entry.name, buf, &labels);
        if (problem == null) switch (said.time) {
            .nothing => {},
            .unclear => problem = .{ .name = name, .problem = "isn't clear" },
            .unit => |u| if (found) |f| {
                if (f.unit != u) problem = .{ .name = f.name, .problem = "and another file beside it disagree" };
            } else {
                found = .{ .unit = u, .origin = .file, .name = name };
            },
        };
        if (!energy.unclear) switch (said.energy) {
            .nothing => {},
            .unclear => energy = .{ .file = name, .unclear = true },
            .unit => |u| if (energy.unit.len > 0) {
                if (!std.mem.eql(u8, energy.unit.text(), u.text())) energy = .{ .file = energy.file, .unclear = true, .disagree = true };
            } else {
                energy = .{ .unit = u, .file = name };
            },
        };
        if (!length.unclear) switch (said.length) {
            .nothing => {},
            .unclear => length = .{ .file = name, .unclear = true },
            .unit => |u| if (length.unit.len > 0) {
                if (!std.mem.eql(u8, length.unit.text(), u.text())) length = .{ .file = length.file, .unclear = true, .disagree = true };
            } else {
                length = .{ .unit = u, .file = name };
            },
        };
    }
    return .{
        .time = problem orelse found orelse nothing,
        .energy = energy,
        .length = length,
        .labels = try labels.toOwnedSlice(gpa),
    };
}

const FileSaid = struct { time: Said = .nothing, energy: EnergySaid = .nothing, length: LengthSaid = .nothing };

fn saidBy(io: Io, gpa: Allocator, dir: Io.Dir, name: []const u8, buf: []u8, labels: *std.ArrayList(LabelQuantity)) error{ OutOfMemory, Canceled }!FileSaid {
    // Opening a pipe could wait for ever.
    const stat = dir.statFile(io, name, .{}) catch |e| return if (e == error.Canceled) error.Canceled else .{};
    if (stat.kind != .file) return .{};
    const file = dir.openFile(io, name, .{}) catch |e| return if (e == error.Canceled) error.Canceled else .{};
    defer file.close(io);
    const head = file.readPositionalAll(io, buf[0..head_len], 0) catch |e| return if (e == error.Canceled) error.Canceled else .{};
    const kind = kindOf(buf[0..head]) orelse return .{};
    // Units are set at the start, but a log may begin with other programs' lines.
    const got = if (head < head_len) head else file.readPositionalAll(io, buf, 0) catch |e| return if (e == error.Canceled) error.Canceled else .{};
    const content = buf[0..got];
    switch (kind) {
        .log => {
            try labelsFromLog(gpa, content, labels);
            return .{ .time = fromLog(content), .energy = energyFromLog(content), .length = lengthFromLog(content) };
        },
        .input => {
            try labelsFromInput(gpa, content, labels);
            return .{ .time = fromInput(content), .energy = energyFromInput(content), .length = lengthFromInput(content) };
        },
    }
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
        var res = try find(testing.io, testing.allocator, try std.fmt.bufPrint(&path, ".zig-cache/tmp/{s}", .{&tmp.sub_path}));
        defer res.deinit(testing.allocator);
        const got = res.time;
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
    {
        var r1 = try find(testing.io, testing.allocator, path);
        defer r1.deinit(testing.allocator);
        try expectEqual(.fs, r1.time.unit.?);
    }
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "y", .data = "UNITS TIME=ps\n" });
    var r2 = try find(testing.io, testing.allocator, path);
    defer r2.deinit(testing.allocator);
    const got = r2.time;
    try expectEqual(null, got.unit);
    var buf: [128]u8 = undefined;
    try testing.expect(std.mem.endsWith(u8, got.why(&buf), "and another file beside it disagree"));
    var r3 = try find(testing.io, testing.allocator, "no/such/folder");
    defer r3.deinit(testing.allocator);
    try expectEqual(null, r3.time.unit);
}

test "the energy unit of biases, from PLUMED's log or input, or its default" {
    try testing.expectEqualStrings("kcal/mol", energyFromLog(run_log).unit.text());
    try testing.expectEqualStrings("kcal/mol", energyFromInput("UNITS LENGTH=A TIME=fs ENERGY=kcal/mol\n").unit.text());
    try testing.expectEqualStrings("eV", energyFromInput("u: UNITS ...\n  ENERGY=ev\n...\n").unit.text());
    try expectEqual(.nothing, energyFromInput("UNITS TIME=fs\nPRINT ENERGY=x\n"));
    try expectEqual(.unclear, energyFromInput("UNITS ENERGY=kcal/mol\nUNITS ENERGY=eV\n"));
    var e: Energy = .{};
    var buf: [128]u8 = undefined;
    try testing.expectEqualStrings("kJ/mol", e.name());
    try testing.expectEqualStrings("PLUMED's default", e.why(&buf));
    // A folder: the unit with the file that says it, even when the time unit isn't clear.
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "plumed.log", .data = run_log });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "x", .data = "UNITS TIME=ps\n" });
    var path: [64]u8 = undefined;
    var got = try find(testing.io, testing.allocator, try std.fmt.bufPrint(&path, ".zig-cache/tmp/{s}", .{&tmp.sub_path}));
    defer got.deinit(testing.allocator);
    try expectEqual(null, got.time.unit);
    e = got.energy;
    try testing.expectEqualStrings("kcal/mol", e.name());
    try testing.expectEqualStrings("from plumed.log", e.why(&buf));
    // Another file says otherwise: neither is taken, and it says why.
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "x", .data = "UNITS ENERGY=eV\n" });
    var got2 = try find(testing.io, testing.allocator, try std.fmt.bufPrint(&path, ".zig-cache/tmp/{s}", .{&tmp.sub_path}));
    defer got2.deinit(testing.allocator);
    e = got2.energy;
    try testing.expectEqualStrings("kJ/mol", e.name());
    try testing.expect(std.mem.endsWith(u8, e.why(&buf), "and another file beside it disagree: PLUMED's default taken"));
}

test "PLUMED length, angle, and action label quantities from log and input" {
    try testing.expectEqualStrings("Å", lengthFromLog(run_log).unit.text());
    try testing.expectEqualStrings("Å", lengthFromInput("UNITS LENGTH=A TIME=fs\n").unit.text());
    try testing.expectEqualStrings("Å", lengthFromInput("UNITS LENGTH=0.1\n").unit.text());
    try testing.expectEqualStrings("nm", lengthFromInput("UNITS LENGTH=nm\n").unit.text());
    try expectEqual(.unclear, lengthFromInput("UNITS LENGTH=A\nUNITS LENGTH=nm\n"));

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{
        .sub_path = "plumed.dat",
        .data =
        \\UNITS LENGTH=A TIME=fs ENERGY=kcal/mol
        \\d1: DISTANCE ATOMS=1,2 COMPONENTS
        \\DISTANCE LABEL=d2 ATOMS=3,4
        \\a1: ANGLE ATOMS=1,2,3
        \\cn: COORDINATION GROUPA=1 GROUPB=2 R_0=2.5
        \\
        ,
    });
    var path_buf: [64]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buf, ".zig-cache/tmp/{s}", .{&tmp.sub_path});
    var res = try find(testing.io, testing.allocator, path);
    defer res.deinit(testing.allocator);
    try testing.expectEqualStrings("Å", res.length.name());
    try expectEqual(.length, quantityOf(res.labels, "d1").?);
    try expectEqual(.length, quantityOf(res.labels, "d1.x").?);
    try expectEqual(.length, quantityOf(res.labels, "d2").?);
    try expectEqual(.angle, quantityOf(res.labels, "a1").?);
    try expectEqual(null, quantityOf(res.labels, "cn"));
    try expectEqual(null, quantityOf(res.labels, "d1.bias"));

    // A second file declaring the same label as a different quantity clears it rather than guessing.
    try tmp.dir.writeFile(testing.io, .{
        .sub_path = "plumed.log",
        .data =
        \\PLUMED: Action ANGLE
        \\PLUMED:   with label d2
        \\PLUMED: Action TORSION
        \\PLUMED:   with label phi
        \\
        ,
    });
    var res2 = try find(testing.io, testing.allocator, path);
    defer res2.deinit(testing.allocator);
    try expectEqual(null, quantityOf(res2.labels, "d2"));
    try expectEqual(.angle, quantityOf(res2.labels, "phi").?);
}
