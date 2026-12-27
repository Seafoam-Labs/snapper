//! Region selector: one layer-shell overlay per output showing a frozen SDR
//! frame, a single logical-coordinate selection spanning outputs, pointer
//! handles, keyboard-only operation and accessible live announcements.
//! Confirmation re-captures the intersecting outputs (HDR when requested and
//! every output is PQ/BT.2020), crops with outward rounding and stitches in
//! logical space.
const std = @import("std");
const gtk = @import("gtk4");
const gdk = @import("gdk4");
const gio = @import("gio2");
const glib = @import("glib2");
const gobject = @import("gobject2");
const cairo = @import("cairo1");
const layer = @import("gtk4layershell1");
const pearl = @import("libpearl");
const appearance_mod = @import("../appearance.zig");
const a11y = @import("../a11y.zig");
const capture = @import("../engine/capture.zig");
const image = @import("../engine/image.zig");
const shot_mod = @import("../shot.zig");
const settings = @import("../settings.zig");
const geometry = @import("geometry.zig");
const outputs_mod = @import("outputs.zig");

const w = pearl.widgets;
const log = std.log.scoped(.snapper_selector);

pub const OnCaptured = *const fn (context: *anyopaque, shot: shot_mod.Shot, region: geometry.Rect) void;
pub const OnCancelled = *const fn (context: *anyopaque) void;
pub const OnError = *const fn (context: *anyopaque, err: anyerror) void;

pub const Options = struct {
    allocator: std.mem.Allocator,
    app: *gtk.Application,
    presentation: *appearance_mod.Appearance,
    keep_hdr: bool = false,
    include_cursor: bool = false,
    remembered: ?geometry.Rect = null,
    remember: bool = false,
    on_captured: OnCaptured,
    on_cancelled: OnCancelled,
    on_error: ?OnError = null,
    context: *anyopaque,
};

pub const Session = struct {
    allocator: std.mem.Allocator,
    app: *gtk.Application,
    presentation: *appearance_mod.Appearance,
    display: *gdk.Display,
    outputs: []geometry.Output,
    bounds: geometry.Rect,
    selection: geometry.Rect,
    active: usize = 0,
    overlays: []Overlay,
    overlay_count: usize = 0,
    keep_hdr: bool,
    include_cursor: bool,
    remember: bool,
    on_captured: OnCaptured,
    on_cancelled: OnCancelled,
    on_error: ?OnError,
    context: *anyopaque,
    drag_mode: DragMode = .none,
    drag_handle: Handle = .move,
    drag_origin: geometry.Rect = .{ .x = 0, .y = 0, .width = 0, .height = 0 },
    drag_start: geometry.Point = .{ .x = 0, .y = 0 },
    drag_overlay: usize = 0,
    pointer_global: ?geometry.Point = null,
    announce_pending: c_uint = 0,
    finished: bool = false,
    closed: bool = false,
};

const DragMode = enum { none, new, move, resize };
const Handle = enum { nw, n, ne, e, se, s, sw, w, move };

const Overlay = struct {
    session: *Session,
    output_index: usize,
    window: *gtk.Window,
    canvas: *gtk.DrawingArea,
    readout_box: *gtk.Box,
    readout: *gtk.Label,
    monitor: ?*gdk.Monitor = null,
    frozen: shot_mod.Shot,
    buf: []u8,
    surface: *cairo.Surface,
    last_readout: ?[]u8 = null,
};

pub fn open(options: Options) !*Session {
    const allocator = options.allocator;
    const display = options.presentation.display;
    const outputs = try outputs_mod.query(allocator, display);
    errdefer outputs_mod.freeOutputs(allocator, outputs);
    const bounds = geometry.layoutBounds(outputs) orelse return error.NoOutputs;

    const self = try allocator.create(Session);
    errdefer allocator.destroy(self);
    const overlays = try allocator.alloc(Overlay, outputs.len);
    errdefer allocator.free(overlays);

    var selection: geometry.Rect = undefined;
    if (options.remembered) |remembered| {
        selection = geometry.clampRect(remembered, bounds);
    } else {
        // Default to a centred half-size rectangle on the first output.
        selection = geometry.defaultSelection(outputs[0]);
    }

    self.* = .{
        .allocator = allocator,
        .app = options.app,
        .presentation = options.presentation,
        .display = display,
        .outputs = outputs,
        .bounds = bounds,
        .selection = selection,
        .overlays = overlays,
        .keep_hdr = options.keep_hdr,
        .include_cursor = options.include_cursor,
        .remember = options.remember,
        .on_captured = options.on_captured,
        .on_cancelled = options.on_cancelled,
        .on_error = options.on_error,
        .context = options.context,
    };

    // Freeze each output with one SDR capture (no pointer). Failures skip the
    // output instead of aborting the whole selector.
    for (outputs, 0..) |out, i| {
        const frozen = freezeOutput(allocator, out) catch |err| {
            log.warn("freeze failed for {s}: {s}", .{ out.name, @errorName(err) });
            continue;
        };
        const stride = @as(usize, frozen.sdr.width) * 4;
        const buf = allocator.alloc(u8, stride * frozen.sdr.height) catch {
            var owned = frozen;
            owned.deinit();
            continue;
        };
        fillArgb(buf, &frozen.sdr);
        const surface = cairo.Surface.imageCreateForData(buf.ptr, .argb32, @intCast(frozen.sdr.width), @intCast(frozen.sdr.height), @intCast(stride));
        _ = createOverlay(self, i, frozen, buf, surface) catch |err| {
            log.warn("overlay failed for {s}: {s}", .{ out.name, @errorName(err) });
            surface.destroy();
            allocator.free(buf);
            var owned = frozen;
            owned.deinit();
            continue;
        };
        self.overlay_count += 1;
    }
    if (self.overlay_count == 0) return error.NoOutputs;

    // Choose the output containing the selection centre as active.
    const centre = selection.x + @divTrunc(selection.width, 2);
    const centre_y = selection.y + @divTrunc(selection.height, 2);
    for (self.overlays[0..self.overlay_count]) |ov| {
        const b = self.outputs[ov.output_index].bounds();
        if (b.contains(centre, centre_y)) {
            self.active = ov.output_index;
            break;
        }
    }
    setActive(self, self.active);
    refresh(self);
    return self;
}

