//! Typed command schema shared by UI actions, console echoing, and Python `cv.*`
//! bindings (D36).
//!
//! Every user or script action is one variant of `Command`. Both `formatPython`
//! (console echoing) and the CPython `cv.*` module wrappers reflect over the
//! same comptime field metadata, so UI execution and Python scripting share one
//! contract and one `execute` path.
const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const geometry = @import("core/geometry.zig");
const align_data = @import("data/align.zig");

/// 1-based atom index in the public command API (1..=N).
pub const AtomId = enum(u32) {
    _,

    pub fn fromZero(index: u32) AtomId {
        return @fromBackingInt(@intCast(index + 1));
    }

    pub fn toZero(id: AtomId) ?u32 {
        const v = @backingInt(id);
        return if (v == 0) null else v - 1;
    }
};

/// 1-based frame index in the public command API (1..=N).
pub const FrameId = enum(usize) {
    _,

    pub fn fromZero(index: usize) FrameId {
        return @fromBackingInt(@intCast(index + 1));
    }

    pub fn toZero(id: FrameId) ?usize {
        const v = @backingInt(id);
        return if (v == 0) null else v - 1;
    }
};

pub const SaveWhat = enum { frame, unsaved, all, range, matches };
pub const Style = enum { cel, flat, flat_pop, aero, glass, glass_solid };
pub const Theme = enum { light, dark };
pub const Backdrop = enum { none, space, cells };
pub const BondColoring = enum { gradient, element };
pub const EditMode = geometry.Mode;
pub const AlignmentRule = align_data.Rule;
pub const TimeUnit = enum { fs, ps, ns, us, unknown };

