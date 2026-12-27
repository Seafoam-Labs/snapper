//! Snapper configuration: `$XDG_CONFIG_HOME/snapper/config.json` (default
//! `~/.config/snapper/config.json`), written atomically through GIO. Pure JSON
//! and template expansion are unit tested headlessly.
const std = @import("std");
const glib = @import("glib2");
const gio = @import("gio2");

pub const Action = enum { copy, save, preview };

pub const Region = struct { x: i32, y: i32, width: i32, height: i32 };

pub const default_template = "Screenshot-{timestamp}";

pub const Config = struct {
    default_action: Action = .copy,
    save_dir: ?[]u8 = null,
    filename_template: []u8,
    keep_hdr: bool = false,
    include_cursor: bool = false,
    delay_secs: u32 = 0,
    notify: bool = true,
    remember_region: bool = false,
    remembered_region: ?Region = null,

    pub fn init(allocator: std.mem.Allocator) !Config {
        return .{ .filename_template = try allocator.dupe(u8, default_template) };
    }

    pub fn deinit(self: *Config, allocator: std.mem.Allocator) void {
        if (self.save_dir) |dir| allocator.free(dir);
        allocator.free(self.filename_template);
        self.* = undefined;
    }

    pub fn validate(self: *const Config) !void {
        if (self.delay_secs > 3600) return error.InvalidDelay;
        try validateTemplate(self.filename_template);
        if (self.save_dir) |dir| {
            if (dir.len == 0 or dir.len > 1024 or std.mem.indexOfScalar(u8, dir, 0) != null) return error.InvalidSaveDir;
        }
        if (self.remembered_region) |r| {
            if (r.width <= 0 or r.height <= 0) return error.InvalidRegion;
        }
    }

    pub fn setSaveDir(self: *Config, allocator: std.mem.Allocator, dir: ?[]const u8) !void {
        const copy: ?[]u8 = if (dir) |d| try allocator.dupe(u8, d) else null;
        if (self.save_dir) |old| allocator.free(old);
        self.save_dir = copy;
    }

    pub fn setTemplate(self: *Config, allocator: std.mem.Allocator, template: []const u8) !void {
        try validateTemplate(template);
        const copy = try allocator.dupe(u8, template);
        allocator.free(self.filename_template);
        self.filename_template = copy;
    }
};

pub fn validateTemplate(template: []const u8) !void {
    if (template.len == 0 or template.len > 128) return error.InvalidTemplate;
    for (template) |ch| {
        if (ch == '/' or ch == '\\' or ch == 0 or ch < 0x20) return error.InvalidTemplate;
    }
}

pub fn configDir(allocator: std.mem.Allocator) ![:0]const u8 {
    if (glib.getenv("XDG_CONFIG_HOME")) |base| {
        const slice = std.mem.span(base);
        if (slice.len > 0) return std.fmt.allocPrintSentinel(allocator, "{s}/snapper", .{slice}, 0);
    }
    const home = std.mem.span(glib.getHomeDir());
    return std.fmt.allocPrintSentinel(allocator, "{s}/.config/snapper", .{home}, 0);
}

pub fn configPath(allocator: std.mem.Allocator) ![:0]const u8 {
    const dir = try configDir(allocator);
    defer allocator.free(dir);
    return std.fmt.allocPrintSentinel(allocator, "{s}/config.json", .{dir}, 0);
}

extern fn g_file_get_contents(filename: [*:0]const u8, contents: *?[*]u8, length: *usize, err: ?*?*glib.Error) c_int;

fn readFileAlloc(allocator: std.mem.Allocator, path: [:0]const u8, max: usize) ![]u8 {
    var contents: ?[*]u8 = null;
    var length: usize = 0;
    var err: ?*glib.Error = null;
    if (g_file_get_contents(path.ptr, &contents, &length, &err) == 0) {
        if (err) |e| {
            const not_found = e.matches(glib.fileErrorQuark(), @backingInt(glib.FileError.noent)) != 0;
            e.free();
            if (not_found) return error.FileNotFound;
        }
        return error.ConfigUnreadable;
    }
    defer if (contents) |p| glib.free(p);
    if (length > max) return error.ConfigTooLarge;
    const data = contents orelse return allocator.alloc(u8, 0);
    return allocator.dupe(u8, data[0..length]);
}

