//! MuPDF from source, as one static library named mupdf with its headers, for targets
//! with no MuPDF to link, such as wasm32-wasi. Options as MuPDF's own web build: no
//! JavaScript, XPS, SVG, Brotli, barcodes or OCR; the base 14 fonts and Droid's CJK
//! fallback (TOFU, TOFU_CJK_EXT), no hyphenation. The source lists follow MuPDF's Makefile
//! and Makethird, 1.28.7: check them when moving to a new version.

const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = withWasmExceptions(b, b.standardTargetOptions(.{}));
    const optimize = b.standardOptimizeOption(.{});
    const dep = b.lazyDependency("mupdf", .{}) orelse return;

    // wasi-libc lacks what wasi.h stands in for; fz_try needs setjmp, on wasm exceptions
    const c_flags: []const []const u8 = if (target.result.os.tag == .wasi)
        &.{ "-mllvm", "-wasm-enable-sjlj", "-mexception-handling", "-include", b.pathJoin(&.{ b.root.root_dir.path orelse ".", b.root.sub_path, "wasi.h" }) }
    else
        &.{};

    const mod = b.createModule(.{
        .root_source_file = fonts(b),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        // For harfbuzz, though without exceptions or RTTI
        .link_libcpp = true,
        // MuPDF's C isn't written for UBSan's traps
        .sanitize_c = .off,
    });
    const lib = b.addLibrary(.{ .name = "mupdf", .linkage = .static, .root_module = mod });
    for (embedded_fonts) |path| mod.addAnonymousImport(fontName(b, path), .{ .root_source_file = dep.path(path) });

    const common = concat(b, &.{
        c_flags,
        &features,
        if (optimize == .debug) &.{} else &.{"-DNDEBUG"},
        // Only the library's user decides what a wasm module exports
        &.{ "-fvisibility=hidden", "-DFT_PUBLIC_FUNCTION_ATTRIBUTE=" },
    });

    const groups = [_]struct { files: []const []const u8, flags: []const []const u8 }{
        .{ .files = &cmarkgfm, .flags = &.{
            "-Ithirdparty/cmark-gfm/src",
            "-Iscripts/cmark-gfm",
            "-Ithirdparty/cmark-gfm/extensions",
            "-DCMARK_GFM_STATIC_DEFINE",
        } },
        .{ .files = &freetype, .flags = &.{
            "-Ithirdparty/freetype/include",
            "-Iscripts/freetype",
            "-DFT_CONFIG_MODULES_H=\"slimftmodules.h\"",
            "-DFT_CONFIG_OPTIONS_H=\"slimftoptions.h\"",
            "-DFT2_BUILD_LIBRARY",
        } },
        .{ .files = &gumbo, .flags = &.{ "-Ithirdparty/gumbo-parser/src", "-std=c99" } },
        .{ .files = &harfbuzz, .flags = &.{
            "-Ithirdparty/harfbuzz/src",       "-Iinclude/mupdf",               "-Ithirdparty/freetype/include",
            "-Iscripts/freetype",              "-DHAVE_FALLBACK=1",             "-DHAVE_FREETYPE",
            "-DHAVE_OT",                       "-DHAVE_ROUND",                  "-DHAVE_UCDN",
            "-DHB_NO_MT",                      "-DHB_NO_PRAGMA_GCC_DIAGNOSTIC", "-w",
            "-Dhb_malloc_impl=fz_hb_malloc",   "-Dhb_calloc_impl=fz_hb_calloc", "-Dhb_free_impl=fz_hb_free",
            "-Dhb_realloc_impl=fz_hb_realloc", "-fno-exceptions",               "-fno-rtti",
            "-fno-threadsafe-statics",         "-fvisibility-inlines-hidden",   "-std=gnu++11",
        } },
        .{ .files = &libjpeg, .flags = &.{ "-Ithirdparty/libjpeg", "-Iscripts/libjpeg" } },
        .{ .files = &lcms2, .flags = &.{
            "-Ithirdparty/lcms2/include",
            "-DHAVE_LCMS2MT",
            "-DLCMS2MT_PREFIX=lcms2mt_",
        } },
        .{ .files = &zlib, .flags = &.{ "-Ithirdparty/zlib", "-DHAVE_UNISTD_H", "-DHAVE_STDARG_H" } },
        .{ .files = &jbig2dec, .flags = &.{
            "-Ithirdparty/jbig2dec",
            "-Iinclude",
            "-DHAVE_STDINT_H",
            "-DJBIG_EXTERNAL_MEMENTO_H=\"mupdf/memento.h\"",
        } },
        .{ .files = &openjpeg, .flags = &.{
            "-Ithirdparty/openjpeg/src/lib/openjp2",
            "-DOPJ_STATIC",
            "-DOPJ_HAVE_INTTYPES_H",
            "-DOPJ_HAVE_STDINT_H",
            "-DMUTEX_pthread=0",
        } },
    };
    for (groups) |g| addSources(mod, dep, g.files, concat(b, &.{ common, g.flags }));

    // MuPDF itself: every source of the formats it reads, with every library's headers
    const mupdf_flags = concat(b, &.{ common, &.{"-Iinclude"}, &third_flags });
    var core: std.ArrayList([]const u8) = .empty;
    for ([_][]const u8{ "source/fitz", "source/pdf", "source/html", "source/reflow", "source/cbz" }) |dir|
        listSources(b, dep, dir, &core);
    addSources(mod, dep, core.items, mupdf_flags);
    addSources(mod, dep, &.{"source/fitz/memento.c"}, concat(b, &.{ mupdf_flags, &.{"-DMEMENTO_MUPDF_HACKS"} }));

    lib.installHeadersDirectory(dep.path("include"), "", .{});
    b.installArtifact(lib);
}

