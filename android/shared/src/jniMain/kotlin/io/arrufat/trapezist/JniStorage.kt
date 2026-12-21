package io.arrufat.trapezist

import androidx.compose.ui.graphics.ImageBitmap
import io.arrufat.trapezist.core.FileCopy
import io.arrufat.trapezist.core.Signature
import java.io.File
import java.io.InputStream
import java.security.MessageDigest
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext

/** First 16 bytes of SHA-256 of [text] encoded as lowercase hex. */
@OptIn(ExperimentalStdlibApi::class)
internal fun storageDigest(text: String): String =
    MessageDigest.getInstance("SHA-256").digest(text.encodeToByteArray()).toHexString(endIndex = 16)

/** File stem without extension, falling back to [name] when blank. */
internal fun fileStem(name: String): String = name.substringBeforeLast('.').ifBlank { name }

/** Alphanumeric lowercase extension of [name], defaulting to `"pdf"`. */
internal fun safeExtension(name: String): String =
    name.substringAfterLast('.', "pdf").lowercase().filter { it in 'a'..'z' || it in '0'..'9' }.ifEmpty { "pdf" }

/**
 * Copies [openInput] into a new temporary file inside [copies], preserving [name]'s extension
 * so MuPDF recognizes the format. Deletes the temp file if copying fails.
 */
internal inline fun copyStreamToTemp(copies: File, name: String, openInput: () -> InputStream): FileCopy {
    val extension = safeExtension(name)
    copies.mkdirs()
    val file = File.createTempFile("doc", ".$extension", copies)
    try {
        openInput().use { from -> file.outputStream().use { to -> from.copyTo(to) } }
    } catch (e: Exception) {
        file.delete()
        throw e
    }
    return FileCopy(file, fileStem(name))
}

/** Deletes files in [dir] modified before [startedMillis], excluding [keep]. */
internal fun sweepOlderFiles(dir: File, startedMillis: Long, keep: String?) {
    val kept = keep?.let(::File)
    dir.listFiles()?.forEach { if (it.lastModified() < startedMillis && it != kept) it.delete() }
}

/** Disk-backed WebP cover thumbnail storage keyed by [Place]. */
internal class FileCovers(
    private val dir: File,
    private val decode: (File) -> ImageBitmap?,
    private val encode: (File, ImageBitmap) -> Unit,
) {
    private fun fileFor(place: Place) = File(dir, storageDigest(place.key) + ".webp")

    suspend fun has(place: Place): Boolean = withContext(Dispatchers.IO) { fileFor(place).isFile }

    suspend fun get(place: Place): ImageBitmap? = withContext(Dispatchers.IO) {
        val file = fileFor(place)
        if (!file.isFile) null else decode(file)
    }

    suspend fun save(place: Place, cover: ImageBitmap) = withContext(Dispatchers.IO) {
        dir.mkdirs()
        encode(fileFor(place), cover)
    }

    suspend fun delete(place: Place) = withContext(Dispatchers.IO) {
        fileFor(place).delete()
        Unit
    }
}

/** Disk-backed PNG signature storage in [dir], ordered newest first by timestamp filename. */
internal class FileSignatures(
    private val dir: File,
    private val decode: (File) -> ImageBitmap?,
    private val writePng: (File, ImageBitmap) -> Boolean,
) : Signatures {
    override suspend fun list(): List<Signature> = withContext(Dispatchers.IO) {
        dir.listFiles { file -> file.name.endsWith(".png") }.orEmpty()
            .sortedByDescending { it.name.removeSuffix(".png").toLongOrNull() ?: 0 }
            .map { Signature(it.path) }
    }

    override suspend fun save(picture: ImageBitmap): Signature? = withContext(Dispatchers.IO) {
        dir.mkdirs()
        val file = File(dir, "${System.currentTimeMillis()}.png")
        val ok = runCatching { writePng(file, picture) }.getOrDefault(false)
        if (ok) Signature(file.path) else null
    }

    override suspend fun delete(signature: Signature) = withContext(Dispatchers.IO) {
        File(signature.key).delete()
        Unit
    }

    override suspend fun picture(signature: Signature): ImageBitmap? = withContext(Dispatchers.IO) {
        val file = File(signature.key)
        if (!file.isFile) null else decode(file)
    }
}
