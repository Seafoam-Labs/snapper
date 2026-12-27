//! Snapper-owned settings window (libpearl styled): edits
//! `$XDG_CONFIG_HOME/snapper/config.json` through the atomic settings writer.
const std = @import("std");
const gtk = @import("gtk4");
const gdk = @import("gdk4");
const pearl = @import("libpearl");
const appearance_mod = @import("appearance.zig");
const settings = @import("settings.zig");
const a11y = @import("a11y.zig");

const w = pearl.widgets;
const log = std.log.scoped(.snapper_settings);

const KEY_ESCAPE: c_uint = 0xff1b;

pub const Closed = *const fn (context: *anyopaque, window: *Window) void;

pub const Options = struct {
    allocator: std.mem.Allocator,
    app: *gtk.Application,
    presentation: *appearance_mod.Appearance,
    on_closed: ?Closed = null,
    context: *anyopaque = undefined,
};

pub const Window = struct {
    allocator: std.mem.Allocator,
    app: *gtk.Application,
    window: *gtk.Window,
    status: *gtk.Label,
    action_drop: *gtk.DropDown,
    dir_entry: *gtk.Entry,
    template_entry: *gtk.Entry,
    hdr_switch: *gtk.Switch,
    cursor_switch: *gtk.Switch,
    delay_spin: *gtk.SpinButton,
    notify_switch: *gtk.Switch,
    remember_switch: *gtk.Switch,
    closed: bool = false,
    on_closed: ?Closed,
    context: *anyopaque,

    pub fn present(self: *Window) void {
        self.window.present();
    }

    fn setStatus(self: *Window, text: []const u8) void {
        const z = self.allocator.dupeSentinel(u8, text, 0) catch return;
        defer self.allocator.free(z);
        self.status.setText(z.ptr);
        a11y.announce(self.window.as(gtk.Accessible), z, .medium);
    }

    fn save(self: *Window) void {
        var cfg = settings.load(self.allocator, null) catch blk: {
            break :blk settings.Config.init(self.allocator) catch return;
        };
        defer cfg.deinit(self.allocator);
        cfg.default_action = switch (self.action_drop.getSelected()) {
            1 => .save,
            2 => .preview,
            else => .copy,
        };
        const dir_raw = std.mem.span(self.dir_entry.as(gtk.Editable).getText());
        const dir = std.mem.trim(u8, dir_raw, " \t\r\n");
        cfg.setSaveDir(self.allocator, if (dir.len == 0) null else dir) catch |err| {
            self.fail(err);
            return;
        };
        const template_raw = std.mem.span(self.template_entry.as(gtk.Editable).getText());
        const template = std.mem.trim(u8, template_raw, " \t\r\n");
        cfg.setTemplate(self.allocator, template) catch |err| {
            self.fail(err);
            return;
        };
        cfg.keep_hdr = self.hdr_switch.getActive() != 0;
        cfg.include_cursor = self.cursor_switch.getActive() != 0;
        cfg.delay_secs = @intCast(@max(0, self.delay_spin.getValueAsInt()));
        cfg.notify = self.notify_switch.getActive() != 0;
        cfg.remember_region = self.remember_switch.getActive() != 0;
        settings.save(self.allocator, &cfg, null) catch |err| {
            self.fail(err);
            return;
        };
        const path = settings.configPath(self.allocator) catch null;
        defer if (path) |p| self.allocator.free(p);
        if (path) |p| {
            const msg = std.fmt.allocPrint(self.allocator, "Saved to {s}", .{p}) catch null;
            if (msg) |m| {
                defer self.allocator.free(m);
                self.setStatus(m);
            }
        } else {
            self.setStatus("Settings saved");
        }
    }

    fn fail(self: *Window, err: anyerror) void {
        const msg = std.fmt.allocPrint(self.allocator, "Could not save settings: {s}", .{@errorName(err)}) catch null;
        if (msg) |m| {
            defer self.allocator.free(m);
            self.setStatus(m);
        }
    }
};

