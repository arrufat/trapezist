package io.arrufat.trapezist.data

import android.content.Context
import android.graphics.Bitmap
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext
import java.io.File

/**
 * Pictures of signatures, transparent PNGs in the app's files, named for when they were
 * made: as src/gtk/signatures.zig keeps them
 */
class Signatures(context: Context) {
    private val dir = File(context.filesDir, "signatures")

    /** Newest first */
    suspend fun list(): List<File> = withContext(Dispatchers.IO) {
        dir.listFiles { file -> file.name.endsWith(".png") }.orEmpty().sortedByDescending { it.name.removeSuffix(".png").toLongOrNull() ?: 0 }
    }

    /** Null if it can't be written */
    suspend fun save(picture: Bitmap): File? = withContext(Dispatchers.IO) {
        dir.mkdirs()
        val file = File(dir, "${System.currentTimeMillis()}.png")
        val written = runCatching { file.outputStream().use { picture.compress(Bitmap.CompressFormat.PNG, 100, it) } }.getOrDefault(false)
        file.takeIf { written } ?: run {
            file.delete()
            null
        }
    }

    suspend fun delete(file: File) = withContext(Dispatchers.IO) { file.delete() }
}
