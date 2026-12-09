//! X11 client backend. Lattice owns the event connection and native window;
//! Prism wraps that XID on a private connection for software/GPU presentation.

const std = @import("std");
const linux = std.os.linux;
const posix = std.posix;
const prism = @import("prism");
const x11 = @import("x11");
const xproto = @import("xproto");
const xkbproto = @import("xkbproto");
const xkb = @import("xkbcommon");

const backend_mod = @import("../backend.zig");
const color = @import("../color.zig");
const event = @import("../event.zig");
const id = @import("../id.zig");
const keyboard_mod = @import("../keyboard.zig");
const options = @import("../options.zig");
const output = @import("../output.zig");
const surface = @import("../surface.zig");

const event_structure_notify: u32 = 1 << 17;
const atom_atom: u32 = 4;
const atom_string: u32 = 31;
const atom_wm_name: u32 = 39;
const atom_wm_class: u32 = 67;
const event_key_press: u32 = 1 << 0;
const event_key_release: u32 = 1 << 1;
const event_button_press: u32 = 1 << 2;
const event_button_release: u32 = 1 << 3;
const event_enter_window: u32 = 1 << 4;
const event_pointer_motion: u32 = 1 << 6;
const event_focus_change: u32 = 1 << 21;
const window_event_mask = event_structure_notify | event_key_press | event_key_release |
    event_button_press | event_button_release | event_enter_window | event_pointer_motion | event_focus_change;

const btn_left: u32 = 0x110;
const btn_right: u32 = 0x111;
const btn_middle: u32 = 0x112;
const btn_side: u32 = 0x113;
const btn_extra: u32 = 0x114;

/// Pointer axis units per wheel notch, the same step a Wayland wheel reports.
const scroll_step: f64 = 10.0;

const focus_mode_normal: u8 = 0;
const focus_mode_while_grabbed: u8 = 3;

/// X modifier bits that hold a lock. xkb state keeps them apart from held keys.
const mod_lock_bits: u16 = (1 << 1) | (1 << 4);

fn evdevButton(detail: u8) ?u32 {
    return switch (detail) {
        1 => btn_left,
        2 => btn_middle,
        3 => btn_right,
        8 => btn_side,
        9 => btn_extra,
        else => null,
    };
}

/// Buttons 4 to 7 are wheel notches on a core X server. Returns horizontal and vertical.
fn wheelDelta(detail: u8) ?[2]f64 {
    return switch (detail) {
        4 => .{ 0, -scroll_step },
        5 => .{ 0, scroll_step },
        6 => .{ -scroll_step, 0 },
        7 => .{ scroll_step, 0 },
        else => null,
    };
}

fn openKeyboard(gpa: std.mem.Allocator, io: std.Io, client: *x11.Client, environ: *const std.process.Environ.Map) keyboard_mod.KeyboardState {
    const ctx = xkb.Context.create(gpa, io, .{}, environ) catch return keyboard_mod.KeyboardState.initFromEnv(gpa, io, environ);
    if (xkb.x11.keymapNewFromDevice(ctx, client, xkb.x11.CORE_KEYBOARD)) |keymap| {
        if (xkb.State.create(keymap)) |state| {
            return .{ .gpa = gpa, .io = io, .ctx = ctx, .keymap = keymap, .state = state };
        } else |_| keymap.destroy();
    } else |_| {}
    ctx.destroy();
    return keyboard_mod.KeyboardState.initFromEnv(gpa, io, environ);
}

/// Ask the server to send one press and one release per physical key press.
fn enableDetectableRepeat(client: *x11.Client) bool {
    const flag = @backingInt(xkbproto.PerClientFlag.DetectableAutoRepeat);
    const cookie = xkbproto.per_client_flags(client, xkb.x11.CORE_KEYBOARD, flag, flag, 0, 0, 0) catch return false;
    var xe: x11.wire.XError = undefined;
    var reply = client.awaitReply(@TypeOf(cookie).ReplyType, cookie, &xe) catch return false;
    defer reply.deinit();
    return xkbproto.decodePerClientFlagsReply(reply.bytes).value & flag != 0;
}

fn internAtom(client: *x11.Client, gpa: std.mem.Allocator, name: []const u8) !u32 {
    const cookie = try xproto.intern_atom(client, gpa, false, name);
    var xe: x11.wire.XError = undefined;
    var reply = try client.awaitReply(@TypeOf(cookie).ReplyType, cookie, &xe);
    defer reply.deinit();
    return xproto.decodeInternAtomReply(reply.bytes).atom;
}

