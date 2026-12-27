//! Capture pixel formats and color-encoding descriptions shared by the engine.
//! All pixel math lives in `color.zig`; this module only defines the data
//! contract so capture, export and tests agree on layout and metadata units.
const std = @import("std");

pub const Format = enum {
    argb8888,
    xrgb8888,
    abgr8888,
    xbgr8888,
    xrgb2101010,
    argb2101010,
    xbgr2101010,
    abgr2101010,

    pub fn is10Bit(self: Format) bool {
        return switch (self) {
            .xrgb2101010, .argb2101010, .xbgr2101010, .abgr2101010 => true,
            else => false,
        };
    }
};

/// Enumeration values from `aqueous_capture_color_v1`.
pub const Primaries = struct {
    pub const srgb: u32 = 1;
    pub const bt2020: u32 = 2;
};

pub const Transfer = struct {
    pub const gamma22: u32 = 1;
    pub const srgb: u32 = 2;
    pub const pq: u32 = 3;
    pub const linear: u32 = 4;
    pub const bt1886: u32 = 5;
};

/// Protocol units: chromaticities are millionths, luminances are 0.0001 cd/m².
pub const MasteringDisplay = struct {
    red_x: u32,
    red_y: u32,
    green_x: u32,
    green_y: u32,
    blue_x: u32,
    blue_y: u32,
    white_x: u32,
    white_y: u32,
    min_luminance: u32,
    max_luminance: u32,
};

/// Protocol units: nits scaled by 10000; zero means unspecified.
pub const ContentLight = struct {
    max_cll: u32,
    max_fall: u32,
};

pub const Encoding = union(enum) {
    unavailable,
    described: Described,

    pub const Described = struct {
        primaries: u32,
        transfer: u32,
        reference_white: u32,
        sdr_white: u32,
        mastering_display: ?MasteringDisplay = null,
        content_light: ?ContentLight = null,
    };

    pub fn isBt2020Pq(self: Encoding) bool {
        return switch (self) {
            .unavailable => false,
            .described => |d| d.primaries == Primaries.bt2020 and d.transfer == Transfer.pq,
        };
    }
};

/// Packed 8-bit sRGB; caller frees `pixels`.
pub const Rgb = struct {
    width: u32,
    height: u32,
    pixels: []u8,

    pub fn deinit(self: *Rgb, allocator: std.mem.Allocator) void {
        allocator.free(self.pixels);
        self.* = undefined;
    }
};

/// Packed RGB with three native-endian u16 channels per pixel; caller frees
/// `pixels`. HDR export passes the PQ code values through without tone mapping.
pub const Rgb16 = struct {
    width: u32,
    height: u32,
    pixels: []u16,

    pub fn deinit(self: *Rgb16, allocator: std.mem.Allocator) void {
        allocator.free(self.pixels);
        self.* = undefined;
    }
};

test "format bit depth classification" {
    try std.testing.expect(!Format.xrgb8888.is10Bit());
    try std.testing.expect(!Format.abgr8888.is10Bit());
    try std.testing.expect(Format.xrgb2101010.is10Bit());
    try std.testing.expect(Format.argb2101010.is10Bit());
    try std.testing.expect(Format.xbgr2101010.is10Bit());
    try std.testing.expect(Format.abgr2101010.is10Bit());
}

test "HDR predicate requires BT.2020 primaries and PQ transfer" {
    const hdr: Encoding = .{ .described = .{ .primaries = 2, .transfer = 3, .reference_white = 2030000, .sdr_white = 2030000 } };
    try std.testing.expect(hdr.isBt2020Pq());
    const srgb_render: Encoding = .{ .described = .{ .primaries = 1, .transfer = 1, .reference_white = 800000, .sdr_white = 800000 } };
    try std.testing.expect(!srgb_render.isBt2020Pq());
    try std.testing.expect(!(@as(Encoding, .unavailable)).isBt2020Pq());
}
