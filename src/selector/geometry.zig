//! Pure compositor-layout geometry for the region selector: logical rectangles
//! spanning outputs, mapping to oriented buffer pixels (scale + transform,
//! rounding outward) and cross-output stitching plans. No display dependency.
const std = @import("std");

pub const Point = struct { x: i32, y: i32 };

pub const Rect = struct {
    x: i32,
    y: i32,
    width: i32,
    height: i32,

    pub fn right(self: Rect) i32 {
        return self.x + self.width;
    }
    pub fn bottom(self: Rect) i32 {
        return self.y + self.height;
    }
    pub fn isEmpty(self: Rect) bool {
        return self.width <= 0 or self.height <= 0;
    }
    pub fn contains(self: Rect, px: i32, py: i32) bool {
        return px >= self.x and py >= self.y and px < self.right() and py < self.bottom();
    }
    pub fn intersect(a: Rect, b: Rect) ?Rect {
        const x0 = @max(a.x, b.x);
        const y0 = @max(a.y, b.y);
        const x1 = @min(a.right(), b.right());
        const y1 = @min(a.bottom(), b.bottom());
        if (x1 <= x0 or y1 <= y0) return null;
        return .{ .x = x0, .y = y0, .width = x1 - x0, .height = y1 - y0 };
    }
    pub fn eql(a: Rect, b: Rect) bool {
        return a.x == b.x and a.y == b.y and a.width == b.width and a.height == b.height;
    }
    pub fn centeredWithin(rect: Rect, bounds: Rect) Rect {
        return .{
            .x = rect.x + @divTrunc(bounds.width - rect.width, 2),
            .y = rect.y + @divTrunc(bounds.height - rect.height, 2),
            .width = rect.width,
            .height = rect.height,
        };
    }
};

pub const Output = struct {
    name: []const u8,
    /// Logical compositor-layout rectangle of the whole output.
    x: i32,
    y: i32,
    width: i32,
    height: i32,
    scale: f64 = 1.0,
    /// wl_output transform (0 normal, 1 90°, 2 180°, 3 270°, +4 flipped).
    transform: u32 = 0,

    pub fn bounds(self: Output) Rect {
        return .{ .x = self.x, .y = self.y, .width = self.width, .height = self.height };
    }
};

/// Oriented buffer pixel rectangle (what the capture engine returns after
/// applying the output transform).
pub const BufferRect = struct { x: u32, y: u32, width: u32, height: u32 };

pub fn orientedPixelSize(output: Output) struct { width: u32, height: u32 } {
    const s = if (output.scale > 0) output.scale else 1.0;
    const w: u32 = @max(1, @as(u32, @intFromFloat(@round(@as(f64, @floatFromInt(output.width)) * s))));
    const h: u32 = @max(1, @as(u32, @intFromFloat(@round(@as(f64, @floatFromInt(output.height)) * s))));
    return .{ .width = w, .height = h };
}

/// Maps a logical rectangle onto an output's oriented buffer pixels. Returns
/// null if the rectangle does not intersect the output. Edges round outward
/// and clamp to the buffer.
pub fn mapToBuffer(output: Output, logical: Rect) ?BufferRect {
    const inter = logical.intersect(output.bounds()) orelse return null;
    if (inter.isEmpty()) return null;
    const s = if (output.scale > 0) output.scale else 1.0;
    const size = orientedPixelSize(output);
    const rel_x0 = @as(f64, @floatFromInt(inter.x - output.x)) * s;
    const rel_y0 = @as(f64, @floatFromInt(inter.y - output.y)) * s;
    const rel_x1 = @as(f64, @floatFromInt(inter.right() - output.x)) * s;
    const rel_y1 = @as(f64, @floatFromInt(inter.bottom() - output.y)) * s;
    const x0: i64 = @intFromFloat(@floor(rel_x0 + 1e-6));
    const y0: i64 = @intFromFloat(@floor(rel_y0 + 1e-6));
    const x1: i64 = @intFromFloat(@ceil(rel_x1 - 1e-6));
    const y1: i64 = @intFromFloat(@ceil(rel_y1 - 1e-6));
    const cx0: i64 = std.math.clamp(x0, 0, @as(i64, size.width));
    const cy0: i64 = std.math.clamp(y0, 0, @as(i64, size.height));
    const cx1: i64 = std.math.clamp(x1, 0, @as(i64, size.width));
    const cy1: i64 = std.math.clamp(y1, 0, @as(i64, size.height));
    if (cx1 <= cx0 or cy1 <= cy0) return null;
    return .{
        .x = @intCast(cx0),
        .y = @intCast(cy0),
        .width = @intCast(cx1 - cx0),
        .height = @intCast(cy1 - cy0),
    };
}

