//! A data file being read in the background. What has been read can be used meanwhile,
//! between `lock` and `unlock`.
const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Table = @import("table.zig").Table;
const Pyramid = @import("pyramid.zig").Pyramid;
const Range = @import("pyramid.zig").Range;
const Alignment = @import("align.zig").Alignment;
const Rule = @import("align.zig").Rule;
const Clock = @import("align.zig").Clock;
const units = @import("units.zig");
const Axis = @import("axis.zig").Axis;
const Coordinate = @import("axis.zig").Coordinate;
const Refusal = @import("axis.zig").Refusal;

pub const State = union(enum) { reading, done, failed: anyerror };

pub const Attached = struct {
    io: Io,
    gpa: Allocator,
    path: []u8,
    file: Io.File,
    size: u64,
    /// When it was last changed, as it was opened; nanoseconds since 1970.
    mtime: i128,
    worker: ?Io.Future(Io.Cancelable!void) = null,

    mutex: Io.Mutex = .init,
    /// Guarded by `mutex`, but for the columns' names, units and number, which
    /// never change.
    table: Table,
    state: State = .reading,
    /// Bytes behind us. Guarded by `mutex`.
    read: u64 = 0,
    /// The units, once the worker has looked for them. Guarded by `mutex`.
    found: ?units.Units = null,
    /// Whether the user has been told that it failed. Used only by the UI.
    told: bool = false,

    /// Used only by the UI, one per column.
    pyramids: []Pyramid,
    /// Confirmed or set by hand (null = as proposed). Like all from here on, used
    /// only by the UI.
    alignment: ?Alignment = null,
    /// The rule the user prefers, not yet confirmed (null = the best there is).
    preferred: ?Rule = null,
    /// What else could be proposed, best first; see `resolve`.
    by_energies: ?Alignment = null,
    by_clock: ?Alignment = null,
    energy_column: usize = 0,
    tried: Tried = .{},
    search: ?Search = null,
    /// Of the time column.
    unit: units.Found = .{},
    /// Of PLUMED's energies: biases, and the heights of HILLS (D35).
    energy: units.Energy = .{},
    /// Of PLUMED's length CVs (DISTANCE, RMSD, POSITION, ...).
    length: units.Length = .{},
    /// Declared PLUMED action labels → physical quantity (owned slice).
    labels: []units.LabelQuantity = &.{},
    /// It isn't the file that was remembered: it was changed since.
    changed: bool = false,

    /// How much there was when energies were compared last.
    const Tried = struct { rows: usize = 0, frames: usize = 0, all: bool = false };
    /// Where the search has got to, and in how much.
    const Search = struct { rows: usize, frames: usize, range: Range, column: usize = 0, anchor: usize = 0 };

    const chunk = 64 * 1024;

    /// Fails at once if the file isn't a table.
    pub fn start(io: Io, gpa: Allocator, path: []const u8) !*Attached {
        // Opening a pipe could wait for ever.
        const stat = try Io.Dir.cwd().statFile(io, path, .{});
        if (stat.kind != .file) return error.NotAFile;
        const file = try Io.Dir.cwd().openFile(io, path, .{});
        errdefer file.close(io);
        var table = try readHeader(io, gpa, file);
        errdefer table.deinit();
        const size = try file.length(io);
        const own_path = try gpa.dupe(u8, path);
        errdefer gpa.free(own_path);
        const unit = headerUnit(&table);
        const pyramids = try gpa.alloc(Pyramid, table.columns.len);
        errdefer gpa.free(pyramids);
        @memset(pyramids, .{});
        const a = try gpa.create(Attached);
        errdefer gpa.destroy(a);
        a.* = .{ .io = io, .gpa = gpa, .path = own_path, .file = file, .size = size, .mtime = stat.mtime.nanoseconds, .table = table, .pyramids = pyramids, .unit = unit };
        a.worker = try io.concurrent(run, .{a});
        return a;
    }

    pub fn deinit(a: *Attached) void {
        if (a.worker) |*w| w.cancel(a.io) catch {};
        if (a.found) |*f| f.deinit(a.gpa);
        if (a.labels.len > 0) a.gpa.free(a.labels);
        a.file.close(a.io);
        for (a.pyramids) |*p| p.deinit(a.gpa);
        a.gpa.free(a.pyramids);
        a.table.deinit();
        a.gpa.free(a.path);
        a.gpa.destroy(a);
    }

    pub fn lock(a: *Attached) void {
        a.mutex.lockUncancelable(a.io);
    }

    pub fn unlock(a: *Attached) void {
        a.mutex.unlock(a.io);
    }

    /// Call locked. A guess, while it is being read, is from how many rows there will be.
    pub fn aligned(a: *const Attached, frames: usize) Alignment {
        if (a.alignment) |x| return x;
        if (a.preferred) |rule| if (a.byRule(rule, frames)) |x| return x;
        return a.proposal(frames);
    }

    /// Call locked. What `aligned` is unless the user says otherwise.
    pub fn proposal(a: *const Attached, frames: usize) Alignment {
        return a.by_energies orelse a.by_clock orelse .propose(a.expectedRows(), frames);
    }

    /// Call locked. Null if there is none by that rule.
    pub fn byRule(a: *const Attached, rule: Rule, frames: usize) ?Alignment {
        return switch (rule) {
            .energies => a.by_energies,
            .clock => a.by_clock,
            .whole => .whole(a.expectedRows(), frames),
            .equal_spans => .equalSpans(a.expectedRows(), frames),
            .user => null,
        };
    }

    /// The user prefers a rule; not confirmed yet.
    pub fn prefer(a: *Attached, rule: Rule) void {
        a.alignment = null;
        a.preferred = rule;
    }

    /// Back to what is proposed.
    pub fn unset(a: *Attached) void {
        a.alignment = null;
        a.preferred = null;
    }

    /// Frames that its rows reach past the trajectory's ends. Numbers set by hand count
    /// up to the trajectory's length: a slip shouldn't make it vanish.
    pub fn reach(a: *Attached, frames: usize) [2]f64 {
        a.lock();
        defer a.unlock();
        // How far it goes isn't known yet.
        if (a.state == .reading) return .{ 0, 0 };
        const al = a.aligned(frames);
        var r = al.beyond(a.table.rows, frames);
        const most: f64 = @floatFromInt(@max(frames, 10));
        if (al.rule == .user) for (&r) |*x| {
            x.* = @min(x.*, most);
        };
        return r;
    }

    /// Call locked. Why a column can't be the axis, if so.
    pub fn refusal(a: *const Attached, column: usize, frames: usize) ?Refusal {
        if (a.notYet(column)) |r| return r;
        return Coordinate.refusal(a.table.columns[column].values.items, a.aligned(frames), frames);
    }

    /// Call locked. A column as the axis.
    pub fn coordinate(a: *const Attached, gpa: Allocator, column: usize, frames: usize) error{OutOfMemory}!Coordinate.Result {
        if (a.notYet(column)) |r| return .{ .refused = r };
        return Coordinate.init(gpa, a.table.columns[column].values.items, a.aligned(frames), frames);
    }

    fn notYet(a: *const Attached, column: usize) ?Refusal {
        if (a.state == .reading) return .reading;
        if (a.table.time == column and a.unit.unit == null) return .no_unit;
        return null;
    }

    /// What a column is in, if that is known.
    pub fn unitOf(a: *const Attached, column: usize) ?[]const u8 {
        if (a.table.time == column) return if (a.unit.unit) |u| @tagName(u) else null;
        if (a.isEnergy(column)) return a.energy.name();
        if (a.table.kind == .plumed) {
            if (units.quantityOf(a.labels, a.table.columns[column].name)) |q| {
                return switch (q) {
                    .length => if (a.length.unclear) null else a.length.name(),
                    .angle => "rad",
                    .energy => a.energy.name(),
                };
            }
        }
        return a.table.columns[column].unit;
    }

    /// Whether a column of PLUMED's is an energy: a bias (`metad.bias`, `uwall.bias`,
    /// `metad.rbias`), `metad.rct`, or the height of HILLS.
    pub fn isEnergy(a: *const Attached, column: usize) bool {
        if (a.table.kind != .plumed) return false;
        const name = a.table.columns[column].name;
        for ([_][]const u8{ ".bias", ".rbias", ".rct" }) |end| if (std.mem.endsWith(u8, name, end)) return true;
        return a.table.isHills() and std.mem.eql(u8, name, "height");
    }

    /// Whether it has any energies, whose unit is then worth saying.
    pub fn hasEnergies(a: *const Attached) bool {
        for (0..a.table.columns.len) |k| if (a.isEnergy(k)) return true;
        return false;
    }

    /// Call locked. It is what it is from now on, whatever is found.
    pub fn confirm(a: *Attached, frames: usize) void {
        var al = a.aligned(frames);
        al.confirmed = true;
        a.alignment = al;
        a.changed = false;
    }

    fn headerUnit(table: *const Table) units.Found {
        const column = &table.columns[table.time orelse return .{}];
        if (column.unit) |name| {
            if (units.TimeUnit.parse(name)) |u| return .{ .unit = u, .origin = .header };
            return .{ .problem = "its header's isn't one" };
        }
        if (table.kind == .plumed) return .{ .problem = "still looking for it" };
        return .{ .problem = "its header doesn't say" };
    }

    /// Call locked. Null without a known unit, or if its steps aren't equal.
    fn clock(a: *const Attached) ?Clock {
        const unit = a.unit.unit orelse return null;
        const column = &a.table.columns[a.table.time orelse return null];
        return .of(column.values.items, column.precision.decimals, unit.picoseconds());
    }

    /// Call locked.
    fn compareEnergies(a: *Attached, stream: anytype, cost: *usize) void {
        const rows = a.table.rows;
        const frames = stream.energiesScanned();
        const all = a.state != .reading and frames >= stream.frameCount();
        const Frames = struct {
            stream: @TypeOf(stream),
            len: usize,
            range: Range = .{},

            pub fn get(f: @This(), i: usize) ?f64 {
                return f.stream.energy(i);
            }
        };
        // A restart took rows away.
        if (a.search) |s| if (s.rows > rows) {
            a.search = null;
            a.tried = .{};
        };
        if (a.search == null) {
            const t = a.tried;
            // Only when there is much more to compare.
            const more = rows >= 2 * t.rows and rows >= 8 or frames >= 2 * t.frames and frames >= 8 or rows < t.rows;
            if (t.all or !(more or all)) return;
            a.tried = .{ .rows = rows, .frames = frames, .all = all };
            var energies: Frames = .{ .stream = stream, .len = frames };
            if (a.by_energies) |al| {
                const column = &a.table.columns[a.energy_column];
                a.by_energies = al.rechecked(column.values.items, column.precision, energies);
                if (a.by_energies != null) return;
            }
            for (0..frames) |i| if (energies.get(i)) |e| energies.range.add(e);
            cost.* += frames;
            a.search = .{ .rows = rows, .frames = frames, .range = energies.range };
        }
        // A little per call, so that the UI never waits long.
        const s = &a.search.?;
        const energies: Frames = .{ .stream = stream, .len = s.frames, .range = s.range };
        while (s.column < a.table.columns.len) {
            if (cost.* > most_cost) return;
            const column = &a.table.columns[s.column];
            var over = s.column == a.table.time;
            if (!over) switch (Alignment.tryAnchor(column.values.items[0..s.rows], column.precision, energies, s.anchor, cost)) {
                .found => |al| {
                    a.by_energies = al;
                    a.energy_column = s.column;
                    a.search = null;
                    return;
                },
                .several => over = true,
                .none => {},
            };
            s.anchor += 1;
            if (over or s.anchor == Alignment.anchors) {
                s.anchor = 0;
                s.column += 1;
            }
        }
        a.search = null;
    }

    /// Call locked. How many rows the whole file would have.
    fn expectedRows(a: *const Attached) usize {
        if (a.state == .done or a.read == 0 or a.read >= a.size) return a.table.rows;
        const part = @as(f64, @floatFromInt(a.size)) / @as(f64, @floatFromInt(a.read));
        return @intFromFloat(@as(f64, @floatFromInt(a.table.rows)) * part);
    }

    /// Call locked. The pyramid of a column, up to date.
    pub fn pyramid(a: *Attached, column: usize) *const Pyramid {
        const p = &a.pyramids[column];
        p.update(a.gpa, a.table.columns[column].values.items, a.table.rewinds);
        return p;
    }

    fn readHeader(io: Io, gpa: Allocator, file: Io.File) !Table {
        const buf = try gpa.alloc(u8, chunk);
        defer gpa.free(buf);
        const got = try file.readPositionalAll(io, buf, 0);
        if (try firstRow(gpa, buf[0..got]) == .bad) return error.NotATable;
        return Table.init(gpa, headerOf(buf[0..got]) orelse return error.NotATable);
    }

    /// The value at `frame` of `frames`: that of the last row at or before it.
    pub fn valueAt(a: *Attached, column: usize, frame: f64, frames: usize) ?f64 {
        a.lock();
        defer a.unlock();
        const row = a.aligned(frames).rowAt(frame, a.table.rows) orelse return null;
        return a.table.columns[column].values.items[row];
    }

    /// Of a whole column.
    pub fn rangeOf(a: *Attached, column: usize) Range {
        a.lock();
        defer a.unlock();
        return a.pyramid(column).range(a.table.columns[column].values.items, 0, a.table.rows);
    }

    /// Of what is to be seen of a column.
    pub fn rangeIn(a: *Attached, column: usize, axis: Axis, frames: usize) Range {
        a.lock();
        defer a.unlock();
        const rows = axis.rows(a.aligned(frames), a.table.rows);
        return a.pyramid(column).range(a.table.columns[column].values.items, rows[0], rows[1]);
    }

    fn run(a: *Attached) Io.Cancelable!void {
        a.readAll() catch |e| {
            if (e == error.Canceled) return error.Canceled;
            a.lock();
            defer a.unlock();
            a.state = .{ .failed = e };
            return;
        };
        a.lock();
        defer a.unlock();
        a.state = if (a.table.rows == 0 and a.table.skipped > 0) .{ .failed = error.NotATable } else .done;
    }

    /// What PLUMED's other files say. It can take a while.
    fn findUnit(a: *Attached) !void {
        if (a.table.kind != .plumed) return;
        const found = try units.find(a.io, a.gpa, std.fs.path.dirname(a.path) orelse ".");
        a.lock();
        defer a.unlock();
        a.found = found;
    }

    /// Call locked.
    fn adoptUnit(a: *Attached) void {
        var found = a.found orelse return;
        a.found = null;
        a.energy = found.energy;
        a.length = found.length;
        if (a.labels.len > 0) a.gpa.free(a.labels);
        a.labels = found.labels;
        found.labels = &.{};
        // A time unit in the header is better than one found beside it.
        if (a.table.time != null and a.table.columns[a.table.time.?].unit != null) return;
        // Not if the user has said what it is meanwhile.
        if (a.unit.origin != .user) a.unit = found.time;
    }

    fn readAll(a: *Attached) !void {
        const io = a.io;
        try a.findUnit();
        var pending: std.ArrayList(u8) = .empty;
        defer pending.deinit(a.gpa);
        var pos: u64 = 0;
        var in_header = true;
        while (true) {
            try pending.ensureUnusedCapacity(a.gpa, chunk);
            const room = pending.unusedCapacitySlice()[0..chunk];
            const got = try a.file.readPositionalAll(io, room, pos);
            pending.items.len += got;
            pos += got;
            // Whole lines only; the rest waits for more.
            const end = if (std.mem.findScalarLast(u8, pending.items, '\n')) |i| i + 1 else 0;
            const base = pos - pending.items.len;
            var lines = std.mem.splitScalar(u8, pending.items[0..end -| 1], '\n');
            var more = end > 0;
            // A few at a time, so that the UI never waits long.
            while (more) {
                a.lock();
                defer a.unlock();
                for (0..200) |_| {
                    const line = lines.next() orelse {
                        more = false;
                        break;
                    };
                    a.read = base + (lines.index orelse end);
                    if (in_header) {
                        in_header = isBlank(line);
                        continue;
                    }
                    try a.table.add(line);
                }
            }
            if (got < chunk) {
                a.lock();
                defer a.unlock();
                a.read = pos;
                if (!in_header) a.table.addUnfinished(pending.items[end..]);
                return;
            }
            pending.replaceRangeAssumeCapacity(0, end, "");
            try io.checkCancel();
        }
    }
};

