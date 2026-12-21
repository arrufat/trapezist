// Synchronous JavaScript wrapper over trapezist.wasm (wasm32 ABI).
// All methods take and return plain JS values / TypedArrays; WASM allocations are scoped
// and freed before returning.

import { Wasi } from './wasi.js';
import { TrapezistError, statuses } from './error.js';

const encoder = new TextEncoder();
const decoder = new TextDecoder();

// Declarative wasm32 C ABI struct layout codec (sizes/offsets checked in src/capi/capi.zig).
const TYPES = {
    i8:   { size: 1, align: 1, get: (v, p) => v.getInt8(p),                  set: (v, p, x) => v.setInt8(p, x) },
    u8:   { size: 1, align: 1, get: (v, p) => v.getUint8(p),                 set: (v, p, x) => v.setUint8(p, x) },
    bool: { size: 1, align: 1, get: (v, p) => v.getUint8(p) !== 0,           set: (v, p, x) => v.setUint8(p, x ? 1 : 0) },
    i32:  { size: 4, align: 4, get: (v, p) => v.getInt32(p, true),           set: (v, p, x) => v.setInt32(p, x, true) },
    u32:  { size: 4, align: 4, get: (v, p) => v.getUint32(p, true),          set: (v, p, x) => v.setUint32(p, x, true) },
    ptr:  { size: 4, align: 4, get: (v, p) => v.getUint32(p, true),          set: (v, p, x) => v.setUint32(p, x, true) },
    f32:  { size: 4, align: 4, get: (v, p) => v.getFloat32(p, true),         set: (v, p, x) => v.setFloat32(p, x, true) },
    i64:  { size: 8, align: 8, get: (v, p) => Number(v.getBigInt64(p, true)), set: (v, p, x) => v.setBigInt64(p, BigInt(Math.trunc(x)), true) },
    rgb:  {
        size: 12,
        align: 4,
        get: (v, p) => [v.getFloat32(p, true), v.getFloat32(p + 4, true), v.getFloat32(p + 8, true)],
        set: (v, p, x) => {
            v.setFloat32(p, x?.[0] ?? 0, true);
            v.setFloat32(p + 4, x?.[1] ?? 0, true);
            v.setFloat32(p + 8, x?.[2] ?? 0, true);
        },
    },
};

function Struct(fields) {
    let off = 0;
    let align = 1;
    const layout = [];
    for (const [name, spec] of fields) {
        const type = typeof spec === 'string' ? TYPES[spec] : spec;
        off = (off + type.align - 1) & ~(type.align - 1);
        if (type.align > align) align = type.align;
        layout.push([name, off, type]);
        off += type.size;
    }
    const size = (off + align - 1) & ~(align - 1);
    return {
        size,
        align,
        get(v, p) {
            const obj = {};
            for (const [name, o, type] of layout) obj[name] = type.get(v, p + o);
            return obj;
        },
        set(v, p, obj) {
            for (const [name, o, type] of layout) {
                if (obj[name] !== undefined) type.set(v, p + o, obj[name]);
            }
        },
    };
}

const Rect = Struct([['x0', 'f32'], ['y0', 'f32'], ['x1', 'f32'], ['y1', 'f32']]);
const Clip = Struct([['x', 'i32'], ['y', 'i32'], ['w', 'i32'], ['h', 'i32']]);
const Pixmap = Struct([['samples', 'ptr'], ['len', 'u32'], ['width', 'i32'], ['height', 'i32'], ['stride', 'i32']]);
const Source = Struct([['path', 'ptr'], ['data', 'ptr'], ['len', 'u32'], ['password', 'ptr']]);
const Dest = Struct([['data', 'ptr'], ['len', 'u32'], ['path', 'ptr']]);
const Changed = Struct([['kind', 'i32'], ['page', 'i32']]);
const OpenOptions = Struct([['password', 'ptr'], ['em', 'f32'], ['publisherStyles', 'bool'], ['bookFont', 'i32'], ['maxStore', 'u32']]);
const OutlineItem = Struct([['title', 'ptr'], ['page', 'i32'], ['y', 'f32'], ['depth', 'i32']]);
const Link = Struct([['x0', 'f32'], ['y0', 'f32'], ['x1', 'f32'], ['y1', 'f32'], ['page', 'i32'], ['y', 'f32'], ['uri', 'ptr']]);
const SearchMatch = Struct([['rects', 'ptr'], ['rectCount', 'i32'], ['context', 'ptr'], ['matchStart', 'i32'], ['matchLen', 'i32']]);
const Layer = Struct([['text', 'ptr'], ['depth', 'i32'], ['kind', 'i32'], ['shown', 'bool'], ['locked', 'bool']]);
const Annot = Struct([
    ['id', 'i32'], ['type', 'i32'], ['widget', 'i32'], ['readonly', 'bool'], ['hasColor', 'bool'],
    ['rect', Rect], ['red', 'f32'], ['green', 'f32'], ['blue', 'f32'], ['borderWidth', 'f32'], ['fontSize', 'f32'],
    ['contents', 'ptr'], ['author', 'ptr'], ['modified', 'i64'], ['inReplyTo', 'i32'], ['font', 'i32'],
]);
const ChoiceOption = Struct([['label', 'ptr'], ['exportValue', 'ptr']]);
const FieldProps = Struct([
    ['name', 'ptr'], ['tooltip', 'ptr'], ['value', 'ptr'], ['options', 'ptr'], ['optionCount', 'i32'],
    ['readOnly', 'bool'], ['required', 'bool'], ['multiline', 'bool'],
]);
const Wrap = Struct([['left', 'f32'], ['right', 'f32'], ['pitch', 'f32'], ['alignment', 'i32']]);
const StyleRun = Struct([
    ['start', 'i32'], ['length', 'i32'], ['family', 'i32'], ['familyName', 'ptr'], ['size', 'f32'],
    ['rgb', 'rgb'], ['highlight', 'rgb'],
    ['bold', 'i8'], ['italic', 'i8'], ['underline', 'i8'], ['strikethrough', 'i8'],
    ['hasRgb', 'bool'], ['hasHighlight', 'i8'], ['documentFont', 'i32'],
]);
const TextBlock = Struct([
    ['x0', 'f32'], ['y0', 'f32'], ['x1', 'f32'], ['y1', 'f32'],
    ['originX', 'f32'], ['originY', 'f32'], ['text', 'ptr'], ['fontSize', 'f32'],
    ['recognized', 'bool'], ['wrapped', 'bool'], ['band', Rect], ['wrap', Wrap],
    ['family', 'i32'], ['rgb', 'rgb'], ['bold', 'bool'], ['italic', 'bool'],
    ['runs', 'ptr'], ['nRuns', 'i32'], ['spacing', 'f32'],
]);
const DocumentFont = Struct([
    ['id', 'i32'], ['name', 'ptr'], ['familyName', 'ptr'], ['family', 'i32'],
    ['bold', 'bool'], ['italic', 'bool'], ['hasFile', 'bool'],
]);
const DocumentFamily = Struct([['name', 'ptr'], ['family', 'i32'], ['faces', 'ptr'], ['nFaces', 'i32']]);
const PageNumbering = Struct([['firstPage', 'i32'], ['style', 'i32'], ['prefix', 'ptr'], ['start', 'i32']]);
const FontInfo = Struct([['name', 'ptr'], ['type', 'ptr'], ['embedded', 'bool'], ['subset', 'bool']]);
const Attachment = Struct([['size', 'i64'], ['name', 'ptr'], ['page', 'i32'], ['indexOrObjNum', 'i32']]);
const Signature = Struct([
    ['date', 'i64'], ['timestampTime', 'i64'], ['revokedAt', 'i64'],
    ['signer', 'ptr'], ['issuer', 'ptr'], ['reason', 'ptr'], ['location', 'ptr'], ['timestampServer', 'ptr'],
    ['page', 'i32'], ['objNum', 'i32'], ['verdict', 'i32'], ['severity', 'i32'],
    ['timestamp', 'i32'], ['revocation', 'i32'], ['changed', 'i32'], ['removable', 'bool'],
]);
const RewriteOptions = Struct([
    ['compress', 'i32'], ['flattenAnnots', 'bool'], ['flattenFields', 'bool'], ['redrawFields', 'bool'],
    ['password', 'i32'], ['userPassword', 'ptr'], ['ownerPassword', 'ptr'],
    ['denyPrint', 'bool'], ['denyCopy', 'bool'], ['denyEdit', 'bool'],
]);
const RewriteExOptions = Struct([
    ['base', RewriteOptions], ['batesStart', 'i64'], ['markText', 'ptr'],
    ['garbage', 'i32'], ['imageDpi', 'i32'], ['jpegQuality', 'i32'],
    ['markSize', 'f32'], ['markRgb', 'rgb'], ['markOpacity', 'f32'], ['markPlacement', 'i32'],
    ['markMargin', 'f32'], ['markAtX', 'f32'], ['markAtY', 'f32'], ['batesDigits', 'i32'],
    ['nUpPerSheet', 'i32'], ['nUpSheetW', 'f32'], ['nUpSheetH', 'f32'], ['nUpMargin', 'f32'],
    ['cutCols', 'i32'], ['cutRows', 'i32'], ['cutOverlap', 'f32'],
    ['posterSheetW', 'f32'], ['posterSheetH', 'f32'], ['posterScale', 'f32'],
    ['posterFitAxis', 'i32'], ['posterFitCount', 'i32'], ['posterMargin', 'f32'], ['posterOverlap', 'f32'],
    ['hasCustomCompress', 'bool'], ['objectStreams', 'bool'], ['maxEffort', 'bool'],
    ['cleanContent', 'bool'], ['sanitize', 'bool'], ['subsetFonts', 'bool'], ['grayscale', 'bool'],
    ['hasMark', 'bool'], ['isBates', 'bool'], ['hasNUp', 'bool'], ['nUpBorders', 'bool'],
    ['hasCut', 'bool'], ['cutRtl', 'bool'], ['hasPoster', 'bool'], ['posterMarks', 'bool'],
]);
const CompareChange = Struct([['kind', 'i32'], ['oldPage', 'i32'], ['newPage', 'i32'], ['label', 'ptr'], ['y', 'f32']]);
const CompareResult = Struct([
    ['inserted', 'i32'], ['deleted', 'i32'], ['replaced', 'i32'],
    ['pagesAdded', 'i32'], ['pagesRemoved', 'i32'], ['changes', 'ptr'], ['changeCount', 'i32'],
]);

