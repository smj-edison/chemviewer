//! XYZ and extended-XYZ reader.
//!
//! Small files are parsed whole (`parseAll`). Large files are opened as an
//! `Indexed` source: one streaming pass records each frame's byte offset, and
//! frames are parsed on demand with positional reads.
const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const text = @import("text.zig");
const structure = @import("../core/structure.zig");
const elements = @import("../core/elements.zig");
const Frame = structure.Frame;
const Vec3 = @import("../core/math.zig").Vec3;

pub const Error = error{ InvalidXyz, OutOfMemory };

pub const Parsed = struct { frame: Frame, end: usize };

/// Parse one frame starting at the beginning of `buf`. Returns null at EOF
/// (only whitespace remaining).
pub fn parseFrame(gpa: Allocator, buf: []const u8) Error!?Parsed {
    var lines = text.Lines.init(buf);
    const count_line = while (lines.next()) |l| {
        if (!text.isBlank(l)) break l;
    } else return null;
    var count_tok = text.tokens(count_line);
    const n = std.fmt.parseInt(usize, count_tok.next().?, 10) catch return error.InvalidXyz;
    const comment = lines.next() orelse return error.InvalidXyz;

    var frame = try Frame.init(gpa, n);
    errdefer frame.deinit(gpa);
    for (0..n) |i| {
        const line = lines.next() orelse return error.InvalidXyz;
        var it = text.tokens(line);
        const label = it.next() orelse return error.InvalidXyz;
        frame.numbers[i] = elements.parseLabel(label) orelse 0;
        frame.positions[i] = text.parseVec3(&it) catch return error.InvalidXyz;
    }
    const meta = parseComment(comment);
    frame.cell = meta.cell;
    frame.energy = meta.energy;
    const trimmed = std.mem.trim(u8, comment, " \t");
    if (trimmed.len > 0) frame.comment = try gpa.dupe(u8, trimmed);
    return .{ .frame = frame, .end = lines.pos };
}

pub fn parseAll(gpa: Allocator, buf: []const u8) Error![]Frame {
    var frames: std.ArrayList(Frame) = .empty;
    errdefer {
        for (frames.items) |*f| f.deinit(gpa);
        frames.deinit(gpa);
    }
    var pos: usize = 0;
    while (try parseFrame(gpa, buf[pos..])) |p| {
        try frames.append(gpa, p.frame);
        pos += p.end;
    }
    return frames.toOwnedSlice(gpa);
}

/// Lenient parse for pasted text: proper (multi-frame) XYZ if possible,
/// otherwise every line that looks like `Label x y z [...]` as one frame
/// (e.g. a coordinate block copied out of a Gaussian/ORCA input or a paper).
pub fn parseLoose(gpa: Allocator, buf: []const u8) Error![]Frame {
    if (parseAll(gpa, buf)) |frames| {
        if (frames.len > 0) return frames;
        gpa.free(frames);
    } else |e| switch (e) {
        error.OutOfMemory => return e,
        error.InvalidXyz => {},
    }
    var b: structure.FrameBuilder = .{};
    defer b.deinit(gpa);
    var lines = text.Lines.init(buf);
    while (lines.next()) |l| {
        var it = text.tokens(l);
        const label = it.next() orelse continue;
        const z = elements.parseLabel(label) orelse continue;
        // Gaussian freeze flags ("C 0 x y z") have 4 numbers after the label.
        var nums: [4]f64 = undefined;
        var n: usize = 0;
        while (it.next()) |tok| {
            if (n == nums.len) break;
            nums[n] = text.parseFloat(tok) catch break;
            n += 1;
        }
        const xyz = switch (n) {
            3 => nums[0..3],
            4 => nums[1..4],
            else => continue,
        };
        try b.append(gpa, z, .{ @floatCast(xyz[0]), @floatCast(xyz[1]), @floatCast(xyz[2]) });
    }
    if (b.len() == 0) return error.InvalidXyz;
    const frames = try gpa.alloc(Frame, 1);
    errdefer gpa.free(frames);
    frames[0] = try b.finish(gpa);
    return frames;
}

