//! Desktop notifications through notify-send (libnotify's CLI).
const std = @import("std");
const gio = @import("gio2");
const glib = @import("glib2");

pub fn send(allocator: std.mem.Allocator, summary: []const u8, body: []const u8) !void {
    const summary_z = try allocator.dupeSentinel(u8, summary, 0);
    defer allocator.free(summary_z);
    const body_z = try allocator.dupeSentinel(u8, body, 0);
    defer allocator.free(body_z);
    const argv = [_]?[*:0]const u8{ "notify-send", "-a", "snapper", "-i", "camera-photo-symbolic", "--", summary_z.ptr, body_z.ptr, null };
    const process = gio.Subprocess.newv(@ptrCast(&argv), .{ .stdout_silence = true, .stderr_silence = true }, null) orelse return error.NotificationUnavailable;
    defer process.unref();
    var err: ?*glib.Error = null;
    if (gio.Subprocess.wait(process, null, &err) == 0) {
        if (err) |e| e.free();
        return error.NotificationUnavailable;
    }
    if (process.getSuccessful() == 0) return error.NotificationUnavailable;
}