/** Synchronous bridge over a loaded trapezist.wasm instance. */
export class Core {
    #x;
    /** Scratch buffer for out-parameters (max 32 bytes). */
    #scratch;
    /** Heap copies of input PDFs kept alive for open split handles. */
    #splitData = new Map();
    /** Lazily created tpz_render_context per open document handle. */
    #contexts = new Map();

    /** Instantiates trapezist.wasm from bytes or a compiled WebAssembly.Module. */
    static async load(source) {
        const wasi = new Wasi();
        const result = await WebAssembly.instantiate(source, wasi.imports());
        const instance = result.instance ?? result;
        wasi.memory = instance.exports.memory;
        instance.exports._initialize();
        return new Core(instance.exports);
    }

    constructor(exports) {
        this.#x = exports;
        this.#scratch = this.#malloc(32);
    }

    /** Current linear memory size in bytes. */
    get memorySize() {
        return this.#x.memory.buffer.byteLength;
    }

    version() {
        return this.#string(this.#x.tpz_version());
    }

    ocrAvailable() {
        return !!this.#x.tpz_ocr_available();
    }

    signingAvailable() {
        return !!this.#x.tpz_signing_available();
    }

    recolorAvailable() {
        return !!this.#x.tpz_recolor_available();
    }

    ocrLanguages() {
        return this.#list(0, (out, count) => this.#x.tpz_ocr_languages(out, count), 4, (v, p) => this.#string(v.getUint32(p, true)));
    }