const Window = struct {
    id: id.SurfaceId,
    xid: u32,
    desc: surface.SurfaceDesc,
    foreign: prism.platform.x11.ForeignWindow,
    hal: *prism.Surface,
    target: *prism.Resource,
    width: u32,
    height: u32,
    redraw_pending: bool = true,
    activated: bool = false,
    cursor_hidden: bool = false,
};

pub const X11 = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    environ: *const std.process.Environ.Map,
    display_name: []const u8,
    client: x11.Client,
    screen: x11.wire.Screen,
    wm_protocols: u32,
    wm_delete_window: u32,
    wake_fd: posix.fd_t,
    device: prism.Device,
    driver_name: []const u8,
    context: prism.Context,
    next_id: u32 = 1,
    window: ?*Window = null,
    keyboard: keyboard_mod.KeyboardState,
    blank_cursor: u32 = 0,
    keys_down: [256]bool = @splat(false),
    /// Hides the host cursor over the window. May change at any time.
    hide_host_cursor: bool = false,

    pub fn init(gpa: std.mem.Allocator, io: std.Io, display_name: []const u8, environ: *const std.process.Environ.Map, opts: options.Options) !*X11 {
        var client = try x11.Client.open(gpa, io, display_name, null, environ);
        errdefer client.close();
        const screen = client.defaultScreen() orelse return error.InitializationFailed;
        const wm_protocols = try internAtom(&client, gpa, "WM_PROTOCOLS");
        const wm_delete_window = try internAtom(&client, gpa, "WM_DELETE_WINDOW");
        var keyboard = openKeyboard(gpa, io, &client, environ);
        errdefer keyboard.deinit();
        _ = enableDetectableRepeat(&client);

        const selected: prism.drivers.Selected = blk: {
            if (opts.driver) |name| {
                const driver = prism.drivers.select(name, io) orelse return error.UnknownDriver;
                break :blk .{ .driver = driver, .device = try driver.createDevice(gpa, io) };
            }
            break :blk prism.drivers.createBestDevice(gpa, io) orelse return error.NoWorkingDriver;
        };
        errdefer selected.device.deinit();
        const context = try selected.device.createContext();
        errdefer context.deinit();

        const wakeup_rc = linux.eventfd(0, linux.EFD.CLOEXEC | linux.EFD.NONBLOCK);
        if (linux.errno(wakeup_rc) != .SUCCESS) return error.EventfdFailed;
        const wake_fd: posix.fd_t = @intCast(wakeup_rc);
        errdefer _ = linux.close(wake_fd);

        const self = try gpa.create(X11);
        self.* = .{
            .gpa = gpa,
            .io = io,
            .environ = environ,
            .display_name = display_name,
            .client = client,
            .screen = screen,
            .wm_protocols = wm_protocols,
            .wm_delete_window = wm_delete_window,
            .wake_fd = wake_fd,
            .device = selected.device,
            .driver_name = selected.driver.name,
            .context = context,
            .keyboard = keyboard,
        };
        return self;
    }

    pub fn backend(self: *X11) backend_mod.Backend {
        return .{ .ptr = self, .vtable = &vtable };
    }

    fn cast(ptr: *anyopaque) *X11 {
        return @ptrCast(@alignCast(ptr));
    }

    fn findWindow(self: *X11, sid: id.SurfaceId) !*Window {
        const window = self.window orelse return error.NoSurface;
        return if (window.id == sid) window else error.NoSurface;
    }

    fn makeTarget(self: *X11, width: u32, height: u32) !*prism.Resource {
        return self.device.createResource(.{ .image = .{
            .width = width,
            .height = height,
            .format = .rgba8_unorm,
            .usage = .{ .render_target = true },
        } });
    }

    fn createSurface(ptr: *anyopaque, desc: surface.SurfaceDesc) anyerror!surface.Surface {
        const self = cast(ptr);
        if (self.window != null) return error.Unsupported;
        if (desc.color.isHdr()) return error.UnsupportedFormat;

        const width = if (desc.width != 0) desc.width else 800;
        const height = if (desc.height != 0) desc.height else 600;
        if (width > std.math.maxInt(u16) or height > std.math.maxInt(u16)) return error.InvalidSize;

        const xid = self.client.generateId();
        _ = try xproto.create_window(&self.client, self.gpa, self.screen.root_depth, xid, self.screen.root, 0, 0, @intCast(width), @intCast(height), 0, 1, self.screen.root_visual, .{
            .background_pixel = self.screen.black_pixel,
            .border_pixel = self.screen.black_pixel,
            .event_mask = window_event_mask,
        });
        errdefer _ = xproto.destroy_window(&self.client, xid) catch {};

        _ = try xproto.change_property(&self.client, self.gpa, 0, xid, self.wm_protocols, atom_atom, 32, 1, std.mem.asBytes(&self.wm_delete_window));
        const title = if (desc.title.len != 0) desc.title else "lattice";
        _ = try xproto.change_property(&self.client, self.gpa, 0, xid, atom_wm_name, atom_string, 8, @intCast(title.len), title);
        const wm_class = "lattice\x00Lattice\x00";
        _ = try xproto.change_property(&self.client, self.gpa, 0, xid, atom_wm_class, atom_string, 8, @intCast(wm_class.len), wm_class);
        _ = try xproto.map_window(&self.client, xid);

        const geometry_cookie = try xproto.get_geometry(&self.client, xid);
        var xe: x11.wire.XError = undefined;
        var geometry = try self.client.awaitReply(xproto.GetGeometryReply, geometry_cookie, &xe);
        geometry.deinit();

        var foreign = try prism.platform.x11.wrapWindow(self.gpa, self.io, self.display_name, self.environ, xid);
        errdefer foreign.deinit();
        const target = try self.makeTarget(width, height);
        errdefer self.device.destroyResource(target);

        const sid = id.SurfaceId.from(self.next_id);
        self.next_id += 1;
        const window = try self.gpa.create(Window);
        errdefer self.gpa.destroy(window);
        window.* = .{ .id = sid, .xid = xid, .desc = desc, .foreign = foreign, .hal = undefined, .target = target, .width = width, .height = height };
        window.hal = try self.device.createSurface(@ptrCast(&window.foreign.surface));
        self.window = window;
        self.syncCursor(window);
        return .{ .id = sid, .desc = desc };
    }

    fn destroySurface(ptr: *anyopaque, sid: id.SurfaceId) void {
        const self = cast(ptr);
        const window = self.window orelse return;
        if (window.id != sid) return;
        self.device.destroyResource(window.target);
        self.device.destroySurface(window.hal);
        window.foreign.deinit();
        _ = xproto.destroy_window(&self.client, window.xid) catch {};
        self.gpa.destroy(window);
        self.window = null;
    }

    fn surfaceRenderTarget(ptr: *anyopaque, sid: id.SurfaceId) anyerror!surface.RenderTarget {
        const self = cast(ptr);
        const window = try self.findWindow(sid);
        if (window.width == 0 or window.height == 0) return error.InvalidSize;
        return .{ .context = &self.context, .target = window.target, .width = window.width, .height = window.height, .format = .xrgb8888 };
    }

    fn commitFrame(ptr: *anyopaque, sid: id.SurfaceId) anyerror!void {
        const self = cast(ptr);
        const window = try self.findWindow(sid);
        try self.context.present(window.hal, window.target);
    }

    fn renderAvailable(ptr: *anyopaque, sid: id.SurfaceId) bool {
        _ = cast(ptr).findWindow(sid) catch return false;
        return true;
    }

    fn enumerateOutputs(_: *anyopaque) []const output.Output {
        return &.{};
    }

    fn capabilities(_: *anyopaque) backend_mod.Capabilities {
        return .{ .hdr = false, .formats = &.{.xrgb8888} };
    }

    fn seatCapabilities(_: *anyopaque) event.SeatCapabilities {
        return .{ .pointer = true, .keyboard = true };
    }

    fn dispatchIncoming(self: *X11, incoming: x11.connection.Incoming, sink: backend_mod.EventSink, sink_ctx: *anyopaque) !void {
        const window = self.window orelse return;
        switch (incoming) {
            .err => return error.DeviceLost,
            .event => |raw| switch (xproto.decodeEvent(&raw.bytes)) {
                .configure_notify => |ev| {
                    if (ev.window != window.xid or ev.width == 0 or ev.height == 0 or (ev.width == window.width and ev.height == window.height)) return;
                    const replacement = try self.makeTarget(ev.width, ev.height);
                    self.device.destroyResource(window.target);
                    window.target = replacement;
                    window.width = ev.width;
                    window.height = ev.height;
                    sink(sink_ctx, .{ .resized = .{ .surface = window.id, .width = ev.width, .height = ev.height } });
                    window.redraw_pending = true;
                },
                .destroy_notify => |ev| if (ev.window == window.xid) sink(sink_ctx, .{ .close_requested = window.id }),
                .client_message => |ev| {
                    if (ev.window == window.xid and ev.type == self.wm_protocols and raw.bytes[1] == 32 and
                        std.mem.readInt(u32, raw.bytes[12..16], @import("builtin").cpu.arch.endian()) == self.wm_delete_window)
                        sink(sink_ctx, .{ .close_requested = window.id });
                },
                .key_press => |ev| if (ev.event == window.xid) self.emitKey(ev.detail, ev.state, true, sink, sink_ctx),
                .key_release => |ev| if (ev.event == window.xid) self.emitKey(ev.detail, ev.state, false, sink, sink_ctx),
                .button_press => |ev| if (ev.event == window.xid) emitButton(window, ev.detail, true, sink, sink_ctx),
                .button_release => |ev| if (ev.event == window.xid) emitButton(window, ev.detail, false, sink, sink_ctx),
                .motion_notify => |ev| if (ev.event == window.xid) emitMotion(window, ev.event_x, ev.event_y, sink, sink_ctx),
                .enter_notify => |ev| if (ev.event == window.xid) emitMotion(window, ev.event_x, ev.event_y, sink, sink_ctx),
                .focus_in => |ev| if (ev.event == window.xid) self.setActivated(window, ev.detail, ev.mode, true, sink, sink_ctx),
                .focus_out => |ev| if (ev.event == window.xid) self.setActivated(window, ev.detail, ev.mode, false, sink, sink_ctx),
                else => {},
            },
        }
    }

    fn emitKey(self: *X11, detail: u8, state: u16, pressed: bool, sink: backend_mod.EventSink, sink_ctx: *anyopaque) void {
        if (detail < 8) return;
        if (pressed and self.keys_down[detail]) return;
        self.keys_down[detail] = pressed;
        const locked = state & mod_lock_bits;
        self.keyboard.updateMods(state & 0xff & ~mod_lock_bits, 0, locked, @as(i32, (state >> 13) & 3));
        const translated = self.keyboard.translate(detail - 8, pressed) catch return;
        sink(sink_ctx, .{ .input = .{ .key = .{
            .keycode = detail - 8,
            .state = if (pressed) .pressed else .released,
            .keysym = translated.keysym,
            .mods = translated.mods,
            .text = translated.text,
        } } });
    }

    fn emitButton(window: *Window, detail: u8, pressed: bool, sink: backend_mod.EventSink, sink_ctx: *anyopaque) void {
        if (wheelDelta(detail)) |delta| {
            if (pressed) sink(sink_ctx, .{ .input = .{ .pointer_axis = .{ .surface = window.id, .horizontal = delta[0], .vertical = delta[1] } } });
            return;
        }
        const button = evdevButton(detail) orelse return;
        sink(sink_ctx, .{ .input = .{ .pointer_button = .{
            .surface = window.id,
            .button = button,
            .state = if (pressed) .pressed else .released,
        } } });
    }

    fn emitMotion(window: *Window, x: i16, y: i16, sink: backend_mod.EventSink, sink_ctx: *anyopaque) void {
        sink(sink_ctx, .{ .input = .{ .pointer_motion = .{ .surface = window.id, .x = @floatFromInt(x), .y = @floatFromInt(y) } } });
    }

    /// Only focus that lands on the window itself counts. Pointer and root focus details are ignored.
    fn setActivated(self: *X11, window: *Window, detail: u8, mode: u8, activated: bool, sink: backend_mod.EventSink, sink_ctx: *anyopaque) void {
        if (mode != focus_mode_normal and mode != focus_mode_while_grabbed) return;
        if (detail == 2 or detail >= 5) return;
        if (window.activated == activated) return;
        window.activated = activated;
        if (!activated) self.keys_down = @splat(false);
        sink(sink_ctx, .{ .window_configured = .{
            .surface = window.id,
            .width = window.width,
            .height = window.height,
            .decoration_mode = .server_side,
            .state = .{ .activated = activated },
        } });
    }

    fn blankCursor(self: *X11) !u32 {
        if (self.blank_cursor != 0) return self.blank_cursor;
        const pixmap = self.client.generateId();
        _ = try xproto.create_pixmap(&self.client, 1, pixmap, self.screen.root, 1, 1);
        defer _ = xproto.free_pixmap(&self.client, pixmap) catch {};
        const gc = self.client.generateId();
        _ = try xproto.create_gc(&self.client, self.gpa, gc, pixmap, .{ .foreground = 0 });
        defer _ = xproto.free_gc(&self.client, gc) catch {};
        const clear = [_]u8{ 0, 0, 0, 0, 1, 0, 1, 0 };
        _ = try xproto.poly_fill_rectangle(&self.client, self.gpa, pixmap, gc, &clear);
        const cursor = self.client.generateId();
        _ = try xproto.create_cursor(&self.client, cursor, pixmap, pixmap, 0, 0, 0, 0, 0, 0, 0, 0);
        self.blank_cursor = cursor;
        return cursor;
    }

    fn syncCursor(self: *X11, window: *Window) void {
        if (window.cursor_hidden == self.hide_host_cursor) return;
        var cursor: u32 = 0;
        if (self.hide_host_cursor) cursor = self.blankCursor() catch return;
        _ = xproto.change_window_attributes(&self.client, self.gpa, window.xid, .{ .cursor = cursor }) catch return;
        window.cursor_hidden = self.hide_host_cursor;
    }

    fn drainBuffered(self: *X11, sink: backend_mod.EventSink, sink_ctx: *anyopaque) !bool {
        var any = false;
        while (try self.client.pollEvent()) |incoming| {
            any = true;
            try self.dispatchIncoming(incoming, sink, sink_ctx);
        }
        return any;
    }

    fn pump(ptr: *anyopaque, timeout_ms: ?u32, sink: backend_mod.EventSink, sink_ctx: *anyopaque) anyerror!void {
        const self = cast(ptr);
        if (self.window) |window| {
            self.syncCursor(window);
            if (window.redraw_pending) {
                window.redraw_pending = false;
                sink(sink_ctx, .{ .redraw_requested = window.id });
                return;
            }
        }

        var drained = try self.drainBuffered(sink, sink_ctx);
        var fds = [_]posix.pollfd{
            .{ .fd = self.client.connectionFd(), .events = linux.POLL.IN, .revents = 0 },
            .{ .fd = self.wake_fd, .events = linux.POLL.IN, .revents = 0 },
        };
        const wait: i32 = if (drained) 0 else if (timeout_ms) |ms| @intCast(ms) else -1;
        _ = try posix.poll(&fds, wait);
        if (fds[1].revents & linux.POLL.IN != 0) {
            var value: u64 = 0;
            _ = linux.read(self.wake_fd, @ptrCast(&value), @sizeOf(u64));
        }
        if (fds[0].revents & linux.POLL.IN != 0) {
            // pollEvent only parses bytes already buffered, so read from the socket first.
            self.client.conn.net_reader.interface.fillMore() catch return error.DeviceLost;
            drained = try self.drainBuffered(sink, sink_ctx) or drained;
        }
        if (self.window) |window| {
            if (window.redraw_pending) {
                window.redraw_pending = false;
                sink(sink_ctx, .{ .redraw_requested = window.id });
            }
        }
    }

    fn wakeup(ptr: *anyopaque) void {
        const value: u64 = 1;
        _ = linux.write(cast(ptr).wake_fd, @ptrCast(&value), @sizeOf(u64));
    }

    fn fd(ptr: *anyopaque) ?posix.fd_t {
        return cast(ptr).client.connectionFd();
    }

    fn renderDevice(ptr: *anyopaque) ?*prism.Device {
        return &cast(ptr).device;
    }

    fn applyPointerConstraint(_: *anyopaque, _: backend_mod.PointerConstraintReq) void {}

    fn setCursorVisible(ptr: *anyopaque, sid: id.SurfaceId, visible: bool) void {
        const self = cast(ptr);
        const window = self.findWindow(sid) catch return;
        self.hide_host_cursor = !visible;
        self.syncCursor(window);
    }

    fn deinitVt(ptr: *anyopaque) void {
        const self = cast(ptr);
        if (self.window) |window| destroySurface(self, window.id);
        if (self.blank_cursor != 0) _ = xproto.free_cursor(&self.client, self.blank_cursor) catch {};
        self.keyboard.deinit();
        self.context.deinit();
        self.device.deinit();
        self.client.close();
        _ = linux.close(self.wake_fd);
        self.gpa.destroy(self);
    }

    const vtable = backend_mod.VTable{
        .createSurface = createSurface,
        .destroySurface = destroySurface,
        .surfaceRenderTarget = surfaceRenderTarget,
        .commitFrame = commitFrame,
        .renderAvailable = renderAvailable,
        .enumerateOutputs = enumerateOutputs,
        .capabilities = capabilities,
        .seatCapabilities = seatCapabilities,
        .pump = pump,
        .wakeup = wakeup,
        .fd = fd,
        .renderDevice = renderDevice,
        .applyPointerConstraint = applyPointerConstraint,
        .setCursorVisible = setCursorVisible,
        .deinit = deinitVt,
    };
};

test "X11 is an SDR presentation backend" {
    const caps = X11.capabilities(undefined);
    try std.testing.expect(!caps.hdr);
    try std.testing.expectEqualSlices(color.PixelFormat, &.{.xrgb8888}, caps.formats);
}
