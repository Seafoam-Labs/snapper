//! Cairo/Pango rasterizer for annotation documents. `flatten` renders the
//! document onto an 8-bit SDR image for export; `drawShape` is shared with the
//! interactive canvas (which draws in widget coordinates via a Cairo transform).
const std = @import("std");
const cairo = @import("cairo1");
const pango = @import("pango1");
const pangocairo = @import("pangocairo1");

const image = @import("../engine/image.zig");
const model = @import("model.zig");

const pi = std.math.pi;

pub const Transform = struct {
    scale: f64 = 1,
    dx: f64 = 0,
    dy: f64 = 0,
};

/// Flattens base + document into a new 8-bit SDR image. Blur shapes are
/// applied in document order by pixelating the surface underneath.
pub fn flatten(allocator: std.mem.Allocator, base: *const image.Rgb, doc: *const model.Document) !image.Rgb {
    const width = base.width;
    const height = base.height;
    if (width == 0 or height == 0) return error.InvalidBuffer;
    if (base.pixels.len != @as(usize, width) * height * 3) return error.InvalidBuffer;
    const stride = @as(usize, width) * 4;
    const buf = try allocator.alloc(u8, stride * height);
    defer allocator.free(buf);
    const count = @as(usize, width) * height;
    for (0..count) |i| {
        const s = i * 3;
        const d = i * 4;
        buf[d] = base.pixels[s + 2];
        buf[d + 1] = base.pixels[s + 1];
        buf[d + 2] = base.pixels[s];
        buf[d + 3] = 255;
    }
    const surface = cairo.Surface.imageCreateForData(buf.ptr, .argb32, @intCast(width), @intCast(height), @intCast(stride));
    defer surface.destroy();
    const cr = cairo.Context.create(surface);
    defer cr.destroy();

    for (doc.shapes.items) |*shape| {
        switch (shape.*) {
            .blur => |b| {
                cairo.Surface.flush(surface);
                pixelateArgb(buf, stride, width, height, b.rect.normalized(), b.block);
                cairo.Surface.markDirty(surface);
            },
            else => drawShape(cr, shape.*, null),
        }
    }
    cairo.Surface.flush(surface);
    const out = try allocator.alloc(u8, count * 3);
    errdefer allocator.free(out);
    for (0..count) |i| {
        const s = i * 4;
        const d = i * 3;
        out[d] = buf[s + 2];
        out[d + 1] = buf[s + 1];
        out[d + 2] = buf[s];
    }
    return .{ .width = width, .height = height, .pixels = out };
}

/// Draws one shape in image coordinates. When `base` is given, blur shapes
/// draw pixel blocks sampled from it (used by the interactive canvas where the
/// target surface cannot be mutated in place).
pub fn drawShape(cr: *cairo.Context, shape: model.Shape, base: ?*const image.Rgb) void {
    switch (shape) {
        .pen => |s| drawStroke(cr, s, false),
        .highlighter => |s| drawStroke(cr, s, true),
        .line => |s| {
            setStyle(cr, s.style);
            cr.moveTo(s.a.x, s.a.y);
            cr.lineTo(s.b.x, s.b.y);
            cr.stroke();
        },
        .arrow => |s| {
            setStyle(cr, s.style);
            cr.moveTo(s.a.x, s.a.y);
            cr.lineTo(s.b.x, s.b.y);
            cr.stroke();
            const angle = std.math.atan2(s.b.y - s.a.y, s.b.x - s.a.x);
            const head = @max(10.0, s.style.width * 4.0);
            const spread: f32 = 0.5;
            for ([_]f32{ angle + pi - spread, angle + pi + spread }) |a| {
                cr.moveTo(s.b.x, s.b.y);
                cr.lineTo(s.b.x + @cos(a) * head, s.b.y + @sin(a) * head);
            }
            cr.stroke();
        },
        .rect => |b| {
            setStyle(cr, b.style);
            const r = b.rect.normalized();
            cr.rectangle(r.x, r.y, r.width, r.height);
            cr.stroke();
        },
        .ellipse => |b| {
            setStyle(cr, b.style);
            const r = b.rect.normalized();
            const cx = r.x + r.width / 2;
            const cy = r.y + r.height / 2;
            const rx = @max(0.001, r.width / 2);
            const ry = @max(0.001, r.height / 2);
            cr.save();
            cr.translate(cx, cy);
            cr.scale(rx, ry);
            cr.arc(0, 0, 1, 0, 2 * pi);
            cr.restore();
            cr.stroke();
        },
        .text => |t| drawText(cr, t),
        .blur => |b| {
            const source = base orelse return;
            drawBlurBlocks(cr, b.rect.normalized(), b.block, source);
        },
    }
}

