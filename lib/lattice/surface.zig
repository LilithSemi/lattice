const std = @import("std");
const id = @import("id.zig");
const color = @import("color.zig");
const window_chrome = @import("window_chrome.zig");
const prism = @import("prism");

pub const RenderTarget = struct {
    context: *prism.Context,
    target: *prism.Resource,
    width: u32,
    height: u32,
    format: color.PixelFormat,
};

pub const SurfaceDesc = struct {
    title: []const u8 = "",
    app_id: []const u8 = "",
    decoration_mode: window_chrome.DecorationMode = .server_side,
    width: u32 = 0,
    height: u32 = 0,
    color: color.ColorConfig,
    /// Render at the native pixel density. `width` and `height` here stay in
    /// logical units, but configured sizes, the render target, and input
    /// positions are in pixels. Read the factor with `Context.surfaceScale`.
    /// Only the nested wayland backend uses this.
    hidpi: bool = false,
};

pub const Surface = struct {
    id: id.SurfaceId,
    desc: SurfaceDesc,

    pub fn size(self: Surface) [2]u32 {
        return .{ self.desc.width, self.desc.height };
    }

    pub fn isHdr(self: Surface) bool {
        return self.desc.color.isHdr();
    }
};

test "surface exposes size and hdr" {
    const s = Surface{
        .id = id.SurfaceId.from(1),
        .desc = .{ .title = "main", .width = 1280, .height = 720, .color = color.ColorConfig.sdr(.xrgb8888) },
    };
    try std.testing.expectEqual([2]u32{ 1280, 720 }, s.size());
    try std.testing.expect(!s.isHdr());
    try std.testing.expectEqual(window_chrome.DecorationMode.server_side, s.desc.decoration_mode);
    // RenderTarget now carries real prism pointers; no bare construction in tests.
}
