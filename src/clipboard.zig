//! Clipboard hand-off through wl-copy (wl-clipboard is a session dependency).
//! Direct ext-data-control ownership and Pearl clipboard-history integration
//! arrive with the preview window in phase 1.
const std = @import("std");
const gio = @import("gio2");
const glib = @import("glib2");

pub fn copyPng(bytes: []const u8) !void {
    const argv = [_]?[*:0]const u8{ "wl-copy", "--type", "image/png", null };
    const process = gio.Subprocess.newv(@ptrCast(&argv), .{ .stdin_pipe = true, .stdout_silence = true, .stderr_silence = true }, null) orelse return error.ClipboardUnavailable;
    defer process.unref();
    var err: ?*glib.Error = null;
    const input = glib.Bytes.new(bytes.ptr, bytes.len);
    defer input.unref();
    if (gio.Subprocess.communicate(process, input, null, null, null, &err) == 0) {
        if (err) |e| e.free();
        return error.ClipboardUnavailable;
    }
    if (gio.Subprocess.wait(process, null, &err) == 0) {
        if (err) |e| e.free();
        return error.ClipboardUnavailable;
    }
    if (process.getSuccessful() == 0) return error.ClipboardUnavailable;
}