/// Values to go through per UI frame, for all sources together: about 2 ms in a release
/// build, so that a frame with 8 lanes of a million points still takes less than 16.
const most_cost = 200_000;

/// Look for evidence of where the rows of `sources` are among the frames of `stream`.
/// Call once per UI frame: there is more of it while they are being read.
pub fn resolve(sources: []const *Attached, stream: anytype) void {
    const frames = stream.frameCount();
    var cost: usize = 0;
    // The first that is surely in its place and has a clock.
    var leader: ?struct { source: *Attached, clock: Clock, at: Alignment } = null;
    for (sources) |a| {
        a.lock();
        defer a.unlock();
        a.adoptUnit();
        if (cost <= most_cost) a.compareEnergies(stream, &cost);
        const at = a.aligned(frames);
        if (leader != null or at.rule != .energies) continue;
        if (a.clock()) |c| leader = .{ .source = a, .clock = c, .at = at };
    }
    if (leader == null) for (sources) |a| {
        a.lock();
        defer a.unlock();
        const at = a.aligned(frames);
        if (leader != null or !at.confirmed) continue;
        if (a.clock()) |c| leader = .{ .source = a, .clock = c, .at = at };
    };
    for (sources) |a| {
        a.lock();
        defer a.unlock();
        a.by_clock = null;
        const l = leader orelse continue;
        if (l.source == a) continue;
        const own = a.clock() orelse continue;
        a.by_clock = .byClock(own, a.table.rows, l.clock, l.at, std.fs.path.basename(l.source.path));
    }
}