fn freezeOutput(allocator: std.mem.Allocator, out: geometry.Output) !shot_mod.Shot {
    var cap = try capture.capture(allocator, .{ .output_name = out.name, .paint_cursors = false, .prefer_hdr = false });
    return shot_mod.fromCapture(allocator, &cap, false, out.name);
}

fn fillArgb(buf: []u8, rgb: *const image.Rgb) void {
    const count = @as(usize, rgb.width) * rgb.height;
    for (0..count) |i| {
        const s = i * 3;
        const d = i * 4;
        buf[d] = rgb.pixels[s + 2];
        buf[d + 1] = rgb.pixels[s + 1];
        buf[d + 2] = rgb.pixels[s];
        buf[d + 3] = 255;
    }
}

fn findMonitor(display: *gdk.Display, out: geometry.Output) ?*gdk.Monitor {
    const model = display.getMonitors();
    const count: usize = @intCast(model.getNItems());
    var candidate: ?*gdk.Monitor = null;
    var i: usize = 0;
    while (i < count) : (i += 1) {
        const item = model.getItem(@intCast(i)) orelse continue;
        const monitor: *gdk.Monitor = @ptrCast(@alignCast(item));
        if (monitor.getConnector()) |conn| {
            if (std.mem.eql(u8, std.mem.span(conn), out.name)) {
                if (candidate) |old| old.unref();
                return monitor;
            }
        }
        var rect: gdk.Rectangle = undefined;
        monitor.getGeometry(&rect);
        if (candidate == null and rect.f_x == out.x and rect.f_y == out.y) {
            candidate = monitor;
        } else {
            monitor.unref();
        }
    }
    return candidate;
}

fn createOverlay(self: *Session, index: usize, frozen: shot_mod.Shot, buf: []u8, surface: *cairo.Surface) !*Overlay {
    const out = self.outputs[index];
    const window = gtk.Window.new();
    _ = window.as(gobject.Object).refSink();
    errdefer {
        window.destroy();
        window.unref();
    }
    window.setApplication(self.app);
    window.setDecorated(0);
    window.setTitle("Snapper region selector");
    self.presentation.applyWindow(window.as(gtk.Widget));
    layer.initForWindow(window);
    layer.setNamespace(window, "snapper");
    layer.setLayer(window, .overlay);
    layer.setExclusiveZone(window, 0);
    layer.setKeyboardMode(window, .none);
    layer.setRespectClose(window, 0);
    layer.setAnchor(window, .left, 1);
    layer.setAnchor(window, .right, 1);
    layer.setAnchor(window, .top, 1);
    layer.setAnchor(window, .bottom, 1);
    const monitor = findMonitor(self.display, out);
    errdefer if (monitor) |m| m.unref();
    if (monitor) |m| layer.setMonitor(window, m);

    const overlay_widget = gtk.Overlay.new();
    overlay_widget.as(gtk.Widget).setHexpand(1);
    overlay_widget.as(gtk.Widget).setVexpand(1);
    const canvas = gtk.DrawingArea.new();
    // The default generic role is hidden from AT-SPI, so expose the selection
    // surface as a named image for assistive technology.
    canvas.as(gobject.Object).set("accessible-role", @as(c_int, @backingInt(gtk.AccessibleRole.img)), @as(?[*:0]const u8, null));
    canvas.as(gtk.Widget).setHexpand(1);
    canvas.as(gtk.Widget).setVexpand(1);
    canvas.as(gtk.Widget).setFocusable(1);
    canvas.as(gtk.Widget).setFocusOnClick(1);
    canvas.as(gtk.Widget).setCursorFromName("crosshair");
    w.name(canvas.as(gtk.Widget), "Region selection area");
    overlay_widget.setChild(canvas.as(gtk.Widget));

    const readout_box = gtk.Box.new(.horizontal, 0);
    readout_box.as(gtk.Widget).addCssClass("pearl-card");
    readout_box.as(gtk.Widget).setHalign(.center);
    readout_box.as(gtk.Widget).setValign(.start);
    readout_box.as(gtk.Widget).setMarginTop(18);
    readout_box.as(gtk.Widget).setCanTarget(0);
    // A GtkLabel exposes its text as its accessible name, which keeps the live
    // readout updates audible; group and name the container to identify it.
    readout_box.as(gobject.Object).set("accessible-role", @as(c_int, @backingInt(gtk.AccessibleRole.group)), @as(?[*:0]const u8, null));
    w.name(readout_box.as(gtk.Widget), "Selection size and position");
    const readout = w.label("", "settings-row-title");
    readout_box.append(readout.as(gtk.Widget));
    overlay_widget.addOverlay(readout_box.as(gtk.Widget));
    window.setChild(overlay_widget.as(gtk.Widget));

    // Callbacks use the overlay slot address; it is stable because the slice
    // was allocated up front.
    const slot = &self.overlays[self.overlay_count];
    slot.* = .{
        .session = self,
        .output_index = index,
        .window = window,
        .canvas = canvas,
        .readout_box = readout_box,
        .readout = readout,
        .monitor = monitor,
        .frozen = frozen,
        .buf = buf,
        .surface = surface,
    };

    canvas.setDrawFunc(overlayDraw, slot, null);

    const keys = gtk.EventControllerKey.new();
    _ = gtk.EventControllerKey.signals.key_pressed.connect(keys, *Overlay, onKeyPressed, slot, .{});
    window.as(gtk.Widget).addController(keys.as(gtk.EventController));

    const drag = gtk.GestureDrag.new();
    _ = gtk.GestureDrag.signals.drag_begin.connect(drag, *Overlay, onDragBegin, slot, .{});
    _ = gtk.GestureDrag.signals.drag_update.connect(drag, *Overlay, onDragUpdate, slot, .{});
    _ = gtk.GestureDrag.signals.drag_end.connect(drag, *Overlay, onDragEnd, slot, .{});
    canvas.as(gtk.Widget).addController(drag.as(gtk.EventController));

    const click = gtk.GestureClick.new();
    _ = gtk.GestureClick.signals.pressed.connect(click, *Overlay, onPointerPressed, slot, .{});
    canvas.as(gtk.Widget).addController(click.as(gtk.EventController));
    window.present();
    return slot;
}

