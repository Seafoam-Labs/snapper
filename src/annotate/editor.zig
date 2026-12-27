//! Annotation editor window: Cairo canvas over an 8-bit SDR image, libpearl
//! toolbar (tools, colours, width), undo/redo, keyboard drawing and pointer
//! handles. Apply flattens the document onto the SDR image and hands it back
//! to the preview window; HDR export is not offered for annotated output.
const std = @import("std");
const gtk = @import("gtk4");
const gdk = @import("gdk4");
const gobject = @import("gobject2");
const cairo = @import("cairo1");
const pearl = @import("libpearl");
const appearance_mod = @import("../appearance.zig");
const a11y = @import("../a11y.zig");
const image = @import("../engine/image.zig");
const model = @import("model.zig");
const raster = @import("raster.zig");

const w = pearl.widgets;
const log = std.log.scoped(.snapper_annotate);

pub const ApplyFn = *const fn (context: *anyopaque, rgb: image.Rgb) void;
pub const CancelFn = *const fn (context: *anyopaque) void;

pub const Options = struct {
    allocator: std.mem.Allocator,
    app: *gtk.Application,
    presentation: *appearance_mod.Appearance,
    /// Base SDR image in image-pixel coordinates; ownership transferred.
    image: image.Rgb,
    on_apply: ApplyFn,
    on_cancel: ?CancelFn = null,
    context: *anyopaque,
};

const Tool = enum {
    pen,
    line,
    arrow,
    rect,
    ellipse,
    highlighter,
    text,
    blur,
};

const tool_specs = [_]struct { tool: Tool, label: [:0]const u8, key: c_uint }{
    .{ .tool = .pen, .label = "Pen", .key = 'p' },
    .{ .tool = .line, .label = "Line", .key = 'l' },
    .{ .tool = .arrow, .label = "Arrow", .key = 'a' },
    .{ .tool = .rect, .label = "Rectangle", .key = 'r' },
    .{ .tool = .ellipse, .label = "Ellipse", .key = 'e' },
    .{ .tool = .highlighter, .label = "Highlighter", .key = 'h' },
    .{ .tool = .text, .label = "Text", .key = 't' },
    .{ .tool = .blur, .label = "Blur", .key = 'b' },
};

const color_names = [_][:0]const u8{ "Red", "Yellow", "Blue", "Green", "White", "Black" };

const KEY_ESCAPE: c_uint = 0xff1b;
const KEY_RETURN: c_uint = 0xff0d;
const KEY_KP_ENTER: c_uint = 0xff8d;
const KEY_SPACE: c_uint = 0x20;
const KEY_LEFT: c_uint = 0xff51;
const KEY_UP: c_uint = 0xff52;
const KEY_RIGHT: c_uint = 0xff53;
const KEY_DOWN: c_uint = 0xff54;
const KEY_DELETE: c_uint = 0xffff;
const KEY_BACKSPACE: c_uint = 0xff08;
const KEY_Z: c_uint = 'z';
const KEY_Y: c_uint = 'y';

const Layout = struct { scale: f64, ox: f64, oy: f64 };

const DragMode = enum { none, new_shape, move, resize };

