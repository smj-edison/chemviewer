//! Headless Console log buffer, ANSI escape stripping, input history, and
//! script export (D36).
const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const commands = @import("commands.zig");
const Command = commands.Command;

pub const Kind = enum {
    /// Echoed command (`cv.select([1, 2])`).
    command,
    /// User-typed Python submitted in the console.
    input,
    /// Standard output / command result.
    output,
    /// Error, refusal, or Python traceback.
    err,
};

pub const Entry = struct {
    kind: Kind,
    text: []u8,
    verbose: bool = false,
};

pub const Console = struct {
    gpa: Allocator,
    entries: std.ArrayList(Entry) = .empty,
    history: std.ArrayList([]u8) = .empty,
    /// Position while browsing input history (`null` = editing fresh draft).
    history_cursor: ?usize = null,
    draft: []u8 = &.{},
    verbose: bool = false,
    max_entries: usize = 4000,
    max_history: usize = 500,
    /// Incremented whenever new entries are appended so the UI knows to scroll.
    generation: u64 = 0,

    pub fn init(gpa: Allocator) Console {
        return .{ .gpa = gpa };
    }

    pub fn deinit(c: *Console) void {
        c.clear();
        c.entries.deinit(c.gpa);
        for (c.history.items) |h| c.gpa.free(h);
        c.history.deinit(c.gpa);
        if (c.draft.len > 0) c.gpa.free(c.draft);
    }

    pub fn clear(c: *Console) void {
        for (c.entries.items) |e| c.gpa.free(e.text);
        c.entries.clearRetainingCapacity();
        c.generation += 1;
    }

    /// Append a line/block to the log, stripping ANSI escape sequences.
    pub fn append(c: *Console, kind: Kind, raw_text: []const u8, verbose: bool) Allocator.Error!void {
        if (verbose and !c.verbose) return;
        const clean = try stripAnsi(c.gpa, raw_text);
        errdefer c.gpa.free(clean);
        try c.entries.ensureUnusedCapacity(c.gpa, 1);
        if (c.entries.items.len >= c.max_entries and c.max_entries > 0) {
            c.gpa.free(c.entries.items[0].text);
            _ = c.entries.orderedRemove(0);
        }
        c.entries.appendAssumeCapacity(.{ .kind = kind, .text = clean, .verbose = verbose });
        c.generation += 1;
    }

    /// Format and echo a command into the console log, honouring `Verbose`.
    pub fn recordCommand(c: *Console, cmd: Command, verbose_step: bool) Allocator.Error!void {
        const is_verbose = verbose_step or cmd.isVerboseOnly();
        if (is_verbose and !c.verbose) return;
        var out: Io.Writer.Allocating = .init(c.gpa);
        defer out.deinit();
        cmd.formatPython(&out.writer) catch return error.OutOfMemory;
        try c.append(.command, out.written(), is_verbose);
    }

    /// Record user-submitted Python code in both the log and input history.
    pub fn recordInput(c: *Console, code: []const u8) Allocator.Error!void {
        const trimmed = std.mem.trim(u8, code, " \t\r\n");
        if (trimmed.len == 0) return;

        // Allocate everything fallible before mutating history/draft/entries so OOM preserves state.
        const entry_text = try stripAnsi(c.gpa, trimmed);
        errdefer c.gpa.free(entry_text);
        try c.entries.ensureUnusedCapacity(c.gpa, 1);

        const same_as_last = c.history.items.len > 0 and std.mem.eql(u8, c.history.items[c.history.items.len - 1], trimmed);
        const hist_copy: ?[]u8 = if (!same_as_last) blk: {
            const copy = try c.gpa.dupe(u8, trimmed);
            errdefer c.gpa.free(copy);
            try c.history.ensureUnusedCapacity(c.gpa, 1);
            break :blk copy;
        } else null;

        if (hist_copy) |copy| {
            if (c.history.items.len >= c.max_history and c.max_history > 0) {
                c.gpa.free(c.history.items[0]);
                _ = c.history.orderedRemove(0);
            }
            c.history.appendAssumeCapacity(copy);
        }
        c.history_cursor = null;
        if (c.draft.len > 0) {
            c.gpa.free(c.draft);
            c.draft = &.{};
        }
        if (c.entries.items.len >= c.max_entries and c.max_entries > 0) {
            c.gpa.free(c.entries.items[0].text);
            _ = c.entries.orderedRemove(0);
        }
        c.entries.appendAssumeCapacity(.{ .kind = .input, .text = entry_text, .verbose = false });
        c.generation += 1;
    }

    /// Move backward in input history (Up arrow), saving `current_input` as draft on first step.
    pub fn historyPrev(c: *Console, current_input: []const u8) Allocator.Error!?[]const u8 {
        if (c.history.items.len == 0) return null;
        if (c.history_cursor) |cur| {
            if (cur == 0) return c.history.items[0];
            c.history_cursor = cur - 1;
        } else {
            const new_draft: []u8 = if (current_input.len > 0) try c.gpa.dupe(u8, current_input) else &.{};
            if (c.draft.len > 0) c.gpa.free(c.draft);
            c.draft = new_draft;
            c.history_cursor = c.history.items.len - 1;
        }
        return c.history.items[c.history_cursor.?];
    }

    /// Move forward in input history (Down arrow), restoring the saved draft past the end.
    pub fn historyNext(c: *Console) ?[]const u8 {
        const cur = c.history_cursor orelse return null;
        if (cur + 1 < c.history.items.len) {
            c.history_cursor = cur + 1;
            return c.history.items[cur + 1];
        }
        c.history_cursor = null;
        return c.draft;
    }

    /// Write all echoed commands as a runnable Python script.
    pub fn writeScript(c: *const Console, w: *Io.Writer) Io.Writer.Error!void {
        for (c.entries.items) |e| {
            if (e.kind != .command) continue;
            try w.writeAll(e.text);
            try w.writeByte('\n');
        }
    }
};

