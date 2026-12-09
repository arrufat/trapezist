// trapezist.h over trapezist.wasm, one synchronous call each: for the worker, which owns
// the module, and for tests. Takes and returns plain values, never pointers: structs
// become objects, strings JS strings, pixels and files Uint8Arrays of their own.

import { Wasi } from './wasi.js';
import { TrapezistError, statuses } from './error.js';

const encoder = new TextEncoder();
const decoder = new TextDecoder();

export class Core {
    #x;
    /** Room for out-parameters, which no call needs more than 32 bytes of */
    #scratch;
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

    /**
     * bytes: the file, a Uint8Array; name: its file name or MIME type, for the format.
     * options: { password, em, publisherStyles, bookFont (as TPZ_BOOK_FONT_*), maxStore }, all optional.
     * Returns { handle, pageCount, isPdf, isReflowable, pageSizes }, pageSizes a
     * Float32Array of each page's width and height in points.
     */
    open(bytes, name, options = {}) {
        const x = this.#x;
        const strings = [];
        const str = (s) => {
            if (s == null) return 0;
            const p = this.#cString(s);
            strings.push(p);
            return p;
        };
        const opts = this.#malloc(20);
        const errBuf = this.#malloc(256);
        try {
            const v = this.#view();
            v.setUint32(opts, str(options.password), true);
            v.setFloat32(opts + 4, options.em ?? 0, true);
            v.setUint8(opts + 8, options.publisherStyles === false ? 0 : 1);
            v.setInt32(opts + 12, options.bookFont ?? 0, true);
            v.setUint32(opts + 16, options.maxStore ?? 0, true);
            const magic = str(name);
            // Last, as tpz_open_memory takes it whatever happens
            const data = this.#malloc(bytes.length);
            this.#bytes().set(bytes, data);
            const status = x.tpz_open_memory(data, bytes.length, magic, opts, this.#scratch, errBuf, 256);
            if (status !== 0) throw new TrapezistError(statuses[status], this.#string(errBuf));
            const handle = this.#view().getUint32(this.#scratch, true);
            return {
                handle,
                pageCount: x.tpz_page_count(handle),
                isPdf: !!x.tpz_is_pdf(handle),
                isReflowable: !!x.tpz_is_reflowable(handle),
                pageSizes: this.pageSizes(handle),
            };
        } finally {
            for (const p of [opts, errBuf, ...strings]) x.free(p);
        }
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

    /**
     * A new PDF from a PDF file's bytes, as tpz_rewrite_memory: options { compress (as
     * TPZ_COMPRESS_*), flattenAnnots, flattenFields, redrawFields, password (as
     * TPZ_PASSWORD_*), userPassword, ownerPassword, denyPrint, denyCopy, denyEdit }
     */
    rewriteMemory(bytes, password, options = {}) {
        const data = this.#malloc(bytes.length);
        const strings = [password, options.userPassword, options.ownerPassword].map((s) => (s ? this.#cString(s) : 0));
        // tpz_rewrite_options, then the error
        const opts = this.#malloc(24 + 256);
        try {
            this.#bytes().set(bytes, data);
            const v = this.#view();
            v.setInt32(opts, options.compress ?? 0, true);
            v.setUint8(opts + 4, options.flattenAnnots ? 1 : 0);
            v.setUint8(opts + 5, options.flattenFields ? 1 : 0);
            v.setUint8(opts + 6, options.redrawFields ? 1 : 0);
            v.setInt32(opts + 8, options.password ?? 0, true);
            v.setUint32(opts + 12, strings[1], true);
            v.setUint32(opts + 16, strings[2], true);
            v.setUint8(opts + 20, options.denyPrint ? 1 : 0);
            v.setUint8(opts + 21, options.denyCopy ? 1 : 0);
            v.setUint8(opts + 22, options.denyEdit ? 1 : 0);
            const err = opts + 24;
            const out = this.#scratch;
            const status = this.#x.tpz_rewrite_memory(data, bytes.length, strings[0], opts, out, out + 4, err, 256);
            if (status !== 0) throw new TrapezistError(statuses[status] ?? String(status), this.#string(err));
            return this.#takeBytes();
        } finally {
            // Passwords wiped before they're freed
            for (const s of strings) if (s) {
                this.#cBytes(s).fill(0);
                this.#x.free(s);
            }
            this.#x.free(opts);
            this.#x.free(data);
        }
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
     * (x, y) maxW by maxH; its id */
    addSignature(handle, page, image, x, y, maxW, maxH) {
        return this.#withBytes(image, (data) => this.#id(handle, (id) => this.#x.tpz_add_signature_memory(handle, page, data, image.length, x, y, maxW, maxH, id)));
    }

    /** A picture from an image file's bytes, PNG or JPEG, fitted in the box at (x, y); its id */
    addImage(handle, page, image, x, y, maxW, maxH) {
        return this.#withBytes(image, (data) => this.#id(handle, (id) => this.#x.tpz_add_image_stamp_memory(handle, page, data, image.length, x, y, maxW, maxH, id)));
    }

    /** An arrow from a to b, or a rectangle or ellipse in their box, as TPZ_SHAPE_*; its id */
    addShape(handle, page, shape, ax, ay, bx, by, rgb, width) {
        return this.#withFloats([rgb], ([c]) => this.#id(handle, (id) => this.#x.tpz_add_shape(handle, page, shape, ax, ay, bx, by, c, width, id)));
    }

    /** Marks rects, a flat [x0, y0, x1, y1, ...], for redaction; its id. rgb covers the
     * area, null for black; text is drawn on it, null or empty for none */
    addRedaction(handle, page, rects, rgb = null, text = null) {
        return this.#withString(text, (t) => this.#withFloats([rects, rgb ?? []], ([r, c]) =>
            this.#id(handle, (id) => this.#x.tpz_add_redaction(handle, page, r, rects.length / 4, rgb ? c : 0, t, id))));
    }

    /** Removes what's under rects at once, covered as addRedaction's rgb and text ask */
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

    /** The bytes a call left in scratch, a pointer and a length, for tpz_free */
    #takeBytes() {
        const v = this.#view();
        const ptr = v.getUint32(this.#scratch, true);
        const len = v.getUint32(this.#scratch + 4, true);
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