fn overlayFor(session: *Session, output_index: usize) ?*Overlay {
    for (session.overlays[0..session.overlay_count]) |*ov| {
        if (ov.output_index == output_index) return ov;
    }
    return null;
}

fn activeOverlay(session: *Session) ?*Overlay {
    return overlayFor(session, session.active) orelse if (session.overlay_count > 0) &session.overlays[0] else null;
}

fn setActive(self: *Session, output_index: usize) void {
    const ov = overlayFor(self, output_index) orelse return;
    self.active = output_index;
    for (self.overlays[0..self.overlay_count]) |*other| {
        layer.setKeyboardMode(other.window, if (other == ov) .exclusive else .none);
    }
    _ = ov.canvas.as(gtk.Widget).grabFocus();
    const msg = std.fmt.allocPrint(self.allocator, "Active output {s}", .{self.outputs[output_index].name}) catch null;
    if (msg) |m| {
        defer self.allocator.free(m);
        const z = self.allocator.dupeSentinel(u8, m, 0) catch return;
        defer self.allocator.free(z);
        a11y.announce(ov.window.as(gtk.Accessible), z, .medium);
    }
}

fn refresh(self: *Session) void {
    const sel = self.selection;
    const msg = std.fmt.allocPrint(self.allocator, "{d} × {d}  at {d}, {d}", .{ sel.width, sel.height, sel.x, sel.y }) catch return;
    defer self.allocator.free(msg);
    for (self.overlays[0..self.overlay_count]) |*ov| {
        const out = self.outputs[ov.output_index];
        const text = std.fmt.allocPrint(self.allocator, "{s} · {s}", .{ msg, out.name }) catch continue;
        const z = self.allocator.dupeSentinel(u8, text, 0) catch {
            self.allocator.free(text);
            continue;
        };
        if (ov.last_readout) |old| {
            if (std.mem.eql(u8, old, z)) {
                self.allocator.free(z);
                self.allocator.free(text);
                ov.canvas.as(gtk.Widget).queueDraw();
                continue;
            }
            self.allocator.free(old);
            ov.last_readout = null;
        }
        ov.last_readout = self.allocator.dupe(u8, z) catch null;
        ov.readout.setText(z.ptr);
        self.allocator.free(text);
        self.allocator.free(z);
        ov.canvas.as(gtk.Widget).queueDraw();
    }
}

fn announceSelection(self: *Session) void {
    const ov = activeOverlay(self) orelse return;
    const sel = self.selection;
    const out = self.outputs[self.active];
    const msg = std.fmt.allocPrint(self.allocator, "{d} by {d} at {d}, {d} on {s}", .{ sel.width, sel.height, sel.x, sel.y, out.name }) catch return;
    defer self.allocator.free(msg);
    const z = self.allocator.dupeSentinel(u8, msg, 0) catch return;
    defer self.allocator.free(z);
    a11y.announce(ov.window.as(gtk.Accessible), z, .high);
}

// ---- pointer mapping helpers ----

fn widgetToGlobal(ov: *Overlay, x: f64, y: f64) geometry.Point {
    const out = ov.session.outputs[ov.output_index];
    const widget = ov.canvas.as(gtk.Widget);
    const ww = @max(1, widget.getWidth());
    const wh = @max(1, widget.getHeight());
    const gx = @as(f64, @floatFromInt(out.x)) + x * @as(f64, @floatFromInt(out.width)) / @as(f64, @floatFromInt(ww));
    const gy = @as(f64, @floatFromInt(out.y)) + y * @as(f64, @floatFromInt(out.height)) / @as(f64, @floatFromInt(wh));
    return .{ .x = @intFromFloat(@round(gx)), .y = @intFromFloat(@round(gy)) };
}