fn isBlank(line: []const u8) bool {
    return std.mem.trim(u8, line, " \t\r\n").len == 0;
}

/// The first line that isn't blank of a text file that starts like this.
fn headerOf(head: []const u8) ?[]const u8 {
    if (std.mem.findScalar(u8, head, 0) != null) return null;
    var lines = std.mem.splitScalar(u8, head, '\n');
    while (lines.next()) |line| {
        // One that isn't over yet isn't known.
        if (lines.peek() == null and head.len >= Attached.chunk) return null;
        if (!isBlank(line)) return line;
    }
    return null;
}

/// How sure it is that a file which starts like this is data.
pub const Likeness = enum { no, maybe, sure };

pub fn likeness(gpa: Allocator, head: []const u8) error{OutOfMemory}!Likeness {
    const header = headerOf(head) orelse return .no;
    var t = Table.init(gpa, header) catch |e| return if (e == error.OutOfMemory) error.OutOfMemory else .no;
    defer t.deinit();
    if (t.kind != .generic) return .sure;
    return if (try firstRow(gpa, head) == .good) .maybe else .no;
}

const FirstRow = enum { good, bad, none };

/// Whether numbers follow the words of a generic table's header; they are no
/// header otherwise. Of the others it isn't asked.
fn firstRow(gpa: Allocator, head: []const u8) error{OutOfMemory}!FirstRow {
    const header = headerOf(head) orelse return .none;
    var t = Table.init(gpa, header) catch |e| return if (e == error.OutOfMemory) error.OutOfMemory else .none;
    defer t.deinit();
    if (t.kind != .generic) return .none;
    const rest = head[@intFromPtr(header.ptr) - @intFromPtr(head.ptr) + header.len ..];
    var lines = std.mem.splitScalar(u8, rest, '\n');
    while (lines.next()) |line| {
        t.add(line) catch |e| return if (e == error.OutOfMemory) error.OutOfMemory else .none;
        if (t.rows > 0) return .good;
        if (t.skipped > 0) return .bad;
    }
    return .none;
}

