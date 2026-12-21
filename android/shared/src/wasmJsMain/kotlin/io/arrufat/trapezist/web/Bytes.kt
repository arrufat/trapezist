@file:OptIn(ExperimentalWasmJsInterop::class, ExperimentalWasmInterop::class, UnsafeWasmMemoryApi::class)

package io.arrufat.trapezist.web

import kotlin.wasm.ExperimentalWasmInterop
import kotlin.wasm.unsafe.UnsafeWasmMemoryApi
import kotlin.wasm.unsafe.withScopedMemoryAllocator
import org.khronos.webgl.Uint8Array
import org.khronos.webgl.get
import org.khronos.webgl.set

// Transfers byte arrays through a 1 MiB window in Kotlin/Wasm linear memory (verified via a probe
// word against importObject.intrinsics.memory) to avoid per-byte JS interop calls; falls back to
// element-by-element copying if the runtime memory handle is unavailable.

private const val Window = 1 shl 20

private val memory: JsAny? by lazy {
    val found = generatedMemory() ?: return@lazy null
    val probe = 0x7A9E5157
    withScopedMemoryAllocator { allocator ->
        val at = allocator.allocate(4)
        at.storeInt(probe)
        found.takeIf { readInt(it, at.address.toInt()) == probe }
    }
}

internal fun bytes(values: ByteArray): Uint8Array {
    val out = Uint8Array(values.size)
    val memory = memory ?: return out.also { for (i in values.indices) it[i] = values[i] }
    if (values.isEmpty()) return out
    withScopedMemoryAllocator { allocator ->
        val window = allocator.allocate(minOf(values.size, Window))
        var offset = 0
        while (offset < values.size) {
            val n = minOf(Window, values.size - offset)
            for (i in 0 until n) (window + i).storeByte(values[offset + i])
            copyOut(memory, window.address.toInt(), n, out, offset)
            offset += n
        }
    }
    return out
}

internal fun byteArrayOf(array: Uint8Array): ByteArray {
    val out = ByteArray(array.length)
    val memory = memory ?: return out.also { for (i in out.indices) it[i] = array[i] }
    if (out.isEmpty()) return out
    withScopedMemoryAllocator { allocator ->
        val window = allocator.allocate(minOf(out.size, Window))
        var offset = 0
        while (offset < out.size) {
            val n = minOf(Window, out.size - offset)
            copyIn(memory, array, offset, n, window.address.toInt())
            for (i in 0 until n) out[offset + i] = (window + i).loadByte()
            offset += n
        }
    }
    return out
}

private fun generatedMemory(): JsAny? =
    js("(typeof importObject === 'object' && importObject?.intrinsics?.memory instanceof WebAssembly.Memory) ? importObject.intrinsics.memory : null")

private fun readInt(memory: JsAny, address: Int): Int = js("new DataView(memory.buffer).getInt32(address, true)")

private fun copyOut(memory: JsAny, address: Int, n: Int, out: Uint8Array, offset: Int) {
    js("out.set(new Uint8Array(memory.buffer, address, n), offset)")
}

private fun copyIn(memory: JsAny, array: Uint8Array, offset: Int, n: Int, address: Int) {
    js("new Uint8Array(memory.buffer, address, n).set(array.subarray(offset, offset + n))")
}