/// Strip ANSI CSI (including SGR colours), OSC, and 2-byte ESC sequences.
pub fn stripAnsi(gpa: Allocator, raw: []const u8) Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    try out.ensureTotalCapacity(gpa, raw.len);

    var i: usize = 0;
    while (i < raw.len) {
        if (raw[i] != 0x1b) {
            out.appendAssumeCapacity(raw[i]);
            i += 1;
            continue;
        }
        if (i + 1 >= raw.len) break;
        const next = raw[i + 1];
        if (next == '[') {
            // CSI: ESC [ params intermediates final (0x40..0x7E)
            i += 2;
            while (i < raw.len and !(raw[i] >= 0x40 and raw[i] <= 0x7e)) i += 1;
            if (i < raw.len) i += 1;
        } else if (next == ']') {
            // OSC: ESC ] ... (BEL or ST = ESC \)
            i += 2;
            while (i < raw.len) {
                if (raw[i] == 0x07) {
                    i += 1;
                    break;
                }
                if (raw[i] == 0x1b and i + 1 < raw.len and raw[i + 1] == '\\') {
                    i += 2;
                    break;
                }
                i += 1;
            }
        } else {
            // 2-byte escape
            i += 2;
        }
    }
    return out.toOwnedSlice(gpa);
}

const testing = std.testing;

test "stripAnsi removes SGR colours, CSI, and OSC sequences cleanly" {
    const cases = [_][2][]const u8{
        .{ "plain text\n", "plain text\n" },
        .{ "\x1b[31mError:\x1b[0m bad atom", "Error: bad atom" },
        .{ "\x1b[1;38;5;208mWarning\x1b[m ok", "Warning ok" },
        .{ "\x1b]0;window title\x07hello\x1b]8;;https://example.com\x1b\\link\x1b]8;;\x1b\\", "hellolink" },
        .{ "cut off \x1b[31", "cut off " },
    };
    for (cases) |tc| {
        const got = try stripAnsi(testing.allocator, tc[0]);
        defer testing.allocator.free(got);
        try testing.expectEqualStrings(tc[1], got);
    }
}

