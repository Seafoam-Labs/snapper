//! snapper — screenshot tool for the Aqueous desktop.
//! Fullscreen, region (logical-coordinate selector), active-window and
//! window-under-cursor capture with SDR/HDR export, preview window, settings
//! and annotation editor.
const std = @import("std");
const builtin = @import("builtin");
const gtk = @import("gtk4");
const gio = @import("gio2");
const glib = @import("glib2");
const build_options = @import("build_options");
const cli = @import("cli.zig");
const appearance = @import("appearance.zig");
const capture = @import("engine/capture.zig");
const shot_mod = @import("shot.zig");
const clipboard = @import("clipboard.zig");
const notify_mod = @import("notify.zig");
const files = @import("files.zig");
const settings = @import("settings.zig");
const shell_query = @import("shell_query.zig");
const preview = @import("preview.zig");
const settings_window = @import("settings_window.zig");
const selector = @import("selector/selector.zig");
const geometry = @import("selector/geometry.zig");

const log = std.log.scoped(.snapper);

pub const std_options: std.Options = .{ .log_level = .info };

const App = struct {
    allocator: std.mem.Allocator,
    app: ?*gtk.Application = null,
    presentation: ?*appearance.Appearance = null,
    preview: ?*preview.Window = null,
    settings_window: ?*settings_window.Window = null,

    fn ensureAppearance(self: *App) !*appearance.Appearance {
        if (self.presentation) |p| return p;
        const p = try self.allocator.create(appearance.Appearance);
        errdefer self.allocator.destroy(p);
        p.* = try appearance.Appearance.init();
        p.startSubscription();
        self.presentation = p;
        return p;
    }
};

const Pending = struct {
    want_preview: bool = false,
    annotate: bool = false,
    copy: bool = false,
    save: bool = false,
    explicit_path: ?[:0]const u8 = null,
    notify: bool = true,
    print_path: bool = false,

    fn deinit(self: *Pending, allocator: std.mem.Allocator) void {
        if (self.explicit_path) |p| allocator.free(p);
        self.explicit_path = null;
    }
};

const RegionContext = struct {
    app: *App,
    pending: Pending,
};

fn notifySend(allocator: std.mem.Allocator, summary: []const u8, body: []const u8) void {
    notify_mod.send(allocator, summary, body) catch {};
}

fn captureFailure(state: *App, pending: *const Pending, message: []const u8, detail: []const u8) c_int {
    log.err("{s}: {s}", .{ message, detail });
    if (pending.notify) notifySend(state.allocator, message, detail);
    return 1;
}

/// Target output for a fullscreen capture without an explicit
/// `--fullscreen=OUTPUT`: the focused window's output, then the output under
/// the pointer. Returns null to keep the capture engine's first-output
/// fallback when no output can be resolved.
fn resolveFullscreenOutput(allocator: std.mem.Allocator) ?[]u8 {
    if (shell_query.focusedWindowOutput(allocator)) |name| return name else |err| {
        log.debug("focused window output unavailable: {s}", .{@errorName(err)});
    }
    if (shell_query.pointerOutput(allocator)) |name| return name else |err| {
        log.debug("pointer output unavailable: {s}", .{@errorName(err)});
    }
    return null;
}