pub fn open(options: Options) !*Window {
    const allocator = options.allocator;
    const self = try allocator.create(Window);
    errdefer allocator.destroy(self);

    var loaded = settings.load(allocator, null) catch |err| blk: {
        log.warn("config unreadable ({s}); showing defaults", .{@errorName(err)});
        break :blk try settings.Config.init(allocator);
    };
    defer loaded.deinit(allocator);

    const window = gtk.ApplicationWindow.new(options.app).as(gtk.Window);
    window.setTitle("Snapper Settings");
    window.setDefaultSize(640, 700);
    options.presentation.applyWindow(window.as(gtk.Widget));
    _ = gtk.Window.signals.close_request.connect(window, *Window, onCloseRequest, self, .{});

    const root = gtk.Box.new(.vertical, 12);
    root.as(gtk.Widget).setMarginTop(18);
    root.as(gtk.Widget).setMarginBottom(18);
    root.as(gtk.Widget).setMarginStart(20);
    root.as(gtk.Widget).setMarginEnd(20);
    window.setChild(root.as(gtk.Widget));

    const title = w.label("Snapper", "settings-card-title");
    root.append(title.as(gtk.Widget));
    const subtitle = w.label("Screenshot tool settings", "pearl-secondary");
    root.append(subtitle.as(gtk.Widget));

    const scroll = gtk.ScrolledWindow.new();
    scroll.setPolicy(.never, .automatic);
    scroll.as(gtk.Widget).setVexpand(1);
    scroll.as(gtk.Widget).setHexpand(1);
    const card = w.card();
    scroll.setChild(card.as(gtk.Widget));
    root.append(scroll.as(gtk.Widget));

    const action_names = [_:null]?[*:0]const u8{ "Copy to clipboard", "Save to file", "Show preview" };
    const action_drop = gtk.DropDown.newFromStrings(@ptrCast(&action_names));
    action_drop.as(gtk.Widget).setSizeRequest(200, -1);
    action_drop.setSelected(switch (loaded.default_action) {
        .copy => 0,
        .save => 1,
        .preview => 2,
    });
    w.formRow(card, "Default action", "What background captures do when no -c/-o is given.", action_drop.as(gtk.Widget));

    const dir_entry = gtk.Entry.new();
    dir_entry.as(gtk.Widget).setSizeRequest(320, -1);
    dir_entry.setPlaceholderText("Pictures/Screenshots");
    if (loaded.save_dir) |dir| {
        const z = allocator.dupeSentinel(u8, dir, 0) catch "";
        defer if (z.len > 0) allocator.free(z);
        dir_entry.as(gtk.Editable).setText(z.ptr);
    }
    w.formRow(card, "Save folder", "Leave empty to use the Pictures/Screenshots folder.", dir_entry.as(gtk.Widget));

    const template_entry = gtk.Entry.new();
    template_entry.as(gtk.Widget).setSizeRequest(320, -1);
    const template_z = try allocator.dupeSentinel(u8, loaded.filename_template, 0);
    defer allocator.free(template_z);
    template_entry.as(gtk.Editable).setText(template_z.ptr);
    template_entry.setPlaceholderText("Screenshot-{timestamp}");
    w.formRow(card, "Filename template", "Placeholders: {timestamp}, {date}, {time}, {n}.", template_entry.as(gtk.Widget));

    const hdr_switch = gtk.Switch.new();
    hdr_switch.setActive(@intFromBool(loaded.keep_hdr));
    w.formRow(card, "Keep HDR", "Save 16-bit BT.2020/PQ PNGs on HDR outputs; clipboard stays SDR.", hdr_switch.as(gtk.Widget));

    const cursor_switch = gtk.Switch.new();
    cursor_switch.setActive(@intFromBool(loaded.include_cursor));
    w.formRow(card, "Include cursor", "Composite the pointer into captures.", cursor_switch.as(gtk.Widget));

    const delay_spin = gtk.SpinButton.newWithRange(0, 3600, 1);
    delay_spin.setValue(@floatFromInt(loaded.delay_secs));
    w.formRow(card, "Capture delay (seconds)", "Wait before capturing when -n is not given.", delay_spin.as(gtk.Widget));

    const notify_switch = gtk.Switch.new();
    notify_switch.setActive(@intFromBool(loaded.notify));
    w.formRow(card, "Notifications", "Show a desktop notification after saving or copying.", notify_switch.as(gtk.Widget));

    const remember_switch = gtk.Switch.new();
    remember_switch.setActive(@intFromBool(loaded.remember_region));
    w.formRow(card, "Remember last region", "Reuse the last region selection in logical coordinates.", remember_switch.as(gtk.Widget));

    const status = w.label("", "pearl-secondary");
    status.setXalign(0);
    status.setWrap(1);
    w.name(status.as(gtk.Widget), "Settings status");
    root.append(status.as(gtk.Widget));

    const actions = w.actionFlow(4);
    actions.as(gtk.Widget).setHalign(.end);
    const save_button = gtk.Button.newWithLabel("Save");
    w.name(save_button.as(gtk.Widget), "Save settings");
    save_button.as(gtk.Widget).addCssClass("suggested-action");
    const close_button = gtk.Button.newWithLabel("Close");
    w.name(close_button.as(gtk.Widget), "Close settings");
    actions.insert(save_button.as(gtk.Widget), -1);
    actions.insert(close_button.as(gtk.Widget), -1);
    root.append(actions.as(gtk.Widget));
    window.setDefaultWidget(save_button.as(gtk.Widget));

    self.* = .{
        .allocator = allocator,
        .app = options.app,
        .window = window,
        .status = status,
        .action_drop = action_drop,
        .dir_entry = dir_entry,
        .template_entry = template_entry,
        .hdr_switch = hdr_switch,
        .cursor_switch = cursor_switch,
        .delay_spin = delay_spin,
        .notify_switch = notify_switch,
        .remember_switch = remember_switch,
        .on_closed = options.on_closed,
        .context = options.context,
    };

    _ = gtk.Button.signals.clicked.connect(save_button, *Window, onSaveClicked, self, .{});
    _ = gtk.Button.signals.clicked.connect(close_button, *Window, onCloseClicked, self, .{});
    const keys = gtk.EventControllerKey.new();
    keys.as(gtk.EventController).setPropagationPhase(.capture);
    _ = gtk.EventControllerKey.signals.key_pressed.connect(keys, *Window, onKeyPressed, self, .{});
    window.as(gtk.Widget).addController(keys.as(gtk.EventController));

    window.present();
    return self;
}

fn onCloseRequest(_: *gtk.Window, self: *Window) callconv(.c) c_int {
    if (self.closed) return 0;
    self.closed = true;
    if (self.on_closed) |cb| cb(self.context, self);
    self.allocator.destroy(self);
    return 0;
}

fn onSaveClicked(_: *gtk.Button, self: *Window) callconv(.c) void {
    self.save();
}

fn onCloseClicked(_: *gtk.Button, self: *Window) callconv(.c) void {
    self.window.close();
}

fn onKeyPressed(_: *gtk.EventControllerKey, keyval: c_uint, _: c_uint, _: gdk.ModifierType, self: *Window) callconv(.c) c_int {
    if (keyval == KEY_ESCAPE) {
        self.window.close();
        return 1;
    }
    return 0;
}
