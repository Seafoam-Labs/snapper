//! Reads the compositor output layout from `aqueousctl outputs --json` (or
//! falls back to GDK monitors) and converts it to logical-coordinate records
//! for the selector geometry.
const std = @import("std");
const gio = @import("gio2");
const glib = @import("glib2");
const gtk = @import("gtk4");
const gdk = @import("gdk4");
const gobject = @import("gobject2");
const geometry = @import("geometry.zig");

pub const Error = error{ InvalidOutputs, NoOutputs };

fn transformValue(text: []const u8) ?u32 {
    if (std.mem.eql(u8, text, "normal")) return 0;
    if (std.mem.eql(u8, text, "90")) return 1;
    if (std.mem.eql(u8, text, "180")) return 2;
    if (std.mem.eql(u8, text, "270")) return 3;
    if (std.mem.eql(u8, text, "flipped")) return 4;
    if (std.mem.eql(u8, text, "flipped-90")) return 5;
    if (std.mem.eql(u8, text, "flipped-180")) return 6;
    if (std.mem.eql(u8, text, "flipped-270")) return 7;
    return null;
}

/// Pure JSON parser for `aqueousctl outputs --json`. Logical size is derived
/// from the current mode (physical pixels), scale and transform (odd transforms
/// swap width and height after rotation).
pub fn parse(allocator: std.mem.Allocator, bytes: []const u8) ![]geometry.Output {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const parsed = std.json.parseFromSlice(std.json.Value, arena.allocator(), bytes, .{}) catch return error.InvalidOutputs;
    if (parsed.value != .array) return error.InvalidOutputs;
    const arr = parsed.value.array.items;
    var list: std.ArrayList(geometry.Output) = .empty;
    errdefer {
        for (list.items) |o| allocator.free(o.name);
        list.deinit(allocator);
    }
    for (arr) |entry| {
        if (entry != .object) continue;
        const obj = entry.object;
        const name_val = obj.get("name") orelse continue;
        if (name_val != .string or name_val.string.len == 0) continue;
        if (obj.get("enabled")) |enabled| {
            if (enabled == .bool and !enabled.bool) continue;
        }
        var scale: f64 = 1.0;
        if (obj.get("scale")) |v| {
            if (v == .float) scale = v.float else if (v == .integer) scale = @floatFromInt(v.integer);
            if (scale <= 0) scale = 1.0;
        }
        var transform: u32 = 0;
        if (obj.get("transform")) |v| {
            if (v == .string) transform = transformValue(v.string) orelse 0;
        }
        var x: i32 = 0;
        var y: i32 = 0;
        if (obj.get("position")) |pos| {
            if (pos == .object) {
                if (pos.object.get("x")) |v| if (v == .integer) {
                    x = std.math.cast(i32, v.integer) orelse 0;
                };
                if (pos.object.get("y")) |v| if (v == .integer) {
                    y = std.math.cast(i32, v.integer) orelse 0;
                };
            }
        }
        var mode_w: i64 = 0;
        var mode_h: i64 = 0;
        if (obj.get("modes")) |modes| {
            if (modes == .array) {
                for (modes.array.items) |mode| {
                    if (mode != .object) continue;
                    const current = mode.object.get("current") orelse continue;
                    if (current != .bool or !current.bool) continue;
                    if (mode.object.get("width")) |v| if (v == .integer) {
                        mode_w = v.integer;
                    };
                    if (mode.object.get("height")) |v| if (v == .integer) {
                        mode_h = v.integer;
                    };
                    break;
                }
            }
        }
        if (mode_w <= 0 or mode_h <= 0) continue;
        const swapped = transform & 1 != 0;
        const logical_w_px = if (swapped) mode_h else mode_w;
        const logical_h_px = if (swapped) mode_w else mode_h;
        const width: i32 = @intFromFloat(@round(@as(f64, @floatFromInt(logical_w_px)) / scale));
        const height: i32 = @intFromFloat(@round(@as(f64, @floatFromInt(logical_h_px)) / scale));
        if (width <= 0 or height <= 0) continue;
        try list.append(allocator, .{
            .name = try allocator.dupe(u8, name_val.string),
            .x = x,
            .y = y,
            .width = width,
            .height = height,
            .scale = scale,
            .transform = transform,
        });
    }
    if (list.items.len == 0) return error.NoOutputs;
    return list.toOwnedSlice(allocator);
}

pub fn freeOutputs(allocator: std.mem.Allocator, outputs: []geometry.Output) void {
    for (outputs) |o| allocator.free(o.name);
    allocator.free(outputs);
}

