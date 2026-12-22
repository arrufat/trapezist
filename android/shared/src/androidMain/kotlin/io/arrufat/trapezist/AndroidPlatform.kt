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
import io.arrufat.trapezist.core.BytePicture
import io.arrufat.trapezist.core.Copy
import io.arrufat.trapezist.core.FileCopy
import io.arrufat.trapezist.core.JniDocuments
import io.arrufat.trapezist.core.Picture
import io.arrufat.trapezist.data.DataStoreJson
import io.arrufat.trapezist.data.JsonStore
import io.arrufat.trapezist.data.LegacyRecoveryMigration
import io.arrufat.trapezist.data.LegacySettingsMigration
import io.arrufat.trapezist.data.RecentList
import io.arrufat.trapezist.data.Recovery
import io.arrufat.trapezist.data.Settings
import io.arrufat.trapezist.data.Source
import java.io.ByteArrayOutputStream
import java.io.File
import java.io.IOException
import java.io.OutputStream
import kotlinx.coroutines.CoroutineDispatcher
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import kotlinx.serialization.builtins.nullable

/** Android [Platform] implementation backed by SAF content URIs, DataStore, and system intents. */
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

    override suspend fun displayName(place: Place): String = withContext(Dispatchers.IO) {
        queryDisplayName(context, place.key.toUri()).ifBlank { place.key }
    }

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

    private val covers = FileCovers(
        dir = File(context.filesDir, "covers"),
        decode = { file -> BitmapFactory.decodeFile(file.path)?.asImageBitmap() },
        encode = { file, cover ->
            writeAtomically(file) { cover.asAndroidBitmap().compress(Bitmap.CompressFormat.WEBP_LOSSY, 85, it) }
        },
    )

    override suspend fun hasCover(place: Place): Boolean = covers.has(place)

    override suspend fun cover(place: Place): ImageBitmap? = covers.get(place)

    override suspend fun saveCover(place: Place, cover: ImageBitmap) = covers.save(place, cover)

    override suspend fun deleteCover(place: Place) = covers.delete(place)

    override val signatures: Signatures = FileSignatures(
        dir = File(context.filesDir, "signatures"),
        decode = { file -> BitmapFactory.decodeFile(file.path)?.asImageBitmap() },
        writePng = { file, picture ->
            writeAtomically(file) { picture.asAndroidBitmap().compress(Bitmap.CompressFormat.PNG, 100, it) }
        },
    )

    override fun notify(message: String) {
        Toast.makeText(context, message, Toast.LENGTH_SHORT).show()
    }

    override fun copyText(label: String, text: String) {
        context.getSystemService(ClipboardManager::class.java).setPrimaryClip(ClipData.newPlainText(label, text))
    }

    override fun shareText(text: String) {
        val send = Intent(Intent.ACTION_SEND).setType("text/plain").putExtra(Intent.EXTRA_TEXT, text)
        context.startActivity(Intent.createChooser(send, null).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK))
    }

    override val sharesDocuments = true

    private val shared = File(context.cacheDir, "shared")

    override suspend fun shareDocument(copy: Copy) {
        val source = (copy as FileCopy).file
        val file = withContext(io) {
            val dayAgo = System.currentTimeMillis() - 24 * 60 * 60 * 1000L
            shared.listFiles()?.forEach { if (it.lastModified() < dayAgo) it.deleteRecursively() }
            val dir = File(shared, System.currentTimeMillis().toString())
            if (!dir.mkdirs()) throw IOException("Can't make $dir")
            val name = copy.name.replace('/', '_').ifBlank { "document" }
            File(dir, if (source.extension.isEmpty()) name else "$name.${source.extension}").also { source.copyTo(it) }
        }
        val uri = FileProvider.getUriForFile(context, "${context.packageName}.shared", file)
        val type = MimeTypeMap.getSingleton().getMimeTypeFromExtension(file.extension.lowercase()) ?: "application/octet-stream"
        val send = Intent(Intent.ACTION_SEND)
            .setType(type)
            .putExtra(Intent.EXTRA_STREAM, uri)
            .addFlags(READ)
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

        /** Returns the process-wide singleton (required by DataStore's single-instance-per-file invariant). */
        fun get(context: Context): AndroidPlatform = instance ?: synchronized(this) {
            instance ?: AndroidPlatform(context.applicationContext).also { instance = it }
        }
    }
}

