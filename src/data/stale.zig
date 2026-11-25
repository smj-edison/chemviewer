//! What no longer describes the structure: values that belong to a frame that has since
//! been edited. The values are kept; they are marked, and never saved or copied.
const std = @import("std");
const Alignment = @import("align.zig").Alignment;

/// Whether a sample is stale: if the frame it is at, the last at or before its
/// position, is edited. `edited` has `isEdited(frame) bool`.
pub fn sample(at: Alignment, row: usize, frames: usize, edited: anytype) bool {
    const position = at.frameOf(row);
    if (!(position > -1e-6) or frames == 0) return false;
    const frame = @floor(position + 1e-6);
    if (frame >= @as(f64, @floatFromInt(frames))) return false;
    return edited.isEdited(@intFromFloat(frame));
}

/// Anything worked out from values of which one is stale is stale.
pub fn combined(inputs: []const bool) bool {
    return std.mem.findScalar(bool, inputs, true) != null;
}

const testing = std.testing;

const Edited = struct {
    frames: []const usize,

    pub fn isEdited(e: Edited, frame: usize) bool {
        return std.mem.findScalar(usize, e.frames, frame) != null;
    }
};

test "a sample is stale if the frame it is at is edited" {
    const edited: Edited = .{ .frames = &.{ 3, 20 } };
    // 10 frames per sample: sample 2 is at frame 20.
    const by_ten: Alignment = .{ .rule = .whole, .frames_per_row = 10 };
    try testing.expect(sample(by_ten, 2, 100, edited));
    try testing.expect(!sample(by_ten, 0, 100, edited));
    // Frame 3 is between samples: none of them is at it.
    try testing.expect(!sample(by_ten, 1, 100, edited));
    // Several samples per frame: all of them at frame 3.
    const tenth: Alignment = .{ .rule = .whole, .frames_per_row = 0.1 };
    for (30..40) |row| try testing.expect(sample(tenth, row, 100, edited));
    try testing.expect(!sample(tenth, 40, 100, edited));
    // Before the first frame and after the last there are no frames to edit.
    const early: Alignment = .{ .rule = .user, .offset = -17, .frames_per_row = 1 };
    try testing.expect(!sample(early, 0, 100, edited));
    try testing.expect(sample(early, 20, 100, edited));
    try testing.expect(!sample(by_ten, 50, 100, Edited{ .frames = &.{500} }));
    try testing.expect(!sample(by_ten, 0, 0, edited));
}

test "anything combined from a stale value is stale" {
    try testing.expect(!combined(&.{}));
    try testing.expect(!combined(&.{ false, false }));
    try testing.expect(combined(&.{ false, true, false }));
}
