package io.arrufat.trapezist

import androidx.compose.ui.graphics.ImageBitmap
import androidx.compose.ui.graphics.asSkiaBitmap
import androidx.compose.ui.graphics.toComposeImageBitmap
import io.arrufat.trapezist.core.Copy
import io.arrufat.trapezist.core.FileCopy
import io.arrufat.trapezist.core.JniDocuments
import io.arrufat.trapezist.data.JsonStore
import io.arrufat.trapezist.data.RecentList
import io.arrufat.trapezist.data.Recovery
import io.arrufat.trapezist.data.Settings
import io.arrufat.trapezist.data.StoreJson
import io.arrufat.trapezist.resources.Res
import io.arrufat.trapezist.resources.copied_to_clipboard
import java.awt.Desktop
import java.awt.Toolkit
import java.awt.datatransfer.DataFlavor
import java.awt.datatransfer.StringSelection
import java.awt.datatransfer.Transferable
import java.awt.datatransfer.UnsupportedFlavorException
import java.io.ByteArrayInputStream
import java.io.File
import java.io.IOException
import java.net.URI
import java.nio.file.AtomicMoveNotSupportedException
import java.nio.file.Files
import java.nio.file.StandardCopyOption
import java.time.Instant
import java.time.ZoneId
import java.time.format.DateTimeFormatter
import java.time.format.FormatStyle
import javax.imageio.ImageIO
import kotlinx.coroutines.CoroutineDispatcher
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.withContext
import kotlinx.coroutines.runBlocking
import org.jetbrains.compose.resources.getString
import kotlinx.serialization.KSerializer
import kotlinx.serialization.builtins.nullable
import org.jetbrains.skia.EncodedImageFormat
import org.jetbrains.skia.Image

/** XDG base directories for the JVM desktop build. */
object DesktopDirs {
    private val home = File(System.getProperty("user.home"))

    val data: File = File(System.getenv("XDG_DATA_HOME")?.takeIf { it.isNotBlank() } ?: "$home/.local/share", "trapezist-desktop")
    val config: File = File(System.getenv("XDG_CONFIG_HOME")?.takeIf { it.isNotBlank() } ?: "$home/.config", "trapezist-desktop")
    val cache: File = File(System.getenv("XDG_CACHE_HOME")?.takeIf { it.isNotBlank() } ?: "$home/.cache", "trapezist-desktop")
}

/** Desktop JVM [Platform] implementation backed by local files, XDG JSON stores, Skia, and AWT. */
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

    override suspend fun displayName(place: Place): String = File(place.key).name.ifBlank { place.key }

    override fun keepGrant(place: Place) {}

    override fun releaseGrant(place: Place) {}

    private val covers = FileCovers(
        dir = File(cacheDir, "covers"),
        decode = ::decodeSkiaImage,
        encode = { file, cover ->
            encodeImage(cover, EncodedImageFormat.WEBP, 85)?.let { writeAtomically(file, it) }
        },
    )

    override suspend fun hasCover(place: Place): Boolean = covers.has(place)

    override suspend fun cover(place: Place): ImageBitmap? = covers.get(place)

    override suspend fun saveCover(place: Place, cover: ImageBitmap) = covers.save(place, cover)

    override suspend fun deleteCover(place: Place) = covers.delete(place)

    override val signatures: Signatures = FileSignatures(
        dir = File(dataDir, "signatures"),
        decode = ::decodeSkiaImage,
        writePng = { file, picture ->
            val png = encodeImage(picture, EncodedImageFormat.PNG, 100) ?: return@FileSignatures false
            writeAtomically(file, png)
            true
        },
    )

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
        notify(runBlocking { getString(Res.string.copied_to_clipboard) })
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

        fun notifySend(message: String) {
            val _ = runCatching {
                ProcessBuilder("notify-send", "--app-name=Trapezist", "Trapezist", message).start()
            }
        }
    }
}

private fun decodeSkiaImage(file: File): ImageBitmap? =
    runCatching { Image.makeFromEncoded(file.readBytes()).toComposeImageBitmap() }.getOrNull()

private fun encodeImage(picture: ImageBitmap, format: EncodedImageFormat, quality: Int): ByteArray? {
    val image = Image.makeFromBitmap(picture.asSkiaBitmap())
    return try {
        image.encodeToData(format, quality)?.bytes
    } finally {
        image.close()
    }
}

internal fun writeAtomically(file: File, bytes: ByteArray) = replaceFile(file, file.name) { it.writeBytes(bytes) }

/** Replaces [file] with what [fill] writes to a temporary file beside it, named from [prefix]. */
private inline fun replaceFile(file: File, prefix: String, fill: (File) -> Unit) {
    file.parentFile?.mkdirs()
    val tmp = File.createTempFile(prefix, ".tmp", file.parentFile)
    try {
        fill(tmp)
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

private class DesktopDocuments(copies: File) : JniDocuments(copies) {
    override suspend fun fetch(place: Place): Copy = withContext(Dispatchers.IO) {
        val source = File(place.key)
        if (!source.isFile || !source.canRead()) throw NoAccessException("Can't read ${place.key}")
        copyStreamToTemp(copies, source.name) { source.inputStream() }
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
        if (target.parentFile == null) throw IOException("No parent directory for ${target.path}")
        try {
            replaceFile(target, ".tpz-save") { tmp ->
                source.inputStream().use { from -> tmp.outputStream().use { to -> from.copyTo(to) } }
            }
        } catch (e: Exception) {
            throw IOException(e.message, e)
        }
    }

    override suspend fun writeAsCopy(copy: Copy, place: Place): Copy {
        write(copy, place)
        return FileCopy((copy as FileCopy).file, fileStem(File(place.key).name))
    }

    override suspend fun discard(place: Place) = withContext(Dispatchers.IO) {
        val file = File(place.key)
        if (file.isFile && file.length() == 0L) file.delete()
        Unit
    }

    override suspend fun sweepCopies(keep: String?) = withContext(Dispatchers.IO) {
        val started = ProcessHandle.current().info().startInstant().map { it.toEpochMilli() }.orElse(System.currentTimeMillis())
        sweepOlderFiles(copies, started, keep)
    }

    override val maxStore: Long = 256L * 1024L * 1024L
}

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