/// The target, with wasm exceptions on wasm32-wasi: setjmp needs them
fn withWasmExceptions(b: *std.Build, target: std.Build.ResolvedTarget) std.Build.ResolvedTarget {
    if (target.result.os.tag != .wasi) return target;
    var query = target.query;
    query.cpu_features_add.addFeature(@backingInt(std.Target.wasm.Feature.exception_handling));
    return b.resolveTargetQuery(query);
}

/// As MuPDF's Makefile sets them
const features = [_][]const u8{
    "-DFZ_ENABLE_BROTLI=0",
    "-DFZ_ENABLE_JS=0",
    "-DFZ_ENABLE_XPS=0",
    "-DFZ_ENABLE_SVG=0",
    "-DFZ_ENABLE_DOCX_OUTPUT=0",
    "-DFZ_ENABLE_BARCODE=0",
    "-DFZ_ENABLE_HYPHEN=0",
    "-DTOFU",
    "-DTOFU_CJK_EXT",
};

/// Makethird's THIRD_CFLAGS: what MuPDF needs of the libraries' headers
const third_flags = [_][]const u8{
    "-Ithirdparty/cmark-gfm/src",
    "-Iscripts/cmark-gfm",
    "-Ithirdparty/cmark-gfm/extensions",
    "-DCMARK_GFM_STATIC_DEFINE",
    "-Ithirdparty/freetype/include",
    "-Iscripts/freetype",
    "-Ithirdparty/gumbo-parser/src",
    "-Ithirdparty/harfbuzz/src",
    "-Ithirdparty/libjpeg",
    "-Iscripts/libjpeg",
    "-Ithirdparty/lcms2/include",
    "-DHAVE_LCMS2MT",
    "-DLCMS2MT_PREFIX=lcms2mt_",
    "-Ithirdparty/zlib",
    "-Ithirdparty/jbig2dec",
    "-Ithirdparty/openjpeg/src/lib/openjp2",
    "-DOPJ_STATIC",
    "-DOPJ_HAVE_INTTYPES_H",
    "-DOPJ_HAVE_STDINT_H",
};

/// The fonts TOFU and TOFU_CJK_EXT keep, embedded as MuPDF's Makefile would without objcopy:
/// `_binary_<file name>` and `_binary_<file name>_size`, dots and dashes as underscores
const embedded_fonts = [_][]const u8{
    "resources/fonts/urw/Dingbats.cff",
    "resources/fonts/urw/NimbusBoxes-Regular.cff",
    "resources/fonts/urw/NimbusMonoPS-Bold.cff",
    "resources/fonts/urw/NimbusMonoPS-BoldItalic.cff",
    "resources/fonts/urw/NimbusMonoPS-Italic.cff",
    "resources/fonts/urw/NimbusMonoPS-Regular.cff",
    "resources/fonts/urw/NimbusRoman-Bold.cff",
    "resources/fonts/urw/NimbusRoman-BoldItalic.cff",
    "resources/fonts/urw/NimbusRoman-Italic.cff",
    "resources/fonts/urw/NimbusRoman-Regular.cff",
    "resources/fonts/urw/NimbusSans-Bold.cff",
    "resources/fonts/urw/NimbusSans-BoldItalic.cff",
    "resources/fonts/urw/NimbusSans-Italic.cff",
    "resources/fonts/urw/NimbusSans-Regular.cff",
    "resources/fonts/urw/StandardSymbolsPS.cff",
    "resources/fonts/droid/DroidSansFallback.ttf",
};

