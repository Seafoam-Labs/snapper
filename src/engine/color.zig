//! Color pipeline: PQ EOTF, BT.2020→sRGB, highlight roll-off, sRGB OETF and
//! SDR/10-bit decode. All math is pure and display-independent.
//!
//! Policy choices (see docs/ROADMAP.md 1.2):
//! - PQ frames are converted to SDR with absolute colorimetric BT.2020→sRGB,
//!   scaled by `sdr_white` (default 203 cd/m² when metadata is zero), then a
//!   luminance-preserving roll-off: below the 0.8 knee luminance is unchanged;
//!   above it `0.8 + 0.2*tanh((y-0.8)/0.2)` is normalized by its value at 1.0
//!   so diffuse white stays white, and every channel is scaled by the same
//!   gain (matching grabit's hue-preserving `knee`/`roll_off`). The compositor's
//!   SDR path hard-clips instead, so values ≤ 0.8 match exactly (within sRGB
//!   quantization) while highlights above the knee are compressed instead of
//!   clipping early.
//! - HDR export bypasses conversion entirely: 10-bit BT.2020/PQ code values
//!   are widened to 16 bits by bit replication.
//! - HLG and BT.1886 are rejected with `UnsupportedTransfer`.
const std = @import("std");
const image = @import("image.zig");

pub const default_sdr_white_nits: f64 = 203.0;
pub const knee: f32 = 0.8;
const shoulder_at_white: f32 = knee + (1.0 - knee) * 0.7615941559557649;

/// 4096-entry coarse table plus exact threshold boundaries for sRGB encoding.
/// Mirrors the compositor's gamma table approach so results are stable across
/// libm variations and fast enough for 8K frames.
pub const SrgbEncoder = struct {
    threshold: [256]f32,
    coarse: [4096]u8,

    pub fn init() SrgbEncoder {
        var self: SrgbEncoder = undefined;
        self.threshold[0] = 0;
        for (1..256) |code| {
            var lo: u32 = 0;
            var hi: u32 = 0x3f800000; // 1.0f
            while (lo < hi) {
                const mid = lo + (hi - lo) / 2;
                const value = f32FromBits(mid);
                if (encodeFloat(value) < code) lo = mid + 1 else hi = mid;
            }
            self.threshold[code] = f32FromBits(lo);
        }
        var code: u8 = 0;
        for (0..4096) |bucket| {
            const lower: f32 = @as(f32, @floatFromInt(bucket)) / 4096.0;
            while (code < 255 and lower >= self.threshold[code + 1]) code += 1;
            self.coarse[bucket] = code;
        }
        return self;
    }

    pub fn encode(self: *const SrgbEncoder, value: f32) u8 {
        if (!(value > 0.0)) return 0;
        if (value >= 1.0) return 255;
        const bucket: usize = @intFromFloat(value * 4096.0);
        var code = self.coarse[@min(bucket, 4095)];
        while (code < 255 and value >= self.threshold[code + 1]) code += 1;
        return code;
    }
};

fn f32FromBits(bits: u32) f32 {
    return @bitCast(bits);
}

fn encodeFloat(value: f32) u8 {
    if (!(value > 0.0)) return 0;
    if (value >= 1.0) return 255;
    const v: f64 = value;
    const srgb = if (v <= 0.0031308) 12.92 * v else 1.055 * std.math.pow(f64, v, 1.0 / 2.4) - 0.055;
    const scale = @round(@min(255.0, @max(0.0, srgb * 255.0)));
    return @intFromFloat(scale);
}

/// Direct sRGB OETF for tests and one-off conversions.
pub fn srgbEncodeDirect(value: f64) f64 {
    if (!(value > 0.0)) return 0;
    if (value >= 1.0) return 1;
    return if (value <= 0.0031308) 12.92 * value else 1.055 * std.math.pow(f64, value, 1.0 / 2.4) - 0.055;
}

