//! Saving frames, with their edits, as an XYZ or ASE trajectory (.traj) file.
//! Runs on a background `std.Io` task so a long trajectory doesn't hold up the UI.
//! Edited frames are snapshotted at save start so the worker never touches `EditSession`;
//! the atomic file replaces the target and edits are marked saved only when the UI
//! collects a successful result.
const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Frame = @import("core/structure.zig").Frame;
const EditSession = @import("edit.zig").EditSession;
const Signal = @import("signal.zig").Signal;
const source_mod = @import("source.zig");
const Source = source_mod.Source;
const xyz = @import("formats/xyz.zig");
const traj = @import("formats/traj.zig");

pub const Format = enum {
    xyz,
    traj,

    pub fn label(f: Format) [:0]const u8 {
        return switch (f) {
            .xyz => "XYZ",
            .traj => "ASE trajectory",
        };
    }

    pub fn extension(f: Format) [:0]const u8 {
        return switch (f) {
            .xyz => "xyz",
            .traj => "traj",
        };
    }

    /// Filter order for the save dialog: ASE `.traj` first when the open file
    /// is already one, otherwise XYZ first.
    pub fn dialogOrder(source_format: source_mod.Format) [2]Format {
        return if (source_format == .ase_traj) .{ .traj, .xyz } else .{ .xyz, .traj };
    }
};

/// Hartree to eV (CODATA 2018/2022, matching ASE's `ase.units.Hartree`).
pub const hartree_to_ev: f64 = 27.211386245988;

pub const Options = struct {
    format: Format = .xyz,
    /// Multiplied into `Frame.energy` when writing `.traj` (e.g. Eh -> eV).
    energy_scale: f64 = 1,
    /// Optional one-shot signal fired when the worker finishes, fails, or is cancelled.
    /// `Saving` acquires its own reference and releases it in `deinit`.
    signal: ?*Signal = null,
    /// Optional wakeup callback invoked right after firing `signal` (e.g. SDL event wake).
    wake_fn: ?*const fn (?*anyopaque) void = null,
    wake_ctx: ?*anyopaque = null,
};

/// Choose output format from `path`'s extension, falling back to `default`
/// when `path` has no recognised save extension.
pub fn formatForPath(path: []const u8, default: Format) Format {
    const ext = std.fs.path.extension(path);
    if (std.ascii.eqlIgnoreCase(ext, ".traj")) return .traj;
    if (std.ascii.eqlIgnoreCase(ext, ".xyz") or std.ascii.eqlIgnoreCase(ext, ".extxyz")) return .xyz;
    return default;
}

/// Choose output format from a save dialog's returned `path` and selected
/// `filter` index into `order` (or `< 0` if the platform did not report one).
///
/// If the user explicitly switched the filter away from the default (`filter > 0`),
/// honour the chosen filter even if the platform kept the pre-filled extension;
/// otherwise let an explicit `.xyz`/`.traj` extension override the default filter.
pub fn resolveDialog(path: []const u8, filter: i32, order: [2]Format) Format {
    if (filter > 0 and filter < order.len) return order[@intCast(filter)];
    return formatForPath(path, order[0]);
}

/// Energy multiplier when writing frames from `source_format` into `out_format`.
/// ASE `.traj` stores energies in eV, so Hartree QM outputs are converted.
pub fn energyScale(source_format: source_mod.Format, out_format: Format) f64 {
    return switch (out_format) {
        .xyz => 1,
        .traj => switch (source_format) {
            .gaussian_input, .gaussian_output, .orca_input, .orca_output => hartree_to_ev,
            .ase_traj, .xyz => 1,
        },
    };
}

pub const What = union(enum) {
    frame: usize,
    /// The frames with unsaved edits.
    unsaved,
    /// The whole trajectory.
    all,
    /// From one frame to another, both included.
    range: [2]usize,
    /// Explicit 0-based matching frame indices (cloned by `Saving.startWith`).
    matches: []const usize,
};

pub const Written = struct {
    index: usize,
    hash: u64,
};

pub const Result = union(enum) {
    ok: struct {
        /// Edited frames that were written, with their content hash at save start.
        /// Apply on the UI thread via `Saving.applySaved(session, ok.written)`.
        written: []Written,
        /// Frames that could not be read from the source and were omitted.
        skipped: usize,
    },
    cancelled,
    failed: anyerror,

    pub fn deinit(r: *Result, gpa: Allocator) void {
        switch (r.*) {
            .ok => |ok| gpa.free(ok.written),
            .cancelled, .failed => {},
        }
        r.* = .cancelled;
    }
};