fn hitHandle(sel_in: geometry.Rect, p: geometry.Point, radius: f64) ?Handle {
    const sel = sel_in;
    const x0: f64 = @floatFromInt(sel.x);
    const y0: f64 = @floatFromInt(sel.y);
    const x1: f64 = @floatFromInt(sel.right());
    const y1: f64 = @floatFromInt(sel.bottom());
    const xm = (x0 + x1) / 2;
    const ym = (y0 + y1) / 2;
    const items = [_]struct { h: Handle, x: f64, y: f64 }{
        .{ .h = .nw, .x = x0, .y = y0 },
        .{ .h = .n, .x = xm, .y = y0 },
        .{ .h = .ne, .x = x1, .y = y0 },
        .{ .h = .e, .x = x1, .y = ym },
        .{ .h = .se, .x = x1, .y = y1 },
        .{ .h = .s, .x = xm, .y = y1 },
        .{ .h = .sw, .x = x0, .y = y1 },
        .{ .h = .w, .x = x0, .y = ym },
    };
    const px: f64 = @floatFromInt(p.x);
    const py: f64 = @floatFromInt(p.y);
    for (items) |item| {
        const dx = px - item.x;
        const dy = py - item.y;
        if (dx * dx + dy * dy <= radius * radius) return item.h;
    }
    if (sel.contains(p.x, p.y)) return .move;
    return null;
}

fn rectFromPoints(a: geometry.Point, b: geometry.Point, bounds: geometry.Rect) geometry.Rect {
    var x0 = @min(a.x, b.x);
    var x1 = @max(a.x, b.x);
    var y0 = @min(a.y, b.y);
    var y1 = @max(a.y, b.y);
    x0 = std.math.clamp(x0, bounds.x, bounds.right());
    x1 = std.math.clamp(x1, bounds.x, bounds.right());
    y0 = std.math.clamp(y0, bounds.y, bounds.bottom());
    y1 = std.math.clamp(y1, bounds.y, bounds.bottom());
    if (x1 <= x0) {
        if (x0 < bounds.right()) x1 = x0 + 1 else {
            x0 = bounds.right() - 1;
            x1 = bounds.right();
        }
    }
    if (y1 <= y0) {
        if (y0 < bounds.bottom()) y1 = y0 + 1 else {
            y0 = bounds.bottom() - 1;
            y1 = bounds.bottom();
        }
    }
    return .{ .x = x0, .y = y0, .width = x1 - x0, .height = y1 - y0 };
}

fn applyResize(origin: geometry.Rect, handle: Handle, p: geometry.Point, bounds: geometry.Rect) geometry.Rect {
    var x0: i32 = origin.x;
    var y0: i32 = origin.y;
    var x1: i32 = origin.right();
    var y1: i32 = origin.bottom();
    switch (handle) {
        .nw => {
            x0 = p.x;
            y0 = p.y;
        },
        .n => y0 = p.y,
        .ne => {
            x1 = p.x;
            y0 = p.y;
        },
        .e => x1 = p.x,
        .se => {
            x1 = p.x;
            y1 = p.y;
        },
        .s => y1 = p.y,
        .sw => {
            x0 = p.x;
            y1 = p.y;
        },
        .w => x0 = p.x,
        .move => {},
    }
    const min_x = std.math.clamp(@min(x0, x1), bounds.x, bounds.right() - 1);
    const max_x = std.math.clamp(@max(x0, x1), min_x + 1, bounds.right());
    const min_y = std.math.clamp(@min(y0, y1), bounds.y, bounds.bottom() - 1);
    const max_y = std.math.clamp(@max(y0, y1), min_y + 1, bounds.bottom());
    return .{ .x = min_x, .y = min_y, .width = max_x - min_x, .height = max_y - min_y };
}

// ---- drawing ----

