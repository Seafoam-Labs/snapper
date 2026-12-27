//! Pure annotation document model: shapes in image-pixel coordinates, undo and
//! redo stacks, selection hit-testing and resize handles. No display or Cairo
//! dependency so it is unit tested headlessly.
const std = @import("std");

pub const Point = struct {
    x: f32,
    y: f32,

    pub fn distanceToSegment(self: Point, a: Point, b: Point) f32 {
        const dx = b.x - a.x;
        const dy = b.y - a.y;
        const len2 = dx * dx + dy * dy;
        if (len2 <= 1e-6) return @sqrt((self.x - a.x) * (self.x - a.x) + (self.y - a.y) * (self.y - a.y));
        const t = std.math.clamp(((self.x - a.x) * dx + (self.y - a.y) * dy) / len2, 0.0, 1.0);
        const px = a.x + t * dx;
        const py = a.y + t * dy;
        return @sqrt((self.x - px) * (self.x - px) + (self.y - py) * (self.y - py));
    }
};

pub const Rect = struct {
    x: f32,
    y: f32,
    width: f32,
    height: f32,

    pub fn normalized(self: Rect) Rect {
        var r = self;
        if (r.width < 0) {
            r.x += r.width;
            r.width = -r.width;
        }
        if (r.height < 0) {
            r.y += r.height;
            r.height = -r.height;
        }
        return r;
    }

    pub fn fromPoints(a: Point, b: Point) Rect {
        return .{
            .x = @min(a.x, b.x),
            .y = @min(a.y, b.y),
            .width = @abs(b.x - a.x),
            .height = @abs(b.y - a.y),
        };
    }

    pub fn right(self: Rect) f32 {
        return self.x + self.width;
    }
    pub fn bottom(self: Rect) f32 {
        return self.y + self.height;
    }
    pub fn center(self: Rect) Point {
        return .{ .x = self.x + self.width / 2, .y = self.y + self.height / 2 };
    }
    pub fn contains(self: Rect, p: Point) bool {
        return p.x >= self.x and p.y >= self.y and p.x <= self.right() and p.y <= self.bottom();
    }
    pub fn inflate(self: Rect, amount: f32) Rect {
        return .{ .x = self.x - amount, .y = self.y - amount, .width = self.width + amount * 2, .height = self.height + amount * 2 };
    }
    pub fn unite(a: Rect, b: Rect) Rect {
        const x = @min(a.x, b.x);
        const y = @min(a.y, b.y);
        return .{ .x = x, .y = y, .width = @max(a.right(), b.right()) - x, .height = @max(a.bottom(), b.bottom()) - y };
    }
    pub fn clampInside(self: Rect, bounds: Rect) Rect {
        const w = @min(self.width, bounds.width);
        const h = @min(self.height, bounds.height);
        return .{
            .x = std.math.clamp(self.x, bounds.x, bounds.right() - w),
            .y = std.math.clamp(self.y, bounds.y, bounds.bottom() - h),
            .width = w,
            .height = h,
        };
    }
};

pub const Color = struct {
    r: u8,
    g: u8,
    b: u8,
    a: f32 = 1.0,

    pub fn rgba(self: Color) [4]f64 {
        return .{
            @as(f64, @floatFromInt(self.r)) / 255.0,
            @as(f64, @floatFromInt(self.g)) / 255.0,
            @as(f64, @floatFromInt(self.b)) / 255.0,
            self.a,
        };
    }
};

pub const red = Color{ .r = 239, .g = 68, .b = 68 };
pub const yellow = Color{ .r = 250, .g = 204, .b = 21 };
pub const blue = Color{ .r = 59, .g = 130, .b = 246 };
pub const green = Color{ .r = 52, .g = 211, .b = 153 };
pub const white = Color{ .r = 255, .g = 255, .b = 255 };
pub const black = Color{ .r = 0, .g = 0, .b = 0 };

pub const palette = [_]Color{ red, yellow, blue, green, white, black };

pub const Handle = enum { nw, n, ne, e, se, s, sw, w, move };

pub const Style = struct {
    color: Color = red,
    width: f32 = 3,
};

pub const Stroke = struct {
    points: std.ArrayList(Point) = .empty,
    style: Style = .{},

    pub fn deinit(self: *Stroke, allocator: std.mem.Allocator) void {
        self.points.deinit(allocator);
    }
};

pub const Segment = struct {
    a: Point,
    b: Point,
    style: Style = .{},
};

pub const BoxShape = struct {
    rect: Rect,
    style: Style = .{},
};