pub const Saving = struct {
    gpa: Allocator,
    io: Io,
    source: *const Source,
    path: []u8,
    energy_scale: f64,
    atomic: Io.File.Atomic,
    buf: [64 * 1024]u8,
    writer: Io.File.Writer,
    backend: Backend,
    /// Snapshot of edited frames and their content hashes taken at `startWith`.
    edited_map: std.AutoHashMapUnmanaged(usize, EditedEntry),
    /// Which frames (null = all of them from `first` on).
    list: ?[]usize,
    first: usize = 0,
    total: usize,
    /// Frames written so far by the background worker, out of `total`.
    completed: std.atomic.Value(usize) = .init(0),
    /// Set by the worker right before returning (enables non-blocking `collect`).
    done: Io.Event = .unset,
    signal: ?*Signal = null,
    wake_fn: ?*const fn (?*anyopaque) void = null,
    wake_ctx: ?*anyopaque = null,
    future: ?Io.Future(Result) = null,

    const Backend = union(Format) {
        xyz: void,
        traj: traj.Writer,
    };

    const EditedEntry = struct {
        frame: Frame,
        hash: u64,
    };

    /// Until `deinit`, `source` must stay alive; `session` is snapshotted up front
    /// and never touched from the worker thread.
    pub fn start(gpa: Allocator, io: Io, source: *const Source, session: *const EditSession, what: What, path: []const u8) !*Saving {
        return startWith(gpa, io, source, session, what, path, .{ .format = formatForPath(path, .xyz) });
    }

    /// Until `deinit`, `source` must stay alive; `session` is snapshotted up front
    /// and never touched from the worker thread.
    pub fn startWith(
        gpa: Allocator,
        io: Io,
        source: *const Source,
        session: *const EditSession,
        what: What,
        path: []const u8,
        options: Options,
    ) !*Saving {
        const n = source.frameCount();
        const list: ?[]usize = switch (what) {
            .frame => |i| blk: {
                if (i >= n) return error.FrameOutOfRange;
                break :blk try gpa.dupe(usize, &.{i});
            },
            .unsaved => blk: {
                const l = try session.unsaved(gpa);
                if (l.len == 0) {
                    gpa.free(l);
                    return error.NothingToSave;
                }
                break :blk l;
            },
            .matches => |indices| blk: {
                if (indices.len == 0) return error.NothingToSave;
                for (indices) |i| if (i >= n) return error.FrameOutOfRange;
                break :blk try gpa.dupe(usize, indices);
            },
            .all, .range => null,
        };
        errdefer if (list) |l| gpa.free(l);

        const first, const count = switch (what) {
            .range => |r| .{ @min(r[0], r[1], n), @min(@max(r[0], r[1]) + 1, n) -| @min(r[0], r[1]) },
            else => .{ 0, n },
        };
        const total = if (list) |l| l.len else count;
        if (total == 0) return error.NothingToSave;

        var edited_map: std.AutoHashMapUnmanaged(usize, EditedEntry) = .empty;
        errdefer freeEditedMap(gpa, &edited_map);
        {
            const snaps = try session.cloneEdited(gpa);
            defer gpa.free(snaps);
            var transferred: usize = 0;
            errdefer for (snaps[transferred..]) |*e| e.frame.deinit(gpa);
            try edited_map.ensureTotalCapacity(gpa, @intCast(snaps.len));
            for (snaps) |snap| {
                const hash = EditSession.contentHash(snap.frame);
                edited_map.putAssumeCapacityNoClobber(snap.index, .{
                    .frame = snap.frame,
                    .hash = hash,
                });
                transferred += 1;
            }
        }

        const own_path = try gpa.dupe(u8, path);
        errdefer gpa.free(own_path);

        const s = try gpa.create(Saving);
        errdefer gpa.destroy(s);

        const atomic = try Io.Dir.cwd().createFileAtomic(io, own_path, .{ .replace = true });
        s.* = .{
            .gpa = gpa,
            .io = io,
            .source = source,
            .path = own_path,
            .energy_scale = options.energy_scale,
            .atomic = atomic,
            .buf = undefined,
            .writer = undefined,
            .backend = .xyz,
            .edited_map = edited_map,
            .list = list,
            .first = first,
            .total = total,
            .wake_fn = options.wake_fn,
            .wake_ctx = options.wake_ctx,
        };
        errdefer s.atomic.deinit(io);

        s.writer = s.atomic.file.writer(io, &s.buf);
        s.backend = switch (options.format) {
            .xyz => .xyz,
            .traj => .{ .traj = try traj.Writer.init(gpa, &s.writer.interface) },
        };
        errdefer switch (s.backend) {
            .xyz => {},
            .traj => |*tw| tw.deinit(),
        };

        const sig = if (options.signal) |sg| sg.acquire() else null;
        errdefer if (sig) |sg| sg.release(gpa);
        s.signal = sig;

        s.future = try io.concurrent(runWorker, .{s});
        return s;
    }

    /// Without having collected a successful result, nothing is left of the file.
    pub fn deinit(s: *Saving) void {
        s.cancel();
        switch (s.backend) {
            .xyz => {},
            .traj => |*tw| tw.deinit(),
        }
        s.atomic.deinit(s.io);
        freeEditedMap(s.gpa, &s.edited_map);
        if (s.list) |l| s.gpa.free(l);
        s.gpa.free(s.path);
        if (s.signal) |sig| sig.release(s.gpa);
        s.gpa.destroy(s);
    }

    pub fn isDone(s: *const Saving) bool {
        return s.done.isSet();
    }

    pub fn progress(s: *const Saving) usize {
        return s.completed.load(.acquire);
    }

    /// Non-blocking collection for the UI loop. Returns `null` while the worker
    /// is still running; once complete, replaces the target file atomically if
    /// `.ok` and returns the owned `Result` (caller must call `res.deinit(gpa)`).
    pub fn collect(s: *Saving) ?Result {
        if (!s.done.isSet()) return null;
        var fut = s.future orelse return null;
        s.future = null;
        return s.finalize(fut.await(s.io));
    }

    /// Block until the worker completes, atomically replacing the target file if
    /// `.ok`. Caller owns the returned `Result` and must call `res.deinit(gpa)`.
    pub fn wait(s: *Saving) Result {
        var fut = s.future orelse return .cancelled;
        s.future = null;
        return s.finalize(fut.await(s.io));
    }

    /// Request cooperative cancellation and join the background worker.
    /// Does not replace the target file. Idempotent.
    pub fn cancel(s: *Saving) void {
        if (s.future) |*fut| {
            var res = fut.cancel(s.io);
            res.deinit(s.gpa);
            s.future = null;
        }
    }

    /// Mark saved edits on the UI thread after collecting an `.ok` result.
    pub fn applySaved(session: *EditSession, written: []const Written) void {
        for (written) |w| session.markSaved(w.index, w.hash);
    }

    fn finalize(s: *Saving, raw: Result) Result {
        var res = raw;
        switch (res) {
            .ok => {
                s.atomic.replace(s.io) catch |e| {
                    res.deinit(s.gpa);
                    return .{ .failed = e };
                };
            },
            .cancelled, .failed => {},
        }
        return res;
    }

    fn runWorker(s: *Saving) Result {
        defer {
            s.done.set(s.io);
            if (s.signal) |sig| sig.fire(s.io);
            if (s.wake_fn) |wake| wake(s.wake_ctx);
        }
        var written: std.ArrayList(Written) = .empty;
        errdefer written.deinit(s.gpa);

        var skipped: usize = 0;
        for (0..s.total) |i| {
            s.io.checkCancel() catch {
                written.deinit(s.gpa);
                return .cancelled;
            };
            const index = if (s.list) |l| l[i] else s.first + i;
            s.writeFrame(index, &written, &skipped) catch |e| {
                written.deinit(s.gpa);
                return s.classifyError(e);
            };
            s.completed.store(i + 1, .release);
        }
        if (skipped == s.total) {
            written.deinit(s.gpa);
            return .{ .failed = error.NothingToSave };
        }
        switch (s.backend) {
            .xyz => s.writer.interface.flush() catch |e| {
                written.deinit(s.gpa);
                return s.classifyError(e);
            },
            .traj => |*tw| tw.finish(s.io, s.atomic.file) catch |e| {
                written.deinit(s.gpa);
                return s.classifyError(e);
            },
        }
        const owned = written.toOwnedSlice(s.gpa) catch |e| {
            written.deinit(s.gpa);
            return .{ .failed = e };
        };
        return .{ .ok = .{ .written = owned, .skipped = skipped } };
    }

    fn classifyError(s: *const Saving, e: anyerror) Result {
        if (e == error.Canceled) return .cancelled;
        if (e == error.WriteFailed) {
            if (s.writer.err) |we| {
                if (we == error.Canceled) return .cancelled;
                return .{ .failed = we };
            }
        }
        return .{ .failed = e };
    }

    fn writeFrame(s: *Saving, index: usize, written: *std.ArrayList(Written), skipped: *usize) !void {
        if (s.edited_map.get(index)) |ed| {
            try written.append(s.gpa, .{ .index = index, .hash = ed.hash });
            return s.emitFrame(ed.frame);
        }
        var f = s.source.loadFrame(s.io, s.gpa, index) catch |e| switch (e) {
            error.OutOfMemory, error.Canceled => return e,
            else => {
                skipped.* += 1;
                return;
            },
        };
        defer f.deinit(s.gpa);
        try s.emitFrame(f);
    }

    fn emitFrame(s: *Saving, f: Frame) !void {
        switch (s.backend) {
            .xyz => return xyz.write(&s.writer.interface, f),
            .traj => |*tw| {
                var out = f;
                if (out.energy) |e| out.energy = e * s.energy_scale;
                return tw.writeFrame(out);
            },
        }
    }

    fn freeEditedMap(gpa: Allocator, map: *std.AutoHashMapUnmanaged(usize, EditedEntry)) void {
        var it = map.valueIterator();
        while (it.next()) |entry| entry.frame.deinit(gpa);
        map.deinit(gpa);
    }
};

