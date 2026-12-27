//! Direct ext-image-copy-capture client for an output or a foreign toplevel.
//!
//! Uses a private Wayland connection (independent of GTK/GDK) and binds the
//! Aqueous capture-color manager at v2 so the per-format session encoding and
//! per-frame encoding are known before export. With `prefer_hdr` the client
//! selects a 10-bit BT.2020/PQ format when the session advertises one, falling
//! back to the compositor's 8-bit SDR conversion otherwise.
const std = @import("std");
const posix = std.posix;
const wayland = @import("wayland");
const wl = wayland.client.wl;
const ext = wayland.client.ext;
const aq = wayland.client.aqueous;
const image = @import("image.zig");

const log = std.log.scoped(.snapper_capture);

const timeout_ms: u32 = 5000;
const poll_slice_ms: i32 = 50;

pub const Options = struct {
    output_name: ?[]const u8 = null,
    toplevel_id: ?[]const u8 = null,
    paint_cursors: bool = false,
    prefer_hdr: bool = false,
};

pub const Capture = struct {
    width: u32,
    height: u32,
    format: image.Format,
    transform: u8,
    encoding: image.Encoding,
    /// The capture selected a 10-bit HDR format.
    hdr_selected: bool = false,
    /// HDR was requested but the compositor offered no 10-bit PQ format.
    hdr_fallback: bool = false,
    /// Owned 4-byte-per-pixel bytes, stride width*4; caller frees.
    pixels: []u8,
};

pub const PickedFormat = struct { format: image.Format, shm: wl.Shm.Format };

const FormatChoice = struct { shm: u32, format: image.Format };
const sdr_choices = [_]FormatChoice{
    .{ .shm = 1, .format = .xrgb8888 }, // WL_SHM_FORMAT_XRGB8888
    .{ .shm = 0, .format = .argb8888 }, // WL_SHM_FORMAT_ARGB8888
    .{ .shm = 0x34324258, .format = .xbgr8888 }, // DRM_FORMAT_XBGR8888
    .{ .shm = 0x34324241, .format = .abgr8888 }, // DRM_FORMAT_ABGR8888
};
const hdr_choices = [_]FormatChoice{
    .{ .shm = 0x30335258, .format = .xrgb2101010 }, // DRM_FORMAT_XRGB2101010
    .{ .shm = 0x30335241, .format = .argb2101010 }, // DRM_FORMAT_ARGB2101010
    .{ .shm = 0x30334258, .format = .xbgr2101010 }, // DRM_FORMAT_XBGR2101010
    .{ .shm = 0x30334241, .format = .abgr2101010 }, // DRM_FORMAT_ABGR2101010
};

pub const SessionFormat = struct {
    fourcc: u32,
    encoding: image.Encoding.Described,
};

/// Per-format expected encoding from `aqueous_capture_color_session_v1`.
pub const SessionInfo = struct {
    entries: [16]SessionFormat = undefined,
    len: usize = 0,

    fn clear(self: *SessionInfo) void {
        self.len = 0;
    }

    fn put(self: *SessionInfo, item: SessionFormat) void {
        for (self.entries[0..self.len]) |*entry| {
            if (entry.fourcc == item.fourcc) {
                entry.* = item;
                return;
            }
        }
        if (self.len < self.entries.len) {
            self.entries[self.len] = item;
            self.len += 1;
        }
    }

    pub fn get(self: *const SessionInfo, fourcc: u32) ?image.Encoding.Described {
        for (self.entries[0..self.len]) |entry| {
            if (entry.fourcc == fourcc) return entry.encoding;
        }
        return null;
    }
};

pub const FormatSelection = struct {
    picked: PickedFormat,
    hdr: bool,
    fallback: bool,
};

/// `wl_shm` uses 0/1 for the legacy ARGB8888/XRGB8888 enums while session-info
/// reports DRM fourcc codes for every format.
pub fn shmFormatToFourcc(value: u32) u32 {
    return switch (value) {
        0 => 0x34325241, // DRM_FORMAT_ARGB8888
        1 => 0x34325258, // DRM_FORMAT_XRGB8888
        else => value,
    };
}

