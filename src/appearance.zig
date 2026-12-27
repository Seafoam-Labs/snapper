//! Presentation bootstrap: libpearl styles, the read-only appearance snapshot,
//! and the shell settings-socket subscription that keeps palette, style tokens,
//! custom CSS and reduced-motion in sync. Falls back silently to the default
//! palette when no shell socket is available.
const std = @import("std");
const gtk = @import("gtk4");
const gdk = @import("gdk4");
const gobject = @import("gobject2");
const pearl = @import("libpearl");
const client_mod = @import("appearance_client.zig");
const log = std.log.scoped(.snapper_appearance);
const a = std.heap.c_allocator;

pub const Snapshot = pearl.appearance.Snapshot;

pub const Appearance = struct {
    style: pearl.Style,
    display: *gdk.Display,
    snapshot: Snapshot = .{},
    reduced_motion: bool = false,
    arena: ?std.heap.ArenaAllocator = null,
    overlay: *gtk.CssProvider,
    client: ?*client_mod.Client = null,

    pub fn init() !Appearance {
        if (gtk.initCheck() == 0) return error.DisplayUnavailable;
        pearl.init();
        const display = gdk.Display.getDefault() orelse return error.DisplayUnavailable;
        var self: Appearance = .{
            .style = pearl.Style.init(display),
            .display = display,
            .overlay = gtk.CssProvider.new(),
        };
        // Tokens/custom CSS sit above libpearl's component sheet (USER + 3).
        gtk.StyleContext.addProviderForDisplay(
            display,
            self.overlay.as(gtk.StyleProvider),
            gtk.STYLE_PROVIDER_PRIORITY_USER + 3,
        );
        const dark = prefersDark();
        self.snapshot.variant = if (dark) .dark else .light;
        self.snapshot.palette = if (dark) pearl.theme.dark else pearl.theme.light;
        self.applyCurrent();
        return self;
    }

    pub fn deinit(self: *Appearance) void {
        if (self.client) |client| client.stop();
        self.client = null;
        gtk.StyleContext.removeProviderForDisplay(self.display, self.overlay.as(gtk.StyleProvider));
        self.overlay.unref();
        if (self.arena) |*arena| arena.deinit();
        self.style.deinit();
    }

    /// Starts the non-blocking read-only shell appearance subscription.
    pub fn startSubscription(self: *Appearance) void {
        if (self.client != null) return;
        self.client = client_mod.Client.start(self, onSnapshot);
    }

    fn onSnapshot(context: *anyopaque, value: std.json.Value) void {
        const self: *Appearance = @ptrCast(@alignCast(context));
        self.applyValue(value) catch |err| log.debug("appearance snapshot rejected: {s}", .{@errorName(err)});
    }

    fn applyValue(self: *Appearance, value: std.json.Value) !void {
        var arena = std.heap.ArenaAllocator.init(a);
        errdefer arena.deinit();
        const alloc = arena.allocator();
        var snap = try Snapshot.read(alloc, value);
        try pearl.theme.validate(snap.palette);
        // `read` borrows string slices from the parsed JSON frame; copy them
        // into the persistent arena before the frame is released.
        snap.gtk_name = try alloc.dupe(u8, snap.gtk_name);
        snap.font = try alloc.dupe(u8, snap.font);
        snap.style_css = try alloc.dupe(u8, snap.style_css);
        inline for (@typeInfo(pearl.theme.Palette).@"struct".field_names) |field| {
            @field(snap.palette, field) = try alloc.dupe(u8, @field(snap.palette, field));
        }
        const images = try alloc.alloc(pearl.asset_model.Image, snap.images.len);
        for (snap.images, 0..) |img, i| {
            images[i] = .{
                .id = try alloc.dupe(u8, img.id),
                .digest = try alloc.dupe(u8, img.digest),
                .size = img.size,
                .width = img.width,
                .height = img.height,
            };
        }
        snap.images = images;

        if (self.arena) |*old| old.deinit();
        self.arena = arena;
        self.snapshot = snap;
        self.reduced_motion = snap.reduced_motion;
        self.applyCurrent();
    }

    fn applyCurrent(self: *Appearance) void {
        const scope: [:0]const u8 = if (self.snapshot.variant == .light) "pearl-light" else "pearl-dark";
        self.style.setPalette(scope, self.snapshot.palette);

        const tokens = pearl.style.tokenCss(a, self.snapshot.style_tokens, self.reduced_motion) catch "";
        const tokens_z = a.dupeSentinel(u8, tokens, 0) catch null;
        const scoped_tokens = pearl.theme.scopedCss(a, tokens_z orelse "", scope, self.snapshot.palette) catch null;
        const scoped_custom = pearl.theme.scopedCss(a, self.snapshot.style_css, scope, self.snapshot.palette) catch null;
        const combined = std.fmt.allocPrintSentinel(a, "{s}\n{s}", .{ scoped_tokens orelse "", scoped_custom orelse "" }, 0) catch null;
        if (combined) |css| {
            defer a.free(css);
            self.overlay.loadFromString(css);
        }
        if (scoped_tokens) |s| a.free(s);
        if (scoped_custom) |s| a.free(s);
    }

    /// Applies a committed snapshot value (no ownership of its slices is kept).
    pub fn apply(self: *Appearance, snapshot: Snapshot) void {
        self.snapshot = snapshot;
        self.reduced_motion = snapshot.reduced_motion;
        self.applyCurrent();
    }

    /// Tags a toplevel with the active palette scope.
    pub fn applyWindow(self: *Appearance, widget: *gtk.Widget) void {
        self.style.apply(widget);
    }

    fn prefersDark() bool {
        const settings = gtk.Settings.getDefault() orelse return true;
        var value = std.mem.zeroes(gobject.Value);
        _ = value.init(gobject.typeFromName("gboolean"));
        defer value.unset();
        settings.as(gobject.Object).getProperty("gtk-application-prefer-dark-theme", &value);
        return value.getBoolean() != 0;
    }
};