test "Console records commands with Verbose filter and exports runnable script" {
    var con: Console = .init(testing.allocator);
    defer con.deinit();

    try con.recordCommand(.{ .select = .{ .atoms = &.{ commands.AtomId.fromZero(0), commands.AtomId.fromZero(1) } } }, false);
    // Camera moves and intermediate gesture steps are skipped unless verbose is on.
    try con.recordCommand(.{ .orbit = .{ .dx = 10, .dy = -5 } }, false);
    try con.recordCommand(.{ .set_distance = .{ .i = commands.AtomId.fromZero(0), .j = commands.AtomId.fromZero(1), .value = 1.6 } }, true);
    try con.append(.output, "\x1b[32m1.600\x1b[0m", false);

    try testing.expectEqual(@as(usize, 2), con.entries.items.len);
    try testing.expectEqualStrings("cv.select([1, 2])", con.entries.items[0].text);
    try testing.expectEqualStrings("1.600", con.entries.items[1].text);

    con.verbose = true;
    try con.recordCommand(.{ .orbit = .{ .dx = 10, .dy = -5 } }, false);
    try testing.expectEqual(@as(usize, 3), con.entries.items.len);
    try testing.expectEqualStrings("cv.orbit(10, -5)", con.entries.items[2].text);

    var buf: [256]u8 = undefined;
    var w: Io.Writer = .fixed(&buf);
    try con.writeScript(&w);
    try testing.expectEqualStrings("cv.select([1, 2])\ncv.orbit(10, -5)\n", w.buffered());
}

test "Console input history deduplicates and preserves draft" {
    var con: Console = .init(testing.allocator);
    defer con.deinit();

    try con.recordInput("cv.frame()");
    try con.recordInput("cv.frame()");
    try con.recordInput("cv.select([1])");
    try testing.expectEqual(@as(usize, 2), con.history.items.len);

    try testing.expectEqualStrings("cv.select([1])", (try con.historyPrev("partial")).?);
    try testing.expectEqualStrings("cv.frame()", (try con.historyPrev("ignored")).?);
    try testing.expectEqualStrings("cv.frame()", (try con.historyPrev("ignored")).?);
    try testing.expectEqualStrings("cv.select([1])", con.historyNext().?);
    try testing.expectEqualStrings("partial", con.historyNext().?);
    try testing.expectEqual(@as(?[]const u8, null), con.historyNext());
}

test "Console enforces max_entries bound" {
    var con: Console = .init(testing.allocator);
    defer con.deinit();
    con.max_entries = 2;

    try con.append(.output, "a", false);
    try con.append(.output, "b", false);
    try con.append(.output, "c", false);

    try testing.expectEqual(@as(usize, 2), con.entries.items.len);
    try testing.expectEqualStrings("b", con.entries.items[0].text);
    try testing.expectEqualStrings("c", con.entries.items[1].text);
}

test "Console preserves state without double-free on OOM in historyPrev and recordInput" {
    var failing = testing.FailingAllocator.init(testing.allocator, .{});
    var con: Console = .init(failing.allocator());
    defer con.deinit();

    try con.recordInput("first");
    _ = try con.historyPrev("draft_one");
    _ = con.historyNext();
    try testing.expectEqualStrings("draft_one", con.draft);

    // Force OOM inside historyPrev when saving a new draft: old draft stays valid and clean.
    failing.fail_index = failing.alloc_index;
    try testing.expectError(error.OutOfMemory, con.historyPrev("draft_two"));
    try testing.expectEqualStrings("draft_one", con.draft);
    try testing.expectEqual(@as(?usize, null), con.history_cursor);

    // Force OOM inside recordInput: history and draft stay untouched.
    failing.fail_index = failing.alloc_index;
    try testing.expectError(error.OutOfMemory, con.recordInput("second"));
    try testing.expectEqual(@as(usize, 1), con.history.items.len);
    try testing.expectEqualStrings("draft_one", con.draft);
}