/// Power-law 2.2 decode followed by the sRGB piecewise encode, as Pearl's
/// capture conversion does for gamma22-described frames.
pub fn gamma22ToSrgbLut() [256]u8 {
    var lut: [256]u8 = undefined;
    for (&lut, 0..) |*slot, i| {
        const linear = std.math.pow(f64, @as(f64, @floatFromInt(i)) / 255.0, 2.2);
        slot.* = @intFromFloat(@round(@min(255.0, @max(0.0, srgbEncodeDirect(linear) * 255.0))));
    }
    return lut;
}

pub fn pqLut() [1024]f32 {
    var lut: [1024]f32 = undefined;
    for (&lut, 0..) |*slot, i| slot.* = pqEotfNits(@as(f64, @floatFromInt(i)) / 1023.0);
    return lut;
}

/// ST 2084 EOTF from normalized code [0, 1] to absolute cd/m².
pub fn pqEotfNits(code_norm: f64) f32 {
    if (!(code_norm > 0)) return 0;
    const p = std.math.pow(f64, code_norm, 32.0 / 2523.0);
    const num = @max(p - 3424.0 / 4096.0, 0.0);
    const den = 2413.0 / 128.0 - (2392.0 / 128.0) * p;
    const linear = std.math.pow(f64, num / den, 16384.0 / 2610.0);
    return @floatCast(linear * 10000.0);
}

/// Inverse ST 2084 (used by tests and tooling): nits to 10-bit code.
pub fn nitsToPqCode(nits: f64) u16 {
    if (nits <= 0) return 0;
    const y = @min(nits / 10000.0, 1.0);
    const p = std.math.pow(f64, y, 2610.0 / 16384.0);
    const code = std.math.pow(f64, (3424.0 / 4096.0 + (2413.0 / 128.0) * p) / (1.0 + (2392.0 / 128.0) * p), 2523.0 / 32.0);
    return @intFromFloat(@round(code * 1023.0));
}

/// `sdr_white` arrives in 0.0001 cd/m² units; zero means unspecified (203).
pub fn sdrWhiteNits(metadata_sdr_white: u32) f32 {
    if (metadata_sdr_white == 0) return @floatCast(default_sdr_white_nits);
    return @as(f32, @floatFromInt(metadata_sdr_white)) / 10000.0;
}

/// Absolute colorimetric BT.2020→sRGB matrix (D65), row-major.
pub const bt2020_to_srgb = [9]f32{
    1.660491,  -0.587641, -0.072850,
    -0.124550, 1.132900,  -0.008349,
    -0.018151, -0.100579, 1.118730,
};

/// Highlight roll-off on luminance: identity up to the knee, then a tanh
/// shoulder normalized so 1.0 maps to 1.0. Values above 1.0 approach a soft
/// limit instead of hard-clipping at the knee.
pub fn rollOff(value: f32) f32 {
    if (!(value > knee)) return value;
    const shoulder = knee + (1.0 - knee) * std.math.tanh((value - knee) / (1.0 - knee));
    return shoulder / shoulder_at_white;
}

/// Common channel gain for a pixel whose linear luminance is `luma`.
pub fn rollOffGain(luma: f32) f32 {
    if (!(luma > knee)) return 1.0;
    return rollOff(luma) / luma;
}

/// Returns whether a described encoding is a 10-bit HDR10 destination that can
/// be exported without tone mapping.
pub fn canExportHdr(format: image.Format, encoding: image.Encoding) bool {
    return format.is10Bit() and encoding.isBt2020Pq();
}

fn outputDims(width: u32, height: u32, transform: u8) struct { w: usize, h: usize } {
    const rotated = transform & 1 != 0;
    return .{ .w = if (rotated) height else width, .h = if (rotated) width else height };
}

const Dest = struct { x: usize, y: usize };