/// Parses config JSON; missing optional keys take defaults. A malformed or
/// out-of-range document returns an error so callers keep defaults rather
/// than partially applying a corrupt file.
pub fn parse(allocator: std.mem.Allocator, bytes: []const u8) !Config {
    var cfg = try Config.init(allocator);
    errdefer cfg.deinit(allocator);
    const parsed = std.json.parseFromSlice(std.json.Value, allocator, bytes, .{}) catch return error.InvalidConfig;
    defer parsed.deinit();
    const root = parsed.value;
    if (root != .object) return error.InvalidConfig;
    if (root.object.get("default_action")) |value| {
        if (value != .string) return error.InvalidConfig;
        cfg.default_action = std.meta.stringToEnum(Action, value.string) orelse return error.InvalidConfig;
    }
    if (root.object.get("save_dir")) |value| {
        switch (value) {
            .null => {},
            .string => |s| {
                if (s.len == 0) return error.InvalidConfig;
                cfg.save_dir = try allocator.dupe(u8, s);
            },
            else => return error.InvalidConfig,
        }
    }
    if (root.object.get("filename_template")) |value| {
        if (value != .string) return error.InvalidConfig;
        validateTemplate(value.string) catch return error.InvalidConfig;
        const copy = try allocator.dupe(u8, value.string);
        allocator.free(cfg.filename_template);
        cfg.filename_template = copy;
    }
    if (root.object.get("keep_hdr")) |value| cfg.keep_hdr = try readBool(value);
    if (root.object.get("include_cursor")) |value| cfg.include_cursor = try readBool(value);
    if (root.object.get("notify")) |value| cfg.notify = try readBool(value);
    if (root.object.get("remember_region")) |value| cfg.remember_region = try readBool(value);
    if (root.object.get("delay_secs")) |value| {
        if (value != .integer or value.integer < 0 or value.integer > 3600) return error.InvalidConfig;
        cfg.delay_secs = @intCast(value.integer);
    }
    if (root.object.get("remembered_region")) |value| {
        switch (value) {
            .null => {},
            .object => |obj| {
                const x = try readInt(obj.get("x"));
                const y = try readInt(obj.get("y"));
                const w = try readInt(obj.get("width"));
                const h = try readInt(obj.get("height"));
                if (w <= 0 or h <= 0) return error.InvalidConfig;
                cfg.remembered_region = .{ .x = x, .y = y, .width = w, .height = h };
            },
            else => return error.InvalidConfig,
        }
    }
    try cfg.validate();
    return cfg;
}

fn readBool(value: std.json.Value) !bool {
    return switch (value) {
        .bool => |b| b,
        else => error.InvalidConfig,
    };
}

fn readInt(value: ?std.json.Value) !i32 {
    const v = value orelse return error.InvalidConfig;
    if (v != .integer) return error.InvalidConfig;
    return std.math.cast(i32, v.integer) orelse error.InvalidConfig;
}

fn toJson(allocator: std.mem.Allocator, cfg: *const Config) ![]u8 {
    const View = struct {
        default_action: []const u8,
        save_dir: ?[]const u8,
        filename_template: []const u8,
        keep_hdr: bool,
        include_cursor: bool,
        delay_secs: u32,
        notify: bool,
        remember_region: bool,
        remembered_region: ?Region,
    };
    const view: View = .{
        .default_action = @tagName(cfg.default_action),
        .save_dir = cfg.save_dir,
        .filename_template = cfg.filename_template,
        .keep_hdr = cfg.keep_hdr,
        .include_cursor = cfg.include_cursor,
        .delay_secs = cfg.delay_secs,
        .notify = cfg.notify,
        .remember_region = cfg.remember_region,
        .remembered_region = cfg.remembered_region,
    };
    const body = try std.json.Stringify.valueAlloc(allocator, view, .{ .whitespace = .indent_2 });
    defer allocator.free(body);
    return std.fmt.allocPrint(allocator, "{s}\n", .{body});
}