pub const Command = union(enum) {
    // File
    open: struct { path: []const u8, discard: bool = false, offer_data: ?bool = null },
    save: struct { path: []const u8, what: SaveWhat = .frame, frame: ?FrameId = null, range: ?[2]FrameId = null },
    reload: struct { discard: bool = false },
    close: struct { discard: bool = false },

    // Navigation & playback
    goto: struct { frame: FrameId },
    play: struct {},
    pause: struct {},
    fps: struct { rate: f64 },
    loop: struct { on: bool = true },
    interpolate: struct { on: bool = true },
    lock_rotation: struct { on: bool = true },
    mark_range: struct { start: FrameId, end: FrameId },
    clear_range: struct {},

    // Selection & cuts
    select: struct { atoms: []const AtomId },
    deselect: struct { atoms: []const AtomId },
    clear_selection: struct {},
    select_molecule: struct {},
    select_all: struct {},
    cut_bond: struct { i: AtomId, j: AtomId },
    restore_cuts: struct {},

    // Editing
    edit_mode: struct { mode: EditMode },
    set_distance: struct { i: AtomId, j: AtomId, value: f64 },
    set_angle: struct { i: AtomId, j: AtomId, k: AtomId, value: f64 },
    set_dihedral: struct { i: AtomId, j: AtomId, k: AtomId, l: AtomId, value: f64 },
    move: struct { delta: [3]f64, atoms: ?[]const AtomId = null, base: ?AtomId = null },
    twist: struct { degrees: f64, atoms: ?[]const AtomId = null, base: ?AtomId = null, grabbed: ?AtomId = null },
    rotate: struct { axis: [3]f64, degrees: f64, atoms: ?[]const AtomId = null, pivot: ?[3]f64 = null },
    delete: struct {},
    paste: struct { text: []const u8, as_new: bool = false, discard: bool = false },
    revert_frame: struct {},
    undo: struct {},
    redo: struct {},

    // Diff
    diff_ref: struct { frame: ?FrameId = null },
    clear_diff: struct {},
    ref_bonds: struct { on: bool = true },
    overlay: struct { on: bool = true },
    show_unaligned: struct {},

    // Bonds, display & camera
    bond_coloring: struct { mode: BondColoring },
    color_steps: struct { snap: f64 },
    longest_bond: struct { factor: f64 },
    hide_weaker: struct { min_character: f64 },
    reset_bonds: struct {},
    style: struct { name: Style },
    theme: struct { name: Theme },
    backdrop: struct { name: Backdrop },
    outline: struct { px: f64 },
    bg_blur: struct { amount: f64 },
    atom_scale: struct { scale: f64 },
    bond_radius: struct { radius: f64 },
    unit_cell: struct { on: bool = true },
    atom_numbers: struct { on: bool = true },
    element_labels: struct { on: bool = true },
    reset_display: struct {},
    fit: struct {},
    orbit: struct { dx: f64, dy: f64 },
    pan: struct { dx: f64, dy: f64 },
    zoom: struct { steps: f64 },

    // Data & timeline
    attach_data: struct { path: []const u8 },
    detach_data: struct { source: []const u8 },
    add_lane: struct { source: []const u8, variable: []const u8 },
    remove_lane: struct { source: []const u8, variable: []const u8 },
    lane_dots: struct { source: []const u8, variable: []const u8, on: bool = true },
    show_energy: struct { on: bool = true },
    set_time_unit: struct { source: []const u8, unit: TimeUnit },
    confirm_alignment: struct { source: []const u8 },
    reset_alignment: struct { source: []const u8 },
    set_alignment_rule: struct { source: []const u8, rule: AlignmentRule },
    set_alignment: struct { source: []const u8, offset: f64, frames_per_sample: f64 },
    set_axis: struct { name: []const u8, source: ?[]const u8 = null },
    view_window: struct { start: f64, end: f64 },
    fit_scales: struct {},
    reset_scales: struct {},

    // Find frames
    find: struct { expr: []const u8, start: ?FrameId = null, end: ?FrameId = null },
    clear_find: struct {},
    next_match: struct {},
    prev_match: struct {},

    // Computed variables (D37)
    add_variable: struct { expr: []const u8, name: ?[]const u8 = null, unit: ?[]const u8 = null, plot: bool = true },
    remove_variable: struct { name: []const u8 },
    variable_lane: struct { name: []const u8, on: bool = true },
    variable_dots: struct { name: []const u8, on: bool = true },

    pub const Tag = std.meta.Tag(Command);

    /// True for camera moves that only echo when the Console's Verbose mode is on.
    pub fn isVerboseOnly(cmd: Command) bool {
        return switch (cmd) {
            .orbit, .pan, .zoom => true,
            else => false,
        };
    }

    /// Format this command as an executable Python statement: `cv.<name>(...)`.
    /// Required fields are emitted positionally; defaulted fields are emitted as
    /// keyword arguments only when they differ from their default.
    pub fn formatPython(cmd: Command, w: *Io.Writer) Io.Writer.Error!void {
        switch (cmd) {
            inline else => |payload, tag| {
                try w.print("cv.{s}(", .{@tagName(tag)});
                const info = @typeInfo(@TypeOf(payload)).@"struct";
                var emitted: usize = 0;
                inline for (info.field_names, info.field_types, info.field_attrs) |name, T, attrs| {
                    const val = @field(payload, name);
                    if (attrs.defaultValue(T)) |def| {
                        if (!valueEql(T, val, def)) {
                            if (emitted > 0) try w.writeAll(", ");
                            try w.print("{s}=", .{name});
                            try writePyValue(w, T, val);
                            emitted += 1;
                        }
                    } else {
                        if (emitted > 0) try w.writeAll(", ");
                        try writePyValue(w, T, val);
                        emitted += 1;
                    }
                }
                try w.writeByte(')');
            },
        }
    }

    /// Deep copy owning any slices inside the command payload.
    pub fn clone(cmd: Command, gpa: Allocator) Allocator.Error!Command {
        switch (cmd) {
            inline else => |payload, tag| {
                var out = payload;
                const info = @typeInfo(@TypeOf(payload)).@"struct";
                var cloned_count: usize = 0;
                errdefer {
                    inline for (info.field_names, info.field_types, 0..) |name, T, idx| {
                        if (idx < cloned_count) freeField(gpa, T, @field(out, name));
                    }
                }
                inline for (info.field_names, info.field_types, 0..) |name, T, idx| {
                    @field(out, name) = try cloneField(gpa, T, @field(payload, name));
                    cloned_count = idx + 1;
                }
                return @unionInit(Command, @tagName(tag), out);
            },
        }
    }

    /// Free any slices owned by a cloned or decoded command.
    pub fn deinit(cmd: *Command, gpa: Allocator) void {
        switch (cmd.*) {
            inline else => |payload| {
                const info = @typeInfo(@TypeOf(payload)).@"struct";
                inline for (info.field_names, info.field_types) |name, T| freeField(gpa, T, @field(payload, name));
            },
        }
        cmd.* = undefined;
    }

    /// Deep structural equality (handles slices, optionals, and arrays).
    pub fn eql(a: Command, b: Command) bool {
        if (std.meta.activeTag(a) != std.meta.activeTag(b)) return false;
        switch (a) {
            inline else => |pa, tag| {
                const pb = @field(b, @tagName(tag));
                const info = @typeInfo(@TypeOf(pa)).@"struct";
                inline for (info.field_names, info.field_types) |name, T| {
                    if (!valueEql(T, @field(pa, name), @field(pb, name))) return false;
                }
                return true;
            },
        }
    }
};