pub const TextShape = struct {
    at: Point,
    text: [:0]u8,
    size: f32 = 22,
    color: Color = red,

    pub fn deinit(self: *TextShape, allocator: std.mem.Allocator) void {
        allocator.free(self.text);
    }
};

pub const BlurShape = struct {
    rect: Rect,
    block: u16 = 16,
};

pub const Shape = union(enum) {
    pen: Stroke,
    line: Segment,
    arrow: Segment,
    rect: BoxShape,
    ellipse: BoxShape,
    highlighter: Stroke,
    text: TextShape,
    blur: BlurShape,

    pub fn deinit(self: *Shape, allocator: std.mem.Allocator) void {
        switch (self.*) {
            .pen, .highlighter => |*s| s.deinit(allocator),
            .text => |*t| t.deinit(allocator),
            else => {},
        }
        self.* = undefined;
    }

    pub fn clone(self: Shape, allocator: std.mem.Allocator) !Shape {
        return switch (self) {
            .pen => |s| blk: {
                var copy: Stroke = .{ .style = s.style };
                copy.points = try s.points.clone(allocator);
                break :blk .{ .pen = copy };
            },
            .highlighter => |s| blk: {
                var copy: Stroke = .{ .style = s.style };
                copy.points = try s.points.clone(allocator);
                break :blk .{ .highlighter = copy };
            },
            .line => |s| .{ .line = s },
            .arrow => |s| .{ .arrow = s },
            .rect => |b| .{ .rect = b },
            .ellipse => |b| .{ .ellipse = b },
            .text => |t| .{ .text = .{ .at = t.at, .text = try allocator.dupeSentinel(u8, t.text, 0), .size = t.size, .color = t.color } },
            .blur => |b| .{ .blur = b },
        };
    }

    pub fn bounds(self: Shape) Rect {
        return switch (self) {
            .pen, .highlighter => |s| strokeBounds(s),
            .line, .arrow => |s| Rect.fromPoints(s.a, s.b),
            .rect, .ellipse => |b| b.rect.normalized(),
            .text => |t| .{ .x = t.at.x, .y = t.at.y, .width = @max(8.0, @as(f32, @floatFromInt(t.text.len)) * t.size * 0.6), .height = t.size * 1.25 },
            .blur => |b| b.rect.normalized(),
        };
    }

    pub fn translate(self: *Shape, dx: f32, dy: f32) void {
        switch (self.*) {
            .pen, .highlighter => |*s| {
                for (s.points.items) |*p| {
                    p.x += dx;
                    p.y += dy;
                }
            },
            .line, .arrow => |*s| {
                s.a.x += dx;
                s.a.y += dy;
                s.b.x += dx;
                s.b.y += dy;
            },
            .rect, .ellipse => |*b| {
                b.rect.x += dx;
                b.rect.y += dy;
            },
            .text => |*t| {
                t.at.x += dx;
                t.at.y += dy;
            },
            .blur => |*b| {
                b.rect.x += dx;
                b.rect.y += dy;
            },
        }
    }

    pub fn hitTest(self: Shape, p: Point, tolerance: f32) bool {
        switch (self) {
            .pen, .highlighter => |s| {
                const tol = tolerance + s.style.width / 2;
                if (s.points.items.len == 0) return false;
                if (s.points.items.len == 1) {
                    const q = s.points.items[0];
                    return @sqrt((p.x - q.x) * (p.x - q.x) + (p.y - q.y) * (p.y - q.y)) <= tol;
                }
                var i: usize = 1;
                while (i < s.points.items.len) : (i += 1) {
                    if (p.distanceToSegment(s.points.items[i - 1], s.points.items[i]) <= tol) return true;
                }
                return false;
            },
            .line, .arrow => |s| {
                if (p.distanceToSegment(s.a, s.b) <= tolerance + s.style.width / 2) return true;
                return false;
            },
            .rect, .ellipse => |b| return b.rect.normalized().inflate(tolerance).contains(p),
            .text => return (self.bounds()).inflate(tolerance).contains(p),
            .blur => |b| return b.rect.normalized().contains(p),
        }
    }

    /// Rescales the shape geometry from `old` bounds to `new` bounds.
    pub fn setBounds(self: *Shape, old: Rect, new: Rect) void {
        const sx = if (old.width > 1e-4) new.width / old.width else 1;
        const sy = if (old.height > 1e-4) new.height / old.height else 1;
        const map = struct {
            fn f(p: *Point, from: Rect, to: Rect, fx: f32, fy: f32) void {
                p.x = to.x + (p.x - from.x) * fx;
                p.y = to.y + (p.y - from.y) * fy;
            }
        }.f;
        switch (self.*) {
            .pen, .highlighter => |*s| for (s.points.items) |*p| map(p, old, new, sx, sy),
            .line, .arrow => |*s| {
                map(&s.a, old, new, sx, sy);
                map(&s.b, old, new, sx, sy);
            },
            .rect, .ellipse => |*b| b.rect = new,
            .text => |*t| {
                t.at.x = new.x + (t.at.x - old.x) * sx;
                t.at.y = new.y + (t.at.y - old.y) * sy;
                t.size = @max(6.0, t.size * @sqrt(@max(0.05, sx * sy)));
            },
            .blur => |*b| b.rect = new,
        }
    }

    pub fn style(self: Shape) ?Style {
        return switch (self) {
            .pen, .line, .arrow, .rect, .ellipse, .highlighter => |s| s.style,
            else => null,
        };
    }

    pub fn setStyle(self: *Shape, new_style: Style) void {
        switch (self.*) {
            .pen, .line, .arrow, .rect, .ellipse, .highlighter => |*s| s.style = new_style,
            .text => |*t| t.color = new_style.color,
            .blur => {},
        }
    }
};

