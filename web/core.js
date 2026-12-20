// trapezist.h over trapezist.wasm, one synchronous call each: for the worker, which owns
// the module, and for tests. Takes and returns plain values, never pointers: structs
// become objects, strings JS strings, pixels and files Uint8Arrays of their own.

import { Wasi } from './wasi.js';
import { TrapezistError, statuses } from './error.js';

const encoder = new TextEncoder();
const decoder = new TextDecoder();
/** sizeof(tpz_source) on wasm32 */
const SOURCE_SIZE = 16;

export class Core {
    #x;
    /** Room for out-parameters, which no call needs more than 32 bytes of */
    #scratch;
    /** Each open split's bytes, freed when it closes */
    #splitData = new Map();
    /** Each document's render context, made on its first render */
    #contexts = new Map();

    /** source: the module's bytes, or a WebAssembly.Module */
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

    /** The module's memory, in bytes: it grows, never shrinks */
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
     * bytes: the file, a Uint8Array; name: its file name or MIME type, for the format.
     * options: { password, em, publisherStyles, bookFont (as TPZ_BOOK_FONT_*), maxStore }, all optional.
     * Returns { handle, pageCount, isPdf, isReflowable, pageSizes }, pageSizes a
     * Float32Array of each page's width and height in points.
     */
    open(bytes, name, options = {}) {
        const x = this.#x;
        return this.#withSecret(options.password, (pw) => this.#withString(name, (magic) => {
            const opts = this.#malloc(20);
            try {
                const v = this.#view();
                v.setUint32(opts, pw, true);
                v.setFloat32(opts + 4, options.em ?? 0, true);
                v.setUint8(opts + 8, options.publisherStyles === false ? 0 : 1);
                v.setInt32(opts + 12, options.bookFont ?? 0, true);
                v.setUint32(opts + 16, options.maxStore ?? 0, true);
                this.#withErr((err, len) => {
                    // Last, as tpz_open_memory takes it whatever happens
                    const data = this.#malloc(bytes.length);
                    this.#bytes().set(bytes, data);
                    return x.tpz_open_memory(data, bytes.length, magic, opts, this.#scratch, err, len);
                });
            } finally {
                x.free(opts);
            }
            const handle = this.#view().getUint32(this.#scratch, true);
            return {
                handle,
                pageCount: x.tpz_page_count(handle),
                isPdf: !!x.tpz_is_pdf(handle),
                isReflowable: !!x.tpz_is_reflowable(handle),
                pageSizes: this.pageSizes(handle),
            };
        }));
    }

    close(handle) {
        const ctx = this.#contexts.get(handle);
        if (ctx) this.#x.tpz_render_context_free(ctx);
        this.#contexts.delete(handle);
        this.#x.tpz_close(handle);
    }

    /** As in tpz_metadata_date: seconds since 1970; null if absent or not a PDF date */
    metadataDate(handle, key) {
        return this.#withString(key, (k) =>
            this.#x.tpz_metadata_date(handle, k, this.#scratch) ? Number(this.#view().getBigInt64(this.#scratch, true)) : null);
    }

    /** As in tpz_metadata: "format", "info:Title"...; null if absent */
    metadata(handle, key) {
        const k = this.#cString(key);
        const buf = this.#malloc(1024);
        try {
            return this.#x.tpz_metadata(handle, k, buf, 1024) ? this.#string(buf) : null;
        } finally {
            this.#x.free(k);
            this.#x.free(buf);
        }
    }

    /** Each page's width and height in points, as displayed; they change only with a layout */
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

    /**
     * options: { scale (pixels per point), rotation, dark, clip: { x, y, w, h } in pixels }.
     * Returns { width, height, pixels }, pixels RGBA, opaque, width * 4 bytes a row.
     */
    renderPage(handle, page, { scale = 1, rotation = 0, dark = false, clip = null } = {}) {
        const ctx = this.#context(handle);
        let clipPtr = 0;
        if (clip) {
            clipPtr = this.#malloc(16);
            const v = this.#view();
            v.setInt32(clipPtr, clip.x, true);
            v.setInt32(clipPtr + 4, clip.y, true);
            v.setInt32(clipPtr + 8, clip.w, true);
            v.setInt32(clipPtr + 12, clip.h, true);
        }
        try {
            const status = this.#x.tpz_render_page(handle, ctx, page, scale, rotation, dark ? 1 : 0, clipPtr, this.#scratch);
            return this.#takePixmap(status, ctx);
        } finally {
            if (clipPtr) this.#x.free(clipPtr);
        }
    }

    /** The page fitted into width by height pixels; as renderPage */
    renderThumbnail(handle, page, width, height, dark = false) {
        const ctx = this.#context(handle);
        const status = this.#x.tpz_render_thumbnail(handle, ctx, page, width, height, dark ? 1 : 0, this.#scratch);
        return this.#takePixmap(status, ctx);
    }

    /** [{ title, page, y, depth }], depth first; page -1 for an item that goes nowhere */
    outline(handle) {
        return this.#list(handle, (out, count) => this.#x.tpz_outline(handle, out, count), 16, (v, p) => ({
            title: this.#string(v.getUint32(p, true)),
            page: v.getInt32(p + 4, true),
            y: v.getFloat32(p + 8, true),
            depth: v.getInt32(p + 12, true),
        }));
    }

    /** A bookmark to y points down page, where its page comes; its index in the outline */
    addBookmark(handle, title, page, y) {
        return this.#withString(title, (t) => this.#id(handle, (index) => this.#x.tpz_add_bookmark(handle, t, page, y, index)));
    }

    /** Whether edit, as TPZ_BOOKMARK_*, can be made to outline item index */
    canEditBookmark(handle, index, edit) {
        return !!this.#x.tpz_can_edit_bookmark(handle, index, edit);
    }

    /** The edits outline item index can take, as bits 1 << TPZ_BOOKMARK_*, in one call */
    bookmarkEdits(handle, index, count) {
        let bits = 0;
        for (let edit = 0; edit < count; edit++) if (this.#x.tpz_can_edit_bookmark(handle, index, edit)) bits |= 1 << edit;
        return bits;
    }

    /** Edits outline item index, title only to rename; where it went */
    editBookmark(handle, index, edit, title) {
        return this.#withString(title, (t) => this.#id(handle, (at) => this.#x.tpz_edit_bookmark(handle, index, edit, t, at)));
    }

    /** Each page's label, null for a page without one; null if the document has none */
    pageLabels(handle) {
        const labels = this.#list(handle, (out, count) => this.#x.tpz_page_labels(handle, out, count), 4, (v, p) => {
            const s = v.getUint32(p, true);
            return s ? this.#string(s) : null;
        });
        return labels.length ? labels : null;
    }

    /** [{ x0, y0, x1, y1, page, y, uri }]: page -1 and a uri for one that leaves the document */
    pageLinks(handle, page) {
        return this.#list(handle, (out, count) => this.#x.tpz_page_links(handle, page, out, count), 28, (v, p) => {
            const uri = v.getUint32(p + 24, true);
            return { ...rect(v, p), page: v.getInt32(p + 16, true), y: v.getFloat32(p + 20, true), uri: uri ? this.#string(uri) : null };
        });
    }

    /**
     * Where query is on page, with SEARCH_* flags: [{ rects, context, matchStart, matchLen }],
     * matchStart and matchLen in context's UTF-16 units, as JS strings count
     */
    search(handle, page, query, flags = 0) {
        const q = this.#cString(query);
        try {
            return this.#list(handle, (out, count) => this.#x.tpz_search_page(handle, page, q, flags, out, count), 20, (v, p) => {
                const rects = [];
                const r = v.getUint32(p, true);
                for (let i = 0; i < v.getInt32(p + 4, true); i++) rects.push(rect(v, r + i * 16));
                const contextPtr = v.getUint32(p + 8, true);
                if (!contextPtr) return { rects, context: null, matchStart: 0, matchLen: 0 };
                // Byte offsets into UTF-8, made string offsets
                const bytes = this.#cBytes(contextPtr);
                const start = v.getInt32(p + 12, true);
                const end = start + v.getInt32(p + 16, true);
                const before = decoder.decode(bytes.subarray(0, start)).length;
                const match = decoder.decode(bytes.subarray(start, end)).length;
                return { rects, context: decoder.decode(bytes), matchStart: before, matchLen: match };
            });
        } finally {
            this.#x.free(q);
        }
    }

    /** Whether (x, y), in points, is on a line of text */
    textAt(handle, page, x, y) {
        return !!this.#x.tpz_text_at(handle, page, x, y);
    }

    /** [ax, ay, bx, by] widened to whole characters, words or lines: mode 0, 1 or 2 */
    snapSelection(handle, page, ax, ay, bx, by, mode) {
        const s = this.#scratch;
        const v = this.#view();
        [ax, ay, bx, by].forEach((n, i) => v.setFloat32(s + i * 4, n, true));
        this.#check(this.#x.tpz_snap_selection(handle, page, s, s + 4, s + 8, s + 12, mode), handle);
        const after = this.#view();
        return [0, 1, 2, 3].map((i) => after.getFloat32(s + i * 4, true));
    }

    /** A rectangle per line of the text from (ax, ay) to (bx, by) */
    selectionRects(handle, page, ax, ay, bx, by) {
        return this.#list(handle, (out, count) => this.#x.tpz_selection_rects(handle, page, ax, ay, bx, by, out, count), 16, rect);
    }

    /** That text; null if none */
    selectionText(handle, page, ax, ay, bx, by) {
        return this.#takeString(handle, (out) => this.#x.tpz_selection_text(handle, page, ax, ay, bx, by, out));
    }

    /** The first words from y points down page, to find the place again after a layout */
    wordsFrom(handle, page, y) {
        return this.#takeString(handle, (out) => this.#x.tpz_words_from(handle, page, y, out));
    }

    /** { page, y } where words are, nearest page near; null if nowhere near */
    findNear(handle, words, near) {
        const w = this.#cString(words);
        try {
            this.#check(this.#x.tpz_find_near(handle, w, near, this.#scratch, this.#scratch + 4), handle);
            const v = this.#view();
            const page = v.getInt32(this.#scratch, true);
            return page < 0 ? null : { page, y: v.getFloat32(this.#scratch + 4, true) };
        } finally {
            this.#x.free(w);
        }
    }

    // ---- Annotations ----

    /**
     * [{ id, type, widget, readonly, hasColor, x0, y0, x1, y1, red, green, blue, borderWidth,
     * fontSize, contents, author, modified, inReplyTo, font }] in drawing order: type as
     * TPZ_ANNOT_*, widget as TPZ_WIDGET_*, color 0 to 1, modified in Unix seconds, font as
     * TPZ_FONT_*
     */
    pageAnnots(handle, page) {
        return this.#list(handle, (out, count) => this.#x.tpz_page_annots(handle, page, out, count), 80, (v, p) => {
            const contents = v.getUint32(p + 52, true);
            const author = v.getUint32(p + 56, true);
            return {
                id: v.getInt32(p, true),
                type: v.getInt32(p + 4, true),
                widget: v.getInt32(p + 8, true),
                readonly: !!v.getUint8(p + 12),
                hasColor: !!v.getUint8(p + 13),
                ...rect(v, p + 16),
                red: v.getFloat32(p + 32, true),
                green: v.getFloat32(p + 36, true),
                blue: v.getFloat32(p + 40, true),
                borderWidth: v.getFloat32(p + 44, true),
                fontSize: v.getFloat32(p + 48, true),
                contents: contents ? this.#string(contents) : null,
                author: author ? this.#string(author) : null,
                modified: Number(v.getBigInt64(p + 64, true)),
                inReplyTo: v.getInt32(p + 72, true),
                font: v.getInt32(p + 76, true),
            };
        });
    }

    /** The author new annotations get, in every document; null for none */
    setAnnotAuthor(name) {
        this.#withString(name || null, (n) => this.#x.tpz_set_annot_author(n));
    }

    /** One annotation of kind, as TPZ_MARKUP_*, over rects, a flat [x0, y0, x1, y1, ...]; its id */
    addTextMarkup(handle, page, kind, rects, rgb) {
        return this.#withFloats([rects, rgb], ([r, c]) => this.#id(handle, (id) => this.#x.tpz_add_text_markup(handle, page, kind, r, rects.length / 4, c, id)));
    }

    /** Markup made another kind or color; its id, which may change */
    remark(handle, page, id, kind, rgb) {
        return this.#withFloats([rgb], ([c]) => {
            this.#view().setInt32(this.#scratch, id, true);
            this.#check(this.#x.tpz_remark(handle, page, this.#scratch, kind, c), handle);
            return this.#view().getInt32(this.#scratch, true);
        });
    }

    deleteAnnot(handle, page, id) {
        this.#check(this.#x.tpz_delete_annot(handle, page, id), handle);
    }

    /** points: x, y pairs, strokes[i] of them in stroke i; its id */
    addInk(handle, page, strokes, points, width, rgb, opacity) {
        const counts = this.#malloc(strokes.length * 4);
        try {
            const v = this.#view();
            strokes.forEach((n, i) => v.setInt32(counts + i * 4, n, true));
            return this.#withFloats([points, rgb], ([p, c]) =>
                this.#id(handle, (id) => this.#x.tpz_add_ink(handle, page, counts, strokes.length, p, points.length / 2, width, c, opacity, id)));
        } finally {
            this.#x.free(counts);
        }
    }

    /** rgb null keeps the color, width 0 the stroke */
    setAnnotStyle(handle, page, id, rgb, width) {
        if (rgb == null) {
            this.#check(this.#x.tpz_set_annot_style(handle, page, id, 0, width), handle);
            return;
        }
        this.#withFloats([rgb], ([c]) => this.#check(this.#x.tpz_set_annot_style(handle, page, id, c, width), handle));
    }

    /** A note with its icon's corner at (x, y); its id */
    addNote(handle, page, x, y, rgb, text) {
        return this.#withString(text, (t) => this.#withFloats([rgb], ([c]) => this.#id(handle, (id) => this.#x.tpz_add_note(handle, page, x, y, c, t, id))));
    }

    /** A picture of a signature from an image file's bytes, PNG or JPEG, fitted in the box at
     * (x, y) maxW by maxH, every pixel in ink ([r, g, b], 0 to 1) unless null; its id */
    addSignature(handle, page, image, x, y, maxW, maxH, ink = null) {
        return this.#withBytes(image, (data) => this.#withFloats([ink ?? []], ([c]) =>
            this.#id(handle, (id) => this.#x.tpz_add_signature_memory(handle, page, data, image.length, x, y, maxW, maxH, ink ? c : 0, id))));
    }

    /** A picture from an image file's bytes, PNG or JPEG, fitted in the box at (x, y); its id */
    addImage(handle, page, image, x, y, maxW, maxH) {
        return this.#withBytes(image, (data) => this.#id(handle, (id) => this.#x.tpz_add_image_stamp_memory(handle, page, data, image.length, x, y, maxW, maxH, id)));
    }

    /** An arrow from a to b, or a rectangle or ellipse in their box, as TPZ_SHAPE_*; its id */
    addShape(handle, page, shape, ax, ay, bx, by, rgb, width) {
        return this.#withFloats([rgb], ([c]) => this.#id(handle, (id) => this.#x.tpz_add_shape(handle, page, shape, ax, ay, bx, by, c, width, id)));
    }

    /** Removes what's under rects at once, covered as addRedactionEx's rgb and text ask */
    redact(handle, page, rects, rgb = null, text = null) {
        this.#withString(text, (t) => this.#withFloats([rects, rgb ?? []], ([r, c]) =>
            this.#check(this.#x.tpz_redact(handle, page, r, rects.length / 4, rgb ? c : 0, t), handle)));
    }

    hasRedactions(handle) {
        return this.#x.tpz_has_redactions(handle) !== 0;
    }

    /** Every mark, as one undo step; how many pages changed */
    applyRedactions(handle) {
        this.#check(this.#x.tpz_apply_redactions(handle, this.#scratch), handle);
        return this.#view().getInt32(this.#scratch, true);
    }

    /** A reply to annotation parent, threaded under it; its id */
    addReply(handle, page, parent, text) {
        return this.#withString(text, (t) => this.#id(handle, (id) => this.#x.tpz_add_reply(handle, page, parent, t, id)));
    }

    /** Text with its box's corner at (x, y), sized to it; font as TPZ_FONT_*; its id */
    addFreeText(handle, page, x, y, text, font, size, rgb) {
        return this.#withString(text, (t) => this.#withFloats([rgb], ([c]) => this.#id(handle, (id) => this.#x.tpz_add_free_text(handle, page, x, y, t, font, size, c, id))));
    }

    /** Free text's text and style, its box sized anew from the same corner */
    updateFreeText(handle, page, id, text, font, size, rgb) {
        this.#withString(text, (t) => this.#withFloats([rgb], ([c]) => this.#check(this.#x.tpz_update_free_text(handle, page, id, t, font, size, c), handle)));
    }

    setAnnotContents(handle, page, id, text) {
        this.#withString(text, (t) => this.#check(this.#x.tpz_set_annot_contents(handle, page, id, t), handle));
    }

    /** m: [a, b, c, d, e, f], taking (x, y) to (a x + c y + e, b x + d y + f) */
    transformAnnot(handle, page, id, m, borderScale) {
        this.#withFloats([m], ([p]) => this.#check(this.#x.tpz_transform_annot(handle, page, id, p, borderScale), handle));
    }

    toggleWidget(handle, page, id) {
        this.#check(this.#x.tpz_toggle_widget(handle, page, id), handle);
    }

    setTextWidgetValue(handle, page, id, text) {
        this.#withString(text, (t) => this.#check(this.#x.tpz_set_text_widget_value(handle, page, id, t), handle));
    }

    canUndo(handle) {
        return !!this.#x.tpz_can_undo(handle);
    }

    canRedo(handle) {
        return !!this.#x.tpz_can_redo(handle);
    }

    /** { kind, page } of what changed: kind as TPZ_CHANGED_*, page -1 unless it's one page */
    undo(handle) {
        return this.#changed(handle, (out) => this.#x.tpz_undo(handle, out));
    }

    redo(handle) {
        return this.#changed(handle, (out) => this.#x.tpz_redo(handle, out));
    }

    // ---- Pages ----
    // PDFs only, each call one undo step; pages lists page numbers, each once at most

    /** At least one page must stay */
    deletePages(handle, pages) {
        this.#withInts(pages, (p) => this.#check(this.#x.tpz_delete_pages(handle, p, pages.length), handle));
    }

    /** In that order, before page before as numbered now; the page count puts them last */
    movePages(handle, pages, before) {
        this.#withInts(pages, (p) => this.#check(this.#x.tpz_move_pages(handle, p, pages.length, before), handle));
    }

    /** degrees clockwise, a multiple of 90 */
    rotatePages(handle, pages, degrees) {
        this.#withInts(pages, (p) => this.#check(this.#x.tpz_rotate_pages(handle, p, pages.length, degrees), handle));
    }

    /**
     * Crops pages to their content, margin points around it; without toContent, margin points in
     * from the edges, 0 showing the full pages again
     */
    cropPages(handle, pages, margin, toContent, sameSize) {
        this.#withInts(pages, (p) => this.#check(this.#x.tpz_crop_pages(handle, p, pages.length, margin, toContent, sameSize), handle));
    }

    /** For each page, whether it's cropped */
    croppedPages(handle) {
        this.#check(this.#x.tpz_cropped_pages(handle, this.#scratch), handle);
        const ptr = this.#view().getUint32(this.#scratch, true);
        const n = this.#x.tpz_page_count(handle);
        const cropped = Array.from(this.#bytes().subarray(ptr, ptr + n), (b) => b !== 0);
        this.#x.tpz_free(ptr);
        return cropped;
    }

    /** A PDF's layer list: { text, depth, kind (as TPZ_LAYER_*), shown, locked } */
    layers(handle) {
        return this.#list(handle, (out, count) => this.#x.tpz_layers(handle, out, count), 16, (v, p) => ({
            text: this.#string(v.getUint32(p, true)),
            depth: v.getInt32(p + 4, true),
            kind: v.getInt32(p + 8, true),
            shown: v.getUint8(p + 12) !== 0,
            locked: v.getUint8(p + 13) !== 0,
        }));
    }

    toggleLayer(handle, index) {
        this.#check(this.#x.tpz_toggle_layer(handle, index), handle);
    }

    /** "info:Title" and the like; empty removes it */
    setMetadata(handle, key, value) {
        const k = this.#cString(key);
        const v = this.#cString(value);
        try {
            this.#check(this.#x.tpz_set_metadata(handle, k, v), handle);
        } finally {
            this.#x.free(k);
            this.#x.free(v);
        }
    }

    /** Every page of the PDF file in bytes before page at; how many went in */
    insertPages(handle, at, bytes) {
        return this.#withBytes(bytes, (data) => this.#id(handle, (out) => this.#x.tpz_insert_memory(handle, at, data, bytes.length, out)));
    }

    /** How many times query occurs on each of pages, with TPZ_SEARCH_* flags */
    countMatches(handle, pages, query, flags) {
        return this.#withString(query, (q) =>
            this.#withInts(pages, (p) => {
                const counts = this.#malloc(Math.max(pages.length, 1) * 4);
                try {
                    this.#check(this.#x.tpz_count_matches(handle, q, flags, p, pages.length, counts), handle);
                    return Array.from(new Int32Array(this.#x.memory.buffer, counts, pages.length));
                } finally {
                    this.#x.free(counts);
                }
            }));
    }

    /** pages, in that order, as a new PDF file's bytes; the document stays as it is */
    extractPages(handle, pages) {
        const s = this.#scratch;
        this.#withInts(pages, (p) => this.#check(this.#x.tpz_extract_pages_memory(handle, p, pages.length, s, s + 4), handle));
        return this.#takeBytes();
    }

    hasUnsavedChanges(handle) {
        return !!this.#x.tpz_has_unsaved_changes(handle);
    }

    canSaveIncrementally(handle) {
        return !!this.#x.tpz_can_save_incrementally(handle);
    }

    /** The document as a PDF file, a Uint8Array; incremental appends the changes to the bytes opened */
    save(handle, incremental) {
        const s = this.#scratch;
        this.#check(this.#x.tpz_save_memory(handle, incremental ? 1 : 0, s, s + 4), handle);
        return this.#takeBytes();
    }

    // ---- Extended Annotations, Forms, Editing, Inspection & Tools ----

    setMetadataDate(handle, key, epochSeconds) {
        this.#withString(key, (k) => {
            const clear = epochSeconds == null ? 1 : 0;
            const secs = epochSeconds == null ? 0n : BigInt(Math.trunc(epochSeconds));
            this.#check(this.#x.tpz_set_metadata_date(handle, k, clear, secs), handle);
        });
    }

    addPolygon(handle, page, points, rgb, width) {
        return this.#withFloats([points, rgb], ([p, c]) =>
            this.#id(handle, (id) => this.#x.tpz_add_polygon(handle, page, p, points.length / 2, c, width, id)));
    }

    addCaret(handle, page, x0, y0, x1, y1, rgb, text = '') {
        return this.#withString(text, (t) => this.#withFloats([rgb], ([c]) =>
            this.#id(handle, (id) => this.#x.tpz_add_caret(handle, page, x0, y0, x1, y1, c, t, id))));
    }

    setStampImage(handle, page, id, image) {
        this.#withBytes(image, (data) => this.#check(this.#x.tpz_set_stamp_image_memory(handle, page, id, data, image.length), handle));
    }

    /** Marks rects, a flat [x0, y0, x1, y1, ...], for redaction; its id. rgb covers the
     * area, null for black; text is drawn on it, null or empty for none, tiled if repeat */
    addRedactionEx(handle, page, rects, rgb = null, text = null, repeat = false) {
        return this.#withString(text, (t) => this.#withFloats([rects, rgb ?? []], ([r, c]) =>
            this.#id(handle, (id) => this.#x.tpz_add_redaction_ex(handle, page, r, rects.length / 4, rgb ? c : 0, t, repeat ? 1 : 0, id))));
    }

    setOverlayText(handle, page, id, text) {
        this.#withString(text, (t) => this.#check(this.#x.tpz_set_overlay_text(handle, page, id, t), handle));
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
        const s = this.#scratch;
        this.#check(this.#x.tpz_copy_annot(handle, page, id, s, s + 4), handle);
        return this.#takeBytes();
    }

    pasteAnnot(handle, page, data, x = null, y = null) {
        const hasPos = x != null && y != null ? 1 : 0;
        return this.#withBytes(data, (p) =>
            this.#id(handle, (id) => this.#x.tpz_paste_annot(handle, page, p, data.length, hasPos, x ?? 0, y ?? 0, id)));
    }

    addLinks(handle, page, rects, uri) {
        this.#withString(uri, (u) => this.#withFloats([rects], ([r]) =>
            this.#check(this.#x.tpz_add_links(handle, page, r, rects.length / 4, u), handle)));
    }

    addField(handle, page, kind, x0, y0, x1, y1, join = 0) {
        return this.#id(handle, (id) => this.#x.tpz_add_field(handle, page, kind, x0, y0, x1, y1, join, id));
    }

    fieldProps(handle, page, id) {
        this.#check(this.#x.tpz_field_props(handle, page, id, this.#scratch), handle);
        const p = this.#view().getUint32(this.#scratch, true);
        if (!p) return null;
        try {
            const v = this.#view();
            const optPtr = v.getUint32(p + 12, true);
            const optCount = v.getInt32(p + 16, true);
            const options = [];
            for (let i = 0; i < optCount; i++) {
                const o = optPtr + i * 8;
                options.push({
                    label: this.#string(v.getUint32(o, true)),
                    exportValue: this.#string(v.getUint32(o + 4, true)),
                });
            }
            return {
                name: this.#string(v.getUint32(p, true)),
                tooltip: this.#string(v.getUint32(p + 4, true)),
                value: this.#string(v.getUint32(p + 8, true)),
                options,
                readOnly: !!v.getUint8(p + 20),
                required: !!v.getUint8(p + 21),
                multiline: !!v.getUint8(p + 22),
            };
        } finally {
            this.#x.tpz_free(p);
        }
    }

    setFieldProps(handle, page, id, props) {
        const allocated = [];
        const str = (s) => {
            const p = this.#cString(s ?? '');
            allocated.push(p);
            return p;
        };
        const structPtr = this.#malloc(24);
        allocated.push(structPtr);
        try {
            const hasOpts = Array.isArray(props.options) && props.options.length > 0;
            let optsPtr = 0;
            if (hasOpts) {
                optsPtr = this.#malloc(props.options.length * 8);
                allocated.push(optsPtr);
                const optAddrs = props.options.map((o) => [str(o.label), str(o.exportValue)]);
                const v = this.#view();
                optAddrs.forEach(([l, ev], i) => {
                    v.setUint32(optsPtr + i * 8, l, true);
                    v.setUint32(optsPtr + i * 8 + 4, ev, true);
                });
            }
            const n = str(props.name);
            const tt = str(props.tooltip);
            const val = str(props.value);
            const v = this.#view();
            v.setUint32(structPtr, n, true);
            v.setUint32(structPtr + 4, tt, true);
            v.setUint32(structPtr + 8, val, true);
            v.setUint32(structPtr + 12, optsPtr, true);
            v.setInt32(structPtr + 16, hasOpts ? props.options.length : 0, true);
            v.setUint8(structPtr + 20, props.readOnly ? 1 : 0);
            v.setUint8(structPtr + 21, props.required ? 1 : 0);
            v.setUint8(structPtr + 22, props.multiline ? 1 : 0);
            this.#check(this.#x.tpz_set_field_props(handle, page, id, structPtr, hasOpts ? 1 : 0), handle);
        } finally {
            for (const p of allocated) this.#x.free(p);
        }
    }

    setChoiceValue(handle, page, id, value) {
        this.#withString(value, (v) => this.#check(this.#x.tpz_set_choice_value(handle, page, id, v), handle));
    }

    hasFormFields(handle) {
        return !!this.#x.tpz_has_form_fields(handle);
    }

    exportFormData(handle, format, pdfName) {
        const s = this.#scratch;
        this.#withString(pdfName, (n) => this.#check(this.#x.tpz_export_form_data(handle, format, n, s, s + 4), handle));
        return this.#takeBytes();
    }

    importFormData(handle, data) {
        return this.#withBytes(data, (p) => this.#id(handle, (filled) => this.#x.tpz_import_form_data(handle, p, data.length, filled)));
    }

    textBlockAt(handle, page, x, y) {
        this.#check(this.#x.tpz_text_block_at(handle, page, x, y, this.#scratch), handle);
        const p = this.#view().getUint32(this.#scratch, true);
        if (!p) return null;
        try {
            const v = this.#view();
            return {
                ...rect(v, p),
                originX: v.getFloat32(p + 16, true),
                originY: v.getFloat32(p + 20, true),
                text: this.#string(v.getUint32(p + 24, true)),
                fontSize: v.getFloat32(p + 28, true),
                recognized: !!v.getUint8(p + 32),
                band: rect(v, p + 36),
                wrap: v.getUint8(p + 33) ? {
                    left: v.getFloat32(p + 52, true),
                    right: v.getFloat32(p + 56, true),
                    pitch: v.getFloat32(p + 60, true),
                    alignment: v.getInt32(p + 64, true),
                } : null,
                family: v.getInt32(p + 68, true),
                rgb: [v.getFloat32(p + 72, true), v.getFloat32(p + 76, true), v.getFloat32(p + 80, true)],
                bold: !!v.getUint8(p + 84),
                italic: !!v.getUint8(p + 85),
                runs: this.#styleRuns(v, v.getUint32(p + 88, true), v.getInt32(p + 92, true)),
                spacing: v.getFloat32(p + 96, true),
                list: v.getInt32(p + 100, true),
            };
        } finally {
            this.#x.tpz_free(p);
        }
    }

    /** tpz_style_run's at p, n of them */
    #styleRuns(v, p, n) {
        const runs = [];
        for (let i = 0; i < n; i++, p += 56) {
            const name = v.getUint32(p + 12, true);
            runs.push({
                start: v.getInt32(p, true),
                length: v.getInt32(p + 4, true),
                family: v.getInt32(p + 8, true),
                familyName: name ? this.#string(name) : null,
                size: v.getFloat32(p + 16, true),
                rgb: [0, 1, 2].map((k) => v.getFloat32(p + 20 + 4 * k, true)),
                highlight: v.getInt8(p + 49) === 1 ? [0, 1, 2].map((k) => v.getFloat32(p + 32 + 4 * k, true)) : null,
                bold: v.getInt8(p + 44) === 1,
                italic: v.getInt8(p + 45) === 1,
                underline: v.getInt8(p + 46) === 1,
                strikethrough: v.getInt8(p + 47) === 1,
                documentFont: v.getInt32(p + 52, true) || null,
            });
        }
        return runs;
    }

    /**
     * remove: a block's band; wrap: its { left, right, pitch, alignment }, null for one line.
     * alignment: as wrap's, -1 to keep; spacing: in ems, 0 to keep. runs: [{ start, length,
     * family, familyName, size, rgb, highlight, bold, italic, underline, strikethrough,
     * documentFont }], each left out or null to keep, but highlight: null for none,
     * undefined to keep; documentFont, a face id of documentFamilies', sets them in its family.
     * Text below moves down as far as it grows; returns whether it no longer fits the page.
     */
    replaceText(handle, page, remove, text, originX, originY, font, size, rgb, wrap, recognized, alignment = -1, spacing = 0, runs = null) {
        const w = wrap ? [wrap.left, wrap.right, wrap.pitch, 0] : [];
        const list = runs ?? [];
        const names = list.map((r) => (r.familyName == null ? 0 : this.#cString(r.familyName)));
        const at = this.#malloc(list.length * 56);
        try {
            const v = this.#view();
            const flag = (b) => (b == null ? -1 : b ? 1 : 0);
            list.forEach((r, i) => {
                const p = at + i * 56;
                v.setInt32(p, r.start, true);
                v.setInt32(p + 4, r.length, true);
                v.setInt32(p + 8, r.family ?? -1, true);
                v.setUint32(p + 12, names[i], true);
                v.setFloat32(p + 16, r.size ?? 0, true);
                for (let k = 0; k < 3; k++) {
                    v.setFloat32(p + 20 + 4 * k, r.rgb?.[k] ?? 0, true);
                    v.setFloat32(p + 32 + 4 * k, r.highlight?.[k] ?? 0, true);
                }
                v.setInt8(p + 44, flag(r.bold));
                v.setInt8(p + 45, flag(r.italic));
                v.setInt8(p + 46, flag(r.underline));
                v.setInt8(p + 47, flag(r.strikethrough));
                v.setUint8(p + 48, r.rgb ? 1 : 0);
                v.setInt8(p + 49, r.highlight === undefined ? -1 : r.highlight ? 1 : 0);
                v.setUint16(p + 50, 0, true);
                v.setInt32(p + 52, r.documentFont ?? 0, true);
            });
            return this.#withString(text, (t) => this.#withFloats([remove, rgb ?? [], w], ([r, c, wp]) => {
                // tpz_wrap's alignment is an int32
                if (wrap) this.#view().setInt32(wp + 12, wrap.alignment, true);
                this.#view().setUint8(this.#scratch, 0);
                this.#check(this.#x.tpz_replace_text(handle, page, r, t, originX, originY, font, size, rgb ? c : 0, wrap ? wp : 0,
                    alignment, spacing, list.length ? at : 0, list.length, recognized ? 1 : 0, this.#scratch), handle);
                return this.#view().getUint8(this.#scratch) !== 0;
            }));
        } finally {
            this.#x.free(at);
            for (const n of names) if (n) this.#x.free(n);
        }
    }

    /** The installed font families, as { name, path }: none on the web */
    fontFamilies() {
        return this.#list(0, (out, count) => this.#x.tpz_font_families(out, count), 12,
            (v, p) => ({ name: this.#string(v.getUint32(p, true)), path: this.#string(v.getUint32(p + 4, true)) }));
    }

    /**
     * The families of the fonts the document's pages draw text in, as { name, family, faces },
     * faces as { id, name, familyName, family, bold, italic, hasFile }, a regular one first
     */
    documentFamilies(handle) {
        const face = (v, p) => ({
            id: v.getInt32(p, true),
            name: this.#string(v.getUint32(p + 4, true)),
            familyName: this.#string(v.getUint32(p + 8, true)),
            family: v.getInt32(p + 12, true),
            bold: !!v.getUint8(p + 16),
            italic: !!v.getUint8(p + 17),
            hasFile: !!v.getUint8(p + 18),
        });
        return this.#list(handle, (out, count) => this.#x.tpz_document_families(handle, out, count), 16, (v, p) => {
            const faces = v.getUint32(p + 8, true);
            return {
                name: this.#string(v.getUint32(p, true)),
                family: v.getInt32(p + 4, true),
                faces: Array.from({ length: v.getInt32(p + 12, true) }, (_, i) => face(v, faces + i * 20)),
            };
        });
    }

    /** The program of document font id, TrueType or OpenType (Type 1 and CFF rebuilt), as bytes; else null */
    documentFontFile(handle, id) {
        const s = this.#scratch;
        this.#check(this.#x.tpz_document_font_file(handle, id, s, s + 4), handle);
        const v = this.#view();
        const ptr = v.getUint32(s, true);
        const len = v.getUint32(s + 4, true);
        if (!ptr) return null;
        try {
            return this.#bytes().slice(ptr, ptr + len);
        } finally {
            this.#x.tpz_free(ptr);
        }
    }

    tableAt(handle, page, x, y, csv) {
        return this.#takeString(handle, (out) => this.#x.tpz_table_at(handle, page, x, y, csv ? 1 : 0, out));
    }

    imageAt(handle, page, x, y) {
        return !!this.#x.tpz_image_at(handle, page, x, y);
    }

    extractImage(handle, page, x, y) {
        const s = this.#scratch;
        this.#check(this.#x.tpz_extract_image(handle, page, x, y, s, s + 4, s + 8), handle);
        const v = this.#view();
        const ptr = v.getUint32(s, true);
        const len = v.getUint32(s + 4, true);
        const isJpeg = !!v.getUint8(s + 8);
        if (!ptr) return null;
        try {
            return { bytes: this.#bytes().slice(ptr, ptr + len), isJpeg };
        } finally {
            this.#x.tpz_free(ptr);
        }
    }

    renderAreaPng(handle, page, x0, y0, x1, y1, scale) {
        const s = this.#scratch;
        this.#check(this.#x.tpz_render_area_png(handle, page, x0, y0, x1, y1, scale, s, s + 4), handle);
        return this.#takeBytes();
    }

    pageNumbering(handle, page) {
        this.#check(this.#x.tpz_page_numbering(handle, page, this.#scratch), handle);
        const p = this.#view().getUint32(this.#scratch, true);
        if (!p) return null;
        try {
            const v = this.#view();
            return {
                firstPage: v.getInt32(p, true),
                style: v.getInt32(p + 4, true),
                prefix: this.#string(v.getUint32(p + 8, true)),
                start: v.getInt32(p + 12, true),
            };
        } finally {
            this.#x.tpz_free(p);
        }
    }

    setPageNumbering(handle, page, style, prefix, start) {
        this.#withString(prefix, (p) => this.#check(this.#x.tpz_set_page_numbering(handle, page, style, p, start), handle));
    }

    removePageNumbering(handle, page) {
        this.#check(this.#x.tpz_remove_page_numbering(handle, page), handle);
    }

    insertBlankPage(handle, at, width, height) {
        this.#check(this.#x.tpz_insert_blank_page(handle, at, width, height), handle);
    }

    fonts(handle) {
        return this.#list(handle, (out, count) => this.#x.tpz_fonts(handle, out, count), 12, (v, p) => ({
            name: this.#string(v.getUint32(p, true)),
            type: this.#string(v.getUint32(p + 4, true)),
            embedded: !!v.getUint8(p + 8),
            subset: !!v.getUint8(p + 9),
        }));
    }

    attachments(handle) {
        return this.#list(handle, (out, count) => this.#x.tpz_attachments(handle, out, count), 24, (v, p) => ({
            size: Number(v.getBigInt64(p, true)),
            name: this.#string(v.getUint32(p + 8, true)),
            description: this.#string(v.getUint32(p + 12, true)),
            page: v.getInt32(p + 16, true),
            indexOrObjNum: v.getInt32(p + 20, true),
        }));
    }

    attachmentData(handle, page, indexOrObjNum) {
        const s = this.#scratch;
        this.#check(this.#x.tpz_attachment_data(handle, page, indexOrObjNum, s, s + 4), handle);
        return this.#takeBytes();
    }

    addAttachment(handle, name, data) {
        this.#withString(name, (n) => this.#withBytes(data, (d) =>
            this.#check(this.#x.tpz_add_attachment(handle, n, d, data.length), handle)));
    }

    addAttachmentIcon(handle, page, x, y, name, data) {
        return this.#withString(name, (n) => this.#withBytes(data, (d) =>
            this.#id(handle, (id) => this.#x.tpz_add_attachment_icon(handle, page, x, y, n, d, data.length, id))));
    }

    removeAttachment(handle, page, indexOrObjNum) {
        this.#check(this.#x.tpz_remove_attachment(handle, page, indexOrObjNum), handle);
    }

    /** Each checked, which reads all the file each covers */
    signatures(handle) {
        return this.#signatures(handle, (out, count) => this.#x.tpz_signatures(handle, out, count));
    }

    /** As signatures, none checked, so quick */
    listSignatures(handle) {
        return this.#signatures(handle, (out, count) => this.#x.tpz_list_signatures(handle, out, count));
    }

    /** Each as tpz_signature: verdict, severity, timestamp, revocation and changed are
        its TPZ_SIG_* numbers, times Unix seconds, 0 if none */
    #signatures(handle, read) {
        return this.#list(handle, read, 80, (v, p) => ({
            date: Number(v.getBigInt64(p, true)),
            timestampTime: Number(v.getBigInt64(p + 8, true)),
            revokedAt: Number(v.getBigInt64(p + 16, true)),
            signer: this.#string(v.getUint32(p + 24, true)),
            issuer: this.#string(v.getUint32(p + 28, true)),
            reason: this.#string(v.getUint32(p + 32, true)),
            location: this.#string(v.getUint32(p + 36, true)),
            timestampServer: this.#string(v.getUint32(p + 40, true)),
            page: v.getInt32(p + 44, true),
            objNum: v.getInt32(p + 48, true),
            verdict: v.getInt32(p + 52, true),
            severity: v.getInt32(p + 56, true),
            timestamp: v.getInt32(p + 60, true),
            revocation: v.getInt32(p + 64, true),
            changed: v.getInt32(p + 68, true),
            removable: !!v.getUint8(p + 72),
        }));
    }

    hasRecognizedText(handle) {
        return !!this.#x.tpz_has_recognized_text(handle);
    }

    recognizePages(handle, pages, language, skipText) {
        const list = pages && pages.length > 0 ? pages : null;
        return this.#withString(language, (lang) => {
            if (!list) return this.#id(handle, (n) => this.#x.tpz_recognize_pages(handle, 0, 0, lang, skipText ? 1 : 0, 0, n));
            return this.#withInts(list, (p) => this.#id(handle, (n) => this.#x.tpz_recognize_pages(handle, p, list.length, lang, skipText ? 1 : 0, 0, n)));
        });
    }

    removeRecognizedText(handle, pages) {
        const list = pages && pages.length > 0 ? pages : null;
        if (!list) return this.#id(handle, (n) => this.#x.tpz_remove_recognized_text(handle, 0, 0, n));
        return this.#withInts(list, (p) => this.#id(handle, (n) => this.#x.tpz_remove_recognized_text(handle, p, list.length, n)));
    }

    needsRepair(handle) {
        return !!this.#x.tpz_needs_repair(handle);
    }

    isUnrestrictedMemory(bytes, password = null) {
        return this.#withSource(bytes, password, (src) => {
            this.#check(this.#x.tpz_is_unrestricted(src, this.#scratch), 0);
            return !!this.#view().getUint8(this.#scratch);
        });
    }

    /** Several pages of PNG or SVG are a zip of an image per page named after name */
    exportMemory(handle, format, pages, dpi, name = null) {
        const list = pages && pages.length > 0 ? pages : null;
        this.#withString(name, (n) => {
            if (!list) {
                this.#check(this.#x.tpz_export(handle, format, 0, 0, dpi, n, this.#memoryDest()), handle);
            } else {
                this.#withInts(list, (p) => this.#check(this.#x.tpz_export(handle, format, p, list.length, dpi, n, this.#memoryDest()), handle));
            }
        });
        return this.#takeBytes();
    }

    /**
     * A new PDF from a PDF file's bytes, as tpz_rewrite_ex: options { compress (as
     * TPZ_COMPRESS_*), flattenAnnots, flattenFields, redrawFields, password (as
     * TPZ_PASSWORD_*), userPassword, ownerPassword, denyPrint, denyCopy, denyEdit }, and the
     * extended ones each has* flag turns on, as tpz_rewrite_ex_options
     */
    rewriteExMemory(bytes, password, options = {}) {
        // Empty passwords count as none
        return this.#withSource(bytes, password || null, (src) =>
            this.#withSecret(options.userPassword || null, (user) => this.#withSecret(options.ownerPassword || null, (owner) =>
                this.#withString(options.markText || null, (markText) => {
                    const opts = this.#malloc(160);
                    try {
                        this.#bytes().fill(0, opts, opts + 160);
                        const v = this.#view();
                        // base tpz_rewrite_options (0..24)
                        v.setInt32(opts + 0, options.compress ?? 0, true);
                        v.setUint8(opts + 4, options.flattenAnnots ? 1 : 0);
                        v.setUint8(opts + 5, options.flattenFields ? 1 : 0);
                        v.setUint8(opts + 6, options.redrawFields ? 1 : 0);
                        v.setInt32(opts + 8, options.password ?? 0, true);
                        v.setUint32(opts + 12, user, true);
                        v.setUint32(opts + 16, owner, true);
                        v.setUint8(opts + 20, options.denyPrint ? 1 : 0);
                        v.setUint8(opts + 21, options.denyCopy ? 1 : 0);
                        v.setUint8(opts + 22, options.denyEdit ? 1 : 0);
                        // extended fields (24..160)
                        v.setBigInt64(opts + 24, BigInt(Math.trunc(options.batesStart ?? 1)), true);
                        v.setUint32(opts + 32, markText, true);
                        v.setInt32(opts + 36, options.garbage ?? 3, true);
                        v.setInt32(opts + 40, options.imageDpi ?? 0, true);
                        v.setInt32(opts + 44, options.jpegQuality ?? 0, true);
                        v.setFloat32(opts + 48, options.markSize ?? 72, true);
                        v.setFloat32(opts + 52, options.markR ?? 0.5, true);
                        v.setFloat32(opts + 56, options.markG ?? 0.5, true);
                        v.setFloat32(opts + 60, options.markB ?? 0.5, true);
                        v.setFloat32(opts + 64, options.markOpacity ?? 0.3, true);
                        v.setInt32(opts + 68, options.markPlacement ?? 0, true);
                        v.setFloat32(opts + 72, options.markMargin ?? 36, true);
                        v.setFloat32(opts + 76, options.markAtX ?? 0.5, true);
                        v.setFloat32(opts + 80, options.markAtY ?? 0.5, true);
                        v.setInt32(opts + 84, options.batesDigits ?? 6, true);
                        v.setInt32(opts + 88, options.nUpPerSheet ?? 2, true);
                        v.setFloat32(opts + 92, options.nUpSheetW ?? 0, true);
                        v.setFloat32(opts + 96, options.nUpSheetH ?? 0, true);
                        v.setFloat32(opts + 100, options.nUpMargin ?? 0, true);
                        v.setInt32(opts + 104, options.cutCols ?? 0, true);
                        v.setInt32(opts + 108, options.cutRows ?? 0, true);
                        v.setFloat32(opts + 112, options.cutOverlap ?? 0, true);
                        v.setFloat32(opts + 116, options.posterSheetW ?? 595.28, true);
                        v.setFloat32(opts + 120, options.posterSheetH ?? 841.89, true);
                        v.setFloat32(opts + 124, options.posterScale ?? 2, true);
                        v.setInt32(opts + 128, options.posterFitAxis ?? 0, true);
                        v.setInt32(opts + 132, options.posterFitCount ?? 0, true);
                        v.setFloat32(opts + 136, options.posterMargin ?? 28.35, true);
                        v.setFloat32(opts + 140, options.posterOverlap ?? 28.35, true);
                        v.setUint8(opts + 144, options.hasCustomCompress ? 1 : 0);
                        v.setUint8(opts + 145, options.objectStreams !== false ? 1 : 0);
                        v.setUint8(opts + 146, options.maxEffort ? 1 : 0);
                        v.setUint8(opts + 147, options.cleanContent ? 1 : 0);
                        v.setUint8(opts + 148, options.sanitize ? 1 : 0);
                        v.setUint8(opts + 149, options.subsetFonts ? 1 : 0);
                        v.setUint8(opts + 150, options.grayscale ? 1 : 0);
                        v.setUint8(opts + 151, options.hasMark ? 1 : 0);
                        v.setUint8(opts + 152, options.isBates ? 1 : 0);
                        v.setUint8(opts + 153, options.hasNUp ? 1 : 0);
                        v.setUint8(opts + 154, options.nUpBorders ? 1 : 0);
                        v.setUint8(opts + 155, options.hasCut ? 1 : 0);
                        v.setUint8(opts + 156, options.cutRtl ? 1 : 0);
                        v.setUint8(opts + 157, options.hasPoster ? 1 : 0);
                        v.setUint8(opts + 158, options.posterMarks !== false ? 1 : 0);
                        this.#withErr((err, len) => this.#x.tpz_rewrite_ex(src, this.#memoryDest(), opts, err, len));
                        return this.#takeBytes();
                    } finally {
                        this.#x.free(opts);
                    }
                }))));
    }

    mergeMemory(byteArrays, passwords = []) {
        const n = byteArrays.length;
        const dataPtrs = [];
        const pwPtrs = [];
        const sources = this.#malloc(n * SOURCE_SIZE);
        try {
            for (let i = 0; i < n; i++) {
                const b = byteArrays[i];
                const dp = this.#malloc(b.length);
                this.#bytes().set(b, dp);
                dataPtrs.push(dp);
                pwPtrs.push(passwords[i] ? this.#cString(passwords[i]) : 0);
                this.#setSource(sources + i * SOURCE_SIZE, dp, b.length, pwPtrs[i]);
            }
            this.#withErr((err, len) => this.#x.tpz_merge(sources, n, this.#memoryDest(), err, len));
            return this.#takeBytes();
        } finally {
            for (const p of pwPtrs) this.#freeSecret(p);
            for (const p of dataPtrs) this.#x.free(p);
            this.#x.free(sources);
        }
    }

    /**
     * A PDF opened, unlocked and parsed once for splitPartMemory, kept until closeSplit.
     * Returns { handle, pageCount }.
     */
    openSplitMemory(bytes, password = null) {
        // The split reads this copy until closed
        const data = this.#malloc(bytes.length);
        this.#bytes().set(bytes, data);
        try {
            const handle = this.#withSecret(password, (pw) => {
                const src = this.#malloc(SOURCE_SIZE);
                try {
                    this.#setSource(src, data, bytes.length, pw);
                    this.#withErr((err, len) => this.#x.tpz_split_open(src, this.#scratch, err, len));
                } finally {
                    this.#x.free(src);
                }
                return this.#view().getUint32(this.#scratch, true);
            });
            this.#splitData.set(handle, data);
            return { handle, pageCount: this.#x.tpz_split_page_count(handle) };
        } catch (e) {
            this.#x.free(data);
            throw e;
        }
    }

    /** A new PDF of 0-based pages of openSplitMemory's PDF, in this order */
    splitPartMemory(handle, pages) {
        return this.#withInts(pages, (p) => {
            this.#withErr((err, len) => this.#x.tpz_split_part(handle, p, pages.length, this.#memoryDest(), err, len));
            return this.#takeBytes();
        });
    }

    closeSplit(handle) {
        this.#x.tpz_split_close(handle);
        const data = this.#splitData.get(handle);
        this.#splitData.delete(handle);
        if (data) this.#x.free(data);
    }

    memoryPageCount(bytes, password = null) {
        return this.#withSource(bytes, password, (src) => {
            this.#withErr((err, len) => this.#x.tpz_file_page_count(src, this.#scratch, err, len));
            return this.#view().getInt32(this.#scratch, true);
        });
    }

    /** What changed, and a handle for comparisonReportMemory, kept until freeComparison */
    compareAnalyzeMemory(oldBytes, oldPassword, newBytes, newPassword) {
        const handle = this.#withSource(oldBytes, oldPassword, (o) => this.#withSource(newBytes, newPassword, (n) => {
            this.#withErr((err, len) => this.#x.tpz_compare_analyze(o, n, this.#scratch, err, len));
            return this.#view().getUint32(this.#scratch, true);
        }));
        try {
            this.#check(this.#x.tpz_comparison_result(handle, this.#scratch));
            const p = this.#view().getUint32(this.#scratch, true);
            try {
                const v = this.#view();
                const chPtr = v.getUint32(p + 20, true);
                const chCount = v.getInt32(p + 24, true);
                const changes = [];
                for (let i = 0; i < chCount; i++) {
                    const c = chPtr + i * 20;
                    changes.push({
                        kind: v.getInt32(c, true),
                        oldPage: v.getInt32(c + 4, true),
                        newPage: v.getInt32(c + 8, true),
                        label: this.#string(v.getUint32(c + 12, true)),
                        y: v.getFloat32(c + 16, true),
                    });
                }
                return {
                    handle,
                    inserted: v.getInt32(p, true),
                    deleted: v.getInt32(p + 4, true),
                    replaced: v.getInt32(p + 8, true),
                    pagesAdded: v.getInt32(p + 12, true),
                    pagesRemoved: v.getInt32(p + 16, true),
                    changes,
                };
            } finally {
                this.#x.tpz_free(p);
            }
        } catch (e) {
            this.#x.tpz_comparison_free(handle);
            throw e;
        }
    }

    /** A report PDF of compareAnalyzeMemory's comparison, titled with the files' names */
    comparisonReportMemory(handle, oldName, newName) {
        return this.#withString(oldName, (on) => this.#withString(newName, (nn) => {
            this.#withErr((err, len) => this.#x.tpz_comparison_write_report(handle, on, nn, this.#memoryDest(), err, len));
            return this.#takeBytes();
        }));
    }

    freeComparison(handle) {
        this.#x.tpz_comparison_free(handle);
    }

    removeLatestSignatureMemory(bytes, password = null) {
        return this.#withSource(bytes, password, (src) => {
            this.#withErr((err, len) => this.#x.tpz_remove_latest_signature(src, this.#memoryDest(), err, len));
            return this.#takeBytes();
        });
    }

    // ---- Memory ----

    // Views are made anew for each use: memory.grow detaches the old buffer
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

    #cString(s) {
        const b = encoder.encode(s);
        const p = this.#malloc(b.length + 1);
        const mem = this.#bytes();
        mem.set(b, p);
        mem[p + b.length] = 0;
        return p;
    }

    #cBytes(ptr) {
        const mem = this.#bytes();
        let end = ptr;
        while (mem[end]) end++;
        return mem.subarray(ptr, end);
    }

    #string(ptr) {
        return decoder.decode(this.#cBytes(ptr));
    }

    /** Throws for a failed status, with the document's last MuPDF message */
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

    /** The pixmap in the scratch, copied out with its rows packed, then freed */
    #takePixmap(status, ctx) {
        if (status !== 0) throw new TrapezistError(statuses[status], this.#string(this.#x.tpz_render_error(ctx)));
        const v = this.#view();
        const s = this.#scratch;
        const samples = v.getUint32(s, true);
        const width = v.getInt32(s + 8, true);
        const height = v.getInt32(s + 12, true);
        const stride = v.getInt32(s + 16, true);
        const pixels = new Uint8ClampedArray(width * height * 4);
        const mem = this.#bytes();
        if (stride === width * 4) {
            pixels.set(mem.subarray(samples, samples + pixels.length));
        } else {
            for (let y = 0; y < height; y++) pixels.set(mem.subarray(samples + y * stride, samples + y * stride + width * 4), y * width * 4);
        }
        this.#x.tpz_pixmap_free(s);
        return { width, height, pixels };
    }

    /** A call that returns one tpz_free block of count items of size bytes, read by item */
    #list(handle, call, size, item) {
        const s = this.#scratch;
        this.#check(call(s, s + 4), handle);
        const v = this.#view();
        const block = v.getUint32(s, true);
        const count = v.getInt32(s + 4, true);
        try {
            const items = [];
            for (let i = 0; i < count; i++) items.push(item(v, block + i * size));
            return items;
        } finally {
            if (block) this.#x.tpz_free(block);
        }
    }

    /** Calls call with each array of numbers as floats in memory, freed after */
    #withFloats(arrays, call) {
        const pointers = arrays.map((a) => {
            const p = this.#malloc(a.length * 4);
            new Float32Array(this.#x.memory.buffer, p, a.length).set(a);
            return p;
        });
        try {
            return call(pointers);
        } finally {
            for (const p of pointers) this.#x.free(p);
        }
    }

    /** Calls call with ints as int32s in memory, freed after */
    #withInts(ints, call) {
        const p = this.#malloc(ints.length * 4);
        try {
            new Int32Array(this.#x.memory.buffer, p, ints.length).set(ints);
            return call(p);
        } finally {
            this.#x.free(p);
        }
    }

    /** Calls call with s as a C string, or 0 for null, freed after */
    #withString(s, call) {
        const p = s == null ? 0 : this.#cString(s);
        try {
            return call(p);
        } finally {
            if (p) this.#x.free(p);
        }
    }

    /** Calls call with a secret, as #withString, wiped before it's freed */
    #withSecret(s, call) {
        const p = s == null ? 0 : this.#cString(s);
        try {
            return call(p);
        } finally {
            this.#freeSecret(p);
        }
    }

    #freeSecret(p) {
        if (!p) return;
        this.#cBytes(p).fill(0);
        this.#x.free(p);
    }

    /** Calls call with room for an error message and its size; throws with the message for
     * the failed status call returns */
    #withErr(call) {
        const err = this.#malloc(256);
        try {
            this.#bytes()[err] = 0;
            const status = call(err, 256);
            if (status !== 0) throw new TrapezistError(statuses[status] ?? String(status), this.#string(err));
        } finally {
            this.#x.free(err);
        }
    }

    /** Calls call with a copy of bytes in memory, freed after */
    #withBytes(bytes, call) {
        const p = this.#malloc(bytes.length);
        try {
            this.#bytes().set(bytes, p);
            return call(p);
        } finally {
            this.#x.free(p);
        }
    }

    /** A tpz_source of a copy of bytes, opened with password, for call */
    #withSource(bytes, password, call) {
        return this.#withBytes(bytes, (data) => this.#withSecret(password, (pw) => {
            const src = this.#malloc(SOURCE_SIZE);
            try {
                this.#setSource(src, data, bytes.length, pw);
                return call(src);
            } finally {
                this.#x.free(src);
            }
        }));
    }

    /** The tpz_source at src: len bytes at data, opened with the password at pw */
    #setSource(src, data, len, pw) {
        const v = this.#view();
        v.setUint32(src, 0, true);
        v.setUint32(src + 4, data, true);
        v.setUint32(src + 8, len, true);
        v.setUint32(src + 12, pw, true);
    }

    /** A tpz_dest in scratch for bytes, which #takeBytes takes after the call */
    #memoryDest() {
        this.#bytes().fill(0, this.#scratch, this.#scratch + 12);
        return this.#scratch;
    }

    /** The bytes a call left in scratch, a pointer and a length, for tpz_free */
    #takeBytes() {
        const v = this.#view();
        const ptr = v.getUint32(this.#scratch, true);
        const len = v.getUint32(this.#scratch + 4, true);
        if (!ptr || !len) {
            if (ptr) this.#x.tpz_free(ptr);
            return new Uint8Array(0);
        }
        try {
            return this.#bytes().slice(ptr, ptr + len);
        } finally {
            this.#x.tpz_free(ptr);
        }
    }

    /** A call that gives a new annotation's id through its out-parameter */
    #id(handle, call) {
        this.#check(call(this.#scratch), handle);
        return this.#view().getInt32(this.#scratch, true);
    }

    #changed(handle, call) {
        this.#check(call(this.#scratch), handle);
        const v = this.#view();
        return { kind: v.getInt32(this.#scratch, true), page: v.getInt32(this.#scratch + 4, true) };
    }

    /** A call that returns one string for tpz_free; null for none */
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

function rect(v, p) {
    return { x0: v.getFloat32(p, true), y0: v.getFloat32(p + 4, true), x1: v.getFloat32(p + 8, true), y1: v.getFloat32(p + 12, true) };
}