fn runCtl(allocator: std.mem.Allocator) ![]u8 {
    const argv = [_]?[*:0]const u8{ "aqueousctl", "outputs", "--json", null };
    const process = gio.Subprocess.newv(@ptrCast(&argv), .{ .stdout_pipe = true, .stderr_silence = true }, null) orelse return error.CommandUnavailable;
    defer process.unref();
    var out: [*:0]u8 = undefined;
    var err: ?*glib.Error = null;
    if (gio.Subprocess.communicateUtf8(process, null, null, &out, null, &err) == 0) {
        if (err) |e| e.free();
        return error.CommandUnavailable;
    }
    defer glib.free(out);
    if (process.getSuccessful() == 0) return error.CommandFailed;
    return allocator.dupe(u8, std.mem.span(out));
}

/// Queries the compositor; when `aqueousctl` is unavailable or fails, falls
/// back to GDK's monitor list so the selector still works.
pub fn query(allocator: std.mem.Allocator, display: *gdk.Display) ![]geometry.Output {
    if (runCtl(allocator)) |bytes| {
        defer allocator.free(bytes);
        if (parse(allocator, bytes)) |outs| {
            if (outs.len > 0) return outs;
        } else |_| {}
    } else |_| {}
    return fromMonitors(allocator, display);
}

fn fromMonitors(allocator: std.mem.Allocator, display: *gdk.Display) ![]geometry.Output {
    const model = display.getMonitors();
    const count: usize = @intCast(gio.ListModel.getNItems(model));
    var list: std.ArrayList(geometry.Output) = .empty;
    errdefer {
        for (list.items) |o| allocator.free(o.name);
        list.deinit(allocator);
    }
    var i: usize = 0;
    while (i < count) : (i += 1) {
        const raw = gio.ListModel.getItem(model, @intCast(i)) orelse continue;
        const monitor: *gdk.Monitor = @ptrCast(@alignCast(raw));
        defer monitor.unref();
        var rect: gdk.Rectangle = undefined;
        monitor.getGeometry(&rect);
        if (rect.f_width <= 0 or rect.f_height <= 0) continue;
        const scale: f64 = @floatFromInt(@max(1, monitor.getScaleFactor()));
        const name = if (monitor.getConnector()) |conn| try allocator.dupe(u8, std.mem.span(conn)) else try std.fmt.allocPrint(allocator, "output-{d}", .{i});
        try list.append(allocator, .{
            .name = name,
            .x = rect.f_x,
            .y = rect.f_y,
            .width = rect.f_width,
            .height = rect.f_height,
            .scale = scale,
            .transform = 0,
        });
    }
    if (list.items.len == 0) return error.NoOutputs;
    return list.toOwnedSlice(allocator);
}

test "outputs JSON parses logical geometry, scale and transform" {
    const allocator = std.testing.allocator;
    const json =
        \\[
        \\ {"name":"DP-2","enabled":true,"position":{"x":0,"y":0},"transform":"normal","scale":1.0,
        \\  "modes":[{"width":7680,"height":2160,"current":true}]},
        \\ {"name":"DP-1","enabled":true,"position":{"x":-1920,"y":0},"transform":"90","scale":2.0,
        \\  "modes":[{"width":3840,"height":2160,"current":true}]},
        \\ {"name":"DP-3","enabled":false,"position":{"x":0,"y":0},"transform":"normal","scale":1.0,
        \\  "modes":[{"width":1920,"height":1080,"current":true}]}
        \\]
    ;
    const outs = try parse(allocator, json);
    defer freeOutputs(allocator, outs);
    try std.testing.expectEqual(@as(usize, 2), outs.len);
    try std.testing.expectEqualStrings("DP-2", outs[0].name);
    try std.testing.expectEqual(@as(i32, 7680), outs[0].width);
    try std.testing.expectEqual(@as(i32, 2160), outs[0].height);
    // 90° rotated 3840x2160 mode at scale 2 is 1080x1920 logical.
    try std.testing.expectEqualStrings("DP-1", outs[1].name);
    try std.testing.expectEqual(@as(i32, -1920), outs[1].x);
    try std.testing.expectEqual(@as(i32, 1080), outs[1].width);
    try std.testing.expectEqual(@as(i32, 1920), outs[1].height);
    try std.testing.expectEqual(@as(u32, 1), outs[1].transform);
    try std.testing.expectError(error.InvalidOutputs, parse(allocator, "{}"));
    try std.testing.expectError(error.NoOutputs, parse(allocator, "[]"));
}

test "unknown transform names fall back to normal" {
    const allocator = std.testing.allocator;
    const json =
        \\[{"name":"HDMI-A-1","position":{"x":0,"y":0},"transform":"weird","scale":1.5,
        \\ "modes":[{"width":3000,"height":1500,"current":true}]}]
    ;
    const outs = try parse(allocator, json);
    defer freeOutputs(allocator, outs);
    try std.testing.expectEqual(@as(i32, 2000), outs[0].width);
    try std.testing.expectEqual(@as(i32, 1000), outs[0].height);
    try std.testing.expectEqual(@as(u32, 0), outs[0].transform);
}
