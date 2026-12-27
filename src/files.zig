//! Save-path resolution and atomic file writes for PNG output.
const std = @import("std");
const glib = @import("glib2");
const gio = @import("gio2");
const settings = @import("settings.zig");

/// Ensures `dir` exists and returns it. An explicit directory is not rewritten.
pub fn ensureDir(dir: []const u8) !void {
    if (dir.len == 0 or dir.len > 1024) return error.InvalidPath;
    const z = try std.heap.c_allocator.dupeSentinel(u8, dir, 0);
    defer std.heap.c_allocator.free(z);
    if (glib.mkdirWithParents(z.ptr, 0o700) != 0) return error.CreateDirectoryFailed;
}

/// `$XDG_PICTURES_DIR/Screenshots`, created on demand.
pub fn defaultDir(allocator: std.mem.Allocator) ![:0]const u8 {
    const pictures = if (glib.getUserSpecialDir(.directory_pictures)) |p|
        std.mem.span(p)
    else
        std.mem.span(glib.getHomeDir());
    const dir = try std.fmt.allocPrintSentinel(allocator, "{s}/Screenshots", .{pictures}, 0);
    errdefer allocator.free(dir);
    if (glib.mkdirWithParents(dir.ptr, 0o700) != 0) return error.CreateDirectoryFailed;
    return dir;
}

/// First unused `Screenshot-<unix seconds>[-N].png` in the default folder.
pub fn defaultSavePath(allocator: std.mem.Allocator) ![:0]const u8 {
    const dir = try defaultDir(allocator);
    defer allocator.free(dir);
    return templatedSavePath(allocator, dir, settings.default_template, @divTrunc(glib.getRealTime(), 1_000_000));
}

/// Expands `template` inside `dir` and appends `.png`, choosing the first
/// unused collision suffix (or using `{n}` when the template asks for it).
pub fn templatedSavePath(allocator: std.mem.Allocator, dir: []const u8, template: []const u8, now_unix: i64) ![:0]const u8 {
    if (dir.len == 0 or dir.len > 1024) return error.InvalidPath;
    const uses_counter = std.mem.indexOf(u8, template, "{n}") != null;
    var index: u32 = 0;
    while (index < 1000) : (index += 1) {
        const stem = settings.expandTemplate(allocator, template, now_unix, index) catch |err| switch (err) {
            error.InvalidTemplate => try settings.expandTemplate(allocator, settings.default_template, now_unix, index),
            else => return err,
        };
        defer allocator.free(stem);
        const path = if (uses_counter or index == 0)
            try std.fmt.allocPrintSentinel(allocator, "{s}/{s}.png", .{ dir, stem }, 0)
        else
            try std.fmt.allocPrintSentinel(allocator, "{s}/{s}-{d}.png", .{ dir, stem, index }, 0);
        if (path.len > 1024) {
            allocator.free(path);
            return error.InvalidPath;
        }
        if (!exists(path)) return path;
        allocator.free(path);
    }
    return error.SaveFailed;
}

/// Save directory from settings, created on demand.
pub fn dirForConfig(allocator: std.mem.Allocator, cfg: *const settings.Config) ![:0]const u8 {
    if (cfg.save_dir) |explicit| {
        try ensureDir(explicit);
        return allocator.dupeSentinel(u8, explicit, 0);
    }
    return defaultDir(allocator);
}

/// Save path honoring the configured directory and template.
pub fn configuredSavePath(allocator: std.mem.Allocator, cfg: *const settings.Config) ![:0]const u8 {
    const dir = try dirForConfig(allocator, cfg);
    defer allocator.free(dir);
    return templatedSavePath(allocator, dir, cfg.filename_template, @divTrunc(glib.getRealTime(), 1_000_000));
}

