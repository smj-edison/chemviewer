//! Orbit camera: rotate around a target, pan, dolly-zoom.
const std = @import("std");
const cv = @import("chemviewer");
const math = cv.math;
const Vec3 = math.Vec3;
const Mat4 = math.Mat4;
const Quat = math.Quat;
const Mat3 = math.Mat3;

const Camera = @This();

target: Vec3 = .{ 0, 0, 0 },
distance: f32 = 20,
/// Where the target is drawn, from the view's centre, in units of half the view's
/// height (y up): so that it can be in the middle of what panels leave free. It stays
/// there when turning or zooming.
shift: [2]f32 = .{ 0, 0 },
rotation: Quat = .identity,
fovy: f32 = std.math.degreesToRadians(35.0),
/// Fixed world anchor and size for the background pattern, set on `fit` so
/// the pattern does not drift as frames or edits change the scene bounds.
bg_anchor: Vec3 = .{ 0, 0, 0 },
bg_radius: f32 = 1,
/// Where the background pattern sits in world space: pattern point p is at
/// `bg_rotation * p + bg_offset`. Identity unless `followRigid` turned the
/// camera, which moves the pattern along so it keeps still on screen.
bg_rotation: Quat = .identity,
bg_offset: Vec3 = .{ 0, 0, 0 },

pub fn view(c: Camera) Mat4 {
    const s = c.shiftInView();
    return Mat4.translation(.{ s[0], s[1], -c.distance })
        .mul(Mat4.fromMat3(c.rotation.toMat3()))
        .mul(Mat4.translation(-c.target));
}

/// View matrix for the background pattern (pattern space to view space).
pub fn bgView(c: Camera) Mat4 {
    return c.view().mul(Mat4.translation(c.bg_offset)).mul(Mat4.fromMat3(c.bg_rotation.toMat3()));
}

/// The scene moved rigidly: what used to be drawn at `rot * (p - from) + to`
/// is now at `p`. Turns and shifts the camera (and the background pattern)
/// so everything looks exactly as before.
pub fn followRigid(c: *Camera, rot: Mat3, from: Vec3, to: Vec3) void {
    // view' = view ∘ M with M(p) = rot (p - from) + to:
    // rotation' = rotation · rot, target' = from + rotᵀ (target - to).
    const rt = rot.transpose();
    c.rotation = c.rotation.mul(Quat.fromMat3(rot)).normalized();
    c.target = from + rt.mulVec(c.target - to);
    // Pattern placement B' = M⁻¹ ∘ B, with M⁻¹(q) = rotᵀ (q - to) + from.
    c.bg_rotation = Quat.fromMat3(rt).mul(c.bg_rotation).normalized();
    c.bg_offset = from + rt.mulVec(c.bg_offset - to);
}

/// `shift` at the target's distance.
fn shiftInView(c: Camera) [2]f32 {
    const k = c.distance * @tan(c.fovy / 2);
    return .{ c.shift[0] * k, c.shift[1] * k };
}

pub fn projection(c: Camera, aspect: f32, scene_radius: f32) Mat4 {
    const near = @max(0.05, c.distance - scene_radius * 2 - 5);
    const far = c.distance + scene_radius * 2 + 50;
    return Mat4.perspective(c.fovy, aspect, near, far);
}

/// Rotate by a mouse drag of (dx, dy) pixels, about the screen axes.
pub fn orbit(c: *Camera, dx: f32, dy: f32) void {
    const k = 0.008;
    const qx = Quat.fromAxisAngle(.{ 1, 0, 0 }, dy * k);
    const qy = Quat.fromAxisAngle(.{ 0, 1, 0 }, dx * k);
    c.rotation = qy.mul(qx).mul(c.rotation).normalized();
}

/// Rotate about the viewing axis; dragging right turns the scene clockwise.
pub fn roll(c: *Camera, dx: f32) void {
    const q = Quat.fromAxisAngle(.{ 0, 0, 1 }, -dx * 0.008);
    c.rotation = q.mul(c.rotation).normalized();
}