/// Atom indices (0-based in, 1-based out) compressed into ranges:
/// {0,1,2,6,8,9,10,11} -> "1-3,7,9-12". Used in copy/paste metadata.
pub fn writeAtomRanges(w: *Io.Writer, atoms: []const u32) Io.Writer.Error!void {
    var i: usize = 0;
    while (i < atoms.len) {
        var j = i;
        while (j + 1 < atoms.len and atoms[j + 1] == atoms[j] + 1) j += 1;
        if (i > 0) try w.writeByte(',');
        if (j > i + 1) {
            try w.print("{d}-{d}", .{ atoms[i] + 1, atoms[j] + 1 });
        } else if (j == i + 1) {
            try w.print("{d},{d}", .{ atoms[i] + 1, atoms[j] + 1 });
        } else try w.print("{d}", .{atoms[i] + 1});
        i = j + 1;
    }
}

/// Write one frame as XYZ (extended-XYZ Lattice/energy keys when present).
pub fn write(w: *Io.Writer, frame: Frame) Io.Writer.Error!void {
    try w.print("{d}\n", .{frame.len()});
    if (frame.cell) |cell| {
        try w.print("Lattice=\"", .{});
        for (cell, 0..) |v, i| {
            if (i > 0) try w.writeByte(' ');
            try w.print("{d:.8} {d:.8} {d:.8}", .{ v[0], v[1], v[2] });
        }
        try w.print("\" Properties=species:S:1:pos:R:3 ", .{});
    }
    if (frame.energy) |e| try w.print("energy={d} ", .{e});
    // Keep the comment on one line.
    for (frame.comment) |ch| try w.writeByte(if (ch == '\n' or ch == '\r') ' ' else ch);
    try w.writeByte('\n');
    for (frame.positions, frame.numbers) |p, z| {
        try w.print("{s:<2} {d:>15.8} {d:>15.8} {d:>15.8}\n", .{ elements.symbol(z), p[0], p[1], p[2] });
    }
}

pub const CommentMeta = struct { cell: ?[3]Vec3 = null, energy: ?f64 = null };

/// Extract metadata from the comment line. Understands extended-XYZ
/// `Lattice="..."` and `energy=...`, and ORCA trajectory comments
/// (`... E -76.123`).
pub fn parseComment(comment: []const u8) CommentMeta {
    var meta: CommentMeta = .{};
    if (findKey(comment, "lattice=")) |rest| {
        const inner = if (rest.len > 0 and rest[0] == '"')
            rest[1..(std.mem.indexOfScalarPos(u8, rest, 1, '"') orelse rest.len)]
        else
            rest;
        var it = text.tokens(inner);
        var cell: [3]Vec3 = undefined;
        var ok = true;
        for (0..3) |r| {
            cell[r] = text.parseVec3(&it) catch {
                ok = false;
                break;
            };
        }
        if (ok) meta.cell = cell;
    }
    if (findKey(comment, "energy=")) |rest| {
        var it = text.tokens(rest);
        if (it.next()) |tok| meta.energy = text.parseFloat(std.mem.trim(u8, tok, "\"")) catch null;
    } else {
        // ORCA: "Coordinates from ORCA-job foo E -76.329"
        var it = text.tokens(comment);
        while (it.next()) |tok| {
            if (std.mem.eql(u8, tok, "E")) {
                if (it.next()) |v| meta.energy = text.parseFloat(v) catch null;
                break;
            }
        }
    }
    return meta;
}

/// The comment without the energy that `parseComment` finds in it, which
/// doesn't describe an edited geometry. Owned by the caller.
pub fn withoutEnergy(gpa: Allocator, comment: []const u8) ![]u8 {
    var rest: std.ArrayList(u8) = .empty;
    errdefer rest.deinit(gpa);
    try rest.appendSlice(gpa, comment);
    while (parseComment(rest.items).energy != null) {
        const span = energySpan(rest.items) orelse break;
        rest.replaceRangeAssumeCapacity(span[0], span[1] - span[0], "");
    }
    return rest.toOwnedSlice(gpa);
}