const Window = struct {
    allocator: std.mem.Allocator,
    app: *gtk.Application,
    presentation: *appearance_mod.Appearance,
    window: *gtk.Window,
    canvas: *gtk.DrawingArea,
    status: *gtk.Label,
    entry: *gtk.Entry,
    width_scale: *gtk.Scale,
    tool_buttons: [tool_specs.len]*gtk.ToggleButton,
    color_buttons: [model.palette.len]*gtk.ToggleButton,
    base: image.Rgb,
    base_buf: []u8,
    base_surface: *cairo.Surface,
    doc: model.Document,
    active_shape: ?model.Shape = null,
    cursor: model.Point,
    drag_mode: DragMode = .none,
    drag_handle: model.Handle = .move,
    drag_start: model.Point,
    drag_last: model.Point,
    drag_origin_bounds: model.Rect = .{ .x = 0, .y = 0, .width = 0, .height = 0 },
    text_anchor: ?model.Point = null,
    on_apply: ApplyFn,
    on_cancel: ?CancelFn,
    context: *anyopaque,
    finished: bool = false,
    closed: bool = false,

    fn tool(self: *const Window) Tool {
        for (self.tool_buttons, 0..) |button, i| {
            if (button.getActive() != 0) return tool_specs[i].tool;
        }
        return .pen;
    }

    fn color(self: *const Window) model.Color {
        for (self.color_buttons, 0..) |button, i| {
            if (button.getActive() != 0) return model.palette[i];
        }
        return model.red;
    }

    fn style(self: *const Window) model.Style {
        const width = std.math.clamp(scaleValue(self.width_scale), 1, 24);
        return .{ .color = self.color(), .width = @floatCast(width) };
    }

    fn layout(self: *const Window, widget_w: f64, widget_h: f64) Layout {
        const margin: f64 = 18;
        const iw: f64 = @floatFromInt(self.base.width);
        const ih: f64 = @floatFromInt(self.base.height);
        const avail_w = @max(1, widget_w - margin * 2);
        const avail_h = @max(1, widget_h - margin * 2);
        const scale = @min(avail_w / @max(1, iw), avail_h / @max(1, ih));
        return .{
            .scale = scale,
            .ox = (widget_w - iw * scale) / 2,
            .oy = (widget_h - ih * scale) / 2,
        };
    }

    fn currentLayout(self: *const Window) Layout {
        const widget = self.canvas.as(gtk.Widget);
        return self.layout(@floatFromInt(widget.getWidth()), @floatFromInt(widget.getHeight()));
    }

    fn toImage(self: *const Window, x: f64, y: f64) model.Point {
        const l = self.currentLayout();
        const s = if (l.scale > 1e-6) l.scale else 1;
        const px = (x - l.ox) / s;
        const py = (y - l.oy) / s;
        return .{
            .x = @floatCast(std.math.clamp(px, 0, @as(f64, @floatFromInt(self.base.width)))),
            .y = @floatCast(std.math.clamp(py, 0, @as(f64, @floatFromInt(self.base.height)))),
        };
    }

    fn setStatus(self: *Window, text: []const u8) void {
        const z = self.allocator.dupeSentinel(u8, text, 0) catch return;
        defer self.allocator.free(z);
        self.status.setText(z.ptr);
        a11y.announce(self.window.as(gtk.Accessible), z, .low);
    }

    fn startActive(self: *Window, start: model.Point) void {
        if (self.active_shape) |*old| old.deinit(self.allocator);
        self.active_shape = null;
        const st = self.style();
        const t = self.tool();
        const shape: ?model.Shape = switch (t) {
            .pen => blk: {
                var s: model.Stroke = .{ .style = st };
                s.points.append(self.allocator, start) catch break :blk null;
                break :blk .{ .pen = s };
            },
            .highlighter => blk: {
                var s: model.Stroke = .{ .style = st };
                s.points.append(self.allocator, start) catch break :blk null;
                break :blk .{ .highlighter = s };
            },
            .line => .{ .line = .{ .a = start, .b = start, .style = st } },
            .arrow => .{ .arrow = .{ .a = start, .b = start, .style = st } },
            .rect => .{ .rect = .{ .rect = .{ .x = start.x, .y = start.y, .width = 0, .height = 0 }, .style = st } },
            .ellipse => .{ .ellipse = .{ .rect = .{ .x = start.x, .y = start.y, .width = 0, .height = 0 }, .style = st } },
            .blur => .{ .blur = .{ .rect = .{ .x = start.x, .y = start.y, .width = 0, .height = 0 }, .block = @intFromFloat(std.math.clamp(st.width * 4.0, 8.0, 48.0)) } },
            .text => null,
        };
        self.active_shape = shape;
    }

    fn extendActiveTo(self: *Window, p: model.Point) void {
        const active = &(self.active_shape orelse return);
        switch (active.*) {
            .pen, .highlighter => |*s| {
                if (s.points.items.len == 0) {
                    s.points.append(self.allocator, p) catch return;
                    return;
                }
                const last = s.points.items[s.points.items.len - 1];
                const d = @sqrt((p.x - last.x) * (p.x - last.x) + (p.y - last.y) * (p.y - last.y));
                if (d >= 1.5) s.points.append(self.allocator, p) catch {};
            },
            .line, .arrow => |*s| s.b = p,
            .rect, .ellipse => |*b| b.rect = model.Rect.fromPoints(self.drag_start, p),
            .blur => |*b| b.rect = model.Rect.fromPoints(self.drag_start, p),
            .text => {},
        }
    }

    fn validActive(self: *const Window) bool {
        const shape = self.active_shape orelse return false;
        return switch (shape) {
            .pen, .highlighter => |s| s.points.items.len >= 2,
            .line, .arrow => |s| {
                const dx = s.b.x - s.a.x;
                const dy = s.b.y - s.a.y;
                return dx * dx + dy * dy >= 4.0;
            },
            .rect, .ellipse => |b| b.rect.width >= 2 and b.rect.height >= 2,
            .blur => |b| b.rect.width >= 4 and b.rect.height >= 4,
            .text => false,
        };
    }

    fn commitActive(self: *Window) bool {
        const shape = self.active_shape orelse return false;
        var added = false;
        if (self.validActive()) {
            self.active_shape = null;
            self.doc.add(shape) catch |err| {
                var owned = shape;
                owned.deinit(self.allocator);
                self.setStatus(@errorName(err));
                self.queueDraw();
                return false;
            };
            added = true;
        } else {
            var old = shape;
            old.deinit(self.allocator);
            self.active_shape = null;
        }
        self.queueDraw();
        return added;
    }

    fn cancelActive(self: *Window) void {
        if (self.active_shape) |*old| old.deinit(self.allocator);
        self.active_shape = null;
        self.drag_mode = .none;
        self.queueDraw();
    }

    fn queueDraw(self: *Window) void {
        self.canvas.as(gtk.Widget).queueDraw();
    }

    fn commitText(self: *Window) void {
        const raw = self.entry.as(gtk.Editable).getText();
        const text = std.mem.span(raw);
        if (text.len == 0) return;
        const at = self.text_anchor orelse self.cursor;
        const owned = self.allocator.dupeSentinel(u8, text, 0) catch return;
        const width = std.math.clamp(scaleValue(self.width_scale), 1, 24);
        const shape: model.Shape = .{ .text = .{
            .at = at,
            .text = owned,
            .size = @floatCast(14.0 + width * 2.0),
            .color = self.color(),
        } };
        self.doc.add(shape) catch |err| {
            var s = shape;
            s.deinit(self.allocator);
            self.setStatus(@errorName(err));
            return;
        };
        self.entry.as(gtk.Editable).setText("");
        self.text_anchor = null;
        _ = self.canvas.as(gtk.Widget).grabFocus();
        self.queueDraw();
        self.setStatus("Text added");
    }

    fn finish(self: *Window, apply: bool) void {
        if (self.finished) return;
        if (apply) {
            if (self.active_shape != null) _ = self.commitActive();
            const flattened = raster.flatten(self.allocator, &self.base, &self.doc) catch |err| {
                self.setStatus(std.fmt.allocPrint(self.allocator, "Could not apply annotations: {s}", .{@errorName(err)}) catch "Could not apply annotations");
                return;
            };
            self.finished = true;
            self.on_apply(self.context, flattened);
        } else {
            self.finished = true;
            if (self.on_cancel) |cb| cb(self.context);
        }
        self.window.close();
    }

    fn cleanup(self: *Window) void {
        if (self.closed) return;
        self.closed = true;
        if (self.active_shape) |*s| s.deinit(self.allocator);
        self.active_shape = null;
        self.doc.deinit();
        self.base_surface.destroy();
        self.allocator.free(self.base_buf);
        self.base.deinit(self.allocator);
        self.allocator.destroy(self);
    }
};

