//! Strict, unambiguous data-source path resolution and display formatting (D37).
//!
//! - Absolute paths resolve directly regardless of the open document.
//! - Relative paths resolve strictly against `dirname(doc_path)` — never against
//!   the process working directory and never by fuzzy basename matching.
//! - Unsaved/pasted documents (`doc_path == null`) have no directory, so relative
//!   paths strictly fail with `error.NoDocumentDirectory`.
const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;

pub const ResolveError = error{
    EmptyPath,
    NoDocumentDirectory,
    OutOfMemory,
} || Io.Dir.RealPathFileAllocError;

fn docDir(doc_path: ?[]const u8) error{NoDocumentDirectory}![]const u8 {
    const p = doc_path orelse return error.NoDocumentDirectory;
    if (!std.fs.path.isAbsolute(p)) return error.NoDocumentDirectory;
    return std.fs.path.dirname(p) orelse error.NoDocumentDirectory;
}

/// Resolve `raw_path` to a canonical existing file path on disk.
/// Caller owns the returned slice and frees it with `gpa.free`.
pub fn resolve(io: Io, gpa: Allocator, doc_path: ?[]const u8, raw_path: []const u8) ResolveError![]u8 {
    if (raw_path.len == 0) return error.EmptyPath;
    const candidate = if (std.fs.path.isAbsolute(raw_path))
        try gpa.dupe(u8, raw_path)
    else blk: {
        const dir = try docDir(doc_path);
        break :blk try std.fs.path.join(gpa, &.{ dir, raw_path });
    };
    defer gpa.free(candidate);
    const full = try Io.Dir.cwd().realPathFileAlloc(io, candidate, gpa);
    defer gpa.free(full);
    return gpa.dupe(u8, full);
}

/// Resolve `raw_path` for looking up an already-attached source by its canonical
/// path. Canonicalizes via the filesystem when the file exists (handling symlinks),
/// and falls back to lexical normalization against `dirname(doc_path)` if the file
/// was deleted from disk after being attached. Still strictly rejects relative paths
/// when `doc_path == null` and never falls back to the process working directory.
/// Caller owns the returned slice and frees it with `gpa.free`.
pub fn resolveForLookup(io: Io, gpa: Allocator, doc_path: ?[]const u8, raw_path: []const u8) error{ EmptyPath, NoDocumentDirectory, OutOfMemory }![]u8 {
    if (raw_path.len == 0) return error.EmptyPath;
    const candidate = if (std.fs.path.isAbsolute(raw_path))
        try gpa.dupe(u8, raw_path)
    else blk: {
        const dir = try docDir(doc_path);
        break :blk try std.fs.path.join(gpa, &.{ dir, raw_path });
    };
    defer gpa.free(candidate);

    if (Io.Dir.cwd().realPathFileAlloc(io, candidate, gpa)) |full| {
        defer gpa.free(full);
        return gpa.dupe(u8, full);
    } else |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        return std.fs.path.resolve(gpa, &.{candidate});
    }
}

/// Format canonical `source_path` for UI echoing or `data(...)` snippets:
/// returns a clean relative subslice when `source_path` lies strictly inside
/// `dirname(doc_path)`, otherwise returns `source_path` unchanged.
pub fn formatForDoc(doc_path: ?[]const u8, source_path: []const u8) []const u8 {
    const dir = docDir(doc_path) catch return source_path;
    if (dir.len == 0) return source_path;
    if (std.fs.path.isSep(dir[dir.len - 1])) {
        if (source_path.len > dir.len and std.mem.startsWith(u8, source_path, dir)) {
            const rel = source_path[dir.len..];
            if (rel.len > 0 and !std.fs.path.isSep(rel[0])) return rel;
        }
        return source_path;
    }
    if (source_path.len > dir.len + 1 and std.mem.startsWith(u8, source_path, dir) and std.fs.path.isSep(source_path[dir.len])) {
        const rel = source_path[dir.len + 1 ..];
        if (rel.len > 0 and !std.fs.path.isSep(rel[0])) return rel;
    }
    return source_path;
}

const testing = std.testing;