/// Runs -c/-o on the captured shot (when requested), opens the preview window
/// or finishes in background. Takes ownership of `shot`.
fn finishShot(state: *App, pending: *const Pending, shot_in: shot_mod.Shot, region: geometry.Rect) c_int {
    _ = region;
    const allocator = state.allocator;
    var shot = shot_in;
    var copied = false;
    var saved = false;
    var failed = false;

    if (pending.copy) {
        if (shot.sdrPng()) |bytes| {
            defer allocator.free(bytes);
            if (clipboard.copyPng(bytes)) |_| {
                copied = true;
            } else |err| {
                log.err("clipboard failed: {s}", .{@errorName(err)});
                failed = true;
            }
        } else |err| {
            log.err("PNG encoding failed: {s}", .{@errorName(err)});
            failed = true;
        }
    }
    if (pending.save) {
        const target: ?[:0]const u8 = if (pending.explicit_path) |explicit|
            allocator.dupeSentinel(u8, explicit, 0) catch null
        else blk: {
            var cfg = settings.load(allocator, null) catch settings.Config.init(allocator) catch break :blk null;
            defer cfg.deinit(allocator);
            break :blk files.configuredSavePath(allocator, &cfg) catch |err| {
                log.err("save path failed: {s}", .{@errorName(err)});
                break :blk null;
            };
        };
        if (target) |path| {
            defer allocator.free(path);
            if (shot.savePng()) |bytes| {
                defer allocator.free(bytes);
                if (files.writeFile(path, bytes)) |_| {
                    shot.setSavedPath(path) catch {};
                    saved = true;
                    if (pending.print_path) glib.print("%s\n", path.ptr);
                } else |err| {
                    log.err("save failed: {s}", .{@errorName(err)});
                    failed = true;
                }
            } else |err| {
                log.err("encode failed: {s}", .{@errorName(err)});
                failed = true;
            }
        } else {
            failed = true;
        }
    }
    if (shot.hdr_requested and shot.hdr_fallback) {
        log.warn("HDR export unavailable for this capture; using SDR rendition", .{});
        if (pending.notify) notifySend(allocator, "HDR unavailable", "Saved the SDR rendition instead");
    }

    if (pending.want_preview) {
        const presentation = state.presentation orelse {
            shot.deinit();
            return 1;
        };
        var initial: ?[]u8 = null;
        defer if (initial) |m| allocator.free(m);
        if (saved and copied) {
            initial = std.fmt.allocPrint(allocator, "Saved to {s} and copied", .{shot.saved_path.?}) catch null;
        } else if (saved) {
            initial = std.fmt.allocPrint(allocator, "Saved to {s}", .{shot.saved_path.?}) catch null;
        } else if (copied) {
            initial = allocator.dupe(u8, "Copied to clipboard") catch null;
        } else if (failed) {
            initial = allocator.dupe(u8, "Action failed; see log") catch null;
        }
        const win = preview.Window.open(.{
            .allocator = allocator,
            .app = state.app.?,
            .presentation = presentation,
            .shot = shot,
            .notify = pending.notify,
            .print_path = pending.print_path,
            .explicit_path = pending.explicit_path,
            .initial_status = initial,
            .open_annotator = pending.annotate,
            .on_closed = onPreviewClosed,
            .context = state,
        }) catch |err| {
            shot.deinit();
            log.err("preview failed: {s}", .{@errorName(err)});
            if (pending.notify) notifySend(allocator, "Screenshot failed", @errorName(err));
            return 1;
        };
        state.preview = win;
        return if (failed) 1 else 0;
    }

    if (pending.notify) {
        if (saved and copied) {
            notifySend(allocator, "Screenshot saved and copied", shot.saved_path orelse "");
        } else if (saved) {
            notifySend(allocator, "Screenshot saved", shot.saved_path orelse "");
        } else if (copied) {
            notifySend(allocator, "Screenshot copied", "");
        }
    }
    shot.deinit();
    return if (failed) 1 else 0;
}

fn onPreviewClosed(context: *anyopaque, window: *preview.Window) void {
    const state: *App = @ptrCast(@alignCast(context));
    if (state.preview == window) state.preview = null;
}

fn onSettingsClosed(context: *anyopaque, window: *settings_window.Window) void {
    const state: *App = @ptrCast(@alignCast(context));
    if (state.settings_window == window) state.settings_window = null;
}

fn onRegionCaptured(context: *anyopaque, shot: shot_mod.Shot, region: geometry.Rect) void {
    const rc: *RegionContext = @ptrCast(@alignCast(context));
    const allocator = rc.app.allocator;
    _ = finishShot(rc.app, &rc.pending, shot, region);
    rc.pending.deinit(allocator);
    allocator.destroy(rc);
}

fn onRegionCancelled(context: *anyopaque) void {
    const rc: *RegionContext = @ptrCast(@alignCast(context));
    log.info("region selection cancelled", .{});
    const allocator = rc.app.allocator;
    rc.pending.deinit(allocator);
    allocator.destroy(rc);
}

fn onRegionError(context: *anyopaque, err: anyerror) void {
    const rc: *RegionContext = @ptrCast(@alignCast(context));
    const allocator = rc.app.allocator;
    log.err("region capture failed: {s}", .{@errorName(err)});
    if (rc.pending.notify) notifySend(allocator, "Screenshot failed", @errorName(err));
    rc.pending.deinit(allocator);
    allocator.destroy(rc);
}

fn openSettings(state: *App) c_int {
    const presentation = state.ensureAppearance() catch |err| {
        log.err("cannot initialize display: {s}", .{@errorName(err)});
        return 1;
    };
    if (state.settings_window) |win| {
        win.present();
        return 0;
    }
    const win = settings_window.open(.{
        .allocator = state.allocator,
        .app = state.app.?,
        .presentation = presentation,
        .on_closed = onSettingsClosed,
        .context = state,
    }) catch |err| {
        log.err("settings window failed: {s}", .{@errorName(err)});
        return 1;
    };
    state.settings_window = win;
    return 0;
}

