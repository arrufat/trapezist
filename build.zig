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

    // MuPDF shim bindings, which the headless document tests use alone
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

    // MuPDF's own types and functions, which only src/mupdf.zig sees: it picks those Zig
    // may call outside fz_try
    const fitz_translator: Translator = .init(translate_c, .{
        .c_source_file = b.path("src/c/mupdf_types.h"),
        .target = target,
        .optimize = optimize,
        .default_init = true,
        .link_system_libs = &.{
            .{ .name = "mupdf" },
        },
    });
    const fitz_mod = b.createModule(.{
        .root_source_file = b.path("src/mupdf.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{
            .{ .name = "fitz", .module = fitz_translator.mod },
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
            .{ .name = "mupdf", .module = fitz_mod },
        },
    });
    root_mod.addIncludePath(b.path("src/c"));
    const build_options = b.addOptions();
    build_options.addOption([]const u8, "version", b.fmt("{f}", .{resolveVersion(b)}));
    root_mod.addOptions("build_options", build_options);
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
        .{ .name = "annotator-tests", .path = "src/Annotator.zig" },
        .{ .name = "dark-tests", .path = "src/dark.zig" },
        .{ .name = "signatures-tests", .path = "src/signatures.zig" },
        .{ .name = "page-ranges-tests", .path = "src/page_ranges.zig" },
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
            .{ .name = "mupdf", .module = fitz_mod },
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

/// The version in build.zig.zon on its tag, or that version with `-dev.N+HASH` past it:
/// N commits since the last release tag (ending in .0), at commit HASH. When git can't
/// tell, the version in build.zig.zon as it is.
fn resolveVersion(b: *std.Build) std.SemanticVersion {
    const version_string = b.option([]const u8, "version-string", "Override the version of this build");
    if (version_string) |semver_string| {
        return std.SemanticVersion.parse(semver_string) catch |err| {
            std.debug.panic("Expected -Dversion-string={s} to be a semantic version: {}", .{ semver_string, err });
        };
    }

    if (trapezist_version.pre == null and trapezist_version.build == null) return trapezist_version;

    // On an exact tag, the version as it is
    if (runGit(b, &.{ "describe", "--tags", "--exact-match" }) != null) return trapezist_version;

    const commit_hash = runGit(b, &.{ "rev-parse", "--short", "HEAD" }) orelse return trapezist_version;
    // Commits since the last release tag, or all of them before the first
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

/// Run a subprocess at configure time and return its trimmed stdout, or null on any
/// failure (spawn error, non-zero exit, empty output)
fn runCapture(b: *std.Build, argv: []const []const u8) ?[]const u8 {
    var code: u8 = undefined;
    const out = b.runAllowFail(argv, &code, .ignore) catch return null;
    const trimmed = std.mem.trim(u8, out, " \r\n");
    return if (trimmed.len == 0) null else trimmed;
}

/// Run a git command in the repo root and return its trimmed stdout, or null on failure
/// (git missing, non-zero exit: not on a tag, not a repo)
fn runGit(b: *std.Build, args: []const []const u8) ?[]const u8 {
    const dir = b.root.root_dir.path orelse ".";
    const full_args = std.mem.concat(b.allocator, []const u8, &.{ &.{ "git", "-C", dir }, args }) catch return null;
    defer b.allocator.free(full_args);
    return runCapture(b, full_args);
}