test "resolve handles relative, nested-relative, sibling-relative, and absolute paths strictly" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(testing.io, "sim/sub");
    try tmp.dir.createDirPath(testing.io, "other");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "sim/run.xyz", .data = "1\n\nH 0 0 0\n" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "sim/COLVAR", .data = "time d1\n0 1\n" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "sim/sub/COLVAR", .data = "time d1\n0 2\n" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "other/EXT", .data = "time d1\n0 3\n" });

    var rel_buf: [256]u8 = undefined;
    const doc_rel = try std.fmt.bufPrint(&rel_buf, ".zig-cache/tmp/{s}/sim/run.xyz", .{&tmp.sub_path});
    const doc_abs = try Io.Dir.cwd().realPathFileAlloc(testing.io, doc_rel, testing.allocator);
    defer testing.allocator.free(doc_abs);

    const colvar_rel = try std.fmt.bufPrint(&rel_buf, ".zig-cache/tmp/{s}/sim/COLVAR", .{&tmp.sub_path});
    const colvar_abs = try Io.Dir.cwd().realPathFileAlloc(testing.io, colvar_rel, testing.allocator);
    defer testing.allocator.free(colvar_abs);

    const sub_rel = try std.fmt.bufPrint(&rel_buf, ".zig-cache/tmp/{s}/sim/sub/COLVAR", .{&tmp.sub_path});
    const sub_abs = try Io.Dir.cwd().realPathFileAlloc(testing.io, sub_rel, testing.allocator);
    defer testing.allocator.free(sub_abs);

    const ext_rel = try std.fmt.bufPrint(&rel_buf, ".zig-cache/tmp/{s}/other/EXT", .{&tmp.sub_path});
    const ext_abs = try Io.Dir.cwd().realPathFileAlloc(testing.io, ext_rel, testing.allocator);
    defer testing.allocator.free(ext_abs);

    // 1. Relative to document directory.
    {
        const got = try resolve(testing.io, testing.allocator, doc_abs, "COLVAR");
        defer testing.allocator.free(got);
        try testing.expectEqualStrings(colvar_abs, got);
    }
    {
        const got = try resolve(testing.io, testing.allocator, doc_abs, "./COLVAR");
        defer testing.allocator.free(got);
        try testing.expectEqualStrings(colvar_abs, got);
    }

    // 2. Nested relative inside document directory.
    {
        const got = try resolve(testing.io, testing.allocator, doc_abs, "sub/COLVAR");
        defer testing.allocator.free(got);
        try testing.expectEqualStrings(sub_abs, got);
    }

    // 3. Explicit sibling relative path.
    {
        const got = try resolve(testing.io, testing.allocator, doc_abs, "../other/EXT");
        defer testing.allocator.free(got);
        try testing.expectEqualStrings(ext_abs, got);
    }

    // 4. Absolute path works regardless of document directory (even unsaved doc).
    {
        const got = try resolve(testing.io, testing.allocator, doc_abs, ext_abs);
        defer testing.allocator.free(got);
        try testing.expectEqualStrings(ext_abs, got);
    }
    {
        const got = try resolve(testing.io, testing.allocator, null, ext_abs);
        defer testing.allocator.free(got);
        try testing.expectEqualStrings(ext_abs, got);
    }

    // 5. Bare name of a file in another directory is strictly rejected (no fuzzy basename matching).
    try testing.expectError(error.FileNotFound, resolve(testing.io, testing.allocator, doc_abs, "EXT"));

    // 6. Unsaved/pasted document strictly rejects relative paths even when the file exists relative to CWD!
    try testing.expectError(error.NoDocumentDirectory, resolve(testing.io, testing.allocator, null, ext_rel));
    try testing.expectError(error.NoDocumentDirectory, resolve(testing.io, testing.allocator, null, "COLVAR"));
    try testing.expectError(error.NoDocumentDirectory, resolve(testing.io, testing.allocator, "pasted.xyz", "COLVAR"));

    // 7. Empty path is strictly rejected.
    try testing.expectError(error.EmptyPath, resolve(testing.io, testing.allocator, doc_abs, ""));
    try testing.expectError(error.EmptyPath, resolve(testing.io, testing.allocator, null, ""));
}

test "resolveForLookup handles deleted files lexically while still rejecting unsaved relative paths" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(testing.io, "sim");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "sim/run.xyz", .data = "1\n\nH 0 0 0\n" });

    var rel_buf: [256]u8 = undefined;
    const doc_rel = try std.fmt.bufPrint(&rel_buf, ".zig-cache/tmp/{s}/sim/run.xyz", .{&tmp.sub_path});
    const doc_abs = try Io.Dir.cwd().realPathFileAlloc(testing.io, doc_rel, testing.allocator);
    defer testing.allocator.free(doc_abs);

    const expected = try std.fs.path.join(testing.allocator, &.{ std.fs.path.dirname(doc_abs).?, "DELETED_COLVAR" });
    defer testing.allocator.free(expected);

    const got = try resolveForLookup(testing.io, testing.allocator, doc_abs, "DELETED_COLVAR");
    defer testing.allocator.free(got);
    try testing.expectEqualStrings(expected, got);

    try testing.expectError(error.NoDocumentDirectory, resolveForLookup(testing.io, testing.allocator, null, "DELETED_COLVAR"));
    try testing.expectError(error.EmptyPath, resolveForLookup(testing.io, testing.allocator, doc_abs, ""));
}

test "formatForDoc returns clean relative paths inside document dir and canonical paths outside" {
    const doc = "/home/user/sim/run.xyz";

    try testing.expectEqualStrings("COLVAR", formatForDoc(doc, "/home/user/sim/COLVAR"));
    try testing.expectEqualStrings("sub/COLVAR", formatForDoc(doc, "/home/user/sim/sub/COLVAR"));
    try testing.expectEqualStrings("a/b/c", formatForDoc(doc, "/home/user/sim/a/b/c"));

    // Prefix trap: `/home/user/sim2` starts with `/home/user/sim` but is a DIFFERENT directory.
    try testing.expectEqualStrings("/home/user/sim2/COLVAR", formatForDoc(doc, "/home/user/sim2/COLVAR"));
    try testing.expectEqualStrings("/home/user/other/COLVAR", formatForDoc(doc, "/home/user/other/COLVAR"));
    try testing.expectEqualStrings("/tmp/COLVAR", formatForDoc(doc, "/tmp/COLVAR"));

    // Root directory document.
    try testing.expectEqualStrings("COLVAR", formatForDoc("/run.xyz", "/COLVAR"));
    try testing.expectEqualStrings("sub/COLVAR", formatForDoc("/run.xyz", "/sub/COLVAR"));

    // Unsaved / pasted document keeps canonical path.
    try testing.expectEqualStrings("/home/user/sim/COLVAR", formatForDoc(null, "/home/user/sim/COLVAR"));
    try testing.expectEqualStrings("/home/user/sim/COLVAR", formatForDoc("pasted.xyz", "/home/user/sim/COLVAR"));
}