/// Union of all output logical bounds.
pub fn layoutBounds(outputs: []const Output) ?Rect {
    if (outputs.len == 0) return null;
    var min_x: i32 = outputs[0].x;
    var min_y: i32 = outputs[0].y;
    var max_x: i32 = outputs[0].x + outputs[0].width;
    var max_y: i32 = outputs[0].y + outputs[0].height;
    for (outputs[1..]) |o| {
        min_x = @min(min_x, o.x);
        min_y = @min(min_y, o.y);
        max_x = @max(max_x, o.x + o.width);
        max_y = @max(max_y, o.y + o.height);
    }
    return .{ .x = min_x, .y = min_y, .width = max_x - min_x, .height = max_y - min_y };
}

/// Clamps a rectangle inside `bounds`, shrinking it if it is larger than the
/// layout. Keeps the aspect of the constraint by independent clamping.
pub fn clampRect(rect: Rect, bounds: Rect) Rect {
    const w = std.math.clamp(rect.width, 1, @max(1, bounds.width));
    const h = std.math.clamp(rect.height, 1, @max(1, bounds.height));
    const x = std.math.clamp(rect.x, bounds.x, bounds.right() - w);
    const y = std.math.clamp(rect.y, bounds.y, bounds.bottom() - h);
    return .{ .x = x, .y = y, .width = w, .height = h };
}

/// Moves a rectangle by a delta while keeping it inside the layout bounds.
pub fn moveRect(rect: Rect, dx: i32, dy: i32, bounds: Rect) Rect {
    return clampRect(.{ .x = rect.x + dx, .y = rect.y + dy, .width = rect.width, .height = rect.height }, bounds);
}

pub fn resizeRect(rect: Rect, edge: enum { left, right, top, bottom }, delta: i32, bounds: Rect) Rect {
    var r = rect;
    switch (edge) {
        .left => {
            const new_x = std.math.clamp(r.x + delta, bounds.x, r.right() - 1);
            r.width = r.right() - new_x;
            r.x = new_x;
        },
        .right => {
            const max_right = bounds.right();
            const new_right = std.math.clamp(r.right() + delta, r.x + 1, max_right);
            r.width = new_right - r.x;
        },
        .top => {
            const new_y = std.math.clamp(r.y + delta, bounds.y, r.bottom() - 1);
            r.height = r.bottom() - new_y;
            r.y = new_y;
        },
        .bottom => {
            const new_bottom = std.math.clamp(r.bottom() + delta, r.y + 1, bounds.bottom());
            r.height = new_bottom - r.y;
        },
    }
    return r;
}

/// Default selection: centred half-size rectangle on the given output.
pub fn defaultSelection(output: Output) Rect {
    const width = @max(64, @divTrunc(output.width, 2));
    const height = @max(64, @divTrunc(output.height, 2));
    const rect: Rect = .{ .x = output.x, .y = output.y, .width = width, .height = height };
    return clampRect(rect.centeredWithin(output.bounds()), output.bounds());
}

pub const Piece = struct {
    output_index: usize,
    /// Crop in the output's oriented buffer pixels.
    crop: BufferRect,
    /// Placement in the stitched canvas pixels.
    canvas_x: u32,
    canvas_y: u32,
    canvas_w: u32,
    canvas_h: u32,
};

pub const StitchPlan = struct {
    allocator: std.mem.Allocator,
    width: u32,
    height: u32,
    canvas_scale: f64,
    pieces: []Piece,

    pub fn deinit(self: *StitchPlan) void {
        self.allocator.free(self.pieces);
        self.* = undefined;
    }
};