const testing = std.testing;

const TestSaving = struct {
    tmp: testing.TmpDir,
    source: Source,
    session: EditSession,
    path: []u8,

    fn init() !TestSaving {
        const frames = try xyz.parseAll(testing.allocator, "1\na\nH 0 0 0\n1\nb\nH 1 0 0\n1\nc\nH 2 0 0\n");
        const tmp = testing.tmpDir(.{});
        return .{
            .tmp = tmp,
            .source = .{ .memory = frames },
            .session = .init(testing.allocator),
            .path = try std.fmt.allocPrint(testing.allocator, ".zig-cache/tmp/{s}/out.xyz", .{&tmp.sub_path}),
        };
    }

    fn deinit(t: *TestSaving) void {
        t.session.deinit();
        t.source.deinit(testing.io, testing.allocator);
        testing.allocator.free(t.path);
        t.tmp.cleanup();
    }

    fn edit(t: *TestSaving, index: usize, x: f32) !void {
        var tx = try t.session.begin(index, t.source.memory[index]);
        defer tx.deinit();
        tx.atoms.positions[0][0] = x;
        try testing.expect(try tx.commit());
    }

    fn start(t: *TestSaving, what: What) !*Saving {
        return Saving.start(testing.allocator, testing.io, &t.source, &t.session, what, t.path);
    }

    fn save(t: *TestSaving, what: What) !void {
        const s = try t.start(what);
        defer s.deinit();
        var res = s.wait();
        defer res.deinit(testing.allocator);
        switch (res) {
            .ok => |ok| Saving.applySaved(&t.session, ok.written),
            .cancelled => return error.Canceled,
            .failed => |e| return e,
        }
    }

    /// The file has frames with these x.
    fn expectSaved(t: *TestSaving, want: []const f32) !void {
        const text = try Io.Dir.cwd().readFileAlloc(testing.io, t.path, testing.allocator, .unlimited);
        defer testing.allocator.free(text);
        const frames = try xyz.parseAll(testing.allocator, text);
        defer {
            for (frames) |*f| f.deinit(testing.allocator);
            testing.allocator.free(frames);
        }
        try testing.expectEqual(want.len, frames.len);
        for (want, frames) |x, f| try testing.expectEqual(x, f.positions[0][0]);
    }

    fn expectUnsaved(t: *TestSaving, want: []const usize) !void {
        const list = try t.session.unsaved(testing.allocator);
        defer testing.allocator.free(list);
        try testing.expectEqualSlices(usize, want, list);
    }
};

