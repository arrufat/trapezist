package io.arrufat.trapezist

import android.app.Activity
import android.app.ActivityManager
import android.content.ActivityNotFoundException
import android.content.ClipData
import android.content.ClipboardManager
import android.content.Context
import android.content.Intent
import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.graphics.ImageDecoder
import android.net.Uri
import android.os.Process
import android.os.SystemClock
import android.provider.DocumentsContract
import android.provider.OpenableColumns
import android.text.format.DateUtils
import android.util.AtomicFile
import android.webkit.MimeTypeMap
import android.widget.Toast
import androidx.activity.compose.LocalActivity
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.PickVisualMediaRequest
import androidx.activity.result.contract.ActivityResultContract
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.foundation.layout.WindowInsets
import androidx.compose.foundation.layout.navigationBarsIgnoringVisibility
import androidx.compose.foundation.layout.statusBarsIgnoringVisibility
import androidx.compose.material3.ColorScheme
import androidx.compose.material3.dynamicDarkColorScheme
import androidx.compose.material3.dynamicLightColorScheme
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.rememberUpdatedState
import androidx.compose.ui.graphics.ImageBitmap
import androidx.compose.ui.graphics.asAndroidBitmap
import androidx.compose.ui.graphics.asImageBitmap
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalView
import androidx.compose.ui.window.DialogProperties
import androidx.core.content.FileProvider
import androidx.core.net.toUri
import androidx.core.view.WindowCompat
import androidx.core.view.WindowInsetsCompat
import androidx.core.view.WindowInsetsControllerCompat
import io.arrufat.trapezist.core.CompareResult
import io.arrufat.trapezist.core.Copy
import io.arrufat.trapezist.core.Native
import io.arrufat.trapezist.core.Document
import io.arrufat.trapezist.core.FileCopy
import io.arrufat.trapezist.core.JniDocument
import io.arrufat.trapezist.core.JniDocuments
import io.arrufat.trapezist.core.Signature
import io.arrufat.trapezist.core.SplitMode
import io.arrufat.trapezist.core.BytePicture
import io.arrufat.trapezist.core.Picture
import io.arrufat.trapezist.data.DataStoreJson
import io.arrufat.trapezist.data.JsonStore
import io.arrufat.trapezist.data.LegacyRecoveryMigration
import io.arrufat.trapezist.data.LegacySettingsMigration
import io.arrufat.trapezist.data.RecentList
import io.arrufat.trapezist.data.Recovery
import io.arrufat.trapezist.data.Settings
import io.arrufat.trapezist.data.Source
import java.io.File
import java.io.IOException
import java.io.OutputStream
import java.security.MessageDigest
import kotlinx.coroutines.CoroutineDispatcher
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import kotlinx.serialization.builtins.nullable

/** Android's side: content URIs, the app's files, DataStore, toasts and intents */
class AndroidPlatform private constructor(private val context: Context) : Platform {
    override val io: CoroutineDispatcher = Dispatchers.IO

    override val backLeavesDocument = true

    override val savesByDownload = false

    override val documents: Documents = AndroidDocuments(context)

    override val settings: JsonStore<Settings> =
        DataStoreJson(context, "settings", Settings.serializer(), Settings(), listOf(LegacySettingsMigration(context)))

    override val recentList: JsonStore<RecentList> = DataStoreJson(context, "recents", RecentList.serializer(), RecentList())

    override val recovery: JsonStore<Recovery?> =
        DataStoreJson(context, "recovery", Recovery.serializer().nullable, null, listOf(LegacyRecoveryMigration(context)))

    override fun keepGrant(place: Place) {
        val uri = place.key.toUri()
        for (flags in intArrayOf(READ or WRITE, READ)) {
            try {
                context.contentResolver.takePersistableUriPermission(uri, flags)
                return
            } catch (_: SecurityException) {
            }
        }
    }

    override fun releaseGrant(place: Place) {
        val uri = place.key.toUri()
        val kept = context.contentResolver.persistedUriPermissions.firstOrNull { it.uri == uri } ?: return
        val flags = (if (kept.isReadPermission) READ else 0) or (if (kept.isWritePermission) WRITE else 0)
        try {
            context.contentResolver.releasePersistableUriPermission(uri, flags)
        } catch (_: SecurityException) {
        }
    }