pub fn strokeBounds(s: Stroke) Rect {
    if (s.points.items.len == 0) return .{ .x = 0, .y = 0, .width = 0, .height = 0 };
    var min_x: f32 = std.math.inf(f32);
    var min_y: f32 = std.math.inf(f32);
    var max_x: f32 = -std.math.inf(f32);
    var max_y: f32 = -std.math.inf(f32);
    for (s.points.items) |p| {
        min_x = @min(min_x, p.x);
        min_y = @min(min_y, p.y);
        max_x = @max(max_x, p.x);
        max_y = @max(max_y, p.y);
    }
    const half = s.style.width / 2;
    return .{ .x = min_x - half, .y = min_y - half, .width = (max_x - min_x) + half * 2, .height = (max_y - min_y) + half * 2 };
}

pub const max_shapes = 512;

pub const Document = struct {
    allocator: std.mem.Allocator,
    shapes: std.ArrayList(Shape) = .empty,
    redo: std.ArrayList(Shape) = .empty,
    selected: ?usize = null,

    pub fn init(allocator: std.mem.Allocator) Document {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *Document) void {
        for (self.shapes.items) |*s| s.deinit(self.allocator);
        self.shapes.deinit(self.allocator);
        for (self.redo.items) |*s| s.deinit(self.allocator);
        self.redo.deinit(self.allocator);
        self.* = undefined;
    }

    pub fn add(self: *Document, shape: Shape) !void {
        if (self.shapes.items.len >= max_shapes) return error.TooManyShapes;
        for (self.redo.items) |*s| s.deinit(self.allocator);
        self.redo.clearRetainingCapacity();
        try self.shapes.append(self.allocator, shape);
        self.selected = self.shapes.items.len - 1;
    }

    pub fn undo(self: *Document) bool {
        const shape = self.shapes.pop() orelse return false;
        self.redo.append(self.allocator, shape) catch {
            var s = shape;
            s.deinit(self.allocator);
            self.selected = if (self.shapes.items.len > 0) self.shapes.items.len - 1 else null;
            return false;
        };
        self.selected = if (self.shapes.items.len > 0) self.shapes.items.len - 1 else null;
        return true;
    }

    pub fn redoShape(self: *Document) bool {
        if (self.shapes.items.len >= max_shapes) return false;
        const shape = self.redo.pop() orelse return false;
        self.shapes.append(self.allocator, shape) catch {
            var s = shape;
            s.deinit(self.allocator);
            return false;
        };
        self.selected = self.shapes.items.len - 1;
        return true;
    }

    pub fn removeSelected(self: *Document) bool {
        const idx = self.selected orelse return false;
        if (idx >= self.shapes.items.len) return false;
        var removed = self.shapes.orderedRemove(idx);
        removed.deinit(self.allocator);
        self.selected = if (self.shapes.items.len == 0) null else @min(idx, self.shapes.items.len - 1);
        return true;
    }

    pub fn clear(self: *Document) void {
        for (self.shapes.items) |*s| s.deinit(self.allocator);
        self.shapes.clearRetainingCapacity();
        for (self.redo.items) |*s| s.deinit(self.allocator);
        self.redo.clearRetainingCapacity();
        self.selected = null;
    }

    /// Topmost shape under the point, if any.
    pub fn hitTest(self: *const Document, p: Point, tolerance: f32) ?usize {
        var i = self.shapes.items.len;
        while (i > 0) {
            i -= 1;
            if (self.shapes.items[i].hitTest(p, tolerance)) return i;
        }
        return null;
    }

    pub fn selectedShape(self: *Document) ?*Shape {
        const idx = self.selected orelse return null;
        if (idx >= self.shapes.items.len) return null;
        return &self.shapes.items[idx];
    }
};