fn setStyle(cr: *cairo.Context, style: model.Style) void {
    const c = style.color;
    cr.setSourceRgba(
        @as(f64, @floatFromInt(c.r)) / 255.0,
        @as(f64, @floatFromInt(c.g)) / 255.0,
        @as(f64, @floatFromInt(c.b)) / 255.0,
        c.a,
    );
    cr.setLineWidth(@max(1.0, style.width));
    cr.setLineCap(.round);
    cr.setLineJoin(.round);
}

fn drawStroke(cr: *cairo.Context, s: model.Stroke, highlighter: bool) void {
    if (s.points.items.len == 0) return;
    var style = s.style;
    if (highlighter) {
        style.color.a = 0.4;
        style.width = @max(8.0, style.width * 4.0);
    }
    setStyle(cr, style);
    if (highlighter) cr.setLineCap(.square);
    const pts = s.points.items;
    cr.moveTo(pts[0].x, pts[0].y);
    if (pts.len == 1) {
        cr.lineTo(pts[0].x + 0.01, pts[0].y);
    } else {
        for (pts[1..]) |p| cr.lineTo(p.x, p.y);
    }
    cr.stroke();
}

fn drawText(cr: *cairo.Context, t: model.TextShape) void {
    const c = t.color;
    cr.setSourceRgba(
        @as(f64, @floatFromInt(c.r)) / 255.0,
        @as(f64, @floatFromInt(c.g)) / 255.0,
        @as(f64, @floatFromInt(c.b)) / 255.0,
        c.a,
    );
    const layout = pangocairo.createLayout(cr);
    defer layout.unref();
    const desc = pango.FontDescription.fromString("Sans");
    defer desc.free();
    desc.setAbsoluteSize(@as(f64, @floatCast(t.size)) * 1024.0);
    layout.setFontDescription(desc);
    layout.setText(t.text.ptr, -1);
    // Baseline is approximately the ascent; nudge down so the top-left of the
    // text box lands on `at`.
    cr.moveTo(t.at.x, t.at.y + @as(f64, @floatCast(t.size)));
    pangocairo.showLayout(cr, layout);
}

fn drawBlurBlocks(cr: *cairo.Context, rect: model.Rect, block_in: u16, base: *const image.Rgb) void {
    const block: i64 = @max(2, @as(i64, block_in));
    const w: i64 = @intCast(base.width);
    const h: i64 = @intCast(base.height);
    const x0: i64 = @max(0, @as(i64, @intFromFloat(@floor(rect.x))));
    const y0: i64 = @max(0, @as(i64, @intFromFloat(@floor(rect.y))));
    const x1: i64 = @min(w, @as(i64, @intFromFloat(@ceil(rect.right()))));
    const y1: i64 = @min(h, @as(i64, @intFromFloat(@ceil(rect.bottom()))));
    if (x1 <= x0 or y1 <= y0) return;
    var y = y0;
    while (y < y1) : (y += block) {
        var x = x0;
        while (x < x1) : (x += block) {
            const bw = @min(block, x1 - x);
            const bh = @min(block, y1 - y);
            const sx: usize = @intCast(x + @divTrunc(bw, 2));
            const sy: usize = @intCast(y + @divTrunc(bh, 2));
            const off = (sy * @as(usize, base.width) + sx) * 3;
            cr.setSourceRgb(
                @as(f64, @floatFromInt(base.pixels[off])) / 255.0,
                @as(f64, @floatFromInt(base.pixels[off + 1])) / 255.0,
                @as(f64, @floatFromInt(base.pixels[off + 2])) / 255.0,
            );
            cr.rectangle(@floatFromInt(x), @floatFromInt(y), @floatFromInt(bw), @floatFromInt(bh));
            cr.fill();
        }
    }
}

