const std = @import("std");
const Translator = @import("translate_c").Translator;

const trapezist_version = std.SemanticVersion.parse(@import("build.zig.zon").version) catch unreachable;

pub fn build(b: *std.Build) void {
    const target = withWasmExceptions(b, b.standardTargetOptions(.{}));
    const optimize = b.standardOptimizeOption(.{});

    const translate_c = b.dependency("translate_c", .{ .optimize = optimize });

    const wasi = target.result.os.tag == .wasi;
    const c_flags: []const []const u8 = if (wasi) &(base_c_flags ++ wasm_sjlj_flags) else &base_c_flags;

    const c_translator: Translator = .init(translate_c, .{
        .c_source_file = b.path("src/gtk/c.h"),
        .target = target,
        .optimize = optimize,
        .default_init = true,
        .link_system_libs = &.{
            .{ .name = "adwaita-1" },
        },
    });

    const mupdf: MuPdf = if (wasi) MuPdf.fromSource(b, target, optimize) orelse return else .{
        .prefix = b.option([]const u8, "mupdf-prefix", "MuPDF with include/ and lib/ here instead of the system's"),
        .lib_name = b.option([]const u8, "mupdf-lib", "MuPDF's library name (default: mupdf)") orelse "mupdf",
        .recolor = b.option(bool, "mupdf-recolor", "MuPDF has pdf_recolor_page, for grayscale compression (default: true)") orelse true,
        .ocr = b.option(bool, "mupdf-ocr", "MuPDF has fz_new_ocr_device, for text recognition (default: true)") orelse true,
    };
    const android = androidNdk(b, target);

    // src/core/mupdf.zig exposes the MuPDF calls safe outside fz_try; the app calls the shim
    const mupdf_translator: Translator = .init(translate_c, .{
        .c_source_file = b.path("src/core/c/mupdf_shim.h"),
        .target = target,
        .optimize = optimize,
        .default_init = true,
        .link_system_libs = if (mupdf.prefix == null and mupdf.lib == null) &.{.{ .name = "mupdf" }} else &.{},
        .libc_file = if (android) |a| a.libc_file else null,
    });
    mupdf_translator.addIncludePath(b.path("src/core/c"));
    mupdf_translator.defineCMacro("TPZ_TRANSLATE_C", null);
    if (android) |a| a.defineApiLevel(b, mupdf_translator);
    if (mupdf.prefix) |prefix| mupdf_translator.addIncludePath(.{ .cwd_relative = b.pathJoin(&.{ prefix, "include" }) });
    if (mupdf.lib) |lib| mupdf_translator.addIncludePath(lib.getEmittedIncludeTree());
    if (!mupdf.recolor) mupdf_translator.defineCMacro("TPZ_NO_RECOLOR", null);
    if (!mupdf.ocr) mupdf_translator.defineCMacro("TPZ_NO_OCR", null);

    // Empty module when OpenSSL signing is disabled; src/core/signing.zig checks for declarations.
    const signing = b.option(bool, "signing", "Sign PDFs with certificates, through OpenSSL's libcrypto (default: true but for wasm32-wasi and Android)") orelse
        (!wasi and android == null);
    const openssl_c = if (signing) Translator.init(translate_c, .{
        .c_source_file = b.path("src/core/c/openssl.h"),
        .target = target,
        .optimize = optimize,
        .default_init = true,
        .link_system_libs = &.{.{ .name = "libcrypto" }},
    }).mod else b.createModule(.{ .root_source_file = b.addWriteFiles().add("openssl_c.zig", "") });

    const core: Core = .{ .mupdf = mupdf, .mupdf_c = mupdf_translator.mod, .openssl_c = openssl_c, .target = target, .optimize = optimize };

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
    const jni_jdk = b.option([]const u8, "jni-jdk", "JDK home, to include JNI glue in libtrapezist for desktop JVM");
    const has_jni = android != null or jni_jdk != null;
    const build_options = b.addOptions();
    const version = resolveVersion(b);
    build_options.addOption([]const u8, "version", b.fmt("{f}", .{version}));
    build_options.addOption(bool, "has_jni", has_jni);
    root_mod.addOptions("build_options", build_options);
    const gresource = b.addSystemCommand(&.{ "glib-compile-resources", "--generate-source", "--sourcedir" });
    gresource.addDirectoryArg(b.path("data"));
    gresource.addArg("--dependency-file");
    _ = gresource.addDepFileOutputArg("resources.d");
    gresource.addArg("--target");
    const gresource_c = gresource.addOutputFileArg("resources.c");
    gresource.addFileArg(b.path("data/trapezist.gresource.xml"));
    root_mod.addCSourceFile(.{ .file = gresource_c, .flags = &.{"-std=c11"} });

    root_mod.linkSystemLibrary("adwaita-1", .{});
    root_mod.linkSystemLibrary("fontconfig", .{});
    if (target.result.os.tag != .windows) root_mod.linkSystemLibrary("pangoft2-1.0", .{});
    // gettext; glibc has it elsewhere
    if (target.result.os.tag == .windows) root_mod.linkSystemLibrary("intl", .{});

    const exe = b.addExecutable(.{
        .name = "tpz",
        .root_module = root_mod,
    });
    exe.pie = b.option(bool, "pie", "Build a position-independent executable (default: true on Linux)") orelse
        (target.result.os.tag == .linux);
    b.installArtifact(exe);

    const linguas = readLinguas(b);
    for (linguas) |lang| {
        const msgfmt = b.addSystemCommand(&.{ "msgfmt", "--check", "-o" });
        const mo = msgfmt.addOutputFileArg(b.fmt("{s}.mo", .{lang}));
        msgfmt.addFileArg(b.path(b.fmt("po/{s}.po", .{lang})));
        b.getInstallStep().dependOn(&b.addInstallFile(mo, b.fmt("share/locale/{s}/LC_MESSAGES/trapezist.mo", .{lang})).step);
    }
    const schemas = b.addSystemCommand(&.{ "glib-compile-schemas", "--strict", "--targetdir" });
    const schemas_dir = schemas.addOutputDirectoryArg("schemas");
    schemas.addDirectoryArg(b.path("data/schemas"));
    schemas.addFileInput(b.path("data/schemas/io.arrufat.trapezist.gschema.xml"));
    b.getInstallStep().dependOn(&b.addInstallDirectory(.{
        .source_dir = schemas_dir,
        .install_dir = .prefix,
        .install_subdir = "share/trapezist",
    }).step);

    const pot_step = b.step("pot", "Gather the strings to translate into po/trapezist.pot");
    const pot = b.addSystemCommand(&.{"sh"});
    pot.addFileArg(b.path("po/update-pot.sh"));
    pot.has_side_effects = true;
    pot_step.dependOn(&pot.step);

    if (target.result.os.tag == .windows) {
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
        installTranslated(b, linguas, "--desktop", "data/io.arrufat.trapezist.desktop", "share/applications/io.arrufat.trapezist.desktop");
        installTranslated(b, linguas, "--xml", "data/io.arrufat.trapezist.metainfo.xml", "share/metainfo/io.arrufat.trapezist.metainfo.xml");
        // For gsettings and dconf-editor
        b.installFile("data/schemas/io.arrufat.trapezist.gschema.xml", "share/glib-2.0/schemas/io.arrufat.trapezist.gschema.xml");
        b.installFile(
            "data/icons/hicolor/scalable/apps/io.arrufat.trapezist.svg",
            "share/icons/hicolor/scalable/apps/io.arrufat.trapezist.svg",
        );
        b.installFile(
            "data/icons/hicolor/symbolic/apps/io.arrufat.trapezist-symbolic.svg",
            "share/icons/hicolor/symbolic/apps/io.arrufat.trapezist-symbolic.svg",
        );
        const search_provider = b.option(bool, "search-provider", "Install GNOME Shell search provider files (default: true on Linux)") orelse
            (target.result.os.tag == .linux);
        if (search_provider) {
            b.installFile(
                "data/io.arrufat.trapezist.search-provider.ini",
                "share/gnome-shell/search-providers/io.arrufat.trapezist.search-provider.ini",
            );
            b.installFile(
                "data/io.arrufat.trapezist.SearchProvider.service",
                "share/dbus-1/services/io.arrufat.trapezist.SearchProvider.service",
            );
        }
        installDevel(b);
    }

    const run_step = b.step("run", "Run Trapezist (tpz)");
    const run_cmd = b.addRunArtifact(exe);
    run_cmd.step.dependOn(b.getInstallStep());
    run_cmd.addPassthruArgs();
    run_step.dependOn(&run_cmd.step);

    const version_step = b.step("version", "Print the resolved version");
    const version_exe = b.addExecutable(.{
        .name = "print-version",
        .root_module = b.createModule(.{
            .root_source_file = b.addWriteFiles().add("print_version.zig",
                \\const std = @import("std");
                \\const version = @import("build_options").version;
                \\
                \\pub fn main(init: std.process.Init) !void {
                \\    var buf: [128]u8 = undefined;
                \\    var stdout = std.Io.File.stdout().writer(init.io, &buf);
                \\    try stdout.interface.writeAll(version ++ "\n");
                \\    try stdout.interface.flush();
                \\}
            ),
            .target = b.graph.host,
        }),
    });
    version_exe.root_module.addOptions("build_options", build_options);
    version_step.dependOn(&b.addRunArtifact(version_exe).step);

    const check_step = b.step("check", "Check compilation without installing");
    check_step.dependOn(&exe.step);

    const lib_mod = b.createModule(.{
        .root_source_file = b.path("src/capi/capi.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .strip = optimize == .fast or optimize == .small,
        .imports = &.{
            // Hide shim symbols so only capi.zig's `tpz_*` exports are visible.
            .{ .name = "core", .module = core.module(b, std.mem.concat(b.allocator, []const u8, &.{ c_flags, &.{"-fvisibility=hidden"} }) catch @panic("OOM")) },
        },
    });
    lib_mod.addOptions("build_options", build_options);

    const lib = if (wasi) b.addExecutable(.{ .name = "trapezist", .root_module = lib_mod }) else b.addLibrary(.{
        .name = "trapezist",
        .linkage = .dynamic,
        .root_module = lib_mod,
    });
    if (wasi) {
        lib.entry = .disabled;
        lib.wasi_exec_model = .reactor;
        lib.root_module.export_symbol_names = cApiNames(b);
        lib_mod.addCSourceFile(.{ .file = b.path("src/capi/wasi.c"), .flags = c_flags });

        const web_step = b.step("web", "Build the web bridge into zig-out/web (with -Dtarget=wasm32-wasi)");
        web_step.dependOn(&b.addInstallDirectory(.{
            .source_dir = b.path("web"),
            .install_dir = .prefix,
            .install_subdir = "web",
            .include_extensions = &.{".js"},
        }).step);
        web_step.dependOn(&b.addInstallArtifact(lib, .{ .dest_dir = .{ .override = .{ .custom = "web" } } }).step);
    }
    if (android) |a| {
        lib.setLibCFile(a.libc_file);
        // The Android app's JNI glue, jni.zig; it copies pages into Bitmaps
        const jni_translator: Translator = .init(translate_c, .{
            .c_source_file = b.path("src/capi/jni.h"),
            .target = target,
            .optimize = optimize,
            .default_init = true,
            .libc_file = a.libc_file,
        });
        a.defineApiLevel(b, jni_translator);
        lib_mod.addImport("jni_c", jni_translator.mod);
        lib_mod.addLibraryPath(.{ .cwd_relative = a.lib_dir });
        lib_mod.linkSystemLibrary("jnigraphics", .{ .use_pkg_config = .no });
    } else if (jni_jdk) |jdk| {
        // Desktop JVM JNI glue, jni.zig; returns RGBA pixels for Skia
        const jni_translator: Translator = .init(translate_c, .{
            .c_source_file = b.path("src/capi/jni.h"),
            .target = target,
            .optimize = optimize,
            .default_init = true,
        });
        jni_translator.addIncludePath(.{ .cwd_relative = b.pathJoin(&.{ jdk, "include" }) });
        const os_include = switch (target.result.os.tag) {
            .linux => "linux",
            .macos => "darwin",
            .windows => "win32",
            else => |tag| std.debug.panic("No JDK JNI headers for {t}", .{tag}),
        };
        jni_translator.addIncludePath(.{ .cwd_relative = b.pathJoin(&.{ jdk, "include", os_include }) });
        lib_mod.addImport("jni_c", jni_translator.mod);
    }
    const lib_step = b.step("lib", "Build libtrapezist, the document core as a C library");
    lib_step.dependOn(&b.addInstallArtifact(lib, .{}).step);
    lib_step.dependOn(&b.addInstallHeaderFile(b.path("src/capi/trapezist.h"), "trapezist.h").step);
    check_step.dependOn(&lib.step);

    const test_step = b.step("test", "Run unit tests");

    const unit_tests = [_]struct { name: []const u8, path: []const u8 }{
        .{ .name = "layout-tests", .path = "src/core/Layout.zig" },
        .{ .name = "geometry-tests", .path = "src/core/geometry.zig" },
        .{ .name = "cache-tests", .path = "src/core/cache.zig" },
        .{ .name = "dark-tests", .path = "src/core/dark.zig" },
        .{ .name = "diff-tests", .path = "src/core/diff.zig" },
        .{ .name = "page-ranges-tests", .path = "src/core/page_ranges.zig" },
        .{ .name = "page-grid-tests", .path = "src/gtk/PageGrid.zig" },
        .{ .name = "keymap-tests", .path = "src/gtk/keymap.zig" },
        .{ .name = "history-tests", .path = "src/gtk/Window/JumpHistory.zig" },
        .{ .name = "vim-nav-tests", .path = "src/gtk/Window/VimNav.zig" },
        .{ .name = "annotator-tests", .path = "src/gtk/Annotator.zig" },
        .{ .name = "signatures-tests", .path = "src/gtk/signatures.zig" },
        .{ .name = "page-picker-tests", .path = "src/gtk/PagePicker.zig" },
        .{ .name = "presentation-tests", .path = "src/gtk/Presentation.zig" },
        .{ .name = "settings-tests", .path = "src/gtk/settings.zig" },
        .{ .name = "search-provider-tests", .path = "src/gtk/search_provider.zig" },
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

    const core_tests = b.addTest(.{ .name = "core-tests", .root_module = core.module(b, c_flags) });
    test_step.dependOn(&b.addRunArtifact(core_tests).step);
    const capi_tests = b.addTest(.{ .name = "capi-tests", .root_module = lib_mod });
    test_step.dependOn(&b.addRunArtifact(capi_tests).step);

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

const base_c_flags = [_][]const u8{
    "-std=c11",
    "-Wall",
    "-Wextra",
    "-Wno-unused-parameter",
};

/// setjmp and longjmp on wasm exceptions, for MuPDF's fz_try
const wasm_sjlj_flags = [_][]const u8{
    "-mllvm",
    "-wasm-enable-sjlj",
    "-mexception-handling",
};

/// The calls trapezist.h declares, by the last word before each declaration's parenthesis
fn cApiNames(b: *std.Build) []const []const u8 {
    // Read while configuring, which is cached: a call added to the header must configure again
    b.dependOnFileContents(b.path("src/capi/trapezist.h"));
    const header = b.root.root_dir.handle.readFileAlloc(b.graph.io, "src/capi/trapezist.h", b.allocator, .unlimited) catch |err|
        std.debug.panic("Reading trapezist.h: {t}", .{err});
    var names: std.ArrayList([]const u8) = .empty;
    var lines = std.mem.splitScalar(u8, header, '\n');
    while (lines.next()) |line| {
        if (line.len == 0 or line[0] == ' ' or line[0] == '#' or line[0] == '/' or line[0] == '*') continue;
        const open = std.mem.findScalar(u8, line, '(') orelse continue;
        const start = (std.mem.findLastAny(u8, line[0..open], " *") orelse continue) + 1;
        if (std.mem.startsWith(u8, line[start..open], "tpz_")) names.append(b.allocator, line[start..open]) catch @panic("OOM");
    }
    return names.items;
}

/// The target, with wasm exceptions on wasm32-wasi: setjmp needs them
fn withWasmExceptions(b: *std.Build, target: std.Build.ResolvedTarget) std.Build.ResolvedTarget {
    if (target.result.os.tag != .wasi) return target;
    var query = target.query;
    query.cpu_features_add.addFeature(@backingInt(std.Target.wasm.Feature.exception_handling));
    return b.resolveTargetQuery(query);
}

/// The document core as a module: src/core, with MuPDF and its shim
const Core = struct {
    mupdf: MuPdf,
    mupdf_c: *std.Build.Module,
    openssl_c: *std.Build.Module,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,

    /// A module of its own for each artifact, as the shim's C flags differ
    fn module(c: Core, b: *std.Build, shim_flags: []const []const u8) *std.Build.Module {
        const mod = b.createModule(.{
            .root_source_file = b.path("src/core/root.zig"),
            .target = c.target,
            .optimize = c.optimize,
            .link_libc = true,
            .imports = &.{
                .{ .name = "mupdf_c", .module = c.mupdf_c },
                .{ .name = "openssl_c", .module = c.openssl_c },
            },
        });
        mod.addIncludePath(b.path("src/core/c"));
        c.mupdf.addShim(b, mod, shim_flags);
        return mod;
    }
};

/// Where MuPDF comes from: the system's, by pkg-config, a prefix such as one made from
/// MuPDF's Android AAR, or for the web its source, built here
const MuPdf = struct {
    prefix: ?[]const u8 = null,
    lib_name: []const u8 = "mupdf",
    recolor: bool = true,
    ocr: bool = true,
    /// Built from source, by deps/mupdf, with its headers
    lib: ?*std.Build.Step.Compile = null,

    /// null until the build runner has fetched the source
    fn fromSource(b: *std.Build, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode) ?MuPdf {
        const dep = b.lazyDependency("mupdf", .{ .target = target, .optimize = optimize }) orelse return null;
        return .{ .lib = dep.artifact("mupdf") };
    }

    /// The shim's C source, built against this MuPDF and linked with it
    fn addShim(m: MuPdf, b: *std.Build, mod: *std.Build.Module, flags: []const []const u8) void {
        if (m.lib) |lib| {
            mod.addCSourceFile(.{ .file = b.path("src/core/c/mupdf_shim.c"), .flags = flags });
            mod.linkLibrary(lib);
            return;
        }
        if (m.prefix) |prefix| {
            mod.addIncludePath(.{ .cwd_relative = b.pathJoin(&.{ prefix, "include" }) });
            mod.addLibraryPath(.{ .cwd_relative = b.pathJoin(&.{ prefix, "lib" }) });
        }
        const recolor: []const []const u8 = if (m.recolor) &.{} else &.{"-DTPZ_NO_RECOLOR"};
        const ocr: []const []const u8 = if (m.ocr) &.{} else &.{"-DTPZ_NO_OCR"};
        const all_flags = std.mem.concat(b.allocator, []const u8, &.{ flags, recolor, ocr }) catch @panic("OOM");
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

    /// Clang defines these from a versioned triple, which translate-c doesn't pass; NDK
    /// r30's headers refuse to build without them. Aro defines them since 2acd4ac; drop
    /// this once translate_c pins an Aro that has it.
    fn defineApiLevel(a: AndroidNdk, b: *std.Build, t: Translator) void {
        const level = b.fmt("{d}", .{a.api_level});
        t.defineCMacro("__ANDROID_API__", level);
        t.defineCMacro("__ANDROID_MIN_SDK_VERSION__", level);
    }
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

/// The languages translated, one per line in po/LINGUAS
fn readLinguas(b: *std.Build) []const []const u8 {
    b.dependOnFileContents(b.path("po/LINGUAS"));
    const text = b.root.root_dir.handle.readFileAlloc(b.graph.io, "po/LINGUAS", b.allocator, .unlimited) catch return &.{};
    var langs: std.ArrayList([]const u8) = .empty;
    var it = std.mem.tokenizeAny(u8, text, " \r\n");
    while (it.next()) |lang| {
        if (lang[0] == '#') continue;
        langs.append(b.allocator, lang) catch @panic("OOM");
    }
    return langs.items;
}

/// Install `src` at `dest`, with the translations of its strings merged in by msgfmt in
/// `mode`, --desktop or --xml
fn installTranslated(b: *std.Build, linguas: []const []const u8, mode: []const u8, src: []const u8, dest: []const u8) void {
    if (linguas.len == 0) return b.installFile(src, dest);
    const msgfmt = b.addSystemCommand(&.{ "msgfmt", mode, "-d" });
    msgfmt.addDirectoryArg(b.path("po"));
    msgfmt.addFileInput(b.path("po/LINGUAS"));
    for (linguas) |lang| msgfmt.addFileInput(b.path(b.fmt("po/{s}.po", .{lang})));
    msgfmt.addArg("--template");
    msgfmt.addFileArg(b.path(src));
    msgfmt.addArg("-o");
    const out = msgfmt.addOutputFileArg(std.fs.path.basename(src));
    b.getInstallStep().dependOn(&b.addInstallFile(out, dest).step);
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

    // Git state is outside the configure cache
    b.graph.poisonCache();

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

/// Debug builds run as io.arrufat.trapezist.Devel, which the desktop finds no icon for unless
/// a desktop file of that name is installed: this puts one in ~/.local/share, running the
/// build in zig-out
fn installDevel(b: *std.Build) void {
    const step = b.step("devel", "Give debug builds their own icon in the dock: install a desktop file and icon in ~/.local/share");
    const run = b.addSystemCommand(&.{"sh"});
    run.addFileArg(b.path("data/install-devel.sh"));
    run.addFileArg(b.path("data/icons/hicolor/scalable/apps/io.arrufat.trapezist.Devel.svg"));
    run.has_side_effects = true;
    run.step.dependOn(b.getInstallStep());
    step.dependOn(&run.step);
}