inline fn destCoord(x: usize, y: usize, w: usize, h: usize, transform: u8) Dest {
    var dx: usize = undefined;
    var dy: usize = undefined;
    switch (transform & 3) {
        0 => {
            dx = x;
            dy = y;
        },
        1 => {
            dx = h - 1 - y;
            dy = x;
        },
        2 => {
            dx = w - 1 - x;
            dy = h - 1 - y;
        },
        3 => {
            dx = y;
            dy = w - 1 - x;
        },
        else => unreachable,
    }
    const out_w = if (transform & 1 != 0) h else w;
    if (transform & 4 != 0) dx = out_w - 1 - dx;
    return .{ .x = dx, .y = dy };
}

const Layout = struct {
    src: []const u8,
    w: usize,
    h: usize,
    stride: usize,
    transform: u8,
    out_w: usize,
    out_h: usize,

    fn init(src: []const u8, width: u32, height: u32, stride: u32, transform: u8) !Layout {
        if (width == 0 or height == 0 or width > 32768 or height > 32768) return error.InvalidBuffer;
        const dims = outputDims(width, height, transform);
        if (dims.w > 32768 or dims.h > 32768) return error.InvalidBuffer;
        const w: usize = width;
        const h: usize = height;
        const s: usize = stride;
        if (s < w * 4) return error.InvalidBuffer;
        if (src.len < s * h) return error.InvalidBuffer;
        return .{ .src = src, .w = w, .h = h, .stride = s, .transform = transform, .out_w = dims.w, .out_h = dims.h };
    }
};

fn wordAt(src: []const u8, offset: usize) u32 {
    return @as(u32, src[offset]) |
        (@as(u32, src[offset + 1]) << 8) |
        (@as(u32, src[offset + 2]) << 16) |
        (@as(u32, src[offset + 3]) << 24);
}

fn byteChannels(format: image.Format, word: u32) [3]u8 {
    const bgr = format == .argb8888 or format == .xrgb8888;
    const r_shift: u5 = if (bgr) 16 else 0;
    const b_shift: u5 = if (bgr) 0 else 16;
    const r: u8 = @intCast((word >> r_shift) & 0xff);
    const g: u8 = @intCast((word >> 8) & 0xff);
    const b: u8 = @intCast((word >> b_shift) & 0xff);
    return .{ r, g, b };
}

fn tenBitChannels(format: image.Format, word: u32) [3]u16 {
    const bgr = format == .xbgr2101010 or format == .abgr2101010;
    const r_shift: u5 = if (bgr) 0 else 20;
    const b_shift: u5 = if (bgr) 20 else 0;
    const r: u16 = @intCast((word >> r_shift) & 1023);
    const g: u16 = @intCast((word >> 10) & 1023);
    const b: u16 = @intCast((word >> b_shift) & 1023);
    return .{ r, g, b };
}

