//! Pure command-line parsing for snapper. No display or GLib dependency.
const std = @import("std");

pub const Mode = enum { fullscreen, region, active_window, window_under_cursor };

pub const Options = struct {
    help: bool = false,
    version: bool = false,
    mode: Mode = .fullscreen,
    output_name: ?[]const u8 = null,
    background: bool = false,
    copy: bool = false,
    save: bool = false,
    save_path: ?[]const u8 = null,
    delay_secs: u32 = 0,
    delay_set: bool = false,
    cursor: bool = false,
    notify: bool = true,
    print_path: bool = false,
    hdr: bool = false,
    preview: bool = false,
    annotate: bool = false,
    settings: bool = false,
    /// True when `-c` or `-o` was given explicitly, before the default copy
    /// fallback was applied.
    action_given: bool = false,
};

pub const Error = error{ UnknownOption, MissingValue, InvalidValue };

pub fn parse(args: []const []const u8) Error!Options {
    var opts: Options = .{};
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "-h") or std.mem.eql(u8, arg, "--help")) {
            opts.help = true;
            return opts;
        } else if (std.mem.eql(u8, arg, "-V") or std.mem.eql(u8, arg, "--version")) {
            opts.version = true;
            return opts;
        } else if (std.mem.eql(u8, arg, "-f") or std.mem.eql(u8, arg, "--fullscreen")) {
            opts.mode = .fullscreen;
        } else if (std.mem.startsWith(u8, arg, "--fullscreen=")) {
            const name = arg["--fullscreen=".len..];
            if (name.len == 0 or name.len > 64) return error.InvalidValue;
            opts.mode = .fullscreen;
            opts.output_name = name;
        } else if (std.mem.eql(u8, arg, "-r") or std.mem.eql(u8, arg, "--region")) {
            opts.mode = .region;
        } else if (std.mem.eql(u8, arg, "-a") or std.mem.eql(u8, arg, "--activewindow")) {
            opts.mode = .active_window;
        } else if (std.mem.eql(u8, arg, "-u") or std.mem.eql(u8, arg, "--windowundercursor")) {
            opts.mode = .window_under_cursor;
        } else if (std.mem.eql(u8, arg, "-b") or std.mem.eql(u8, arg, "--background")) {
            opts.background = true;
        } else if (std.mem.eql(u8, arg, "-c") or std.mem.eql(u8, arg, "--copy")) {
            opts.copy = true;
            opts.action_given = true;
        } else if (std.mem.eql(u8, arg, "-o") or std.mem.eql(u8, arg, "--output")) {
            opts.save = true;
            opts.action_given = true;
            if (i + 1 < args.len and !std.mem.startsWith(u8, args[i + 1], "-")) {
                i += 1;
                if (args[i].len == 0 or args[i].len > 1024) return error.InvalidValue;
                opts.save_path = args[i];
            }
        } else if (std.mem.startsWith(u8, arg, "--output=")) {
            const path = arg["--output=".len..];
            if (path.len == 0 or path.len > 1024) return error.InvalidValue;
            opts.save = true;
            opts.action_given = true;
            opts.save_path = path;
        } else if (std.mem.eql(u8, arg, "-n") or std.mem.eql(u8, arg, "--delay")) {
            i += 1;
            if (i >= args.len) return error.MissingValue;
            opts.delay_secs = try parseDelay(args[i]);
            opts.delay_set = true;
        } else if (std.mem.startsWith(u8, arg, "--delay=")) {
            opts.delay_secs = try parseDelay(arg["--delay=".len..]);
            opts.delay_set = true;
        } else if (std.mem.eql(u8, arg, "-p") or std.mem.eql(u8, arg, "--pointer") or std.mem.eql(u8, arg, "--cursor")) {
            opts.cursor = true;
        } else if (std.mem.eql(u8, arg, "-w") or std.mem.eql(u8, arg, "--nonotify")) {
            opts.notify = false;
        } else if (std.mem.eql(u8, arg, "--print-path")) {
            opts.print_path = true;
        } else if (std.mem.eql(u8, arg, "--hdr")) {
            opts.hdr = true;
        } else if (std.mem.eql(u8, arg, "--preview")) {
            opts.preview = true;
        } else if (std.mem.eql(u8, arg, "--annotate")) {
            opts.annotate = true;
        } else if (std.mem.eql(u8, arg, "--settings")) {
            opts.settings = true;
        } else return error.UnknownOption;
    }
    // The previous session screenshot action copied a fullscreen capture;
    // keep that default when no explicit action was requested.
    if (!opts.copy and !opts.save) opts.copy = true;
    return opts;
}

fn parseDelay(text: []const u8) Error!u32 {
    const seconds = std.fmt.parseInt(u32, text, 10) catch return error.InvalidValue;
    if (seconds > 3600) return error.InvalidValue;
    return seconds;
}

