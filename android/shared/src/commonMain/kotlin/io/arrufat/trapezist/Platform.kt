package io.arrufat.trapezist

import androidx.compose.foundation.layout.WindowInsets
import androidx.compose.material3.ColorScheme
import androidx.compose.runtime.Composable
import androidx.compose.runtime.remember
import androidx.compose.runtime.staticCompositionLocalOf
import androidx.compose.ui.graphics.ImageBitmap
import androidx.compose.ui.window.DialogProperties
import io.arrufat.trapezist.core.Comparison
import io.arrufat.trapezist.core.Copy
import io.arrufat.trapezist.core.Document
import io.arrufat.trapezist.core.Picture
import io.arrufat.trapezist.core.Signature
import io.arrufat.trapezist.core.SplitMode
import io.arrufat.trapezist.data.JsonStore
import io.arrufat.trapezist.data.RecentList
import io.arrufat.trapezist.data.Recovery
import io.arrufat.trapezist.data.Settings
import kotlinx.coroutines.CoroutineDispatcher
import kotlinx.io.IOException

/** Platform-specific document locator (content URI on Android, path on Desktop, synthetic key on Web). */
data class Place(val key: String)

/** File name and raw contents returned by [rememberPickFile]. */
class PickedFile(val name: String, val bytes: ByteArray)

/** Source file size and modification timestamp used to detect external changes before saving. */
data class Stamp(val size: Long?, val modified: Long?)

/** Thrown when a document source can no longer be read (e.g. revoked URI grant or missing file). */
class NoAccessException(message: String? = null) : IOException(message)

/** Platform storage and document-level core operations. */
interface Documents {
    /** Fetches [place] into a caller-owned working [Copy]. */
    @Throws(IOException::class)
    suspend fun fetch(place: Place): Copy

    /** Reads current size and modification timestamp of [place]. */
    suspend fun stamp(place: Place): Stamp

    /** Returns `true` if [place] can be overwritten in place. */
    suspend fun canWrite(place: Place): Boolean

    /** Writes [copy] to [place]. */
    @Throws(IOException::class)
    suspend fun write(copy: Copy, place: Place)

    /** Writes [copy] to [place] and returns it re-wrapped as [place]'s working copy. */
    @Throws(IOException::class)
    suspend fun writeAsCopy(copy: Copy, place: Place): Copy

    /** Best-effort removal of a newly created [place] after a failed write. */
    suspend fun discard(place: Place)

    /**
     * Opens [copy] (taking ownership on success; caller retains ownership on failure).
     * @throws io.arrufat.trapezist.core.PasswordException if a password is required or incorrect
     */
    @Throws(IOException::class)
    suspend fun open(copy: Copy, password: String?, options: Document.Options): Document

    /** Reattaches a checkpointed working copy identified by [key], or `null` if missing. */
    suspend fun copyOf(key: String, name: String): Copy?

    /** Removes stale working copies left by previous processes, preserving [keep]. */
    suspend fun sweepCopies(keep: String?)

    /** Maximum MuPDF cache budget in bytes. */
    val maxStore: Long

    /** Sets the default author stored on new annotations (`null` clears). */
    suspend fun setAnnotAuthor(name: String?)

    /** Native core version string. */
    val appVersion: String

    /** Whether Tesseract OCR is enabled in this build. */
    val ocrAvailable: Boolean

    /** Installed Tesseract language codes; empty when [ocrAvailable] is `false`. */
    suspend fun ocrLanguages(): List<String>

    /** Whether OpenSSL certificate signing is enabled in this build. */
    val signingAvailable: Boolean

    /** Whether MuPDF grayscale recoloring is enabled in this build. */
    val recolorAvailable: Boolean

    /** Merges [copies] in order (with parallel optional [passwords]) into a new caller-owned PDF [Copy]. */
    @Throws(IOException::class)
    suspend fun mergePdfs(copies: List<Copy>, passwords: List<String?>): Copy

    /** Splits [copy] according to [mode] into `(fileName, Copy)` outputs. */
    @Throws(IOException::class)
    suspend fun splitPdf(copy: Copy, password: String?, mode: SplitMode): List<Pair<String, Copy>>

    /**
     * Compares [oldCopy] and [newCopy]. On success the returned [Comparison] owns and closes [owned];
     * on failure the caller retains ownership.
     */
    @Throws(IOException::class)
    suspend fun compare(oldCopy: Copy, oldPassword: String?, newCopy: Copy, newPassword: String?, owned: List<Copy>): Comparison

    /** Signs [copy] with a PKCS#12 certificate into a new caller-owned PDF [Copy]. */
    @Throws(IOException::class)
    suspend fun signPdf(copy: Copy, password: String?, certBytes: ByteArray, certPassword: String, reason: String?, location: String?): Copy

    /** Strips the latest removable digital signature from [copy] into a new caller-owned PDF [Copy]. */
    @Throws(IOException::class)
    suspend fun removeLatestSignature(copy: Copy, password: String?): Copy
}

/** Persistent store of handwritten signature images. */
interface Signatures {
    /** Saved signatures ordered newest first. */
    suspend fun list(): List<Signature>

    /** Saves [picture] and returns its handle, or `null` on failure. */
    suspend fun save(picture: ImageBitmap): Signature?

    /** Deletes [signature]. */
    suspend fun delete(signature: Signature)

    /** Loads the image for [signature], or `null` if unavailable. */
    suspend fun picture(signature: Signature): ImageBitmap?
}