/// SDR conversion for 8-bit and 10-bit frames, described by the frame's
/// metadata. PQ frames are tone mapped; gamma22/sRGB/linear SDR frames keep
/// their existing conversion semantics.
pub fn decodeSdr(
    allocator: std.mem.Allocator,
    src: []const u8,
    width: u32,
    height: u32,
    stride: u32,
    format: image.Format,
    transform: u8,
    encoding: image.Encoding,
) !image.Rgb {
    const desc = switch (encoding) {
        .unavailable => return error.ColorMetadataUnavailable,
        .described => |d| d,
    };
    const is_pq = desc.transfer == image.Transfer.pq;
    if (is_pq) {
        if (desc.primaries != image.Primaries.srgb and desc.primaries != image.Primaries.bt2020) return error.UnsupportedPrimaries;
    } else switch (desc.transfer) {
        image.Transfer.gamma22, image.Transfer.srgb, image.Transfer.linear => {
            if (desc.primaries != image.Primaries.srgb) return error.UnsupportedPrimaries;
        },
        else => return error.UnsupportedTransfer,
    }

    const layout = try Layout.init(src, width, height, stride, transform);
    const pixels = try allocator.alloc(u8, layout.out_w * layout.out_h * 3);
    errdefer allocator.free(pixels);

    const ten_bit = format.is10Bit();
    var pq_lut: [1024]f32 = undefined;
    var srgb_encoder: SrgbEncoder = undefined;
    var gamma_lut: [256]u8 = undefined;
    var white_scale: f32 = 0;
    var use_bt2020 = false;
    switch (desc.transfer) {
        image.Transfer.pq => {
            pq_lut = pqLut();
            srgb_encoder = SrgbEncoder.init();
            white_scale = 1.0 / sdrWhiteNits(desc.sdr_white);
            use_bt2020 = desc.primaries == image.Primaries.bt2020;
        },
        image.Transfer.gamma22 => gamma_lut = gamma22ToSrgbLut(),
        image.Transfer.linear => srgb_encoder = SrgbEncoder.init(),
        image.Transfer.srgb => {},
        else => unreachable,
    }

    for (0..layout.h) |y| {
        for (0..layout.w) |x| {
            const offset = y * layout.stride + x * 4;
            const word = wordAt(layout.src, offset);
            const dest = destCoord(x, y, layout.w, layout.h, layout.transform);
            const dst = (dest.y * layout.out_w + dest.x) * 3;
            if (is_pq) {
                var codes: [3]u16 = undefined;
                if (ten_bit) {
                    codes = tenBitChannels(format, word);
                } else {
                    const channels = byteChannels(format, word);
                    inline for (0..3) |c| codes[c] = @intCast((@as(u32, channels[c]) * 1023 + 127) / 255);
                }
                const linear = [3]f32{
                    pq_lut[codes[0]] * white_scale,
                    pq_lut[codes[1]] * white_scale,
                    pq_lut[codes[2]] * white_scale,
                };
                var rgb: [3]f32 = linear;
                if (use_bt2020) {
                    rgb = .{
                        bt2020_to_srgb[0] * linear[0] + bt2020_to_srgb[1] * linear[1] + bt2020_to_srgb[2] * linear[2],
                        bt2020_to_srgb[3] * linear[0] + bt2020_to_srgb[4] * linear[1] + bt2020_to_srgb[5] * linear[2],
                        bt2020_to_srgb[6] * linear[0] + bt2020_to_srgb[7] * linear[1] + bt2020_to_srgb[8] * linear[2],
                    };
                }
                const luma = 0.2126 * rgb[0] + 0.7152 * rgb[1] + 0.0722 * rgb[2];
                const gain = rollOffGain(luma);
                inline for (0..3) |c| pixels[dst + c] = srgb_encoder.encode(rgb[c] * gain);
            } else if (ten_bit) {
                const codes = tenBitChannels(format, word);
                switch (desc.transfer) {
                    image.Transfer.srgb => {
                        inline for (0..3) |c| {
                            const byte: u8 = @intCast((@as(u32, codes[c]) * 255 + 511) / 1023);
                            pixels[dst + c] = byte;
                        }
                    },
                    image.Transfer.gamma22 => {
                        inline for (0..3) |c| {
                            const byte: u8 = @intCast((@as(u32, codes[c]) * 255 + 511) / 1023);
                            pixels[dst + c] = gamma_lut[byte];
                        }
                    },
                    image.Transfer.linear => {
                        inline for (0..3) |c| {
                            const value: f32 = @as(f32, @floatFromInt(codes[c])) / 1023.0;
                            pixels[dst + c] = srgb_encoder.encode(value);
                        }
                    },
                    else => unreachable,
                }
            } else {
                const channels = byteChannels(format, word);
                switch (desc.transfer) {
                    image.Transfer.srgb => {
                        inline for (0..3) |c| pixels[dst + c] = channels[c];
                    },
                    image.Transfer.gamma22 => {
                        inline for (0..3) |c| pixels[dst + c] = gamma_lut[channels[c]];
                    },
                    image.Transfer.linear => {
                        inline for (0..3) |c| {
                            const value: f32 = @as(f32, @floatFromInt(channels[c])) / 255.0;
                            pixels[dst + c] = srgb_encoder.encode(value);
                        }
                    },
                    else => unreachable,
                }
            }
        }
    }
    return .{ .width = @intCast(layout.out_w), .height = @intCast(layout.out_h), .pixels = pixels };
}