    /**
     * Opens a document from bytes and returns `{ handle, pageCount, isPdf, isReflowable, pageSizes }`.
     * @param {Uint8Array} bytes
     * @param {string} name File name or MIME type.
     * @param {object} [options] `{ password, em, publisherStyles, bookFont, maxStore }`.
     */
    open(bytes, name, options = {}) {
        const x = this.#x;
        return this.#scope((s) => {
            const opts = s.struct(OpenOptions, {
                password: s.secret(options.password),
                em: options.em ?? 0,
                publisherStyles: options.publisherStyles !== false,
                bookFont: options.bookFont ?? 0,
                maxStore: options.maxStore ?? 0,
            });
            const magic = s.str(name);
            s.err((err, len) => {
                // Allocated outside #scope: tpz_open_memory takes ownership on both success and failure.
                const data = this.#malloc(bytes.length);
                this.#bytes().set(bytes, data);
                return x.tpz_open_memory(data, bytes.length, magic, opts, this.#scratch, err, len);
            });
            const handle = this.#view().getUint32(this.#scratch, true);
            return {
                handle,
                pageCount: x.tpz_page_count(handle),
                isPdf: !!x.tpz_is_pdf(handle),
                isReflowable: !!x.tpz_is_reflowable(handle),
                pageSizes: this.pageSizes(handle),
            };
        });
    }

    close(handle) {
        const ctx = this.#contexts.get(handle);
        if (ctx) this.#x.tpz_render_context_free(ctx);
        this.#contexts.delete(handle);
        this.#x.tpz_close(handle);
    }

    metadataDate(handle, key) {
        return this.#scope((s) =>
            this.#x.tpz_metadata_date(handle, s.str(key), this.#scratch)
                ? Number(this.#view().getBigInt64(this.#scratch, true))
                : null);
    }

    metadata(handle, key) {
        return this.#scope((s) => {
            const k = s.str(key);
            const buf = s.malloc(1024);
            return this.#x.tpz_metadata(handle, k, buf, 1024) ? this.#string(buf) : null;
        });
    }

    pageSizes(handle) {
        const count = this.#x.tpz_page_count(handle);
        const sizes = new Float32Array(count * 2);
        for (let i = 0; i < count; i++) {
            this.#check(this.#x.tpz_page_size(handle, i, this.#scratch, this.#scratch + 4), handle);
            const v = this.#view();
            sizes[i * 2] = v.getFloat32(this.#scratch, true);
            sizes[i * 2 + 1] = v.getFloat32(this.#scratch + 4, true);
        }
        return sizes;
    }

    /** Renders a page or tile as `{ width, height, pixels }` (RGBA8888). */
    renderPage(handle, page, { scale = 1, rotation = 0, dark = false, clip = null } = {}) {
        const ctx = this.#context(handle);
        return this.#scope((s) => {
            const clipPtr = clip ? s.struct(Clip, clip) : 0;
            const status = this.#x.tpz_render_page(handle, ctx, page, scale, rotation, dark ? 1 : 0, clipPtr, this.#scratch);
            return this.#takePixmap(status, ctx);
        });
    }

    /** Renders a thumbnail fitted into `width` x `height` pixels without caching a display list. */
    renderThumbnail(handle, page, width, height, dark = false) {
        const ctx = this.#context(handle);
        const status = this.#x.tpz_render_thumbnail(handle, ctx, page, width, height, dark ? 1 : 0, this.#scratch);
        return this.#takePixmap(status, ctx);
    }

    outline(handle) {
        return this.#list(handle, (out, count) => this.#x.tpz_outline(handle, out, count), OutlineItem.size, (v, p) => {
            const o = OutlineItem.get(v, p);
            return { ...o, title: this.#string(o.title) };
        });
    }

    addBookmark(handle, title, page, y) {
        return this.#scope((s) => this.#id(handle, (index) => this.#x.tpz_add_bookmark(handle, s.str(title), page, y, index)));
    }

    /** Bitmask (`1 << TPZ_BOOKMARK_*`) of valid bookmark edits for outline item `index`. */
    bookmarkEdits(handle, index, count) {
        let bits = 0;
        for (let edit = 0; edit < count; edit++) if (this.#x.tpz_can_edit_bookmark(handle, index, edit)) bits |= 1 << edit;
        return bits;
    }

    editBookmark(handle, index, edit, title) {
        return this.#scope((s) => this.#id(handle, (at) => this.#x.tpz_edit_bookmark(handle, index, edit, s.str(title), at)));
    }

    pageLabels(handle) {
        const labels = this.#list(handle, (out, count) => this.#x.tpz_page_labels(handle, out, count), 4, (v, p) => {
            const ptr = v.getUint32(p, true);
            return ptr ? this.#string(ptr) : null;
        });
        return labels.length ? labels : null;
    }

    pageLinks(handle, page) {
        return this.#list(handle, (out, count) => this.#x.tpz_page_links(handle, page, out, count), Link.size, (v, p) => {
            const l = Link.get(v, p);
            return { ...l, uri: l.uri ? this.#string(l.uri) : null };
        });
    }

    /** Searches `page` for `query`; returns `matchStart` and `matchLen` in UTF-16 code units. */
    search(handle, page, query, flags = 0) {
        return this.#scope((s) => {
            const q = s.str(query);
            return this.#list(handle, (out, count) => this.#x.tpz_search_page(handle, page, q, flags, out, count), SearchMatch.size, (v, p) => {
                const m = SearchMatch.get(v, p);
                const rects = Array.from({ length: m.rectCount }, (_, i) => Rect.get(v, m.rects + i * Rect.size));
                if (!m.context) return { rects, context: null, matchStart: 0, matchLen: 0 };
                const bytes = this.#cBytes(m.context);
                const end = m.matchStart + m.matchLen;
                const before = decoder.decode(bytes.subarray(0, m.matchStart));
                const match = decoder.decode(bytes.subarray(m.matchStart, end));
                const after = decoder.decode(bytes.subarray(end));
                return { rects, context: before + match + after, matchStart: before.length, matchLen: match.length };
            });
        });
    }

    textAt(handle, page, x, y) {
        return !!this.#x.tpz_text_at(handle, page, x, y);
    }

    snapSelection(handle, page, ax, ay, bx, by, mode) {
        const sc = this.#scratch;
        const v = this.#view();
        [ax, ay, bx, by].forEach((n, i) => v.setFloat32(sc + i * 4, n, true));
        this.#check(this.#x.tpz_snap_selection(handle, page, sc, sc + 4, sc + 8, sc + 12, mode), handle);
        const after = this.#view();
        return [0, 1, 2, 3].map((i) => after.getFloat32(sc + i * 4, true));
    }

    selectionRects(handle, page, ax, ay, bx, by) {
        return this.#list(handle, (out, count) => this.#x.tpz_selection_rects(handle, page, ax, ay, bx, by, out, count), Rect.size, (v, p) => Rect.get(v, p));
    }

    selectionText(handle, page, ax, ay, bx, by) {
        return this.#takeString(handle, (out) => this.#x.tpz_selection_text(handle, page, ax, ay, bx, by, out));
    }

    wordsFrom(handle, page, y) {
        return this.#takeString(handle, (out) => this.#x.tpz_words_from(handle, page, y, out));
    }

    findNear(handle, words, near) {
        return this.#scope((s) => {
            this.#check(this.#x.tpz_find_near(handle, s.str(words), near, this.#scratch, this.#scratch + 4), handle);
            const v = this.#view();
            const page = v.getInt32(this.#scratch, true);
            return page < 0 ? null : { page, y: v.getFloat32(this.#scratch + 4, true) };
        });
    }

    // ---- Annotations ----

    pageAnnots(handle, page) {
        return this.#list(handle, (out, count) => this.#x.tpz_page_annots(handle, page, out, count), Annot.size, (v, p) => {
            const { rect, contents, author, ...rest } = Annot.get(v, p);
            return {
                ...rest,
                ...rect,
                contents: contents ? this.#string(contents) : null,
                author: author ? this.#string(author) : null,
            };
        });
    }

    setAnnotAuthor(name) {
        this.#scope((s) => this.#x.tpz_set_annot_author(s.str(name || null)));
    }

    addTextMarkup(handle, page, kind, rects, rgb) {
        return this.#scope((s) => {
            const r = s.floats(rects);
            const c = s.floats(rgb);
            return this.#id(handle, (id) => this.#x.tpz_add_text_markup(handle, page, kind, r, rects.length / 4, c, id));
        });
    }

    remark(handle, page, id, kind, rgb) {
        return this.#scope((s) => {
            const c = s.floats(rgb);
            this.#view().setInt32(this.#scratch, id, true);
            this.#check(this.#x.tpz_remark(handle, page, this.#scratch, kind, c), handle);
            return this.#view().getInt32(this.#scratch, true);
        });
    }

    deleteAnnot(handle, page, id) {
        this.#check(this.#x.tpz_delete_annot(handle, page, id), handle);
    }

    addInk(handle, page, strokes, points, width, rgb, opacity) {
        return this.#scope((s) => {
            const counts = s.ints(strokes);
            const pts = s.floats(points);
            const c = s.floats(rgb);
            return this.#id(handle, (id) => this.#x.tpz_add_ink(handle, page, counts, strokes.length, pts, points.length / 2, width, c, opacity, id));
        });
    }

    setAnnotStyle(handle, page, id, rgb, width) {
        this.#scope((s) => this.#check(this.#x.tpz_set_annot_style(handle, page, id, s.floats(rgb), width), handle));
    }

    addNote(handle, page, x, y, rgb, text) {
        return this.#scope((s) => {
            const t = s.str(text);
            const c = s.floats(rgb);
            return this.#id(handle, (id) => this.#x.tpz_add_note(handle, page, x, y, c, t, id));
        });
    }

    addSignature(handle, page, image, x, y, maxW, maxH, ink = null) {
        return this.#scope((s) => {
            const data = s.bytes(image);
            const c = s.floats(ink);
            return this.#id(handle, (id) => this.#x.tpz_add_signature_memory(handle, page, data, image.length, x, y, maxW, maxH, c, id));
        });
    }

    addImage(handle, page, image, x, y, maxW, maxH) {
        return this.#scope((s) => {
            const data = s.bytes(image);
            return this.#id(handle, (id) => this.#x.tpz_add_image_stamp_memory(handle, page, data, image.length, x, y, maxW, maxH, id));
        });
    }

    addShape(handle, page, shape, ax, ay, bx, by, rgb, width) {
        return this.#scope((s) => {
            const c = s.floats(rgb);
            return this.#id(handle, (id) => this.#x.tpz_add_shape(handle, page, shape, ax, ay, bx, by, c, width, id));
        });
    }

    hasRedactions(handle) {
        return this.#x.tpz_has_redactions(handle) !== 0;
    }

    applyRedactions(handle) {
        return this.#id(handle, (pages) => this.#x.tpz_apply_redactions(handle, pages));
    }

    addReply(handle, page, parent, text) {
        return this.#scope((s) => this.#id(handle, (id) => this.#x.tpz_add_reply(handle, page, parent, s.str(text), id)));
    }

    addFreeText(handle, page, x, y, text, font, size, rgb) {
        return this.#scope((s) => {
            const t = s.str(text);
            const c = s.floats(rgb);
            return this.#id(handle, (id) => this.#x.tpz_add_free_text(handle, page, x, y, t, font, size, c, id));
        });
    }

    updateFreeText(handle, page, id, text, font, size, rgb) {
        this.#scope((s) => {
            const t = s.str(text);
            const c = s.floats(rgb);
            this.#check(this.#x.tpz_update_free_text(handle, page, id, t, font, size, c), handle);
        });
    }

    setAnnotContents(handle, page, id, text) {
        this.#scope((s) => this.#check(this.#x.tpz_set_annot_contents(handle, page, id, s.str(text)), handle));
    }

    transformAnnot(handle, page, id, m, borderScale) {
        this.#scope((s) => this.#check(this.#x.tpz_transform_annot(handle, page, id, s.floats(m), borderScale), handle));
    }

    toggleWidget(handle, page, id) {
        this.#check(this.#x.tpz_toggle_widget(handle, page, id), handle);
    }

    setTextWidgetValue(handle, page, id, text) {
        this.#scope((s) => this.#check(this.#x.tpz_set_text_widget_value(handle, page, id, s.str(text)), handle));
    }

    canUndo(handle) {
        return !!this.#x.tpz_can_undo(handle);
    }

    canRedo(handle) {
        return !!this.#x.tpz_can_redo(handle);
    }

    undo(handle) {
        return this.#changed(handle, (out) => this.#x.tpz_undo(handle, out));
    }

    redo(handle) {
        return this.#changed(handle, (out) => this.#x.tpz_redo(handle, out));
    }

    // ---- Pages & Metadata ----

    deletePages(handle, pages) {
        this.#scope((s) => this.#check(this.#x.tpz_delete_pages(handle, s.ints(pages), pages.length), handle));
    }

    movePages(handle, pages, before) {
        this.#scope((s) => this.#check(this.#x.tpz_move_pages(handle, s.ints(pages), pages.length, before), handle));
    }

    rotatePages(handle, pages, degrees) {
        this.#scope((s) => this.#check(this.#x.tpz_rotate_pages(handle, s.ints(pages), pages.length, degrees), handle));
    }

    cropPages(handle, pages, margin, toContent, sameSize) {
        this.#scope((s) => this.#check(this.#x.tpz_crop_pages(handle, s.ints(pages), pages.length, margin, toContent, sameSize), handle));
    }

    croppedPages(handle) {
        this.#check(this.#x.tpz_cropped_pages(handle, this.#scratch), handle);
        const ptr = this.#view().getUint32(this.#scratch, true);
        const n = this.#x.tpz_page_count(handle);
        try {
            return Array.from(this.#bytes().subarray(ptr, ptr + n), (b) => b !== 0);
        } finally {
            this.#x.tpz_free(ptr);
        }
    }

    layers(handle) {
        return this.#list(handle, (out, count) => this.#x.tpz_layers(handle, out, count), Layer.size, (v, p) => {
            const l = Layer.get(v, p);
            return { ...l, text: this.#string(l.text) };
        });
    }

    toggleLayer(handle, index) {
        this.#check(this.#x.tpz_toggle_layer(handle, index), handle);
    }

    setMetadata(handle, key, value) {
        this.#scope((s) => this.#check(this.#x.tpz_set_metadata(handle, s.str(key), s.str(value)), handle));
    }

    setMetadataDate(handle, key, epochSeconds) {
        this.#scope((s) => {
            const clear = epochSeconds == null ? 1 : 0;
            const secs = epochSeconds == null ? 0n : BigInt(Math.trunc(epochSeconds));
            this.#check(this.#x.tpz_set_metadata_date(handle, s.str(key), clear, secs), handle);
        });
    }

    insertPages(handle, at, bytes) {
        return this.#scope((s) => this.#id(handle, (out) => this.#x.tpz_insert_memory(handle, at, s.bytes(bytes), bytes.length, out)));
    }

    countMatches(handle, pages, query, flags) {
        return this.#scope((s) => {
            const q = s.str(query);
            const p = s.ints(pages);
            const counts = s.malloc(Math.max(pages.length, 1) * 4);
            this.#check(this.#x.tpz_count_matches(handle, q, flags, p, pages.length, counts), handle);
            return Array.from(new Int32Array(this.#x.memory.buffer, counts, pages.length));
        });
    }

    extractPages(handle, pages) {
        const sc = this.#scratch;
        this.#scope((s) => this.#check(this.#x.tpz_extract_pages_memory(handle, s.ints(pages), pages.length, sc, sc + 4), handle));
        return this.#takeBytes();
    }

    canSaveIncrementally(handle) {
        return !!this.#x.tpz_can_save_incrementally(handle);
    }

    save(handle, incremental) {
        const sc = this.#scratch;
        this.#check(this.#x.tpz_save_memory(handle, incremental ? 1 : 0, sc, sc + 4), handle);
        return this.#takeBytes();
    }

    // ---- Extended Annotations, Forms, Editing, Inspection & Tools ----

    addPolygon(handle, page, points, rgb, width) {
        return this.#scope((s) => {
            const p = s.floats(points);
            const c = s.floats(rgb);
            return this.#id(handle, (id) => this.#x.tpz_add_polygon(handle, page, p, points.length / 2, c, width, id));
        });
    }

    addCaret(handle, page, x0, y0, x1, y1, rgb, text = '') {
        return this.#scope((s) => {
            const t = s.str(text);
            const c = s.floats(rgb);
            return this.#id(handle, (id) => this.#x.tpz_add_caret(handle, page, x0, y0, x1, y1, c, t, id));
        });
    }

    setStampImage(handle, page, id, image) {
        this.#scope((s) => this.#check(this.#x.tpz_set_stamp_image_memory(handle, page, id, s.bytes(image), image.length), handle));
    }

    addRedactionEx(handle, page, rects, rgb = null, text = null, repeat = false) {
        return this.#scope((s) => {
            const t = s.str(text);
            const r = s.floats(rects);
            const c = s.floats(rgb);
            return this.#id(handle, (id) => this.#x.tpz_add_redaction_ex(handle, page, r, rects.length / 4, c, t, repeat ? 1 : 0, id));
        });
    }

    setOverlayText(handle, page, id, text) {
        this.#scope((s) => this.#check(this.#x.tpz_set_overlay_text(handle, page, id, s.str(text)), handle));
    }

    overlayText(handle, page, id) {
        return this.#takeString(handle, (out) => this.#x.tpz_overlay_text(handle, page, id, out));
    }

    setOverlayRepeat(handle, page, id, repeat) {
        this.#check(this.#x.tpz_set_overlay_repeat(handle, page, id, repeat ? 1 : 0), handle);
    }

    overlayRepeats(handle, page, id) {
        return !!this.#x.tpz_overlay_repeats(handle, page, id);
    }

    copyAnnot(handle, page, id) {
        const sc = this.#scratch;
        this.#check(this.#x.tpz_copy_annot(handle, page, id, sc, sc + 4), handle);
        return this.#takeBytes();
    }

    pasteAnnot(handle, page, data, x = null, y = null) {
        const hasPos = x != null && y != null ? 1 : 0;
        return this.#scope((s) => this.#id(handle, (id) => this.#x.tpz_paste_annot(handle, page, s.bytes(data), data.length, hasPos, x ?? 0, y ?? 0, id)));
    }

    addLinks(handle, page, rects, uri) {
        this.#scope((s) => {
            const u = s.str(uri);
            const r = s.floats(rects);
            this.#check(this.#x.tpz_add_links(handle, page, r, rects.length / 4, u), handle);
        });
    }

    addField(handle, page, kind, x0, y0, x1, y1, join = 0) {
        return this.#id(handle, (id) => this.#x.tpz_add_field(handle, page, kind, x0, y0, x1, y1, join, id));
    }

    fieldProps(handle, page, id) {
        return this.#takeStruct(handle, (out) => this.#x.tpz_field_props(handle, page, id, out), (v, p) => {
            const fp = FieldProps.get(v, p);
            const options = Array.from({ length: fp.optionCount }, (_, i) => {
                const o = ChoiceOption.get(v, fp.options + i * ChoiceOption.size);
                return { label: this.#string(o.label), exportValue: this.#string(o.exportValue) };
            });
            return {
                name: this.#string(fp.name),
                tooltip: this.#string(fp.tooltip),
                value: this.#string(fp.value),
                options,
                readOnly: fp.readOnly,
                required: fp.required,
                multiline: fp.multiline,
            };
        });
    }

    setFieldProps(handle, page, id, props) {
        this.#scope((s) => {
            const hasOpts = Array.isArray(props.options) && props.options.length > 0;
            let optsPtr = 0;
            if (hasOpts) {
                const addrs = props.options.map((o) => ({ label: s.str(o.label ?? ''), exportValue: s.str(o.exportValue ?? '') }));
                optsPtr = s.malloc(addrs.length * ChoiceOption.size);
                const v = this.#view();
                addrs.forEach((o, i) => ChoiceOption.set(v, optsPtr + i * ChoiceOption.size, o));
            }
            const structPtr = s.struct(FieldProps, {
                name: s.str(props.name ?? ''),
                tooltip: s.str(props.tooltip ?? ''),
                value: s.str(props.value ?? ''),
                options: optsPtr,
                optionCount: hasOpts ? props.options.length : 0,
                readOnly: !!props.readOnly,
                required: !!props.required,
                multiline: !!props.multiline,
            });
            this.#check(this.#x.tpz_set_field_props(handle, page, id, structPtr, hasOpts ? 1 : 0), handle);
        });
    }

    hasFormFields(handle) {
        return !!this.#x.tpz_has_form_fields(handle);
    }

    exportFormData(handle, format, pdfName) {
        const sc = this.#scratch;
        this.#scope((s) => this.#check(this.#x.tpz_export_form_data(handle, format, s.str(pdfName), sc, sc + 4), handle));
        return this.#takeBytes();
    }

    importFormData(handle, data) {
        return this.#scope((s) => this.#id(handle, (filled) => this.#x.tpz_import_form_data(handle, s.bytes(data), data.length, filled)));
    }

    textBlockAt(handle, page, x, y) {
        return this.#takeStruct(handle, (out) => this.#x.tpz_text_block_at(handle, page, x, y, out), (v, p) => {
            const tb = TextBlock.get(v, p);
            const runs = Array.from({ length: tb.nRuns }, (_, i) => {
                const r = StyleRun.get(v, tb.runs + i * StyleRun.size);
                return {
                    start: r.start,
                    length: r.length,
                    family: r.family,
                    familyName: r.familyName ? this.#string(r.familyName) : null,
                    size: r.size,
                    rgb: r.rgb,
                    highlight: r.hasHighlight === 1 ? r.highlight : null,
                    bold: r.bold === 1,
                    italic: r.italic === 1,
                    underline: r.underline === 1,
                    strikethrough: r.strikethrough === 1,
                    documentFont: r.documentFont || null,
                };
            });
            return {
                x0: tb.x0, y0: tb.y0, x1: tb.x1, y1: tb.y1,
                originX: tb.originX, originY: tb.originY,
                text: this.#string(tb.text),
                fontSize: tb.fontSize,
                recognized: tb.recognized,
                band: tb.band,
                wrap: tb.wrapped ? tb.wrap : null,
                family: tb.family,
                rgb: tb.rgb,
                bold: tb.bold,
                italic: tb.italic,
                runs,
                spacing: tb.spacing,
            };
        });
    }

    /** Replaces inline text and returns whether the updated paragraph overflows its column. */
    replaceText(handle, page, remove, text, originX, originY, wrap, recognized, alignment = -1, spacing = 0, runs = null) {
        return this.#scope((s) => {
            const list = runs ?? [];
            const flag = (b) => (b == null ? -1 : b ? 1 : 0);
            let runsPtr = 0;
            if (list.length > 0) {
                const names = list.map((r) => s.str(r.familyName));
                runsPtr = s.malloc(list.length * StyleRun.size);
                this.#bytes().fill(0, runsPtr, runsPtr + list.length * StyleRun.size);
                const v = this.#view();
                list.forEach((r, i) => StyleRun.set(v, runsPtr + i * StyleRun.size, {
                    start: r.start,
                    length: r.length,
                    family: r.family ?? -1,
                    familyName: names[i],
                    size: r.size ?? 0,
                    rgb: r.rgb,
                    highlight: r.highlight,
                    bold: flag(r.bold),
                    italic: flag(r.italic),
                    underline: flag(r.underline),
                    strikethrough: flag(r.strikethrough),
                    hasRgb: Boolean(r.rgb),
                    hasHighlight: r.highlight === undefined ? -1 : r.highlight ? 1 : 0,
                    documentFont: r.documentFont ?? 0,
                }));
            }
            const t = s.str(text);
            const r = s.floats(remove);
            const wp = wrap ? s.struct(Wrap, wrap) : 0;
            this.#view().setUint8(this.#scratch, 0);
            this.#check(this.#x.tpz_replace_text(handle, page, r, t, originX, originY, wp,
                alignment, spacing, runsPtr, list.length, recognized ? 1 : 0, this.#scratch), handle);
            return this.#view().getUint8(this.#scratch) !== 0;
        });
    }

    documentFamilies(handle) {
        return this.#list(handle, (out, count) => this.#x.tpz_document_families(handle, out, count), DocumentFamily.size, (v, p) => {
            const df = DocumentFamily.get(v, p);
            const faces = Array.from({ length: df.nFaces }, (_, i) => {
                const f = DocumentFont.get(v, df.faces + i * DocumentFont.size);
                return { ...f, name: this.#string(f.name), familyName: this.#string(f.familyName) };
            });
            return { name: this.#string(df.name), family: df.family, faces };
        });
    }

    documentFontFile(handle, id) {
        const sc = this.#scratch;
        this.#check(this.#x.tpz_document_font_file(handle, id, sc, sc + 4), handle);
        return this.#takeBytes(true);
    }

    tableAt(handle, page, x, y, csv) {
        return this.#takeString(handle, (out) => this.#x.tpz_table_at(handle, page, x, y, csv ? 1 : 0, out));
    }

    imageAt(handle, page, x, y) {
        return !!this.#x.tpz_image_at(handle, page, x, y);
    }

    extractImage(handle, page, x, y) {
        const sc = this.#scratch;
        this.#check(this.#x.tpz_extract_image(handle, page, x, y, sc, sc + 4, sc + 8), handle);
        const isJpeg = !!this.#view().getUint8(sc + 8);
        const bytes = this.#takeBytes(true);
        return bytes ? { bytes, isJpeg } : null;
    }

    renderAreaPng(handle, page, x0, y0, x1, y1, scale) {
        const sc = this.#scratch;
        this.#check(this.#x.tpz_render_area_png(handle, page, x0, y0, x1, y1, scale, sc, sc + 4), handle);
        return this.#takeBytes();
    }

    pageNumbering(handle, page) {
        return this.#takeStruct(handle, (out) => this.#x.tpz_page_numbering(handle, page, out), (v, p) => {
            const n = PageNumbering.get(v, p);
            return { ...n, prefix: this.#string(n.prefix) };
        });
    }

    setPageNumbering(handle, page, style, prefix, start) {
        this.#scope((s) => this.#check(this.#x.tpz_set_page_numbering(handle, page, style, s.str(prefix), start), handle));
    }

    removePageNumbering(handle, page) {
        this.#check(this.#x.tpz_remove_page_numbering(handle, page), handle);
    }

    insertBlankPage(handle, at, width, height) {
        this.#check(this.#x.tpz_insert_blank_page(handle, at, width, height), handle);
    }

    fonts(handle) {
        return this.#list(handle, (out, count) => this.#x.tpz_fonts(handle, out, count), FontInfo.size, (v, p) => {
            const f = FontInfo.get(v, p);
            return { ...f, name: this.#string(f.name), type: this.#string(f.type) };
        });
    }

    attachments(handle) {
        return this.#list(handle, (out, count) => this.#x.tpz_attachments(handle, out, count), Attachment.size, (v, p) => {
            const a = Attachment.get(v, p);
            return { ...a, name: this.#string(a.name) };
        });
    }

    attachmentData(handle, page, indexOrObjNum) {
        const sc = this.#scratch;
        this.#check(this.#x.tpz_attachment_data(handle, page, indexOrObjNum, sc, sc + 4), handle);
        return this.#takeBytes();
    }

    addAttachment(handle, name, data) {
        this.#scope((s) => this.#check(this.#x.tpz_add_attachment(handle, s.str(name), s.bytes(data), data.length), handle));
    }

    addAttachmentIcon(handle, page, x, y, name, data) {
        return this.#scope((s) => this.#id(handle, (id) => this.#x.tpz_add_attachment_icon(handle, page, x, y, s.str(name), s.bytes(data), data.length, id)));
    }

    removeAttachment(handle, page, indexOrObjNum) {
        this.#check(this.#x.tpz_remove_attachment(handle, page, indexOrObjNum), handle);
    }

    signatures(handle) {
        return this.#signatures(handle, (out, count) => this.#x.tpz_signatures(handle, out, count));
    }

    listSignatures(handle) {
        return this.#signatures(handle, (out, count) => this.#x.tpz_list_signatures(handle, out, count));
    }

    #signatures(handle, read) {
        return this.#list(handle, read, Signature.size, (v, p) => {
            const sig = Signature.get(v, p);
            return {
                ...sig,
                signer: this.#string(sig.signer),
                issuer: this.#string(sig.issuer),
                reason: this.#string(sig.reason),
                location: this.#string(sig.location),
                timestampServer: this.#string(sig.timestampServer),
            };
        });
    }

    hasRecognizedText(handle) {
        return !!this.#x.tpz_has_recognized_text(handle);
    }

    recognizePages(handle, pages, language, skipText) {
        const list = pages && pages.length > 0 ? pages : null;
        return this.#scope((s) => {
            const lang = s.str(language);
            const p = list ? s.ints(list) : 0;
            return this.#id(handle, (n) => this.#x.tpz_recognize_pages(handle, p, list ? list.length : 0, lang, skipText ? 1 : 0, 0, n));
        });
    }

    removeRecognizedText(handle, pages) {
        const list = pages && pages.length > 0 ? pages : null;
        return this.#scope((s) => {
            const p = list ? s.ints(list) : 0;
            return this.#id(handle, (n) => this.#x.tpz_remove_recognized_text(handle, p, list ? list.length : 0, n));
        });
    }

    needsRepair(handle) {
        return !!this.#x.tpz_needs_repair(handle);
    }

    isUnrestrictedMemory(bytes, password = null) {
        return this.#scope((s) => {
            this.#check(this.#x.tpz_is_unrestricted(s.source(bytes, password), this.#scratch), 0);
            return !!this.#view().getUint8(this.#scratch);
        });
    }

    exportMemory(handle, format, pages, dpi, name = null) {
        const list = pages && pages.length > 0 ? pages : null;
        this.#scope((s) => {
            const n = s.str(name);
            const p = list ? s.ints(list) : 0;
            this.#check(this.#x.tpz_export(handle, format, p, list ? list.length : 0, dpi, n, this.#memoryDest()), handle);
        });
        return this.#takeBytes();
    }

    rewriteExMemory(bytes, password, options = {}) {
        return this.#scope((s) => {
            const src = s.source(bytes, password || null);
            const opts = s.struct(RewriteExOptions, {
                base: {
                    compress: options.compress ?? 0,
                    flattenAnnots: !!options.flattenAnnots,
                    flattenFields: !!options.flattenFields,
                    redrawFields: !!options.redrawFields,
                    password: options.password ?? 0,
                    userPassword: s.secret(options.userPassword || null),
                    ownerPassword: s.secret(options.ownerPassword || null),
                    denyPrint: !!options.denyPrint,
                    denyCopy: !!options.denyCopy,
                    denyEdit: !!options.denyEdit,
                },
                batesStart: options.batesStart ?? 1,
                markText: s.str(options.markText || null),
                garbage: options.garbage ?? 3,
                imageDpi: options.imageDpi ?? 0,
                jpegQuality: options.jpegQuality ?? 0,
                markSize: options.markSize ?? 72,
                markRgb: [options.markR ?? 0.5, options.markG ?? 0.5, options.markB ?? 0.5],
                markOpacity: options.markOpacity ?? 0.3,
                markPlacement: options.markPlacement ?? 0,
                markMargin: options.markMargin ?? 36,
                markAtX: options.markAtX ?? 0.5,
                markAtY: options.markAtY ?? 0.5,
                batesDigits: options.batesDigits ?? 6,
                nUpPerSheet: options.nUpPerSheet ?? 2,
                nUpSheetW: options.nUpSheetW ?? 0,
                nUpSheetH: options.nUpSheetH ?? 0,
                nUpMargin: options.nUpMargin ?? 0,
                cutCols: options.cutCols ?? 0,
                cutRows: options.cutRows ?? 0,
                cutOverlap: options.cutOverlap ?? 0,
                posterSheetW: options.posterSheetW ?? 595.28,
                posterSheetH: options.posterSheetH ?? 841.89,
                posterScale: options.posterScale ?? 2,
                posterFitAxis: options.posterFitAxis ?? 0,
                posterFitCount: options.posterFitCount ?? 0,
                posterMargin: options.posterMargin ?? 28.35,
                posterOverlap: options.posterOverlap ?? 28.35,
                hasCustomCompress: !!options.hasCustomCompress,
                objectStreams: options.objectStreams !== false,
                maxEffort: !!options.maxEffort,
                cleanContent: !!options.cleanContent,
                sanitize: !!options.sanitize,
                subsetFonts: !!options.subsetFonts,
                grayscale: !!options.grayscale,
                hasMark: !!options.hasMark,
                isBates: !!options.isBates,
                hasNUp: !!options.hasNUp,
                nUpBorders: !!options.nUpBorders,
                hasCut: !!options.hasCut,
                cutRtl: !!options.cutRtl,
                hasPoster: !!options.hasPoster,
                posterMarks: options.posterMarks !== false,
            });
            s.err((err, len) => this.#x.tpz_rewrite_ex(src, this.#memoryDest(), opts, err, len));
            return this.#takeBytes();
        });
    }

    mergeMemory(byteArrays, passwords = []) {
        return this.#scope((s) => {
            const items = byteArrays.map((b, i) => ({
                path: 0,
                data: s.bytes(b),
                len: b.length,
                password: s.secret(passwords[i] || null),
            }));
            const sources = s.malloc(items.length * Source.size);
            const v = this.#view();
            items.forEach((item, i) => Source.set(v, sources + i * Source.size, item));
            s.err((err, len) => this.#x.tpz_merge(sources, items.length, this.#memoryDest(), err, len));
            return this.#takeBytes();
        });
    }

    /** Opens a PDF once for repeated `splitPartMemory` calls; release with `closeSplit`. */
    openSplitMemory(bytes, password = null) {
        const data = this.#malloc(bytes.length);
        this.#bytes().set(bytes, data);
        try {
            const handle = this.#scope((s) => {
                const src = s.struct(Source, { path: 0, data, len: bytes.length, password: s.secret(password) });
                s.err((err, len) => this.#x.tpz_split_open(src, this.#scratch, err, len));
                return this.#view().getUint32(this.#scratch, true);
            });
            this.#splitData.set(handle, data);
            return { handle, pageCount: this.#x.tpz_split_page_count(handle) };
        } catch (e) {
            this.#x.free(data);
            throw e;
        }
    }

    splitPartMemory(handle, pages) {
        return this.#scope((s) => {
            const p = s.ints(pages);
            s.err((err, len) => this.#x.tpz_split_part(handle, p, pages.length, this.#memoryDest(), err, len));
            return this.#takeBytes();
        });
    }

    closeSplit(handle) {
        this.#x.tpz_split_close(handle);
        const data = this.#splitData.get(handle);
        this.#splitData.delete(handle);
        if (data) this.#x.free(data);
    }

    /** Analyzes textual differences between two PDFs; release the returned handle with `freeComparison`. */
    compareAnalyzeMemory(oldBytes, oldPassword, newBytes, newPassword) {
        const handle = this.#scope((s) => {
            const o = s.source(oldBytes, oldPassword);
            const n = s.source(newBytes, newPassword);
            s.err((err, len) => this.#x.tpz_compare_analyze(o, n, this.#scratch, err, len));
            return this.#view().getUint32(this.#scratch, true);
        });
        try {
            return this.#takeStruct(0, (out) => this.#x.tpz_comparison_result(handle, out), (v, p) => {
                const r = CompareResult.get(v, p);
                const changes = Array.from({ length: r.changeCount }, (_, i) => {
                    const ch = CompareChange.get(v, r.changes + i * CompareChange.size);
                    return { ...ch, label: this.#string(ch.label) };
                });
                return {
                    handle,
                    inserted: r.inserted,
                    deleted: r.deleted,
                    replaced: r.replaced,
                    pagesAdded: r.pagesAdded,
                    pagesRemoved: r.pagesRemoved,
                    changes,
                };
            });
        } catch (e) {
            this.#x.tpz_comparison_free(handle);
            throw e;
        }
    }

    comparisonReportMemory(handle, oldName, newName) {
        return this.#scope((s) => {
            const on = s.str(oldName);
            const nn = s.str(newName);
            s.err((err, len) => this.#x.tpz_comparison_write_report(handle, on, nn, this.#memoryDest(), err, len));
            return this.#takeBytes();
        });
    }

    freeComparison(handle) {
        this.#x.tpz_comparison_free(handle);
    }

    removeLatestSignatureMemory(bytes, password = null) {
        return this.#scope((s) => {
            const src = s.source(bytes, password);
            s.err((err, len) => this.#x.tpz_remove_latest_signature(src, this.#memoryDest(), err, len));
            return this.#takeBytes();
        });
    }

    // ---- Scoped WASM Memory Helpers ----

    // Always construct fresh views after allocations: memory.grow detaches previous buffers.
    #view() {
        return new DataView(this.#x.memory.buffer);
    }

    #bytes() {
        return new Uint8Array(this.#x.memory.buffer);
    }

    #malloc(n) {
        const p = this.#x.malloc(n || 1);
        if (!p) throw new TrapezistError('out_of_memory');
        return p;
    }

    #cString(str) {
        const b = encoder.encode(str);
        const p = this.#malloc(b.length + 1);
        const mem = this.#bytes();
        mem.set(b, p);
        mem[p + b.length] = 0;
        return { ptr: p, len: b.length + 1 };
    }

    #cBytes(ptr) {
        const mem = this.#bytes();
        const end = mem.indexOf(0, ptr);
        return mem.subarray(ptr, end === -1 ? mem.length : end);
    }

    #string(ptr) {
        return decoder.decode(this.#cBytes(ptr));
    }

    #freeSecret(p, len) {
        if (!p) return;
        this.#bytes().fill(0, p, p + len);
        this.#x.free(p);
    }

    /** LIFO arena freeing temporary allocations (and zeroing secrets) even on OOM. */
    #scope(fn) {
        const cleanups = [];
        const s = {
            malloc: (n) => {
                const p = this.#malloc(n);
                cleanups.push(() => this.#x.free(p));
                return p;
            },
            str: (str) => {
                if (str == null) return 0;
                const { ptr } = this.#cString(str);
                cleanups.push(() => this.#x.free(ptr));
                return ptr;
            },
            secret: (str) => {
                if (str == null) return 0;
                const { ptr, len } = this.#cString(str);
                cleanups.push(() => this.#freeSecret(ptr, len));
                return ptr;
            },
            bytes: (arr) => {
                const p = s.malloc(arr.length);
                this.#bytes().set(arr, p);
                return p;
            },
            floats: (arr) => {
                if (arr == null) return 0;
                const p = s.malloc(arr.length * 4);
                new Float32Array(this.#x.memory.buffer, p, arr.length).set(arr);
                return p;
            },
            ints: (arr) => {
                if (arr == null) return 0;
                const p = s.malloc(arr.length * 4);
                new Int32Array(this.#x.memory.buffer, p, arr.length).set(arr);
                return p;
            },
            struct: (codec, obj) => {
                const p = s.malloc(codec.size);
                this.#bytes().fill(0, p, p + codec.size);
                codec.set(this.#view(), p, obj);
                return p;
            },
            source: (bytes, password) => s.struct(Source, {
                path: 0,
                data: s.bytes(bytes),
                len: bytes.length,
                password: s.secret(password),
            }),
            err: (call) => {
                const buf = s.malloc(256);
                this.#bytes()[buf] = 0;
                const status = call(buf, 256);
                if (status !== 0) throw new TrapezistError(statuses[status] ?? String(status), this.#string(buf));
            },
        };
        try {
            return fn(s);
        } finally {
            for (let i = cleanups.length - 1; i >= 0; i--) cleanups[i]();
        }
    }

    #check(status, handle) {
        if (status === 0) return;
        const message = handle ? this.#string(this.#x.tpz_last_error(handle)) : '';
        throw new TrapezistError(statuses[status] ?? String(status), message);
    }

    #context(handle) {
        let ctx = this.#contexts.get(handle);
        if (!ctx) {
            ctx = this.#x.tpz_render_context_new(handle);
            if (!ctx) throw new TrapezistError('out_of_memory');
            this.#contexts.set(handle, ctx);
        }
        return ctx;
    }

    #takePixmap(status, ctx) {
        if (status !== 0) throw new TrapezistError(statuses[status], this.#string(this.#x.tpz_render_error(ctx)));
        try {
            const { samples, width, height, stride } = Pixmap.get(this.#view(), this.#scratch);
            const pixels = new Uint8ClampedArray(width * height * 4);
            const mem = this.#bytes();
            if (stride === width * 4) {
                pixels.set(mem.subarray(samples, samples + pixels.length));
            } else {
                for (let y = 0; y < height; y++) pixels.set(mem.subarray(samples + y * stride, samples + y * stride + width * 4), y * width * 4);
            }
            return { width, height, pixels };
        } finally {
            this.#x.tpz_pixmap_free(this.#scratch);
        }
    }

    #list(handle, call, size, item) {
        const sc = this.#scratch;
        this.#check(call(sc, sc + 4), handle);
        const v = this.#view();
        const block = v.getUint32(sc, true);
        const count = v.getInt32(sc + 4, true);
        try {
            const items = [];
            for (let i = 0; i < count; i++) items.push(item(v, block + i * size));
            return items;
        } finally {
            if (block) this.#x.tpz_free(block);
        }
    }

    #takeStruct(handle, call, read) {
        this.#check(call(this.#scratch), handle);
        const p = this.#view().getUint32(this.#scratch, true);
        if (!p) return null;
        try {
            return read(this.#view(), p);
        } finally {
            this.#x.tpz_free(p);
        }
    }

    #memoryDest() {
        this.#bytes().fill(0, this.#scratch, this.#scratch + Dest.size);
        return this.#scratch;
    }

    #takeBytes(nullable = false) {
        const v = this.#view();
        const ptr = v.getUint32(this.#scratch, true);
        const len = v.getUint32(this.#scratch + 4, true);
        if (!ptr) return nullable ? null : new Uint8Array(0);
        try {
            return len ? this.#bytes().slice(ptr, ptr + len) : new Uint8Array(0);
        } finally {
            this.#x.tpz_free(ptr);
        }
    }

    #id(handle, call) {
        this.#check(call(this.#scratch), handle);
        return this.#view().getInt32(this.#scratch, true);
    }

    #changed(handle, call) {
        this.#check(call(this.#scratch), handle);
        return Changed.get(this.#view(), this.#scratch);
    }

    #takeString(handle, call) {
        this.#check(call(this.#scratch), handle);
        const p = this.#view().getUint32(this.#scratch, true);
        if (!p) return null;
        try {
            return this.#string(p);
        } finally {
            this.#x.tpz_free(p);
        }
    }
}