test "saving a range: its frames, with their edits, whichever way it was drawn" {
    var t: TestSaving = try .init();
    defer t.deinit();
    try t.edit(2, 7);
    try t.save(.{ .range = .{ 1, 2 } });
    try t.expectSaved(&.{ 1, 7 });
    try t.expectUnsaved(&.{});
    try t.save(.{ .range = .{ 1, 0 } });
    try t.expectSaved(&.{ 0, 1 });
    // Past the end, as far as there are frames.
    try t.save(.{ .range = .{ 2, 9 } });
    try t.expectSaved(&.{7});
}

test "saving one frame, the unsaved ones, or all" {
    var t: TestSaving = try .init();
    defer t.deinit();
    try t.edit(2, 7);
    try t.edit(0, 5);
    try t.expectUnsaved(&.{ 0, 2 });
    try t.save(.{ .frame = 1 });
    try t.expectSaved(&.{1});
    try t.expectUnsaved(&.{ 0, 2 });
    try t.save(.{ .frame = 2 });
    try t.expectSaved(&.{7});
    try t.expectUnsaved(&.{0});
    try t.edit(2, 8);
    try t.expectUnsaved(&.{ 0, 2 });
    try t.save(.unsaved);
    try t.expectSaved(&.{ 5, 8 });
    try t.expectUnsaved(&.{});
    try t.edit(1, 9);
    try t.save(.all);
    try t.expectSaved(&.{ 5, 9, 8 });
    try t.expectUnsaved(&.{});
}

