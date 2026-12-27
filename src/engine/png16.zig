//! 16-bit RGB PNG writer for HDR export with cICP/mDCV/cLLI metadata.
//! Uses libpng's classic write API into a memory buffer so `files.writeFile`
//! keeps atomic GIO replacement.
const std = @import("std");
const c = @import("snapper_png");
const image = @import("image.zig");

pub const ColorInfo = struct {
    /// BT.2020 primaries, PQ transfer, RGB matrix, limited/full flag 0.
    hdr10: bool = false,
    mastering_display: ?image.MasteringDisplay = null,
    content_light: ?image.ContentLight = null,

    pub fn fromEncoding(encoding: image.Encoding) ColorInfo {
        return switch (encoding) {
            .unavailable => .{},
            .described => |d| .{
                .hdr10 = d.primaries == image.Primaries.bt2020 and d.transfer == image.Transfer.pq,
                .mastering_display = d.mastering_display,
                .content_light = d.content_light,
            },
        };
    }
};

const Writer = struct {
    out: *std.ArrayList(u8),
    allocator: std.mem.Allocator,
    failed: bool = false,
};

fn errorFn(png: c.png_structp, _: c.png_const_charp) callconv(.c) void {
    c.png_longjmp(png, 1);
}

fn warningFn(_: c.png_structp, _: c.png_const_charp) callconv(.c) void {}

fn writeFn(png: c.png_structp, data: c.png_bytep, length: usize) callconv(.c) void {
    const io_ptr = c.png_get_io_ptr(png) orelse return;
    const writer: *Writer = @ptrCast(@alignCast(io_ptr));
    const bytes = @as([*]const u8, @ptrCast(data))[0..length];
    writer.out.appendSlice(writer.allocator, bytes) catch {
        writer.failed = true;
    };
}

/// Encodes packed native-endian RGB16 pixels as a big-endian PNG. cICP is set
/// to BT.2020/PQ when `info.hdr10`; mastering display chromaticities and
/// luminances are converted from protocol units to cd/m².
pub fn encodeRgb16(
    allocator: std.mem.Allocator,
    rgb: *const image.Rgb16,
    info: ColorInfo,
) ![]u8 {
    if (rgb.width == 0 or rgb.height == 0 or rgb.width > 32768 or rgb.height > 32768) return error.InvalidBuffer;
    const expected = @as(u64, rgb.width) * rgb.height * 3;
    if (rgb.pixels.len != expected) return error.InvalidBuffer;

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    var writer: Writer = .{ .out = &out, .allocator = allocator };

    var png: c.png_structp = c.png_create_write_struct(c.PNG_LIBPNG_VER_STRING, &writer, errorFn, warningFn) orelse return error.PngEncodeFailed;
    var info_ptr: c.png_infop = c.png_create_info_struct(png);
    defer c.png_destroy_write_struct(&png, &info_ptr);
    if (info_ptr == null) return error.PngEncodeFailed;

    var jmp = c.png_jmpbuf(png);
    if (c.setjmp(&jmp[0]) != 0) return error.PngEncodeFailed;

    c.png_set_write_fn(png, &writer, writeFn, null);
    c.png_set_IHDR(
        png,
        info_ptr,
        @intCast(rgb.width),
        @intCast(rgb.height),
        16,
        c.PNG_COLOR_TYPE_RGB,
        c.PNG_INTERLACE_NONE,
        c.PNG_COMPRESSION_TYPE_DEFAULT,
        c.PNG_FILTER_TYPE_DEFAULT,
    );
    if (info.hdr10) c.png_set_cICP(png, info_ptr, 9, 16, 0, 0); // BT.2020, PQ, RGB, 0
    if (info.mastering_display) |md| {
        if (md.max_luminance > 0) {
            c.png_set_mDCV(
                png,
                info_ptr,
                @as(f64, @floatFromInt(md.white_x)) / 1_000_000.0,
                @as(f64, @floatFromInt(md.white_y)) / 1_000_000.0,
                @as(f64, @floatFromInt(md.red_x)) / 1_000_000.0,
                @as(f64, @floatFromInt(md.red_y)) / 1_000_000.0,
                @as(f64, @floatFromInt(md.green_x)) / 1_000_000.0,
                @as(f64, @floatFromInt(md.green_y)) / 1_000_000.0,
                @as(f64, @floatFromInt(md.blue_x)) / 1_000_000.0,
                @as(f64, @floatFromInt(md.blue_y)) / 1_000_000.0,
                @as(f64, @floatFromInt(md.max_luminance)) / 10_000.0,
                @as(f64, @floatFromInt(md.min_luminance)) / 10_000.0,
            );
        }
    }
    if (info.content_light) |cl| {
        if (cl.max_cll != 0 or cl.max_fall != 0) {
            c.png_set_cLLI(
                png,
                info_ptr,
                @as(f64, @floatFromInt(cl.max_cll)) / 10_000.0,
                @as(f64, @floatFromInt(cl.max_fall)) / 10_000.0,
            );
        }
    }
    c.png_set_compression_level(png, 6);
    c.png_write_info(png, info_ptr);
    // libpng only honors byte swapping for write when it is enabled after
    // png_write_info resets the write transforms.
    if (@import("builtin").cpu.arch.endian() == .little) c.png_set_swap(png);

    const row_elems: usize = @as(usize, rgb.width) * 3;
    for (0..rgb.height) |y| {
        const row: c.png_const_bytep = @ptrCast(rgb.pixels.ptr + y * row_elems);
        c.png_write_row(png, row);
    }
    c.png_write_end(png, null);
    if (writer.failed) return error.PngEncodeFailed;
    return out.toOwnedSlice(allocator);
}