/** Platform services required by the shared UI and [ViewerModel]. */
interface Platform {
    val documents: Documents

    val settings: JsonStore<Settings>
    val recentList: JsonStore<RecentList>
    val recovery: JsonStore<Recovery?>

    /** Returns a human-readable file name for [place]. */
    suspend fun displayName(place: Place): String

    /** Persists read/write URI grants for [place] where applicable. */
    fun keepGrant(place: Place)

    /** Releases persisted grants or ephemeral handles for [place]. */
    fun releaseGrant(place: Place)

    suspend fun hasCover(place: Place): Boolean

    suspend fun cover(place: Place): ImageBitmap?

    suspend fun saveCover(place: Place, cover: ImageBitmap)

    suspend fun deleteCover(place: Place)

    /** Saved signature store, or `null` where unsupported. */
    val signatures: Signatures?

    /** Shows a transient status message. */
    fun notify(message: String)

    fun copyText(label: String, text: String)

    /** Whether [copyImageToClipboard] is supported on this platform. */
    val copiesImages: Boolean get() = false

    /** Copies PNG image bytes to the system clipboard; returns `false` if unsupported. */
    fun copyImageToClipboard(pngBytes: ByteArray): Boolean = false

    fun shareText(text: String)

    /** Whether [shareDocument] is supported on this platform. */
    val sharesDocuments: Boolean

    /** Shares [copy] with external apps. */
    @Throws(IOException::class)
    suspend fun shareDocument(copy: Copy)

    /** Opens [uri] in an external handler; returns `false` if no handler is available. */
    fun openUri(uri: String): Boolean

    /** Formats Unix [epochSeconds] as a localized short date and time. */
    fun formatDateTime(epochSeconds: Long): String

    /** Dispatcher for file and storage I/O. */
    val io: CoroutineDispatcher

    /** Whether the system back gesture/key closes the open document. */
    val backLeavesDocument: Boolean

    /** Whether saving a copy triggers a browser download rather than writing to a reopenable place. */
    val savesByDownload: Boolean
}

val LocalPlatform = staticCompositionLocalOf<Platform> { error("No platform") }

/** Window fullscreen toggle callback on Desktop; `null` elsewhere. */
val LocalToggleFullscreen = staticCompositionLocalOf<(() -> Unit)?> { null }

/** Returns the platform Material 3 [ColorScheme] (dynamic wallpaper colors on Android). */
@Composable
expect fun platformColorScheme(dark: Boolean): ColorScheme

/** Prompts for a single document to open and delivers its [Place] to [onPick]. */
@Composable
expect fun rememberOpenDocument(onPick: (Place) -> Unit): () -> Unit

/** Prompts for one or more documents to open in selection order. */
@Composable
expect fun rememberOpenDocuments(onPick: (List<Place>) -> Unit): () -> Unit

/** Prompts for a PDF save destination with a suggested name; passes `null` if cancelled. */
@Composable
fun rememberSaveCopy(onPick: (Place?) -> Unit): (name: String) -> Unit {
    val save = rememberSaveCopyAs(onPick)
    return remember(save) { { name -> save(name, "application/pdf") } }
}

/** Prompts for a save destination with a suggested name and MIME type; passes `null` if cancelled. */
@Composable
expect fun rememberSaveCopyAs(onPick: (Place?) -> Unit): (name: String, mimeType: String) -> Unit

/** Saves raw bytes under a suggested name and MIME type; passes success status to [onResult]. */
@Composable
expect fun rememberSaveBytes(onResult: (Boolean) -> Unit = {}): (name: String, mimeType: String, bytes: ByteArray) -> Unit

/** Prompts for a single file matching [mimeTypes]; passes `null` on cancel or read failure. */
@Composable
expect fun rememberPickFile(mimeTypes: List<String>, onPick: (PickedFile?) -> Unit): () -> Unit

/** Prompts for an image; passes `null` if unreadable (not invoked on cancel). */
@Composable
expect fun rememberPickImage(onPick: (Picture?) -> Unit): () -> Unit

/** Hides system status and navigation bars while [hidden] is `true`; no-op where unsupported. */
@Composable
expect fun ImmersiveBars(hidden: Boolean)

/** Status bar insets preserving height while hidden to prevent layout jumps. */
expect val WindowInsets.Companion.statusBarsAlways: WindowInsets
    @Composable get

/** Navigation bar insets preserving height while hidden. */
expect val WindowInsets.Companion.navigationBarsAlways: WindowInsets
    @Composable get

/** Returns a platform print launcher for a [Document], or `null` where printing is unavailable. */
@Composable
expect fun rememberPrint(): ((Document) -> Unit)?

/** Whether [KeepScreenOn] is supported on this platform. */
expect val canKeepScreenOn: Boolean

/** Prevents the display from sleeping while active in composition. */
@Composable
expect fun KeepScreenOn()

/** [DialogProperties] for edge-to-edge full-screen dialogs. */
expect fun fullScreenDialog(): DialogProperties

/** Preserves classes and constructors referenced reflectively from JNI against code shrinking. */
@OptIn(ExperimentalMultiplatform::class)
@OptionalExpectation
@Target(AnnotationTarget.CLASS)
expect annotation class Keep()

/** File stem without extension, falling back to [name] when blank. */
internal fun fileStem(name: String): String = name.substringBeforeLast('.').ifBlank { name }
