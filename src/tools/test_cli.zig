//! Offscreen binary integration tests for CLI `--python`, `--script`, and `--repl` (D36).
//! Run via `zig build test-cli` (uses `SDL_VIDEO_DRIVER=offscreen`).
const std = @import("std");
const Io = std.Io;

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const gpa = init.gpa;
    const argv = try init.minimal.args.toSlice(init.arena.allocator());
    if (argv.len < 2) {
        std.debug.print("usage: test-cli <path-to-chemviewer>\n", .{});
        return error.MissingBinaryPath;
    }
    const bin = argv[1];

    var env = try init.environ_map.clone(gpa);
    defer env.deinit();
    try env.put("SDL_VIDEO_DRIVER", "offscreen");

    // 1. `--script` edits a distance, saves .traj, and exits 0.
    const tmp_dir = ".zig-cache/test-cli";
    Io.Dir.cwd().createDirPath(io, tmp_dir) catch {};
    defer Io.Dir.cwd().deleteTree(io, tmp_dir) catch {};

    const out_traj = tmp_dir ++ "/edited.traj";
    const edit_py = tmp_dir ++ "/edit.py";
    try Io.Dir.cwd().writeFile(io, .{
        .sub_path = edit_py,
        .data =
        \\assert cv.frame_count() == 20
        \\cv.set_distance(1, 2, 1.85)
        \\cv.save(".zig-cache/test-cli/edited.traj", what="all")
        \\print("cli_edit_ok")
        \\
        ,
    });
    const r1 = try std.process.run(gpa, io, .{
        .argv = &.{ bin, "src/testdata/ethanol.traj", "--script", edit_py },
        .environ_map = &env,
        .stdout_limit = .limited(256 * 1024),
        .stderr_limit = .limited(256 * 1024),
    });
    defer gpa.free(r1.stdout);
    defer gpa.free(r1.stderr);
    if (r1.term != .exited or r1.term.exited != 0) {
        std.debug.print("test-cli edit failed:\nstdout: {s}\nstderr: {s}\n", .{ r1.stdout, r1.stderr });
        return error.ScriptEditFailed;
    }
    if (std.mem.indexOf(u8, r1.stdout, "cli_edit_ok") == null) return error.MissingExpectedOutput;
    if (std.mem.indexOf(u8, r1.stderr, "error(vulkan)") != null) return error.VulkanValidationError;

    // 2. Verify saved `.traj` via `--script`.
    const verify_py = tmp_dir ++ "/verify.py";
    try Io.Dir.cwd().writeFile(io, .{
        .sub_path = verify_py,
        .data =
        \\assert cv.frame_count() == 20
        \\assert abs(cv.distance(1, 2, frame=1) - 1.85) < 1e-4
        \\print("cli_verify_ok")
        \\
        ,
    });
    const r2 = try std.process.run(gpa, io, .{
        .argv = &.{ bin, out_traj, "--script", verify_py },
        .environ_map = &env,
        .stdout_limit = .limited(256 * 1024),
        .stderr_limit = .limited(256 * 1024),
    });
    defer gpa.free(r2.stdout);
    defer gpa.free(r2.stderr);
    if (r2.term != .exited or r2.term.exited != 0) return error.ScriptVerifyFailed;
    if (std.mem.indexOf(u8, r2.stdout, "cli_verify_ok") == null) return error.MissingExpectedOutput;

    // 3. `--script` with uncaught Python exception exits non-zero.
    const fail_py = tmp_dir ++ "/fail.py";
    try Io.Dir.cwd().writeFile(io, .{
        .sub_path = fail_py,
        .data = "raise RuntimeError('intentional_test_failure')\n",
    });
    const r3 = try std.process.run(gpa, io, .{
        .argv = &.{ bin, "src/testdata/ethanol.traj", "--script", fail_py },
        .environ_map = &env,
        .stdout_limit = .limited(256 * 1024),
        .stderr_limit = .limited(256 * 1024),
    });
    defer gpa.free(r3.stdout);
    defer gpa.free(r3.stderr);
    if (r3.term != .exited or r3.term.exited == 0) return error.ExpectedNonZeroExit;
    if (std.mem.indexOf(u8, r3.stderr, "intentional_test_failure") == null) return error.MissingTraceback;

    // 4. Piped `--repl` runs single-line and multi-line Python and exits 0 on EOF.
    var child = try std.process.spawn(io, .{
        .argv = &.{ bin, "src/testdata/ethanol.traj", "--repl" },
        .environ_map = &env,
        .stdin = .pipe,
        .stdout = .pipe,
        .stderr = .pipe,
    });
    const repl_input =
        \\print("repl_frames", cv.frame_count())
        \\cv.goto(3)
        \\for k in range(2):
        \\    print("loop", k, cv.frame())
        \\
        \\6 * 7
        \\
    ;
    try child.stdin.?.writeStreamingAll(io, repl_input);
    child.stdin.?.close(io);
    child.stdin = null;

    var stdout_buf: std.ArrayList(u8) = .empty;
    defer stdout_buf.deinit(gpa);
    var stderr_buf: std.ArrayList(u8) = .empty;
    defer stderr_buf.deinit(gpa);
    var tmp_r: [4096]u8 = undefined;
    while (true) {
        const n = child.stdout.?.readStreaming(io, &.{&tmp_r}) catch |e| switch (e) {
            error.EndOfStream => break,
            else => return e,
        };
        if (n == 0) break;
        try stdout_buf.appendSlice(gpa, tmp_r[0..n]);
    }
    while (true) {
        const n = child.stderr.?.readStreaming(io, &.{&tmp_r}) catch |e| switch (e) {
            error.EndOfStream => break,
            else => return e,
        };
        if (n == 0) break;
        try stderr_buf.appendSlice(gpa, tmp_r[0..n]);
    }
    const term4 = try child.wait(io);
    if (term4 != .exited or term4.exited != 0) {
        std.debug.print("test-cli repl failed:\nstdout: {s}\nstderr: {s}\n", .{ stdout_buf.items, stderr_buf.items });
        return error.ReplFailed;
    }
    if (std.mem.indexOf(u8, stdout_buf.items, "repl_frames 20") == null) return error.MissingReplOutput;
    if (std.mem.indexOf(u8, stdout_buf.items, "loop 1 3") == null) return error.MissingReplLoopOutput;
    if (std.mem.indexOf(u8, stdout_buf.items, "42") == null) return error.MissingReplExprOutput;
    if (std.mem.indexOf(u8, stderr_buf.items, "error(vulkan)") != null) return error.VulkanValidationError;

    std.debug.print("test-cli: all 4 offscreen CLI scenarios passed\n", .{});
}