fn overlayDraw(_: *gtk.DrawingArea, cr: *cairo.Context, width: c_int, height: c_int, data: ?*anyopaque) callconv(.c) void {
    const ov: *Overlay = @ptrCast(@alignCast(data.?));
    const self = ov.session;
    const out = self.outputs[ov.output_index];
    const ww: f64 = @floatFromInt(width);
    const wh: f64 = @floatFromInt(height);
    // Frozen frame stretched to the logical output rectangle.
    const fw: f64 = @floatFromInt(ov.frozen.sdr.width);
    const fh: f64 = @floatFromInt(ov.frozen.sdr.height);
    cr.save();
    cr.scale(ww / @max(1, fw), wh / @max(1, fh));
    cr.setSourceSurface(ov.surface, 0, 0);
    cr.paint();
    cr.restore();

    const sx = ww / @as(f64, @floatFromInt(@max(1, out.width)));
    const sy = wh / @as(f64, @floatFromInt(@max(1, out.height)));
    const toLocal = struct {
        fn x(global: i32, origin: i32, scale: f64) f64 {
            return @as(f64, @floatFromInt(global - origin)) * scale;
        }
    };

    const sel = self.selection;
    const inter = sel.intersect(out.bounds());
    cr.setSourceRgba(0, 0, 0, 0.5);
    if (inter) |in| {
        const lx0 = @max(0.0, toLocal.x(in.x, out.x, sx));
        const ly0 = @max(0.0, toLocal.x(in.y, out.y, sy));
        const lx1 = @min(ww, toLocal.x(in.right(), out.x, sx));
        const ly1 = @min(wh, toLocal.x(in.bottom(), out.y, sy));
        cr.rectangle(0, 0, ww, ly0);
        cr.rectangle(0, ly1, ww, wh - ly1);
        cr.rectangle(0, ly0, lx0, ly1 - ly0);
        cr.rectangle(lx1, ly0, ww - lx1, ly1 - ly0);
        cr.fill();
    } else {
        cr.rectangle(0, 0, ww, wh);
        cr.fill();
    }

    // Selection border and handles in local coordinates.
    const rx = toLocal.x(sel.x, out.x, sx);
    const ry = toLocal.x(sel.y, out.y, sy);
    const rw = @as(f64, @floatFromInt(sel.width)) * sx;
    const rh = @as(f64, @floatFromInt(sel.height)) * sy;
    cr.setLineWidth(4);
    cr.setSourceRgba(0, 0, 0, 0.6);
    cr.rectangle(rx, ry, rw, rh);
    cr.stroke();
    cr.setLineWidth(2);
    cr.setSourceRgba(1, 1, 1, 0.95);
    cr.rectangle(rx, ry, rw, rh);
    cr.stroke();
    const hs: f64 = 8;
    const pts = [_][2]f64{
        .{ rx, ry },
        .{ rx + rw / 2, ry },
        .{ rx + rw, ry },
        .{ rx + rw, ry + rh / 2 },
        .{ rx + rw, ry + rh },
        .{ rx + rw / 2, ry + rh },
        .{ rx, ry + rh },
        .{ rx, ry + rh / 2 },
    };
    for (pts) |p| {
        cr.setSourceRgba(0.08, 0.08, 0.08, 0.9);
        cr.rectangle(p[0] - hs / 2 - 1, p[1] - hs / 2 - 1, hs + 2, hs + 2);
        cr.fill();
        cr.setSourceRgba(1, 1, 1, 0.98);
        cr.rectangle(p[0] - hs / 2, p[1] - hs / 2, hs, hs);
        cr.fill();
    }

    // Loupe: enlarge frozen pixels around the pointer (or the selection centre
    // in keyboard mode).
    const sample = self.pointer_global orelse geometry.Point{
        .x = sel.x + @divTrunc(sel.width, 2),
        .y = sel.y + @divTrunc(sel.height, 2),
    };
    const sample_x = std.math.clamp(sample.x, out.x, out.x + out.width - 1);
    const sample_y = std.math.clamp(sample.y, out.y, out.y + out.height - 1);
    const buf_x: i64 = @intFromFloat(@floor(@as(f64, @floatFromInt(sample_x - out.x)) * @as(f64, @floatFromInt(ov.frozen.sdr.width)) / @as(f64, @floatFromInt(@max(1, out.width)))));
    const buf_y: i64 = @intFromFloat(@floor(@as(f64, @floatFromInt(sample_y - out.y)) * @as(f64, @floatFromInt(ov.frozen.sdr.height)) / @as(f64, @floatFromInt(@max(1, out.height)))));
    drawLoupe(cr, ov, ww, wh, buf_x, buf_y);
}

fn drawLoupe(cr: *cairo.Context, ov: *Overlay, ww: f64, wh: f64, buf_x: i64, buf_y: i64) void {
    const zoom_px: f64 = 126;
    const cells: i64 = 15;
    const cell: f64 = zoom_px / @as(f64, @floatFromInt(cells));
    const src_w: i64 = @intCast(ov.frozen.sdr.width);
    const src_h: i64 = @intCast(ov.frozen.sdr.height);

    // Place the loupe near the pointer/selection centre, clamped to the output.
    const sample_local_x = (@as(f64, @floatFromInt(buf_x)) + 0.5) / @as(f64, @floatFromInt(@max(1, ov.frozen.sdr.width))) * ww;
    const sample_local_y = (@as(f64, @floatFromInt(buf_y)) + 0.5) / @as(f64, @floatFromInt(@max(1, ov.frozen.sdr.height))) * wh;
    var ox = sample_local_x + 24;
    var oy = sample_local_y - zoom_px - 24;
    if (ox + zoom_px > ww - 8) ox = sample_local_x - zoom_px - 24;
    if (oy < 8) oy = sample_local_y + 24;
    ox = std.math.clamp(ox, 8, @max(8, ww - zoom_px - 8));
    oy = std.math.clamp(oy, 8, @max(8, wh - zoom_px - 8));

    cr.save();
    cr.rectangle(ox, oy, zoom_px, zoom_px);
    cr.clip();
    cr.setSourceRgb(0, 0, 0);
    cr.paint();
    var cy: i64 = 0;
    while (cy < cells) : (cy += 1) {
        const sy = std.math.clamp(buf_y - cells / 2 + cy, 0, src_h - 1);
        var cx: i64 = 0;
        while (cx < cells) : (cx += 1) {
            const sx = std.math.clamp(buf_x - cells / 2 + cx, 0, src_w - 1);
            const off = (@as(usize, @intCast(sy)) * @as(usize, @intCast(src_w)) + @as(usize, @intCast(sx))) * 3;
            cr.setSourceRgb(
                @as(f64, @floatFromInt(ov.frozen.sdr.pixels[off])) / 255.0,
                @as(f64, @floatFromInt(ov.frozen.sdr.pixels[off + 1])) / 255.0,
                @as(f64, @floatFromInt(ov.frozen.sdr.pixels[off + 2])) / 255.0,
            );
            cr.rectangle(ox + @as(f64, @floatFromInt(cx)) * cell, oy + @as(f64, @floatFromInt(cy)) * cell, cell + 0.5, cell + 0.5);
            cr.fill();
        }
    }
    // Pixel grid.
    cr.setLineWidth(1);
    cr.setSourceRgba(1, 1, 1, 0.18);
    var g: i64 = 1;
    while (g < cells) : (g += 1) {
        const gx = ox + @as(f64, @floatFromInt(g)) * cell;
        const gy = oy + @as(f64, @floatFromInt(g)) * cell;
        cr.moveTo(gx, oy);
        cr.lineTo(gx, oy + zoom_px);
        cr.moveTo(ox, gy);
        cr.lineTo(ox + zoom_px, gy);
    }
    cr.stroke();
    cr.restore();
    cr.setLineWidth(2);
    cr.setSourceRgba(1, 1, 1, 0.9);
    cr.rectangle(ox, oy, zoom_px, zoom_px);
    cr.stroke();
    cr.setSourceRgba(0, 0, 0, 0.7);
    cr.setLineWidth(1);
    cr.rectangle(ox + zoom_px / 2 - cell / 2, oy + zoom_px / 2 - cell / 2, cell, cell);
    cr.stroke();
}

