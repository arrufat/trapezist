// Module worker hosting trapezist.wasm for trapezist.js.
// Protocol:
//   in:  { id, method, args } | { cancel: id }  ('load' with [wasmUrl] must be sent first)
//   out: { id, result } | { id, error: { name, status, message } }

import { Core } from './core.js';

let core = null;
const queue = [];
const cancelled = new Set();
// MessageChannel schedules one macrotask per call without browser setTimeout throttling.
const tick = new MessageChannel();
let scheduled = false;

self.onmessage = ({ data }) => {
    if ('cancel' in data) {
        cancelled.add(data.cancel);
        return;
    }
    queue.push(data);
    schedule();
};

tick.port1.onmessage = async () => {
    scheduled = false;
    const call = queue.shift();
    if (!call) return;
    if (cancelled.delete(call.id)) {
        self.postMessage({ id: call.id, error: { name: 'AbortError', message: 'Cancelled' } });
    } else {
        await run(call);
    }
    if (queue.length) schedule();
};

function schedule() {
    if (scheduled) return;
    scheduled = true;
    tick.port2.postMessage(null);
}

async function run({ id, method, args }) {
    try {
        let result;
        if (method === 'load') {
            const response = await fetch(args[0]);
            if (!response.ok) throw new Error(`Couldn't fetch ${args[0]}: ${response.status}`);
            core = await Core.load(await response.arrayBuffer());
            result = core.version();
        } else {
            if (!core) throw new Error('trapezist.wasm is not loaded');
            if (typeof core[method] !== 'function') throw new Error(`No method ${method}`);
            result = core[method](...args);
        }
        self.postMessage({ id, result }, transferables(result));
    } catch (e) {
        self.postMessage({ id, error: { name: e.name, status: e.status, message: e.message } });
    }
}

/** Collects ArrayBuffers to transfer zero-copy back to the main thread. */
function transferables(result) {
    if (ArrayBuffer.isView(result)) return [result.buffer];
    if (ArrayBuffer.isView(result?.pixels)) return [result.pixels.buffer];
    if (ArrayBuffer.isView(result?.pageSizes)) return [result.pageSizes.buffer];
    if (ArrayBuffer.isView(result?.bytes)) return [result.bytes.buffer];
    return [];
}