/// Pixelates an ARGB32 (premultiplied, alpha 255) buffer in place. Each block
/// is filled with the average colour of the pixels it covers.
pub fn pixelateArgb(buf: []u8, stride: usize, width: u32, height: u32, rect: model.Rect, block_in: u16) void {
    const block: i64 = @max(2, @as(i64, block_in));
    const w: i64 = @intCast(width);
    const h: i64 = @intCast(height);
    const x0: i64 = @max(0, @as(i64, @intFromFloat(@floor(rect.x))));
    const y0: i64 = @max(0, @as(i64, @intFromFloat(@floor(rect.y))));
    const x1: i64 = @min(w, @as(i64, @intFromFloat(@ceil(rect.right()))));
    const y1: i64 = @min(h, @as(i64, @intFromFloat(@ceil(rect.bottom()))));
    if (x1 <= x0 or y1 <= y0) return;
    if (stride < @as(usize, width) * 4 or buf.len < stride * height) return;
    var y = y0;
    while (y < y1) : (y += block) {
        var x = x0;
        while (x < x1) : (x += block) {
            const bw = @min(block, x1 - x);
            const bh = @min(block, y1 - y);
            var sums: [3]u64 = .{ 0, 0, 0 };
            var n: u64 = 0;
            var py = y;
            while (py < y + bh) : (py += 1) {
                var px = x;
                while (px < x + bw) : (px += 1) {
                    const off = @as(usize, @intCast(py)) * stride + @as(usize, @intCast(px)) * 4;
                    sums[0] += @as(u64, buf[off]);
                    sums[1] += @as(u64, buf[off + 1]);
                    sums[2] += @as(u64, buf[off + 2]);
                    n += 1;
                }
            }
            const avg: [3]u8 = .{
                @intCast(sums[0] / n),
                @intCast(sums[1] / n),
                @intCast(sums[2] / n),
            };
            py = y;
            while (py < y + bh) : (py += 1) {
                var px = x;
                while (px < x + bw) : (px += 1) {
                    const off = @as(usize, @intCast(py)) * stride + @as(usize, @intCast(px)) * 4;
                    buf[off] = avg[0];
                    buf[off + 1] = avg[1];
                    buf[off + 2] = avg[2];
                    buf[off + 3] = 255;
                }
            }
        }
    }
}

fn makeSolidBase(allocator: std.mem.Allocator, width: u32, height: u32, r: u8, g: u8, b: u8) !image.Rgb {
    const pixels = try allocator.alloc(u8, @as(usize, width) * height * 3);
    errdefer allocator.free(pixels);
    var i: usize = 0;
    while (i < pixels.len) : (i += 3) {
        pixels[i] = r;
        pixels[i + 1] = g;
        pixels[i + 2] = b;
    }
    return .{ .width = width, .height = height, .pixels = pixels };
}

fn pixelAt(rgb: *const image.Rgb, x: u32, y: u32) [3]u8 {
    const off = (@as(usize, y) * rgb.width + x) * 3;
    return .{ rgb.pixels[off], rgb.pixels[off + 1], rgb.pixels[off + 2] };
}

test "flatten draws a rectangle and leaves other pixels untouched" {
    const allocator = std.testing.allocator;
    var base = try makeSolidBase(allocator, 32, 32, 20, 30, 40);
    defer base.deinit(allocator);
    var doc = model.Document.init(allocator);
    defer doc.deinit();
    const style: model.Style = .{ .color = .{ .r = 255, .g = 0, .b = 0 }, .width = 4 };
    try doc.add(.{ .rect = .{ .rect = .{ .x = 6, .y = 6, .width = 20, .height = 20 }, .style = style } });
    var out = try flatten(allocator, &base, &doc);
    defer out.deinit(allocator);
    // The top edge of the rectangle is painted red.
    const edge = pixelAt(&out, 16, 6);
    try std.testing.expect(edge[0] > 200 and edge[1] < 60 and edge[2] < 60);
    // Corner outside the shape stays the base colour.
    try std.testing.expectEqual([3]u8{ 20, 30, 40 }, pixelAt(&out, 1, 1));
    // Interior is unfilled.
    try std.testing.expectEqual([3]u8{ 20, 30, 40 }, pixelAt(&out, 16, 16));
}