fn runCaptureFlow(state: *App, opts: cli.Options) c_int {
    const allocator = state.allocator;
    const presentation = state.ensureAppearance() catch |err| {
        log.err("cannot initialize display: {s}", .{@errorName(err)});
        if (opts.notify) notifySend(allocator, "Screenshot failed", @errorName(err));
        return 1;
    };
    presentation.startSubscription();

    var cfg = settings.load(allocator, null) catch blk: {
        log.warn("config unreadable; using defaults", .{});
        break :blk settings.Config.init(allocator) catch return 1;
    };
    defer cfg.deinit(allocator);

    const keep_hdr = opts.hdr or cfg.keep_hdr;
    const include_cursor = opts.cursor or cfg.include_cursor;
    const notify_enabled = opts.notify and cfg.notify;
    const delay = if (opts.delay_set) opts.delay_secs else cfg.delay_secs;
    if (delay != 0) glib.usleep(@as(c_ulong, delay) * 1_000_000);

    var pending: Pending = .{
        .want_preview = !opts.background,
        .notify = notify_enabled,
        .print_path = opts.print_path,
    };
    defer pending.deinit(allocator);
    if (opts.action_given) {
        pending.copy = opts.copy;
        pending.save = opts.save;
    } else if (opts.background) {
        // Background captures without explicit flags follow the configured
        // default post-capture action (preview degrades to copy).
        switch (cfg.default_action) {
            .copy, .preview => pending.copy = true,
            .save => pending.save = true,
        }
    }
    if (opts.annotate and !opts.background) pending.annotate = true;
    if (opts.save_path) |path| {
        pending.explicit_path = files.resolvePath(allocator, path) catch |err| {
            log.err("invalid save path: {s}", .{@errorName(err)});
            return 2;
        };
    }

    switch (opts.mode) {
        .region => {
            const ctx = allocator.create(RegionContext) catch {
                if (pending.notify) notifySend(allocator, "Screenshot failed", "OutOfMemory");
                return 1;
            };
            const moved = pending;
            pending.explicit_path = null;
            ctx.* = .{ .app = state, .pending = moved };
            _ = selector.open(.{
                .allocator = allocator,
                .app = state.app.?,
                .presentation = presentation,
                .keep_hdr = keep_hdr,
                .include_cursor = include_cursor,
                .remembered = if (cfg.remembered_region) |r| geometry.Rect{ .x = r.x, .y = r.y, .width = r.width, .height = r.height } else null,
                .remember = cfg.remember_region,
                .on_captured = onRegionCaptured,
                .on_cancelled = onRegionCancelled,
                .on_error = onRegionError,
                .context = ctx,
            }) catch |err| {
                log.err("selector failed: {s}", .{@errorName(err)});
                if (ctx.pending.notify) notifySend(allocator, "Screenshot failed", @errorName(err));
                ctx.pending.deinit(allocator);
                allocator.destroy(ctx);
                return 1;
            };
            return 0;
        },
        .active_window, .window_under_cursor => {
            const win = if (opts.mode == .active_window)
                shell_query.activeWindow(allocator) catch |err| {
                    const detail = if (err == error.NoFocusedWindow) "No focused window" else @errorName(err);
                    return captureFailure(state, &pending, "Screenshot failed", detail);
                }
            else
                shell_query.windowUnderCursor(allocator) catch |err| {
                    const detail = if (err == error.CursorPositionUnavailable)
                        "The compositor does not expose the pointer position; use -a or -r"
                    else if (err == error.NoWindowUnderCursor)
                        "No window under the pointer"
                    else
                        @errorName(err);
                    return captureFailure(state, &pending, "Screenshot failed", detail);
                };
            defer {
                allocator.free(win.id);
                allocator.free(win.title);
                allocator.free(win.app_id);
                allocator.free(win.output);
            }
            var cap = capture.capture(allocator, .{
                .toplevel_id = win.id,
                .paint_cursors = false,
                .prefer_hdr = false,
            }) catch |err| return captureFailure(state, &pending, "Screenshot failed", @errorName(err));
            var shot = shot_mod.fromCapture(allocator, &cap, false, win.title) catch |err| {
                return captureFailure(state, &pending, "Screenshot failed", @errorName(err));
            };
            if (keep_hdr) {
                shot.hdr_requested = true;
                shot.hdr_fallback = true; // window scene sources are SDR
            }
            return finishShot(state, &pending, shot, .{ .x = 0, .y = 0, .width = 0, .height = 0 });
        },
        .fullscreen => {
            const auto_output = if (opts.output_name == null) resolveFullscreenOutput(allocator) else null;
            defer if (auto_output) |name| allocator.free(name);
            var target_output: ?[]const u8 = opts.output_name;
            if (target_output == null) {
                if (auto_output) |name| target_output = name;
            }
            var cap = capture.capture(allocator, .{
                .output_name = target_output,
                .paint_cursors = include_cursor,
                .prefer_hdr = keep_hdr,
            }) catch |err| blk: {
                // The focused window can move or close between the query and
                // the capture; fall back to the first output instead of failing.
                if (auto_output != null and err == error.OutputNotFound) {
                    log.warn("focused output '{s}' is unavailable; capturing the first output", .{auto_output.?});
                    target_output = null;
                    break :blk capture.capture(allocator, .{
                        .output_name = null,
                        .paint_cursors = include_cursor,
                        .prefer_hdr = keep_hdr,
                    }) catch |fallback_err| return captureFailure(state, &pending, "Screenshot failed", @errorName(fallback_err));
                }
                return captureFailure(state, &pending, "Screenshot failed", @errorName(err));
            };
            const label = target_output orelse "Fullscreen";
            const shot = shot_mod.fromCapture(allocator, &cap, keep_hdr, label) catch |err| {
                return captureFailure(state, &pending, "Screenshot failed", @errorName(err));
            };
            return finishShot(state, &pending, shot, .{ .x = 0, .y = 0, .width = 0, .height = 0 });
        },
    }
}