fn cloneField(gpa: Allocator, comptime T: type, v: T) Allocator.Error!T {
    if (T == []const u8) return gpa.dupe(u8, v);
    if (T == []const AtomId) return gpa.dupe(AtomId, v);
    if (@typeInfo(T) == .optional) {
        const child = @typeInfo(T).optional.child;
        return if (v) |inner| try cloneField(gpa, child, inner) else null;
    }
    return v;
}

fn freeField(gpa: Allocator, comptime T: type, v: T) void {
    if (T == []const u8) {
        if (v.len > 0) gpa.free(v);
    } else if (T == []const AtomId) {
        if (v.len > 0) gpa.free(v);
    } else if (@typeInfo(T) == .optional) {
        const child = @typeInfo(T).optional.child;
        if (v) |inner| freeField(gpa, child, inner);
    }
}

pub fn valueEql(comptime T: type, a: T, b: T) bool {
    if (T == []const u8) return std.mem.eql(u8, a, b);
    if (T == []const AtomId) return std.mem.eql(AtomId, a, b);
    if (T == ?[]const AtomId) {
        if (a == null and b == null) return true;
        if (a == null or b == null) return false;
        return std.mem.eql(AtomId, a.?, b.?);
    }
    if (T == f64) {
        if (std.math.isNan(a) and std.math.isNan(b)) return true;
        return a == b;
    }
    switch (@typeInfo(T)) {
        .array => |arr| {
            for (a, b) |x, y| if (!valueEql(arr.child, x, y)) return false;
            return true;
        },
        .optional => |opt| {
            if (a == null and b == null) return true;
            if (a == null or b == null) return false;
            return valueEql(opt.child, a.?, b.?);
        },
        else => return a == b,
    }
}

pub fn writePyString(w: *Io.Writer, s: []const u8) Io.Writer.Error!void {
    try w.writeByte('"');
    for (s) |ch| {
        switch (ch) {
            '\\' => try w.writeAll("\\\\"),
            '"' => try w.writeAll("\\\""),
            '\n' => try w.writeAll("\\n"),
            '\r' => try w.writeAll("\\r"),
            '\t' => try w.writeAll("\\t"),
            else => if (ch < 0x20 or ch == 0x7f) {
                try w.print("\\x{x:0>2}", .{ch});
            } else {
                try w.writeByte(ch);
            },
        }
    }
    try w.writeByte('"');
}

fn writePyFloat(w: *Io.Writer, v: f64) Io.Writer.Error!void {
    if (std.math.isNan(v)) return w.writeAll("float(\"nan\")");
    if (std.math.isPositiveInf(v)) return w.writeAll("float(\"inf\")");
    if (std.math.isNegativeInf(v)) return w.writeAll("float(\"-inf\")");
    try std.json.Stringify.value(v, .{}, w);
}

fn writePyValue(w: *Io.Writer, comptime T: type, v: T) Io.Writer.Error!void {
    if (T == bool) return w.writeAll(if (v) "True" else "False");
    if (T == f64) return writePyFloat(w, v);
    if (T == []const u8) return writePyString(w, v);
    if (T == AtomId or T == FrameId) return w.print("{d}", .{@backingInt(v)});
    if (T == []const AtomId) {
        try w.writeByte('[');
        for (v, 0..) |a, i| {
            if (i > 0) try w.writeAll(", ");
            try w.print("{d}", .{@backingInt(a)});
        }
        return w.writeByte(']');
    }
    switch (@typeInfo(T)) {
        .optional => |opt| {
            if (v) |inner| return writePyValue(w, opt.child, inner);
            return w.writeAll("None");
        },
        .array => |arr| {
            try w.writeByte('[');
            for (v, 0..) |item, i| {
                if (i > 0) try w.writeAll(", ");
                try writePyValue(w, arr.child, item);
            }
            return w.writeByte(']');
        },
        .@"enum" => return writePyString(w, @tagName(v)),
        else => @compileError("unsupported Command field type: " ++ @typeName(T)),
    }
}