// ---- pointer events ----

fn onPointerPressed(_: *gtk.GestureClick, _: c_int, x: f64, y: f64, ov: *Overlay) callconv(.c) void {
    const self = ov.session;
    if (self.finished) return;
    setActive(self, ov.output_index);
    const p = widgetToGlobal(ov, x, y);
    self.pointer_global = p;
    refresh(self);
}

fn onDragBegin(_: *gtk.GestureDrag, start_x: f64, start_y: f64, ov: *Overlay) callconv(.c) void {
    const self = ov.session;
    if (self.finished) return;
    setActive(self, ov.output_index);
    const p = widgetToGlobal(ov, start_x, start_y);
    self.pointer_global = p;
    self.drag_overlay = ov.output_index;
    self.drag_origin = self.selection;
    self.drag_start = p;
    self.drag_mode = .none;
    if (hitHandle(self.selection, p, 12)) |handle| {
        if (handle == .move) {
            self.drag_mode = .move;
        } else {
            self.drag_mode = .resize;
            self.drag_handle = handle;
        }
    } else {
        self.drag_mode = .new;
        self.selection = rectFromPoints(p, p, self.bounds);
    }
    refresh(self);
}

fn onDragUpdate(_: *gtk.GestureDrag, offset_x: f64, offset_y: f64, ov: *Overlay) callconv(.c) void {
    const self = ov.session;
    if (self.finished or self.drag_mode == .none) return;
    const out = self.outputs[self.drag_overlay];
    const widget = ov.canvas.as(gtk.Widget);
    const ww = @max(1, widget.getWidth());
    const wh = @max(1, widget.getHeight());
    const dx = offset_x * @as(f64, @floatFromInt(out.width)) / @as(f64, @floatFromInt(ww));
    const dy = offset_y * @as(f64, @floatFromInt(out.height)) / @as(f64, @floatFromInt(wh));
    const p = geometry.Point{
        .x = @intFromFloat(@round(@as(f64, @floatFromInt(self.drag_start.x)) + dx)),
        .y = @intFromFloat(@round(@as(f64, @floatFromInt(self.drag_start.y)) + dy)),
    };
    self.pointer_global = p;
    switch (self.drag_mode) {
        .new => self.selection = rectFromPoints(self.drag_start, p, self.bounds),
        .move => self.selection = geometry.moveRect(self.drag_origin, p.x - self.drag_start.x, p.y - self.drag_start.y, self.bounds),
        .resize => self.selection = applyResize(self.drag_origin, self.drag_handle, p, self.bounds),
        .none => {},
    }
    refresh(self);
}

fn onDragEnd(_: *gtk.GestureDrag, _: f64, _: f64, ov: *Overlay) callconv(.c) void {
    const self = ov.session;
    if (self.finished) return;
    if (self.drag_mode != .none) {
        if (self.drag_mode == .new and self.selection.width <= 2 and self.selection.height <= 2) {
            self.selection = self.drag_origin;
            refresh(self);
        }
        self.drag_mode = .none;
        announceSelection(self);
    }
}

// ---- keyboard events ----

fn onKeyPressed(_: *gtk.EventControllerKey, keyval: c_uint, _: c_uint, state: gdk.ModifierType, ov: *Overlay) callconv(.c) c_int {
    const self = ov.session;
    if (self.finished) return 0;
    const shift = state.shift_mask;
    const alt = state.alt_mask;
    if (keyval == 0xff1b) { // Esc
        cancelSession(self);
        return 1;
    }
    if (keyval == 0xff0d or keyval == 0xff8d) { // Enter / KP_Enter
        confirmSession(self);
        return 1;
    }
    if (keyval == 0xff09) { // Tab
        if (self.overlay_count == 0) return 1;
        var next = self.active;
        var attempts: usize = 0;
        while (attempts < self.outputs.len) : (attempts += 1) {
            next = (next + 1) % self.outputs.len;
            if (overlayFor(self, next) != null) break;
        }
        setActive(self, next);
        // Keep the selection on the newly active output if it does not touch it.
        const out = self.outputs[next];
        if (self.selection.intersect(out.bounds()) == null) {
            self.selection = geometry.defaultSelection(out);
            refresh(self);
        }
        announceSelection(self);
        return 1;
    }
    const arrow = arrowVector(keyval) orelse return 0;
    const step: i32 = if (alt) 1 else 10;
    if (shift) {
        self.selection = growSelection(self.selection, arrow, step, self.bounds);
    } else {
        self.selection = geometry.moveRect(self.selection, arrow.x * step, arrow.y * step, self.bounds);
    }
    refresh(self);
    announceSelection(self);
    return 1;
}