pub fn load(allocator: std.mem.Allocator, path: ?[:0]const u8) !Config {
    const resolved = if (path) |p| try allocator.dupeSentinel(u8, p, 0) else try configPath(allocator);
    defer allocator.free(resolved);
    const bytes = readFileAlloc(allocator, resolved, 256 * 1024) catch |err| switch (err) {
        error.FileNotFound => return Config.init(allocator),
        else => return err,
    };
    defer allocator.free(bytes);
    return parse(allocator, bytes);
}

pub fn save(allocator: std.mem.Allocator, cfg: *const Config, path: ?[:0]const u8) !void {
    try cfg.validate();
    const resolved = if (path) |p| try allocator.dupeSentinel(u8, p, 0) else try configPath(allocator);
    defer allocator.free(resolved);
    if (std.fs.path.dirname(resolved)) |dir| {
        const dir_z = try allocator.dupeSentinel(u8, dir, 0);
        defer allocator.free(dir_z);
        if (glib.mkdirWithParents(dir_z.ptr, 0o700) != 0) return error.CreateDirectoryFailed;
    }
    const body = try toJson(allocator, cfg);
    defer allocator.free(body);
    const file = gio.File.newForPath(resolved.ptr);
    defer file.unref();
    var err: ?*glib.Error = null;
    const ok = file.replaceContents(body.ptr, body.len, null, 0, .{ .private = true, .replace_destination = true }, null, null, &err);
    if (err) |e| e.free();
    if (ok == 0) return error.SaveFailed;
}

/// Expands `{timestamp}`, `{date}`, `{time}` and `{n}` in a filename stem.
/// The returned name has no extension and no directory separators.
pub fn expandTemplate(allocator: std.mem.Allocator, template: []const u8, now_unix: i64, n: u32) ![:0]const u8 {
    validateTemplate(template) catch {
        return expandTemplate(allocator, default_template, now_unix, n);
    };
    const dt = glib.DateTime.newFromUnixLocal(now_unix) orelse return error.TimeUnavailable;
    defer dt.unref();
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(allocator);
    var i: usize = 0;
    while (i < template.len) {
        if (template[i] == '{') {
            const end = std.mem.indexOfScalarPos(u8, template, i + 1, '}') orelse {
                try out.append(allocator, template[i]);
                i += 1;
                continue;
            };
            const token = template[i + 1 .. end];
            if (std.mem.eql(u8, token, "timestamp")) {
                try out.print(allocator, "{d}", .{now_unix});
            } else if (std.mem.eql(u8, token, "date")) {
                try appendTime(&out, allocator, dt, "%Y-%m-%d");
            } else if (std.mem.eql(u8, token, "time")) {
                try appendTime(&out, allocator, dt, "%H-%M-%S");
            } else if (std.mem.eql(u8, token, "n")) {
                try out.print(allocator, "{d}", .{n});
            } else {
                try out.appendSlice(allocator, template[i .. end + 1]);
            }
            i = end + 1;
        } else {
            try out.append(allocator, template[i]);
            i += 1;
        }
    }
    if (out.items.len == 0 or out.items.len > 200) return error.InvalidTemplate;
    for (out.items) |ch| {
        if (ch == '/' or ch == '\\' or ch == 0 or ch < 0x20) return error.InvalidTemplate;
    }
    return allocator.dupeSentinel(u8, out.items, 0);
}

fn appendTime(out: *std.ArrayList(u8), allocator: std.mem.Allocator, dt: *glib.DateTime, fmt: [:0]const u8) !void {
    const raw = glib.DateTime.format(dt, fmt.ptr) orelse return error.TimeUnavailable;
    defer glib.free(raw);
    try out.appendSlice(allocator, std.mem.span(raw));
}

