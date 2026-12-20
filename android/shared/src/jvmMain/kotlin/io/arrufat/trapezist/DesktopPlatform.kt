package io.arrufat.trapezist

import androidx.compose.ui.graphics.ImageBitmap
import androidx.compose.ui.graphics.asSkiaBitmap
import androidx.compose.ui.graphics.toComposeImageBitmap
import io.arrufat.trapezist.core.CompareResult
import io.arrufat.trapezist.core.Copy
import io.arrufat.trapezist.core.Document
import io.arrufat.trapezist.core.FileCopy
import io.arrufat.trapezist.core.JniDocument
import io.arrufat.trapezist.core.JniDocuments
import io.arrufat.trapezist.core.Native
import io.arrufat.trapezist.core.Signature
import io.arrufat.trapezist.core.SplitMode
import io.arrufat.trapezist.data.JsonStore
import io.arrufat.trapezist.data.RecentList
import io.arrufat.trapezist.data.Recovery
import io.arrufat.trapezist.data.Settings
import io.arrufat.trapezist.data.StoreJson
import java.awt.Desktop
import java.awt.Toolkit
import java.awt.datatransfer.DataFlavor
import java.awt.datatransfer.StringSelection
import java.awt.datatransfer.Transferable
import java.awt.datatransfer.UnsupportedFlavorException
import java.io.ByteArrayInputStream
import java.io.File
import java.io.IOException
import javax.imageio.ImageIO
import java.net.URI
import java.nio.file.AtomicMoveNotSupportedException
import java.nio.file.Files
import java.nio.file.StandardCopyOption
import java.security.MessageDigest
import java.time.Instant
import java.time.ZoneId
import java.time.format.DateTimeFormatter
import java.time.format.FormatStyle
import kotlinx.coroutines.CoroutineDispatcher
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.withContext
import kotlinx.serialization.KSerializer
import kotlinx.serialization.builtins.nullable
import org.jetbrains.skia.EncodedImageFormat
import org.jetbrains.skia.Image

/** XDG directories on Linux for the Kotlin desktop build, separate from the GTK app's files */
object DesktopDirs {
    private val home = File(System.getProperty("user.home"))

    val data: File = File(System.getenv("XDG_DATA_HOME")?.takeIf { it.isNotBlank() } ?: "$home/.local/share", "trapezist-desktop")
    val config: File = File(System.getenv("XDG_CONFIG_HOME")?.takeIf { it.isNotBlank() } ?: "$home/.config", "trapezist-desktop")
    val cache: File = File(System.getenv("XDG_CACHE_HOME")?.takeIf { it.isNotBlank() } ?: "$home/.cache", "trapezist-desktop")
}

/**
 * Desktop JVM side: local file paths as places, JSON files under XDG folders, Skia images for
 * covers and signatures, AWT clipboard and xdg-open.
 */
class DesktopPlatform(
    dataDir: File = DesktopDirs.data,
    configDir: File = DesktopDirs.config,
    cacheDir: File = DesktopDirs.cache,
    private val onNotify: (String) -> Unit = ::notifySend,
) : Platform {
    override val io: CoroutineDispatcher = Dispatchers.IO

    override val backLeavesDocument = false

    override val savesByDownload = false

    override val documents: Documents = DesktopDocuments(File(dataDir, "open"))

    override val settings: JsonStore<Settings> =
        FileJsonStore(File(configDir, "settings.json"), Settings.serializer(), Settings())

    override val recentList: JsonStore<RecentList> =
        FileJsonStore(File(dataDir, "recents.json"), RecentList.serializer(), RecentList())

    override val recovery: JsonStore<Recovery?> =
        FileJsonStore(File(dataDir, "recovery.json"), Recovery.serializer().nullable, null)

    override fun keepGrant(place: Place) {}

    override fun releaseGrant(place: Place) {}

    private val covers = File(cacheDir, "covers")

    private fun coverFile(place: Place) = File(covers, digest(place.key) + ".webp")

    override suspend fun hasCover(place: Place): Boolean = withContext(io) { coverFile(place).isFile }

    override suspend fun cover(place: Place): ImageBitmap? = withContext(io) {
        val file = coverFile(place)
        if (!file.isFile) return@withContext null
        runCatching { Image.makeFromEncoded(file.readBytes()).toComposeImageBitmap() }.getOrNull()
    }

    override suspend fun saveCover(place: Place, cover: ImageBitmap) = withContext(io) {
        val bytes = encodeImage(cover, EncodedImageFormat.WEBP, 85) ?: return@withContext
        writeAtomically(coverFile(place), bytes)
    }

    override suspend fun deleteCover(place: Place) = withContext(io) {
        coverFile(place).delete()
        Unit
    }

    override val signatures: Signatures = DesktopSignatures(File(dataDir, "signatures"))

    override fun notify(message: String) = onNotify(message)

    override fun copyText(label: String, text: String) {
        val _ = runCatching {
            Toolkit.getDefaultToolkit().systemClipboard.setContents(StringSelection(text), null)
        }
    }

    override val copiesImages: Boolean = true

    override fun copyImageToClipboard(pngBytes: ByteArray): Boolean = runCatching {
        val image = ImageIO.read(ByteArrayInputStream(pngBytes)) ?: return false
        val selection = object : Transferable {
            override fun getTransferDataFlavors(): Array<DataFlavor> = arrayOf(DataFlavor.imageFlavor)
            override fun isDataFlavorSupported(flavor: DataFlavor): Boolean = flavor == DataFlavor.imageFlavor
            override fun getTransferData(flavor: DataFlavor): Any {
                if (!isDataFlavorSupported(flavor)) throw UnsupportedFlavorException(flavor)
                return image
            }
        }
        Toolkit.getDefaultToolkit().systemClipboard.setContents(selection, null)
        true
    }.getOrDefault(false)

    override fun shareText(text: String) {
        copyText("Trapezist", text)
        notify("Copied to clipboard")
    }

    override val sharesDocuments = false

    override suspend fun shareDocument(copy: Copy) = Unit

    override fun openUri(uri: String): Boolean = runCatching {
        if (Desktop.isDesktopSupported() && Desktop.getDesktop().isSupported(Desktop.Action.BROWSE)) {
            Desktop.getDesktop().browse(URI(uri))
        } else {
            ProcessBuilder("xdg-open", uri).start()
        }
        true
    }.getOrDefault(false)

    override fun formatDateTime(epochSeconds: Long): String =
        DATE_TIME_FORMATTER.format(Instant.ofEpochSecond(epochSeconds).atZone(ZoneId.systemDefault()))

    private companion object {
        val DATE_TIME_FORMATTER: DateTimeFormatter =
            DateTimeFormatter.ofLocalizedDateTime(FormatStyle.MEDIUM, FormatStyle.SHORT)

        @OptIn(ExperimentalStdlibApi::class)
        fun digest(text: String): String =
            MessageDigest.getInstance("SHA-256").digest(text.encodeToByteArray()).toHexString(endIndex = 16)

        fun notifySend(message: String) {
            val _ = runCatching {
                ProcessBuilder("notify-send", "--app-name=Trapezist", "Trapezist", message).start()
            }
        }
    }
}