const sample_atoms = [_]AtomId{ AtomId.fromZero(0), AtomId.fromZero(4), AtomId.fromZero(11) };

/// Canonical sample of every `Command` variant, used by both formatting tests
/// and the exhaustive CPython round-trip test.
pub fn sampleForTag(tag: Command.Tag) Command {
    return switch (tag) {
        .open => .{ .open = .{ .path = "dir/with \"quotes\"\nand\\slash.xyz", .discard = true, .offer_data = true } },
        .save => .{ .save = .{ .path = "out.traj", .what = .range, .range = .{ FrameId.fromZero(1), FrameId.fromZero(9) } } },
        .reload => .{ .reload = .{ .discard = true } },
        .close => .{ .close = .{} },
        .goto => .{ .goto = .{ .frame = FrameId.fromZero(49) } },
        .play => .{ .play = .{} },
        .pause => .{ .pause = .{} },
        .fps => .{ .fps = .{ .rate = -12.5 } },
        .loop => .{ .loop = .{ .on = false } },
        .interpolate => .{ .interpolate = .{ .on = true } },
        .lock_rotation => .{ .lock_rotation = .{ .on = false } },
        .mark_range => .{ .mark_range = .{ .start = FrameId.fromZero(2), .end = FrameId.fromZero(15) } },
        .clear_range => .{ .clear_range = .{} },
        .select => .{ .select = .{ .atoms = &sample_atoms } },
        .deselect => .{ .deselect = .{ .atoms = sample_atoms[0..1] } },
        .clear_selection => .{ .clear_selection = .{} },
        .select_molecule => .{ .select_molecule = .{} },
        .select_all => .{ .select_all = .{} },
        .cut_bond => .{ .cut_bond = .{ .i = AtomId.fromZero(0), .j = AtomId.fromZero(1) } },
        .restore_cuts => .{ .restore_cuts = .{} },
        .edit_mode => .{ .edit_mode = .{ .mode = .both } },
        .set_distance => .{ .set_distance = .{ .i = AtomId.fromZero(0), .j = AtomId.fromZero(1), .value = 1.85 } },
        .set_angle => .{ .set_angle = .{ .i = AtomId.fromZero(0), .j = AtomId.fromZero(1), .k = AtomId.fromZero(2), .value = 109.5 } },
        .set_dihedral => .{ .set_dihedral = .{ .i = AtomId.fromZero(0), .j = AtomId.fromZero(1), .k = AtomId.fromZero(2), .l = AtomId.fromZero(3), .value = -60.25 } },
        .move => .{ .move = .{ .delta = .{ 1.5, -0.25, 0.0 }, .atoms = sample_atoms[0..2], .base = AtomId.fromZero(0) } },
        .twist => .{ .twist = .{ .degrees = 45.0, .atoms = sample_atoms[1..3], .base = AtomId.fromZero(0), .grabbed = AtomId.fromZero(4) } },
        .rotate => .{ .rotate = .{ .axis = .{ 0, 0, 1 }, .degrees = 90.0, .atoms = sample_atoms[0..2], .pivot = .{ 1.0, 2.0, 3.0 } } },
        .delete => .{ .delete = .{} },
        .paste => .{ .paste = .{ .text = "1\nH\nH 0 0 0\n", .as_new = true, .discard = true } },
        .revert_frame => .{ .revert_frame = .{} },
        .undo => .{ .undo = .{} },
        .redo => .{ .redo = .{} },
        .diff_ref => .{ .diff_ref = .{ .frame = FrameId.fromZero(0) } },
        .clear_diff => .{ .clear_diff = .{} },
        .ref_bonds => .{ .ref_bonds = .{ .on = false } },
        .overlay => .{ .overlay = .{ .on = true } },
        .show_unaligned => .{ .show_unaligned = .{} },
        .bond_coloring => .{ .bond_coloring = .{ .mode = .element } },
        .color_steps => .{ .color_steps = .{ .snap = 0.5 } },
        .longest_bond => .{ .longest_bond = .{ .factor = 1.4 } },
        .hide_weaker => .{ .hide_weaker = .{ .min_character = 0.5 } },
        .reset_bonds => .{ .reset_bonds = .{} },
        .style => .{ .style = .{ .name = .flat_pop } },
        .theme => .{ .theme = .{ .name = .dark } },
        .backdrop => .{ .backdrop = .{ .name = .cells } },
        .outline => .{ .outline = .{ .px = 1.5 } },
        .bg_blur => .{ .bg_blur = .{ .amount = 0.8 } },
        .atom_scale => .{ .atom_scale = .{ .scale = 1.25 } },
        .bond_radius => .{ .bond_radius = .{ .radius = 0.12 } },
        .unit_cell => .{ .unit_cell = .{ .on = false } },
        .atom_numbers => .{ .atom_numbers = .{ .on = false } },
        .element_labels => .{ .element_labels = .{ .on = false } },
        .reset_display => .{ .reset_display = .{} },
        .fit => .{ .fit = .{} },
        .orbit => .{ .orbit = .{ .dx = 12.5, .dy = -4.25 } },
        .pan => .{ .pan = .{ .dx = -3.0, .dy = 7.5 } },
        .zoom => .{ .zoom = .{ .steps = 2.0 } },
        .attach_data => .{ .attach_data = .{ .path = "COLVAR" } },
        .detach_data => .{ .detach_data = .{ .source = "COLVAR" } },
        .add_lane => .{ .add_lane = .{ .source = "COLVAR", .variable = "metad.bias" } },
        .remove_lane => .{ .remove_lane = .{ .source = "COLVAR", .variable = "metad.bias" } },
        .lane_dots => .{ .lane_dots = .{ .source = "COLVAR", .variable = "metad.bias", .on = false } },
        .show_energy => .{ .show_energy = .{ .on = false } },
        .set_time_unit => .{ .set_time_unit = .{ .source = "COLVAR", .unit = .ps } },
        .confirm_alignment => .{ .confirm_alignment = .{ .source = "COLVAR" } },
        .reset_alignment => .{ .reset_alignment = .{ .source = "COLVAR" } },
        .set_alignment_rule => .{ .set_alignment_rule = .{ .source = "COLVAR", .rule = .energies } },
        .set_alignment => .{ .set_alignment = .{ .source = "COLVAR", .offset = 0.0, .frames_per_sample = 10.0 } },
        .set_axis => .{ .set_axis = .{ .name = "time", .source = "COLVAR" } },
        .view_window => .{ .view_window = .{ .start = 10.0, .end = 250.5 } },
        .fit_scales => .{ .fit_scales = .{} },
        .reset_scales => .{ .reset_scales = .{} },
        .find => .{ .find = .{ .expr = "d(1, 2) < 2.5 and energy < -10", .start = FrameId.fromZero(1), .end = FrameId.fromZero(9) } },
        .clear_find => .{ .clear_find = .{} },
        .next_match => .{ .next_match = .{} },
        .prev_match => .{ .prev_match = .{} },
        .add_variable => .{ .add_variable = .{ .expr = "d(1, 2)", .name = "bond", .unit = "Å", .plot = false } },
        .remove_variable => .{ .remove_variable = .{ .name = "bond" } },
        .variable_lane => .{ .variable_lane = .{ .name = "bond", .on = false } },
        .variable_dots => .{ .variable_dots = .{ .name = "bond", .on = false } },
    };
}