fn offeredValue(offered: []const wl.Shm.Format, value: u32) ?wl.Shm.Format {
    for (offered) |format| {
        if (formatInt(format) == value) return format;
    }
    return null;
}

pub fn selectFormat(
    offered: []const wl.Shm.Format,
    session_info: ?*const SessionInfo,
    prefer_hdr: bool,
) error{UnsupportedFormat}!FormatSelection {
    if (prefer_hdr) {
        for (hdr_choices) |choice| {
            const format = offeredValue(offered, choice.shm) orelse continue;
            const info = if (session_info) |s| s.get(shmFormatToFourcc(choice.shm)) else null;
            const is_hdr = if (info) |desc|
                desc.primaries == image.Primaries.bt2020 and desc.transfer == image.Transfer.pq
            else
                false;
            if (is_hdr) return .{ .picked = .{ .format = choice.format, .shm = format }, .hdr = true, .fallback = false };
        }
    }
    for (sdr_choices) |choice| {
        if (offeredValue(offered, choice.shm)) |format| {
            return .{ .picked = .{ .format = choice.format, .shm = format }, .hdr = false, .fallback = prefer_hdr };
        }
    }
    return error.UnsupportedFormat;
}

fn formatInt(format: wl.Shm.Format) u32 {
    return @intCast(@backingInt(format));
}

const OutputState = struct {
    proxy: *wl.Output,
    name: [64]u8 = undefined,
    name_len: usize = 0,
    transform: u8 = 0,

    fn nameSlice(self: *const OutputState) []const u8 {
        return self.name[0..self.name_len];
    }
};

const ToplevelState = struct {
    proxy: *ext.ForeignToplevelHandleV1,
    id: [128]u8 = undefined,
    id_len: usize = 0,
    done: bool = false,
    closed: bool = false,

    fn idSlice(self: *const ToplevelState) []const u8 {
        return self.id[0..self.id_len];
    }

    fn setId(self: *ToplevelState, value: []const u8) void {
        if (value.len == 0 or value.len > self.id.len) {
            self.id_len = 0;
            return;
        }
        @memcpy(self.id[0..value.len], value);
        self.id_len = value.len;
    }
};

const State = struct {
    allocator: std.mem.Allocator,
    display: *wl.Display,
    want_toplevel: bool,
    registry: ?*wl.Registry = null,
    shm: ?*wl.Shm = null,
    source_mgr: ?*ext.OutputImageCaptureSourceManagerV1 = null,
    copy_mgr: ?*ext.ImageCopyCaptureManagerV1 = null,
    color_mgr: ?*aq.CaptureColorManagerV1 = null,
    toplevel_list: ?*ext.ForeignToplevelListV1 = null,
    toplevel_mgr: ?*ext.ForeignToplevelImageCaptureSourceManagerV1 = null,
    toplevels: std.ArrayList(*ToplevelState) = .empty,
    toplevels_finished: bool = false,
    outputs: std.ArrayList(*OutputState) = .empty,

    source: ?*ext.ImageCaptureSourceV1 = null,
    session: ?*ext.ImageCopyCaptureSessionV1 = null,
    session_done: bool = false,
    session_stopped: bool = false,
    have_size: bool = false,
    width: u32 = 0,
    height: u32 = 0,
    formats: [16]wl.Shm.Format = undefined,
    formats_len: usize = 0,
    session_info: ?*aq.CaptureColorSessionV1 = null,
    session_info_done: bool = false,
    session_formats: SessionInfo = .{},

    frame: ?*ext.ImageCopyCaptureFrameV1 = null,
    color: ?*aq.CaptureColorInfoV1 = null,
    frame_ready: bool = false,
    frame_failed: bool = false,
    frame_transform: ?u8 = null,
    color_described: bool = false,
    encoding: image.Encoding = .unavailable,

    fn deinit(self: *State) void {
        if (self.session_info) |info| info.destroy();
        if (self.color) |color| color.destroy();
        if (self.frame) |frame| frame.destroy();
        if (self.session) |session| session.destroy();
        if (self.source) |source| source.destroy();
        if (self.copy_mgr) |manager| manager.destroy();
        if (self.source_mgr) |manager| manager.destroy();
        if (self.color_mgr) |manager| manager.destroy();
        if (self.toplevel_mgr) |manager| manager.destroy();
        if (self.toplevel_list) |list| list.destroy();
        for (self.toplevels.items) |toplevel| {
            toplevel.proxy.destroy();
            self.allocator.destroy(toplevel);
        }
        self.toplevels.deinit(self.allocator);
        if (self.shm) |shm| shm.destroy();
        for (self.outputs.items) |output| {
            output.proxy.release();
            self.allocator.destroy(output);
        }
        self.outputs.deinit(self.allocator);
        if (self.registry) |registry| registry.destroy();
    }

    fn selectOutput(self: *State, wanted: ?[]const u8) !*OutputState {
        if (self.outputs.items.len == 0) return error.NoOutputs;
        const name = wanted orelse return self.outputs.items[0];
        for (self.outputs.items) |output| {
            if (std.mem.eql(u8, output.nameSlice(), name)) return output;
        }
        return error.OutputNotFound;
    }

    fn findToplevel(self: *State, id: []const u8) !*ToplevelState {
        for (self.toplevels.items) |toplevel| {
            if (!toplevel.closed and toplevel.done and toplevel.id_len > 0 and std.mem.eql(u8, toplevel.idSlice(), id)) return toplevel;
        }
        return error.WindowNotFound;
    }
};