test "undoing back to what was saved is saved, and beyond it isn't an edit" {
    var t: TestSaving = try .init();
    defer t.deinit();
    var p: @import("picks.zig").Picks = .{};
    try t.edit(0, 5);
    try t.save(.unsaved);
    try t.edit(0, 6);
    try t.expectUnsaved(&.{0});
    _ = try t.session.undo(&p);
    try t.expectUnsaved(&.{});
    _ = try t.session.undo(&p);
    try t.expectUnsaved(&.{});
}

test "a save that isn't finished leaves the old file, and the edits unsaved" {
    var t: TestSaving = try .init();
    defer t.deinit();
    try t.save(.all);
    try t.edit(0, 5);
    const s = try t.start(.all);
    s.cancel();
    s.deinit();
    try t.expectSaved(&.{ 0, 1, 2 });
    try t.expectUnsaved(&.{0});
    const path = t.path;
    t.path = try testing.allocator.dupe(u8, "no/such/dir/out.xyz");
    defer {
        testing.allocator.free(t.path);
        t.path = path;
    }
    try testing.expectError(error.FileNotFound, t.start(.all));
    try t.expectUnsaved(&.{0});
}

test "frames that can't be read are left out, unless there are no others" {
    var t: TestSaving = try .init();
    defer t.deinit();
    var dir_buf: [128]u8 = undefined;
    const from = try std.fmt.bufPrint(&dir_buf, ".zig-cache/tmp/{s}/in.xyz", .{&t.tmp.sub_path});
    // The middle one has a word for a coordinate.
    try Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = from, .data = "1\na\nH 0 0 0\n1\nb\nH x 0 0\n1\nc\nH 2 0 0\n" });
    const file = try Io.Dir.cwd().openFile(testing.io, from, .{});
    t.source.deinit(testing.io, testing.allocator);
    t.source = .{ .memory = &.{} };
    t.source = .{ .xyz = try xyz.Indexed.open(testing.io, testing.allocator, file) };
    const s = try t.start(.all);
    defer s.deinit();
    var res = s.wait();
    defer res.deinit(testing.allocator);
    try testing.expect(res == .ok);
    try testing.expectEqual(@as(usize, 1), res.ok.skipped);
    Saving.applySaved(&t.session, res.ok.written);
    try t.expectSaved(&.{ 0, 2 });
    // The file that is there stays.
    try testing.expectError(error.NothingToSave, t.save(.{ .frame = 1 }));
    try t.expectSaved(&.{ 0, 2 });
}

test "nothing unsaved is nothing to save" {
    var t: TestSaving = try .init();
    defer t.deinit();
    try testing.expectError(error.NothingToSave, t.save(.unsaved));
}

test "running out of memory leaves the old file, and the edits unsaved" {
    var t: TestSaving = try .init();
    defer t.deinit();
    try t.save(.all);
    try t.edit(0, 5);
    var fail_index: usize = 0;
    while (true) : (fail_index += 1) {
        var failing: testing.FailingAllocator = .init(testing.allocator, .{ .fail_index = fail_index });
        const s = Saving.start(failing.allocator(), testing.io, &t.source, &t.session, .all, t.path) catch |e| {
            try testing.expectEqual(error.OutOfMemory, e);
            continue;
        };
        defer s.deinit();
        var res = s.wait();
        defer res.deinit(failing.allocator());
        switch (res) {
            .ok => |ok| {
                Saving.applySaved(&t.session, ok.written);
                break;
            },
            .failed => |e| try testing.expectEqual(error.OutOfMemory, e),
            .cancelled => return error.TestUnexpectedResult,
        }
        try t.expectSaved(&.{ 0, 1, 2 });
        try t.expectUnsaved(&.{0});
    }
    try testing.expect(fail_index > 0);
    try t.expectSaved(&.{ 5, 1, 2 });
}