pub fn open(options: Options) !void {
    const allocator = options.allocator;
    var base = options.image;
    errdefer base.deinit(allocator);
    if (base.width == 0 or base.height == 0 or base.pixels.len != @as(usize, base.width) * base.height * 3) return error.InvalidBuffer;

    const self = try allocator.create(Window);
    errdefer allocator.destroy(self);
    const stride = @as(usize, base.width) * 4;
    const buf = try allocator.alloc(u8, stride * base.height);
    errdefer allocator.free(buf);
    const count = @as(usize, base.width) * base.height;
    for (0..count) |i| {
        const s = i * 3;
        const d = i * 4;
        buf[d] = base.pixels[s + 2];
        buf[d + 1] = base.pixels[s + 1];
        buf[d + 2] = base.pixels[s];
        buf[d + 3] = 255;
    }
    const surface = cairo.Surface.imageCreateForData(buf.ptr, .argb32, @intCast(base.width), @intCast(base.height), @intCast(stride));
    errdefer surface.destroy();

    const window = gtk.ApplicationWindow.new(options.app).as(gtk.Window);
    window.setTitle("Annotate screenshot");
    window.setDefaultSize(1120, 800);
    options.presentation.applyWindow(window.as(gtk.Widget));
    _ = gtk.Window.signals.close_request.connect(window, *Window, onCloseRequest, self, .{});

    const root = gtk.Box.new(.vertical, 0);
    root.as(gtk.Widget).setHexpand(1);
    root.as(gtk.Widget).setVexpand(1);
    window.setChild(root.as(gtk.Widget));

    // Top toolbar: tools, colours, width.
    const toolbar = w.card();
    toolbar.as(gtk.Widget).setMarginTop(10);
    toolbar.as(gtk.Widget).setMarginStart(14);
    toolbar.as(gtk.Widget).setMarginEnd(14);

    const tool_flow = w.actionFlow(8);
    tool_flow.as(gtk.Widget).setHalign(.start);
    var first_tool: ?*gtk.ToggleButton = null;
    var tool_buttons: [tool_specs.len]*gtk.ToggleButton = undefined;
    for (tool_specs, 0..) |spec, i| {
        const button = gtk.ToggleButton.newWithLabel(spec.label.ptr);
        w.name(button.as(gtk.Widget), spec.label.ptr);
        button.as(gtk.Widget).setTooltipText(spec.label.ptr);
        if (first_tool) |first| button.setGroup(first) else {
            first_tool = button;
            button.setActive(1);
        }
        tool_buttons[i] = button;
        _ = gtk.Button.signals.clicked.connect(button, *Window, onToolClicked, self, .{});
        tool_flow.insert(button.as(gtk.Widget), -1);
    }
    toolbar.append(tool_flow.as(gtk.Widget));

    const lower = w.row(16);
    lower.as(gtk.Widget).setMarginTop(8);
    const color_flow = w.actionFlow(6);
    var first_color: ?*gtk.ToggleButton = null;
    var color_buttons: [model.palette.len]*gtk.ToggleButton = undefined;
    for (color_names, 0..) |name, i| {
        const button = gtk.ToggleButton.newWithLabel(name.ptr);
        w.name(button.as(gtk.Widget), name.ptr);
        button.as(gtk.Widget).setTooltipText(name.ptr);
        if (first_color) |first| button.setGroup(first) else {
            first_color = button;
            button.setActive(1);
        }
        color_buttons[i] = button;
        _ = gtk.Button.signals.clicked.connect(button, *Window, onStyleClicked, self, .{});
        color_flow.insert(button.as(gtk.Widget), -1);
    }
    lower.append(color_flow.as(gtk.Widget));

    const width_label = w.label("Width", "settings-row-title");
    lower.append(width_label.as(gtk.Widget));
    const width_scale = gtk.Scale.newWithRange(.horizontal, 1, 24, 1);
    setScaleValue(width_scale, 3);
    width_scale.as(gtk.Widget).setSizeRequest(140, -1);
    w.name(width_scale.as(gtk.Widget), "Line width");
    lower.append(width_scale.as(gtk.Widget));
    toolbar.append(lower.as(gtk.Widget));
    root.append(toolbar.as(gtk.Widget));

    // Canvas. The default generic role is hidden from AT-SPI, so expose it as
    // a named image for assistive technology.
    const canvas = gtk.DrawingArea.new();
    canvas.as(gobject.Object).set("accessible-role", @as(c_int, @backingInt(gtk.AccessibleRole.img)), @as(?[*:0]const u8, null));
    canvas.as(gtk.Widget).setHexpand(1);
    canvas.as(gtk.Widget).setVexpand(1);
    canvas.as(gtk.Widget).setFocusable(1);
    canvas.as(gtk.Widget).setFocusOnClick(1);
    w.name(canvas.as(gtk.Widget), "Annotation canvas");
    root.append(canvas.as(gtk.Widget));

    // Bottom bar: text entry, status, actions.
    const bottom = w.card();
    bottom.as(gtk.Widget).setMarginBottom(12);
    bottom.as(gtk.Widget).setMarginStart(14);
    bottom.as(gtk.Widget).setMarginEnd(14);

    const text_row = w.row(10);
    const text_label = w.label("Text", "settings-row-title");
    text_row.append(text_label.as(gtk.Widget));
    const entry = gtk.Entry.new();
    entry.setPlaceholderText("Type text, press Enter to place it");
    entry.as(gtk.Widget).setHexpand(1);
    w.name(entry.as(gtk.Widget), "Annotation text");
    text_row.append(entry.as(gtk.Widget));
    bottom.append(text_row.as(gtk.Widget));

    const status = w.label("Drag to draw · Space starts a keyboard shape, arrows move, Space/Enter commits · Ctrl+Z undo · Esc cancels", "pearl-secondary");
    status.setXalign(0);
    status.setWrap(1);
    status.as(gtk.Widget).setMarginTop(6);
    w.name(status.as(gtk.Widget), "Editor status");
    bottom.append(status.as(gtk.Widget));

    const actions = w.actionFlow(6);
    actions.as(gtk.Widget).setMarginTop(10);
    const undo_b = actionButton("Undo", "Undo", "Undo the last annotation");
    const redo_b = actionButton("Redo", "Redo", "Redo the last undone annotation");
    const clear_b = actionButton("Clear", "Clear annotations", "Remove all annotations");
    const cancel_b = actionButton("Cancel", "Cancel", "Discard annotations and return to the preview");
    const apply_b = actionButton("Apply", "Apply annotations", "Apply annotations to the screenshot (8-bit SDR)");
    apply_b.as(gtk.Widget).addCssClass("suggested-action");
    for ([_]*gtk.Button{ undo_b, redo_b, clear_b, cancel_b, apply_b }) |b| actions.insert(b.as(gtk.Widget), -1);
    bottom.append(actions.as(gtk.Widget));
    root.append(bottom.as(gtk.Widget));

    self.* = .{
        .allocator = allocator,
        .app = options.app,
        .presentation = options.presentation,
        .window = window,
        .canvas = canvas,
        .status = status,
        .entry = entry,
        .width_scale = width_scale,
        .tool_buttons = tool_buttons,
        .color_buttons = color_buttons,
        .base = base,
        .base_buf = buf,
        .base_surface = surface,
        .doc = model.Document.init(allocator),
        .cursor = .{ .x = @as(f32, @floatFromInt(base.width)) / 2, .y = @as(f32, @floatFromInt(base.height)) / 2 },
        .drag_start = .{ .x = 0, .y = 0 },
        .drag_last = .{ .x = 0, .y = 0 },
        .on_apply = options.on_apply,
        .on_cancel = options.on_cancel,
        .context = options.context,
    };
    canvas.setDrawFunc(draw, self, null);

    const drag = gtk.GestureDrag.new();
    _ = gtk.GestureDrag.signals.drag_begin.connect(drag, *Window, onDragBegin, self, .{});
    _ = gtk.GestureDrag.signals.drag_update.connect(drag, *Window, onDragUpdate, self, .{});
    _ = gtk.GestureDrag.signals.drag_end.connect(drag, *Window, onDragEnd, self, .{});
    canvas.as(gtk.Widget).addController(drag.as(gtk.EventController));

    const click = gtk.GestureClick.new();
    _ = gtk.GestureClick.signals.pressed.connect(click, *Window, onCanvasPressed, self, .{});
    canvas.as(gtk.Widget).addController(click.as(gtk.EventController));

    const canvas_keys = gtk.EventControllerKey.new();
    _ = gtk.EventControllerKey.signals.key_pressed.connect(canvas_keys, *Window, onCanvasKey, self, .{});
    canvas.as(gtk.Widget).addController(canvas_keys.as(gtk.EventController));

    const window_keys = gtk.EventControllerKey.new();
    window_keys.as(gtk.EventController).setPropagationPhase(.capture);
    _ = gtk.EventControllerKey.signals.key_pressed.connect(window_keys, *Window, onWindowKey, self, .{});
    window.as(gtk.Widget).addController(window_keys.as(gtk.EventController));

    _ = gtk.Entry.signals.activate.connect(entry, *Window, onEntryActivate, self, .{});
    _ = gtk.Button.signals.clicked.connect(undo_b, *Window, onUndoClicked, self, .{});
    _ = gtk.Button.signals.clicked.connect(redo_b, *Window, onRedoClicked, self, .{});
    _ = gtk.Button.signals.clicked.connect(clear_b, *Window, onClearClicked, self, .{});
    _ = gtk.Button.signals.clicked.connect(cancel_b, *Window, onCancelClicked, self, .{});
    _ = gtk.Button.signals.clicked.connect(apply_b, *Window, onApplyClicked, self, .{});

    window.present();
    _ = canvas.as(gtk.Widget).grabFocus();
}