const testing = std.testing;
const expect = testing.expect;
const expectEqual = testing.expectEqual;

const TestFile = struct {
    tmp: testing.TmpDir,
    buf: [128]u8 = undefined,

    fn init(text: []const u8) !TestFile {
        const tmp = testing.tmpDir(.{});
        try tmp.dir.writeFile(testing.io, .{ .sub_path = "data", .data = text });
        return .{ .tmp = tmp };
    }

    fn path(f: *TestFile) ![]const u8 {
        return std.fmt.bufPrint(&f.buf, ".zig-cache/tmp/{s}/data", .{&f.tmp.sub_path});
    }
};

fn settle(a: *Attached) !State {
    for (0..5000) |_| {
        a.lock();
        const state = a.state;
        a.unlock();
        if (state != .reading) return state;
        try testing.io.sleep(.fromMilliseconds(1), .awake);
    }
    return error.TestTimeout;
}

test "a long file is read whole, whatever its chunks cut through" {
    const gpa = testing.allocator;
    var text: Io.Writer.Allocating = .init(gpa);
    defer text.deinit();
    try text.writer.writeAll("\r\n#! FIELDS time cv metad.bias\r\n");
    const n = 30_000;
    for (0..n) |i| try text.writer.print(" {d}.000000 {d} 0.5\r\n", .{ i * 50, i });
    var f: TestFile = try .init(text.written());
    defer f.tmp.cleanup();
    const a = try Attached.start(testing.io, gpa, try f.path());
    defer a.deinit();
    try expectEqual(.done, try settle(a));
    try expectEqual(n, a.table.rows);
    try expectEqual(0, a.table.skipped);
    for (a.table.column("cv").?.values.items, 0..) |v, i| try expectEqual(@as(f64, @floatFromInt(i)), v);
    try expectEqual(@as(f64, n - 1), a.pyramid(1).range(a.table.columns[1].values.items, 0, n).hi);
    try expectEqual(10, a.aligned(10 * n).frames_per_row);
}

