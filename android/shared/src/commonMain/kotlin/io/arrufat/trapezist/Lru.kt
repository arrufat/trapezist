package io.arrufat.trapezist

/**
 * Main-thread bounded LRU cache evicting least-recently-used entries when total weight exceeds [budget].
 */
class Lru<K, V : Any>(private val budget: Int, private val sizeOf: (V) -> Int = { 1 }) {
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
