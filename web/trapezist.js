// Main-thread RPC client for the trapezist.wasm worker.
// Calls execute sequentially in arrival order; aborting a signal before a call starts
// drops it in the worker and rejects with AbortError.

import { TrapezistError } from './error.js';

export { TrapezistError };

/** Worker-backed Trapezist client. */
export class Trapezist {
    #worker;
    #nextId = 1;
    #pending = new Map();

    /** Spawns the worker and loads trapezist.wasm from sibling URLs by default. */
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
     * Opens a document from bytes (transferred to the worker).
     * @param {ArrayBuffer|Uint8Array} bytes
     * @param {string} name File name or MIME type used to detect format.
     * @param {object} [options] `{ password, em, publisherStyles, bookFont, maxStore }`.
     * @returns {Promise<TrapezistDocument>}
     */
    async open(bytes, name, options = {}) {
        const view = bytes instanceof Uint8Array ? bytes : new Uint8Array(bytes);
        const info = await this.call('open', [view, name, options], [view.buffer]);
        return new TrapezistDocument(this, info);
    }

    /** Invokes a Core method by name in the worker. */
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

/** Handle to a document open in the worker. */
export class TrapezistDocument {
    #tpz;
    #handle;

    constructor(tpz, info) {
        this.#tpz = tpz;
        this.#handle = info.handle;
        this.pageCount = info.pageCount;
        this.isPdf = info.isPdf;
        this.isReflowable = info.isReflowable;
        /** Float32Array of `[width, height]` pairs in points. */
        this.pageSizes = info.pageSizes;
    }

    /** Invokes a document-scoped Core method by name. */
    call(method, args = [], signal = null) {
        return this.#tpz.call(method, [this.#handle, ...args], [], signal);
    }

    /** Closes the document and releases its worker resources. */
    close() {
        return this.call('close');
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