fn arrowVector(keyval: c_uint) ?geometry.Point {
    return switch (keyval) {
        0xff51 => .{ .x = -1, .y = 0 },
        0xff53 => .{ .x = 1, .y = 0 },
        0xff52 => .{ .x = 0, .y = -1 },
        0xff54 => .{ .x = 0, .y = 1 },
        else => null,
    };
}

fn growSelection(sel: geometry.Rect, dir: geometry.Point, step: i32, bounds: geometry.Rect) geometry.Rect {
    var r = sel;
    if (dir.x < 0) {
        const new_x = std.math.clamp(r.x - step, bounds.x, r.right() - 1);
        r.width = r.right() - new_x;
        r.x = new_x;
    } else if (dir.x > 0) {
        const new_right = std.math.clamp(r.right() + step, r.x + 1, bounds.right());
        r.width = new_right - r.x;
    } else if (dir.y < 0) {
        const new_y = std.math.clamp(r.y - step, bounds.y, r.bottom() - 1);
        r.height = r.bottom() - new_y;
        r.y = new_y;
    } else if (dir.y > 0) {
        const new_bottom = std.math.clamp(r.bottom() + step, r.y + 1, bounds.bottom());
        r.height = new_bottom - r.y;
    }
    return r;
}

// ---- session lifecycle ----

pub fn confirmSession(self: *Session) void {
    if (self.finished) return;
    self.finished = true;
    const selection = self.selection;
    if (self.remember) rememberRegion(self.allocator, selection);
    destroyOverlays(self);
    // Let the compositor unmap the overlays before capturing the real screen.
    gdk.Display.sync(self.display);
    glib.usleep(150_000);
    const result = captureSelection(self, selection);
    if (result) |shot| {
        self.on_captured(self.context, shot, selection);
    } else |err| {
        log.warn("region capture failed: {s}", .{@errorName(err)});
        if (self.on_error) |cb| cb(self.context, err) else self.on_cancelled(self.context);
    }
    freeSession(self);
}

pub fn cancelSession(self: *Session) void {
    if (self.finished) return;
    self.finished = true;
    destroyOverlays(self);
    self.on_cancelled(self.context);
    freeSession(self);
}

fn rememberRegion(allocator: std.mem.Allocator, selection: geometry.Rect) void {
    var cfg = settings.load(allocator, null) catch blk: {
        break :blk settings.Config.init(allocator) catch return;
    };
    defer cfg.deinit(allocator);
    if (!cfg.remember_region) return;
    cfg.remembered_region = .{ .x = selection.x, .y = selection.y, .width = selection.width, .height = selection.height };
    settings.save(allocator, &cfg, null) catch |err| log.warn("could not save remembered region: {s}", .{@errorName(err)});
}

fn destroyOverlays(self: *Session) void {
    for (self.overlays[0..self.overlay_count]) |*ov| {
        ov.window.destroy();
        ov.window.unref();
        if (ov.monitor) |m| m.unref();
        ov.surface.destroy();
        self.allocator.free(ov.buf);
        ov.frozen.deinit();
        if (ov.last_readout) |old| self.allocator.free(old);
        ov.last_readout = null;
    }
    self.overlay_count = 0;
}

fn freeSession(self: *Session) void {
    if (self.closed) return;
    self.closed = true;
    if (self.overlay_count > 0) destroyOverlays(self);
    outputs_mod.freeOutputs(self.allocator, self.outputs);
    self.allocator.free(self.overlays);
    self.allocator.destroy(self);
}

fn sameEncoding(a: image.Encoding, b: image.Encoding) bool {
    return switch (a) {
        .unavailable => b == .unavailable,
        .described => |da| switch (b) {
            .unavailable => false,
            .described => |db| da.primaries == db.primaries and da.transfer == db.transfer and da.sdr_white == db.sdr_white,
        },
    };
}