pub fn handleAt(rect_in: Rect, p: Point, radius: f32) ?Handle {
    const r = rect_in.normalized();
    const corners = [_]struct { h: Handle, pt: Point }{
        .{ .h = .nw, .pt = .{ .x = r.x, .y = r.y } },
        .{ .h = .ne, .pt = .{ .x = r.right(), .y = r.y } },
        .{ .h = .se, .pt = .{ .x = r.right(), .y = r.bottom() } },
        .{ .h = .sw, .pt = .{ .x = r.x, .y = r.bottom() } },
    };
    for (corners) |c| {
        const d = @sqrt((p.x - c.pt.x) * (p.x - c.pt.x) + (p.y - c.pt.y) * (p.y - c.pt.y));
        if (d <= radius) return c.h;
    }
    const edges = [_]struct { h: Handle, pt: Point }{
        .{ .h = .n, .pt = .{ .x = r.x + r.width / 2, .y = r.y } },
        .{ .h = .e, .pt = .{ .x = r.right(), .y = r.y + r.height / 2 } },
        .{ .h = .s, .pt = .{ .x = r.x + r.width / 2, .y = r.bottom() } },
        .{ .h = .w, .pt = .{ .x = r.x, .y = r.y + r.height / 2 } },
    };
    for (edges) |e| {
        const d = @sqrt((p.x - e.pt.x) * (p.x - e.pt.x) + (p.y - e.pt.y) * (p.y - e.pt.y));
        if (d <= radius) return e.h;
    }
    if (r.contains(p)) return .move;
    return null;
}

pub fn resizeRect(rect_in: Rect, handle: Handle, p: Point) Rect {
    var r = rect_in.normalized();
    const left = r.x;
    const top = r.y;
    const right = r.right();
    const bottom = r.bottom();
    switch (handle) {
        .nw => {
            r.x = p.x;
            r.y = p.y;
            r.width = right - p.x;
            r.height = bottom - p.y;
        },
        .n => {
            r.y = p.y;
            r.height = bottom - p.y;
        },
        .ne => {
            r.y = p.y;
            r.width = p.x - left;
            r.height = bottom - p.y;
        },
        .e => r.width = p.x - left,
        .se => {
            r.width = p.x - left;
            r.height = p.y - top;
        },
        .s => r.height = p.y - top,
        .sw => {
            r.x = p.x;
            r.width = right - p.x;
            r.height = p.y - top;
        },
        .w => {
            r.x = p.x;
            r.width = right - p.x;
        },
        .move => {},
    }
    return r.normalized();
}

test "handle hit-testing finds corners, edges and interior" {
    const r = Rect{ .x = 10, .y = 20, .width = 100, .height = 60 };
    try std.testing.expectEqual(Handle.nw, handleAt(r, .{ .x = 12, .y = 22 }, 8).?);
    try std.testing.expectEqual(Handle.se, handleAt(r, .{ .x = 109, .y = 79 }, 8).?);
    try std.testing.expectEqual(Handle.n, handleAt(r, .{ .x = 60, .y = 21 }, 8).?);
    try std.testing.expectEqual(Handle.e, handleAt(r, .{ .x = 109, .y = 50 }, 8).?);
    try std.testing.expectEqual(Handle.move, handleAt(r, .{ .x = 50, .y = 50 }, 8).?);
    try std.testing.expect(handleAt(r, .{ .x = 200, .y = 200 }, 8) == null);
}

test "resizeRect adjusts edges and normalizes crossings" {
    const r = Rect{ .x = 10, .y = 20, .width = 100, .height = 60 };
    const se = resizeRect(r, .se, .{ .x = 160, .y = 100 });
    try std.testing.expectEqual(@as(f32, 150), se.width);
    try std.testing.expectEqual(@as(f32, 80), se.height);
    const nw = resizeRect(r, .nw, .{ .x = 130, .y = 90 });
    try std.testing.expectEqual(@as(f32, 110), nw.x);
    try std.testing.expectEqual(@as(f32, 80), nw.y);
    try std.testing.expectEqual(@as(f32, 20), nw.width);
    try std.testing.expectEqual(@as(f32, 10), nw.height);
    const w = resizeRect(r, .w, .{ .x = 50, .y = 0 });
    try std.testing.expectEqual(@as(f32, 50), w.x);
    try std.testing.expectEqual(@as(f32, 60), w.width);
}

