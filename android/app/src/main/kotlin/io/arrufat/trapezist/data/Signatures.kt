package io.arrufat.trapezist.data

import android.content.Context
import android.graphics.Bitmap
import android.util.AtomicFile
import java.io.File
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext

/** Transparent PNG signatures stored in app files, named by creation timestamp. */
class Signatures(context: Context) {
    private val dir = File(context.filesDir, "signatures")

    suspend fun list(): List<File> = withContext(Dispatchers.IO) {
        dir.listFiles { file -> file.name.endsWith(".png") }.orEmpty().sortedByDescending { it.name.removeSuffix(".png").toLongOrNull() ?: 0 }
    }

    suspend fun save(picture: Bitmap): File? = withContext(Dispatchers.IO) {
        dir.mkdirs()
        val file = File(dir, "${System.currentTimeMillis()}.png")
        val atomic = AtomicFile(file)
        val out = runCatching { atomic.startWrite() }.getOrNull() ?: return@withContext null
        try {
            if (picture.compress(Bitmap.CompressFormat.PNG, 100, out)) {
                atomic.finishWrite(out)
                file
            } else {
                atomic.failWrite(out)
                null
            }
        } catch (_: Exception) {
            atomic.failWrite(out)
            null
        }
    }

    suspend fun delete(file: File) = withContext(Dispatchers.IO) { file.delete() }
}
