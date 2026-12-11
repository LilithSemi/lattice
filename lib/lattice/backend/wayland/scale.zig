//! Conversion between logical surface units and buffer pixels.
//!
//! A scale is held in 120ths, the unit of wp_fractional_scale_v1.
const std = @import("std");
const event = @import("../../event.zig");
const id = @import("../../id.zig");

pub const one: u32 = 120;

pub fn toPixels(logical: u32, scale120: u32) u32 {
    return @intCast((@as(u64, logical) * scale120 + one / 2) / one);
}

pub fn toLogical(pixels: i32, scale120: u32) i32 {
    return @intCast(@divTrunc(@as(i64, pixels) * one, scale120));
}

pub fn toFloat(scale120: u32) f32 {
    return @as(f32, @floatFromInt(scale120)) / one;
}

/// Convert a wl_surface.preferred_buffer_scale factor.
pub fn fromInteger(factor: i32) u32 {
    return @as(u32, @intCast(@max(factor, 1))) * one;
}

/// Move the absolute position of an input event from logical units to pixels.
/// Scroll and relative motion have no position, so they stay as they are.
pub fn scaleInput(input: *event.InputEvent, scale120: u32) void {
    const factor = @as(f64, @floatFromInt(scale120)) / one;
    switch (input.*) {
        .pointer_motion => |*p| {
            p.x *= factor;
            p.y *= factor;
        },
        .touch_down, .touch_up, .touch_cancel, .touch_motion => |*p| {
            p.x *= factor;
            p.y *= factor;
        },
        .tablet_axis => |*p| {
            p.x *= factor;
            p.y *= factor;
        },
        .key, .pointer_button, .pointer_axis, .pointer_relative, .tablet_proximity, .tablet_tip => {},
    }
}

test "toPixels rounds half away from zero" {
    try std.testing.expectEqual(@as(u32, 3024), toPixels(1512, 240));
    try std.testing.expectEqual(@as(u32, 1512), toPixels(1512, one));
    try std.testing.expectEqual(@as(u32, 1250), toPixels(1000, 150));
    try std.testing.expectEqual(@as(u32, 2), toPixels(1, 180));
}

test "toFloat converts 120ths" {
    try std.testing.expectEqual(@as(f32, 1.5), toFloat(180));
}

test "fromInteger clamps to at least 1" {
    try std.testing.expectEqual(@as(u32, 240), fromInteger(2));
    try std.testing.expectEqual(one, fromInteger(0));
    try std.testing.expectEqual(one, fromInteger(-3));
}

test "toLogical divides a pixel position" {
    try std.testing.expectEqual(@as(i32, 50), toLogical(100, 240));
    try std.testing.expectEqual(@as(i32, 100), toLogical(100, one));
}

test "scaleInput scales absolute positions" {
    const sid = id.SurfaceId.from(1);
    var motion: event.InputEvent = .{ .pointer_motion = .{ .surface = sid, .x = 10, .y = 20 } };
    scaleInput(&motion, 180);
    try std.testing.expectEqual(@as(f64, 15), motion.pointer_motion.x);
    try std.testing.expectEqual(@as(f64, 30), motion.pointer_motion.y);

    var touch: event.InputEvent = .{ .touch_down = .{ .surface = sid, .id = 0, .x = 4, .y = 6 } };
    scaleInput(&touch, 240);
    try std.testing.expectEqual(@as(f64, 8), touch.touch_down.x);
    try std.testing.expectEqual(@as(f64, 12), touch.touch_down.y);
}

test "scaleInput leaves scroll and relative motion alone" {
    const sid = id.SurfaceId.from(1);
    var axis: event.InputEvent = .{ .pointer_axis = .{ .surface = sid, .horizontal = 1, .vertical = 2 } };
    scaleInput(&axis, 240);
    try std.testing.expectEqual(@as(f64, 2), axis.pointer_axis.vertical);

    var rel: event.InputEvent = .{ .pointer_relative = .{ .dx = 3, .dy = 4, .dx_unaccel = 3, .dy_unaccel = 4 } };
    scaleInput(&rel, 240);
    try std.testing.expectEqual(@as(f64, 3), rel.pointer_relative.dx);
}
