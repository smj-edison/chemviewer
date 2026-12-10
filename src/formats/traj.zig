//! ASE trajectory (.traj, ULM format v1-3) random-access reader.
//!
//! Layout (see ase/io/ulm.py):
//!   0   magic "- of Ulm" (or legacy "AFFormat")
//!   8   tag, 16 bytes ("ASE-Trajectory  ")
//!   24  version, nitems, offsets_pos   (3 × int64 LE)
//!   offsets_pos: nitems × int64, file offset of each item
//!   item: int64 length + JSON. Arrays stored in the file appear as
//!         "key.": {"ndarray": [shape, dtype, file_offset]}.
//!
//! ASE writes `numbers`, `pbc` and `cell` in frame 0 and only repeats them
//! when they change, so later frames inherit from the last frame that had them.
//! Opening is O(nitems) (just the offset table); each frame costs one small
//! JSON read plus one positional read of the positions array.
const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const structure = @import("../core/structure.zig");
const Frame = structure.Frame;
const Vec3 = @import("../core/math.zig").Vec3;
const json = std.json;

pub const Error = error{ InvalidTraj, UnsupportedDtype };

pub const Traj = struct {
    file: Io.File,
    offsets: []u64,
    /// Atomic numbers from frame 0, used when a frame doesn't carry its own.
    numbers: []u8,
    cell: ?[3]Vec3,
    pbc: ?[3]bool = null,

    pub fn open(io: Io, gpa: Allocator, file: Io.File) !Traj {
        var header: [48]u8 = undefined;
        if (try file.readPositionalAll(io, &header, 0) != header.len) return error.InvalidTraj;
        if (!std.mem.eql(u8, header[0..8], "- of Ulm") and !std.mem.eql(u8, header[0..8], "AFFormat"))
            return error.InvalidTraj;
        const nitems = std.mem.readInt(i64, header[32..40], .little);
        const pos0 = std.mem.readInt(i64, header[40..48], .little);
        if (nitems < 0 or pos0 < 0) return error.InvalidTraj;

        const n: usize = @intCast(nitems);
        const raw = try gpa.alloc(u8, n * 8);
        defer gpa.free(raw);
        if (try file.readPositionalAll(io, raw, @intCast(pos0)) != raw.len) return error.InvalidTraj;
        const offsets = try gpa.alloc(u64, n);
        errdefer gpa.free(offsets);
        for (offsets, 0..) |*o, i| {
            const v = std.mem.readInt(i64, raw[i * 8 ..][0..8], .little);
            if (v < 0) return error.InvalidTraj;
            o.* = @intCast(v);
        }

        var t: Traj = .{ .file = file, .offsets = offsets, .numbers = &.{}, .cell = null };
        if (n > 0) {
            var f0 = try t.loadFrameInner(io, gpa, 0, true);
            t.numbers = f0.numbers;
            f0.numbers = &.{};
            t.cell = f0.cell;
            t.pbc = f0.pbc;
            f0.deinit(gpa);
        }
        return t;
    }

    pub fn deinit(t: *Traj, io: Io, gpa: Allocator) void {
        gpa.free(t.offsets);
        gpa.free(t.numbers);
        t.file.close(io);
    }

    pub fn frameCount(t: *const Traj) usize {
        return t.offsets.len;
    }

    /// Thread-safe: positional reads only, no shared mutable state.
    pub fn loadFrame(t: *const Traj, io: Io, gpa: Allocator, index: usize) !Frame {
        return t.loadFrameInner(io, gpa, index, false);
    }

    /// Read only the energy of a frame (no array data). Thread-safe.
    pub fn loadEnergy(t: *const Traj, io: Io, gpa: Allocator, index: usize) !?f64 {
        var head: [512]u8 = undefined;
        const off = t.offsets[index];
        const got = try t.file.readPositionalAll(io, &head, off);
        if (got >= 8) {
            const len = std.mem.readInt(i64, head[0..8], .little);
            if (len > 0 and @as(usize, @intCast(len)) + 8 <= got) {
                const text = head[8 .. 8 + @as(usize, @intCast(len))];
                if (parseFastEnergyHeader(text)) |e_opt| return e_opt;
            }
        }
        var stack_buf: [8192]u8 = undefined;
        var heap_arena: ?std.heap.ArenaAllocator = null;
        defer if (heap_arena) |*a| a.deinit();
        const obj = try t.readItemFast(io, gpa, index, &stack_buf, &heap_arena);
        const calc = getKey(obj, "calculator") orelse return null;
        if (calc != .object) return null;
        return numberOf(calc.object.get("energy") orelse return null);
    }

    fn parseFastEnergyHeader(text: []const u8) ??f64 {
        const calc_pos = std.mem.indexOf(u8, text, "\"calculator") orelse return @as(?f64, null);
        const open_brace = std.mem.indexOfScalarPos(u8, text, calc_pos, '{') orelse return null;
        const e_pos = std.mem.indexOfPos(u8, text, open_brace + 1, "\"energy\"") orelse return null;
        for (text[open_brace + 1 .. e_pos]) |ch| if (ch == '{' or ch == '}') return null;
        var i = e_pos + "\"energy\"".len;
        while (i < text.len and (text[i] == ' ' or text[i] == '\t' or text[i] == '\n' or text[i] == '\r')) i += 1;
        if (i >= text.len or text[i] != ':') return null;
        i += 1;
        while (i < text.len and (text[i] == ' ' or text[i] == '\t' or text[i] == '\n' or text[i] == '\r')) i += 1;
        const start = i;
        while (i < text.len) : (i += 1) {
            const ch = text[i];
            if ((ch >= '0' and ch <= '9') or ch == '-' or ch == '+' or ch == '.' or ch == 'e' or ch == 'E') continue;
            break;
        }
        if (i == start) return null;
        const val = std.fmt.parseFloat(f64, text[start..i]) catch return null;
        return if (std.math.isFinite(val)) @as(?f64, val) else null;
    }

    /// Read only the positions of `atoms` (0-based indices) in frame `index`,
    /// seeking directly into the file-backed ndarray without reading or allocating
    /// the rest of the frame. Thread-safe.
    pub fn loadAtomPositions(t: *const Traj, io: Io, gpa: Allocator, index: usize, atoms: []const u32, out: []Vec3) !void {
        std.debug.assert(atoms.len == out.len);
        if (atoms.len == 0) return;

        // Fast path: one 512-byte read covers the 8-byte length + JSON header for
        // typical ASE .traj frames, avoiding full JSON DOM/HashMap allocation.
        var head: [512]u8 = undefined;
        const off = t.offsets[index];
        const got = try t.file.readPositionalAll(io, &head, off);
        if (got >= 8) {
            const len = std.mem.readInt(i64, head[0..8], .little);
            if (len > 0 and @as(usize, @intCast(len)) + 8 <= got) {
                const text = head[8 .. 8 + @as(usize, @intCast(len))];
                if (parseFastPositionsHeader(text)) |hdr| {
                    try t.readNdarrayAtoms(io, hdr, atoms, out);
                    return;
                }
            }
        }

        var stack_buf: [8192]u8 = undefined;
        var heap_arena: ?std.heap.ArenaAllocator = null;
        defer if (heap_arena) |*a| a.deinit();

        const obj = try t.readItemFast(io, gpa, index, &stack_buf, &heap_arena);
        const little = if (obj.get("_little_endian")) |v| v != .bool or v.bool else true;
        const pos_val = getKey(obj, "positions") orelse return error.InvalidTraj;
        if (pos_val == .object) {
            if (pos_val.object.get("ndarray")) |nd| {
                if (try t.readFileAtomPositions(io, nd, little, atoms, out)) return;
            }
        }
        // Fallback for inline JSON arrays.
        var frame = try t.loadFrame(io, gpa, index);
        defer frame.deinit(gpa);
        for (atoms, out) |a, *dst| {
            if (a >= frame.positions.len) return error.AtomOutOfRange;
            dst.* = frame.positions[a];
        }
    }

    const NdarrayHeader = struct {
        natoms: usize,
        elem_size: usize,
        offset: u64,
        little: bool,
    };

    fn parseFastPositionsHeader(text: []const u8) ?NdarrayHeader {
        if (std.mem.indexOf(u8, text, "\"_little_endian\"") != null) return null;
        const key_pos = std.mem.indexOf(u8, text, "\"positions.\"") orelse return null;
        const nd_rel = std.mem.indexOfPos(u8, text, key_pos + "\"positions.\"".len, "\"ndarray\"") orelse return null;
        var i = nd_rel + "\"ndarray\"".len;
        const skipWs = struct {
            fn f(s: []const u8, p: *usize) void {
                while (p.* < s.len and (s[p.*] == ' ' or s[p.*] == '\t' or s[p.*] == '\n' or s[p.*] == '\r')) p.* += 1;
            }
        }.f;
        const expectChar = struct {
            fn f(s: []const u8, p: *usize, ch: u8) bool {
                skipWs(s, p);
                if (p.* >= s.len or s[p.*] != ch) return false;
                p.* += 1;
                return true;
            }
        }.f;
        const parseUint = struct {
            fn f(s: []const u8, p: *usize) ?u64 {
                skipWs(s, p);
                const start = p.*;
                while (p.* < s.len and s[p.*] >= '0' and s[p.*] <= '9') p.* += 1;
                if (p.* == start) return null;
                return std.fmt.parseInt(u64, s[start..p.*], 10) catch null;
            }
        }.f;

        if (!expectChar(text, &i, ':')) return null;
        if (!expectChar(text, &i, '[')) return null;
        if (!expectChar(text, &i, '[')) return null;
        const natoms = parseUint(text, &i) orelse return null;
        if (!expectChar(text, &i, ',')) return null;
        const cols = parseUint(text, &i) orelse return null;
        if (cols != 3) return null;
        if (!expectChar(text, &i, ']')) return null;
        if (!expectChar(text, &i, ',')) return null;
        if (!expectChar(text, &i, '"')) return null;
        const dt_start = i;
        while (i < text.len and text[i] != '"') i += 1;
        if (i >= text.len) return null;
        const dt = text[dt_start..i];
        i += 1;
        const elem_size: usize = if (std.mem.eql(u8, dt, "float64"))
            8
        else if (std.mem.eql(u8, dt, "float32"))
            4
        else
            return null;
        if (!expectChar(text, &i, ',')) return null;
        const offset = parseUint(text, &i) orelse return null;
        if (!expectChar(text, &i, ']')) return null;
        return .{ .natoms = @intCast(natoms), .elem_size = elem_size, .offset = offset, .little = true };
    }

    fn readNdarrayAtoms(t: *const Traj, io: Io, hdr: NdarrayHeader, atoms: []const u32, out: []Vec3) !void {
        var min_a: u32 = atoms[0];
        var max_a: u32 = atoms[0];
        for (atoms) |a| {
            if (a >= hdr.natoms) return error.AtomOutOfRange;
            min_a = @min(min_a, a);
            max_a = @max(max_a, a);
        }
        const endian: std.builtin.Endian = if (hdr.little) .little else .big;
        const stride: usize = 3 * hdr.elem_size;
        const decode = struct {
            fn f(bytes: []const u8, elem_size: usize, end: std.builtin.Endian) Vec3 {
                if (elem_size == 8) {
                    return .{
                        @floatCast(@as(f64, @bitCast(std.mem.readInt(u64, bytes[0..8], end)))),
                        @floatCast(@as(f64, @bitCast(std.mem.readInt(u64, bytes[8..16], end)))),
                        @floatCast(@as(f64, @bitCast(std.mem.readInt(u64, bytes[16..24], end)))),
                    };
                }
                return .{
                    @bitCast(std.mem.readInt(u32, bytes[0..4], end)),
                    @bitCast(std.mem.readInt(u32, bytes[4..8], end)),
                    @bitCast(std.mem.readInt(u32, bytes[8..12], end)),
                };
            }
        }.f;

        // If the requested atoms sit within 16 atoms of each other (e.g. d(1,2)),
        // coalesce into one positional read.
        const span_atoms: usize = @as(usize, max_a - min_a) + 1;
        if (span_atoms <= 16) {
            var span_buf: [16 * 24]u8 = undefined;
            const span_bytes = span_buf[0 .. span_atoms * stride];
            if (try t.file.readPositionalAll(io, span_bytes, hdr.offset + @as(u64, min_a) * stride) != span_bytes.len) {
                return error.InvalidTraj;
            }
            for (atoms, out) |a, *dst| {
                const rel = @as(usize, a - min_a) * stride;
                dst.* = decode(span_bytes[rel .. rel + stride], hdr.elem_size, endian);
            }
            return;
        }
        var raw: [24]u8 = undefined;
        for (atoms, out) |a, *dst| {
            const bytes = raw[0..stride];
            if (try t.file.readPositionalAll(io, bytes, hdr.offset + @as(u64, a) * stride) != stride) return error.InvalidTraj;
            dst.* = decode(bytes, hdr.elem_size, endian);
        }
    }

    fn readItemFast(t: *const Traj, io: Io, gpa: Allocator, index: usize, stack_buf: []u8, heap_arena: *?std.heap.ArenaAllocator) !json.ObjectMap {
        var fba: std.heap.FixedBufferAllocator = .init(stack_buf);
        return t.readItem(io, fba.allocator(), index) catch |e| switch (e) {
            error.OutOfMemory => {
                var arena: std.heap.ArenaAllocator = .init(gpa);
                errdefer arena.deinit();
                const obj = try t.readItem(io, arena.allocator(), index);
                heap_arena.* = arena;
                return obj;
            },
            else => return e,
        };
    }

    fn readFileAtomPositions(t: *const Traj, io: Io, nd: json.Value, little: bool, atoms: []const u32, out: []Vec3) !bool {
        if (nd != .array or nd.array.items.len != 3) return false;
        const shape = nd.array.items[0];
        const dtype = nd.array.items[1];
        const offset_f = numberOf(nd.array.items[2]) orelse return false;
        if (shape != .array or shape.array.items.len != 2 or dtype != .string) return false;
        const natoms: usize = @intFromFloat(numberOf(shape.array.items[0]) orelse return false);
        const cols: usize = @intFromFloat(numberOf(shape.array.items[1]) orelse return false);
        if (cols != 3) return false;

        const elem_size: usize = if (std.mem.eql(u8, dtype.string, "float64"))
            8
        else if (std.mem.eql(u8, dtype.string, "float32"))
            4
        else
            return false;

        try t.readNdarrayAtoms(io, .{
            .natoms = natoms,
            .elem_size = elem_size,
            .offset = @intFromFloat(offset_f),
            .little = little,
        }, atoms, out);
        return true;
    }

    fn readItem(t: *const Traj, io: Io, arena: Allocator, index: usize) !json.ObjectMap {
        const off = t.offsets[index];
        var len_buf: [8]u8 = undefined;
        if (try t.file.readPositionalAll(io, &len_buf, off) != 8) return error.InvalidTraj;
        const len = std.mem.readInt(i64, &len_buf, .little);
        if (len <= 0 or len > 1 << 30) return error.InvalidTraj;
        const text = try arena.alloc(u8, @intCast(len));
        if (try t.file.readPositionalAll(io, text, off + 8) != text.len) return error.InvalidTraj;
        const root = json.parseFromSliceLeaky(json.Value, arena, text, .{}) catch |e|
            return if (e == error.OutOfMemory) error.OutOfMemory else error.InvalidTraj;
        if (root != .object) return error.InvalidTraj;
        return root.object;
    }

    fn loadFrameInner(t: *const Traj, io: Io, gpa: Allocator, index: usize, first: bool) !Frame {
        var arena_state: std.heap.ArenaAllocator = .init(gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();

        const obj = try t.readItem(io, arena, index);
        const little = if (obj.get("_little_endian")) |v| v != .bool or v.bool else true;
        const ctx: ArrayCtx = .{ .io = io, .file = t.file, .arena = arena, .little = little };

        const pos_val = getKey(obj, "positions") orelse return error.InvalidTraj;
        const pos = try ctx.readF64(pos_val);
        if (pos.len % 3 != 0) return error.InvalidTraj;
        const natoms = pos.len / 3;

        var frame = try Frame.init(gpa, natoms);
        errdefer frame.deinit(gpa);
        for (frame.positions, 0..) |*p, i| p.* = .{
            @floatCast(pos[3 * i]),
            @floatCast(pos[3 * i + 1]),
            @floatCast(pos[3 * i + 2]),
        };

        if (getKey(obj, "numbers")) |nv| {
            const nums = try ctx.readF64(nv);
            if (nums.len != natoms) return error.InvalidTraj;
            for (frame.numbers, nums) |*z, v| z.* = std.math.lossyCast(u8, v);
        } else if (!first and t.numbers.len == natoms) {
            @memcpy(frame.numbers, t.numbers);
        } else return error.InvalidTraj;

        frame.cell = if (getKey(obj, "cell")) |cv| try parseCell(ctx, cv) else t.cell;
        frame.pbc = if (getKey(obj, "pbc")) |pv| parsePbc(pv) else t.pbc;

        if (getKey(obj, "calculator")) |calc| {
            if (calc == .object) {
                if (calc.object.get("energy")) |e| frame.energy = numberOf(e);
            }
        }
        return frame;
    }
};

/// Look up `key` or `key.` (ULM marks entries that reference file data with a trailing dot).
fn getKey(obj: json.ObjectMap, key: []const u8) ?json.Value {
    if (obj.get(key)) |v| return v;
    var buf: [64]u8 = undefined;
    const dotted = std.fmt.bufPrint(&buf, "{s}.", .{key}) catch return null;
    return obj.get(dotted);
}

fn numberOf(v: json.Value) ?f64 {
    return switch (v) {
        .integer => |i| @floatFromInt(i),
        .float => |f| f,
        .number_string => |s| std.fmt.parseFloat(f64, s) catch null,
        else => null,
    };
}

fn parsePbc(v: json.Value) ?[3]bool {
    if (v != .array or v.array.items.len != 3) return null;
    var pbc: [3]bool = undefined;
    for (v.array.items, 0..) |item, i| {
        pbc[i] = switch (item) {
            .bool => |b| b,
            .integer => |n| n != 0,
            else => return null,
        };
    }
    return pbc;
}

fn parseCell(ctx: ArrayCtx, v: json.Value) !?[3]Vec3 {
    const c = try ctx.readF64(v);
    if (c.len != 9) return null;
    var cell: [3]Vec3 = undefined;
    var nonzero = false;
    for (0..3) |r| {
        cell[r] = .{ @floatCast(c[3 * r]), @floatCast(c[3 * r + 1]), @floatCast(c[3 * r + 2]) };
        for (0..3) |k| nonzero = nonzero or c[3 * r + k] != 0;
    }
    return if (nonzero) cell else null;
}

const ArrayCtx = struct {
    io: Io,
    file: Io.File,
    arena: Allocator,
    little: bool,

    /// Decode any array representation ASE uses into a flat f64 slice:
    /// nested JSON lists, inline {"__ndarray__": [shape, dtype, data]}, or
    /// file-backed {"ndarray": [shape, dtype, offset]}.
    fn readF64(ctx: ArrayCtx, v: json.Value) ![]f64 {
        switch (v) {
            .array => {
                var out: std.ArrayList(f64) = .empty;
                try flatten(ctx.arena, &out, v);
                return out.items;
            },
            .object => |o| {
                if (o.get("ndarray")) |nd| return ctx.readFileArray(nd);
                if (o.get("__ndarray__")) |nd| {
                    if (nd != .array or nd.array.items.len != 3) return error.InvalidTraj;
                    var out: std.ArrayList(f64) = .empty;
                    try flatten(ctx.arena, &out, nd.array.items[2]);
                    return out.items;
                }
                return error.InvalidTraj;
            },
            else => return error.InvalidTraj,
        }
    }

    fn readFileArray(ctx: ArrayCtx, nd: json.Value) ![]f64 {
        if (nd != .array or nd.array.items.len != 3) return error.InvalidTraj;
        const shape = nd.array.items[0];
        const dtype = nd.array.items[1];
        const offset = numberOf(nd.array.items[2]) orelse return error.InvalidTraj;
        if (shape != .array or dtype != .string) return error.InvalidTraj;
        var count: usize = 1;
        for (shape.array.items) |d| count *= @intFromFloat(numberOf(d) orelse return error.InvalidTraj);

        const Dtype = enum { float64, float32, int64, int32, int16, int8, uint8 };
        const dt = std.meta.stringToEnum(Dtype, dtype.string) orelse return error.UnsupportedDtype;
        const size: usize = switch (dt) {
            .float64, .int64 => 8,
            .float32, .int32 => 4,
            .int16 => 2,
            .int8, .uint8 => 1,
        };
        const raw = try ctx.arena.alloc(u8, count * size);
        if (try ctx.file.readPositionalAll(ctx.io, raw, @intFromFloat(offset)) != raw.len) return error.InvalidTraj;
        const endian: std.builtin.Endian = if (ctx.little) .little else .big;
        const out = try ctx.arena.alloc(f64, count);
        for (out, 0..) |*o, i| {
            const b = raw[i * size ..];
            o.* = switch (dt) {
                .float64 => @bitCast(std.mem.readInt(u64, b[0..8], endian)),
                .float32 => @as(f32, @bitCast(std.mem.readInt(u32, b[0..4], endian))),
                .int64 => @floatFromInt(std.mem.readInt(i64, b[0..8], endian)),
                .int32 => @floatFromInt(std.mem.readInt(i32, b[0..4], endian)),
                .int16 => @floatFromInt(std.mem.readInt(i16, b[0..2], endian)),
                .int8 => @floatFromInt(@as(i8, @bitCast(b[0]))),
                .uint8 => @floatFromInt(b[0]),
            };
        }
        return out;
    }
};

fn flatten(arena: Allocator, out: *std.ArrayList(f64), v: json.Value) !void {
    switch (v) {
        .array => |a| for (a.items) |item| try flatten(arena, out, item),
        else => try out.append(arena, numberOf(v) orelse return error.InvalidTraj),
    }
}

/// ASE trajectory (.traj, ULM format v3) streaming writer.
///
/// Writes one frame at a time into `out` (which must back `file` starting at offset 0),
/// then writes the offset table and backpatches the 48-byte header in `finish`.
pub const Writer = struct {
    gpa: Allocator,
    out: *Io.Writer,
    pos: u64 = 0,
    offsets: std.ArrayList(u64) = .empty,
    first_numbers: []u8 = &.{},
    first_pbc: [3]bool = .{ false, false, false },
    multiple_headers: bool = false,
    json_buf: Io.Writer.Allocating,

    const header_len = 48;
    const magic = "- of Ulm";
    const tag = "ASE-Trajectory  ";

    pub fn init(gpa: Allocator, out: *Io.Writer) !Writer {
        var w: Writer = .{
            .gpa = gpa,
            .out = out,
            .json_buf = .init(gpa),
        };
        const zeros: [header_len]u8 = @splat(0);
        try w.writeBytes(&zeros);
        return w;
    }

    pub fn deinit(w: *Writer) void {
        w.offsets.deinit(w.gpa);
        w.gpa.free(w.first_numbers);
        w.json_buf.deinit();
    }

    pub fn writeFrame(w: *Writer, frame: Frame) !void {
        const is_first = w.offsets.items.len == 0;
        const pbc = frame.effectivePbc();
        try w.offsets.ensureUnusedCapacity(w.gpa, 1);
        var first_nums: ?[]u8 = null;
        errdefer if (first_nums) |n| w.gpa.free(n);
        if (is_first) first_nums = try w.gpa.dupe(u8, frame.numbers);

        const next_multiple = if (is_first)
            false
        else
            w.multiple_headers or !std.mem.eql(bool, &pbc, &w.first_pbc) or !std.mem.eql(u8, frame.numbers, w.first_numbers);
        const write_header = is_first or next_multiple;

        // Precompute aligned offsets and build JSON before writing any bytes so
        // an allocation error leaves `w` and `w.out` unchanged.
        var cursor = w.pos;
        var numbers_off: u64 = 0;
        if (write_header) {
            cursor = alignUp8(cursor);
            numbers_off = cursor;
            cursor += @as(u64, frame.numbers.len) * 8;
        }
        cursor = alignUp8(cursor);
        const positions_off = cursor;

        w.json_buf.clearRetainingCapacity();
        const jw = &w.json_buf.writer;
        writeItemJson(jw, frame, pbc, is_first, write_header, numbers_off, positions_off) catch return error.OutOfMemory;
        const json_bytes = w.json_buf.written();

        if (write_header) {
            try w.align8();
            std.debug.assert(w.pos == numbers_off);
            for (frame.numbers) |z| try w.writeI64(@intCast(z));
        }
        try w.align8();
        std.debug.assert(w.pos == positions_off);
        for (frame.positions) |p| {
            inline for (0..3) |k| try w.writeF64(@floatCast(p[k]));
        }

        try w.align8();
        const item_off = w.pos;
        try w.writeI64(@intCast(json_bytes.len));
        try w.writeBytes(json_bytes);
        w.offsets.appendAssumeCapacity(item_off);
        if (first_nums) |n| {
            w.first_numbers = n;
            w.first_pbc = pbc;
            first_nums = null;
        }
        w.multiple_headers = next_multiple;
    }

    /// Write the offset table, flush `out`, and fill in the 48-byte header at offset 0.
    pub fn finish(w: *Writer, io: Io, file: Io.File) !void {
        try w.align8();
        const pos0 = w.pos;
        for (w.offsets.items) |off| try w.writeI64(@intCast(off));
        try w.out.flush();

        var header: [header_len]u8 = undefined;
        @memcpy(header[0..8], magic);
        @memcpy(header[8..24], tag);
        std.mem.writeInt(i64, header[24..32], 3, .little);
        std.mem.writeInt(i64, header[32..40], @intCast(w.offsets.items.len), .little);
        std.mem.writeInt(i64, header[40..48], @intCast(pos0), .little);
        try file.writePositionalAll(io, &header, 0);
    }

    fn alignUp8(pos: u64) u64 {
        const rem = pos % 8;
        return if (rem == 0) pos else pos + (8 - rem);
    }

    fn writeBytes(w: *Writer, bytes: []const u8) Io.Writer.Error!void {
        try w.out.writeAll(bytes);
        w.pos += bytes.len;
    }

    fn align8(w: *Writer) Io.Writer.Error!void {
        const rem = w.pos % 8;
        if (rem == 0) return;
        const pad = "########";
        try w.writeBytes(pad[0 .. 8 - rem]);
    }

    fn writeI64(w: *Writer, v: i64) Io.Writer.Error!void {
        var b: [8]u8 = undefined;
        std.mem.writeInt(i64, &b, v, .little);
        try w.writeBytes(&b);
    }

    fn writeF64(w: *Writer, v: f64) Io.Writer.Error!void {
        var b: [8]u8 = undefined;
        std.mem.writeInt(u64, &b, @bitCast(v), .little);
        try w.writeBytes(&b);
    }

    fn writeItemJson(
        jw: *Io.Writer,
        frame: Frame,
        pbc: [3]bool,
        is_first: bool,
        write_header: bool,
        numbers_off: u64,
        positions_off: u64,
    ) Io.Writer.Error!void {
        try jw.writeByte('{');
        if (is_first) try jw.writeAll("\"version\":1,");
        if (write_header) {
            try jw.print("\"pbc\":[{},{},{}],", .{ pbc[0], pbc[1], pbc[2] });
            try jw.print("\"numbers.\":{{\"ndarray\":[[{d}],\"int64\",{d}]}},", .{ frame.len(), numbers_off });
        }
        try jw.print("\"positions.\":{{\"ndarray\":[[{d},3],\"float64\",{d}]}},", .{ frame.len(), positions_off });
        try jw.writeAll("\"cell\":[");
        const cell: [3]Vec3 = frame.cell orelse .{ @splat(0), @splat(0), @splat(0) };
        for (cell, 0..) |row, r| {
            if (r > 0) try jw.writeByte(',');
            try jw.writeByte('[');
            inline for (0..3) |k| {
                if (k > 0) try jw.writeByte(',');
                const val: f64 = if (std.math.isFinite(row[k])) @floatCast(row[k]) else 0;
                try json.Stringify.value(val, .{}, jw);
            }
            try jw.writeByte(']');
        }
        try jw.writeByte(']');
        if (frame.energy) |e| {
            if (std.math.isFinite(e)) {
                try jw.writeAll(",\"calculator.\":{\"name\":\"chemviewer\",\"parameters\":{},\"energy\":");
                try json.Stringify.value(e, .{}, jw);
                try jw.writeByte('}');
            }
        }
        try jw.writeByte('}');
    }
};

fn openFixture(tmp: *std.testing.TmpDir, comptime name: []const u8) !Io.File {
    const io = std.testing.io;
    try tmp.dir.writeFile(io, .{ .sub_path = name, .data = @embedFile("../testdata/" ++ name) });
    return tmp.dir.openFile(io, name, .{});
}

test "read ASE trajectory without calculator (expected values from ASE 3.29)" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var t = try Traj.open(io, gpa, try openFixture(&tmp, "ethanol.traj"));
    defer t.deinit(io, gpa);
    try std.testing.expectEqual(@as(usize, 20), t.frameCount());
    var f = try t.loadFrame(io, gpa, 19);
    defer f.deinit(gpa);
    try std.testing.expectEqual(@as(usize, 9), f.len());
    try std.testing.expectEqualSlices(u8, &.{ 6, 6, 8 }, f.numbers[0..3]);
    try std.testing.expectApproxEqAbs(@as(f32, 0.096333135), f.positions[1][0], 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, -0.085671972), f.positions[1][2], 1e-6);
    try std.testing.expectEqual(@as(?[3]Vec3, null), f.cell);
    try std.testing.expectEqual(@as(?f64, null), f.energy);
}