/// A Zig file that embeds embedded_fonts and exports them under MuPDF's names
fn fonts(b: *std.Build) std.Build.LazyPath {
    var src: std.ArrayList(u8) = .empty;
    src.appendSlice(b.allocator, "// Generated by deps/mupdf/build.zig: MuPDF's embedded fonts\n") catch @panic("OOM");
    for (embedded_fonts) |path| {
        src.print(b.allocator,
            \\
            \\const {0s} = @embedFile("{0s}").*;
            \\const {0s}_size: c_uint = {0s}.len;
            \\comptime {{
            \\    @export(&{0s}, .{{ .name = "_binary_{0s}", .visibility = .hidden }});
            \\    @export(&{0s}_size, .{{ .name = "_binary_{0s}_size", .visibility = .hidden }});
            \\}}
            \\
        , .{fontName(b, path)}) catch @panic("OOM");
    }
    return b.addWriteFiles().add("fonts.zig", src.items);
}

/// NimbusSans_Regular_cff for resources/fonts/urw/NimbusSans-Regular.cff
fn fontName(b: *std.Build, path: []const u8) []const u8 {
    const name = b.allocator.dupe(u8, std.fs.path.basename(path)) catch @panic("OOM");
    for (name) |*c| {
        if (c.* == '.' or c.* == '-') c.* = '_';
    }
    return name;
}

/// Flags as the Makefile gives them, with each -I made a path into MuPDF's source rather
/// than the build root
fn addSources(mod: *std.Build.Module, dep: *std.Build.Dependency, files: []const []const u8, flags: []const []const u8) void {
    const b = mod.owner;
    const root = b.pathJoin(&.{ dep.builder.root.root_dir.path orelse ".", dep.builder.root.sub_path });
    const resolved = b.allocator.alloc([]const u8, flags.len) catch @panic("OOM");
    for (resolved, flags) |*r, f| {
        r.* = if (std.mem.startsWith(u8, f, "-I")) b.fmt("-I{s}", .{b.pathJoin(&.{ root, f[2..] })}) else f;
    }
    mod.addCSourceFiles(.{ .root = dep.path(""), .files = files, .flags = resolved });
}

/// The .c and .cpp files of dir, sorted, as the Makefile's wildcards
fn listSources(b: *std.Build, dep: *std.Build.Dependency, dir: []const u8, out: *std.ArrayList([]const u8)) void {
    const io = b.graph.io;
    const root = dep.builder.root;
    const path = b.pathJoin(&.{ root.sub_path, dir });
    var d = root.root_dir.handle.openDir(io, path, .{ .iterate = true }) catch |err|
        std.debug.panic("Listing MuPDF's {s}: {t}", .{ dir, err });
    defer d.close(io);
    const start = out.items.len;
    var it = d.iterate();
    while (it.next(io) catch |err| std.debug.panic("Listing MuPDF's {s}: {t}", .{ dir, err })) |entry| {
        if (entry.kind != .file) continue;
        const ext = std.fs.path.extension(entry.name);
        if (!std.mem.eql(u8, ext, ".c") and !std.mem.eql(u8, ext, ".cpp")) continue;
        // Built on its own, with its own define
        if (std.mem.eql(u8, entry.name, "memento.c")) continue;
        out.append(b.allocator, b.pathJoin(&.{ dir, entry.name })) catch @panic("OOM");
    }
    std.mem.sort([]const u8, out.items[start..], {}, lessThan);
}

fn lessThan(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.order(u8, a, b) == .lt;
}

fn concat(b: *std.Build, parts: []const []const []const u8) []const []const u8 {
    return std.mem.concat(b.allocator, []const u8, parts) catch @panic("OOM");
}