    private val covers = File(context.filesDir, "covers")

    private fun coverFile(place: Place) = File(covers, digest(place.key) + ".webp")

    override suspend fun hasCover(place: Place): Boolean = withContext(io) { coverFile(place).exists() }

    override suspend fun cover(place: Place): ImageBitmap? = withContext(io) {
        BitmapFactory.decodeFile(coverFile(place).path)?.asImageBitmap()
    }

    override suspend fun saveCover(place: Place, cover: ImageBitmap) = withContext(io) {
        covers.mkdirs()
        writeAtomically(coverFile(place)) { cover.asAndroidBitmap().compress(Bitmap.CompressFormat.WEBP_LOSSY, 85, it) }
        Unit
    }

    override suspend fun deleteCover(place: Place) = withContext(io) {
        coverFile(place).delete()
        Unit
    }

    override val signatures: Signatures = FileSignatures(File(context.filesDir, "signatures"))

    override fun notify(message: String) {
        Toast.makeText(context, message, Toast.LENGTH_SHORT).show()
    }

    override fun copyText(label: String, text: String) {
        // Android 13 and later confirm on their own
        context.getSystemService(ClipboardManager::class.java).setPrimaryClip(ClipData.newPlainText(label, text))
    }

    override fun shareText(text: String) {
        val send = Intent(Intent.ACTION_SEND).setType("text/plain").putExtra(Intent.EXTRA_TEXT, text)
        context.startActivity(Intent.createChooser(send, null).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK))
    }

    override val sharesDocuments = true

    /**
     * Shared copies, each in a folder of its own to keep its name. An app may read one well after
     * it was sent, as a mail drafted then, so only those a day old go as the next is shared.
     */
    private val shared = File(context.cacheDir, "shared")

    override suspend fun shareDocument(copy: Copy) {
        val source = (copy as FileCopy).file
        val file = withContext(io) {
            val dayAgo = System.currentTimeMillis() - 24 * 60 * 60 * 1000L
            shared.listFiles()?.forEach { if (it.lastModified() < dayAgo) it.deleteRecursively() }
            val dir = File(shared, System.currentTimeMillis().toString())
            if (!dir.mkdirs()) throw IOException("Can't make $dir")
            // As the receiving app names the file
            val name = copy.name.replace('/', '_').ifBlank { "document" }
            File(dir, if (source.extension.isEmpty()) name else "$name.${source.extension}").also { source.copyTo(it) }
        }
        val uri = FileProvider.getUriForFile(context, "${context.packageName}.shared", file)
        val type = MimeTypeMap.getSingleton().getMimeTypeFromExtension(file.extension.lowercase()) ?: "application/octet-stream"
        val send = Intent(Intent.ACTION_SEND)
            .setType(type)
            .putExtra(Intent.EXTRA_STREAM, uri)
            .addFlags(READ)
        // The chooser shows the file, and passes the right to read it on, from its clip
        send.clipData = ClipData.newRawUri(copy.name, uri)
        context.startActivity(Intent.createChooser(send, copy.name).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK))
    }

    override fun openUri(uri: String): Boolean = try {
        context.startActivity(Intent(Intent.ACTION_VIEW, uri.toUri()).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK))
        true
    } catch (_: ActivityNotFoundException) {
        false
    }

    override fun formatDateTime(epochSeconds: Long): String =
        DateUtils.formatDateTime(context, epochSeconds * 1000, DateUtils.FORMAT_SHOW_DATE or DateUtils.FORMAT_SHOW_TIME or DateUtils.FORMAT_ABBREV_MONTH)

    companion object {
        private const val READ = Intent.FLAG_GRANT_READ_URI_PERMISSION
        private const val WRITE = Intent.FLAG_GRANT_WRITE_URI_PERMISSION

        @Volatile
        private var instance: AndroidPlatform? = null

        /** One per process, as DataStore requires one instance per file */
        fun get(context: Context): AndroidPlatform = instance ?: synchronized(this) {
            instance ?: AndroidPlatform(context.applicationContext).also { instance = it }
        }

        @OptIn(ExperimentalStdlibApi::class)
        private fun digest(text: String): String =
            MessageDigest.getInstance("SHA-256").digest(text.encodeToByteArray()).toHexString(endIndex = 16)
    }
}