test "read periodic ASE trajectory with calculator" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var t = try Traj.open(io, gpa, try openFixture(&tmp, "cu.traj"));
    defer t.deinit(io, gpa);
    try std.testing.expectEqual(@as(usize, 5), t.frameCount());
    var f = try t.loadFrame(io, gpa, 4);
    defer f.deinit(gpa);
    try std.testing.expectEqual(@as(usize, 27), f.len());
    try std.testing.expectEqual(@as(u8, 29), f.numbers[26]);
    try std.testing.expectApproxEqAbs(@as(f32, 1.832766), f.positions[1][0], 1e-5);
    try std.testing.expectApproxEqAbs(@as(f32, 5.4), f.cell.?[0][1], 1e-6);
    try std.testing.expectApproxEqAbs(@as(f64, 0.695731063651845), f.energy.?, 1e-12);
}

fn writeTrajToTmp(tmp: *std.testing.TmpDir, name: []const u8, frames: []const Frame) !Io.File {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    const out = try tmp.dir.createFile(io, name, .{ .read = true, .truncate = true });
    errdefer out.close(io);
    var buf: [4096]u8 = undefined;
    var fw = out.writer(io, &buf);
    var w = try Writer.init(gpa, &fw.interface);
    defer w.deinit();
    for (frames) |f| try w.writeFrame(f);
    try w.finish(io, out);
    return out;
}