test "a file can be dropped while it is being read" {
    const gpa = testing.allocator;
    var text: Io.Writer.Allocating = .init(gpa);
    defer text.deinit();
    try text.writer.writeAll("a b\n");
    for (0..100_000) |i| try text.writer.print("{d} 1\n", .{i});
    var f: TestFile = try .init(text.written());
    defer f.tmp.cleanup();
    for (0..5) |_| (try Attached.start(testing.io, gpa, try f.path())).deinit();
}

test "files that aren't tables fail at once, or when no row is one" {
    const gpa = testing.allocator;
    for ([_][]const u8{ "", "1 2 3\n4 5 6\n", "a b\x00\n", "Some words here.\nAnd some more.\n" }) |text| {
        var f: TestFile = try .init(text);
        defer f.tmp.cleanup();
        try testing.expectError(error.NotATable, Attached.start(testing.io, gpa, try f.path()));
    }
    try testing.expectError(error.FileNotFound, Attached.start(testing.io, gpa, "no/such/file"));
    var later: TestFile = try .init("#! FIELDS time x\nnot a row\n");
    defer later.tmp.cleanup();
    const a = try Attached.start(testing.io, gpa, try later.path());
    defer a.deinit();
    try expectEqual(State{ .failed = error.NotATable }, try settle(a));
}

test "a file that fails halfway keeps its rows where they were" {
    const gpa = testing.allocator;
    var text: Io.Writer.Allocating = .init(gpa);
    defer text.deinit();
    try text.writer.writeAll("#! FIELDS time x\n");
    for (0..1000) |i| {
        if (i == 500) try text.writer.writeAll("#! FIELDS time y\n");
        try text.writer.print("{d:0>4} 1\n", .{i});
    }
    var f: TestFile = try .init(text.written());
    defer f.tmp.cleanup();
    const a = try Attached.start(testing.io, gpa, try f.path());
    defer a.deinit();
    try expectEqual(State{ .failed = error.FieldsChanged }, try settle(a));
    try expectEqual(500, a.table.rows);
    try expectEqual(1, a.aligned(1000).frames_per_row);
}

test "readings: the value at a frame, and the range in view with its last row" {
    var f: TestFile = try .init("a b\n0 5\n1 6\n2 -7\n3 nan\n4 100\n");
    defer f.tmp.cleanup();
    const a = try Attached.start(testing.io, testing.allocator, try f.path());
    defer a.deinit();
    _ = try settle(a);
    // 10 frames per row.
    try expectEqual(5, a.valueAt(1, 9.9, 41).?);
    try expectEqual(6, a.valueAt(1, 10, 41).?);
    try expectEqual(100, a.valueAt(1, 40, 41).?);
    try expectEqual(null, a.valueAt(1, -1, 41));
    try expectEqual(100, a.rangeIn(1, .{ .window = .{ .lo = 0, .hi = 40 }, .x0 = 0, .width = 1 }, 41).hi);
    try expectEqual(6, a.rangeIn(1, .{ .window = .{ .lo = 0, .hi = 39 }, .x0 = 0, .width = 1 }, 41).hi);
    // What holds at the left end is in view too.
    try expectEqual(6, a.rangeIn(1, .{ .window = .{ .lo = 15, .hi = 18 }, .x0 = 0, .width = 1 }, 41).hi);
    try expect(!a.rangeIn(1, .{ .window = .{ .lo = 31, .hi = 35 }, .x0 = 0, .width = 1 }, 41).known());
    try expectEqual(-7, a.rangeOf(1).lo);
}

