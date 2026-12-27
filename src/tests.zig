//! Unit test root: no display required.
test {
    _ = @import("cli.zig");
    _ = @import("files.zig");
    _ = @import("settings.zig");
    _ = @import("shell_query.zig");
    _ = @import("shot.zig");
    _ = @import("appearance_client.zig");
    _ = @import("appearance.zig");
    _ = @import("engine/image.zig");
    _ = @import("engine/color.zig");
    _ = @import("engine/png.zig");
    _ = @import("engine/png16.zig");
    _ = @import("engine/capture.zig");
    _ = @import("annotate/model.zig");
    _ = @import("annotate/raster.zig");
    _ = @import("selector/geometry.zig");
    _ = @import("selector/outputs.zig");
    _ = @import("selector/selector.zig");
}