fn registryEvent(registry: *wl.Registry, event: wl.Registry.Event, state: *State) void {
    switch (event) {
        .global => |global| {
            const name = std.mem.span(global.interface);
            if (std.mem.eql(u8, name, std.mem.span(wl.Shm.interface.name))) {
                if (state.shm == null) state.shm = registry.bind(global.name, wl.Shm, 1) catch null;
            } else if (std.mem.eql(u8, name, std.mem.span(wl.Output.interface.name))) {
                if (global.version >= 4 and state.outputs.items.len < 16) {
                    const proxy = registry.bind(global.name, wl.Output, 4) catch return;
                    const output = state.allocator.create(OutputState) catch {
                        proxy.release();
                        return;
                    };
                    output.* = .{ .proxy = proxy };
                    state.outputs.append(state.allocator, output) catch {
                        proxy.release();
                        state.allocator.destroy(output);
                        return;
                    };
                    proxy.setListener(*OutputState, outputEvent, output);
                }
            } else if (std.mem.eql(u8, name, std.mem.span(ext.OutputImageCaptureSourceManagerV1.interface.name))) {
                if (state.source_mgr == null) state.source_mgr = registry.bind(global.name, ext.OutputImageCaptureSourceManagerV1, 1) catch null;
            } else if (std.mem.eql(u8, name, std.mem.span(ext.ImageCopyCaptureManagerV1.interface.name))) {
                if (state.copy_mgr == null) state.copy_mgr = registry.bind(global.name, ext.ImageCopyCaptureManagerV1, 1) catch null;
            } else if (std.mem.eql(u8, name, std.mem.span(aq.CaptureColorManagerV1.interface.name))) {
                if (state.color_mgr == null) {
                    // v2 adds get_session_info; binding min(server, 2) keeps
                    // compatibility with v1 servers.
                    const version: u32 = @min(global.version, 2);
                    state.color_mgr = registry.bind(global.name, aq.CaptureColorManagerV1, version) catch null;
                }
            } else if (state.want_toplevel and std.mem.eql(u8, name, std.mem.span(ext.ForeignToplevelListV1.interface.name))) {
                if (state.toplevel_list == null) {
                    state.toplevel_list = registry.bind(global.name, ext.ForeignToplevelListV1, 1) catch null;
                    if (state.toplevel_list) |list| list.setListener(*State, toplevelListEvent, state);
                }
            } else if (state.want_toplevel and std.mem.eql(u8, name, std.mem.span(ext.ForeignToplevelImageCaptureSourceManagerV1.interface.name))) {
                if (state.toplevel_mgr == null) state.toplevel_mgr = registry.bind(global.name, ext.ForeignToplevelImageCaptureSourceManagerV1, 1) catch null;
            }
        },
        .global_remove => {},
    }
}