/** Writes [file] whole or not at all; false if [write] said it failed */
internal fun writeAtomically(file: File, write: (OutputStream) -> Boolean): Boolean {
    val atomic = AtomicFile(file)
    val out = atomic.startWrite()
    try {
        return if (write(out)) {
            atomic.finishWrite(out)
            true
        } else {
            atomic.failWrite(out)
            false
        }
    } catch (e: Exception) {
        atomic.failWrite(out)
        throw e
    }
}

/** Content URIs, copied into the app's files for MuPDF to open */
private class AndroidDocuments(private val context: Context) : Documents {
    override suspend fun setAnnotAuthor(name: String?) = Native.setAnnotAuthor(name)

    /** In the app's files, which Android doesn't clear as it may a cache, for copies to outlive the process */
    private val copies = File(context.filesDir, "open")

    override suspend fun fetch(place: Place): Copy = withContext(Dispatchers.IO) {
        val uri = place.key.toUri()
        try {
            copy(uri)
        } catch (e: SecurityException) {
            throw NoAccessException(e.message)
        }
    }

    /** [uri]'s file name, as its provider gives it */
    private fun displayName(uri: Uri): String =
        context.contentResolver.query(uri, arrayOf(OpenableColumns.DISPLAY_NAME), null, null, null)?.use { cursor ->
            if (cursor.moveToFirst()) cursor.getString(0) else null
        }?.substringAfterLast('/')?.takeIf { it.isNotBlank() } ?: uri.lastPathSegment.orEmpty()

    /** The copy keeps the name's extension, by which MuPDF tells formats */
    private fun copy(uri: Uri): Copy {
        val resolver = context.contentResolver
        val name = displayName(uri)
        val extension = name.substringAfterLast('.', "pdf").lowercase().filter { it in 'a'..'z' || it in '0'..'9' }.ifEmpty { "pdf" }
        copies.mkdirs()
        val file = File.createTempFile("doc", ".$extension", copies)
        try {
            val input = resolver.openInputStream(uri) ?: throw IOException("Can't read $uri")
            input.use { from -> file.outputStream().use { to -> from.copyTo(to) } }
        } catch (e: Exception) {
            file.delete()
            throw e
        }
        return FileCopy(file, name.substringBeforeLast('.').ifBlank { name })
    }

    override suspend fun stamp(place: Place): Stamp = Source.stamp(context, place.key.toUri())

    override suspend fun canWrite(place: Place): Boolean = Source.canWrite(context, place.key.toUri())

    override suspend fun write(copy: Copy, place: Place) {
        try {
            Source.write(context, place.key.toUri(), (copy as FileCopy).file)
        } catch (e: SecurityException) {
            throw IOException(e.message, e)
        }
    }

    override suspend fun writeAsCopy(copy: Copy, place: Place): Copy {
        write(copy, place)
        val name = withContext(Dispatchers.IO) { displayName(place.key.toUri()) }
        return FileCopy((copy as FileCopy).file, name.substringBeforeLast('.').ifBlank { name })
    }

    override suspend fun discard(place: Place) = withContext(Dispatchers.IO) {
        try {
            DocumentsContract.deleteDocument(context.contentResolver, place.key.toUri())
        } catch (_: Exception) {
            // Not a document provider's, or not to be deleted: it stays, empty
        }
        Unit
    }

    override suspend fun open(copy: Copy, password: String?, options: Document.Options): Document =
        JniDocument.open(copy as FileCopy, password, options)

    override suspend fun copyOf(key: String, name: String): Copy? = withContext(Dispatchers.IO) {
        val file = File(key)
        FileCopy(file, name).takeIf { file.parentFile == copies && file.isFile }?.apply { kept = true }
    }

