//! Thin shell queries for window and pointer identity: `aqueousctl windows
//! --json` and `aqueousctl cursor --json`. Parsing and hit-testing are pure
//! and unit tested; the subprocess hand-off lives at the bottom.
const std = @import("std");
const gio = @import("gio2");
const glib = @import("glib2");

pub const Rect = struct { x: i64, y: i64, width: i64, height: i64 };

pub const Window = struct {
    id: []u8,
    title: []u8,
    app_id: []u8,
    /// Connector name of the output hosting the window's workspace.
    output: []u8,
    geometry: Rect,
    focused: bool,
    visible: bool,

    fn deinit(self: *Window, allocator: std.mem.Allocator) void {
        allocator.free(self.id);
        allocator.free(self.title);
        allocator.free(self.app_id);
        allocator.free(self.output);
    }
};

pub const WindowList = struct {
    allocator: std.mem.Allocator,
    items: []Window,

    pub fn deinit(self: *WindowList) void {
        for (self.items) |*item| item.deinit(self.allocator);
        self.allocator.free(self.items);
        self.* = undefined;
    }

    pub fn focused(self: *const WindowList) ?*const Window {
        for (self.items) |*item| {
            if (item.focused) return item;
        }
        return null;
    }

    /// Output connector name of the focused window, if known.
    pub fn focusedOutput(self: *const WindowList) ?[]const u8 {
        const window = self.focused() orelse return null;
        return if (window.output.len > 0) window.output else null;
    }

    /// Most specific (smallest) visible window containing the logical point.
    pub fn at(self: *const WindowList, x: i64, y: i64) ?*const Window {
        var best: ?*const Window = null;
        var best_area: i64 = std.math.maxInt(i64);
        for (self.items) |*item| {
            if (!item.visible) continue;
            if (x < item.geometry.x or y < item.geometry.y) continue;
            if (x >= item.geometry.x + item.geometry.width or y >= item.geometry.y + item.geometry.height) continue;
            const area = item.geometry.width * item.geometry.height;
            if (area < best_area) {
                best = item;
                best_area = area;
            }
        }
        return best;
    }
};

pub const Cursor = struct { x: i64, y: i64, output: ?[]u8 = null };

pub fn parseWindows(allocator: std.mem.Allocator, bytes: []const u8) !WindowList {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const parsed = std.json.parseFromSlice(std.json.Value, arena.allocator(), bytes, .{}) catch return error.InvalidWindows;
    if (parsed.value != .array) return error.InvalidWindows;
    const arr = parsed.value.array.items;
    var items = try allocator.alloc(Window, arr.len);
    var filled: usize = 0;
    errdefer {
        for (items[0..filled]) |*item| item.deinit(allocator);
        allocator.free(items);
    }
    for (arr) |entry| {
        if (entry != .object) return error.InvalidWindows;
        const obj = entry.object;
        const id_val = obj.get("id") orelse return error.InvalidWindows;
        if (id_val != .string or id_val.string.len == 0) return error.InvalidWindows;
        const geometry_val = obj.get("geometry") orelse return error.InvalidWindows;
        if (geometry_val != .object) return error.InvalidWindows;
        const geometry = try parseRect(geometry_val);
        var focused = false;
        var visible = true;
        if (obj.get("states")) |states| {
            if (states != .array) return error.InvalidWindows;
            var has_visible = false;
            for (states.array.items) |state| {
                if (state != .string) continue;
                if (std.mem.eql(u8, state.string, "focused")) focused = true;
                if (std.mem.eql(u8, state.string, "visible")) has_visible = true;
            }
            // Absent "visible" state on minimised/hidden entries; arrays with
            // other states only still represent a mapped window unless minimized.
            visible = has_visible or states.array.items.len == 0;
            for (states.array.items) |state| {
                if (state == .string and (std.mem.eql(u8, state.string, "minimized") or std.mem.eql(u8, state.string, "hidden"))) visible = false;
            }
        }
        const title = try optString(allocator, obj.get("title"));
        const app_id = try optString(allocator, obj.get("app_id"));
        const output = try optString(allocator, obj.get("output"));
        items[filled] = .{
            .id = try allocator.dupe(u8, id_val.string),
            .title = title,
            .app_id = app_id,
            .output = output,
            .geometry = geometry,
            .focused = focused,
            .visible = visible,
        };
        filled += 1;
    }
    return .{ .allocator = allocator, .items = items };
}