/// Widen a 10-bit code to 16 bits by replicating its high bits so 0→0 and
/// 1023→65535 exactly.
pub fn expand10To16(code: u16) u16 {
    return (code << 6) | (code >> 4);
}

/// HDR passthrough: 10-bit BT.2020/PQ codes become packed 16-bit RGB without
/// any tone mapping. Buffer transform is applied; metadata is not embedded.
pub fn decodeHdr16(
    allocator: std.mem.Allocator,
    src: []const u8,
    width: u32,
    height: u32,
    stride: u32,
    format: image.Format,
    transform: u8,
    encoding: image.Encoding,
) !image.Rgb16 {
    if (!format.is10Bit()) return error.NotTenBit;
    if (!encoding.isBt2020Pq()) return error.NotHdr;
    const layout = try Layout.init(src, width, height, stride, transform);
    const pixels = try allocator.alloc(u16, layout.out_w * layout.out_h * 3);
    errdefer allocator.free(pixels);
    for (0..layout.h) |y| {
        for (0..layout.w) |x| {
            const word = wordAt(layout.src, y * layout.stride + x * 4);
            const codes = tenBitChannels(format, word);
            const dest = destCoord(x, y, layout.w, layout.h, layout.transform);
            const dst = (dest.y * layout.out_w + dest.x) * 3;
            pixels[dst] = expand10To16(codes[0]);
            pixels[dst + 1] = expand10To16(codes[1]);
            pixels[dst + 2] = expand10To16(codes[2]);
        }
    }
    return .{ .width = @intCast(layout.out_w), .height = @intCast(layout.out_h), .pixels = pixels };
}

test "PQ LUT known codes and monotonicity" {
    const lut = pqLut();
    try std.testing.expectEqual(@as(f32, 0), lut[0]);
    // 10-bit code 520 is ~100 cd/m².
    try std.testing.expectApproxEqAbs(@as(f32, 100.23), lut[520], 0.2);
    try std.testing.expectApproxEqAbs(@as(f32, 10000.0), lut[1023], 0.01);
    var previous: f32 = 0;
    for (lut) |value| {
        try std.testing.expect(value >= previous);
        previous = value;
    }
    try std.testing.expectEqual(@as(u16, 520), nitsToPqCode(100.23));
}

test "sRGB encoder matches direct OETF and keeps white and black exact" {
    const encoder = SrgbEncoder.init();
    try std.testing.expectEqual(@as(u8, 0), encoder.encode(0));
    try std.testing.expectEqual(@as(u8, 0), encoder.encode(-1));
    try std.testing.expectEqual(@as(u8, 255), encoder.encode(1));
    try std.testing.expectEqual(@as(u8, 255), encoder.encode(2));
    const samples = [_]f32{ 0.001, 0.01, 0.05, 0.18, 0.5, 0.8, 0.99 };
    for (samples) |sample| {
        try std.testing.expectEqual(encodeFloat(sample), encoder.encode(sample));
    }
    var previous: u8 = 0;
    for (0..4096) |i| {
        const value: f32 = @as(f32, @floatFromInt(i)) / 4095.0;
        const code = encoder.encode(value);
        try std.testing.expect(code >= previous);
        previous = code;
    }
}

test "gamma22 LUT unchanged" {
    const lut = gamma22ToSrgbLut();
    try std.testing.expectEqual(@as(u8, 0), lut[0]);
    try std.testing.expectEqual(@as(u8, 255), lut[255]);
    try std.testing.expectEqual(@as(u8, 129), lut[128]);
    var previous: u8 = 0;
    for (lut) |value| {
        try std.testing.expect(value >= previous);
        previous = value;
    }
}