test "config JSON round trip with a temp directory" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [4096]u8 = undefined;
    const base_len = try tmp.dir.realPath(std.testing.io, &path_buf);
    const path_z = try std.fmt.allocPrintSentinel(allocator, "{s}/config.json", .{path_buf[0..base_len]}, 0);
    defer allocator.free(path_z);

    var cfg = try Config.init(allocator);
    defer cfg.deinit(allocator);
    cfg.default_action = .save;
    try cfg.setSaveDir(allocator, "/tmp/shots");
    try cfg.setTemplate(allocator, "Shot-{date}-{time}-{n}");
    cfg.keep_hdr = true;
    cfg.include_cursor = true;
    cfg.delay_secs = 3;
    cfg.notify = false;
    cfg.remember_region = true;
    cfg.remembered_region = .{ .x = -12, .y = 8, .width = 640, .height = 480 };
    try save(allocator, &cfg, path_z);

    var loaded = try load(allocator, path_z);
    defer loaded.deinit(allocator);
    try std.testing.expectEqual(Action.save, loaded.default_action);
    try std.testing.expectEqualStrings("/tmp/shots", loaded.save_dir.?);
    try std.testing.expectEqualStrings("Shot-{date}-{time}-{n}", loaded.filename_template);
    try std.testing.expect(loaded.keep_hdr);
    try std.testing.expect(loaded.include_cursor);
    try std.testing.expectEqual(@as(u32, 3), loaded.delay_secs);
    try std.testing.expect(!loaded.notify);
    try std.testing.expect(loaded.remember_region);
    try std.testing.expectEqual(Region{ .x = -12, .y = 8, .width = 640, .height = 480 }, loaded.remembered_region.?);
}

test "missing config returns defaults and malformed config is rejected" {
    const allocator = std.testing.allocator;
    var cfg = try load(allocator, "/tmp/snapper-no-such-config-file.json");
    defer cfg.deinit(allocator);
    try std.testing.expectEqual(Action.copy, cfg.default_action);
    try std.testing.expectEqualStrings(default_template, cfg.filename_template);
    try std.testing.expect(!cfg.keep_hdr);

    inline for (.{ "not json", "[]", "{\"delay_secs\":-1}", "{\"filename_template\":\"a/b\"}", "{\"default_action\":\"bogus\"}", "{\"delay_secs\":9999}", "{\"remembered_region\":{\"x\":0,\"y\":0,\"width\":0,\"height\":1}}" }) |bad| {
        try std.testing.expectError(error.InvalidConfig, parse(allocator, bad));
    }
}

test "template expansion handles all placeholders and fallback" {
    const allocator = std.testing.allocator;
    // 2026-12-27 12:34:56 UTC as a known timestamp; local timezone may shift
    // date/time, so check token presence/format characteristics.
    const stamp: i64 = 1798374896;
    const name = try expandTemplate(allocator, "shot-{timestamp}-{date}-{time}-{n}", stamp, 4);
    defer allocator.free(name);
    try std.testing.expect(std.mem.startsWith(u8, name, "shot-1798374896-"));
    try std.testing.expect(std.mem.endsWith(u8, name, "-4"));
    try std.testing.expect(std.mem.indexOfScalar(u8, name, '{') == null);

    const fallback = try expandTemplate(allocator, "bad/name", stamp, 0);
    defer allocator.free(fallback);
    try std.testing.expect(std.mem.startsWith(u8, fallback, "Screenshot-1798374896"));
    try std.testing.expect(std.mem.indexOfScalar(u8, fallback, '/') == null);

    const unknown = try expandTemplate(allocator, "keep-{other}", stamp, 0);
    defer allocator.free(unknown);
    try std.testing.expectEqualStrings("keep-{other}", unknown);
}

test "delay and region validation" {
    const allocator = std.testing.allocator;
    var cfg = try Config.init(allocator);
    defer cfg.deinit(allocator);
    cfg.delay_secs = 3601;
    try std.testing.expectError(error.InvalidDelay, cfg.validate());
    cfg.delay_secs = 0;
    cfg.remembered_region = .{ .x = 0, .y = 0, .width = 1, .height = 0 };
    try std.testing.expectError(error.InvalidRegion, cfg.validate());
}
