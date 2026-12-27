//! Preview window: libpearl-styled surface showing a captured frame with
//! metadata, filename entry and Copy / Save / Save As / Open With / Discard
//! actions. Fully keyboard operable (Ctrl+C, Ctrl+S, Ctrl+Shift+S, Enter, Esc)
//! and accessible (named controls, live status announcements).
const std = @import("std");
const gtk = @import("gtk4");
const gdk = @import("gdk4");
const gio = @import("gio2");
const glib = @import("glib2");
const gobject = @import("gobject2");
const pearl = @import("libpearl");
const shot_mod = @import("shot.zig");
const settings = @import("settings.zig");
const files = @import("files.zig");
const clipboard = @import("clipboard.zig");
const notify_mod = @import("notify.zig");
const appearance_mod = @import("appearance.zig");
const a11y = @import("a11y.zig");
const image = @import("engine/image.zig");

const w = pearl.widgets;
const log = std.log.scoped(.snapper_preview);

const KEY_ESCAPE: c_uint = 0xff1b;
const KEY_RETURN: c_uint = 0xff0d;
const KEY_KP_ENTER: c_uint = 0xff8d;
const KEY_C: c_uint = 'c';
const KEY_S: c_uint = 's';
const KEY_E: c_uint = 'e';

pub const Closed = *const fn (context: *anyopaque, window: *Window) void;

pub const Options = struct {
    allocator: std.mem.Allocator,
    app: *gtk.Application,
    presentation: *appearance_mod.Appearance,
    shot: shot_mod.Shot,
    notify: bool = true,
    print_path: bool = false,
    /// Explicit `-o PATH`; Save writes here while the filename entry is edited.
    explicit_path: ?[]const u8 = null,
    /// Status line shown on open (e.g. actions already performed by the CLI).
    initial_status: ?[]const u8 = null,
    open_annotator: bool = false,
    on_closed: ?Closed = null,
    context: *anyopaque = undefined,
};

