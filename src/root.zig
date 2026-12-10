//! chemviewer core: structures, file formats, bond detection, alignment.
//! Pure Zig — no C, no GPU — so everything here is unit-testable headless.
const std = @import("std");

pub const math = @import("core/math.zig");
pub const elements = @import("core/elements.zig");
pub const masses = @import("core/masses.zig");
pub const color = @import("core/color.zig");
pub const structure = @import("core/structure.zig");
pub const bonds = @import("core/bonds.zig");
pub const align_ = @import("core/align.zig");
pub const geometry = @import("core/geometry.zig");

pub const formats = struct {
    pub const text = @import("formats/text.zig");
    pub const xyz = @import("formats/xyz.zig");
    pub const gaussian = @import("formats/gaussian.zig");
    pub const orca = @import("formats/orca.zig");
    pub const traj = @import("formats/traj.zig");
};
pub const settings = @import("settings.zig");
pub const source = @import("source.zig");
pub const stream = @import("stream.zig");
pub const diff = @import("diff.zig");
pub const display = @import("display.zig");
pub const edit = @import("edit.zig");
pub const lock = @import("lock.zig");
pub const path = @import("path.zig");
pub const frame_times = @import("frame_times.zig");
pub const recording = @import("recording.zig");
pub const fit_room = @import("fit_room.zig");
pub const picks = @import("picks.zig");
pub const playback = @import("playback.zig");
pub const saving = @import("saving.zig");
pub const signal = @import("signal.zig");
pub const Signal = signal.Signal;
pub const commands = @import("commands.zig");
pub const console = @import("console.zig");
pub const window = @import("data/window.zig");
pub const scale = @import("data/scale.zig");
pub const table = @import("data/table.zig");
pub const pyramid = @import("data/pyramid.zig");
pub const alignment = @import("data/align.zig");
pub const layout = @import("data/layout.zig");
pub const stale = @import("data/stale.zig");
pub const recall = @import("data/recall.zig");
pub const axis = @import("data/axis.zig");
pub const units = @import("data/units.zig");
pub const attached = @import("data/attached.zig");
pub const source_path = @import("data/source_path.zig");

pub const Frame = structure.Frame;
pub const Vec3 = math.Vec3;

test {
    std.testing.refAllDecls(@This());
    std.testing.refAllDecls(formats);
}