fn toplevelListEvent(_: *ext.ForeignToplevelListV1, event: ext.ForeignToplevelListV1.Event, state: *State) void {
    switch (event) {
        .toplevel => |value| {
            if (state.toplevels.items.len >= 256) {
                value.toplevel.destroy();
                return;
            }
            const toplevel = state.allocator.create(ToplevelState) catch {
                value.toplevel.destroy();
                return;
            };
            toplevel.* = .{ .proxy = value.toplevel };
            state.toplevels.append(state.allocator, toplevel) catch {
                value.toplevel.destroy();
                state.allocator.destroy(toplevel);
                return;
            };
            value.toplevel.setListener(*ToplevelState, toplevelEvent, toplevel);
        },
        .finished => state.toplevels_finished = true,
    }
}

fn toplevelEvent(_: *ext.ForeignToplevelHandleV1, event: ext.ForeignToplevelHandleV1.Event, toplevel: *ToplevelState) void {
    switch (event) {
        .identifier => |value| toplevel.setId(std.mem.span(value.identifier)),
        .done => toplevel.done = true,
        .closed => toplevel.closed = true,
        else => {},
    }
}

fn outputEvent(_: *wl.Output, event: wl.Output.Event, output: *OutputState) void {
    switch (event) {
        .name => |value| {
            const name = std.mem.span(value.name);
            const len = @min(name.len, output.name.len);
            @memcpy(output.name[0..len], name[0..len]);
            output.name_len = len;
        },
        .geometry => |value| output.transform = @intCast(@backingInt(value.transform)),
        else => {},
    }
}

fn sessionEvent(_: *ext.ImageCopyCaptureSessionV1, event: ext.ImageCopyCaptureSessionV1.Event, state: *State) void {
    switch (event) {
        .buffer_size => |value| {
            state.width = value.width;
            state.height = value.height;
            state.have_size = true;
        },
        .shm_format => |value| {
            if (state.formats_len < state.formats.len) {
                state.formats[state.formats_len] = value.format;
                state.formats_len += 1;
            }
        },
        .done => state.session_done = true,
        .stopped => state.session_stopped = true,
        else => {},
    }
}

fn sessionInfoEvent(_: *aq.CaptureColorSessionV1, event: aq.CaptureColorSessionV1.Event, state: *State) void {
    switch (event) {
        .format => |value| {
            state.session_formats.put(.{
                .fourcc = value.format,
                .encoding = .{
                    .primaries = @intCast(@backingInt(value.primaries)),
                    .transfer = @intCast(@backingInt(value.transfer_function)),
                    .reference_white = value.reference_white,
                    .sdr_white = value.sdr_white,
                },
            });
        },
        .done => state.session_info_done = true,
    }
}

fn frameEvent(_: *ext.ImageCopyCaptureFrameV1, event: ext.ImageCopyCaptureFrameV1.Event, state: *State) void {
    switch (event) {
        .transform => |value| state.frame_transform = @intCast(@backingInt(value.transform)),
        .ready => state.frame_ready = true,
        .failed => state.frame_failed = true,
        else => {},
    }
}

fn colorEvent(_: *aq.CaptureColorInfoV1, event: aq.CaptureColorInfoV1.Event, state: *State) void {
    switch (event) {
        .encoding => |value| {
            state.encoding = .{ .described = .{
                .primaries = @intCast(@backingInt(value.primaries)),
                .transfer = @intCast(@backingInt(value.transfer_function)),
                .reference_white = value.reference_white,
                .sdr_white = value.sdr_white,
            } };
        },
        .mastering_display => |value| {
            if (state.encoding == .described) {
                state.encoding.described.mastering_display = .{
                    .red_x = value.red_x,
                    .red_y = value.red_y,
                    .green_x = value.green_x,
                    .green_y = value.green_y,
                    .blue_x = value.blue_x,
                    .blue_y = value.blue_y,
                    .white_x = value.white_x,
                    .white_y = value.white_y,
                    .min_luminance = value.min_luminance,
                    .max_luminance = value.max_luminance,
                };
            }
        },
        .content_light => |value| {
            if (state.encoding == .described) {
                state.encoding.described.content_light = .{
                    .max_cll = value.max_cll,
                    .max_fall = value.max_fall,
                };
            }
        },
        .done => state.color_described = true,
        .unavailable => {
            state.encoding = .unavailable;
            state.color_described = true;
        },
    }
}