pub const Window = struct {
    allocator: std.mem.Allocator,
    app: *gtk.Application,
    presentation: *appearance_mod.Appearance,
    window: *gtk.Window,
    picture: *gtk.Picture,
    meta: *gtk.Label,
    badge: *gtk.Label,
    status: *gtk.Label,
    entry: *gtk.Entry,
    dir_label: *gtk.Label,
    save_button: *gtk.Button,
    annotate_button: *gtk.Button,
    shot: shot_mod.Shot,
    notify: bool,
    print_path: bool,
    explicit_path: ?[:0]const u8,
    initial_name: [:0]const u8,
    texture: ?*gdk.MemoryTexture = null,
    file_dialog: ?*gtk.FileDialog = null,
    closed: bool = false,
    sdr_note: bool = false,
    on_closed: ?Closed,
    context: *anyopaque,

    pub fn open(options: Options) !*Window {
        const allocator = options.allocator;
        const self = try allocator.create(Window);
        errdefer allocator.destroy(self);

        const cfg = settings.load(allocator, null) catch try settings.Config.init(allocator);
        var cfg_owned = cfg;
        defer cfg_owned.deinit(allocator);

        const now = @divTrunc(glib.getRealTime(), 1_000_000);
        var initial_name: [:0]const u8 = undefined;
        var explicit: ?[:0]const u8 = null;
        if (options.explicit_path) |path| {
            const base = std.fs.path.basename(path);
            const stem = if (std.mem.endsWith(u8, base, ".png")) base[0 .. base.len - 4] else base;
            initial_name = try allocator.dupeSentinel(u8, stem, 0);
            explicit = try allocator.dupeSentinel(u8, path, 0);
        } else {
            const expanded = settings.expandTemplate(allocator, cfg_owned.filename_template, now, 0) catch
                try allocator.dupeSentinel(u8, settings.default_template, 0);
            initial_name = expanded;
        }
        errdefer allocator.free(initial_name);
        errdefer if (explicit) |p| allocator.free(p);

        const window = gtk.ApplicationWindow.new(options.app).as(gtk.Window);
        window.setTitle("Screenshot");
        window.setDefaultSize(980, 720);
        options.presentation.applyWindow(window.as(gtk.Widget));
        _ = gtk.Window.signals.close_request.connect(window, *Window, onCloseRequest, self, .{});

        const root = gtk.Box.new(.vertical, 0);
        root.as(gtk.Widget).setHexpand(1);
        root.as(gtk.Widget).setVexpand(1);
        window.setChild(root.as(gtk.Widget));

        // Header: title + HDR badge.
        const header = w.row(12);
        header.as(gtk.Widget).setMarginTop(14);
        header.as(gtk.Widget).setMarginBottom(10);
        header.as(gtk.Widget).setMarginStart(18);
        header.as(gtk.Widget).setMarginEnd(18);
        const title = w.label("Screenshot", "settings-card-title");
        header.append(title.as(gtk.Widget));
        const badge_text = shot_mod.hdrBadge(&options.shot) orelse "";
        const badge = w.label(badge_text, "caption");
        badge.as(gtk.Widget).setVisible(@intFromBool(badge_text.len > 0));
        w.name(badge.as(gtk.Widget), "HDR color information");
        header.append(badge.as(gtk.Widget));
        const spacer = gtk.Box.new(.horizontal, 0);
        spacer.as(gtk.Widget).setHexpand(1);
        header.append(spacer.as(gtk.Widget));
        root.append(header.as(gtk.Widget));

        // Image area.
        const picture = gtk.Picture.new();
        picture.setContentFit(.contain);
        picture.setCanShrink(1);
        picture.setAlternativeText("Captured screenshot preview");
        picture.as(gtk.Widget).setHexpand(1);
        picture.as(gtk.Widget).setVexpand(1);
        picture.as(gtk.Widget).setMarginStart(18);
        picture.as(gtk.Widget).setMarginEnd(18);
        w.name(picture.as(gtk.Widget), "Screenshot preview");
        root.append(picture.as(gtk.Widget));

        // Footer card: metadata, filename, actions.
        const card = w.card();
        card.as(gtk.Widget).setMarginTop(12);
        card.as(gtk.Widget).setMarginBottom(16);
        card.as(gtk.Widget).setMarginStart(18);
        card.as(gtk.Widget).setMarginEnd(18);

        const meta = w.label("", "pearl-secondary");
        meta.setXalign(0);
        meta.setSelectable(1);
        meta.setWrap(1);
        card.append(meta.as(gtk.Widget));

        const name_row = w.row(10);
        name_row.as(gtk.Widget).setMarginTop(10);
        const name_label = w.label("Name", "settings-row-title");
        name_row.append(name_label.as(gtk.Widget));
        const entry = gtk.Entry.new();
        entry.as(gtk.Widget).setHexpand(1);
        entry.setActivatesDefault(1);
        entry.as(gtk.Editable).setText(initial_name.ptr);
        w.name(entry.as(gtk.Widget), "Filename");
        entry.as(gtk.Widget).setTooltipText("Filename without extension; saved in the configured folder");
        name_row.append(entry.as(gtk.Widget));
        card.append(name_row.as(gtk.Widget));

        const dir_label = w.label("", "dim-label");
        dir_label.setXalign(0);
        dir_label.setEllipsize(.middle);
        w.name(dir_label.as(gtk.Widget), "Save folder");
        card.append(dir_label.as(gtk.Widget));

        const status = w.label("", "pearl-secondary");
        status.setXalign(0);
        status.setWrap(1);
        status.setSelectable(1);
        card.append(status.as(gtk.Widget));

        const actions = w.actionFlow(6);
        actions.as(gtk.Widget).setMarginTop(12);
        const copy_button = actionButton("Copy", "Copy PNG to clipboard", "Copy the screenshot to the clipboard");
        const save_button = actionButton("Save", "Save PNG", "Save the screenshot to the configured folder");
        const save_as_button = actionButton("Save As…", "Save As", "Choose where to save the screenshot");
        const annotate_button = actionButton("Annotate…", "Annotate", "Draw arrows, shapes and blur on the screenshot");
        const open_button = actionButton("Open With…", "Open With", "Save and open the PNG in the default image viewer");
        const discard_button = actionButton("Discard", "Discard", "Close without saving");
        for ([_]*gtk.Button{ copy_button, save_button, save_as_button, annotate_button, open_button, discard_button }) |button| {
            actions.insert(button.as(gtk.Widget), -1);
        }
        card.append(actions.as(gtk.Widget));
        root.append(card.as(gtk.Widget));

        self.* = .{
            .allocator = allocator,
            .app = options.app,
            .presentation = options.presentation,
            .window = window,
            .picture = picture,
            .meta = meta,
            .badge = badge,
            .status = status,
            .entry = entry,
            .dir_label = dir_label,
            .save_button = save_button,
            .annotate_button = annotate_button,
            .shot = options.shot,
            .notify = options.notify,
            .print_path = options.print_path,
            .explicit_path = explicit,
            .initial_name = initial_name,
            .on_closed = options.on_closed,
            .context = options.context,
        };
        if (explicit) |p| {
            if (std.fs.path.dirname(p)) |dir| self.setDirText(dir) else self.setDirText(".");
        } else if (files.dirForConfig(allocator, &cfg_owned)) |dir| {
            defer allocator.free(dir);
            self.setDirText(dir);
        } else |_| {
            self.setDirText("Pictures/Screenshots");
        }

        // Preselect the configured default action's button.
        switch (cfg_owned.default_action) {
            .copy => copy_button.as(gtk.Widget).addCssClass("suggested-action"),
            .save => save_button.as(gtk.Widget).addCssClass("suggested-action"),
            .preview => save_button.as(gtk.Widget).addCssClass("suggested-action"),
        }
        window.setDefaultWidget(save_button.as(gtk.Widget));

        _ = gtk.Button.signals.clicked.connect(copy_button, *Window, onCopyClicked, self, .{});
        _ = gtk.Button.signals.clicked.connect(save_button, *Window, onSaveClicked, self, .{});
        _ = gtk.Button.signals.clicked.connect(save_as_button, *Window, onSaveAsClicked, self, .{});
        _ = gtk.Button.signals.clicked.connect(annotate_button, *Window, onAnnotateClicked, self, .{});
        _ = gtk.Button.signals.clicked.connect(open_button, *Window, onOpenClicked, self, .{});
        _ = gtk.Button.signals.clicked.connect(discard_button, *Window, onDiscardClicked, self, .{});

        const keys = gtk.EventControllerKey.new();
        keys.as(gtk.EventController).setPropagationPhase(.capture);
        _ = gtk.EventControllerKey.signals.key_pressed.connect(keys, *Window, onKeyPressed, self, .{});
        window.as(gtk.Widget).addController(keys.as(gtk.EventController));

        try self.refresh();
        if (options.initial_status) |text| {
            self.setStatus(text);
        } else if (self.shot.saved_path) |path| {
            const msg = std.fmt.allocPrint(allocator, "Saved to {s}", .{path}) catch null;
            if (msg) |m| {
                defer allocator.free(m);
                self.setStatus(m);
            }
        }
        window.present();
        _ = save_button.as(gtk.Widget).grabFocus();
        if (options.open_annotator) self.annotate();
        return self;
    }

    pub fn present(self: *Window) void {
        self.window.present();
    }

    fn setDirText(self: *Window, dir: []const u8) void {
        const z = self.allocator.dupeSentinel(u8, dir, 0) catch return;
        defer self.allocator.free(z);
        const text = std.fmt.allocPrintSentinel(self.allocator, "Folder: {s}", .{z}, 0) catch return;
        defer self.allocator.free(text);
        self.dir_label.setText(text.ptr);
    }

    fn setStatus(self: *Window, text: []const u8) void {
        const z = self.allocator.dupeSentinel(u8, text, 0) catch return;
        defer self.allocator.free(z);
        self.status.setText(z.ptr);
        announce(self.window, z);
    }

    fn refresh(self: *Window) !void {
        var preview = try shot_mod.previewImage(self.allocator, &self.shot.sdr, 1600);
        defer preview.deinit(self.allocator);
        const rgba = try rgbToRgba(self.allocator, &preview);
        defer self.allocator.free(rgba);
        const bytes = glib.Bytes.new(rgba.ptr, rgba.len);
        defer bytes.unref();
        const texture = gdk.MemoryTexture.new(
            @intCast(preview.width),
            @intCast(preview.height),
            .r8g8b8a8_premultiplied,
            bytes,
            @as(usize, preview.width) * 4,
        );
        if (self.texture) |old| old.unref();
        self.texture = texture;
        self.picture.setPaintable(texture.as(gdk.Paintable));

        const meta = try shot_mod.describe(self.allocator, &self.shot);
        defer self.allocator.free(meta);
        const extra: []const u8 = if (self.sdr_note) " · annotations exported as 8-bit SDR" else "";
        const line = try std.fmt.allocPrintSentinel(self.allocator, "{s}{s}", .{ meta, extra }, 0);
        defer self.allocator.free(line);
        self.meta.setText(line.ptr);

        if (shot_mod.hdrBadge(&self.shot)) |badge_text| {
            self.badge.setText(badge_text.ptr);
            self.badge.as(gtk.Widget).setVisible(1);
        } else {
            self.badge.as(gtk.Widget).setVisible(0);
        }
    }

    /// Replaces the SDR rendition after annotation; HDR is dropped (annotated
    /// output stays 8-bit SDR) and noted in the metadata line.
    pub fn replaceSdr(self: *Window, rgb: image.Rgb) void {
        self.shot.sdr.deinit(self.allocator);
        self.shot.sdr = rgb;
        if (self.shot.hdr) |*h| {
            h.deinit(self.allocator);
            self.shot.hdr = null;
        }
        self.shot.encoding = .unavailable;
        self.sdr_note = true;
        self.refresh() catch |err| log.warn("preview refresh failed: {s}", .{@errorName(err)});
        self.setStatus("Annotations applied · saved as 8-bit SDR");
    }

    fn copy(self: *Window) void {
        const bytes = self.shot.sdrPng() catch |err| {
            self.fail("Copy", err);
            return;
        };
        defer self.allocator.free(bytes);
        clipboard.copyPng(bytes) catch |err| {
            self.fail("Copy", err);
            return;
        };
        self.setStatus("Copied to clipboard");
        if (self.notify) notify_mod.send(self.allocator, "Screenshot copied", "") catch {};
    }

    fn save(self: *Window) bool {
        const name_raw = self.entry.as(gtk.Editable).getText();
        const name = std.mem.span(name_raw);
        var cfg = settings.load(self.allocator, null) catch blk: {
            break :blk settings.Config.init(self.allocator) catch return false;
        };
        defer cfg.deinit(self.allocator);
        const path: [:0]const u8 = blk: {
            if (self.explicit_path) |explicit| {
                if (std.mem.eql(u8, name, self.initial_name)) {
                    break :blk self.allocator.dupeSentinel(u8, explicit, 0) catch {
                        self.setStatus("Could not save: out of memory");
                        return false;
                    };
                }
            }
            const dir = files.dirForConfig(self.allocator, &cfg) catch |err| {
                self.fail("Save", err);
                return false;
            };
            defer self.allocator.free(dir);
            break :blk files.namedSavePath(self.allocator, dir, name) catch |err| {
                self.fail("Save", err);
                return false;
            };
        };
        defer self.allocator.free(path);
        self.writeTo(path);
        return true;
    }

    fn writeTo(self: *Window, path: [:0]const u8) void {
        const bytes = self.shot.savePng() catch |err| {
            self.fail("Encode", err);
            return;
        };
        defer self.allocator.free(bytes);
        files.writeFile(path, bytes) catch |err| {
            self.fail("Save", err);
            return;
        };
        if (self.shot.hdr_fallback and self.shot.hdr_requested and !self.sdr_note) {
            log.warn("HDR export unavailable for this capture; wrote SDR PNG", .{});
            if (self.notify) notify_mod.send(self.allocator, "HDR unavailable", "Saved the SDR rendition instead") catch {};
        }
        self.shot.setSavedPath(path) catch {};
        const msg = std.fmt.allocPrint(self.allocator, "Saved to {s}", .{path}) catch null;
        if (msg) |m| {
            defer self.allocator.free(m);
            self.setStatus(m);
        }
        if (self.notify) notify_mod.send(self.allocator, "Screenshot saved", path) catch {};
        if (self.print_path) glib.print("%s\n", path.ptr);
    }

    fn fail(self: *Window, what: []const u8, err: anyerror) void {
        log.warn("{s} failed: {s}", .{ what, @errorName(err) });
        const msg = std.fmt.allocPrint(self.allocator, "{s} failed: {s}", .{ what, @errorName(err) }) catch null;
        if (msg) |m| {
            defer self.allocator.free(m);
            self.setStatus(m);
        }
    }

    fn saveAs(self: *Window) void {
        if (self.file_dialog != null) return;
        var cfg = settings.load(self.allocator, null) catch settings.Config.init(self.allocator) catch return;
        defer cfg.deinit(self.allocator);
        const dialog = gtk.FileDialog.new();
        dialog.setTitle("Save screenshot");
        const name_raw = self.entry.as(gtk.Editable).getText();
        const name = std.mem.span(name_raw);
        const name_z = std.fmt.allocPrintSentinel(self.allocator, "{s}.png", .{if (std.mem.endsWith(u8, name, ".png")) name[0 .. name.len - 4] else name}, 0) catch return;
        defer self.allocator.free(name_z);
        dialog.setInitialName(name_z.ptr);
        if (files.dirForConfig(self.allocator, &cfg)) |dir| {
            defer self.allocator.free(dir);
            const folder = gio.File.newForPath(dir.ptr);
            dialog.setInitialFolder(folder);
            folder.unref();
        } else |_| {}
        self.file_dialog = dialog;
        dialog.save(self.window, null, onSaveAsFinished, self);
    }

    fn finishSaveAs(self: *Window, result: *gio.AsyncResult) void {
        const dialog = self.file_dialog orelse return;
        self.file_dialog = null;
        defer dialog.unref();
        var err: ?*glib.Error = null;
        const file = dialog.saveFinish(result, &err) orelse {
            if (err) |e| {
                const cancelled = e.matches(gio.ioErrorQuark(), @backingInt(gio.IOErrorEnum.cancelled)) != 0 or
                    e.matches(gtk.DialogError.quark(), @backingInt(gtk.DialogError.dismissed)) != 0;
                e.free();
                if (cancelled) return;
            }
            self.setStatus("Save As cancelled");
            return;
        };
        defer file.unref();
        const path_raw = gio.File.getPath(file) orelse {
            self.setStatus("Save As: only local files are supported");
            return;
        };
        defer glib.free(path_raw);
        const raw = std.mem.span(path_raw);
        const final: [:0]const u8 = if (std.mem.endsWith(u8, raw, ".png"))
            self.allocator.dupeSentinel(u8, raw, 0) catch return
        else
            std.fmt.allocPrintSentinel(self.allocator, "{s}.png", .{raw}, 0) catch return;
        defer self.allocator.free(final);
        self.writeTo(final);
    }

    fn openWith(self: *Window) void {
        if (self.shot.saved_path == null) {
            if (!self.save()) return;
        }
        const path = self.shot.saved_path orelse return;
        const path_z = self.allocator.dupeSentinel(u8, path, 0) catch return;
        defer self.allocator.free(path_z);
        const file = gio.File.newForPath(path_z.ptr);
        defer file.unref();
        const uri = gio.File.getUri(file);
        defer glib.free(uri);
        var err: ?*glib.Error = null;
        const ok = gio.AppInfo.launchDefaultForUri(uri, null, &err);
        if (err) |e| e.free();
        if (ok == 0) {
            self.setStatus("No application available to open the image");
        } else {
            self.setStatus("Opened in the default image viewer");
        }
    }

    fn annotate(self: *Window) void {
        const editor = @import("annotate/editor.zig");
        const sdr = image.Rgb{
            .width = self.shot.sdr.width,
            .height = self.shot.sdr.height,
            .pixels = self.allocator.dupe(u8, self.shot.sdr.pixels) catch return,
        };
        editor.open(.{
            .allocator = self.allocator,
            .app = self.app,
            .presentation = self.presentation,
            .image = sdr,
            .on_apply = onAnnotationApplied,
            .on_cancel = onAnnotationCancelled,
            .context = self,
        }) catch |err| {
            var owned = sdr;
            owned.deinit(self.allocator);
            self.fail("Annotate", err);
        };
    }

    fn onAnnotationApplied(context: *anyopaque, rgb: image.Rgb) void {
        const self: *Window = @ptrCast(@alignCast(context));
        self.replaceSdr(rgb);
    }

    fn onAnnotationCancelled(context: *anyopaque) void {
        const self: *Window = @ptrCast(@alignCast(context));
        if (!self.closed) self.window.present();
    }

    fn onCloseRequest(_: *gtk.Window, self: *Window) callconv(.c) c_int {
        self.cleanup();
        return 0;
    }

    fn cleanup(self: *Window) void {
        if (self.closed) return;
        self.closed = true;
        if (self.file_dialog) |dialog| {
            dialog.unref();
            self.file_dialog = null;
        }
        if (self.texture) |texture| {
            texture.unref();
            self.texture = null;
        }
        self.shot.deinit();
        if (self.explicit_path) |p| self.allocator.free(p);
        self.allocator.free(self.initial_name);
        if (self.on_closed) |cb| cb(self.context, self);
        self.allocator.destroy(self);
    }
};

