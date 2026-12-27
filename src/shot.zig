//! A captured screenshot with its SDR rendition (used everywhere: preview,
//! clipboard, annotation) and optional raw HDR destination (16-bit PQ export).
const std = @import("std");
const image = @import("engine/image.zig");
const color = @import("engine/color.zig");
const capture = @import("engine/capture.zig");
const png = @import("engine/png.zig");
const png16 = @import("engine/png16.zig");

pub const Shot = struct {
    allocator: std.mem.Allocator,
    sdr: image.Rgb,
    hdr: ?image.Rgb16 = null,
    encoding: image.Encoding,
    hdr_requested: bool = false,
    hdr_fallback: bool = false,
    label: []u8,
    saved_path: ?[]u8 = null,

    pub fn deinit(self: *Shot) void {
        self.sdr.deinit(self.allocator);
        if (self.hdr) |*h| h.deinit(self.allocator);
        self.encoding = .unavailable;
        self.allocator.free(self.label);
        if (self.saved_path) |path| self.allocator.free(path);
        self.* = undefined;
    }

    pub fn setSavedPath(self: *Shot, path: []const u8) !void {
        const copy = try self.allocator.dupe(u8, path);
        if (self.saved_path) |old| self.allocator.free(old);
        self.saved_path = copy;
    }

    pub fn isHdr(self: *const Shot) bool {
        return self.hdr != null;
    }

    pub fn width(self: *const Shot) u32 {
        return self.sdr.width;
    }

    pub fn height(self: *const Shot) u32 {
        return self.sdr.height;
    }

    /// PNG for clipboard/preview/annotation: always the SDR rendition.
    pub fn sdrPng(self: *const Shot) ![]u8 {
        return png.encodeRgb(self.allocator, self.sdr.pixels, self.sdr.width, self.sdr.height);
    }

    /// PNG for saving: 16-bit HDR when available, else the SDR PNG.
    pub fn savePng(self: *const Shot) ![]u8 {
        if (self.hdr) |*h| {
            return png16.encodeRgb16(self.allocator, h, png16.ColorInfo.fromEncoding(self.encoding));
        }
        return self.sdrPng();
    }
};

/// Converts a raw capture into a shot. The capture's pixel buffer is consumed
/// (freed) before returning; derivations borrow capture metadata only.
pub fn fromCapture(
    allocator: std.mem.Allocator,
    cap: *capture.Capture,
    keep_hdr: bool,
    label: []const u8,
) !Shot {
    defer {
        allocator.free(cap.pixels);
        cap.pixels = &.{};
    }
    const sdr = try color.decodeSdr(allocator, cap.pixels, cap.width, cap.height, cap.width * 4, cap.format, cap.transform, cap.encoding);
    errdefer {
        var owned = sdr;
        owned.deinit(allocator);
    }
    var hdr: ?image.Rgb16 = null;
    errdefer if (hdr) |*h| h.deinit(allocator);
    var fallback = cap.hdr_fallback;
    if (keep_hdr) {
        if (color.canExportHdr(cap.format, cap.encoding)) {
            hdr = color.decodeHdr16(allocator, cap.pixels, cap.width, cap.height, cap.width * 4, cap.format, cap.transform, cap.encoding) catch |err| blk: {
                std.log.scoped(.snapper).warn("HDR export failed ({s}); saving SDR instead", .{@errorName(err)});
                fallback = true;
                break :blk null;
            };
        } else {
            fallback = true;
        }
    }
    return .{
        .allocator = allocator,
        .sdr = sdr,
        .hdr = hdr,
        .encoding = cap.encoding,
        .hdr_requested = keep_hdr,
        .hdr_fallback = fallback,
        .label = try allocator.dupe(u8, label),
    };
}