fn sessionDone(state: *const State) bool {
    return state.session_done or state.session_stopped;
}

fn sessionInfoDone(state: *const State) bool {
    return state.session_info_done;
}

fn toplevelsDone(state: *const State) bool {
    return state.toplevels_finished;
}

fn frameDone(state: *const State) bool {
    return state.frame_ready or state.frame_failed;
}

/// Poll-driven libwayland pump: no GLib loop and a bounded wait.
fn pump(display: *wl.Display, slice_ms: i32) !bool {
    if (wl.Display.prepareRead(display)) {
        var fds = [_]posix.pollfd{.{
            .fd = wl.Display.getFd(display),
            .events = posix.POLL.IN,
            .revents = 0,
        }};
        const ready = posix.poll(&fds, slice_ms) catch |err| {
            wl.Display.cancelRead(display);
            return err;
        };
        if (ready == 0) {
            wl.Display.cancelRead(display);
            return false;
        }
        switch (wl.Display.readEvents(display)) {
            .SUCCESS => {},
            else => return error.WaylandReadFailed,
        }
    }
    switch (wl.Display.dispatchPending(display)) {
        .SUCCESS => {},
        else => return error.WaylandDispatchFailed,
    }
    return true;
}

fn waitFor(state: *State, comptime done: fn (*const State) bool) !void {
    try waitForLimited(state, done, timeout_ms);
}

fn waitForLimited(state: *State, comptime done: fn (*const State) bool, timeout: u32) !void {
    var waited: u32 = 0;
    while (!done(state)) {
        if (waited >= timeout) return error.CaptureTimeout;
        _ = try pump(state.display, poll_slice_ms);
        waited += @intCast(poll_slice_ms);
    }
}

fn findToplevelHandle(state: *State, id: []const u8) !*ext.ForeignToplevelHandleV1 {
    if (state.toplevel_mgr == null) return error.CaptureUnavailable;
    if (state.toplevel_list == null) return error.WindowUnavailable;
    // The list does not send `finished` until `stop` is requested; poll until
    // the matching handle has sent its identifier and done events.
    var waited: u32 = 0;
    while (true) {
        for (state.toplevels.items) |toplevel| {
            if (!toplevel.closed and toplevel.done and toplevel.id_len > 0 and std.mem.eql(u8, toplevel.idSlice(), id)) {
                return toplevel.proxy;
            }
        }
        if (waited >= 2000) return error.WindowNotFound;
        _ = try pump(state.display, poll_slice_ms);
        waited += @intCast(poll_slice_ms);
    }
}