pub const usage =
    \\Usage: snapper-shot [options]
    \\Capture the screen and copy and/or save it as a PNG.
    \\
    \\Capture modes:
    \\  -f, --fullscreen[=OUTPUT]  capture a whole output (default: the focused
    \\                             window's output, then the pointer's output,
    \\                             then the first output)
    \\  -r, --region               select a region
    \\  -a, --activewindow         capture the active window
    \\  -u, --windowundercursor    capture the window under the pointer
    \\
    \\Actions (default when none given in background mode: the configured
    \\default action, initially copy):
    \\  -c, --copy                 copy the PNG to the clipboard
    \\  -o, --output[=PATH]        save to PATH, or the configured Screenshots folder
    \\  -w, --nonotify             do not send a desktop notification
    \\      --print-path           print the saved path to stdout
    \\
    \\Options:
    \\  -b, --background           capture without opening the preview window
    \\  -n, --delay SECONDS        wait before capturing (0-3600)
    \\  -p, --pointer, --cursor    composite the pointer into the capture
    \\      --hdr                  request a 16-bit BT.2020/PQ PNG on HDR outputs
    \\      --preview              open the preview window even with -c/-o
    \\      --annotate             open the annotation editor after capturing
    \\      --settings             open the snapper-shot settings window
    \\  -V, --version              print version
    \\  -h, --help                 show this help
    \\
;

test "defaults copy a fullscreen capture" {
    const opts = try parse(&.{});
    try std.testing.expect(!opts.help);
    try std.testing.expectEqual(Mode.fullscreen, opts.mode);
    try std.testing.expect(opts.copy);
    try std.testing.expect(!opts.save);
    try std.testing.expect(opts.notify);
    try std.testing.expect(!opts.cursor);
    try std.testing.expectEqual(@as(u32, 0), opts.delay_secs);
}

test "session bindings and explicit modes" {
    const region = try parse(&.{ "-r", "-b", "-c" });
    try std.testing.expectEqual(Mode.region, region.mode);
    try std.testing.expect(region.background);
    try std.testing.expect(region.copy);
    const full = try parse(&.{ "--fullscreen=DP-2", "-c" });
    try std.testing.expectEqualStrings("DP-2", full.output_name.?);
    try std.testing.expectEqual(Mode.active_window, (try parse(&.{"--activewindow"})).mode);
    try std.testing.expectEqual(Mode.window_under_cursor, (try parse(&.{"-u"})).mode);
}

test "output option saves with or without a path" {
    const bare = try parse(&.{ "-f", "-o" });
    try std.testing.expect(bare.save);
    try std.testing.expect(bare.save_path == null);
    try std.testing.expect(!bare.copy);
    const next_flag = try parse(&.{ "-o", "-c" });
    try std.testing.expect(next_flag.save and next_flag.copy and next_flag.save_path == null);
    const explicit = try parse(&.{ "-o", "/tmp/shot.png" });
    try std.testing.expectEqualStrings("/tmp/shot.png", explicit.save_path.?);
    const joined = try parse(&.{ "--output=/tmp/shot.png", "--copy" });
    try std.testing.expectEqualStrings("/tmp/shot.png", joined.save_path.?);
}

test "delay, pointer and notification flags" {
    const opts = try parse(&.{ "-n", "3", "--cursor", "--nonotify", "--print-path" });
    try std.testing.expectEqual(@as(u32, 3), opts.delay_secs);
    try std.testing.expect(opts.cursor);
    try std.testing.expect(!opts.notify);
    try std.testing.expect(opts.print_path);
    try std.testing.expectEqual(@as(u32, 5), (try parse(&.{"--delay=5"})).delay_secs);
    try std.testing.expectError(error.InvalidValue, parse(&.{ "-n", "x" }));
    try std.testing.expectError(error.InvalidValue, parse(&.{ "-n", "3601" }));
    try std.testing.expectError(error.MissingValue, parse(&.{"-n"}));
}

test "phase 1/2/3 flags and explicit action tracking" {
    const opts = try parse(&.{ "-f", "-r", "--hdr", "--preview", "--annotate", "--delay=2" });
    try std.testing.expect(opts.hdr);
    try std.testing.expect(opts.preview);
    try std.testing.expect(opts.annotate);
    try std.testing.expect(opts.delay_set);
    try std.testing.expectEqual(@as(u32, 2), opts.delay_secs);
    try std.testing.expect(!opts.action_given);
    try std.testing.expect(opts.copy);
    const save = try parse(&.{ "-o", "/tmp/x.png" });
    try std.testing.expect(save.action_given);
    const settings_flag = try parse(&.{"--settings"});
    try std.testing.expect(settings_flag.settings);
}

test "help, version and invalid options" {
    const help = try parse(&.{ "--help", "--bogus" });
    try std.testing.expect(help.help);
    const version = try parse(&.{"-V"});
    try std.testing.expect(version.version);
    try std.testing.expectError(error.UnknownOption, parse(&.{"--bogus"}));
    try std.testing.expectError(error.InvalidValue, parse(&.{"--fullscreen="}));
    try std.testing.expectError(error.InvalidValue, parse(&.{"--output="}));
}