test "roll-off keeps white at 1.0 and compresses above it" {
    try std.testing.expectEqual(@as(f32, 0), rollOff(0));
    try std.testing.expectApproxEqAbs(@as(f32, 0.8), rollOff(0.8), 0.0001);
    try std.testing.expectApproxEqAbs(@as(f32, 1.0), rollOff(1.0), 0.0001);
    // Values above diffuse white are compressed and approach a soft limit.
    const hot = rollOff(1.2);
    try std.testing.expect(hot > 1.0 and hot < 1.2);
    try std.testing.expect(rollOff(4.0) < @as(f32, 1.1));
    try std.testing.expectEqual(@as(f32, 1.0), rollOffGain(0.5));
    try std.testing.expectApproxEqAbs(@as(f32, 1.0), rollOffGain(1.0), 0.0002);
}

test "BT.2020 to sRGB matrix is identity on neutral gray" {
    const gray: f32 = 0.42;
    const r = bt2020_to_srgb[0] * gray + bt2020_to_srgb[1] * gray + bt2020_to_srgb[2] * gray;
    const g = bt2020_to_srgb[3] * gray + bt2020_to_srgb[4] * gray + bt2020_to_srgb[5] * gray;
    const b = bt2020_to_srgb[6] * gray + bt2020_to_srgb[7] * gray + bt2020_to_srgb[8] * gray;
    try std.testing.expectApproxEqAbs(gray, r, 0.0001);
    try std.testing.expectApproxEqAbs(gray, g, 0.0001);
    try std.testing.expectApproxEqAbs(gray, b, 0.0001);
}

test "PQ white point round trip: sdr_white code encodes to 255" {
    const allocator = std.testing.allocator;
    // Pick the 10-bit PQ code closest to 203 cd/m² (594 → 202.9 nits).
    const code = nitsToPqCode(202.915);
    try std.testing.expectEqual(@as(u16, 594), code);
    var words: [4]u8 = undefined;
    const word = @as(u32, code) | (@as(u32, code) << 10) | (@as(u32, code) << 20);
    words = .{ @truncate(word), @truncate(word >> 8), @truncate(word >> 16), @truncate(word >> 24) };
    const encoding: image.Encoding = .{ .described = .{
        .primaries = image.Primaries.bt2020,
        .transfer = image.Transfer.pq,
        .reference_white = 2030000,
        .sdr_white = 2030000,
    } };
    var rgb = try decodeSdr(allocator, &words, 1, 1, 4, .xrgb2101010, 0, encoding);
    defer rgb.deinit(allocator);
    // 202.915 / 203 is within one quantization step of 1.0; after roll-off and
    // OETF it must land on (or within one code of) white.
    try std.testing.expect(rgb.pixels[0] >= 254 and rgb.pixels[1] >= 254 and rgb.pixels[2] >= 254);
}

test "10-bit decode of hand-computed xbgr2101010 and xrgb2101010 words" {
    const allocator = std.testing.allocator;
    const encoding: image.Encoding = .{ .described = .{
        .primaries = image.Primaries.srgb,
        .transfer = image.Transfer.srgb,
        .reference_white = 800000,
        .sdr_white = 800000,
    } };
    // xbgr2101010: R in bits 0..9, G 10..19, B 20..29.
    // R=1023 (255), G=512 (~128), B=0.
    const bgr_word: u32 = 1023 | (512 << 10) | (0 << 20);
    var bytes: [4]u8 = .{ @truncate(bgr_word), @truncate(bgr_word >> 8), @truncate(bgr_word >> 16), @truncate(bgr_word >> 24) };
    var bgr = try decodeSdr(allocator, &bytes, 1, 1, 4, .xbgr2101010, 0, encoding);
    defer bgr.deinit(allocator);
    try std.testing.expectEqual(@as(u8, 255), bgr.pixels[0]);
    try std.testing.expectEqual(@as(u8, 128), bgr.pixels[1]);
    try std.testing.expectEqual(@as(u8, 0), bgr.pixels[2]);

    // xrgb2101010: R in bits 20..29, G 10..19, B 0..9.
    const rgb_word: u32 = (1023 << 20) | (512 << 10) | 0;
    bytes = .{ @truncate(rgb_word), @truncate(rgb_word >> 8), @truncate(rgb_word >> 16), @truncate(rgb_word >> 24) };
    var rgb = try decodeSdr(allocator, &bytes, 1, 1, 4, .xrgb2101010, 0, encoding);
    defer rgb.deinit(allocator);
    try std.testing.expectEqual(@as(u8, 255), rgb.pixels[0]);
    try std.testing.expectEqual(@as(u8, 128), rgb.pixels[1]);
    try std.testing.expectEqual(@as(u8, 0), rgb.pixels[2]);
}