    /**
     * Deletes the copies a process that died left behind: those older than this one, so never
     * a copy that is being made or is open, and all but [keep].
     */
    override suspend fun sweepCopies(keep: String?) = withContext(Dispatchers.IO) {
        val started = System.currentTimeMillis() - (SystemClock.elapsedRealtime() - Process.getStartElapsedRealtime())
        val kept = keep?.let(::File)
        copies.listFiles()?.forEach { if (it.lastModified() < started && it != kept) it.delete() }
        // Where copies were once made
        File(context.cacheDir, "open").deleteRecursively()
        Unit
    }

    /** MuPDF's cache: half the heap Android gives the app, between 32 and 256 MB */
    override val maxStore: Long by lazy {
        val megabytes = (context.getSystemService(ActivityManager::class.java).memoryClass / 2).coerceIn(32, 256)
        megabytes * 1024L * 1024L
    }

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

/**
 * Transparent PNGs in the app's files, named for when they were made, as src/gtk/signatures.zig
 * keeps them; a signature's key is its path
 */
private class FileSignatures(private val dir: File) : Signatures {
    override suspend fun list(): List<Signature> = withContext(Dispatchers.IO) {
        dir.listFiles { file -> file.name.endsWith(".png") }.orEmpty()
            .sortedByDescending { it.name.removeSuffix(".png").toLongOrNull() ?: 0 }
            .map { Signature(it.path) }
    }

    override suspend fun save(picture: ImageBitmap): Signature? = withContext(Dispatchers.IO) {
        dir.mkdirs()
        val file = File(dir, "${System.currentTimeMillis()}.png")
        val written = runCatching {
            writeAtomically(file) { picture.asAndroidBitmap().compress(Bitmap.CompressFormat.PNG, 100, it) }
        }.getOrDefault(false)
        if (written) Signature(file.path) else null
    }

    override suspend fun delete(signature: Signature) = withContext(Dispatchers.IO) {
        File(signature.key).delete()
        Unit
    }

    override suspend fun picture(signature: Signature): ImageBitmap? = withContext(Dispatchers.IO) {
        BitmapFactory.decodeFile(signature.key)?.asImageBitmap()
    }
}

/** Material 3 Expressive in the wallpaper's colors (minSdk 33 always has them) */
@Composable
actual fun platformColorScheme(dark: Boolean): ColorScheme {
    val context = LocalContext.current
    return if (dark) dynamicDarkColorScheme(context) else dynamicLightColorScheme(context)
}

/** The formats MuPDF opens */
private val documentTypes = arrayOf(
    "application/pdf",
    "application/epub+zip",
    "application/oxps",
    "application/vnd.ms-xpsdocument",
    "application/vnd.comicbook+zip",
    "application/x-cbz",
)

@Composable
actual fun rememberOpenDocument(onPick: (Place) -> Unit): () -> Unit {
    val picker = rememberLauncherForActivityResult(ActivityResultContracts.OpenDocument()) { picked ->
        if (picked != null) onPick(Place(picked.toString()))
    }
    return { picker.launch(documentTypes) }
}

@Composable
actual fun rememberOpenDocuments(onPick: (List<Place>) -> Unit): () -> Unit {
    val picker = rememberLauncherForActivityResult(ActivityResultContracts.OpenMultipleDocuments()) { picked ->
        if (picked.isNotEmpty()) onPick(picked.map { Place(it.toString()) })
    }
    return { picker.launch(documentTypes) }
}

private class CreateDocumentWithMime : ActivityResultContract<Pair<String, String>, Uri?>() {
    override fun createIntent(context: Context, input: Pair<String, String>): Intent =
        Intent(Intent.ACTION_CREATE_DOCUMENT)
            .addCategory(Intent.CATEGORY_OPENABLE)
            .setType(input.second.ifBlank { "application/octet-stream" })
            .putExtra(Intent.EXTRA_TITLE, input.first)