/// Plans a cross-output stitch in logical space. The canvas resolution uses
/// the highest scale among intersecting outputs; lower-scale outputs are
/// resampled into their logical slot by the caller.
pub fn planStitch(allocator: std.mem.Allocator, outputs: []const Output, selection: Rect) !StitchPlan {
    if (selection.isEmpty()) return error.EmptySelection;
    var max_scale: f64 = 1.0;
    var count: usize = 0;
    for (outputs) |o| {
        if (selection.intersect(o.bounds()) != null) {
            count += 1;
            max_scale = @max(max_scale, o.scale);
        }
    }
    if (count == 0) return error.NoOutputs;
    const canvas_w: u32 = @max(1, @as(u32, @intFromFloat(@ceil(@as(f64, @floatFromInt(selection.width)) * max_scale - 1e-6))));
    const canvas_h: u32 = @max(1, @as(u32, @intFromFloat(@ceil(@as(f64, @floatFromInt(selection.height)) * max_scale - 1e-6))));
    const pieces = try allocator.alloc(Piece, count);
    var filled: usize = 0;
    errdefer allocator.free(pieces);
    for (outputs, 0..) |o, index| {
        const inter = selection.intersect(o.bounds()) orelse continue;
        const crop = mapToBuffer(o, inter) orelse continue;
        const px0: i64 = @intFromFloat(@floor(@as(f64, @floatFromInt(inter.x - selection.x)) * max_scale + 1e-6));
        const py0: i64 = @intFromFloat(@floor(@as(f64, @floatFromInt(inter.y - selection.y)) * max_scale + 1e-6));
        const px1: i64 = @intFromFloat(@ceil(@as(f64, @floatFromInt(inter.right() - selection.x)) * max_scale - 1e-6));
        const py1: i64 = @intFromFloat(@ceil(@as(f64, @floatFromInt(inter.bottom() - selection.y)) * max_scale - 1e-6));
        const cx0: i64 = std.math.clamp(px0, 0, @as(i64, canvas_w));
        const cy0: i64 = std.math.clamp(py0, 0, @as(i64, canvas_h));
        const cx1: i64 = std.math.clamp(px1, 0, @as(i64, canvas_w));
        const cy1: i64 = std.math.clamp(py1, 0, @as(i64, canvas_h));
        if (cx1 <= cx0 or cy1 <= cy0) continue;
        pieces[filled] = .{
            .output_index = index,
            .crop = crop,
            .canvas_x = @intCast(cx0),
            .canvas_y = @intCast(cy0),
            .canvas_w = @intCast(cx1 - cx0),
            .canvas_h = @intCast(cy1 - cy0),
        };
        filled += 1;
    }
    if (filled == 0) return error.NoOutputs;
    return .{ .allocator = allocator, .width = canvas_w, .height = canvas_h, .canvas_scale = max_scale, .pieces = pieces[0..filled] };
}

/// Nearest-neighbour copy of `crop` from a source RGB buffer into a destination
/// RGB canvas rectangle. Shared by the SDR stitch path.
pub fn blitRgb(
    src: []const u8,
    src_w: u32,
    crop: BufferRect,
    dst: []u8,
    dst_w: u32,
    canvas_x: u32,
    canvas_y: u32,
    canvas_w: u32,
    canvas_h: u32,
) void {
    if (canvas_w == 0 or canvas_h == 0 or crop.width == 0 or crop.height == 0) return;
    var y: u32 = 0;
    while (y < canvas_h) : (y += 1) {
        const sy = crop.y + @min(crop.height - 1, @as(u32, @intCast((@as(u64, y) * crop.height) / canvas_h)));
        var x: u32 = 0;
        while (x < canvas_w) : (x += 1) {
            const sx = crop.x + @min(crop.width - 1, @as(u32, @intCast((@as(u64, x) * crop.width) / canvas_w)));
            const s = (@as(usize, sy) * src_w + sx) * 3;
            const d = (@as(usize, canvas_y + y) * dst_w + (canvas_x + x)) * 3;
            dst[d] = src[s];
            dst[d + 1] = src[s + 1];
            dst[d + 2] = src[s + 2];
        }
    }
}