fn optString(allocator: std.mem.Allocator, value: ?std.json.Value) ![]u8 {
    if (value) |v| {
        if (v == .string) return allocator.dupe(u8, v.string);
    }
    return allocator.dupe(u8, "");
}

fn parseRect(value: std.json.Value) !Rect {
    if (value != .object) return error.InvalidWindows;
    const obj = value.object;
    const x = try intField(obj.get("x"));
    const y = try intField(obj.get("y"));
    const w = try intField(obj.get("width"));
    const h = try intField(obj.get("height"));
    if (w <= 0 or h <= 0) return error.InvalidWindows;
    return .{ .x = x, .y = y, .width = w, .height = h };
}

fn intField(value: ?std.json.Value) !i64 {
    const v = value orelse return error.InvalidWindows;
    if (v != .integer) return error.InvalidWindows;
    return v.integer;
}

pub fn parseCursor(allocator: std.mem.Allocator, bytes: []const u8) !Cursor {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const parsed = std.json.parseFromSlice(std.json.Value, arena.allocator(), bytes, .{}) catch return error.InvalidCursor;
    if (parsed.value != .object) return error.InvalidCursor;
    const obj = parsed.value.object;
    if (obj.get("ok")) |ok| if (ok == .bool and !ok.bool) return error.CursorUnavailable;
    var x: ?i64 = null;
    var y: ?i64 = null;
    if (obj.get("x")) |v| if (v == .integer) {
        x = v.integer;
    };
    if (obj.get("y")) |v| if (v == .integer) {
        y = v.integer;
    };
    if (obj.get("position")) |pos| {
        if (pos == .object) {
            if (pos.object.get("x")) |v| if (v == .integer) {
                x = v.integer;
            };
            if (pos.object.get("y")) |v| if (v == .integer) {
                y = v.integer;
            };
        }
    }
    if (x == null or y == null) return error.CursorPositionUnavailable;
    var output: ?[]u8 = null;
    if (obj.get("output")) |v| if (v == .string and v.string.len > 0) {
        output = try allocator.dupe(u8, v.string);
    };
    return .{ .x = x.?, .y = y.?, .output = output };
}

pub fn freeCursor(allocator: std.mem.Allocator, cursor: *Cursor) void {
    if (cursor.output) |out| allocator.free(out);
    cursor.output = null;
}