fn scaleValue(scale: *gtk.Scale) f64 {
    return gobject.ext.as(gtk.Range, scale).getValue();
}

fn setScaleValue(scale: *gtk.Scale, value: f64) void {
    gobject.ext.as(gtk.Range, scale).setValue(value);
}

fn actionButton(label_text: [:0]const u8, accessible: [:0]const u8, tooltip: [:0]const u8) *gtk.Button {
    const button = gtk.Button.newWithLabel(label_text.ptr);
    w.name(button.as(gtk.Widget), accessible.ptr);
    button.as(gtk.Widget).setTooltipText(tooltip.ptr);
    return button;
}

fn draw(_: *gtk.DrawingArea, cr: *cairo.Context, width: c_int, height: c_int, data: ?*anyopaque) callconv(.c) void {
    const self: *Window = @ptrCast(@alignCast(data.?));
    const wf: f64 = @floatFromInt(width);
    const hf: f64 = @floatFromInt(height);
    cr.setSourceRgb(0.07, 0.07, 0.08);
    cr.paint();
    const l = self.layout(wf, hf);
    cr.save();
    cr.translate(l.ox, l.oy);
    cr.scale(l.scale, l.scale);
    cr.setSourceSurface(self.base_surface, 0, 0);
    cr.paint();
    for (self.doc.shapes.items) |*shape| raster.drawShape(cr, shape.*, &self.base);
    if (self.active_shape) |*shape| raster.drawShape(cr, shape.*, &self.base);
    if (self.doc.selectedShape()) |sel| drawSelection(cr, sel.*, l.scale);
    drawCursor(cr, self.cursor, l.scale);
    cr.restore();

    // Border around the image.
    cr.setSourceRgba(1, 1, 1, 0.18);
    cr.setLineWidth(1);
    cr.rectangle(l.ox, l.oy, @as(f64, @floatFromInt(self.base.width)) * l.scale, @as(f64, @floatFromInt(self.base.height)) * l.scale);
    cr.stroke();
}