const Chunk = struct { kind: [4]u8, payload: []const u8 };

fn findChunk(bytes: []const u8, kind: []const u8) ?Chunk {
    var pos: usize = 8;
    while (pos + 12 <= bytes.len) {
        const len = std.mem.readInt(u32, bytes[pos..][0..4], .big);
        if (pos + 12 + len > bytes.len) return null;
        const chunk_kind = bytes[pos + 4 ..][0..4];
        if (std.mem.eql(u8, chunk_kind, kind)) {
            return .{ .kind = chunk_kind.*, .payload = bytes[pos + 8 .. pos + 8 + len] };
        }
        pos += 12 + len;
    }
    return null;
}

test "encodes 16-bit RGB PNG with cICP, mDCV and cLLI chunks" {
    const allocator = std.testing.allocator;
    var pixels = [_]u16{ 0, 32768, 65535, 65535, 0, 12345 };
    var image_rgb: image.Rgb16 = .{ .width = 2, .height = 1, .pixels = &pixels };
    const info: ColorInfo = .{
        .hdr10 = true,
        .mastering_display = .{
            .red_x = 708000,
            .red_y = 292000,
            .green_x = 170000,
            .green_y = 797000,
            .blue_x = 131000,
            .blue_y = 46000,
            .white_x = 312700,
            .white_y = 329000,
            .min_luminance = 50,
            .max_luminance = 10000000,
        },
        .content_light = .{ .max_cll = 10000000, .max_fall = 4000000 },
    };
    const bytes = try encodeRgb16(allocator, &image_rgb, info);
    defer allocator.free(bytes);

    try std.testing.expectEqualSlices(u8, &.{ 0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a }, bytes[0..8]);

    const ihdr = findChunk(bytes, "IHDR").?;
    try std.testing.expectEqualSlices(u8, &.{ 0, 0, 0, 2 }, ihdr.payload[0..4]);
    try std.testing.expectEqualSlices(u8, &.{ 0, 0, 0, 1 }, ihdr.payload[4..8]);
    try std.testing.expectEqual(@as(u8, 16), ihdr.payload[8]);
    try std.testing.expectEqual(@as(u8, 2), ihdr.payload[9]); // truecolor RGB

    const cicp = findChunk(bytes, "cICP").?;
    try std.testing.expectEqualSlices(u8, &.{ 9, 16, 0, 0 }, cicp.payload);

    const mdcv = findChunk(bytes, "mDCV").?;
    try std.testing.expectEqual(@as(usize, 24), mdcv.payload.len);
    // PNG mDCV stores primaries in 1/50000 units in red, green, blue, white order.
    try std.testing.expectEqual(@as(u16, 708000 / 20), std.mem.readInt(u16, mdcv.payload[0..2], .big));
    try std.testing.expectEqual(@as(u16, 312700 / 20), std.mem.readInt(u16, mdcv.payload[12..14], .big));
    try std.testing.expectEqual(@as(u32, 10000000), std.mem.readInt(u32, mdcv.payload[16..20], .big));
    try std.testing.expectEqual(@as(u32, 50), std.mem.readInt(u32, mdcv.payload[20..24], .big));

    const clli = findChunk(bytes, "cLLI").?;
    try std.testing.expectEqual(@as(usize, 8), clli.payload.len);
    try std.testing.expectEqual(@as(u32, 10000000), std.mem.readInt(u32, clli.payload[0..4], .big));
    try std.testing.expectEqual(@as(u32, 4000000), std.mem.readInt(u32, clli.payload[4..8], .big));

    // Read back through libpng to verify big-endian row bytes and pixel order.
    const Reader = struct {
        data: []const u8,
        pos: usize = 0,
    };
    const readFn = struct {
        fn call(png: c.png_structp, out: c.png_bytep, length: usize) callconv(.c) void {
            const io_ptr = c.png_get_io_ptr(png) orelse return;
            const reader: *Reader = @ptrCast(@alignCast(io_ptr));
            if (reader.pos + length > reader.data.len) return;
            @memcpy(@as([*]u8, @ptrCast(out))[0..length], reader.data[reader.pos .. reader.pos + length]);
            reader.pos += length;
        }
    }.call;
    var rpng: c.png_structp = c.png_create_read_struct(c.PNG_LIBPNG_VER_STRING, null, errorFn, warningFn) orelse return error.TestFailed;
    var rinfo: c.png_infop = c.png_create_info_struct(rpng);
    var rend: c.png_infop = null;
    defer c.png_destroy_read_struct(&rpng, &rinfo, &rend);
    if (rinfo == null) return error.TestFailed;
    var rjmp = c.png_jmpbuf(rpng);
    if (c.setjmp(&rjmp[0]) != 0) return error.TestFailed;
    var reader: Reader = .{ .data = bytes };
    c.png_set_read_fn(rpng, &reader, readFn);
    c.png_read_info(rpng, rinfo);
    var rw: c.png_uint_32 = 0;
    var rh: c.png_uint_32 = 0;
    var depth: c_int = 0;
    var color: c_int = 0;
    if (c.png_get_IHDR(rpng, rinfo, &rw, &rh, &depth, &color, null, null, null) == 0) return error.TestFailed;
    try std.testing.expectEqual(@as(c.png_uint_32, 2), rw);
    try std.testing.expectEqual(@as(c.png_uint_32, 1), rh);
    try std.testing.expectEqual(@as(c_int, 16), depth);
    try std.testing.expectEqual(@as(c_int, 2), color);
    c.png_read_update_info(rpng, rinfo);
    var row: [12]u8 = undefined;
    c.png_read_row(rpng, &row, null);
    c.png_read_end(rpng, null);
    try std.testing.expectEqualSlices(u8, &.{ 0x00, 0x00, 0x80, 0x00, 0xff, 0xff, 0xff, 0xff, 0x00, 0x00, 0x30, 0x39 }, &row);
}