fn runCommand(allocator: std.mem.Allocator, argv: []const ?[*:0]const u8) ![]u8 {
    const process = gio.Subprocess.newv(@ptrCast(argv), .{ .stdout_pipe = true, .stderr_silence = true }, null) orelse return error.CommandUnavailable;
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

pub fn queryWindows(allocator: std.mem.Allocator) !WindowList {
    const argv = [_]?[*:0]const u8{ "aqueousctl", "windows", "--json", null };
    const bytes = try runCommand(allocator, &argv);
    defer allocator.free(bytes);
    return parseWindows(allocator, bytes);
}

/// Output connector name of the focused window, used as the default target
/// for fullscreen captures.
pub fn focusedWindowOutput(allocator: std.mem.Allocator) ![]u8 {
    var list = try queryWindows(allocator);
    defer list.deinit();
    const output = list.focusedOutput() orelse return error.NoFocusedWindowOutput;
    return allocator.dupe(u8, output);
}

pub fn activeWindow(allocator: std.mem.Allocator) !Window {
    var list = try queryWindows(allocator);
    defer list.deinit();
    const window = list.focused() orelse return error.NoFocusedWindow;
    return .{
        .id = try allocator.dupe(u8, window.id),
        .title = try allocator.dupe(u8, window.title),
        .app_id = try allocator.dupe(u8, window.app_id),
        .output = try allocator.dupe(u8, window.output),
        .geometry = window.geometry,
        .focused = true,
        .visible = true,
    };
}

pub fn queryCursor(allocator: std.mem.Allocator) !Cursor {
    const argv = [_]?[*:0]const u8{ "aqueousctl", "cursor", "--json", null };
    const bytes = try runCommand(allocator, &argv);
    defer allocator.free(bytes);
    return parseCursor(allocator, bytes);
}

/// Output connector containing the pointer, used when no window is focused.
pub fn pointerOutput(allocator: std.mem.Allocator) ![]u8 {
    var cursor = try queryCursor(allocator);
    defer freeCursor(allocator, &cursor);
    const output = cursor.output orelse return error.CursorOutputUnavailable;
    if (output.len == 0) return error.CursorOutputUnavailable;
    return allocator.dupe(u8, output);
}

pub fn windowUnderCursor(allocator: std.mem.Allocator) !Window {
    var cursor = try queryCursor(allocator);
    defer freeCursor(allocator, &cursor);
    var list = try queryWindows(allocator);
    defer list.deinit();
    const window = list.at(cursor.x, cursor.y) orelse return error.NoWindowUnderCursor;
    return .{
        .id = try allocator.dupe(u8, window.id),
        .title = try allocator.dupe(u8, window.title),
        .app_id = try allocator.dupe(u8, window.app_id),
        .output = try allocator.dupe(u8, window.output),
        .geometry = window.geometry,
        .focused = window.focused,
        .visible = true,
    };
}

test "windows JSON parses states, focus and hit-testing" {
    const allocator = std.testing.allocator;
    const json =
        \\[
        \\ {"id":"a","title":"Big","output":"DP-1","geometry":{"x":0,"y":0,"width":1920,"height":1080},"states":[]},
        \\ {"id":"b","title":"Editor","output":"DP-2","geometry":{"x":100,"y":100,"width":800,"height":600},"states":["focused","visible"]},
        \\ {"id":"c","title":"Hidden","geometry":{"x":100,"y":100,"width":100,"height":100},"states":["minimized"]}
        \\]
    ;
    var list = try parseWindows(allocator, json);
    defer list.deinit();
    try std.testing.expectEqual(@as(usize, 3), list.items.len);
    try std.testing.expectEqualStrings("b", list.focused().?.id);
    try std.testing.expectEqualStrings("DP-2", list.focused().?.output);
    try std.testing.expectEqualStrings("DP-2", list.focusedOutput().?);
    try std.testing.expectEqualStrings("a", list.at(10, 10).?.id);
    try std.testing.expectEqualStrings("DP-1", list.at(10, 10).?.output);
    try std.testing.expectEqualStrings("b", list.at(200, 200).?.id);
    // Missing output fields remain an empty connector name.
    try std.testing.expectEqualStrings("", list.items[2].output);
    // The minimized window is skipped even though its rect contains the point.
    try std.testing.expectEqualStrings("b", list.at(100, 100).?.id);
    try std.testing.expect(list.at(2500, 500) == null);
    try std.testing.expectError(error.InvalidWindows, parseWindows(allocator, "{}"));
}

test "focused output is null when the focused window has no connector" {
    const allocator = std.testing.allocator;
    const json =
        \\[
        \\ {"id":"a","title":"Big","geometry":{"x":0,"y":0,"width":10,"height":10},"states":["focused"]}
        \\]
    ;
    var list = try parseWindows(allocator, json);
    defer list.deinit();
    try std.testing.expect(list.focused() != null);
    try std.testing.expect(list.focusedOutput() == null);
}

test "cursor JSON accepts x/y at top level or nested position" {
    const allocator = std.testing.allocator;
    var flat = try parseCursor(allocator, "{\"ok\":true,\"x\":123,\"y\":456,\"output\":\"DP-2\"}");
    defer freeCursor(allocator, &flat);
    try std.testing.expectEqual(@as(i64, 123), flat.x);
    try std.testing.expectEqual(@as(i64, 456), flat.y);
    try std.testing.expectEqualStrings("DP-2", flat.output.?);
    var nested = try parseCursor(allocator, "{\"ok\":true,\"position\":{\"x\":-5,\"y\":7}}");
    defer freeCursor(allocator, &nested);
    try std.testing.expectEqual(@as(i64, -5), nested.x);
    try std.testing.expectEqual(@as(i64, 7), nested.y);
    // Older Aqueous responses without position fields, and v12 responses
    // from older compositors with null position fields, report the dedicated
    // error instead of guessing a coordinate.
    try std.testing.expectError(error.CursorPositionUnavailable, parseCursor(allocator, "{\"ok\":true,\"theme\":\"Vimix\",\"size\":24}"));
    try std.testing.expectError(error.CursorPositionUnavailable, parseCursor(allocator, "{\"ok\":true,\"theme\":\"Vimix\",\"size\":24,\"x\":null,\"y\":null,\"output\":null}"));
}
