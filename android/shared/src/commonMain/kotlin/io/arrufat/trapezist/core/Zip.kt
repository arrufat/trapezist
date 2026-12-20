package io.arrufat.trapezist.core

/**
 * Pure-Kotlin stored-entries PKZIP writer for multi-page PNG/SVG exports and multi-file
 * split archives across Android, Desktop JVM, and Web WasmJs.
 */
object Zip {
    private val crcTable = IntArray(256) { i ->
        var c = i
        repeat(8) { c = if (c and 1 != 0) (c ushr 1) xor 0xEDB88320.toInt() else c ushr 1 }
        c
    }

    fun crc32(data: ByteArray): Int {
        var crc = 0xFFFFFFFF.toInt()
        for (b in data) crc = crcTable[(crc xor (b.toInt() and 0xFF)) and 0xFF] xor (crc ushr 8)
        return crc xor 0xFFFFFFFF.toInt()
    }

    /** Packs [entries] (`name to bytes`) as an uncompressed UTF-8 PKZIP archive */
    fun write(entries: List<Pair<String, ByteArray>>): ByteArray {
        val names = entries.map { it.first.encodeToByteArray() }
        val crcs = entries.map { crc32(it.second) }
        val offsets = IntArray(entries.size)

        var localTotal = 0
        var cdTotal = 0
        for (i in entries.indices) {
            offsets[i] = localTotal
            localTotal += 30 + names[i].size + entries[i].second.size
            cdTotal += 46 + names[i].size
        }

        val out = ByteArray(localTotal + cdTotal + 22)
        var pos = 0

        fun u16(v: Int) {
            out[pos++] = (v and 0xFF).toByte()
            out[pos++] = ((v ushr 8) and 0xFF).toByte()
        }

        fun u32(v: Int) {
            out[pos++] = (v and 0xFF).toByte()
            out[pos++] = ((v ushr 8) and 0xFF).toByte()
            out[pos++] = ((v ushr 16) and 0xFF).toByte()
            out[pos++] = ((v ushr 24) and 0xFF).toByte()
        }

        fun put(bytes: ByteArray) {
            bytes.copyInto(out, pos)
            pos += bytes.size
        }

        // Local file headers + data
        for (i in entries.indices) {
            val name = names[i]
            val data = entries[i].second
            u32(0x04034B50)
            u16(20) // version needed
            u16(0x0800) // UTF-8 filename flag
            u16(0) // compression: STORE
            u16(0) // mod time
            u16(0) // mod date
            u32(crcs[i])
            u32(data.size)
            u32(data.size)
            u16(name.size)
            u16(0) // extra len
            put(name)
            put(data)
        }

        // Central directory headers
        for (i in entries.indices) {
            val name = names[i]
            val data = entries[i].second
            u32(0x02014B50)
            u16(20) // version made by
            u16(20) // version needed
            u16(0x0800) // UTF-8 filename flag
            u16(0) // compression: STORE
            u16(0) // mod time
            u16(0) // mod date
            u32(crcs[i])
            u32(data.size)
            u32(data.size)
            u16(name.size)
            u16(0) // extra len
            u16(0) // comment len
            u16(0) // disk start
            u16(0) // internal attrs
            u32(0) // external attrs
            u32(offsets[i])
            put(name)
        }

        // End of central directory record
        u32(0x06054B50)
        u16(0) // disk number
        u16(0) // disk with cd
        u16(entries.size)
        u16(entries.size)
        u32(cdTotal)
        u32(localTotal)
        u16(0) // comment len

        return out
    }
}