test "an edit made while saving is still unsaved, and Signal + wake_fn fire on completion" {
    var t: TestSaving = try .init();
    defer t.deinit();
    try t.edit(0, 5);
    const sig = try Signal.create(testing.allocator);
    defer sig.release(testing.allocator);
    var woke = std.atomic.Value(bool).init(false);
    const wake_cb = struct {
        fn wake(ctx: ?*anyopaque) void {
            const flag: *std.atomic.Value(bool) = @ptrCast(@alignCast(ctx.?));
            flag.store(true, .release);
        }
    }.wake;

    const s = try Saving.startWith(testing.allocator, testing.io, &t.source, &t.session, .all, t.path, .{
        .format = .xyz,
        .signal = sig,
        .wake_fn = wake_cb,
        .wake_ctx = &woke,
    });
    defer s.deinit();
    // Edit frame 0 after save started: snapshot already holds x=5 with its hash.
    try t.edit(0, 6);
    try sig.wait(testing.io);
    try testing.expect(s.isDone());
    try testing.expectEqual(@as(usize, 3), s.progress());
    var res = s.collect() orelse return error.TestUnexpectedResult;
    defer res.deinit(testing.allocator);
    try testing.expect(res == .ok);
    Saving.applySaved(&t.session, res.ok.written);
    try testing.expect(woke.load(.acquire));
    try t.expectSaved(&.{ 5, 1, 2 });
    try t.expectUnsaved(&.{0});
}

test "formatForPath, dialogOrder, resolveDialog, and energyScale" {
    try testing.expectEqual(Format.traj, formatForPath("out.traj", .xyz));
    try testing.expectEqual(Format.traj, formatForPath("dir/RUN.TRAJ", .xyz));
    try testing.expectEqual(Format.xyz, formatForPath("out.xyz", .traj));
    try testing.expectEqual(Format.xyz, formatForPath("out.EXTXYZ", .traj));
    try testing.expectEqual(Format.traj, formatForPath("out", .traj));
    try testing.expectEqual(Format.xyz, formatForPath("out", .xyz));

    try testing.expectEqual([2]Format{ .traj, .xyz }, Format.dialogOrder(.ase_traj));
    try testing.expectEqual([2]Format{ .xyz, .traj }, Format.dialogOrder(.xyz));
    try testing.expectEqual([2]Format{ .xyz, .traj }, Format.dialogOrder(.gaussian_output));

    const xyz_first = Format.dialogOrder(.xyz);
    try testing.expectEqual(Format.xyz, resolveDialog("a_frame1.xyz", 0, xyz_first));
    try testing.expectEqual(Format.traj, resolveDialog("a_frame1.traj", 0, xyz_first));
    // Switching dropdown filter to ASE trajectory honours the filter even if portal kept ".xyz".
    try testing.expectEqual(Format.traj, resolveDialog("a_frame1.xyz", 1, xyz_first));
    try testing.expectEqual(Format.traj, resolveDialog("a_frame1", 1, xyz_first));
    try testing.expectEqual(Format.traj, resolveDialog("a_frame1.traj", -1, xyz_first));
    try testing.expectEqual(Format.xyz, resolveDialog("a_frame1", -1, xyz_first));

    const traj_first = Format.dialogOrder(.ase_traj);
    try testing.expectEqual(Format.traj, resolveDialog("m_frame1.traj", 0, traj_first));
    try testing.expectEqual(Format.xyz, resolveDialog("m_frame1.xyz", 0, traj_first));
    try testing.expectEqual(Format.xyz, resolveDialog("m_frame1.traj", 1, traj_first));

    try testing.expectApproxEqAbs(hartree_to_ev, energyScale(.gaussian_output, .traj), 1e-12);
    try testing.expectApproxEqAbs(hartree_to_ev, energyScale(.orca_output, .traj), 1e-12);
    try testing.expectEqual(@as(f64, 1), energyScale(.ase_traj, .traj));
    try testing.expectEqual(@as(f64, 1), energyScale(.xyz, .traj));
    try testing.expectEqual(@as(f64, 1), energyScale(.gaussian_output, .xyz));
}