test "PQ 10-bit decode uses matrix, sdr_white and roll-off" {
    const allocator = std.testing.allocator;
    const encoding: image.Encoding = .{ .described = .{
        .primaries = image.Primaries.bt2020,
        .transfer = image.Transfer.pq,
        .reference_white = 2030000,
        .sdr_white = 2030000,
    } };
    const code: u32 = 520; // ~100 cd/m² → 0.4937 in SDR units
    const word = code | (code << 10) | (code << 20);
    const bytes = [_]u8{ @truncate(word), @truncate(word >> 8), @truncate(word >> 16), @truncate(word >> 24) };
    var rgb = try decodeSdr(allocator, &bytes, 1, 1, 4, .xrgb2101010, 0, encoding);
    defer rgb.deinit(allocator);
    const expected_f = srgbEncodeDirect(100.2299 / 203.0) * 255.0;
    const expected: u8 = @intFromFloat(@round(expected_f));
    try std.testing.expectEqual(expected, rgb.pixels[0]);
    try std.testing.expectEqual(rgb.pixels[0], rgb.pixels[1]);
    try std.testing.expectEqual(rgb.pixels[0], rgb.pixels[2]);

    // Above sdr_white the roll-off stays below hard clip until well past 1.0.
    const hot: u32 = 700;
    const hot_word = hot | (hot << 10) | (hot << 20);
    const hot_bytes = [_]u8{ @truncate(hot_word), @truncate(hot_word >> 8), @truncate(hot_word >> 16), @truncate(hot_word >> 24) };
    var hot_rgb = try decodeSdr(allocator, &hot_bytes, 1, 1, 4, .xrgb2101010, 0, encoding);
    defer hot_rgb.deinit(allocator);
    try std.testing.expectEqual(@as(u8, 255), hot_rgb.pixels[0]); // ~2.64x white compresses to white
}

test "SDR 8-bit decode and transforms preserve channel order" {
    const allocator = std.testing.allocator;
    const encoding: image.Encoding = .{ .described = .{
        .primaries = image.Primaries.srgb,
        .transfer = image.Transfer.srgb,
        .reference_white = 800000,
        .sdr_white = 800000,
    } };
    const src = [_]u8{ 10, 20, 30, 0, 40, 50, 60, 0 }; // xrgb8888 BGRA
    var rgb = try decodeSdr(allocator, &src, 2, 1, 8, .xrgb8888, 0, encoding);
    defer rgb.deinit(allocator);
    try std.testing.expectEqualSlices(u8, &.{ 30, 20, 10, 60, 50, 40 }, rgb.pixels);

    var quarter = try decodeSdr(allocator, &src, 2, 1, 8, .xbgr8888, 1, encoding);
    defer quarter.deinit(allocator);
    try std.testing.expectEqual(@as(u32, 1), quarter.width);
    try std.testing.expectEqual(@as(u32, 2), quarter.height);
}