// ---- Third-party sources, as Makethird lists them ----

const cmarkgfm = [_][]const u8{
    "thirdparty/cmark-gfm/src/arena.c",
    "thirdparty/cmark-gfm/src/blocks.c",
    "thirdparty/cmark-gfm/src/buffer.c",
    "thirdparty/cmark-gfm/src/cmark.c",
    "thirdparty/cmark-gfm/src/cmark_ctype.c",
    "thirdparty/cmark-gfm/src/footnotes.c",
    "thirdparty/cmark-gfm/src/houdini_href_e.c",
    "thirdparty/cmark-gfm/src/houdini_html_e.c",
    "thirdparty/cmark-gfm/src/houdini_html_u.c",
    "thirdparty/cmark-gfm/src/html.c",
    "thirdparty/cmark-gfm/src/inlines.c",
    "thirdparty/cmark-gfm/src/iterator.c",
    "thirdparty/cmark-gfm/src/linked_list.c",
    "thirdparty/cmark-gfm/src/map.c",
    "thirdparty/cmark-gfm/src/node.c",
    "thirdparty/cmark-gfm/src/plugin.c",
    "thirdparty/cmark-gfm/src/references.c",
    "thirdparty/cmark-gfm/src/registry.c",
    "thirdparty/cmark-gfm/src/scanners.c",
    "thirdparty/cmark-gfm/src/syntax_extension.c",
    "thirdparty/cmark-gfm/src/utf8.c",
    "thirdparty/cmark-gfm/extensions/autolink.c",
    "thirdparty/cmark-gfm/extensions/core-extensions.c",
    "thirdparty/cmark-gfm/extensions/ext_scanners.c",
    "thirdparty/cmark-gfm/extensions/strikethrough.c",
    "thirdparty/cmark-gfm/extensions/table.c",
    "thirdparty/cmark-gfm/extensions/tagfilter.c",
    "thirdparty/cmark-gfm/extensions/tasklist.c",
    "thirdparty/cmark-gfm/extensions/autoheaderid.c",
};

const freetype = [_][]const u8{
    "thirdparty/freetype/src/base/ftbase.c",
    "thirdparty/freetype/src/base/ftbbox.c",
    "thirdparty/freetype/src/base/ftbitmap.c",
    "thirdparty/freetype/src/base/ftdebug.c",
    "thirdparty/freetype/src/base/ftfstype.c",
    "thirdparty/freetype/src/base/ftgasp.c",
    "thirdparty/freetype/src/base/ftglyph.c",
    "thirdparty/freetype/src/base/ftinit.c",
    "thirdparty/freetype/src/base/ftstroke.c",
    "thirdparty/freetype/src/base/ftsynth.c",
    "thirdparty/freetype/src/base/ftsystem.c",
    "thirdparty/freetype/src/base/fttype1.c",
    "thirdparty/freetype/src/cff/cff.c",
    "thirdparty/freetype/src/cid/type1cid.c",
    "thirdparty/freetype/src/psaux/psaux.c",
    "thirdparty/freetype/src/pshinter/pshinter.c",
    "thirdparty/freetype/src/psnames/psnames.c",
    "thirdparty/freetype/src/raster/raster.c",
    "thirdparty/freetype/src/sfnt/sfnt.c",
    "thirdparty/freetype/src/smooth/smooth.c",
    "thirdparty/freetype/src/truetype/truetype.c",
    "thirdparty/freetype/src/type1/type1.c",
};

const gumbo = [_][]const u8{
    "thirdparty/gumbo-parser/src/attribute.c",
    "thirdparty/gumbo-parser/src/char_ref.c",
    "thirdparty/gumbo-parser/src/error.c",
    "thirdparty/gumbo-parser/src/parser.c",
    "thirdparty/gumbo-parser/src/string_buffer.c",
    "thirdparty/gumbo-parser/src/string_piece.c",
    "thirdparty/gumbo-parser/src/tag.c",
    "thirdparty/gumbo-parser/src/tokenizer.c",
    "thirdparty/gumbo-parser/src/utf8.c",
    "thirdparty/gumbo-parser/src/util.c",
    "thirdparty/gumbo-parser/src/vector.c",
};