fn drawSelection(cr: *cairo.Context, shape: model.Shape, scale: f64) void {
    const bounds = shape.bounds();
    const lw = @max(1.0, 1.5 / @max(0.05, scale));
    cr.setDash(&.{ lw * 4, lw * 3 }, 2, 0);
    cr.setLineWidth(lw);
    cr.setSourceRgba(1, 1, 1, 0.85);
    cr.rectangle(bounds.x, bounds.y, bounds.width, bounds.height);
    cr.stroke();
    cr.setDash(&.{}, 0, 0);
    const size = @max(4.0, 8.0 / @max(0.05, scale));
    const handles = [_]model.Point{
        .{ .x = bounds.x, .y = bounds.y },
        .{ .x = bounds.x + bounds.width / 2, .y = bounds.y },
        .{ .x = bounds.right(), .y = bounds.y },
        .{ .x = bounds.right(), .y = bounds.y + bounds.height / 2 },
        .{ .x = bounds.right(), .y = bounds.bottom() },
        .{ .x = bounds.x + bounds.width / 2, .y = bounds.bottom() },
        .{ .x = bounds.x, .y = bounds.bottom() },
        .{ .x = bounds.x, .y = bounds.y + bounds.height / 2 },
    };
    for (handles) |p| {
        cr.setSourceRgba(0.1, 0.1, 0.1, 0.9);
        cr.rectangle(p.x - size / 2 - lw, p.y - size / 2 - lw, size + lw * 2, size + lw * 2);
        cr.fill();
        cr.setSourceRgba(1, 1, 1, 0.95);
        cr.rectangle(p.x - size / 2, p.y - size / 2, size, size);
        cr.fill();
    }
}