test "saving as ASE traj: frames, edits, energy scaling, and OOM leaves old file intact" {
    var t: TestSaving = try .init();
    defer t.deinit();
    t.source.memory[0].energy = -1.0;
    t.source.memory[1].energy = -2.0;
    t.source.memory[2].energy = -3.0;
    const traj_path = try std.fmt.allocPrint(testing.allocator, ".zig-cache/tmp/{s}/out.traj", .{&t.tmp.sub_path});
    defer testing.allocator.free(traj_path);

    const expectTraj = struct {
        fn check(path: []const u8, want_x: []const f32, want_e: []const ?f64) !void {
            const file = try Io.Dir.cwd().openFile(testing.io, path, .{});
            var tr = try traj.Traj.open(testing.io, testing.allocator, file);
            defer tr.deinit(testing.io, testing.allocator);
            try testing.expectEqual(want_x.len, tr.frameCount());
            for (want_x, want_e, 0..) |wx, we, i| {
                var f = try tr.loadFrame(testing.io, testing.allocator, i);
                defer f.deinit(testing.allocator);
                try testing.expectApproxEqAbs(wx, f.positions[0][0], 1e-6);
                if (we) |e| {
                    try testing.expectApproxEqAbs(e, f.energy.?, 1e-10);
                } else {
                    try testing.expectEqual(@as(?f64, null), f.energy);
                }
            }
        }
    }.check;

    // Save whole trajectory with Hartree -> eV conversion.
    {
        const s = try Saving.startWith(testing.allocator, testing.io, &t.source, &t.session, .all, traj_path, .{
            .format = .traj,
            .energy_scale = hartree_to_ev,
        });
        defer s.deinit();
        var res = s.wait();
        defer res.deinit(testing.allocator);
        try testing.expect(res == .ok);
        Saving.applySaved(&t.session, res.ok.written);
    }
    try expectTraj(traj_path, &.{ 0, 1, 2 }, &.{ -hartree_to_ev, -2 * hartree_to_ev, -3 * hartree_to_ev });

    // Edit frame 0 (clears its energy), verify interrupted save & OOM preserve existing file and unsaved state.
    try t.edit(0, 5);
    {
        const s = try Saving.startWith(testing.allocator, testing.io, &t.source, &t.session, .all, traj_path, .{ .format = .traj });
        s.cancel();
        s.deinit();
        try expectTraj(traj_path, &.{ 0, 1, 2 }, &.{ -hartree_to_ev, -2 * hartree_to_ev, -3 * hartree_to_ev });
        try t.expectUnsaved(&.{0});
    }

    var fail_index: usize = 0;
    while (true) : (fail_index += 1) {
        var failing: testing.FailingAllocator = .init(testing.allocator, .{ .fail_index = fail_index });
        const s = Saving.startWith(failing.allocator(), testing.io, &t.source, &t.session, .all, traj_path, .{ .format = .traj }) catch |e| {
            try testing.expectEqual(error.OutOfMemory, e);
            continue;
        };
        defer s.deinit();
        var res = s.wait();
        defer res.deinit(failing.allocator());
        switch (res) {
            .ok => |ok| {
                Saving.applySaved(&t.session, ok.written);
                break;
            },
            .failed => |e| try testing.expectEqual(error.OutOfMemory, e),
            .cancelled => return error.TestUnexpectedResult,
        }
        try expectTraj(traj_path, &.{ 0, 1, 2 }, &.{ -hartree_to_ev, -2 * hartree_to_ev, -3 * hartree_to_ev });
        try t.expectUnsaved(&.{0});
    }
    try testing.expect(fail_index > 0);
    try expectTraj(traj_path, &.{ 5, 1, 2 }, &.{ null, -2.0, -3.0 });
    try t.expectUnsaved(&.{});
}

