package io.arrufat.trapezist

/**
 * Keeps the values most recently used, up to [budget] as [sizeOf] measures them. For the
 * main thread only.
 */
class Lru<K, V : Any>(private val budget: Int, private val sizeOf: (V) -> Int = { 1 }) {
    // In order of use, least recent first
    private val entries = LinkedHashMap<K, V>()
    private var size = 0

    operator fun get(key: K): V? {
        val value = entries.remove(key) ?: return null
        entries[key] = value
        return value
    }

    fun put(key: K, value: V) {
        entries.remove(key)?.let { size -= sizeOf(it) }
        entries[key] = value
        size += sizeOf(value)
        while (size > budget && entries.isNotEmpty()) {
            val eldest = entries.keys.first()
            size -= sizeOf(entries.remove(eldest)!!)
        }
    }

    fun remove(key: K) {
        entries.remove(key)?.let { size -= sizeOf(it) }
    }

    fun clear() {
        entries.clear()
        size = 0
    }
}