/// What a comment says of its frame, for people: without the energy and the extended
/// XYZ keys (`Lattice=`, `Properties=`, `pbc=`), blanks made single. In `buf`, cut to
/// its length.
pub fn titleOf(buf: []u8, comment: []const u8) []const u8 {
    // Taken out of all of it first, then cut: the keys may come before the title.
    var work: [4096]u8 = undefined;
    var len: usize = @min(comment.len, work.len);
    @memcpy(work[0..len], comment[0..len]);
    while (parseComment(work[0..len]).energy != null) {
        const span = energySpan(work[0..len]) orelse break;
        std.mem.copyForwards(u8, work[span[0]..], work[span[1]..len]);
        len -= span[1] - span[0];
    }
    const s = work[0..len];
    var w: std.Io.Writer = .fixed(buf);
    var i: usize = 0;
    while (true) {
        while (i < len and (s[i] == ' ' or s[i] == '\t')) i += 1;
        const start = i;
        var quoted = false;
        while (i < len and (quoted or (s[i] != ' ' and s[i] != '\t'))) : (i += 1) {
            if (s[i] == '"') quoted = !quoted;
        }
        if (i == start) break;
        const tok = s[start..i];
        if (isExtendedKey(tok)) continue;
        if (w.end > 0) w.writeByte(' ') catch break;
        // As much as fits.
        const room = buf.len - w.end;
        w.writeAll(tok[0..@min(tok.len, room)]) catch break;
        if (tok.len > room) break;
    }
    return w.buffered();
}

fn isExtendedKey(tok: []const u8) bool {
    const eq = std.mem.findScalar(u8, tok, '=') orelse return false;
    for ([_][]const u8{ "lattice", "properties", "pbc" }) |key| {
        if (std.ascii.eqlIgnoreCase(tok[0..eq], key)) return true;
    }
    return false;
}

test "a frame's title is its comment without what is shown elsewhere" {
    var buf: [64]u8 = undefined;
    const Case = struct { []const u8, []const u8 };
    for ([_]Case{
        .{ "water energy=-76.4", "water" },
        .{ "Lattice=\"1 0 0 0 1 0 0 0 1\" Properties=species:S:1:pos:R:3 energy=-5 step 12", "step 12" },
        .{ "  IRC   point 3  pbc=\"T T T\"", "IRC point 3" },
        .{ "Coordinates from ORCA-job foo E -76.329", "Coordinates from ORCA-job foo" },
        .{ "energy=-5", "" },
        .{ "", "" },
    }) |case| try std.testing.expectEqualStrings(case[1], titleOf(&buf, case[0]));
    // Cut to the buffer.
    var small: [4]u8 = undefined;
    try std.testing.expectEqualStrings("long", titleOf(&small, "longer title"));
}

/// The title of frame `index` of an indexed file, from its comment line alone.
pub fn loadTitle(x: *const Indexed, io: Io, buf: []u8, index: usize) ![]const u8 {
    var line: [4096]u8 = undefined;
    const start = x.offsets[index];
    const len: usize = @intCast(@min(line.len, x.offsets[index + 1] - start));
    const got = try x.file.readPositionalAll(io, line[0..len], start);
    var lines = text.Lines.init(line[0..got]);
    while (lines.next()) |l| if (!text.isBlank(l)) break; // count line
    return titleOf(buf, std.mem.trim(u8, lines.next() orelse return "", " \t\r"));
}

/// Where the energy that `parseComment` finds is, with the blanks after it, or
/// before it if it is last.
fn energySpan(comment: []const u8) ?[2]usize {
    const blank = " \t";
    var start: usize = undefined;
    var end: usize = undefined;
    if (findKey(comment, "energy=")) |rest| {
        start = comment.len - rest.len - "energy=".len;
        end = std.mem.findAnyPos(u8, comment, comment.len - rest.len, blank) orelse comment.len;
    } else {
        var it = std.mem.tokenizeAny(u8, comment, blank);
        while (it.next()) |tok| {
            if (std.mem.eql(u8, tok, "E")) break;
        } else return null;
        start = it.index - 1;
        _ = it.next() orelse return null;
        end = it.index;
    }
    while (end < comment.len and (comment[end] == ' ' or comment[end] == '\t')) end += 1;
    if (end == comment.len) start = std.mem.trimEnd(u8, comment[0..start], blank).len;
    return .{ start, end };
}