const testing = std.testing;

fn fmtBuf(buf: []u8, cmd: Command) ![]const u8 {
    var w: Io.Writer = .fixed(buf);
    try cmd.formatPython(&w);
    return w.buffered();
}

test "AtomId and FrameId convert between 0-based and 1-based safely" {
    try testing.expectEqual(@as(u32, 1), @backingInt(AtomId.fromZero(0)));
    try testing.expectEqual(@as(?u32, 0), AtomId.fromZero(0).toZero());
    try testing.expectEqual(@as(?u32, null), (@as(AtomId, @fromBackingInt(@intCast(0)))).toZero());

    try testing.expectEqual(@as(usize, 50), @backingInt(FrameId.fromZero(49)));
    try testing.expectEqual(@as(?usize, 49), FrameId.fromZero(49).toZero());
    try testing.expectEqual(@as(?usize, null), (@as(FrameId, @fromBackingInt(@intCast(0)))).toZero());
}

test "formatPython emits crisp Python for required, defaulted, and escaped args" {
    var buf: [512]u8 = undefined;

    try testing.expectEqualStrings(
        "cv.open(\"mol.xyz\")",
        try fmtBuf(&buf, .{ .open = .{ .path = "mol.xyz" } }),
    );
    try testing.expectEqualStrings(
        "cv.open(\"a\\\\b\\n\\\"c\\\"\", discard=True)",
        try fmtBuf(&buf, .{ .open = .{ .path = "a\\b\n\"c\"", .discard = true } }),
    );
    try testing.expectEqualStrings(
        "cv.select([1, 5, 12])",
        try fmtBuf(&buf, .{ .select = .{ .atoms = &.{ AtomId.fromZero(0), AtomId.fromZero(4), AtomId.fromZero(11) } } }),
    );
    try testing.expectEqualStrings(
        "cv.set_distance(1, 2, 1.8)",
        try fmtBuf(&buf, .{ .set_distance = .{ .i = AtomId.fromZero(0), .j = AtomId.fromZero(1), .value = 1.8 } }),
    );
    try testing.expectEqualStrings(
        "cv.style(\"flat_pop\")",
        try fmtBuf(&buf, .{ .style = .{ .name = .flat_pop } }),
    );
    try testing.expectEqualStrings(
        "cv.loop()",
        try fmtBuf(&buf, .{ .loop = .{ .on = true } }),
    );
    try testing.expectEqualStrings(
        "cv.loop(on=False)",
        try fmtBuf(&buf, .{ .loop = .{ .on = false } }),
    );
    try testing.expectEqualStrings(
        "cv.save(\"out.traj\", what=\"range\", range=[2, 10])",
        try fmtBuf(&buf, .{ .save = .{ .path = "out.traj", .what = .range, .range = .{ FrameId.fromZero(1), FrameId.fromZero(9) } } }),
    );
    try testing.expectEqualStrings(
        "cv.save(\"matches.traj\", what=\"matches\")",
        try fmtBuf(&buf, .{ .save = .{ .path = "matches.traj", .what = .matches } }),
    );
    try testing.expectEqualStrings(
        "cv.add_variable(\"d(1, 2)\")",
        try fmtBuf(&buf, .{ .add_variable = .{ .expr = "d(1, 2)" } }),
    );
    try testing.expectEqualStrings(
        "cv.add_variable(\"d(1, 2)\", name=\"bond\", unit=\"Å\", plot=False)",
        try fmtBuf(&buf, .{ .add_variable = .{ .expr = "d(1, 2)", .name = "bond", .unit = "Å", .plot = false } }),
    );
    try testing.expectEqualStrings(
        "cv.remove_variable(\"bond\")",
        try fmtBuf(&buf, .{ .remove_variable = .{ .name = "bond" } }),
    );
    try testing.expectEqualStrings(
        "cv.variable_lane(\"bond\", on=False)",
        try fmtBuf(&buf, .{ .variable_lane = .{ .name = "bond", .on = false } }),
    );
    try testing.expectEqualStrings(
        "cv.variable_dots(\"bond\")",
        try fmtBuf(&buf, .{ .variable_dots = .{ .name = "bond", .on = true } }),
    );
}

test "every Command variant formats, clones, compares, and reports verbose status" {
    var buf: [512]u8 = undefined;
    for (std.enums.values(Command.Tag)) |tag| {
        const sample = sampleForTag(tag);
        const formatted = try fmtBuf(&buf, sample);
        try testing.expect(std.mem.startsWith(u8, formatted, "cv."));
        try testing.expect(std.mem.endsWith(u8, formatted, ")"));

        var cloned = try sample.clone(testing.allocator);
        defer cloned.deinit(testing.allocator);
        try testing.expect(sample.eql(cloned));

        const expected_verbose = tag == .orbit or tag == .pan or tag == .zoom;
        try testing.expectEqual(expected_verbose, sample.isVerboseOnly());
    }
}

test "Command.clone handles OOM without leaking" {
    const sample = sampleForTag(.move);
    var fail_index: usize = 0;
    while (true) : (fail_index += 1) {
        var failing: testing.FailingAllocator = .init(testing.allocator, .{ .fail_index = fail_index });
        var cloned = sample.clone(failing.allocator()) catch |e| {
            try testing.expectEqual(error.OutOfMemory, e);
            continue;
        };
        cloned.deinit(failing.allocator());
        break;
    }
    try testing.expect(fail_index > 0);
}
