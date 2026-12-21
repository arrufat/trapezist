// Minimal wasi_snapshot_preview1 implementation for trapezist.wasm with in-memory documents:
// clocks, CSPRNG, and console stdout/stderr; filesystem calls fail with ENOSYS.

const ESUCCESS = 0;
const EBADF = 8;
const ENOSYS = 52;

/** WASI host imports bound to a WebAssembly.Memory instance. */
export class Wasi {
    /** Set after WebAssembly.instantiate before calling _initialize(). */
    memory = null;
    #decoders = { 1: new TextDecoder(), 2: new TextDecoder() };

    #view() {
        return new DataView(this.memory.buffer);
    }

    /** Returns the import object for WebAssembly.instantiate. */
    imports() {
        const wasi = {
            args_sizes_get: (argc, size) => this.#zeroes(argc, size),
            args_get: () => ESUCCESS,
            environ_sizes_get: (count, size) => this.#zeroes(count, size),
            environ_get: () => ESUCCESS,
            clock_res_get: (id, out) => {
                this.#view().setBigUint64(out, 1000n, true);
                return ESUCCESS;
            },
            clock_time_get: (id, precision, out) => {
                const ns = id === 0 ? BigInt(Date.now()) * 1000000n : BigInt(Math.round(performance.now() * 1e6));
                this.#view().setBigUint64(out, ns, true);
                return ESUCCESS;
            },
            random_get: (ptr, len) => {
                // crypto.getRandomValues caps requests at 64 KiB.
                for (let off = 0; off < len; off += 65536) {
                    const end = Math.min(len, off + 65536);
                    crypto.getRandomValues(new Uint8Array(this.memory.buffer, ptr + off, end - off));
                }
                return ESUCCESS;
            },
            fd_write: (fd, iovs, count, written) => {
                if (fd !== 1 && fd !== 2) return EBADF;
                const view = this.#view();
                let text = '';
                let total = 0;
                const dec = this.#decoders[fd];
                try {
                    for (let i = 0; i < count; i++) {
                        const ptr = view.getUint32(iovs + i * 8, true);
                        const len = view.getUint32(iovs + i * 8 + 4, true);
                        text += dec.decode(new Uint8Array(this.memory.buffer, ptr, len), { stream: i + 1 < count });
                        total += len;
                    }
                    if (total > 0) (fd === 1 ? console.log : console.warn)(text.replace(/\n$/, ''));
                } catch (e) {
                    this.#decoders[fd] = new TextDecoder();
                    throw e;
                }
                view.setUint32(written, total, true);
                return ESUCCESS;
            },
            // No preopened directories: libc stops probing on the first EBADF.
            fd_prestat_get: () => EBADF,
            proc_exit: (code) => {
                throw new Error(`trapezist.wasm exited with ${code}`);
            },
        };
        return {
            wasi_snapshot_preview1: new Proxy(wasi, {
                get: (target, name) => target[name] ?? (() => ENOSYS),
            }),
        };
    }

    #zeroes(a, b) {
        const view = this.#view();
        view.setUint32(a, 0, true);
        view.setUint32(b, 0, true);
        return ESUCCESS;
    }
}