test "something that isn't a file is refused" {
    const tmp_path = ".zig-cache/tmp";
    try testing.expectError(error.NotAFile, Attached.start(testing.io, testing.allocator, tmp_path));
    if (@import("builtin").os.tag != .windows) {
        try testing.expectError(error.NotAFile, Attached.start(testing.io, testing.allocator, "/dev/null"));
    }
}

test "other fields halfway end it, and what was read stays" {
    var f: TestFile = try .init("#! FIELDS time x\n0 1\n#! FIELDS time y\n1 2\n");
    defer f.tmp.cleanup();
    const a = try Attached.start(testing.io, testing.allocator, try f.path());
    defer a.deinit();
    try expectEqual(State{ .failed = error.FieldsChanged }, try settle(a));
    try expectEqual(1, a.table.rows);
}

test "only a header, and a header without a line break" {
    for ([_][]const u8{ "a b\n", "a b" }) |text| {
        var f: TestFile = try .init(text);
        defer f.tmp.cleanup();
        const a = try Attached.start(testing.io, testing.allocator, try f.path());
        defer a.deinit();
        try expectEqual(.done, try settle(a));
        try expectEqual(0, a.table.rows);
        try expectEqual(0, a.table.skipped);
    }
}

test "what looks like data" {
    const gpa = testing.allocator;
    const Case = struct { Likeness, []const u8 };
    for ([_]Case{
        .{ .sure, "#! FIELDS time x\n" },
        .{ .sure, "Time[ps] Etot[eV]\n" },
        .{ .maybe, "step,energy\n1,2\n" },
        .{ .no, "3\nwater\nO 0 0 0\n" },
        .{ .no, "#!/usr/bin/env python\n# coding: utf-8\nimport os\n" },
        .{ .no, "just words\n" },
        .{ .no, "- of Ulm\x00\x00" },
    }) |case| try expectEqual(case[0], try likeness(gpa, case[1]));
}

test "running out of memory while starting leaves nothing behind" {
    var f: TestFile = try .init("#! FIELDS time b\n1 2\n");
    defer f.tmp.cleanup();
    var fail_index: usize = 0;
    while (true) : (fail_index += 1) {
        var failing: testing.FailingAllocator = .init(testing.allocator, .{ .fail_index = fail_index });
        const a = Attached.start(testing.io, failing.allocator(), try f.path()) catch |e| {
            try expectEqual(error.OutOfMemory, e);
            continue;
        };
        const state = try settle(a);
        a.deinit();
        if (state == .done) break;
        try expectEqual(State{ .failed = error.OutOfMemory }, state);
    }
    try expect(fail_index > 3);
}

const TestStream = struct {
    frames: usize,
    scanned: usize,

    pub fn frameCount(s: *const TestStream) usize {
        return s.frames;
    }

    pub fn energiesScanned(s: *const TestStream) usize {
        return s.scanned;
    }

    pub fn energy(s: *const TestStream, i: usize) ?f64 {
        return if (i < s.scanned) testEnergy(i) else null;
    }

    fn testEnergy(i: usize) f64 {
        const x: f64 = @floatFromInt(i);
        return -50 + 3 * @sin(x * x * 0.37);
    }
};

/// As a run leaves them: a log every 10 frames of 5 fs, COLVAR likewise, HILLS every
/// 20 and from 100 fs on.
const TestRun = struct {
    tmp: testing.TmpDir,
    sources: [3]*Attached,

    fn init(unit_log: ?[]const u8) !TestRun {
        const io = testing.io;
        var tmp = testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var text: Io.Writer.Allocating = .init(testing.allocator);
        defer text.deinit();
        const w = &text.writer;
        try w.writeAll("Time[ps] Epot[eV]\n");
        for (0..99) |i| try w.print("{d:.4} {d:.4}\n", .{ 0.05 * @as(f64, @floatFromInt(i)), TestStream.testEnergy(10 * i) });
        try tmp.dir.writeFile(io, .{ .sub_path = "md.log", .data = text.written() });
        text.clearRetainingCapacity();
        try w.writeAll("#! FIELDS time cv\n");
        for (0..103) |i| try w.print("{d:.6} 0.5\n", .{50 * @as(f64, @floatFromInt(i))});
        try tmp.dir.writeFile(io, .{ .sub_path = "COLVAR", .data = text.written() });
        text.clearRetainingCapacity();
        try w.writeAll("#! FIELDS time height\n");
        for (1..52) |i| try w.print("{d} 1.5\n", .{99.99999999999999 * @as(f64, @floatFromInt(i))});
        try tmp.dir.writeFile(io, .{ .sub_path = "HILLS", .data = text.written() });
        if (unit_log) |l| try tmp.dir.writeFile(io, .{ .sub_path = "plumed.log", .data = l });
        var r: TestRun = .{ .tmp = tmp, .sources = undefined };
        var n: usize = 0;
        errdefer for (r.sources[0..n]) |a| a.deinit();
        for ([_][]const u8{ "COLVAR", "HILLS", "md.log" }) |name| {
            var buf: [64]u8 = undefined;
            r.sources[n] = try Attached.start(io, testing.allocator, try std.fmt.bufPrint(&buf, ".zig-cache/tmp/{s}/{s}", .{ &tmp.sub_path, name }));
            n += 1;
            _ = try settle(r.sources[n - 1]);
        }
        return r;
    }

    fn deinit(r: *TestRun) void {
        for (r.sources) |a| a.deinit();
        r.tmp.cleanup();
    }
};