    override fun parseResult(resultCode: Int, intent: Intent?): Uri? =
        if (resultCode == Activity.RESULT_OK) intent?.data else null
}

@Composable
actual fun rememberSaveCopy(onPick: (Place?) -> Unit): (name: String) -> Unit {
    val copier = rememberLauncherForActivityResult(ActivityResultContracts.CreateDocument("application/pdf")) { target ->
        onPick(target?.let { Place(it.toString()) })
    }
    return { name -> copier.launch(name) }
}

@Composable
actual fun rememberSaveCopyAs(onPick: (Place?) -> Unit): (name: String, mimeType: String) -> Unit {
    val current = rememberUpdatedState(onPick)
    val copier = rememberLauncherForActivityResult(CreateDocumentWithMime()) { target ->
        current.value(target?.let { Place(it.toString()) })
    }
    return { name, mimeType -> copier.launch(name to mimeType) }
}

@Composable
actual fun rememberSaveBytes(onResult: (Boolean) -> Unit): (name: String, mimeType: String, bytes: ByteArray) -> Unit {
    val context = LocalContext.current
    val scope = rememberCoroutineScope()
    val currentResult = rememberUpdatedState(onResult)
    val pending = remember { arrayOfNulls<ByteArray>(1) }
    val saver = rememberLauncherForActivityResult(CreateDocumentWithMime()) { target ->
        val data = pending[0]
        pending[0] = null
        if (target == null || data == null) {
            currentResult.value(false)
            return@rememberLauncherForActivityResult
        }
        scope.launch {
            val ok = withContext(Dispatchers.IO) {
                runCatching {
                    val out = context.contentResolver.openOutputStream(target, "wt")
                        ?: context.contentResolver.openOutputStream(target)
                        ?: throw IOException("Can't write $target")
                    out.use { it.write(data) }
                }.isSuccess
            }
            currentResult.value(ok)
        }
    }
    return { name, mimeType, bytes ->
        pending[0] = bytes
        saver.launch(name to mimeType)
    }
}

private fun androidMimeTypes(mimeTypes: List<String>): Array<String> {
    if (mimeTypes.isEmpty()) return arrayOf("*/*")
    val out = LinkedHashSet<String>()
    for (entry in mimeTypes) {
        val trimmed = entry.trim()
        when {
            trimmed == "*/*" || trimmed == "*" -> return arrayOf("*/*")
            trimmed.contains('/') -> out += trimmed
            trimmed.startsWith('.') -> {
                val ext = trimmed.removePrefix(".").lowercase()
                val mapped = when (ext) {
                    "p12", "pfx" -> "application/x-pkcs12"
                    "fdf" -> "application/vnd.fdf"
                    "xfdf" -> "application/vnd.adobe.xfdf"
                    else -> MimeTypeMap.getSingleton().getMimeTypeFromExtension(ext)
                }
                if (mapped != null) out += mapped else return arrayOf("*/*")
            }
            else -> return arrayOf("*/*")
        }
    }
    return if (out.isEmpty()) arrayOf("*/*") else out.toTypedArray()
}

private fun readPickedUri(context: Context, uri: Uri): PickedFile? = runCatching {
    val name = context.contentResolver.query(uri, arrayOf(OpenableColumns.DISPLAY_NAME), null, null, null)?.use { cursor ->
        if (cursor.moveToFirst()) cursor.getString(0) else null
    }?.substringAfterLast('/')?.takeIf { it.isNotBlank() } ?: uri.lastPathSegment.orEmpty().ifBlank { "file" }
    val bytes = context.contentResolver.openInputStream(uri)?.use { it.readBytes() } ?: return null
    PickedFile(name, bytes)
}.getOrNull()

@Composable
actual fun rememberPickFile(mimeTypes: List<String>, onPick: (PickedFile?) -> Unit): () -> Unit {
    val context = LocalContext.current
    val scope = rememberCoroutineScope()
    val current = rememberUpdatedState(onPick)
    val types = remember(mimeTypes) { androidMimeTypes(mimeTypes) }
    val picker = rememberLauncherForActivityResult(ActivityResultContracts.OpenDocument()) { uri ->
        if (uri == null) {
            current.value(null)
            return@rememberLauncherForActivityResult
        }
        scope.launch {
            val file = withContext(Dispatchers.IO) { readPickedUri(context, uri) }
            current.value(file)
        }
    }
    return { picker.launch(types) }
}

@Composable
actual fun rememberPickFiles(mimeTypes: List<String>, onPick: (List<PickedFile>) -> Unit): () -> Unit {
    val context = LocalContext.current
    val scope = rememberCoroutineScope()
    val current = rememberUpdatedState(onPick)
    val types = remember(mimeTypes) { androidMimeTypes(mimeTypes) }
    val picker = rememberLauncherForActivityResult(ActivityResultContracts.OpenMultipleDocuments()) { uris ->
        if (uris.isEmpty()) return@rememberLauncherForActivityResult
        scope.launch {
            val files = withContext(Dispatchers.IO) { uris.mapNotNull { readPickedUri(context, it) } }
            current.value(files)
        }
    }
    return { picker.launch(types) }
}

/** Pictures this many pixels across at most: a page shows no more */
private const val MaxPicture = 2400

@Composable
actual fun rememberPickImage(onPick: (Picture?) -> Unit): () -> Unit {
    val context = LocalContext.current
    val scope = rememberCoroutineScope()
    val current = rememberUpdatedState(onPick)
    val picker = rememberLauncherForActivityResult(ActivityResultContracts.PickVisualMedia()) { picked ->
        if (picked != null) scope.launch { current.value(withContext(Dispatchers.IO) { pictureBytes(context, picked)?.let(::BytePicture) }) }
    }
    return { picker.launch(PickVisualMediaRequest(ActivityResultContracts.PickVisualMedia.ImageOnly)) }
}

/**
 * The picture at [uri] as PNG if it has transparency, else JPEG, whatever it was (HEIC, WebP…),
 * and no bigger than a page shows; null if it can't be read
 */
private fun pictureBytes(context: Context, uri: Uri): ByteArray? = try {
    val source = ImageDecoder.createSource(context.contentResolver, uri)
    val bitmap = ImageDecoder.decodeBitmap(source) { decoder, info, _ ->
        decoder.allocator = ImageDecoder.ALLOCATOR_SOFTWARE
        val longest = maxOf(info.size.width, info.size.height)
        if (longest > MaxPicture) {
            val scale = MaxPicture.toFloat() / longest
            decoder.setTargetSize((info.size.width * scale).toInt().coerceAtLeast(1), (info.size.height * scale).toInt().coerceAtLeast(1))
        }
    }
    java.io.ByteArrayOutputStream().use { out ->
        if (bitmap.hasAlpha()) bitmap.compress(Bitmap.CompressFormat.PNG, 100, out) else bitmap.compress(Bitmap.CompressFormat.JPEG, 90, out)
        bitmap.recycle()
        out.toByteArray()
    }
} catch (e: Exception) {
    null
}

actual val WindowInsets.Companion.statusBarsAlways: WindowInsets
    @Composable get() = statusBarsIgnoringVisibility

actual val WindowInsets.Companion.navigationBarsAlways: WindowInsets
    @Composable get() = navigationBarsIgnoringVisibility

actual val canKeepScreenOn: Boolean = true

@Composable
actual fun KeepScreenOn() {
    val view = LocalView.current
    DisposableEffect(view) {
        view.keepScreenOn = true
        onDispose { view.keepScreenOn = false }
    }
}

@Composable
actual fun ImmersiveBars(hidden: Boolean) {
    val window = LocalActivity.current?.window ?: return
    val view = LocalView.current
    DisposableEffect(window, view, hidden) {
        val bars = WindowCompat.getInsetsController(window, view)
        bars.systemBarsBehavior = WindowInsetsControllerCompat.BEHAVIOR_SHOW_TRANSIENT_BARS_BY_SWIPE
        if (hidden) bars.hide(WindowInsetsCompat.Type.systemBars())
        onDispose { if (hidden) bars.show(WindowInsetsCompat.Type.systemBars()) }
    }
}

actual fun fullScreenDialog(): DialogProperties = DialogProperties(usePlatformDefaultWidth = false, decorFitsSystemWindows = false)

actual typealias Keep = androidx.annotation.Keep