private fun queryDisplayName(context: Context, uri: Uri): String = runCatching {
    context.contentResolver.query(uri, arrayOf(OpenableColumns.DISPLAY_NAME), null, null, null)?.use { cursor ->
        if (cursor.moveToFirst()) cursor.getString(0) else null
    }
}.getOrNull()?.substringAfterLast('/')?.takeIf { it.isNotBlank() }
    ?: uri.lastPathSegment?.substringAfterLast('/')?.substringAfterLast(':').orEmpty()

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

private class AndroidDocuments(private val context: Context) : JniDocuments(File(context.filesDir, "open")) {
    override suspend fun fetch(place: Place): Copy = withContext(Dispatchers.IO) {
        val uri = place.key.toUri()
        try {
            val name = queryDisplayName(context, uri)
            copyStreamToTemp(copies, name) {
                context.contentResolver.openInputStream(uri) ?: throw IOException("Can't read $uri")
            }
        } catch (e: SecurityException) {
            throw NoAccessException(e.message)
        }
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
        val name = withContext(Dispatchers.IO) { queryDisplayName(context, place.key.toUri()) }
        return FileCopy((copy as FileCopy).file, fileStem(name))
    }

    override suspend fun discard(place: Place) = withContext(Dispatchers.IO) {
        val _ = runCatching { DocumentsContract.deleteDocument(context.contentResolver, place.key.toUri()) }
    }

    override suspend fun sweepCopies(keep: String?) = withContext(Dispatchers.IO) {
        val started = System.currentTimeMillis() - (SystemClock.elapsedRealtime() - Process.getStartElapsedRealtime())
        sweepOlderFiles(copies, started, keep)
        File(context.cacheDir, "open").deleteRecursively()
        Unit
    }

    override val maxStore: Long by lazy {
        val megabytes = (context.getSystemService(ActivityManager::class.java).memoryClass / 2).coerceIn(32, 256)
        megabytes * 1024L * 1024L
    }
}

@Composable
actual fun platformColorScheme(dark: Boolean): ColorScheme {
    val context = LocalContext.current
    return if (dark) dynamicDarkColorScheme(context) else dynamicLightColorScheme(context)
}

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
    val current = rememberUpdatedState(onPick)
    val picker = rememberLauncherForActivityResult(ActivityResultContracts.OpenDocument()) { picked ->
        if (picked != null) current.value(Place(picked.toString()))
    }
    return remember(picker) { { picker.launch(documentTypes) } }
}

@Composable
actual fun rememberOpenDocuments(onPick: (List<Place>) -> Unit): () -> Unit {
    val current = rememberUpdatedState(onPick)
    val picker = rememberLauncherForActivityResult(ActivityResultContracts.OpenMultipleDocuments()) { picked ->
        if (picked.isNotEmpty()) current.value(picked.map { Place(it.toString()) })
    }
    return remember(picker) { { picker.launch(documentTypes) } }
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
actual fun rememberSaveCopyAs(onPick: (Place?) -> Unit): (name: String, mimeType: String) -> Unit {
    val current = rememberUpdatedState(onPick)
    val copier = rememberLauncherForActivityResult(CreateDocumentWithMime()) { target ->
        current.value(target?.let { Place(it.toString()) })
    }
    return remember(copier) { { name, mimeType -> copier.launch(name to mimeType) } }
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
    return remember(saver) {
        { name, mimeType, bytes ->
            pending[0] = bytes
            saver.launch(name to mimeType)
        }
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
    val name = queryDisplayName(context, uri).ifBlank { "file" }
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
    return remember(picker, types) { { picker.launch(types) } }
}

private const val MaxPicture = 2400

@Composable
actual fun rememberPickImage(onPick: (Picture?) -> Unit): () -> Unit {
    val context = LocalContext.current
    val scope = rememberCoroutineScope()
    val current = rememberUpdatedState(onPick)
    val picker = rememberLauncherForActivityResult(ActivityResultContracts.PickVisualMedia()) { picked ->
        if (picked != null) scope.launch { current.value(withContext(Dispatchers.IO) { pictureBytes(context, picked)?.let(::BytePicture) }) }
    }
    return remember(picker) { { picker.launch(PickVisualMediaRequest(ActivityResultContracts.PickVisualMedia.ImageOnly)) } }
}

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
    ByteArrayOutputStream().use { out ->
        if (bitmap.hasAlpha()) bitmap.compress(Bitmap.CompressFormat.PNG, 100, out) else bitmap.compress(Bitmap.CompressFormat.JPEG, 90, out)
        bitmap.recycle()
        out.toByteArray()
    }
} catch (_: Exception) {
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