/// Sanitises a filename typed in the preview window and resolves it inside
/// `dir`, appending `.png` when missing and avoiding overwrites with `-N`.
pub fn namedSavePath(allocator: std.mem.Allocator, dir: []const u8, name: []const u8) ![:0]const u8 {
    if (name.len == 0 or name.len > 255) return error.InvalidPath;
    for (name) |ch| {
        if (ch == '/' or ch == '\\' or ch == 0 or ch < 0x20) return error.InvalidPath;
    }
    const stem = if (std.mem.endsWith(u8, name, ".png")) name[0 .. name.len - 4] else name;
    if (stem.len == 0) return error.InvalidPath;
    try ensureDir(dir);
    var index: u32 = 0;
    while (index < 1000) : (index += 1) {
        const path = if (index == 0)
            try std.fmt.allocPrintSentinel(allocator, "{s}/{s}.png", .{ dir, stem }, 0)
        else
            try std.fmt.allocPrintSentinel(allocator, "{s}/{s}-{d}.png", .{ dir, stem, index }, 0);
        if (path.len > 1024) {
            allocator.free(path);
            return error.InvalidPath;
        }
        if (!exists(path)) return path;
        allocator.free(path);
    }
    return error.SaveFailed;
}

pub fn exists(path: [:0]const u8) bool {
    const file = gio.File.newForPath(path.ptr);
    defer file.unref();
    return gio.File.queryExists(file, null) != 0;
}

/// Resolves an explicit `-o PATH`; relative paths resolve against the cwd.
pub fn resolvePath(allocator: std.mem.Allocator, path: []const u8) ![:0]const u8 {
    if (path.len == 0 or path.len > 1024) return error.InvalidPath;
    if (path[0] == '/') return allocator.dupeSentinel(u8, path, 0);
    const cwd = glib.getCurrentDir();
    defer glib.free(cwd);
    return std.fmt.allocPrintSentinel(allocator, "{s}/{s}", .{ std.mem.span(cwd), path }, 0);
}

/// GIO atomic replacement: write to a temporary sibling, fsync and rename.
pub fn writeFile(path: [:0]const u8, bytes: []const u8) !void {
    const file = gio.File.newForPath(path.ptr);
    defer file.unref();
    var err: ?*glib.Error = null;
    const ok = file.replaceContents(bytes.ptr, bytes.len, null, 0, .{ .private = true, .replace_destination = true }, null, null, &err);
    if (err) |e| e.free();
    if (ok == 0) return error.SaveFailed;
}

test "relative paths resolve against the current directory" {
    const allocator = std.testing.allocator;
    const resolved = try resolvePath(allocator, "shot.png");
    defer allocator.free(resolved);
    try std.testing.expect(std.mem.endsWith(u8, resolved, "/shot.png"));
    try std.testing.expect(resolved[0] == '/');
}

test "absolute paths pass through unchanged" {
    const allocator = std.testing.allocator;
    const resolved = try resolvePath(allocator, "/tmp/shot.png");
    defer allocator.free(resolved);
    try std.testing.expectEqualStrings("/tmp/shot.png", resolved);
    try std.testing.expectError(error.InvalidPath, resolvePath(allocator, ""));
}

test "template save paths use placeholders and collision suffixes" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [4096]u8 = undefined;
    const dir_len = try tmp.dir.realPath(std.testing.io, &path_buf);
    const dir = path_buf[0..dir_len];
    const stamp: i64 = 1798374896;
    const first = try templatedSavePath(allocator, dir, "Shot-{timestamp}", stamp);
    defer allocator.free(first);
    try std.testing.expect(std.mem.endsWith(u8, first, "/Shot-1798374896.png"));
    try writeFile(first, "x");
    const second = try templatedSavePath(allocator, dir, "Shot-{timestamp}", stamp);
    defer allocator.free(second);
    try std.testing.expect(std.mem.endsWith(u8, second, "/Shot-1798374896-1.png"));
    try writeFile(second, "x");
    const third = try templatedSavePath(allocator, dir, "Shot-{timestamp}", stamp);
    defer allocator.free(third);
    try std.testing.expect(std.mem.endsWith(u8, third, "/Shot-1798374896-2.png"));

    const numbered = try templatedSavePath(allocator, dir, "N-{n}", stamp);
    defer allocator.free(numbered);
    try std.testing.expect(std.mem.endsWith(u8, numbered, "/N-0.png"));
    try writeFile(numbered, "x");
    const numbered_next = try templatedSavePath(allocator, dir, "N-{n}", stamp);
    defer allocator.free(numbered_next);
    try std.testing.expect(std.mem.endsWith(u8, numbered_next, "/N-1.png"));
}