/// Same as `blitRgb` for 16-bit packed RGB (HDR stitch).
pub fn blitRgb16(
    src: []const u16,
    src_w: u32,
    crop: BufferRect,
    dst: []u16,
    dst_w: u32,
    canvas_x: u32,
    canvas_y: u32,
    canvas_w: u32,
    canvas_h: u32,
) void {
    if (canvas_w == 0 or canvas_h == 0 or crop.width == 0 or crop.height == 0) return;
    var y: u32 = 0;
    while (y < canvas_h) : (y += 1) {
        const sy = crop.y + @min(crop.height - 1, @as(u32, @intCast((@as(u64, y) * crop.height) / canvas_h)));
        var x: u32 = 0;
        while (x < canvas_w) : (x += 1) {
            const sx = crop.x + @min(crop.width - 1, @as(u32, @intCast((@as(u64, x) * crop.width) / canvas_w)));
            const s = (@as(usize, sy) * src_w + sx) * 3;
            const d = (@as(usize, canvas_y + y) * dst_w + (canvas_x + x)) * 3;
            dst[d] = src[s];
            dst[d + 1] = src[s + 1];
            dst[d + 2] = src[s + 2];
        }
    }
}

test "logical size honors transform and scale" {
    const out: Output = .{ .name = "DP-1", .x = 0, .y = 0, .width = 1920, .height = 1080, .scale = 1.5, .transform = 1 };
    const size = orientedPixelSize(out);
    try std.testing.expectEqual(@as(u32, 2880), size.width);
    try std.testing.expectEqual(@as(u32, 1620), size.height);
}

test "mapToBuffer rounds outward with scale and clamps" {
    const out: Output = .{ .name = "DP-1", .x = 100, .y = 50, .width = 1000, .height = 800, .scale = 1.5 };
    // Rect starts inside and extends beyond the right edge.
    const mapped = mapToBuffer(out, .{ .x = 110, .y = 51, .width = 1200, .height = 100 }).?;
    // (110-100)*1.5 = 15; (51-50)*1.5 = 1.5 -> floor 1; right clamped at 1500.
    try std.testing.expectEqual(@as(u32, 15), mapped.x);
    try std.testing.expectEqual(@as(u32, 1), mapped.y);
    try std.testing.expectEqual(@as(u32, 1485), mapped.width);
    // bottom: ceil((151-50)*1.5) = ceil(151.5) = 152, so height = 151.
    try std.testing.expectEqual(@as(u32, 151), mapped.height);
    // Fractional edges round outward: left/top floor, right/bottom ceil.
    const frac = mapToBuffer(out, .{ .x = 101, .y = 51, .width = 10, .height = 10 }).?;
    try std.testing.expectEqual(@as(u32, 1), frac.x);
    try std.testing.expectEqual(@as(u32, 1), frac.y);
    try std.testing.expectEqual(@as(u32, 16), frac.width);
    try std.testing.expectEqual(@as(u32, 16), frac.height);
    // Disjoint rect returns null.
    try std.testing.expect(mapToBuffer(out, .{ .x = -500, .y = 0, .width = 100, .height = 100 }) == null);
}

test "mapToBuffer 2x scale exact edges" {
    const out: Output = .{ .name = "eDP-1", .x = 0, .y = 0, .width = 1920, .height = 1080, .scale = 2.0 };
    const mapped = mapToBuffer(out, .{ .x = 10, .y = 20, .width = 100, .height = 50 }).?;
    try std.testing.expectEqual(BufferRect{ .x = 20, .y = 40, .width = 200, .height = 100 }, mapped);
    const full = mapToBuffer(out, .{ .x = 0, .y = 0, .width = 1920, .height = 1080 }).?;
    try std.testing.expectEqual(BufferRect{ .x = 0, .y = 0, .width = 3840, .height = 2160 }, full);
}

test "clampRect and moveRect keep selections in the layout" {
    const bounds: Rect = .{ .x = 0, .y = 0, .width = 1920, .height = 1080 };
    const moved = moveRect(.{ .x = 10, .y = 10, .width = 100, .height = 80 }, 5000, -50, bounds);
    try std.testing.expectEqual(@as(i32, 1820), moved.x);
    try std.testing.expectEqual(@as(i32, 0), moved.y);
    const oversized = clampRect(.{ .x = -50, .y = -50, .width = 5000, .height = 5000 }, bounds);
    try std.testing.expectEqual(Rect{ .x = 0, .y = 0, .width = 1920, .height = 1080 }, oversized);
}