test "write and read back periodic and non-periodic trajectories with energy" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var pos0 = [_]Vec3{ .{ 0, 0, 0 }, .{ 0, 0, 0.74 } };
    var pos1 = [_]Vec3{ .{ 0.1, -0.2, 0.3 }, .{ 0.5, 0.6, 1.25 } };
    var nums = [_]u8{ 1, 8 };
    const cell: [3]Vec3 = .{ .{ 10, 0, 0 }, .{ 0, 11.5, 0 }, .{ 0, 0, 12.25 } };

    const frames = [_]Frame{
        .{ .positions = &pos0, .numbers = &nums, .cell = cell, .energy = -14.25 },
        .{ .positions = &pos1, .numbers = &nums, .cell = cell, .energy = -13.75 },
    };

    const file = try writeTrajToTmp(&tmp, "periodic.traj", &frames);
    var t = try Traj.open(io, gpa, file);
    defer t.deinit(io, gpa);

    try std.testing.expectEqual(@as(usize, 2), t.frameCount());
    try std.testing.expectApproxEqAbs(@as(f64, -14.25), (try t.loadEnergy(io, gpa, 0)).?, 1e-12);
    try std.testing.expectApproxEqAbs(@as(f64, -13.75), (try t.loadEnergy(io, gpa, 1)).?, 1e-12);

    var f1 = try t.loadFrame(io, gpa, 1);
    defer f1.deinit(gpa);
    try std.testing.expectEqualSlices(u8, &nums, f1.numbers);
    try std.testing.expectApproxEqAbs(@as(f32, 0.5), f1.positions[1][0], 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 1.25), f1.positions[1][2], 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 11.5), f1.cell.?[1][1], 1e-6);
    try std.testing.expectApproxEqAbs(@as(f64, -13.75), f1.energy.?, 1e-12);

    // Verify ULM v3 header magic, tag, version, and 8-byte aligned offsets.
    var hdr: [48]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 48), try t.file.readPositionalAll(io, &hdr, 0));
    try std.testing.expectEqualStrings("- of Ulm", hdr[0..8]);
    try std.testing.expectEqualStrings("ASE-Trajectory  ", hdr[8..24]);
    try std.testing.expectEqual(@as(i64, 3), std.mem.readInt(i64, hdr[24..32], .little));
    try std.testing.expectEqual(@as(i64, 2), std.mem.readInt(i64, hdr[32..40], .little));
    try std.testing.expectEqual(@as(i64, 0), @mod(std.mem.readInt(i64, hdr[40..48], .little), 8));
}