const harfbuzz = [_][]const u8{
    "thirdparty/harfbuzz/src/graph/gsubgpos-context.cc",
    "thirdparty/harfbuzz/src/hb-aat-layout.cc",
    "thirdparty/harfbuzz/src/hb-aat-map.cc",
    "thirdparty/harfbuzz/src/hb-blob.cc",
    "thirdparty/harfbuzz/src/hb-buffer.cc",
    "thirdparty/harfbuzz/src/hb-buffer-verify.cc",
    "thirdparty/harfbuzz/src/hb-buffer-serialize.cc",
    "thirdparty/harfbuzz/src/hb-common.cc",
    "thirdparty/harfbuzz/src/hb-draw.cc",
    "thirdparty/harfbuzz/src/hb-face.cc",
    "thirdparty/harfbuzz/src/hb-face-builder.cc",
    "thirdparty/harfbuzz/src/hb-fallback-shape.cc",
    "thirdparty/harfbuzz/src/hb-font.cc",
    "thirdparty/harfbuzz/src/hb-ft.cc",
    "thirdparty/harfbuzz/src/hb-map.cc",
    "thirdparty/harfbuzz/src/hb-number.cc",
    "thirdparty/harfbuzz/src/hb-ot-cff1-table.cc",
    "thirdparty/harfbuzz/src/hb-ot-cff2-table.cc",
    "thirdparty/harfbuzz/src/hb-ot-color.cc",
    "thirdparty/harfbuzz/src/hb-ot-face.cc",
    "thirdparty/harfbuzz/src/hb-ot-font.cc",
    "thirdparty/harfbuzz/src/hb-ot-layout.cc",
    "thirdparty/harfbuzz/src/hb-ot-map.cc",
    "thirdparty/harfbuzz/src/hb-ot-math.cc",
    "thirdparty/harfbuzz/src/hb-ot-meta.cc",
    "thirdparty/harfbuzz/src/hb-ot-metrics.cc",
    "thirdparty/harfbuzz/src/hb-ot-name.cc",
    "thirdparty/harfbuzz/src/hb-ot-shape.cc",
    "thirdparty/harfbuzz/src/hb-ot-shape-fallback.cc",
    "thirdparty/harfbuzz/src/hb-ot-shape-normalize.cc",
    "thirdparty/harfbuzz/src/hb-ot-shaper-arabic.cc",
    "thirdparty/harfbuzz/src/hb-ot-shaper-default.cc",
    "thirdparty/harfbuzz/src/hb-ot-shaper-hangul.cc",
    "thirdparty/harfbuzz/src/hb-ot-shaper-hebrew.cc",
    "thirdparty/harfbuzz/src/hb-ot-shaper-indic.cc",
    "thirdparty/harfbuzz/src/hb-ot-shaper-indic-table.cc",
    "thirdparty/harfbuzz/src/hb-ot-shaper-khmer.cc",
    "thirdparty/harfbuzz/src/hb-ot-shaper-myanmar.cc",
    "thirdparty/harfbuzz/src/hb-ot-shaper-syllabic.cc",
    "thirdparty/harfbuzz/src/hb-ot-shaper-thai.cc",
    "thirdparty/harfbuzz/src/hb-ot-shaper-use.cc",
    "thirdparty/harfbuzz/src/hb-ot-shaper-vowel-constraints.cc",
    "thirdparty/harfbuzz/src/hb-ot-tag.cc",
    "thirdparty/harfbuzz/src/hb-ot-var.cc",
    "thirdparty/harfbuzz/src/hb-outline.cc",
    "thirdparty/harfbuzz/src/hb-paint.cc",
    "thirdparty/harfbuzz/src/hb-paint-bounded.cc",
    "thirdparty/harfbuzz/src/hb-paint-extents.cc",
    "thirdparty/harfbuzz/src/hb-set.cc",
    "thirdparty/harfbuzz/src/hb-shape.cc",
    "thirdparty/harfbuzz/src/hb-shape-plan.cc",
    "thirdparty/harfbuzz/src/hb-shaper.cc",
    "thirdparty/harfbuzz/src/hb-static.cc",
    "thirdparty/harfbuzz/src/hb-subset.cc",
    "thirdparty/harfbuzz/src/hb-subset-cff1.cc",
    "thirdparty/harfbuzz/src/hb-subset-cff2.cc",
    "thirdparty/harfbuzz/src/hb-subset-cff-common.cc",
    "thirdparty/harfbuzz/src/hb-subset-input.cc",
    "thirdparty/harfbuzz/src/hb-subset-instancer-iup.cc",
    "thirdparty/harfbuzz/src/hb-subset-instancer-solver.cc",
    "thirdparty/harfbuzz/src/hb-subset-plan.cc",
    "thirdparty/harfbuzz/src/hb-subset-plan-layout.cc",
    "thirdparty/harfbuzz/src/hb-subset-plan-var.cc",
    "thirdparty/harfbuzz/src/hb-subset-table-cff.cc",
    "thirdparty/harfbuzz/src/hb-subset-table-color.cc",
    "thirdparty/harfbuzz/src/hb-subset-table-layout.cc",
    "thirdparty/harfbuzz/src/hb-subset-table-other.cc",
    "thirdparty/harfbuzz/src/hb-subset-table-var.cc",
    "thirdparty/harfbuzz/src/hb-ucd.cc",
    "thirdparty/harfbuzz/src/hb-unicode.cc",
    "thirdparty/harfbuzz/src/OT/Var/VARC/VARC.cc",
};