test "SDR 16-bit output omits cICP when not HDR10" {
    const allocator = std.testing.allocator;
    var pixels = [_]u16{ 1, 2, 3 };
    const rgb: image.Rgb16 = .{ .width = 1, .height = 1, .pixels = &pixels };
    const bytes = try encodeRgb16(allocator, &rgb, .{});
    defer allocator.free(bytes);
    try std.testing.expect(findChunk(bytes, "cICP") == null);
    try std.testing.expect(findChunk(bytes, "mDCV") == null);
    try std.testing.expect(findChunk(bytes, "cLLI") == null);
    try std.testing.expect(findChunk(bytes, "IDAT") != null);
}

test "rejects mismatched buffers and invalid dimensions" {
    var pixels = [_]u16{ 1, 2, 3 };
    const bad: image.Rgb16 = .{ .width = 2, .height = 1, .pixels = &pixels };
    try std.testing.expectError(error.InvalidBuffer, encodeRgb16(std.testing.allocator, &bad, .{}));
    var empty_pixels: [0]u16 = .{};
    const empty: image.Rgb16 = .{ .width = 0, .height = 0, .pixels = &empty_pixels };
    try std.testing.expectError(error.InvalidBuffer, encodeRgb16(std.testing.allocator, &empty, .{}));
}