test "write trajectory with changing atom counts, elements, cell, and non-finite energy" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var p0 = [_]Vec3{ .{ 0, 0, 0 }, .{ 1, 0, 0 } };
    var n0 = [_]u8{ 6, 8 };
    var p1 = [_]Vec3{.{ 2, 3, 4 }};
    var n1 = [_]u8{7};
    var p2 = [_]Vec3{};
    var n2 = [_]u8{};
    const cell: [3]Vec3 = .{ .{ 8, 0, 0 }, .{ 0, 8, 0 }, .{ 0, 0, 8 } };

    const frames = [_]Frame{
        .{ .positions = &p0, .numbers = &n0, .cell = null, .energy = std.math.nan(f64) },
        .{ .positions = &p1, .numbers = &n1, .cell = cell, .energy = -5.5 },
        .{ .positions = &p2, .numbers = &n2, .cell = null, .energy = std.math.inf(f64) },
    };

    const file = try writeTrajToTmp(&tmp, "varying.traj", &frames);
    var t = try Traj.open(io, gpa, file);
    defer t.deinit(io, gpa);

    try std.testing.expectEqual(@as(usize, 3), t.frameCount());

    var f0 = try t.loadFrame(io, gpa, 0);
    defer f0.deinit(gpa);
    try std.testing.expectEqualSlices(u8, &n0, f0.numbers);
    try std.testing.expectEqual(@as(?[3]Vec3, null), f0.cell);
    try std.testing.expectEqual(@as(?f64, null), f0.energy);

    var f1 = try t.loadFrame(io, gpa, 1);
    defer f1.deinit(gpa);
    try std.testing.expectEqualSlices(u8, &n1, f1.numbers);
    try std.testing.expectApproxEqAbs(@as(f32, 3), f1.positions[0][1], 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 8), f1.cell.?[0][0], 1e-6);
    try std.testing.expectApproxEqAbs(@as(f64, -5.5), f1.energy.?, 1e-12);

    var f2 = try t.loadFrame(io, gpa, 2);
    defer f2.deinit(gpa);
    try std.testing.expectEqual(@as(usize, 0), f2.len());
    try std.testing.expectEqual(@as(?[3]Vec3, null), f2.cell);
    try std.testing.expectEqual(@as(?f64, null), f2.energy);
}