fn actionButton(label_text: [:0]const u8, accessible: [:0]const u8, tooltip: [:0]const u8) *gtk.Button {
    const button = gtk.Button.newWithLabel(label_text.ptr);
    w.name(button.as(gtk.Widget), accessible.ptr);
    button.as(gtk.Widget).setTooltipText(tooltip.ptr);
    return button;
}

fn announce(window: *gtk.Window, text: [:0]const u8) void {
    a11y.announce(window.as(gtk.Accessible), text, .medium);
}

fn rgbToRgba(allocator: std.mem.Allocator, rgb: *const image.Rgb) ![]u8 {
    const count = @as(usize, rgb.width) * rgb.height;
    const out = try allocator.alloc(u8, count * 4);
    errdefer allocator.free(out);
    for (0..count) |i| {
        const s = i * 3;
        const d = i * 4;
        out[d] = rgb.pixels[s];
        out[d + 1] = rgb.pixels[s + 1];
        out[d + 2] = rgb.pixels[s + 2];
        out[d + 3] = 255;
    }
    return out;
}

fn onCopyClicked(_: *gtk.Button, self: *Window) callconv(.c) void {
    self.copy();
}
fn onSaveClicked(_: *gtk.Button, self: *Window) callconv(.c) void {
    _ = self.save();
}
fn onSaveAsClicked(_: *gtk.Button, self: *Window) callconv(.c) void {
    self.saveAs();
}
fn onAnnotateClicked(_: *gtk.Button, self: *Window) callconv(.c) void {
    self.annotate();
}
fn onOpenClicked(_: *gtk.Button, self: *Window) callconv(.c) void {
    self.openWith();
}
fn onDiscardClicked(_: *gtk.Button, self: *Window) callconv(.c) void {
    self.window.close();
}
fn onSaveAsFinished(_: ?*gobject.Object, result: *gio.AsyncResult, data: ?*anyopaque) callconv(.c) void {
    const self: *Window = @ptrCast(@alignCast(data.?));
    self.finishSaveAs(result);
}

fn onKeyPressed(_: *gtk.EventControllerKey, keyval: c_uint, _: c_uint, state: gdk.ModifierType, self: *Window) callconv(.c) c_int {
    const ctrl = state.control_mask;
    const shift = state.shift_mask;
    if (ctrl and (keyval == KEY_C or keyval == 'C')) {
        self.copy();
        return 1;
    }
    if (ctrl and shift and (keyval == KEY_S or keyval == 'S')) {
        self.saveAs();
        return 1;
    }
    if (ctrl and (keyval == KEY_S or keyval == 'S')) {
        _ = self.save();
        return 1;
    }
    if (ctrl and (keyval == KEY_E or keyval == 'E')) {
        self.annotate();
        return 1;
    }
    if (keyval == KEY_RETURN or keyval == KEY_KP_ENTER) {
        _ = self.save();
        return 1;
    }
    if (keyval == KEY_ESCAPE) {
        self.window.close();
        return 1;
    }
    return 0;
}
