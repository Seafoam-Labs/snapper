//! 8-bit RGB PNG encoding through GdkPixbuf.
//! The phase 1 HDR export adds a libpng 16-bit writer with cICP/mDCV/cLLI.
const std = @import("std");
const pixbuf = @import("gdkpixbuf2");
const glib = @import("glib2");

pub fn encodeRgb(allocator: std.mem.Allocator, rgb: []const u8, width: u32, height: u32) ![]u8 {
    if (width == 0 or height == 0 or width > 32768 or height > 32768) return error.InvalidBuffer;
    const expected = @as(u64, width) * height * 3;
    if (rgb.len != expected) return error.InvalidBuffer;
    const image = pixbuf.Pixbuf.newFromData(rgb.ptr, .rgb, 0, 8, @intCast(width), @intCast(height), @intCast(width * 3), null, null);
    defer image.unref();
    var bytes: [*]u8 = undefined;
    var size: usize = 0;
    if (image.saveToBufferv(&bytes, &size, "png", null, null, null) == 0) return error.PngEncodeFailed;
    defer glib.free(bytes);
    return allocator.dupe(u8, bytes[0..size]);
}

test "encodes a PNG with the expected signature and IHDR dimensions" {
    const allocator = std.testing.allocator;
    const rgb = [_]u8{ 0, 0, 0, 255, 0, 0, 0, 255, 0, 0, 0, 255 }; // 2x2
    const bytes = try encodeRgb(allocator, &rgb, 2, 2);
    defer allocator.free(bytes);
    try std.testing.expect(bytes.len > 33);
    try std.testing.expectEqualSlices(u8, &.{ 0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a }, bytes[0..8]);
    try std.testing.expectEqualSlices(u8, "IHDR", bytes[12..16]);
    // Width and height are big-endian 32-bit values at the start of IHDR data.
    try std.testing.expectEqualSlices(u8, &.{ 0, 0, 0, 2 }, bytes[16..20]);
    try std.testing.expectEqualSlices(u8, &.{ 0, 0, 0, 2 }, bytes[20..24]);
    try std.testing.expectEqual(@as(u8, 8), bytes[24]); // bit depth
    try std.testing.expectEqual(@as(u8, 2), bytes[25]); // truecolor RGB
}

test "rejects mismatched pixel buffers" {
    const allocator = std.testing.allocator;
    const rgb = [_]u8{ 0, 0, 0 };
    try std.testing.expectError(error.InvalidBuffer, encodeRgb(allocator, &rgb, 2, 2));
    try std.testing.expectError(error.InvalidBuffer, encodeRgb(allocator, &rgb, 0, 0));
}