pub fn capture(allocator: std.mem.Allocator, options: Options) !Capture {
    const display = wl.Display.connect(null) catch return error.WaylandUnavailable;
    defer wl.Display.disconnect(display);

    var state: State = .{ .allocator = allocator, .display = display, .want_toplevel = options.toplevel_id != null };
    defer state.deinit();

    const registry = display.getRegistry() catch return error.OutOfMemory;
    state.registry = registry;
    registry.setListener(*State, registryEvent, &state);
    // Two roundtrips: globals first, then wl_output name/geometry events.
    if (wl.Display.roundtrip(display) != .SUCCESS) return error.WaylandRoundtripFailed;
    if (wl.Display.roundtrip(display) != .SUCCESS) return error.WaylandRoundtripFailed;

    const shm = state.shm orelse return error.ShmUnavailable;
    const copy_mgr = state.copy_mgr orelse return error.CaptureUnavailable;
    const color_mgr = state.color_mgr orelse return error.ColorMetadataUnavailable;

    var output_transform: u8 = 0;
    if (options.toplevel_id) |id| {
        const handle = try findToplevelHandle(&state, id);
        const toplevel_mgr = state.toplevel_mgr orelse return error.CaptureUnavailable;
        state.source = try toplevel_mgr.createSource(handle);
    } else {
        const output = try state.selectOutput(options.output_name);
        const source_mgr = state.source_mgr orelse return error.CaptureUnavailable;
        output_transform = output.transform;
        state.source = try source_mgr.createSource(output.proxy);
    }

    const session_options: ext.ImageCopyCaptureManagerV1.Options = .{
        // Scene/toplevel captures do not composite the pointer in phase 2.
        .paint_cursors = options.paint_cursors and options.toplevel_id == null,
    };
    state.session = try copy_mgr.createSession(state.source.?, session_options);
    state.session.?.setListener(*State, sessionEvent, &state);
    if (wl.Display.flush(display) != .SUCCESS) return error.WaylandFlushFailed;
    try waitFor(&state, sessionDone);
    if (state.session_stopped) return error.CaptureStopped;
    if (!state.have_size or state.width == 0 or state.height == 0) return error.InvalidBuffer;

    // v2: ask which encoding each offered format will carry. This must happen
    // after the session's `done` and before selecting the buffer format.
    if (color_mgr.getVersion() >= 2) {
        state.session_formats.clear();
        state.session_info_done = false;
        state.session_info = try color_mgr.getSessionInfo(state.session.?);
        state.session_info.?.setListener(*State, sessionInfoEvent, &state);
        if (wl.Display.flush(display) != .SUCCESS) return error.WaylandFlushFailed;
        try waitFor(&state, sessionInfoDone);
    }

    const selection = try selectFormat(
        state.formats[0..state.formats_len],
        if (state.session_info != null) &state.session_formats else null,
        options.prefer_hdr,
    );
    if (selection.fallback) log.info("hdr requested but no 10-bit PQ format was offered; falling back to SDR", .{});
    const picked = selection.picked;
    if (state.width > 32768 or state.height > 32768) return error.InvalidBuffer;
    const stride: u32 = state.width * 4;
    const size: u64 = @as(u64, stride) * state.height;
    if (size > std.math.maxInt(i32) or size > std.math.maxInt(usize)) return error.InvalidBuffer;

    // MFD_CLOEXEC keeps the shm fd out of clipboard/notification children.
    const fd = try posix.memfd_create("snapper-capture", 1);
    defer _ = std.c.close(fd);
    if (std.c.ftruncate(fd, @intCast(size)) != 0) return error.InvalidBuffer;
    const map = try posix.mmap(null, @intCast(size), .{ .READ = true, .WRITE = true }, .{ .TYPE = .SHARED }, fd, 0);
    defer posix.munmap(map);

    const pool = try shm.createPool(fd, @intCast(size));
    defer pool.destroy();
    const buffer = try pool.createBuffer(0, @intCast(state.width), @intCast(state.height), @intCast(stride), picked.shm);
    defer buffer.destroy();

    state.frame = try state.session.?.createFrame();
    state.frame.?.setListener(*State, frameEvent, &state);
    state.color = try color_mgr.getFrameInfo(state.frame.?);
    state.color.?.setListener(*State, colorEvent, &state);
    state.frame.?.attachBuffer(buffer);
    state.frame.?.damageBuffer(0, 0, @intCast(state.width), @intCast(state.height));
    state.frame.?.capture();
    if (wl.Display.flush(display) != .SUCCESS) return error.WaylandFlushFailed;
    try waitFor(&state, frameDone);
    if (state.frame_failed) return error.CaptureFailed;
    if (!state.frame_ready) return error.CaptureTimeout;
    if (!state.color_described) return error.ColorMetadataUnavailable;

    const pixels = try allocator.alloc(u8, @intCast(size));
    @memcpy(pixels, map[0..@intCast(size)]);
    log.debug("captured {d}x{d} transform={d} format={s} hdr={} encoding={any}", .{
        state.width,
        state.height,
        state.frame_transform orelse output_transform,
        @tagName(picked.format),
        selection.hdr,
        state.encoding,
    });
    return .{
        .width = state.width,
        .height = state.height,
        .format = picked.format,
        .transform = state.frame_transform orelse output_transform,
        .encoding = state.encoding,
        .hdr_selected = selection.hdr,
        .hdr_fallback = selection.fallback,
        .pixels = pixels,
    };
}

const test_sdr: SessionFormat = .{ .fourcc = 0x34325258, .encoding = .{ .primaries = 1, .transfer = 1, .reference_white = 800000, .sdr_white = 800000 } };
const test_hdr: SessionFormat = .{ .fourcc = 0x30334258, .encoding = .{ .primaries = 2, .transfer = 3, .reference_white = 2030000, .sdr_white = 2030000 } };