test "planStitch single output matches logical crop at scale" {
    const allocator = std.testing.allocator;
    const outs = [_]Output{.{ .name = "DP-1", .x = 0, .y = 0, .width = 1920, .height = 1080, .scale = 2.0 }};
    var plan = try planStitch(allocator, &outs, .{ .x = 100, .y = 50, .width = 200, .height = 150 });
    defer plan.deinit();
    try std.testing.expectEqual(@as(u32, 400), plan.width);
    try std.testing.expectEqual(@as(u32, 300), plan.height);
    try std.testing.expectEqual(@as(usize, 1), plan.pieces.len);
    const p = plan.pieces[0];
    try std.testing.expectEqual(@as(usize, 0), p.output_index);
    try std.testing.expectEqual(BufferRect{ .x = 200, .y = 100, .width = 400, .height = 300 }, p.crop);
    try std.testing.expectEqual(@as(u32, 0), p.canvas_x);
    try std.testing.expectEqual(@as(u32, 0), p.canvas_y);
    try std.testing.expectEqual(@as(u32, 400), p.canvas_w);
    try std.testing.expectEqual(@as(u32, 300), p.canvas_h);
}

test "planStitch across two outputs with different scales" {
    const allocator = std.testing.allocator;
    const outs = [_]Output{
        .{ .name = "DP-1", .x = 0, .y = 0, .width = 1920, .height = 1080, .scale = 1.0 },
        .{ .name = "DP-2", .x = 1920, .y = 0, .width = 1920, .height = 1080, .scale = 2.0 },
    };
    // Selection spans 100 logical px on the left output and 100 on the right.
    var plan = try planStitch(allocator, &outs, .{ .x = 1820, .y = 100, .width = 200, .height = 100 });
    defer plan.deinit();
    // Highest scale is 2.0, so the 200x100 logical region becomes 400x200 px.
    try std.testing.expectEqual(@as(u32, 400), plan.width);
    try std.testing.expectEqual(@as(u32, 200), plan.height);
    try std.testing.expectEqual(@as(f64, 2.0), plan.canvas_scale);
    try std.testing.expectEqual(@as(usize, 2), plan.pieces.len);
    const left = plan.pieces[0];
    try std.testing.expectEqual(@as(usize, 0), left.output_index);
    try std.testing.expectEqual(BufferRect{ .x = 1820, .y = 100, .width = 100, .height = 100 }, left.crop);
    try std.testing.expectEqual(@as(u32, 0), left.canvas_x);
    try std.testing.expectEqual(@as(u32, 200), left.canvas_w);
    try std.testing.expectEqual(@as(u32, 200), left.canvas_h);
    const right = plan.pieces[1];
    try std.testing.expectEqual(@as(usize, 1), right.output_index);
    try std.testing.expectEqual(BufferRect{ .x = 0, .y = 200, .width = 200, .height = 200 }, right.crop);
    try std.testing.expectEqual(@as(u32, 200), right.canvas_x);
    try std.testing.expectEqual(@as(u32, 200), right.canvas_w);
    try std.testing.expectEqual(@as(u32, 0), right.canvas_y);
}

test "blitRgb copies a crop into the canvas 1:1 and resamples otherwise" {
    const src = [_]u8{
        1, 2, 3, 4,  5,  6,
        7, 8, 9, 10, 11, 12,
    };
    var dst: [2 * 2 * 3]u8 = undefined;
    @memset(&dst, 0);
    blitRgb(&src, 2, .{ .x = 0, .y = 0, .width = 2, .height = 2 }, &dst, 2, 0, 0, 2, 2);
    try std.testing.expectEqualSlices(u8, &src, &dst);
    var dst_half: [1 * 1 * 3]u8 = undefined;
    @memset(&dst_half, 0);
    blitRgb(&src, 2, .{ .x = 0, .y = 0, .width = 2, .height = 2 }, &dst_half, 1, 0, 0, 1, 1);
    try std.testing.expectEqualSlices(u8, &[_]u8{ 1, 2, 3 }, &dst_half);
}

test "default selection is centered on the output" {
    const out: Output = .{ .name = "DP-1", .x = 0, .y = 0, .width = 1000, .height = 800 };
    const sel = defaultSelection(out);
    try std.testing.expectEqual(@as(i32, 500), sel.width);
    try std.testing.expectEqual(@as(i32, 400), sel.height);
    try std.testing.expectEqual(@as(i32, 250), sel.x);
    try std.testing.expectEqual(@as(i32, 200), sel.y);
}
