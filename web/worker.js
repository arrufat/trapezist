// The module worker that owns trapezist.wasm, for trapezist.js. Calls run one at a time,
// in the order they came, each in a task of its own, so a cancel sent while others run
// reaches a call before it starts.
//
// Messages in: { id, method, args } for a Core method, { id, method: 'load', args: [url] }
// first, and { cancel: id }. Out: { id, result } or { id, error: { name, status, message } }.

import { Core } from './core.js';

let core = null;
const queue = [];
const cancelled = new Set();
// A task per call, unlike setTimeout's, which browsers delay once nested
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

/** Pixels and files go across without a copy */
function transferables(result) {
    if (result instanceof Uint8Array) return [result.buffer];
    if (result?.pixels) return [result.pixels.buffer];
    if (result?.pageSizes) return [result.pageSizes.buffer];
    if (result?.bytes instanceof Uint8Array) return [result.bytes.buffer];
    if (Array.isArray(result)) {
        const list = [];
        for (const item of result) {
            if (item instanceof Uint8Array) list.push(item.buffer);
            else if (item?.bytes instanceof Uint8Array) list.push(item.bytes.buffer);
        }
        return list;
    }
    return [];
}