const libjpeg = [_][]const u8{
    "thirdparty/libjpeg/jaricom.c",
    "thirdparty/libjpeg/jcapimin.c",
    "thirdparty/libjpeg/jcapistd.c",
    "thirdparty/libjpeg/jcarith.c",
    "thirdparty/libjpeg/jccoefct.c",
    "thirdparty/libjpeg/jccolor.c",
    "thirdparty/libjpeg/jcdctmgr.c",
    "thirdparty/libjpeg/jchuff.c",
    "thirdparty/libjpeg/jcinit.c",
    "thirdparty/libjpeg/jcmainct.c",
    "thirdparty/libjpeg/jcmarker.c",
    "thirdparty/libjpeg/jcmaster.c",
    "thirdparty/libjpeg/jcomapi.c",
    "thirdparty/libjpeg/jcparam.c",
    "thirdparty/libjpeg/jcprepct.c",
    "thirdparty/libjpeg/jcsample.c",
    "thirdparty/libjpeg/jdapimin.c",
    "thirdparty/libjpeg/jdapistd.c",
    "thirdparty/libjpeg/jdarith.c",
    "thirdparty/libjpeg/jdatadst.c",
    "thirdparty/libjpeg/jdatasrc.c",
    "thirdparty/libjpeg/jdcoefct.c",
    "thirdparty/libjpeg/jdcolor.c",
    "thirdparty/libjpeg/jddctmgr.c",
    "thirdparty/libjpeg/jdhuff.c",
    "thirdparty/libjpeg/jdinput.c",
    "thirdparty/libjpeg/jdmainct.c",
    "thirdparty/libjpeg/jdmarker.c",
    "thirdparty/libjpeg/jdmaster.c",
    "thirdparty/libjpeg/jdmerge.c",
    "thirdparty/libjpeg/jdpostct.c",
    "thirdparty/libjpeg/jdsample.c",
    "thirdparty/libjpeg/jdtrans.c",
    "thirdparty/libjpeg/jerror.c",
    "thirdparty/libjpeg/jfdctflt.c",
    "thirdparty/libjpeg/jfdctfst.c",
    "thirdparty/libjpeg/jfdctint.c",
    "thirdparty/libjpeg/jidctflt.c",
    "thirdparty/libjpeg/jidctfst.c",
    "thirdparty/libjpeg/jidctint.c",
    "thirdparty/libjpeg/jmemmgr.c",
    "thirdparty/libjpeg/jquant1.c",
    "thirdparty/libjpeg/jquant2.c",
    "thirdparty/libjpeg/jutils.c",
};