fn captureSelection(self: *Session, selection: geometry.Rect) !shot_mod.Shot {
    const allocator = self.allocator;
    var plan = try geometry.planStitch(allocator, self.outputs, selection);
    defer plan.deinit();

    const captures = try allocator.alloc(?shot_mod.Shot, self.outputs.len);
    @memset(captures, null);
    defer {
        for (captures) |*slot| if (slot.*) |*s| {
            var owned = s.*;
            owned.deinit();
            slot.* = null;
        };
        allocator.free(captures);
    }

    for (plan.pieces) |piece| {
        if (captures[piece.output_index] != null) continue;
        const out = self.outputs[piece.output_index];
        var cap = try capture.capture(allocator, .{
            .output_name = out.name,
            .paint_cursors = self.include_cursor,
            .prefer_hdr = self.keep_hdr,
        });
        captures[piece.output_index] = try shot_mod.fromCapture(allocator, &cap, self.keep_hdr, out.name);
    }

    // HDR is only produced when every intersecting output yielded 10-bit
    // BT.2020/PQ; mixed-encoding regions fall back to a stitched SDR image.
    var all_hdr = self.keep_hdr;
    var hdr_fallback = false;
    for (plan.pieces) |piece| {
        const s = &captures[piece.output_index].?;
        if (self.keep_hdr) {
            if (!s.isHdr()) {
                all_hdr = false;
                hdr_fallback = true;
            }
            if (s.hdr_fallback) hdr_fallback = true;
        }
    }

    const canvas_pixels = try allocator.alloc(u8, @as(usize, plan.width) * plan.height * 3);
    errdefer allocator.free(canvas_pixels);
    @memset(canvas_pixels, 0);
    for (plan.pieces) |piece| {
        const s = &captures[piece.output_index].?;
        geometry.blitRgb(s.sdr.pixels, s.sdr.width, piece.crop, canvas_pixels, plan.width, piece.canvas_x, piece.canvas_y, piece.canvas_w, piece.canvas_h);
    }

    var hdr: ?image.Rgb16 = null;
    errdefer if (hdr) |*h| {
        var owned = h.*;
        owned.deinit(allocator);
    };
    if (all_hdr) {
        const pixels = try allocator.alloc(u16, @as(usize, plan.width) * plan.height * 3);
        @memset(pixels, 0);
        for (plan.pieces) |piece| {
            const s = &captures[piece.output_index].?;
            if (s.hdr) |*h| {
                geometry.blitRgb16(h.pixels, h.width, piece.crop, pixels, plan.width, piece.canvas_x, piece.canvas_y, piece.canvas_w, piece.canvas_h);
            }
        }
        hdr = .{ .width = plan.width, .height = plan.height, .pixels = pixels };
    }

    // Encoding from the first piece, unless outputs disagree on SDR metadata.
    var encoding = captures[plan.pieces[0].output_index].?.encoding;
    if (!all_hdr) {
        for (plan.pieces[1..]) |piece| {
            const s = &captures[piece.output_index].?;
            if (!sameEncoding(encoding, s.encoding)) {
                encoding = .unavailable;
                break;
            }
        }
    }

    const label: []u8 = if (plan.pieces.len == 1 and selectionCoversOutput(selection, self.outputs[plan.pieces[0].output_index]))
        try std.fmt.allocPrint(allocator, "{s}", .{self.outputs[plan.pieces[0].output_index].name})
    else
        try allocator.dupe(u8, "Region");
    errdefer allocator.free(label);

    return .{
        .allocator = allocator,
        .sdr = .{ .width = plan.width, .height = plan.height, .pixels = canvas_pixels },
        .hdr = hdr,
        .encoding = encoding,
        .hdr_requested = self.keep_hdr,
        .hdr_fallback = self.keep_hdr and (hdr == null or hdr_fallback),
        .label = label,
    };
}

fn selectionCoversOutput(selection: geometry.Rect, out: geometry.Output) bool {
    return selection.x <= out.x and selection.y <= out.y and
        selection.right() >= out.x + out.width and selection.bottom() >= out.y + out.height;
}

// ---- public helpers for main ----

/// Labels the current selection for status notifications.
pub fn selectionLabel(self: *const Session, selection: geometry.Rect) ?[]u8 {
    return std.fmt.allocPrint(self.allocator, "{d}×{d} at {d},{d}", .{ selection.width, selection.height, selection.x, selection.y }) catch null;
}

test "selector helpers clamp and grow selections" {
    const bounds: geometry.Rect = .{ .x = 0, .y = 0, .width = 3840, .height = 1080 };
    const sel: geometry.Rect = .{ .x = 100, .y = 100, .width = 200, .height = 100 };
    try std.testing.expectEqual(geometry.Rect{ .x = 100, .y = 100, .width = 300, .height = 100 }, growSelection(sel, .{ .x = 1, .y = 0 }, 100, bounds));
    try std.testing.expectEqual(geometry.Rect{ .x = 0, .y = 100, .width = 300, .height = 100 }, growSelection(sel, .{ .x = -1, .y = 0 }, 100, bounds));
    try std.testing.expectEqual(geometry.Rect{ .x = 100, .y = 0, .width = 200, .height = 200 }, growSelection(sel, .{ .x = 0, .y = -1 }, 100, bounds));
    const clamped = growSelection(.{ .x = 0, .y = 0, .width = 3840, .height = 1080 }, .{ .x = 1, .y = 0 }, 10, bounds);
    try std.testing.expectEqual(@as(i32, 3840), clamped.width);
    const hit = hitHandle(sel, .{ .x = 101, .y = 101 }, 12).?;
    try std.testing.expectEqual(Handle.nw, hit);
    try std.testing.expectEqual(Handle.move, hitHandle(sel, .{ .x = 150, .y = 150 }, 12).?);
    try std.testing.expect(hitHandle(sel, .{ .x = 50, .y = 50 }, 12) == null);
    const resized = applyResize(sel, .se, .{ .x = 400, .y = 300 }, bounds);
    try std.testing.expectEqual(geometry.Rect{ .x = 100, .y = 100, .width = 300, .height = 200 }, resized);
}

test "rectFromPoints normalizes and clamps to layout" {
    const bounds: geometry.Rect = .{ .x = -100, .y = 0, .width = 500, .height = 400 };
    const r = rectFromPoints(.{ .x = 300, .y = 300 }, .{ .x = 100, .y = 50 }, bounds);
    try std.testing.expectEqual(geometry.Rect{ .x = 100, .y = 50, .width = 200, .height = 250 }, r);
    const tiny = rectFromPoints(.{ .x = 10, .y = 10 }, .{ .x = 10, .y = 10 }, bounds);
    try std.testing.expectEqual(@as(i32, 1), tiny.width);
    try std.testing.expectEqual(@as(i32, 1), tiny.height);
}