test "per-axis pbc (2D slab and boxed molecule) round-trips" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var p = [_]Vec3{.{ 0, 0, 0 }};
    var n = [_]u8{79};
    const cell: [3]Vec3 = .{ .{ 10, 0, 0 }, .{ 0, 10, 0 }, .{ 0, 0, 20 } };
    const frames = [_]Frame{
        .{ .positions = &p, .numbers = &n, .cell = cell, .pbc = .{ true, true, false } },
        .{ .positions = &p, .numbers = &n, .cell = cell, .pbc = .{ false, false, false } },
    };

    const file = try writeTrajToTmp(&tmp, "slab.traj", &frames);
    var t = try Traj.open(io, gpa, file);
    defer t.deinit(io, gpa);

    var f0 = try t.loadFrame(io, gpa, 0);
    defer f0.deinit(gpa);
    try std.testing.expectEqual([3]bool{ true, true, false }, f0.pbc.?);

    var f1 = try t.loadFrame(io, gpa, 1);
    defer f1.deinit(gpa);
    try std.testing.expectEqual([3]bool{ false, false, false }, f1.pbc.?);
}

test "Writer.writeFrame OOM leaves writer and output unchanged" {
    var out_buf: [4096]u8 = undefined;
    var fixed: Io.Writer = .fixed(&out_buf);
    var pos = [_]Vec3{ .{ 0, 0, 0 }, .{ 1, 2, 3 } };
    var nums = [_]u8{ 6, 8 };
    const frame: Frame = .{ .positions = &pos, .numbers = &nums, .energy = -1.5 };

    var fail_index: usize = 0;
    while (true) : (fail_index += 1) {
        fixed.end = 0;
        var failing: std.testing.FailingAllocator = .init(std.testing.allocator, .{ .fail_index = fail_index });
        var w = try Writer.init(failing.allocator(), &fixed);
        defer w.deinit();
        const pos_before = w.pos;
        const end_before = fixed.end;
        w.writeFrame(frame) catch |e| {
            try std.testing.expectEqual(error.OutOfMemory, e);
            try std.testing.expectEqual(pos_before, w.pos);
            try std.testing.expectEqual(end_before, fixed.end);
            try std.testing.expectEqual(@as(usize, 0), w.offsets.items.len);
            continue;
        };
        break;
    }
    try std.testing.expect(fail_index > 0);
}