const lcms2 = [_][]const u8{
    "thirdparty/lcms2/src/cmsalpha.c",
    "thirdparty/lcms2/src/cmscam02.c",
    "thirdparty/lcms2/src/cmscgats.c",
    "thirdparty/lcms2/src/cmscnvrt.c",
    "thirdparty/lcms2/src/cmserr.c",
    "thirdparty/lcms2/src/cmsgamma.c",
    "thirdparty/lcms2/src/cmsgmt.c",
    "thirdparty/lcms2/src/cmshalf.c",
    "thirdparty/lcms2/src/cmsintrp.c",
    "thirdparty/lcms2/src/cmsio0.c",
    "thirdparty/lcms2/src/cmsio1.c",
    "thirdparty/lcms2/src/cmslut.c",
    "thirdparty/lcms2/src/cmsmd5.c",
    "thirdparty/lcms2/src/cmsmtrx.c",
    "thirdparty/lcms2/src/cmsnamed.c",
    "thirdparty/lcms2/src/cmsopt.c",
    "thirdparty/lcms2/src/cmspack.c",
    "thirdparty/lcms2/src/cmspcs.c",
    "thirdparty/lcms2/src/cmsplugin.c",
    "thirdparty/lcms2/src/cmsps2.c",
    "thirdparty/lcms2/src/cmssamp.c",
    "thirdparty/lcms2/src/cmssm.c",
    "thirdparty/lcms2/src/cmstypes.c",
    "thirdparty/lcms2/src/cmsvirt.c",
    "thirdparty/lcms2/src/cmswtpnt.c",
    "thirdparty/lcms2/src/cmsxform.c",
};

const zlib = [_][]const u8{
    "thirdparty/zlib/adler32.c",
    "thirdparty/zlib/compress.c",
    "thirdparty/zlib/crc32.c",
    "thirdparty/zlib/deflate.c",
    "thirdparty/zlib/inffast.c",
    "thirdparty/zlib/inflate.c",
    "thirdparty/zlib/inftrees.c",
    "thirdparty/zlib/trees.c",
    "thirdparty/zlib/uncompr.c",
    "thirdparty/zlib/zutil.c",
};

const jbig2dec = [_][]const u8{
    "thirdparty/jbig2dec/jbig2.c",
    "thirdparty/jbig2dec/jbig2_arith.c",
    "thirdparty/jbig2dec/jbig2_arith_iaid.c",
    "thirdparty/jbig2dec/jbig2_arith_int.c",
    "thirdparty/jbig2dec/jbig2_generic.c",
    "thirdparty/jbig2dec/jbig2_halftone.c",
    "thirdparty/jbig2dec/jbig2_huffman.c",
    "thirdparty/jbig2dec/jbig2_hufftab.c",
    "thirdparty/jbig2dec/jbig2_image.c",
    "thirdparty/jbig2dec/jbig2_mmr.c",
    "thirdparty/jbig2dec/jbig2_page.c",
    "thirdparty/jbig2dec/jbig2_refinement.c",
    "thirdparty/jbig2dec/jbig2_segment.c",
    "thirdparty/jbig2dec/jbig2_symbol_dict.c",
    "thirdparty/jbig2dec/jbig2_text.c",
};

const openjpeg = [_][]const u8{
    "thirdparty/openjpeg/src/lib/openjp2/bio.c",
    "thirdparty/openjpeg/src/lib/openjp2/cio.c",
    "thirdparty/openjpeg/src/lib/openjp2/dwt.c",
    "thirdparty/openjpeg/src/lib/openjp2/event.c",
    "thirdparty/openjpeg/src/lib/openjp2/function_list.c",
    "thirdparty/openjpeg/src/lib/openjp2/ht_dec.c",
    "thirdparty/openjpeg/src/lib/openjp2/image.c",
    "thirdparty/openjpeg/src/lib/openjp2/invert.c",
    "thirdparty/openjpeg/src/lib/openjp2/j2k.c",
    "thirdparty/openjpeg/src/lib/openjp2/jp2.c",
    "thirdparty/openjpeg/src/lib/openjp2/mct.c",
    "thirdparty/openjpeg/src/lib/openjp2/mqc.c",
    "thirdparty/openjpeg/src/lib/openjp2/openjpeg.c",
    "thirdparty/openjpeg/src/lib/openjp2/pi.c",
    "thirdparty/openjpeg/src/lib/openjp2/sparse_array.c",
    "thirdparty/openjpeg/src/lib/openjp2/t1.c",
    "thirdparty/openjpeg/src/lib/openjp2/t2.c",
    "thirdparty/openjpeg/src/lib/openjp2/tcd.c",
    "thirdparty/openjpeg/src/lib/openjp2/tgt.c",
    "thirdparty/openjpeg/src/lib/openjp2/thread.c",
};