test "saving matching frames: XYZ and ASE traj, edits omit energy, empty/out-of-range fail, OOM and cancel clean up" {
    var t: TestSaving = try .init();
    defer t.deinit();
    t.source.memory[0].energy = -1.0;
    testing.allocator.free(t.source.memory[0].comment);
    t.source.memory[0].comment = try testing.allocator.dupe(u8, "a energy=-1.0");
    t.source.memory[1].energy = -2.0;
    testing.allocator.free(t.source.memory[1].comment);
    t.source.memory[1].comment = try testing.allocator.dupe(u8, "b energy=-2.0");
    t.source.memory[2].energy = -3.0;
    testing.allocator.free(t.source.memory[2].comment);
    t.source.memory[2].comment = try testing.allocator.dupe(u8, "c energy=-3.0");

    // Empty match list and out-of-range index fail strictly without creating a file.
    try testing.expectError(error.NothingToSave, t.save(.{ .matches = &.{} }));
    try testing.expectError(error.FrameOutOfRange, t.save(.{ .matches = &.{ 0, 99 } }));

    // Edit frame 2 (drops energy per D32) and save matches [0, 2] to XYZ.
    try t.edit(2, 7.5);
    const match_list = [_]usize{ 0, 2 };
    try t.save(.{ .matches = &match_list });
    {
        const text = try Io.Dir.cwd().readFileAlloc(testing.io, t.path, testing.allocator, .unlimited);
        defer testing.allocator.free(text);
        const frames = try xyz.parseAll(testing.allocator, text);
        defer {
            for (frames) |*f| f.deinit(testing.allocator);
            testing.allocator.free(frames);
        }
        try testing.expectEqual(@as(usize, 2), frames.len);
        try testing.expectApproxEqAbs(@as(f32, 0.0), frames[0].positions[0][0], 1e-6);
        try testing.expectApproxEqAbs(@as(f64, -1.0), frames[0].energy.?, 1e-9);
        try testing.expectApproxEqAbs(@as(f32, 7.5), frames[1].positions[0][0], 1e-6);
        try testing.expectEqual(@as(?f64, null), frames[1].energy);
        try testing.expect(std.mem.indexOf(u8, frames[1].comment, "energy") == null);
    }
    try t.expectUnsaved(&.{});

    // Edit frame 0 too, save matches [0, 2] to ASE .traj with Hartree -> eV scaling.
    try t.edit(0, 4.25);
    const traj_path = try std.fmt.allocPrint(testing.allocator, ".zig-cache/tmp/{s}/matches.traj", .{&t.tmp.sub_path});
    defer testing.allocator.free(traj_path);
    {
        const s = try Saving.startWith(testing.allocator, testing.io, &t.source, &t.session, .{ .matches = &match_list }, traj_path, .{
            .format = .traj,
            .energy_scale = hartree_to_ev,
        });
        defer s.deinit();
        var res = s.wait();
        defer res.deinit(testing.allocator);
        try testing.expect(res == .ok);
        Saving.applySaved(&t.session, res.ok.written);
    }
    {
        const file = try Io.Dir.cwd().openFile(testing.io, traj_path, .{});
        var tr = try traj.Traj.open(testing.io, testing.allocator, file);
        defer tr.deinit(testing.io, testing.allocator);
        try testing.expectEqual(@as(usize, 2), tr.frameCount());
        var f0 = try tr.loadFrame(testing.io, testing.allocator, 0);
        defer f0.deinit(testing.allocator);
        var f1 = try tr.loadFrame(testing.io, testing.allocator, 1);
        defer f1.deinit(testing.allocator);
        try testing.expectApproxEqAbs(@as(f32, 4.25), f0.positions[0][0], 1e-6);
        try testing.expectEqual(@as(?f64, null), f0.energy);
        try testing.expectApproxEqAbs(@as(f32, 7.5), f1.positions[0][0], 1e-6);
        try testing.expectEqual(@as(?f64, null), f1.energy);
    }

    // Save matches [1, 2] where frame 1 is unedited (retains scaled energy) and frame 2 is edited (no energy).
    {
        const s = try Saving.startWith(testing.allocator, testing.io, &t.source, &t.session, .{ .matches = &.{ 1, 2 } }, traj_path, .{
            .format = .traj,
            .energy_scale = hartree_to_ev,
        });
        defer s.deinit();
        var res = s.wait();
        defer res.deinit(testing.allocator);
        try testing.expect(res == .ok);
        Saving.applySaved(&t.session, res.ok.written);
    }
    {
        const file = try Io.Dir.cwd().openFile(testing.io, traj_path, .{});
        var tr = try traj.Traj.open(testing.io, testing.allocator, file);
        defer tr.deinit(testing.io, testing.allocator);
        try testing.expectEqual(@as(usize, 2), tr.frameCount());
        var f0 = try tr.loadFrame(testing.io, testing.allocator, 0);
        defer f0.deinit(testing.allocator);
        var f1 = try tr.loadFrame(testing.io, testing.allocator, 1);
        defer f1.deinit(testing.allocator);
        try testing.expectApproxEqAbs(@as(f32, 1.0), f0.positions[0][0], 1e-6);
        try testing.expectApproxEqAbs(-2.0 * hartree_to_ev, f0.energy.?, 1e-10);
        try testing.expectApproxEqAbs(@as(f32, 7.5), f1.positions[0][0], 1e-6);
        try testing.expectEqual(@as(?f64, null), f1.energy);
    }

    // Cancelled save and OOM cleanup leave no leaks and keep the previous file intact.
    {
        const s = try t.start(.{ .matches = &.{ 0, 1 } });
        s.cancel();
        s.deinit();
    }
    var fail_index: usize = 0;
    while (true) : (fail_index += 1) {
        var failing: testing.FailingAllocator = .init(testing.allocator, .{ .fail_index = fail_index });
        const s = Saving.start(failing.allocator(), testing.io, &t.source, &t.session, .{ .matches = &.{ 0, 2 } }, t.path) catch |e| {
            try testing.expectEqual(error.OutOfMemory, e);
            continue;
        };
        defer s.deinit();
        var res = s.wait();
        defer res.deinit(failing.allocator());
        switch (res) {
            .ok => |ok| {
                Saving.applySaved(&t.session, ok.written);
                break;
            },
            .failed => |e| try testing.expectEqual(error.OutOfMemory, e),
            .cancelled => return error.TestUnexpectedResult,
        }
    }
    try testing.expect(fail_index > 0);
}