test "format selection prefers native 8-bit SHM formats in rank order" {
    const offered = [_]wl.Shm.Format{
        @fromBackingInt(@intCast(0x30334258)), // XBGR2101010
        @fromBackingInt(@intCast(1)), // XRGB8888, Aqueous SDR-first entry on HDR outputs
    };
    var info: SessionInfo = .{};
    info.put(test_sdr);
    info.put(test_hdr);
    const picked = (try selectFormat(&offered, &info, false)).picked;
    try std.testing.expectEqual(image.Format.xrgb8888, picked.format);
    try std.testing.expectEqual(@as(u32, 1), formatInt(picked.shm));

    const argb_only = [_]wl.Shm.Format{@fromBackingInt(@intCast(0))};
    try std.testing.expectEqual(image.Format.argb8888, (try selectFormat(&argb_only, null, false)).picked.format);
    const both = [_]wl.Shm.Format{ @fromBackingInt(@intCast(0)), @fromBackingInt(@intCast(1)) };
    try std.testing.expectEqual(image.Format.xrgb8888, (try selectFormat(&both, null, false)).picked.format);

    const xbgr_only = [_]wl.Shm.Format{@fromBackingInt(@intCast(0x34324258))};
    try std.testing.expectEqual(image.Format.xbgr8888, (try selectFormat(&xbgr_only, null, false)).picked.format);

    // Only 10-bit offered and SDR requested: refuse rather than guess.
    const only_10bit = [_]wl.Shm.Format{@fromBackingInt(@intCast(0x30334258))};
    try std.testing.expectError(error.UnsupportedFormat, selectFormat(&only_10bit, &info, false));
}

test "format selection chooses 10-bit PQ for HDR and falls back to 8-bit SDR" {
    const offered = [_]wl.Shm.Format{
        @fromBackingInt(@intCast(1)), // XRGB8888 SDR conversion, offered first
        @fromBackingInt(@intCast(0x30334258)), // XBGR2101010 native PQ
    };
    var info: SessionInfo = .{};
    info.put(test_sdr);
    info.put(test_hdr);
    const hdr = try selectFormat(&offered, &info, true);
    try std.testing.expect(hdr.hdr);
    try std.testing.expect(!hdr.fallback);
    try std.testing.expectEqual(image.Format.xbgr2101010, hdr.picked.format);
    try std.testing.expectEqual(@as(u32, 0x30334258), formatInt(hdr.picked.shm));

    // Session info says the 10-bit format is not BT.2020/PQ: fall back.
    var sdr_info: SessionInfo = .{};
    sdr_info.put(.{ .fourcc = 0x30334258, .encoding = .{ .primaries = 1, .transfer = 2, .reference_white = 800000, .sdr_white = 800000 } });
    const fallback = try selectFormat(&offered, &sdr_info, true);
    try std.testing.expect(!fallback.hdr);
    try std.testing.expect(fallback.fallback);
    try std.testing.expectEqual(image.Format.xrgb8888, fallback.picked.format);

    // No session info (v1 server) cannot prove PQ: fall back as well.
    const no_info = try selectFormat(&offered, null, true);
    try std.testing.expect(!no_info.hdr and no_info.fallback);
}

test "SHM legacy enums map to DRM fourcc for session-info lookup" {
    try std.testing.expectEqual(@as(u32, 0x34325241), shmFormatToFourcc(0));
    try std.testing.expectEqual(@as(u32, 0x34325258), shmFormatToFourcc(1));
    try std.testing.expectEqual(@as(u32, 0x30334258), shmFormatToFourcc(0x30334258));
}

test "session info parser keeps the latest encoding per format" {
    var info: SessionInfo = .{};
    info.put(test_sdr);
    try std.testing.expectEqual(@as(u32, 1), info.get(0x34325258).?.primaries);
    info.put(.{ .fourcc = 0x34325258, .encoding = .{ .primaries = 2, .transfer = 3, .reference_white = 2030000, .sdr_white = 2030000 } });
    try std.testing.expectEqual(@as(u32, 2), info.get(0x34325258).?.primaries);
    try std.testing.expect(info.get(0x30334258) == null);
}