test "gamma22 policy re-encodes through the LUT" {
    const allocator = std.testing.allocator;
    const encoding: image.Encoding = .{ .described = .{
        .primaries = image.Primaries.srgb,
        .transfer = image.Transfer.gamma22,
        .reference_white = 800000,
        .sdr_white = 800000,
    } };
    const src = [_]u8{ 128, 128, 128, 0 };
    var rgb = try decodeSdr(allocator, &src, 1, 1, 4, .xbgr8888, 0, encoding);
    defer rgb.deinit(allocator);
    try std.testing.expectEqualSlices(u8, &.{ 129, 129, 129 }, rgb.pixels);
}

test "unsupported encodings are rejected clearly" {
    const allocator = std.testing.allocator;
    const src = [_]u8{ 0, 0, 0, 0 };
    try std.testing.expectError(error.ColorMetadataUnavailable, decodeSdr(allocator, &src, 1, 1, 4, .xrgb8888, 0, .unavailable));
    const hlg: image.Encoding = .{ .described = .{ .primaries = 2, .transfer = 6, .reference_white = 800000, .sdr_white = 800000 } };
    try std.testing.expectError(error.UnsupportedTransfer, decodeSdr(allocator, &src, 1, 1, 4, .xrgb8888, 0, hlg));
    const bt1886: image.Encoding = .{ .described = .{ .primaries = 1, .transfer = 5, .reference_white = 800000, .sdr_white = 800000 } };
    try std.testing.expectError(error.UnsupportedTransfer, decodeSdr(allocator, &src, 1, 1, 4, .xrgb8888, 0, bt1886));
    const bt2020_sdr: image.Encoding = .{ .described = .{ .primaries = 2, .transfer = 1, .reference_white = 800000, .sdr_white = 800000 } };
    try std.testing.expectError(error.UnsupportedPrimaries, decodeSdr(allocator, &src, 1, 1, 4, .xrgb8888, 0, bt2020_sdr));
    try std.testing.expectError(error.InvalidBuffer, decodeSdr(allocator, &src, 2, 1, 8, .xrgb8888, 0, .{ .described = .{ .primaries = 1, .transfer = 2, .reference_white = 800000, .sdr_white = 800000 } }));
}

test "HDR 16-bit passthrough widens 10-bit code values exactly" {
    const allocator = std.testing.allocator;
    const encoding: image.Encoding = .{ .described = .{
        .primaries = image.Primaries.bt2020,
        .transfer = image.Transfer.pq,
        .reference_white = 2030000,
        .sdr_white = 2030000,
    } };
    // Two pixels: (R=0,G=512,B=1023) and (R=1023,G=1023,B=0) in xbgr2101010.
    const word0: u32 = 0 | (512 << 10) | (1023 << 20);
    const word1: u32 = 1023 | (1023 << 10) | (0 << 20);
    const src = [_]u8{
        @truncate(word0), @truncate(word0 >> 8), @truncate(word0 >> 16), @truncate(word0 >> 24),
        @truncate(word1), @truncate(word1 >> 8), @truncate(word1 >> 16), @truncate(word1 >> 24),
    };
    var hdr = try decodeHdr16(allocator, &src, 2, 1, 8, .xbgr2101010, 0, encoding);
    defer hdr.deinit(allocator);
    try std.testing.expectEqual(@as(u16, 0), hdr.pixels[0]);
    try std.testing.expectEqual(expand10To16(512), hdr.pixels[1]);
    try std.testing.expectEqual(@as(u16, 65535), hdr.pixels[2]);
    try std.testing.expectEqual(@as(u16, 65535), hdr.pixels[3]);
    try std.testing.expectEqual(@as(u16, 65535), hdr.pixels[4]);
    try std.testing.expectEqual(@as(u16, 0), hdr.pixels[5]);

    // SDR frames refuse HDR passthrough.
    try std.testing.expectError(error.NotHdr, decodeHdr16(allocator, &src, 2, 1, 8, .xbgr2101010, 0, .{ .described = .{ .primaries = 1, .transfer = 1, .reference_white = 800000, .sdr_white = 800000 } }));
    try std.testing.expect(!canExportHdr(.xrgb8888, encoding));
    try std.testing.expect(canExportHdr(.xrgb2101010, encoding));
}