const fs_log = "PLUMED: Action UNITS\nPLUMED:   time: fs = 0.001 ps\n";

test "a run's log is aligned by energies, and the rest by its clock" {
    var r: TestRun = try .init(fs_log);
    defer r.deinit();
    var stream: TestStream = .{ .frames = 1000, .scanned = 0 };
    resolve(&r.sources, &stream);
    for (r.sources) |a| try expect(a.aligned(1000).isGuess());
    // More frames are scanned: guesses are replaced, but not confirmed ones.
    r.sources[0].confirm(1000);
    stream.scanned = 400;
    resolve(&r.sources, &stream);
    try expectEqual(.energies, r.sources[2].aligned(1000).rule);
    try expectEqual(10, r.sources[2].aligned(1000).frames_per_row);
    try expect(r.sources[0].aligned(1000).isGuess());
    r.sources[0].alignment = null;
    try expectEqual(.clock, r.sources[0].aligned(1000).rule);
    try expectEqual(10, r.sources[0].aligned(1000).frames_per_row);
    const hills = r.sources[1].aligned(1000);
    try expectEqual(20, hills.offset);
    try expectEqual(20, hills.frames_per_row);
    stream.scanned = 1000;
    resolve(&r.sources, &stream);
    try expectEqual(64, r.sources[2].aligned(1000).matched);
    // By hand, and back to the proposal.
    r.sources[1].alignment = .{ .rule = .user, .offset = 5, .frames_per_row = 3 };
    resolve(&r.sources, &stream);
    try expectEqual(5, r.sources[1].aligned(1000).offset);
    r.sources[1].alignment = null;
    try expectEqual(hills, r.sources[1].aligned(1000));
    // Without the log there is no clock.
    resolve(r.sources[0..2], &stream);
    try expect(r.sources[0].aligned(1000).isGuess());
    // Unless the user has set one by hand, which confirms it.
    r.sources[0].alignment = .byHand(0, 10);
    resolve(r.sources[0..2], &stream);
    try expectEqual(.clock, r.sources[1].aligned(1000).rule);
    try expectEqual(20, r.sources[1].aligned(1000).offset);
}

test "an unknown time unit isn't used until the user says what it is" {
    var r: TestRun = try .init(null);
    defer r.deinit();
    var stream: TestStream = .{ .frames = 1000, .scanned = 1000 };
    resolve(&r.sources, &stream);
    try expectEqual(.energies, r.sources[2].aligned(1000).rule);
    try expectEqual(.header, r.sources[2].unit.origin);
    for (r.sources[0..2]) |a| {
        try expectEqual(null, a.unit.unit);
        try expect(a.unit.problem.len > 0);
        try expect(a.aligned(1000).isGuess());
        try expect(a.valueAt(1, 500, 1000) != null);
        a.unit = .{ .unit = .fs, .origin = .user };
    }
    resolve(&r.sources, &stream);
    for (r.sources[0..2]) |a| try expectEqual(.clock, a.aligned(1000).rule);
}

test "a preferred rule keeps up with the evidence, and gives way to the proposal" {
    var r: TestRun = try .init(fs_log);
    defer r.deinit();
    var stream: TestStream = .{ .frames = 1000, .scanned = 200 };
    resolve(&r.sources, &stream);
    const log = r.sources[2];
    log.prefer(.energies);
    const before = log.aligned(1000).matched;
    stream.scanned = 1000;
    resolve(&r.sources, &stream);
    try expect(log.aligned(1000).matched > before and !log.aligned(1000).confirmed);
    log.prefer(.equal_spans);
    try expectEqual(.equal_spans, log.aligned(1000).rule);
    log.unset();
    try expectEqual(.energies, log.aligned(1000).rule);
    // While or after reading a part, guesses are for the whole file.
    r.sources[0].prefer(.equal_spans);
    r.sources[0].state = .{ .failed = error.FieldsChanged };
    r.sources[0].read = r.sources[0].size / 4;
    try testing.expectApproxEqAbs(999.0 / 411.0, r.sources[0].aligned(1000).frames_per_row, 0.1);
}