test "Traj.loadAtomPositions matches loadFrame for nearby and far-apart atoms" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var pos: [32]Vec3 = undefined;
    var nums: [32]u8 = @splat(6);
    for (&pos, 0..) |*p, i| {
        const fi: f32 = @floatFromInt(i);
        p.* = .{ fi * 0.5, fi * 0.25, -fi };
    }
    const frames = [_]Frame{
        .{ .positions = &pos, .numbers = &nums, .energy = -5.0 },
    };

    const file = try writeTrajToTmp(&tmp, "atoms32.traj", &frames);
    var t = try Traj.open(io, gpa, file);
    defer t.deinit(io, gpa);

    // Coalesced nearby span (span <= 16)
    var near_out: [3]Vec3 = undefined;
    try t.loadAtomPositions(io, gpa, 0, &.{ 5, 2, 5 }, &near_out);
    try std.testing.expectEqual(pos[5], near_out[0]);
    try std.testing.expectEqual(pos[2], near_out[1]);
    try std.testing.expectEqual(pos[5], near_out[2]);

    // Far-apart atoms (span > 16)
    var far_out: [2]Vec3 = undefined;
    try t.loadAtomPositions(io, gpa, 0, &.{ 0, 31 }, &far_out);
    try std.testing.expectEqual(pos[0], far_out[0]);
    try std.testing.expectEqual(pos[31], far_out[1]);

    // Out-of-range index
    var oob: [1]Vec3 = undefined;
    try std.testing.expectError(error.AtomOutOfRange, t.loadAtomPositions(io, gpa, 0, &.{32}, &oob));
}
