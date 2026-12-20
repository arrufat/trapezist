@file:OptIn(ExperimentalWasmJsInterop::class, ExperimentalWasmInterop::class, UnsafeWasmMemoryApi::class)

package io.arrufat.trapezist.web

import org.khronos.webgl.Uint8Array
import org.khronos.webgl.get
import org.khronos.webgl.set
import kotlin.wasm.ExperimentalWasmInterop
import kotlin.wasm.unsafe.UnsafeWasmMemoryApi
import kotlin.wasm.unsafe.withScopedMemoryAllocator

// Bytes between a JS Uint8Array and a Kotlin ByteArray. A ByteArray lives in the wasm GC
// heap, out of JS's reach, and kotlinx-browser's conversions cross into JS once a byte:
// some 100 ms each way for 20 MB in Firefox and Chrome. Instead the bytes go through a
// window of Kotlin's linear memory, which JS copies in or out of with one native set()
// a chunk, and which Kotlin reads or writes with plain wasm loads and stores: 7 to 15 ms.
//
// JS finds that memory in the glue Kotlin generates (importObject.intrinsics.memory as of
// Kotlin 2.5). Nothing promises it stays there, so it's checked once against a value
// written from Kotlin; if it isn't the same memory, the copies go a byte at a time.

/** How much linear memory a copy borrows at a time */
private const val Window = 1 shl 20

/** Kotlin's linear memory as a JS WebAssembly.Memory; null to copy a byte at a time */
private val memory: JsAny? by lazy {
    val found = generatedMemory() ?: return@lazy null
    val probe = 0x7A9E5157
    withScopedMemoryAllocator { allocator ->
        val at = allocator.allocate(4)
        at.storeInt(probe)
        found.takeIf { readInt(it, at.address.toInt()) == probe }
    }
}

/** [values] as a new Uint8Array */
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

/** [array]'s bytes as a new ByteArray */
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

/** [n] bytes at [address] in [memory] into [out] from [offset] */
private fun copyOut(memory: JsAny, address: Int, n: Int, out: Uint8Array, offset: Int) {
    js("out.set(new Uint8Array(memory.buffer, address, n), offset)")
}

/** [n] bytes of [array] from [offset] to [address] in [memory] */
private fun copyIn(memory: JsAny, array: Uint8Array, offset: Int, n: Int, address: Int) {
    js("new Uint8Array(memory.buffer, address, n).set(array.subarray(offset, offset + n))")
}