test "document undo and redo invariants" {
    const allocator = std.testing.allocator;
    var doc = Document.init(allocator);
    defer doc.deinit();
    try doc.add(.{ .line = .{ .a = .{ .x = 0, .y = 0 }, .b = .{ .x = 10, .y = 10 } } });
    try doc.add(.{ .rect = .{ .rect = .{ .x = 5, .y = 5, .width = 20, .height = 20 } } });
    try std.testing.expectEqual(@as(usize, 2), doc.shapes.items.len);
    try std.testing.expectEqual(@as(?usize, 1), doc.selected);
    try std.testing.expect(doc.undo());
    try std.testing.expectEqual(@as(usize, 1), doc.shapes.items.len);
    try std.testing.expectEqual(@as(usize, 1), doc.redo.items.len);
    // Adding a new shape after undo clears the redo stack.
    try doc.add(.{ .blur = .{ .rect = .{ .x = 0, .y = 0, .width = 4, .height = 4 } } });
    try std.testing.expectEqual(@as(usize, 0), doc.redo.items.len);
    try std.testing.expect(!doc.redoShape());
    try std.testing.expect(doc.undo());
    try std.testing.expect(doc.redoShape());
    try std.testing.expectEqual(@as(usize, 2), doc.shapes.items.len);
    try std.testing.expectEqual(@as(usize, 0), doc.redo.items.len);
    try std.testing.expect(doc.removeSelected());
    try std.testing.expectEqual(@as(usize, 1), doc.shapes.items.len);
}

test "shape hit-testing prefers the topmost shape and handles transforms" {
    const allocator = std.testing.allocator;
    var doc = Document.init(allocator);
    defer doc.deinit();
    var pen: Stroke = .{ .style = .{ .width = 4 } };
    try pen.points.appendSlice(allocator, &.{ .{ .x = 0, .y = 0 }, .{ .x = 50, .y = 0 } });
    try doc.add(.{ .pen = pen });
    try doc.add(.{ .rect = .{ .rect = .{ .x = 10, .y = -10, .width = 20, .height = 20 } } });
    try std.testing.expectEqual(@as(?usize, 1), doc.hitTest(.{ .x = 15, .y = 0 }, 2));
    try std.testing.expectEqual(@as(?usize, 0), doc.hitTest(.{ .x = 45, .y = 2 }, 4));
    try std.testing.expect(doc.hitTest(.{ .x = 200, .y = 200 }, 2) == null);

    var shape = doc.shapes.items[0];
    const before = shape.bounds();
    shape.setBounds(before, .{ .x = 0, .y = 0, .width = 100, .height = 100 });
    const expected_x = 0.0 + (50.0 - before.x) * (100.0 / before.width);
    try std.testing.expectApproxEqAbs(@as(f32, @floatCast(expected_x)), shape.pen.points.items[1].x, 0.01);
    const expected_x0 = 0.0 + (0.0 - before.x) * (100.0 / before.width);
    shape.translate(5, 7);
    try std.testing.expectApproxEqAbs(@as(f32, @floatCast(expected_x0 + 5.0)), shape.pen.points.items[0].x, 0.01);
}

test "stroke bounds and text cloning" {
    const allocator = std.testing.allocator;
    var s: Stroke = .{ .style = .{ .width = 2 } };
    defer s.deinit(allocator);
    try s.points.appendSlice(allocator, &.{ .{ .x = 1, .y = 2 }, .{ .x = 5, .y = 8 } });
    const b = strokeBounds(s);
    try std.testing.expectEqual(@as(f32, 0), b.x);
    try std.testing.expectEqual(@as(f32, 1), b.y);
    try std.testing.expectEqual(@as(f32, 6), b.width);
    try std.testing.expectEqual(@as(f32, 8), b.height);

    var t: Shape = .{ .text = .{ .at = .{ .x = 3, .y = 4 }, .text = try allocator.dupeSentinel(u8, "hi", 0) } };
    defer t.deinit(allocator);
    var cloned = try t.clone(allocator);
    defer cloned.deinit(allocator);
    try std.testing.expectEqualStrings("hi", cloned.text.text);
    try std.testing.expect(cloned.text.text.ptr != t.text.text.ptr);
}
