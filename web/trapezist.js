// Trapezist's document core for the browser's main thread: every call goes to a worker
// that owns trapezist.wasm, and returns a promise. Nothing here touches wasm memory.
//
//   const tpz = await Trapezist.start();
//   const doc = await tpz.open(bytes, 'paper.pdf');
//   const { width, height, pixels } = await doc.renderPage(0, { scale: 2 });
//
// Calls run one at a time in the worker, in order. Those that take an AbortSignal are
// dropped if it aborts before they start, and reject with an AbortError.

import { TrapezistError } from './error.js';

export { TrapezistError };

/** search's flags, as TPZ_SEARCH_* */
export const SEARCH_CASE_SENSITIVE = 1 << 0;
export const SEARCH_WHOLE_WORDS = 1 << 1;
/** "cafe" finds "café" */
export const SEARCH_IGNORE_ACCENTS = 1 << 2;
export const SEARCH_REGEX = 1 << 3;

export class Trapezist {
    #worker;
    #nextId = 1;
    #pending = new Map();

    /** The worker and the module next to this file, unless given */
    static async start({
        workerUrl = new URL('./worker.js', import.meta.url),
        wasmUrl = new URL('./trapezist.wasm', import.meta.url),
    } = {}) {
        const tpz = new Trapezist(new Worker(workerUrl, { type: 'module' }));
        tpz.version = await tpz.call('load', [String(wasmUrl)]);
        return tpz;
    }

    constructor(worker) {
        this.#worker = worker;
        worker.onmessage = ({ data }) => {
            const pending = this.#pending.get(data.id);
            if (!pending) return;
            this.#pending.delete(data.id);
            if (data.error) pending.reject(toError(data.error));
            else pending.resolve(data.result);
        };
        worker.onerror = (e) => {
            const error = new Error(`Trapezist's worker failed: ${e.message}`);
            for (const pending of this.#pending.values()) pending.reject(error);
            this.#pending.clear();
        };
    }

    /**
     * bytes: the file, as an ArrayBuffer or Uint8Array, given to the worker: don't use it
     * after. name: its file name or MIME type, for the format. options: { password, em,
     * publisherStyles, css, maxStore }. Rejects with status 'needs_password' when the
     * password is missing or wrong.
     */
    async open(bytes, name, options = {}) {
        const view = bytes instanceof Uint8Array ? bytes : new Uint8Array(bytes);
        const info = await this.call('open', [view, name, options], [view.buffer]);
        return new TrapezistDocument(this, info);
    }

    /** Stops the worker; pending calls never settle */
    terminate() {
        this.#worker.terminate();
    }

    /** A Core method by name, with its arguments */
    call(method, args = [], transfer = [], signal = null) {
        if (signal?.aborted) return Promise.reject(abortError());
        const id = this.#nextId++;
        return new Promise((resolve, reject) => {
            const cancel = () => this.#worker.postMessage({ cancel: id });
            signal?.addEventListener('abort', cancel, { once: true });
            const settled = () => signal?.removeEventListener('abort', cancel);
            this.#pending.set(id, {
                resolve: (v) => (settled(), resolve(v)),
                reject: (e) => (settled(), reject(e)),
            });
            this.#worker.postMessage({ id, method, args }, transfer);
        });
    }
}

/** An open document. Page numbers count from 0; positions are in points, as displayed. */
export class TrapezistDocument {
    #tpz;
    #handle;

    constructor(tpz, info) {
        this.#tpz = tpz;
        this.#handle = info.handle;
        this.pageCount = info.pageCount;
        this.isPdf = info.isPdf;
        this.isReflowable = info.isReflowable;
        /** Float32Array: each page's width, then height */
        this.pageSizes = info.pageSizes;
    }

    #call(method, args = [], signal = null) {
        return this.#tpz.call(method, [this.#handle, ...args], [], signal);
    }

    /** A Core method by name for this document, as Trapezist.call, without the handle */
    call(method, args = [], signal = null) {
        return this.#call(method, args, signal);
    }

    close() {
        return this.#call('close');
    }

    /** "format", "info:Title", "info:Author"...; null if absent */
    metadata(key) {
        return this.#call('metadata', [key]);
    }

    /**
     * options: { scale (pixels per point), rotation (clockwise, by 90), dark, clip: { x, y,
     * w, h } in pixels }. Resolves to { width, height, pixels }, pixels opaque RGBA.
     */
    renderPage(page, options = {}, signal = null) {
        return this.#call('renderPage', [page, options], signal);
    }

    /** The page fitted into width by height pixels */
    renderThumbnail(page, width, height, dark = false, signal = null) {
        return this.#call('renderThumbnail', [page, width, height, dark], signal);
    }

    /** [{ title, page, y, depth }], depth first */
    outline() {
        return this.#call('outline');
    }

    /** Each page's label or null; null if the document has none */
    pageLabels() {
        return this.#call('pageLabels');
    }

    /** [{ x0, y0, x1, y1, page, y, uri }] */
    pageLinks(page) {
        return this.#call('pageLinks', [page]);
    }

    /** [{ rects, context, matchStart, matchLen }], with SEARCH_* flags */
    search(page, query, flags = 0, signal = null) {
        return this.#call('search', [page, query, flags], signal);
    }

    textAt(page, x, y) {
        return this.#call('textAt', [page, x, y]);
    }

    /** [ax, ay, bx, by] widened to whole characters, words or lines: mode 0, 1 or 2 */
    snapSelection(page, ax, ay, bx, by, mode) {
        return this.#call('snapSelection', [page, ax, ay, bx, by, mode]);
    }

    selectionRects(page, ax, ay, bx, by) {
        return this.#call('selectionRects', [page, ax, ay, bx, by]);
    }

    selectionText(page, ax, ay, bx, by) {
        return this.#call('selectionText', [page, ax, ay, bx, by]);
    }

    wordsFrom(page, y) {
        return this.#call('wordsFrom', [page, y]);
    }

    findNear(words, near) {
        return this.#call('findNear', [words, near]);
    }

    hasUnsavedChanges() {
        return this.#call('hasUnsavedChanges');
    }

    canSaveIncrementally() {
        return this.#call('canSaveIncrementally');
    }

    /** The PDF file as a Uint8Array; incremental appends the changes to the bytes opened */
    save(incremental) {
        return this.#call('save', [incremental]);
    }
}

function toError({ name, status, message }) {
    if (name === 'AbortError') return abortError();
    if (status) return new TrapezistError(status, message);
    const error = new Error(message);
    error.name = name;
    return error;
}

function abortError() {
    return new DOMException('Cancelled', 'AbortError');
}
