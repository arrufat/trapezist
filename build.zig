const std = @import("std");
const Translator = @import("translate_c").Translator;

const trapezist_version = std.SemanticVersion.parse(@import("build.zig.zon").version) catch unreachable;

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

    // GTK4 + Libadwaita C bindings
    const c_translator: Translator = .init(translate_c, .{
        .c_source_file = b.path("src/gtk/c.h"),
        .target = target,
        .optimize = optimize,
        .default_init = true,
        .link_system_libs = &.{
            .{ .name = "adwaita-1" },
        },
    });

    const mupdf: MuPdf = .{
        .prefix = b.option([]const u8, "mupdf-prefix", "MuPDF with include/ and lib/ here instead of the system's"),
        .lib_name = b.option([]const u8, "mupdf-lib", "MuPDF's library name (default: mupdf)") orelse "mupdf",
        .recolor = b.option(bool, "mupdf-recolor", "MuPDF has pdf_recolor_page, for grayscale compression (default: true)") orelse true,
    };
    const android = androidNdk(b, target);

    // src/core/mupdf.zig exposes the MuPDF calls safe outside fz_try; the app calls the shim
    const mupdf_translator: Translator = .init(translate_c, .{
        .c_source_file = b.path("src/core/c/mupdf_shim.h"),
        .target = target,
        .optimize = optimize,
        .default_init = true,
        .link_system_libs = if (mupdf.prefix == null) &.{.{ .name = "mupdf" }} else &.{},
        .libc_file = if (android) |a| a.libc_file else null,
    });
    mupdf_translator.addIncludePath(b.path("src/core/c"));
    mupdf_translator.defineCMacro("TPZ_TRANSLATE_C", null);
    if (android) |a| {
        // Clang defines these from a versioned triple, which translate-c doesn't pass;
        // NDK r30's headers refuse to build without them. Aro defines them since 2acd4ac;
        // drop these once translate_c pins an Aro that has it.
        const level = b.fmt("{d}", .{a.api_level});
        mupdf_translator.defineCMacro("__ANDROID_API__", level);
        mupdf_translator.defineCMacro("__ANDROID_MIN_SDK_VERSION__", level);
    }
    if (mupdf.prefix) |prefix| mupdf_translator.addIncludePath(.{ .cwd_relative = b.pathJoin(&.{ prefix, "include" }) });
    if (!mupdf.recolor) mupdf_translator.defineCMacro("TPZ_NO_RECOLOR", null);

    const core: Core = .{ .mupdf = mupdf, .mupdf_c = mupdf_translator.mod, .target = target, .optimize = optimize };

    // The desktop app, in GTK
    const root_mod = b.createModule(.{
        .root_source_file = b.path("src/gtk/main.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .strip = optimize == .fast or optimize == .small,
        .imports = &.{
            .{ .name = "c", .module = c_translator.mod },
            .{ .name = "mupdf_c", .module = mupdf_translator.mod },
            .{ .name = "core", .module = core.module(b, c_flags) },
        },
    });
    const build_options = b.addOptions();
    const version = resolveVersion(b);
    build_options.addOption([]const u8, "version", b.fmt("{f}", .{version}));
    root_mod.addOptions("build_options", build_options);
    // Bundled icons, as a GResource that registers itself at startup
    const gresource = b.addSystemCommand(&.{ "glib-compile-resources", "--generate-source", "--sourcedir" });
    gresource.addDirectoryArg(b.path("data"));
    gresource.addArg("--dependency-file");
    _ = gresource.addDepFileOutputArg("resources.d");
    gresource.addArg("--target");
    const gresource_c = gresource.addOutputFileArg("resources.c");
    gresource.addFileArg(b.path("data/trapezist.gresource.xml"));
    root_mod.addCSourceFile(.{ .file = gresource_c, .flags = &.{"-std=c11"} });

    root_mod.linkSystemLibrary("adwaita-1", .{});

    const exe = b.addExecutable(.{
        .name = "tpz",
        .root_module = root_mod,
    });
    b.installArtifact(exe);

    if (target.result.os.tag == .windows) {
        // No console window
        exe.subsystem = .windows;
        root_mod.addWin32ResourceFile(.{
            .file = b.path("data/windows/trapezist.rc"),
            .flags = &.{
                b.fmt("/dTPZ_VERSION=\"{f}\"", .{version}),
                b.fmt("/dTPZ_MAJOR={d}", .{version.major}),
                b.fmt("/dTPZ_MINOR={d}", .{version.minor}),
                b.fmt("/dTPZ_PATCH={d}", .{version.patch}),
            },
        });
    } else {
        b.installFile(
            "data/io.arrufat.trapezist.desktop",
            "share/applications/io.arrufat.trapezist.desktop",
        );
        b.installFile(
            "data/io.arrufat.trapezist.metainfo.xml",
            "share/metainfo/io.arrufat.trapezist.metainfo.xml",
        );
        b.installFile(
            "data/icons/hicolor/scalable/apps/io.arrufat.trapezist.svg",
            "share/icons/hicolor/scalable/apps/io.arrufat.trapezist.svg",
        );
        b.installFile(
            "data/icons/hicolor/symbolic/apps/io.arrufat.trapezist-symbolic.svg",
            "share/icons/hicolor/symbolic/apps/io.arrufat.trapezist-symbolic.svg",
        );
    }

    const run_step = b.step("run", "Run Trapezist (tpz)");
    const run_cmd = b.addRunArtifact(exe);
    run_cmd.step.dependOn(b.getInstallStep());
    run_cmd.addPassthruArgs();
    run_step.dependOn(&run_cmd.step);

    const check_step = b.step("check", "Check compilation without installing");
    check_step.dependOn(&exe.step);

    // The document core as a C library, without GTK, for other frontends
    const lib_mod = b.createModule(.{
        .root_source_file = b.path("src/capi/capi.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .strip = optimize == .fast or optimize == .small,
        .imports = &.{
            // Only the tpz_ calls of capi.zig are the library's API, not the shim's
            .{ .name = "core", .module = core.module(b, c_flags ++ .{"-fvisibility=hidden"}) },
        },
    });
    lib_mod.addOptions("build_options", build_options);

    const lib = b.addLibrary(.{
        .name = "trapezist",
        .linkage = .dynamic,
        .root_module = lib_mod,
    });
    if (android) |a| {
        lib.setLibCFile(a.libc_file);
        // The Android app's JNI glue; it copies pages into Bitmaps
        lib_mod.addCSourceFile(.{ .file = b.path("src/capi/jni.c"), .flags = c_flags });
        lib_mod.addIncludePath(b.path("src/capi"));
        lib_mod.addLibraryPath(.{ .cwd_relative = a.lib_dir });
        lib_mod.linkSystemLibrary("jnigraphics", .{ .use_pkg_config = .no });
    }
    const lib_step = b.step("lib", "Build libtrapezist, the document core as a C library");
    lib_step.dependOn(&b.addInstallArtifact(lib, .{}).step);
    lib_step.dependOn(&b.addInstallHeaderFile(b.path("src/capi/trapezist.h"), "trapezist.h").step);
    check_step.dependOn(&lib.step);

    // Without GTK
    const test_step = b.step("test", "Run unit tests");

    const unit_tests = [_]struct { name: []const u8, path: []const u8 }{
        .{ .name = "layout-tests", .path = "src/core/Layout.zig" },
        .{ .name = "geometry-tests", .path = "src/core/geometry.zig" },
        .{ .name = "cache-tests", .path = "src/core/cache.zig" },
        .{ .name = "dark-tests", .path = "src/core/dark.zig" },
        .{ .name = "page-ranges-tests", .path = "src/core/page_ranges.zig" },
        .{ .name = "page-grid-tests", .path = "src/gtk/PageGrid.zig" },
        .{ .name = "keymap-tests", .path = "src/gtk/keymap.zig" },
        .{ .name = "history-tests", .path = "src/gtk/Window/JumpHistory.zig" },
        .{ .name = "annotator-tests", .path = "src/gtk/Annotator.zig" },
        .{ .name = "signatures-tests", .path = "src/gtk/signatures.zig" },
        .{ .name = "page-picker-tests", .path = "src/gtk/PagePicker.zig" },
    };
    for (unit_tests) |t| {
        const mod = b.createModule(.{
            .root_source_file = b.path(t.path),
            .target = target,
            .optimize = optimize,
        });
        // The app's tests may use the core's types
        if (std.mem.startsWith(u8, t.path, "src/gtk/")) mod.addImport("core", core.module(b, c_flags));
        const test_exe = b.addTest(.{ .name = t.name, .root_module = mod });
        test_step.dependOn(&b.addRunArtifact(test_exe).step);
    }

    // The core and the C API against MuPDF, headless
    const core_tests = b.addTest(.{ .name = "core-tests", .root_module = core.module(b, c_flags) });
    test_step.dependOn(&b.addRunArtifact(core_tests).step);
    const capi_tests = b.addTest(.{ .name = "capi-tests", .root_module = lib_mod });
    test_step.dependOn(&b.addRunArtifact(capi_tests).step);

    // Upstream GTK/GSK 3D transform partial-redraw check (needs a display and GPU)
    const gsk_turn_mod = b.createModule(.{
        .root_source_file = b.path("src/gtk/Window/StartPage/gsk_turn_test.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{.{ .name = "c", .module = c_translator.mod }},
    });
    gsk_turn_mod.linkSystemLibrary("adwaita-1", .{});
    const gsk_turn_test = b.addTest(.{ .name = "gsk-turn-tests", .root_module = gsk_turn_mod });
    const gsk_turn_step = b.step("test-gsk-turn", "Test GSK GPU 3D transform partial redraws (needs a display)");
    gsk_turn_step.dependOn(&b.addRunArtifact(gsk_turn_test).step);
}

/// The document core as a module: src/core, with MuPDF and its shim
const Core = struct {
    mupdf: MuPdf,
    mupdf_c: *std.Build.Module,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,

    /// A module of its own for each artifact, as the shim's C flags differ
    fn module(c: Core, b: *std.Build, shim_flags: []const []const u8) *std.Build.Module {
        const mod = b.createModule(.{
            .root_source_file = b.path("src/core/root.zig"),
            .target = c.target,
            .optimize = c.optimize,
            .link_libc = true,
            .imports = &.{.{ .name = "mupdf_c", .module = c.mupdf_c }},
        });
        mod.addIncludePath(b.path("src/core/c"));
        c.mupdf.addShim(b, mod, shim_flags);
        return mod;
    }
};

/// Where MuPDF comes from: the system's, by pkg-config, or a prefix such as one made from
/// MuPDF's Android AAR
const MuPdf = struct {
    prefix: ?[]const u8,
    lib_name: []const u8,
    recolor: bool,

    /// The shim's C source, built against this MuPDF and linked with it
    fn addShim(m: MuPdf, b: *std.Build, mod: *std.Build.Module, flags: []const []const u8) void {
        if (m.prefix) |prefix| {
            mod.addIncludePath(.{ .cwd_relative = b.pathJoin(&.{ prefix, "include" }) });
            mod.addLibraryPath(.{ .cwd_relative = b.pathJoin(&.{ prefix, "lib" }) });
        }
        const all_flags = if (m.recolor) flags else std.mem.concat(b.allocator, []const u8, &.{ flags, &.{"-DTPZ_NO_RECOLOR"} }) catch @panic("OOM");
        mod.addCSourceFile(.{ .file = b.path("src/core/c/mupdf_shim.c"), .flags = all_flags });
        mod.linkSystemLibrary(m.lib_name, .{ .use_pkg_config = if (m.prefix == null) .yes else .no });
    }
};

const AndroidNdk = struct {
    /// Zig doesn't ship Android's libc
    libc_file: std.Build.LazyPath,
    /// The target API level's system libraries
    lib_dir: []const u8,
    api_level: u32,
};

/// The NDK's sysroot from -Dandroid-ndk, for the target's API level; null for other targets
fn androidNdk(b: *std.Build, target: std.Build.ResolvedTarget) ?AndroidNdk {
    const ndk = b.option([]const u8, "android-ndk", "Android NDK, to build the library for Android") orelse {
        if (target.result.abi.isAndroid()) std.debug.panic("Building for Android needs -Dandroid-ndk=<path to the NDK>", .{});
        return null;
    };
    const t = target.result;
    if (!t.abi.isAndroid()) return null;
    const host = switch (b.graph.host.result.os.tag) {
        .linux => "linux-x86_64",
        .macos => "darwin-x86_64",
        .windows => "windows-x86_64",
        else => |tag| std.debug.panic("No Android NDK for {t} hosts", .{tag}),
    };
    const triple = switch (t.cpu.arch) {
        .aarch64 => "aarch64-linux-android",
        .arm => "arm-linux-androideabi",
        .x86_64 => "x86_64-linux-android",
        .x86 => "i686-linux-android",
        else => |arch| std.debug.panic("No Android NDK for {t}", .{arch}),
    };
    const sysroot = b.pathJoin(&.{ ndk, "toolchains", "llvm", "prebuilt", host, "sysroot", "usr" });
    const api_level = t.os.version_range.linux.android;
    const lib_dir = b.fmt("{s}/lib/{s}/{d}", .{ sysroot, triple, api_level });
    const contents = b.fmt(
        \\include_dir={0s}/include
        \\sys_include_dir={0s}/include/{1s}
        \\crt_dir={2s}
        \\msvc_lib_dir=
        \\kernel32_lib_dir=
        \\cc_dir={2s}
        \\darwin_sdk_dir=
        \\
    , .{ sysroot, triple, lib_dir });
    return .{ .libc_file = b.addWriteFiles().add("android-libc.txt", contents), .lib_dir = lib_dir, .api_level = api_level };
}

/// build.zig.zon's version, plus `-dev.N+HASH` off a tag, where N counts commits since
/// the last release tag (ending in .0)
fn resolveVersion(b: *std.Build) std.SemanticVersion {
    const version_string = b.option([]const u8, "version-string", "Override the version of this build");
    if (version_string) |semver_string| {
        return std.SemanticVersion.parse(semver_string) catch |err| {
            std.debug.panic("Expected -Dversion-string={s} to be a semantic version: {}", .{ semver_string, err });
        };
    }

    if (trapezist_version.pre == null and trapezist_version.build == null) return trapezist_version;

    if (runGit(b, &.{ "describe", "--tags", "--exact-match" }) != null) return trapezist_version;

    const commit_hash = runGit(b, &.{ "rev-parse", "--short", "HEAD" }) orelse return trapezist_version;
    // All commits before the first release tag
    const revspec = if (runGit(b, &.{ "describe", "--tags", "--match=*.0", "--abbrev=0" })) |base_tag|
        b.fmt("{s}..HEAD", .{base_tag})
    else
        "HEAD";
    const commit_count = runGit(b, &.{ "rev-list", "--count", revspec }) orelse return trapezist_version;

    return .{
        .major = trapezist_version.major,
        .minor = trapezist_version.minor,
        .patch = trapezist_version.patch,
        .pre = b.fmt("dev.{s}", .{commit_count}),
        .build = commit_hash,
    };
}

/// Trimmed stdout of a configure-time subprocess; null on any failure or empty output
fn runCapture(b: *std.Build, argv: []const []const u8) ?[]const u8 {
    var code: u8 = undefined;
    const out = b.runAllowFail(argv, &code, .ignore) catch return null;
    const trimmed = std.mem.trim(u8, out, " \r\n");
    return if (trimmed.len == 0) null else trimmed;
}

/// Trimmed stdout of git in the repo root; null on failure
fn runGit(b: *std.Build, args: []const []const u8) ?[]const u8 {
    const dir = b.root.root_dir.path orelse ".";
    const full_args = std.mem.concat(b.allocator, []const u8, &.{ &.{ "git", "-C", dir }, args }) catch return null;
    defer b.allocator.free(full_args);
    return runCapture(b, full_args);
}