fn findKey(s: []const u8, key: []const u8) ?[]const u8 {
    var i: usize = 0;
    while (i + key.len <= s.len) : (i += 1) {
        if (std.ascii.eqlIgnoreCase(s[i..][0..key.len], key)) {
            if (i == 0 or s[i - 1] == ' ' or s[i - 1] == '\t') return s[i + key.len ..];
        }
    }
    return null;
}

test "an energy is taken out of a comment, and nothing else is" {
    const gpa = std.testing.allocator;
    const Case = struct { []const u8, []const u8 };
    for ([_]Case{
        .{ "energy=-5", "" },
        .{ "water Energy=\"-76.4\" step=3", "water step=3" },
        .{ "energy=-5 energy=-5 x", "x" },
        .{ "Lattice=\"1 0 0 0 1 0 0 0 1\" energy=-5 pbc=\"T T T\"", "Lattice=\"1 0 0 0 1 0 0 0 1\" pbc=\"T T T\"" },
        .{ "Coordinates from ORCA-job foo E -76.329", "Coordinates from ORCA-job foo" },
        .{ "vitamin E and free_energy=3  kept", "vitamin E and free_energy=3  kept" },
        .{ "", "" },
    }) |case| {
        const got = try withoutEnergy(gpa, case[0]);
        defer gpa.free(got);
        try std.testing.expectEqualStrings(case[1], got);
        try std.testing.expectEqual(null, parseComment(got).energy);
    }
}

