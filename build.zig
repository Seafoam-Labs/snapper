const std = @import("std");
const Scanner = @import("wayland").Scanner;
const Translator = @import("translate_c").Translator;

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const version = b.option([]const u8, "version", "Version reported by snapper-shot") orelse "0.1.0-dev";
    const system_core = b.option(bool, "system-core", "Link the installed libpearl-1 core instead of building it in-tree") orelse false;

    const bindings = b.dependency("gobject", .{ .target = target, .optimize = optimize });
    const libpearl = b.dependency("libpearl", .{ .target = target, .optimize = optimize, .@"system-core" = system_core });
    const png_mod = Translator.init(b.dependency("translate_c", .{}), .{
        .name = "snapper_png",
        .c_source_file = b.path("bindings/c/png.h"),
        .target = target,
        .optimize = optimize,
        .link_system_libs = &.{.{ .name = "libpng" }},
    }).mod;

    // Vendored protocol XMLs mirror the pinned copies in ../pearl; the
    // Aqueous capture-color protocol is generated at v2 for get_session_info.
    const scanner = Scanner.create(b, .{
        .wayland_xml = b.path("bindings/protocols/wayland.xml"),
        .wayland_protocols = b.path("bindings/protocols"),
    });
    scanner.addCustomProtocol(b.path("bindings/protocols/ext-image-copy-capture-v1.xml"));
    scanner.addCustomProtocol(b.path("bindings/protocols/ext-image-capture-source-v1.xml"));
    scanner.addCustomProtocol(b.path("bindings/protocols/ext-foreign-toplevel-list-v1.xml"));
    scanner.addCustomProtocol(b.path("bindings/protocols/aqueous-capture-color-v1.xml"));
    scanner.generate("ext_image_copy_capture_manager_v1", 1);
    scanner.generate("ext_output_image_capture_source_manager_v1", 1);
    scanner.generate("ext_foreign_toplevel_image_capture_source_manager_v1", 1);
    scanner.generate("ext_foreign_toplevel_list_v1", 1);
    scanner.generate("aqueous_capture_color_manager_v1", 2);
    scanner.generate("wl_shm", 1);
    scanner.generate("wl_output", 4);
    const wayland = b.createModule(.{ .root_source_file = scanner.result, .target = target, .optimize = optimize });

    const options = b.addOptions();
    options.addOption([]const u8, "version", version);

    const module = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    wire(b, module, bindings, libpearl, wayland, png_mod, options);

    const exe = b.addExecutable(.{ .name = "snapper-shot", .root_module = module });
    b.installArtifact(exe);

    // Minimum versions required by the interposition and HDR metadata APIs.
    const layer_shell_version = b.addSystemCommand(&.{ "pkg-config", "--atleast-version=1.3.0", "gtk4-layer-shell-0" });
    const libpng_version = b.addSystemCommand(&.{ "pkg-config", "--atleast-version=1.6.45", "libpng" });
    exe.step.dependOn(&layer_shell_version.step);
    exe.step.dependOn(&libpng_version.step);

    const run = b.step("run", "Run snapper-shot");
    const run_cmd = b.addRunArtifact(exe);
    run.dependOn(&run_cmd.step);

    const test_module = b.createModule(.{
        .root_source_file = b.path("src/tests.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    wire(b, test_module, bindings, libpearl, wayland, png_mod, options);
    const tests = b.addTest(.{ .root_module = test_module });
    tests.step.dependOn(&layer_shell_version.step);
    tests.step.dependOn(&libpng_version.step);
    b.step("test", "Run snapper-shot unit tests").dependOn(&b.addRunArtifact(tests).step);

    const check = b.addSystemCommand(&.{ "sh", "scripts/check-protocols.sh" });
    b.step("check-protocols", "Verify vendored protocol XMLs against canonical copies").dependOn(&check.step);
}

fn wire(b: *std.Build, module: *std.Build.Module, bindings: *std.Build.Dependency, libpearl: *std.Build.Dependency, wayland: *std.Build.Module, png_mod: *std.Build.Module, options: *std.Build.Step.Options) void {
    module.addImport("wayland", wayland);
    module.addImport("libpearl", libpearl.module("libpearl"));
    module.addImport("snapper_png", png_mod);
    module.addOptions("build_options", options);
    for ([_][]const u8{ "gtk4", "gdk4", "gio2", "glib2", "gobject2", "gdkpixbuf2", "cairo1", "pango1", "pangocairo1", "graphene1", "gsk4" }) |name| module.addImport(name, bindings.module(name));
    // Interposition requires layer-shell to load before GTK's Wayland dependency.
    module.linkSystemLibrary("gtk4-layer-shell-0", .{ .use_pkg_config = .yes });
    module.linkSystemLibrary("gtk4", .{ .use_pkg_config = .yes });
    module.linkSystemLibrary("libpng", .{ .use_pkg_config = .yes });
    module.linkSystemLibrary("wayland-client", .{});
    const layer_shell = b.createModule(.{
        .root_source_file = b.path("bindings/generated/gtk4layershell1/gtk4layershell1.zig"),
        .target = module.resolved_target,
        .optimize = module.optimize,
    });
    var imports = bindings.module("gtk4").import_table.iterator();
    while (imports.next()) |entry| layer_shell.addImport(entry.key_ptr.*, entry.value_ptr.*);
    module.addImport("gtk4layershell1", layer_shell);
}