/// Short human-readable metadata line for the preview header.
pub fn describe(allocator: std.mem.Allocator, shot: *const Shot) ![:0]u8 {
    const bits: []const u8 = if (shot.isHdr()) "16-bit HDR" else "8-bit SDR";
    const transfer: []const u8 = switch (shot.encoding) {
        .unavailable => "unknown",
        .described => |d| switch (d.transfer) {
            image.Transfer.gamma22 => "gamma 2.2",
            image.Transfer.srgb => "sRGB",
            image.Transfer.pq => "PQ",
            image.Transfer.linear => "linear",
            image.Transfer.bt1886 => "BT.1886",
            else => "unknown",
        },
    };
    const primaries: []const u8 = switch (shot.encoding) {
        .unavailable => "unknown",
        .described => |d| switch (d.primaries) {
            image.Primaries.srgb => "sRGB",
            image.Primaries.bt2020 => "BT.2020",
            else => "unknown",
        },
    };
    return std.fmt.allocPrintSentinel(allocator, "{d}×{d} · {s} · {s} · {s}", .{ shot.sdr.width, shot.sdr.height, primaries, transfer, bits }, 0);
}

/// Badge text for an HDR frame, or null for SDR.
pub fn hdrBadge(shot: *const Shot) ?[:0]const u8 {
    return if (shot.isHdr()) "BT.2020 · PQ · 16-bit" else null;
}

/// Nearest-neighbour downscale for the preview texture, bounding memory and
/// keeping huge multi-monitor captures responsive.
pub fn previewImage(allocator: std.mem.Allocator, rgb: *const image.Rgb, max_dim: u32) !image.Rgb {
    const max_side = @max(rgb.width, rgb.height);
    if (max_side <= max_dim) {
        return .{ .width = rgb.width, .height = rgb.height, .pixels = try allocator.dupe(u8, rgb.pixels) };
    }
    const scale = @as(f64, @floatFromInt(max_dim)) / @as(f64, @floatFromInt(max_side));
    const out_w: u32 = @max(1, @as(u32, @intFromFloat(@as(f64, @floatFromInt(rgb.width)) * scale)));
    const out_h: u32 = @max(1, @as(u32, @intFromFloat(@as(f64, @floatFromInt(rgb.height)) * scale)));
    const pixels = try allocator.alloc(u8, @as(usize, out_w) * out_h * 3);
    errdefer allocator.free(pixels);
    const src_stride = @as(usize, rgb.width) * 3;
    const dst_stride = @as(usize, out_w) * 3;
    for (0..out_h) |y| {
        const sy = @min(@as(usize, rgb.height) - 1, (y * rgb.height) / out_h);
        for (0..out_w) |x| {
            const sx = @min(@as(usize, rgb.width) - 1, (x * rgb.width) / out_w);
            const s = sy * src_stride + sx * 3;
            const d = y * dst_stride + x * 3;
            pixels[d] = rgb.pixels[s];
            pixels[d + 1] = rgb.pixels[s + 1];
            pixels[d + 2] = rgb.pixels[s + 2];
        }
    }
    return .{ .width = out_w, .height = out_h, .pixels = pixels };
}

test "preview downscale bounds the long edge" {
    const allocator = std.testing.allocator;
    const pixels = try allocator.alloc(u8, 4 * 2 * 3);
    defer allocator.free(pixels);
    @memset(pixels, 100);
    const src: image.Rgb = .{ .width = 4, .height = 2, .pixels = pixels };
    var preview = try previewImage(allocator, &src, 2);
    defer preview.deinit(allocator);
    try std.testing.expectEqual(@as(u32, 2), preview.width);
    try std.testing.expectEqual(@as(u32, 1), preview.height);
    try std.testing.expectEqual(@as(usize, 6), preview.pixels.len);
    // Fits within the cap: returns a copy unchanged.
    var same = try previewImage(allocator, &src, 8);
    defer same.deinit(allocator);
    try std.testing.expectEqual(@as(u32, 4), same.width);
    try std.testing.expectEqualSlices(u8, pixels, same.pixels);
}