/// Random-access XYZ reader. Keeps the file open and only an offset table in memory.
pub const Indexed = struct {
    file: Io.File,
    /// Frame `i` occupies bytes `offsets[i]..offsets[i+1]`.
    offsets: []u64,

    pub fn open(io: Io, gpa: Allocator, file: Io.File) !Indexed {
        var offsets: std.ArrayList(u64) = .empty;
        errdefer offsets.deinit(gpa);

        var buf: [1 << 16]u8 = undefined;
        var fr = file.reader(io, &buf);
        const r = &fr.interface;
        var pos: u64 = 0;
        scan: while (true) {
            // Count line (skip blank lines between frames).
            const frame_start = pos;
            const count_line = while (true) {
                const line = (r.takeDelimiter('\n') catch |e| switch (e) {
                    error.StreamTooLong => return error.InvalidXyz,
                    else => return fr.err orelse e,
                }) orelse break :scan;
                pos += line.len + 1;
                if (!text.isBlank(line)) break line;
            };
            var it = text.tokens(count_line);
            const n = std.fmt.parseInt(u64, it.next().?, 10) catch return error.InvalidXyz;
            // Comment + n atom lines.
            for (0..n + 1) |i| {
                const skipped = r.discardDelimiterInclusive('\n') catch |e| switch (e) {
                    // Last line of the file without a trailing newline.
                    error.EndOfStream => if (i == n) {
                        try offsets.append(gpa, frame_start);
                        break :scan;
                    } else return error.InvalidXyz,
                    else => return fr.err orelse e,
                };
                pos += skipped;
            }
            try offsets.append(gpa, frame_start);
        }
        try offsets.append(gpa, @max(pos, try file.length(io)));
        return .{ .file = file, .offsets = try offsets.toOwnedSlice(gpa) };
    }

    pub fn deinit(x: *Indexed, io: Io, gpa: Allocator) void {
        gpa.free(x.offsets);
        x.file.close(io);
    }

    pub fn frameCount(x: *const Indexed) usize {
        return x.offsets.len - 1;
    }

    /// Energy from the comment line only. Thread-safe.
    pub fn loadEnergy(x: *const Indexed, io: Io, gpa: Allocator, index: usize) !?f64 {
        _ = gpa;
        var buf: [4096]u8 = undefined;
        const start = x.offsets[index];
        const len: usize = @intCast(@min(buf.len, x.offsets[index + 1] - start));
        const got = try x.file.readPositionalAll(io, buf[0..len], start);
        var lines = text.Lines.init(buf[0..got]);
        while (lines.next()) |l| if (!text.isBlank(l)) break; // count line
        return parseComment(lines.next() orelse return null).energy;
    }

    /// Thread-safe: uses positional reads only.
    pub fn loadFrame(x: *const Indexed, io: Io, gpa: Allocator, index: usize) !Frame {
        const start = x.offsets[index];
        const len: usize = @intCast(x.offsets[index + 1] - start);
        const buf = try gpa.alloc(u8, len);
        defer gpa.free(buf);
        const got = try x.file.readPositionalAll(io, buf, start);
        const parsed = try parseFrame(gpa, buf[0..got]) orelse return error.InvalidXyz;
        return parsed.frame;
    }

    /// Read only the positions of `atoms` (0-based indices) in frame `index`
    /// without parsing or allocating the rest of the frame. Thread-safe.
    pub fn loadAtomPositions(x: *const Indexed, io: Io, gpa: Allocator, index: usize, atoms: []const u32, out: []Vec3) !void {
        std.debug.assert(atoms.len == out.len);
        const start = x.offsets[index];
        const len: usize = @intCast(x.offsets[index + 1] - start);
        var stack_buf: [16384]u8 = undefined;
        const heap_buf: ?[]u8 = if (len > stack_buf.len) try gpa.alloc(u8, len) else null;
        defer if (heap_buf) |b| gpa.free(b);
        const buf = if (heap_buf) |b| b else stack_buf[0..len];
        const got = try x.file.readPositionalAll(io, buf, start);
        const slice = buf[0..got];

        var lines = text.Lines.init(slice);
        const count_line = while (lines.next()) |l| {
            if (!text.isBlank(l)) break l;
        } else return error.InvalidXyz;
        var count_tok = text.tokens(count_line);
        const n = std.fmt.parseInt(usize, count_tok.next() orelse return error.InvalidXyz, 10) catch return error.InvalidXyz;
        _ = lines.next() orelse return error.InvalidXyz; // comment line

        if (atoms.len == 0) return;
        var max_atom: usize = 0;
        for (atoms) |a| {
            if (a >= n) return error.AtomOutOfRange;
            max_atom = @max(max_atom, a);
        }

        var pos = lines.pos;
        var row: usize = 0;
        while (row <= max_atom) : (row += 1) {
            if (pos >= slice.len) return error.InvalidXyz;
            const nl = std.mem.indexOfScalarPos(u8, slice, pos, '\n') orelse slice.len;
            const line = slice[pos..nl];
            pos = if (nl < slice.len) nl + 1 else slice.len;
            var needed = false;
            for (atoms) |a| if (a == row) {
                needed = true;
                break;
            };
            if (!needed) continue;
            const clean = if (line.len > 0 and line[line.len - 1] == '\r') line[0 .. line.len - 1] else line;
            var it = text.tokens(clean);
            _ = it.next() orelse return error.InvalidXyz; // element symbol
            const p = text.parseVec3(&it) catch return error.InvalidXyz;
            for (atoms, out) |a, *dst| if (a == row) {
                dst.* = p;
            };
        }
    }
};

test "parse multi-frame xyz" {
    const gpa = std.testing.allocator;
    const src =
        \\3
        \\water energy=-76.4
        \\O 0 0 0
        \\H 0.76 0.58 0
        \\H -0.76 0.58 0
        \\
        \\2
        \\Lattice="10 0 0 0 10 0 0 0 10" Properties=species:S:1:pos:R:3
        \\6 0 0 0
        \\8 1.2 0 0
        \\
    ;
    const frames = try parseAll(gpa, src);
    defer {
        for (frames) |*f| f.deinit(gpa);
        gpa.free(frames);
    }
    try std.testing.expectEqual(@as(usize, 2), frames.len);
    try std.testing.expectEqual(@as(u8, 8), frames[0].numbers[0]);
    try std.testing.expectApproxEqAbs(@as(f64, -76.4), frames[0].energy.?, 1e-9);
    try std.testing.expectEqual(@as(u8, 6), frames[1].numbers[0]);
    try std.testing.expectApproxEqAbs(@as(f32, 10), frames[1].cell.?[2][2], 1e-6);
}