fn drawCursor(cr: *cairo.Context, cursor: model.Point, scale: f64) void {
    const lw = @max(1.0, 2.0 / @max(0.05, scale));
    const arm = @max(4.0, 10.0 / @max(0.05, scale));
    cr.setSourceRgba(0, 0, 0, 0.8);
    cr.setLineWidth(lw * 1.8);
    cr.moveTo(cursor.x - arm, cursor.y);
    cr.lineTo(cursor.x + arm, cursor.y);
    cr.moveTo(cursor.x, cursor.y - arm);
    cr.lineTo(cursor.x, cursor.y + arm);
    cr.stroke();
    cr.setSourceRgba(1, 1, 1, 0.95);
    cr.setLineWidth(lw);
    cr.moveTo(cursor.x - arm, cursor.y);
    cr.lineTo(cursor.x + arm, cursor.y);
    cr.moveTo(cursor.x, cursor.y - arm);
    cr.lineTo(cursor.x, cursor.y + arm);
    cr.stroke();
}

fn onCloseRequest(_: *gtk.Window, self: *Window) callconv(.c) c_int {
    if (self.closed) return 0;
    self.closed = true;
    if (!self.finished) {
        self.finished = true;
        if (self.on_cancel) |cb| cb(self.context);
    }
    self.cleanup();
    return 0;
}

fn onToolClicked(_: *gtk.ToggleButton, self: *Window) callconv(.c) void {
    if (self.tool() == .text) {
        self.setStatus("Text tool: click the canvas, type, then press Enter");
    } else {
        const name = blk: {
            for (tool_specs) |spec| {
                if (spec.tool == self.tool()) break :blk spec.label;
            }
            break :blk "Pen";
        };
        const msg = std.fmt.allocPrint(self.allocator, "{s} tool selected", .{name}) catch return;
        defer self.allocator.free(msg);
        self.setStatus(msg);
    }
    _ = self.canvas.as(gtk.Widget).grabFocus();
}

fn onStyleClicked(_: *gtk.ToggleButton, self: *Window) callconv(.c) void {
    _ = self.canvas.as(gtk.Widget).grabFocus();
}

fn onCanvasPressed(_: *gtk.GestureClick, _: c_int, x: f64, y: f64, self: *Window) callconv(.c) void {
    if (self.active_shape != null) return;
    const p = self.toImage(x, y);
    self.cursor = p;
    if (self.tool() == .text) {
        self.text_anchor = p;
        _ = self.entry.as(gtk.Widget).grabFocus();
        self.setStatus("Type text, press Enter to place it");
        self.queueDraw();
        return;
    }
    const l = self.currentLayout();
    const tol: f32 = @floatCast(6.0 / @max(0.05, l.scale));
    self.doc.selected = self.doc.hitTest(p, tol);
    self.queueDraw();
}