/// Zoom from a vertical drag: dragging up moves closer.
pub fn dragZoom(c: *Camera, dy: f32) void {
    c.distance *= @exp(dy * 0.006);
    c.distance = std.math.clamp(c.distance, 0.5, 1e5);
}

/// Pan by a drag of (dx, dy) pixels so a point at view-space `depth` moves
/// 1:1 with the cursor.
pub fn panAtDepth(c: *Camera, dx: f32, dy: f32, viewport_h: f32, depth: f32) void {
    const d = @max(depth, 0.05);
    const world_per_px = 2 * d * @tan(c.fovy / 2) / @max(viewport_h, 1);
    // Screen axes expressed in world space = rows of the rotation matrix.
    const r = c.rotation.toMat3().transpose();
    const right = r.column(0);
    const up = r.column(1);
    c.target -= right * math.splat(dx * world_per_px);
    c.target += up * math.splat(dy * world_per_px);
}

/// Pan by a drag of (dx, dy) pixels at the target's depth.
pub fn pan(c: *Camera, dx: f32, dy: f32, viewport_h: f32) void {
    c.panAtDepth(dx, dy, viewport_h, c.distance);
}

pub fn zoom(c: *Camera, wheel: f32) void {
    c.distance *= std.math.pow(f32, 0.88, wheel);
    c.distance = std.math.clamp(c.distance, 0.5, 1e5);
}

/// The free part of the view: its centre and half its size, in units of half the
/// view's height, with y up.
pub const Room = struct { center: [2]f32 = .{ 0, 0 }, half: [2]f32 };

/// Draw a bounding sphere in the middle of `room`, as large as fits. The background
/// pattern stays where it is in the world.
pub fn reframe(c: *Camera, center: Vec3, radius: f32, room: Room) void {
    c.target = center;
    c.shift = room.center;
    const t = @tan(c.fovy / 2) * @min(room.half[0], room.half[1]);
    c.distance = @max(radius, 1.0) / @sin(std.math.atan(t)) * 1.12;
}

/// `reframe`, with the background pattern around it.
pub fn fit(c: *Camera, center: Vec3, radius: f32, room: Room) void {
    c.reframe(center, radius, room);
    c.bg_anchor = center;
    c.bg_radius = @max(radius, 1.0);
    c.bg_rotation = .identity;
    c.bg_offset = .{ 0, 0, 0 };
}

pub const Ray = struct { origin: Vec3, dir: Vec3 };

/// World-space ray through a point given in normalised device coordinates
/// (x, y in [-1, 1], y up). Inverse of `view`: w = Rᵀ(v + (0,0,d)) + target.
pub fn ray(c: Camera, x_ndc: f32, y_ndc: f32, aspect: f32) Ray {
    const t = @tan(c.fovy / 2);
    const dir_view = math.normalize(.{ x_ndc * t * aspect, y_ndc * t, -1 });
    const rt = c.rotation.toMat3().transpose();
    const s = c.shiftInView();
    return .{
        .origin = rt.mulVec(.{ -s[0], -s[1], c.distance }) + c.target,
        .dir = rt.mulVec(dir_view),
    };
}

test "pick ray passes through projected points, also with the view shifted" {
    var cam: Camera = .{ .target = .{ 1, -2, 0.5 }, .distance = 15, .shift = .{ 0.3, -0.2 } };
    cam.orbit(140, -60);
    cam.roll(35);
    const aspect: f32 = 1.6;
    const vp = cam.projection(aspect, 10).mul(cam.view());
    const points = [_]Vec3{ .{ 0, 0, 0 }, .{ 3, 1, -2 }, .{ -4, 2.5, 1 } };
    for (points) |p| {
        // Project to NDC.
        var clip: [4]f32 = undefined;
        for (0..4) |row| clip[row] = vp.m[0][row] * p[0] + vp.m[1][row] * p[1] + vp.m[2][row] * p[2] + vp.m[3][row];
        const r = cam.ray(clip[0] / clip[3], clip[1] / clip[3], aspect);
        // Distance from p to the ray.
        const t = math.dot(p - r.origin, r.dir);
        const closest = r.origin + r.dir * math.splat(t);
        try std.testing.expect(math.length(closest - p) < 1e-3);
        try std.testing.expect(t > 0);
    }
}