fn onCommandLine(_: *gio.Application, cmdline: *gio.ApplicationCommandLine, state: *App) callconv(.c) c_int {
    var argc: c_int = 0;
    const raw = gio.ApplicationCommandLine.getArguments(cmdline, &argc);
    const count: usize = @intCast(@max(0, argc));
    const args = state.allocator.alloc([]const u8, count) catch {
        glib.strfreev(@ptrCast(raw));
        return 1;
    };
    defer state.allocator.free(args);
    for (0..count) |i| args[i] = std.mem.span(raw[i]);
    defer glib.strfreev(@ptrCast(raw));
    return runCli(state, if (count > 0) args[1..] else &.{});
}

fn runCli(state: *App, args: []const []const u8) c_int {
    const opts = cli.parse(args) catch |err| {
        log.err("invalid arguments ({s}); try 'snapper-shot --help'", .{@errorName(err)});
        return 2;
    };
    if (opts.help) {
        glib.print("%s", cli.usage.ptr);
        return 0;
    }
    if (opts.version) {
        const line = std.fmt.allocPrintSentinel(state.allocator, "snapper-shot {s} (Zig {s})\n", .{ build_options.version, builtin.zig_version_string }, 0) catch return 1;
        defer state.allocator.free(line);
        glib.print("%s", line.ptr);
        return 0;
    }
    if (opts.settings) return openSettings(state);
    return runCaptureFlow(state, opts);
}

fn onActivate(_: *gio.Application, state: *App) callconv(.c) void {
    const opts = cli.parse(&.{}) catch return;
    _ = runCaptureFlow(state, opts);
}

pub fn main(init: std.process.Init) void {
    const allocator = std.heap.c_allocator;
    const args = init.minimal.args.toSlice(init.arena.allocator()) catch {
        log.err("unable to read arguments", .{});
        std.process.exit(2);
    };
    // Print help/version and report parse errors without requiring a display.
    if (args.len > 1) {
        if (cli.parse(args[1..])) |early| {
            if (early.help) {
                glib.print("%s", cli.usage.ptr);
                return;
            }
            if (early.version) {
                const line = std.fmt.allocPrintSentinel(allocator, "snapper-shot {s} (Zig {s})\n", .{ build_options.version, builtin.zig_version_string }, 0) catch std.process.exit(1);
                defer allocator.free(line);
                glib.print("%s", line.ptr);
                return;
            }
        } else |err| {
            log.err("invalid arguments ({s}); try 'snapper-shot --help'", .{@errorName(err)});
            std.process.exit(2);
        }
    }
    if (gtk.initCheck() == 0) {
        log.err("cannot initialize display", .{});
        std.process.exit(1);
    }
    const app = gtk.Application.new("org.aqueous.Snapper", .{ .handles_command_line = true });
    defer app.unref();
    var state: App = .{ .allocator = allocator, .app = app };
    const gio_app = app.as(gio.Application);
    _ = gio.Application.signals.command_line.connect(gio_app, *App, onCommandLine, &state, .{});
    _ = gio.Application.signals.activate.connect(gio_app, *App, onActivate, &state, .{});
    const argv = allocator.alloc(?[*:0]u8, args.len + 1) catch std.process.exit(1);
    defer allocator.free(argv);
    for (args, 0..) |arg, i| argv[i] = @constCast(arg.ptr);
    argv[args.len] = null;
    const status = gio.Application.run(gio_app, @intCast(args.len), @ptrCast(argv.ptr));
    if (state.presentation) |p| {
        p.deinit();
        allocator.destroy(p);
        state.presentation = null;
    }
    std.process.exit(@intCast(@max(0, status)));
}