test "flatten draws pen, line, arrow and ellipse" {
    const allocator = std.testing.allocator;
    var base = try makeSolidBase(allocator, 64, 64, 0, 0, 0);
    defer base.deinit(allocator);
    var doc = model.Document.init(allocator);
    defer doc.deinit();
    var pen: model.Stroke = .{ .style = .{ .color = model.green, .width = 3 } };
    try pen.points.appendSlice(allocator, &.{ .{ .x = 5, .y = 5 }, .{ .x = 20, .y = 5 } });
    try doc.add(.{ .pen = pen });
    try doc.add(.{ .line = .{ .a = .{ .x = 5, .y = 15 }, .b = .{ .x = 25, .y = 15 }, .style = .{ .color = model.blue, .width = 3 } } });
    try doc.add(.{ .arrow = .{ .a = .{ .x = 5, .y = 30 }, .b = .{ .x = 30, .y = 30 }, .style = .{ .color = model.yellow, .width = 3 } } });
    try doc.add(.{ .ellipse = .{ .rect = .{ .x = 35, .y = 35, .width = 20, .height = 20 }, .style = .{ .color = model.white, .width = 2 } } });
    var out = try flatten(allocator, &base, &doc);
    defer out.deinit(allocator);
    try std.testing.expect(pixelAt(&out, 10, 5)[1] > 150);
    try std.testing.expect(pixelAt(&out, 10, 15)[2] > 150);
    try std.testing.expect(pixelAt(&out, 10, 30)[0] > 150);
    // Arrow head extends off the shaft near the tip.
    try std.testing.expect(pixelAt(&out, 30, 30)[0] > 100);
    // Ellipse stroke on the top midpoint; its centre remains black.
    try std.testing.expect(pixelAt(&out, 45, 35)[0] > 100);
    try std.testing.expectEqual([3]u8{ 0, 0, 0 }, pixelAt(&out, 45, 45));
}

test "flatten pixelates blur regions" {
    const allocator = std.testing.allocator;
    var base = try allocator.alloc(u8, 16 * 16 * 3);
    defer allocator.free(base);
    // Left quarter black, rest white (an 8px block mixes both).
    for (0..16) |y| {
        for (0..16) |x| {
            const v: u8 = if (x < 4) 0 else 255;
            const off = (y * 16 + x) * 3;
            base[off] = v;
            base[off + 1] = v;
            base[off + 2] = v;
        }
    }
    const img: image.Rgb = .{ .width = 16, .height = 16, .pixels = base };
    var doc = model.Document.init(allocator);
    defer doc.deinit();
    try doc.add(.{ .blur = .{ .rect = .{ .x = 0, .y = 0, .width = 16, .height = 16 }, .block = 8 } });
    var out = try flatten(allocator, &img, &doc);
    defer out.deinit(allocator);
    // The 8x8 block over x=0..7 averages 4 black + 4 white pixels.
    try std.testing.expectApproxEqAbs(@as(f64, 127.5), @as(f64, @floatFromInt(pixelAt(&out, 0, 0)[0])), 1.0);
    // The next block covers only white pixels.
    try std.testing.expectEqual(@as(u8, 255), pixelAt(&out, 12, 12)[0]);
}

test "pixelateArgb keeps alpha and averages blocks" {
    var buf: [16 * 16 * 4]u8 = undefined;
    for (0..16) |y| {
        for (0..16) |x| {
            const v: u8 = if (x < 8) 0 else 200;
            const off = (y * 16 + x) * 4;
            buf[off] = v;
            buf[off + 1] = v;
            buf[off + 2] = v;
            buf[off + 3] = 255;
        }
    }
    pixelateArgb(&buf, 16 * 4, 16, 16, .{ .x = 0, .y = 0, .width = 16, .height = 16 }, 16);
    try std.testing.expectEqual(@as(u8, 100), buf[0]);
    try std.testing.expectEqual(@as(u8, 255), buf[3]);
}