test "followRigid keeps every point where it was on screen" {
    var cam: Camera = .{ .target = .{ 1, -2, 0.5 }, .distance = 15 };
    cam.orbit(80, -30);
    const rot = Quat.fromAxisAngle(.{ 0.3, 1, -0.4 }, 1.1).toMat3();
    const from: Vec3 = .{ 2, 0, -1 };
    const to: Vec3 = .{ -0.5, 3, 1 };
    const before = cam.view();
    const bg_before = cam.bgView();
    cam.followRigid(rot, from, to);
    for ([_]Vec3{ .{ 0, 0, 0 }, .{ 1, 2, 3 }, .{ -4, 0.5, 2 } }) |p| {
        const moved = rot.mulVec(p - from) + to;
        try std.testing.expect(math.length(cam.view().transformPoint(p) - before.transformPoint(moved)) < 1e-4);
        // The background pattern does not move on screen.
        try std.testing.expect(math.length(cam.bgView().transformPoint(p) - bg_before.transformPoint(p)) < 1e-4);
    }
}

test "the target is drawn where the shift says, whichever way it is turned or how near" {
    const aspect: f32 = 1.5;
    for ([_][2]f32{ .{ 0, 0 }, .{ 0.4, -0.3 } }) |shift| {
        var cam: Camera = .{ .target = .{ 2, 1, -3 }, .distance = 12, .shift = shift };
        for (0..3) |_| {
            const vp = cam.projection(aspect, 5).mul(cam.view());
            var clip: [4]f32 = undefined;
            const p = cam.target;
            for (0..4) |row| clip[row] = vp.m[0][row] * p[0] + vp.m[1][row] * p[1] + vp.m[2][row] * p[2] + vp.m[3][row];
            // In units of half the height: x by the aspect.
            try std.testing.expectApproxEqAbs(shift[0], clip[0] / clip[3] * aspect, 1e-4);
            try std.testing.expectApproxEqAbs(shift[1], clip[1] / clip[3], 1e-4);
            cam.orbit(80, 30);
            cam.zoom(2);
        }
    }
}

test "panAtDepth keeps a grabbed 3D point glued 1:1 to the cursor" {
    var cam: Camera = .{ .target = .{ 0.5, -1, 0.2 }, .distance = 18, .shift = .{ 0.25, 0.15 } };
    cam.orbit(75, -35);
    cam.roll(20);
    const w: f32 = 1400;
    const h: f32 = 900;
    // A point significantly closer than `cam.distance` and off-centre.
    const grab: Vec3 = .{ 2.2, 1.5, 5.0 };
    const project = struct {
        fn f(c: Camera, p: Vec3, ww: f32, hh: f32) [2]f32 {
            const vp = c.projection(ww / hh, 20).mul(c.view());
            var clip: [4]f32 = undefined;
            for (0..4) |row| clip[row] = vp.m[0][row] * p[0] + vp.m[1][row] * p[1] + vp.m[2][row] * p[2] + vp.m[3][row];
            return .{ (clip[0] / clip[3] + 1) * 0.5 * ww, (1 - clip[1] / clip[3]) * 0.5 * hh };
        }
    }.f;
    const before = project(cam, grab, w, h);
    const depth = -cam.view().transformPoint(grab)[2];
    try std.testing.expect(@abs(depth - cam.distance) > 2.0);
    const dx: f32 = 135;
    const dy: f32 = -62;
    cam.panAtDepth(dx, dy, h, depth);
    const after = project(cam, grab, w, h);
    try std.testing.expectApproxEqAbs(before[0] + dx, after[0], 1e-2);
    try std.testing.expectApproxEqAbs(before[1] + dy, after[1], 1e-2);
}