private fun encodeImage(picture: ImageBitmap, format: EncodedImageFormat, quality: Int): ByteArray? {
    val image = Image.makeFromBitmap(picture.asSkiaBitmap())
    return try {
        image.encodeToData(format, quality)?.bytes
    } finally {
        image.close()
    }
}

internal fun writeAtomically(file: File, bytes: ByteArray) {
    file.parentFile?.mkdirs()
    val tmp = File.createTempFile(file.name, ".tmp", file.parentFile)
    try {
        tmp.writeBytes(bytes)
        moveReplacing(tmp, file)
    } catch (e: Exception) {
        tmp.delete()
        throw e
    }
}

private fun moveReplacing(from: File, to: File) {
    try {
        Files.move(from.toPath(), to.toPath(), StandardCopyOption.REPLACE_EXISTING, StandardCopyOption.ATOMIC_MOVE)
    } catch (_: AtomicMoveNotSupportedException) {
        Files.move(from.toPath(), to.toPath(), StandardCopyOption.REPLACE_EXISTING)
    }
}

/** Local files, copied into [copies] for MuPDF to open and checkpoint independently */
private class DesktopDocuments(private val copies: File) : Documents {
    override suspend fun setAnnotAuthor(name: String?) = Native.setAnnotAuthor(name)

    override suspend fun fetch(place: Place): Copy = withContext(Dispatchers.IO) {
        val source = File(place.key)
        if (!source.isFile || !source.canRead()) throw NoAccessException("Can't read ${place.key}")
        val name = source.name
        val extension = name.substringAfterLast('.', "pdf").lowercase().filter { it in 'a'..'z' || it in '0'..'9' }.ifEmpty { "pdf" }
        copies.mkdirs()
        val copy = File.createTempFile("doc", ".$extension", copies)
        try {
            source.inputStream().use { from -> copy.outputStream().use { to -> from.copyTo(to) } }
        } catch (e: Exception) {
            copy.delete()
            throw e
        }
        FileCopy(copy, name.substringBeforeLast('.').ifBlank { name })
    }

    override suspend fun stamp(place: Place): Stamp = withContext(Dispatchers.IO) {
        val file = File(place.key)
        if (file.isFile) Stamp(file.length(), file.lastModified()) else Stamp(null, null)
    }

    override suspend fun canWrite(place: Place): Boolean = withContext(Dispatchers.IO) {
        val file = File(place.key)
        if (file.exists()) file.canWrite() else file.parentFile?.canWrite() == true
    }

    override suspend fun write(copy: Copy, place: Place) = withContext(Dispatchers.IO) {
        val source = (copy as FileCopy).file
        val target = File(place.key)
        val parent = target.parentFile ?: throw IOException("No parent directory for ${target.path}")
        parent.mkdirs()
        val tmp = File.createTempFile(".tpz-save", ".tmp", parent)
        try {
            source.inputStream().use { from -> tmp.outputStream().use { to -> from.copyTo(to) } }
            moveReplacing(tmp, target)
        } catch (e: Exception) {
            tmp.delete()
            throw IOException(e.message, e)
        }
    }

