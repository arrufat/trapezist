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
        .c_source_file = b.path("src/c/c.h"),
        .target = target,
        .optimize = optimize,
        .default_init = true,
        .link_system_libs = &.{
            .{ .name = "adwaita-1" },
        },
    });
    c_translator.addIncludePath(b.path("src/c"));

    // src/mupdf.zig exposes the MuPDF calls safe outside fz_try; the app calls the shim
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

    const mupdf_mod = b.createModule(.{
        .root_source_file = b.path("src/mupdf.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{
            .{ .name = "mupdf_c", .module = mupdf_translator.mod },
        },
    });

    const root_mod = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .strip = optimize == .fast or optimize == .small,
        .imports = &.{
            .{ .name = "c", .module = c_translator.mod },
            .{ .name = "mupdf_c", .module = mupdf_translator.mod },
            .{ .name = "mupdf", .module = mupdf_mod },
        },
    });
    root_mod.addIncludePath(b.path("src/c"));
    const build_options = b.addOptions();
    const version = resolveVersion(b);
    build_options.addOption([]const u8, "version", b.fmt("{f}", .{version}));
    root_mod.addOptions("build_options", build_options);
    root_mod.addCSourceFile(.{
        .file = b.path("src/c/mupdf_shim.c"),
        .flags = c_flags,
    });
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
    root_mod.linkSystemLibrary("mupdf", .{});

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
        .root_source_file = b.path("src/capi.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .strip = optimize == .fast or optimize == .small,
        .imports = &.{
            .{ .name = "mupdf_c", .module = mupdf_translator.mod },
            .{ .name = "mupdf", .module = mupdf_mod },
        },
    });
    lib_mod.addIncludePath(b.path("src/c"));
    lib_mod.addOptions("build_options", build_options);
    // Only the tpz_ calls of capi.zig are the library's API, not the shim's
    lib_mod.addCSourceFile(.{
        .file = b.path("src/c/mupdf_shim.c"),
        .flags = c_flags ++ .{"-fvisibility=hidden"},
    });
    lib_mod.linkSystemLibrary("mupdf", .{});

    const lib = b.addLibrary(.{
        .name = "trapezist",
        .linkage = .dynamic,
        .root_module = lib_mod,
    });
    const lib_step = b.step("lib", "Build libtrapezist, the document core as a C library");
    lib_step.dependOn(&b.addInstallArtifact(lib, .{}).step);
    lib_step.dependOn(&b.addInstallHeaderFile(b.path("src/c/trapezist.h"), "trapezist.h").step);
    check_step.dependOn(&lib.step);

    // Pure Zig, without GTK or MuPDF
    const test_step = b.step("test", "Run unit tests");

    const unit_tests = [_]struct { name: []const u8, path: []const u8 }{
        .{ .name = "layout-tests", .path = "src/Layout.zig" },
        .{ .name = "geometry-tests", .path = "src/geometry.zig" },
        .{ .name = "page-grid-tests", .path = "src/PageGrid.zig" },
        .{ .name = "keymap-tests", .path = "src/keymap.zig" },
        .{ .name = "cache-tests", .path = "src/cache.zig" },
        .{ .name = "history-tests", .path = "src/Window/JumpHistory.zig" },
        .{ .name = "annotator-tests", .path = "src/Annotator.zig" },
        .{ .name = "dark-tests", .path = "src/dark.zig" },
        .{ .name = "signatures-tests", .path = "src/signatures.zig" },
        .{ .name = "page-ranges-tests", .path = "src/page_ranges.zig" },
        .{ .name = "page-picker-tests", .path = "src/PagePicker.zig" },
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

    // Document tests against MuPDF, headless
    const doc_tests_mod = b.createModule(.{
        .root_source_file = b.path("src/mupdf_tests.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{
            .{ .name = "mupdf_c", .module = mupdf_translator.mod },
            .{ .name = "mupdf", .module = mupdf_mod },
        },
    });
    doc_tests_mod.addIncludePath(b.path("src/c"));
    doc_tests_mod.addOptions("build_options", build_options);
    doc_tests_mod.addCSourceFile(.{
        .file = b.path("src/c/mupdf_shim.c"),
        .flags = c_flags,
    });
    doc_tests_mod.linkSystemLibrary("mupdf", .{});

    const mupdf_tests = b.addTest(.{
        .name = "mupdf-tests",
        .root_module = doc_tests_mod,
    });
    test_step.dependOn(&b.addRunArtifact(mupdf_tests).step);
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
