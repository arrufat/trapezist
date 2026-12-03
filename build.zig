const std = @import("std");
const Translator = @import("translate_c").Translator;

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const icon_variant = b.option(
        enum { document, square },
        "icon",
        "App icon variant to install (document or square, default: document)",
    ) orelse .document;

    const translate_c = b.dependency("translate_c", .{ .optimize = optimize });

    const c_flags: []const []const u8 = &.{
        "-std=c11",
        "-Wall",
        "-Wextra",
        "-Wno-unused-parameter",
    };

    // Full C bindings module (GTK4 + Libadwaita + mupdf_shim + zpdf_canvas)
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
    root_mod.addCSourceFile(.{
        .file = b.path("src/c/zpdf_canvas.c"),
        .flags = c_flags,
    });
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
    const scalable_icon_src = switch (icon_variant) {
        .document => "data/icons/hicolor/scalable/apps/io.arrufat.trapezist.svg",
        .square => "data/icons/trapezist-square.svg",
    };
    b.installFile(
        scalable_icon_src,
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

    // Pure Zig unit tests (layout, cache, keymap) — no GTK main loop needed
    const test_step = b.step("test", "Run unit tests");

    const layout_tests = b.addTest(.{
        .name = "layout-tests",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/layout.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    test_step.dependOn(&b.addRunArtifact(layout_tests).step);

    const keymap_tests = b.addTest(.{
        .name = "keymap-tests",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/keymap.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    test_step.dependOn(&b.addRunArtifact(keymap_tests).step);

    const cache_tests = b.addTest(.{
        .name = "cache-tests",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/cache.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    test_step.dependOn(&b.addRunArtifact(cache_tests).step);

    const history_tests = b.addTest(.{
        .name = "history-tests",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/history.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    test_step.dependOn(&b.addRunArtifact(history_tests).step);

    // MuPDF shim smoke test (links mupdf, headless)
    const mupdf_mod = b.createModule(.{
        .root_source_file = b.path("src/document.zig"),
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