fn onDragBegin(_: *gtk.GestureDrag, start_x: f64, start_y: f64, self: *Window) callconv(.c) void {
    const p = self.toImage(start_x, start_y);
    self.cursor = p;
    self.drag_start = p;
    self.drag_last = p;
    self.drag_mode = .none;
    const l = self.currentLayout();
    const handle_radius: f32 = @floatCast(10.0 / @max(0.05, l.scale));
    const hit_tol: f32 = @floatCast(6.0 / @max(0.05, l.scale));
    if (self.doc.selectedShape()) |sel| {
        const bounds = sel.bounds();
        if (model.handleAt(bounds, p, handle_radius)) |handle| {
            if (handle != .move) {
                self.drag_mode = .resize;
                self.drag_handle = handle;
                self.drag_origin_bounds = bounds;
                return;
            }
            if (bounds.inflate(hit_tol).contains(p)) {
                self.drag_mode = .move;
                return;
            }
        }
    }
    if (self.tool() == .text) return;
    self.drag_mode = .new_shape;
    self.startActive(p);
    self.queueDraw();
}

fn onDragUpdate(_: *gtk.GestureDrag, offset_x: f64, offset_y: f64, self: *Window) callconv(.c) void {
    if (self.drag_mode == .none) return;
    const l = self.currentLayout();
    const s = if (l.scale > 1e-6) l.scale else 1;
    const p = model.Point{
        .x = @floatCast(std.math.clamp(@as(f64, self.drag_start.x) + offset_x / s, 0, @as(f64, @floatFromInt(self.base.width)))),
        .y = @floatCast(std.math.clamp(@as(f64, self.drag_start.y) + offset_y / s, 0, @as(f64, @floatFromInt(self.base.height)))),
    };
    switch (self.drag_mode) {
        .new_shape => self.extendActiveTo(p),
        .move => {
            if (self.doc.selectedShape()) |sel| {
                sel.translate(p.x - self.drag_last.x, p.y - self.drag_last.y);
            }
            self.drag_last = p;
        },
        .resize => {
            if (self.doc.selectedShape()) |sel| {
                const current = sel.bounds();
                const target = model.resizeRect(self.drag_origin_bounds, self.drag_handle, p);
                sel.setBounds(current, target);
            }
        },
        .none => {},
    }
    self.cursor = p;
    self.queueDraw();
}

fn onDragEnd(_: *gtk.GestureDrag, _: f64, _: f64, self: *Window) callconv(.c) void {
    if (self.drag_mode == .new_shape) {
        if (self.commitActive()) self.setStatus("Shape added");
    }
    self.drag_mode = .none;
    self.queueDraw();
}

fn toggleToolByKey(self: *Window, keyval: c_uint) bool {
    const lower = if (keyval >= 'A' and keyval <= 'Z') keyval + 32 else keyval;
    for (tool_specs, 0..) |spec, i| {
        if (spec.key == lower) {
            self.tool_buttons[i].setActive(1);
            self.setStatus(spec.label);
            return true;
        }
    }
    return false;
}

fn arrowDelta(keyval: c_uint, step: f32) ?model.Point {
    return switch (keyval) {
        KEY_LEFT => .{ .x = -step, .y = 0 },
        KEY_RIGHT => .{ .x = step, .y = 0 },
        KEY_UP => .{ .x = 0, .y = -step },
        KEY_DOWN => .{ .x = 0, .y = step },
        else => null,
    };
}