test "energies that turn out not to match are given up" {
    var r: TestRun = try .init(fs_log);
    defer r.deinit();
    var stream: TestStream = .{ .frames = 1000, .scanned = 200 };
    resolve(&r.sources, &stream);
    const log = r.sources[2];
    try expectEqual(.energies, log.aligned(1000).rule);
    for (log.table.columns[1].values.items[50..]) |*v| v.* += 1;
    stream.scanned = 1000;
    for (0..50) |_| resolve(&r.sources, &stream);
    try expect(log.aligned(1000).isGuess());
    try expect(r.sources[0].aligned(1000).isGuess());
    // A restart takes rows away, also during a search.
    log.search = .{ .rows = 99, .frames = 1000, .range = .{ .lo = -60, .hi = -40 } };
    for (log.table.columns) |*column| column.values.items.len = 40;
    log.table.rows = 40;
    for (0..50) |_| resolve(&r.sources, &stream);
    try expectEqual(.energies, log.aligned(1000).rule);
}

test "how far data reaches past the trajectory, and no further if set by hand" {
    var r: TestRun = try .init(null);
    defer r.deinit();
    const a = r.sources[0];
    a.alignment = .{ .rule = .clock, .offset = -20.5, .frames_per_row = 1 };
    try expectEqual([2]f64{ 20.5, 0 }, a.reach(100));
    a.alignment = .{ .rule = .clock, .offset = 0, .frames_per_row = 10 };
    try expectEqual([2]f64{ 0, 921 }, a.reach(100));
    a.alignment = .byHand(0, 1e6);
    try expectEqual([2]f64{ 0, 100 }, a.reach(100));
    a.state = .reading;
    try expectEqual([2]f64{ 0, 0 }, a.reach(100));
    a.state = .done;
}

test "the unit of a generic table's time is its header's, if that is one" {
    for ([_][]const u8{ "time[fortnight] x\n1 2\n", "time x\n1 2\n" }, [_][]const u8{ "its header's isn't one", "its header doesn't say" }) |text, problem| {
        var f: TestFile = try .init(text);
        defer f.tmp.cleanup();
        const a = try Attached.start(testing.io, testing.allocator, try f.path());
        defer a.deinit();
        try expectEqual(null, a.unit.unit);
        try testing.expectEqualStrings(problem, a.unit.problem);
    }
}

test "a time is an axis once its unit is known, and a column once it is read" {
    var r: TestRun = try .init(null);
    defer r.deinit();
    const a = r.sources[0];
    try expectEqual(.no_unit, a.refusal(0, 1000).?);
    try expectEqual(.no_unit, (try a.coordinate(testing.allocator, 0, 1000)).refused);
    try expectEqual(null, a.unitOf(0));
    a.unit = .{ .unit = .fs, .origin = .user };
    try expectEqual(null, a.refusal(0, 1000));
    try testing.expectEqualStrings("fs", a.unitOf(0).?);
    try expectEqual(.constant, a.refusal(1, 1000).?);
    a.state = .reading;
    try expectEqual(.reading, a.refusal(0, 1000).?);
    a.state = .done;
    a.alignment = .byHand(0, 10);
    var c = (try a.coordinate(testing.allocator, 0, 1000)).ok;
    defer c.deinit(testing.allocator);
    try testing.expectApproxEqAbs(95, c.valueOf(c.place(19).?), 1e-9);
}

test "PLUMED COLVAR distance and angle columns inherit units from plumed.dat" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{
        .sub_path = "plumed.dat",
        .data =
        \\UNITS LENGTH=A TIME=fs ENERGY=kcal/mol
        \\d1: DISTANCE ATOMS=1,2
        \\ang: ANGLE ATOMS=1,2,3
        \\cn: COORDINATION GROUPA=1 GROUPB=2 R_0=2.5
        \\
        ,
    });
    try tmp.dir.writeFile(testing.io, .{
        .sub_path = "COLVAR",
        .data = "#! FIELDS time d1 ang cn metad.bias\n0 2.5 1.57 1.0 0.5\n1 2.6 1.58 1.1 0.6\n",
    });
    var buf: [128]u8 = undefined;
    const p = try std.fmt.bufPrint(&buf, ".zig-cache/tmp/{s}/COLVAR", .{&tmp.sub_path});
    const a = try Attached.start(testing.io, testing.allocator, p);
    defer a.deinit();
    while (true) {
        a.lock();
        const done = a.state != .reading;
        a.unlock();
        if (done) break;
        try testing.io.sleep(.fromMilliseconds(1), .awake);
    }
    a.lock();
    defer a.unlock();
    a.adoptUnit();
    try testing.expectEqualStrings("fs", a.unitOf(0).?);
    try testing.expectEqualStrings("Å", a.unitOf(1).?);
    try testing.expectEqualStrings("rad", a.unitOf(2).?);
    try expectEqual(null, a.unitOf(3));
    try testing.expectEqualStrings("kcal/mol", a.unitOf(4).?);
}