test "write then read back" {
    const gpa = std.testing.allocator;
    var f = try Frame.init(gpa, 2);
    defer f.deinit(gpa);
    f.positions[0] = .{ 0, 0, 0.1173 };
    f.positions[1] = .{ -1.25, 0.7572, -0.4692 };
    f.numbers[0] = 8;
    f.numbers[1] = 17;
    f.cell = .{ .{ 10, 0, 0 }, .{ 0, 10, 0 }, .{ 0, 0, 10 } };
    f.energy = -76.5;
    var buf: [1024]u8 = undefined;
    var w: Io.Writer = .fixed(&buf);
    try write(&w, f);
    const frames = try parseAll(gpa, w.buffered());
    defer {
        for (frames) |*g| g.deinit(gpa);
        gpa.free(frames);
    }
    try std.testing.expectEqualSlices(u8, f.numbers, frames[0].numbers);
    try std.testing.expectApproxEqAbs(@as(f32, -1.25), frames[0].positions[1][0], 1e-6);
    try std.testing.expectApproxEqAbs(@as(f64, -76.5), frames[0].energy.?, 1e-9);
    try std.testing.expectApproxEqAbs(@as(f32, 10), frames[0].cell.?[1][1], 1e-6);
}

test "atom ranges" {
    var buf: [64]u8 = undefined;
    var w: Io.Writer = .fixed(&buf);
    try writeAtomRanges(&w, &.{ 0, 1, 2, 6, 8, 9, 10, 11, 20, 21, 5 });
    try std.testing.expectEqualStrings("1-3,7,9-12,21,22,6", w.buffered());
}

test "loose parse of bare coordinates" {
    const gpa = std.testing.allocator;
    const src =
        \\ C                 -0.49367557    0.04662441   -0.28549818
        \\ some prose line that should be ignored
        \\ H   0   0.5 0.6 0.7
        \\Au 2.36 -0.27 -0.0076
        \\
    ;
    const frames = try parseLoose(gpa, src);
    defer {
        for (frames) |*f| f.deinit(gpa);
        gpa.free(frames);
    }
    try std.testing.expectEqual(@as(usize, 1), frames.len);
    try std.testing.expectEqualSlices(u8, &.{ 6, 1, 79 }, frames[0].numbers);
    try std.testing.expectApproxEqAbs(@as(f32, 0.6), frames[0].positions[1][1], 1e-6);
    try std.testing.expectError(error.InvalidXyz, parseLoose(gpa, "hello world\n"));
}

test "orca trajectory comment" {
    const m = parseComment("Coordinates from ORCA-job input E -76.329871");
    try std.testing.expectApproxEqAbs(@as(f64, -76.329871), m.energy.?, 1e-9);
}

test "Indexed.loadAtomPositions matches loadFrame and catches out-of-range" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const data =
        \\3
        \\f0 energy=-1.0
        \\O 0.1 0.2 0.3
        \\H 1.1 1.2 1.3
        \\H 2.1 2.2 2.3
        \\3
        \\f1 energy=-2.0
        \\O 3.1 3.2 3.3
        \\H 4.1 4.2 4.3
        \\H 5.1 5.2 5.3
        \\
    ;
    try tmp.dir.writeFile(io, .{ .sub_path = "pos.xyz", .data = data });
    const file = try tmp.dir.openFile(io, "pos.xyz", .{});
    var idx = try Indexed.open(io, gpa, file);
    defer idx.deinit(io, gpa);

    var full = try idx.loadFrame(io, gpa, 1);
    defer full.deinit(gpa);

    var out: [3]Vec3 = undefined;
    try idx.loadAtomPositions(io, gpa, 1, &.{ 2, 0, 2 }, &out);
    try std.testing.expectEqual(full.positions[2], out[0]);
    try std.testing.expectEqual(full.positions[0], out[1]);
    try std.testing.expectEqual(full.positions[2], out[2]);

    var oob: [1]Vec3 = undefined;
    try std.testing.expectError(error.AtomOutOfRange, idx.loadAtomPositions(io, gpa, 1, &.{3}, &oob));
}