    override suspend fun writeAsCopy(copy: Copy, place: Place): Copy {
        write(copy, place)
        val name = File(place.key).name
        return FileCopy((copy as FileCopy).file, name.substringBeforeLast('.').ifBlank { name })
    }

    override suspend fun discard(place: Place) = withContext(Dispatchers.IO) {
        val file = File(place.key)
        if (file.isFile && file.length() == 0L) file.delete()
        Unit
    }

    override suspend fun open(copy: Copy, password: String?, options: Document.Options): Document =
        JniDocument.open(copy as FileCopy, password, options)

    override suspend fun copyOf(key: String, name: String): Copy? = withContext(Dispatchers.IO) {
        val file = File(key)
        FileCopy(file, name).takeIf { file.parentFile == copies && file.isFile }?.apply { kept = true }
    }

    override suspend fun sweepCopies(keep: String?) = withContext(Dispatchers.IO) {
        val started = ProcessHandle.current().info().startInstant().map { it.toEpochMilli() }.orElse(System.currentTimeMillis())
        val kept = keep?.let(::File)
        copies.listFiles()?.forEach { if (it.lastModified() < started && it != kept) it.delete() }
        Unit
    }

    override val maxStore: Long = 256L * 1024L * 1024L

    override val appVersion: String get() = JniDocuments.appVersion
    override val ocrAvailable: Boolean get() = JniDocuments.ocrAvailable
    override suspend fun ocrLanguages(): List<String> = JniDocuments.ocrLanguages()
    override val signingAvailable: Boolean get() = JniDocuments.signingAvailable
    override val recolorAvailable: Boolean get() = JniDocuments.recolorAvailable

    override suspend fun mergePdfs(copies: List<Copy>, passwords: List<String?>): Copy =
        JniDocuments.mergePdfs(this.copies, copies, passwords)

    override suspend fun splitPdf(copy: Copy, password: String?, mode: SplitMode): List<Pair<String, Copy>> =
        JniDocuments.splitPdf(this.copies, copy, password, mode)

    override suspend fun compareAnalyze(oldCopy: Copy, oldPassword: String?, newCopy: Copy, newPassword: String?): CompareResult =
        JniDocuments.compareAnalyze(oldCopy, oldPassword, newCopy, newPassword)

    override suspend fun compareReport(oldCopy: Copy, oldPassword: String?, newCopy: Copy, newPassword: String?): Copy =
        JniDocuments.compareReport(this.copies, oldCopy, oldPassword, newCopy, newPassword)

    override suspend fun signPdf(copy: Copy, password: String?, certBytes: ByteArray, certPassword: String, reason: String?, location: String?): Copy =
        JniDocuments.signPdf(this.copies, copy, password, certBytes, certPassword, reason, location)

    override suspend fun removeLatestSignature(copy: Copy, password: String?): Copy =
        JniDocuments.removeLatestSignature(this.copies, copy, password)
}

/** Transparent PNGs in [dir], named for when they were drawn */
private class DesktopSignatures(private val dir: File) : Signatures {
    override suspend fun list(): List<Signature> = withContext(Dispatchers.IO) {
        dir.listFiles { file -> file.name.endsWith(".png") }.orEmpty()
            .sortedByDescending { it.name.removeSuffix(".png").toLongOrNull() ?: 0 }
            .map { Signature(it.path) }
    }

    override suspend fun save(picture: ImageBitmap): Signature? = withContext(Dispatchers.IO) {
        val png = encodeImage(picture, EncodedImageFormat.PNG, 100) ?: return@withContext null
        val file = File(dir, "${System.currentTimeMillis()}.png")
        val ok = runCatching { writeAtomically(file, png) }.isSuccess
        if (ok) Signature(file.path) else null
    }

    override suspend fun delete(signature: Signature) = withContext(Dispatchers.IO) {
        File(signature.key).delete()
        Unit
    }

    override suspend fun picture(signature: Signature): ImageBitmap? = withContext(Dispatchers.IO) {
        val file = File(signature.key)
        if (!file.isFile) return@withContext null
        runCatching { Image.makeFromEncoded(file.readBytes()).toComposeImageBitmap() }.getOrNull()
    }
}

/** A JSON file kept in sync with a [MutableStateFlow], written atomically */
private class FileJsonStore<T>(
    private val file: File,
    private val serializer: KSerializer<T>,
    default: T,
) : JsonStore<T> {
    private val mutex = Mutex()
    private val state = MutableStateFlow(
        runCatching {
            if (file.isFile) StoreJson.decodeFromString(serializer, file.readText()) else default
        }.getOrDefault(default),
    )

    override val data: Flow<T> = state

    override suspend fun update(transform: (T) -> T) = mutex.withLock {
        val value = transform(state.value)
        state.value = value
        withContext(Dispatchers.IO) {
            writeAtomically(file, StoreJson.encodeToString(serializer, value).encodeToByteArray())
        }
    }
}