fn onCanvasKey(_: *gtk.EventControllerKey, keyval: c_uint, _: c_uint, state: gdk.ModifierType, self: *Window) callconv(.c) c_int {
    const ctrl = state.control_mask;
    const shift = state.shift_mask;
    const alt = state.alt_mask;
    if (ctrl and (keyval == KEY_Z or keyval == 'Z')) {
        if (shift) {
            if (self.doc.redoShape()) self.setStatus("Redo");
        } else if (self.doc.undo()) {
            self.setStatus("Undo");
        }
        self.queueDraw();
        return 1;
    }
    if (keyval == KEY_ESCAPE) {
        if (self.active_shape != null) {
            self.cancelActive();
            self.setStatus("Shape cancelled");
        } else {
            self.finish(false);
        }
        return 1;
    }
    if (keyval == KEY_DELETE or keyval == KEY_BACKSPACE) {
        if (self.doc.removeSelected()) {
            self.setStatus("Annotation deleted");
            self.queueDraw();
        }
        return 1;
    }
    if (keyval == KEY_SPACE) {
        if (self.active_shape != null) {
            if (self.commitActive()) self.setStatus("Shape added");
            return 1;
        }
        if (self.tool() == .text) {
            self.text_anchor = self.cursor;
            _ = self.entry.as(gtk.Widget).grabFocus();
            self.setStatus("Type text, press Enter to place it");
            return 1;
        }
        self.startActive(self.cursor);
        self.drag_start = self.cursor;
        self.setStatus("Drawing: arrows move, Space or Enter commits, Esc cancels");
        self.queueDraw();
        return 1;
    }
    if (keyval == KEY_RETURN or keyval == KEY_KP_ENTER) {
        if (self.active_shape != null) {
            if (self.commitActive()) self.setStatus("Shape added");
            return 1;
        }
        return 0;
    }
    const step: f32 = if (shift) 1 else 10;
    if (arrowDelta(keyval, step)) |delta| {
        if (self.active_shape != null) {
            const active = &self.active_shape.?;
            switch (active.*) {
                .pen, .highlighter => |*s| {
                    const last = if (s.points.items.len > 0) s.points.items[s.points.items.len - 1] else self.drag_start;
                    const next = model.Point{
                        .x = std.math.clamp(last.x + delta.x, 0, @as(f32, @floatFromInt(self.base.width))),
                        .y = std.math.clamp(last.y + delta.y, 0, @as(f32, @floatFromInt(self.base.height))),
                    };
                    s.points.append(self.allocator, next) catch {};
                },
                .line, .arrow => |*s| {
                    s.b.x = std.math.clamp(s.b.x + delta.x, 0, @as(f32, @floatFromInt(self.base.width)));
                    s.b.y = std.math.clamp(s.b.y + delta.y, 0, @as(f32, @floatFromInt(self.base.height)));
                },
                .rect, .ellipse => |*b| {
                    b.rect.width += delta.x;
                    b.rect.height += delta.y;
                    b.rect = b.rect.normalized();
                },
                .blur => |*b| {
                    b.rect.width += delta.x;
                    b.rect.height += delta.y;
                    b.rect = b.rect.normalized();
                },
                .text => {},
            }
            self.queueDraw();
            return 1;
        }
        if (alt) {
            if (self.doc.selectedShape()) |sel| {
                const move_step: f32 = if (shift) 10 else 1;
                const d = arrowDelta(keyval, move_step).?;
                sel.translate(d.x, d.y);
                self.queueDraw();
                return 1;
            }
        }
        self.cursor = .{
            .x = std.math.clamp(self.cursor.x + delta.x, 0, @as(f32, @floatFromInt(self.base.width))),
            .y = std.math.clamp(self.cursor.y + delta.y, 0, @as(f32, @floatFromInt(self.base.height))),
        };
        self.queueDraw();
        return 1;
    }
    if (!ctrl and !alt) {
        if (keyval == KEY_Y) {
            if (self.doc.redoShape()) {
                self.setStatus("Redo");
                self.queueDraw();
            }
            return 1;
        }
        if (toggleToolByKey(self, keyval)) return 1;
    }
    return 0;
}

fn onWindowKey(_: *gtk.EventControllerKey, keyval: c_uint, _: c_uint, state: gdk.ModifierType, self: *Window) callconv(.c) c_int {
    if (keyval == KEY_ESCAPE) {
        if (self.active_shape != null) {
            self.cancelActive();
            return 1;
        }
        self.finish(false);
        return 1;
    }
    if (state.control_mask and (keyval == KEY_Z or keyval == 'Z')) {
        if (state.shift_mask) {
            if (self.doc.redoShape()) self.setStatus("Redo");
        } else if (self.doc.undo()) {
            self.setStatus("Undo");
        }
        self.queueDraw();
        return 1;
    }
    if (state.control_mask and (keyval == KEY_RETURN or keyval == KEY_KP_ENTER)) {
        self.finish(true);
        return 1;
    }
    return 0;
}

fn onEntryActivate(_: *gtk.Entry, self: *Window) callconv(.c) void {
    self.commitText();
}

fn onUndoClicked(_: *gtk.Button, self: *Window) callconv(.c) void {
    if (self.doc.undo()) self.setStatus("Undo");
    self.queueDraw();
}

fn onRedoClicked(_: *gtk.Button, self: *Window) callconv(.c) void {
    if (self.doc.redoShape()) self.setStatus("Redo");
    self.queueDraw();
}

fn onClearClicked(_: *gtk.Button, self: *Window) callconv(.c) void {
    self.cancelActive();
    self.doc.clear();
    self.setStatus("Annotations cleared");
    self.queueDraw();
}

fn onCancelClicked(_: *gtk.Button, self: *Window) callconv(.c) void {
    self.finish(false);
}

fn onApplyClicked(_: *gtk.Button, self: *Window) callconv(.c) void {
    self.finish(true);
}
