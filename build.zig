const std = @import("std");
const Translator = @import("translate_c").Translator;

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const translate_c = b.dependency("translate_c", .{ .optimize = optimize });

    const c_flags: []const []const u8 = &.{
        "-std=c11",
        "-Wall",
        "-Wextra",
        "-Wno-unused-parameter",
    };

    // Full C bindings module (GTK4 + Libadwaita + mupdf_shim)
    const c_translator: Translator = .init(translate_c, .{
        .c_source_file = b.path("src/c/c.h"),
        .target = target,
        .optimize = optimize,
        .default_init = true,
        .link_system_libs = &.{
            .{ .name = "adwaita-1" },
            .{ .name = "mupdf" },
        },
    });
    c_translator.addIncludePath(b.path("src/c"));

    // Headless MuPDF-only C bindings module for fast document unit tests
    const mupdf_translator: Translator = .init(translate_c, .{
        .c_source_file = b.path("src/c/mupdf_shim.h"),
        .target = target,
        .optimize = optimize,
        .default_init = true,
        .link_system_libs = &.{
            .{ .name = "mupdf" },
        },
    });
    mupdf_translator.addIncludePath(b.path("src/c"));

    const root_mod = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .strip = optimize == .fast or optimize == .small,
        .imports = &.{
            .{ .name = "c", .module = c_translator.mod },
            .{ .name = "mupdf_c", .module = mupdf_translator.mod },
        },
    });
    root_mod.addIncludePath(b.path("src/c"));
    root_mod.addCSourceFile(.{
        .file = b.path("src/c/mupdf_shim.c"),
        .flags = c_flags,
    });
    // Bundled icons, compiled into a GResource that registers itself at startup
    const gresource = b.addSystemCommand(&.{ "glib-compile-resources", "--generate-source", "--sourcedir" });
    gresource.addDirectoryArg(b.path("data"));
    gresource.addArg("--dependency-file");
    _ = gresource.addDepFileOutputArg("resources.d");
    gresource.addArg("--target");
    const gresource_c = gresource.addOutputFileArg("resources.c");
    gresource.addFileArg(b.path("data/trapezist.gresource.xml"));
    root_mod.addCSourceFile(.{ .file = gresource_c, .flags = &.{"-std=c11"} });

    root_mod.linkSystemLibrary("adwaita-1", .{});
    root_mod.linkSystemLibrary("mupdf", .{});

    const exe = b.addExecutable(.{
        .name = "tpz",
        .root_module = root_mod,
    });
    b.installArtifact(exe);

    // Install desktop entry and hicolor SVG app icons
    b.installFile(
        "data/io.arrufat.trapezist.desktop",
        "share/applications/io.arrufat.trapezist.desktop",
    );
    b.installFile(
        "data/icons/hicolor/scalable/apps/io.arrufat.trapezist.svg",
        "share/icons/hicolor/scalable/apps/io.arrufat.trapezist.svg",
    );
    b.installFile(
        "data/icons/hicolor/symbolic/apps/io.arrufat.trapezist-symbolic.svg",
        "share/icons/hicolor/symbolic/apps/io.arrufat.trapezist-symbolic.svg",
    );

    const run_step = b.step("run", "Run Trapezist (tpz)");
    const run_cmd = b.addRunArtifact(exe);
    run_cmd.step.dependOn(b.getInstallStep());
    run_cmd.addPassthruArgs();
    run_step.dependOn(&run_cmd.step);

    const check_step = b.step("check", "Check compilation without installing");
    check_step.dependOn(&exe.step);

    // Pure Zig unit tests, without GTK or MuPDF
    const test_step = b.step("test", "Run unit tests");

    const unit_tests = [_]struct { name: []const u8, path: []const u8 }{
        .{ .name = "layout-tests", .path = "src/Layout.zig" },
        .{ .name = "geometry-tests", .path = "src/geometry.zig" },
        .{ .name = "page-grid-tests", .path = "src/PageGrid.zig" },
        .{ .name = "keymap-tests", .path = "src/keymap.zig" },
        .{ .name = "cache-tests", .path = "src/cache.zig" },
        .{ .name = "history-tests", .path = "src/Window/JumpHistory.zig" },
        .{ .name = "annot-editor-tests", .path = "src/AnnotEditor.zig" },
        .{ .name = "dark-tests", .path = "src/dark.zig" },
    };
    for (unit_tests) |t| {
        const test_exe = b.addTest(.{
            .name = t.name,
            .root_module = b.createModule(.{
                .root_source_file = b.path(t.path),
                .target = target,
                .optimize = optimize,
            }),
        });
        test_step.dependOn(&b.addRunArtifact(test_exe).step);
    }

    // Document tests, against MuPDF (headless)
    const mupdf_mod = b.createModule(.{
        .root_source_file = b.path("src/mupdf_tests.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{
            .{ .name = "mupdf_c", .module = mupdf_translator.mod },
        },
    });
    mupdf_mod.addIncludePath(b.path("src/c"));
    mupdf_mod.addCSourceFile(.{
        .file = b.path("src/c/mupdf_shim.c"),
        .flags = c_flags,
    });
    mupdf_mod.linkSystemLibrary("mupdf", .{});

    const mupdf_tests = b.addTest(.{
        .name = "mupdf-tests",
        .root_module = mupdf_mod,
    });
    test_step.dependOn(&b.addRunArtifact(mupdf_tests).step);
}
