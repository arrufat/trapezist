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
     * options: { password, em, publisherStyles, css, maxStore }, all optional.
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
            v.setUint32(opts + 12, str(options.css), true);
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
        const v = this.#view();
        const ptr = v.getUint32(s, true);
        const len = v.getUint32(s + 4, true);
        try {
            return this.#bytes().slice(ptr, ptr + len);
        } finally {
            this.#x.tpz_free(ptr);
        }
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
