package io.arrufat.trapezist

import androidx.compose.material3.ColorScheme
import androidx.compose.foundation.layout.WindowInsets
import androidx.compose.runtime.Composable
import androidx.compose.runtime.remember
import androidx.compose.runtime.staticCompositionLocalOf
import androidx.compose.ui.graphics.ImageBitmap
import androidx.compose.ui.window.DialogProperties
import io.arrufat.trapezist.core.CompareResult
import io.arrufat.trapezist.core.Copy
import io.arrufat.trapezist.core.Document
import io.arrufat.trapezist.core.Signature
import io.arrufat.trapezist.core.SplitMode
import io.arrufat.trapezist.data.JsonStore
import io.arrufat.trapezist.data.RecentList
import io.arrufat.trapezist.data.Recovery
import io.arrufat.trapezist.data.Settings
import kotlinx.coroutines.CoroutineDispatcher
import kotlinx.io.IOException

/**
 * Where a document lives, as the platform names it: a content URI on Android, a file the page
 * was given on the web. Opening it again, and saving to it, go through [Documents].
 */
data class Place(val key: String)

/** A file's name and raw bytes returned by [rememberPickFile] or [rememberPickFiles] */
class PickedFile(val name: String, val bytes: ByteArray)

/** Size and last change as the source tells them, to see whether it changed meanwhile */
data class Stamp(val size: Long?, val modified: Long?)

/** The source can't be read any more, as when the right to it is gone with an old process */
class NoAccessException(message: String? = null) : IOException(message)

/** Documents where they live, and the copies the core opens */
interface Documents {
    /** A copy of [place] for the core to open; the caller closes it */
    @Throws(IOException::class)
    suspend fun fetch(place: Place): Copy

    suspend fun stamp(place: Place): Stamp

    /** Whether [place] may be written: some are only lent to read, as a mail attachment */
    suspend fun canWrite(place: Place): Boolean

    /** Writes [copy], as saved, over [place] */
    @Throws(IOException::class)
    suspend fun write(copy: Copy, place: Place)

    /**
     * Writes [copy], new, over [place], then gives it back as [place]'s own copy, named as [place]
     * is, to open without fetching it again; [copy] goes with it
     */
    @Throws(IOException::class)
    suspend fun writeAsCopy(copy: Copy, place: Place): Copy

    /** Removes [place], made for a copy that then failed; quietly, if it can't */
    suspend fun discard(place: Place)

    /**
     * Opens [copy], which the document then owns; on failure it stays the caller's.
     * @throws io.arrufat.trapezist.core.PasswordException if [password] is needed, or wrong
     */
    @Throws(IOException::class)
    suspend fun open(copy: Copy, password: String?, options: Document.Options): Document

    /** The copy a checkpoint kept under [key], named [name]; null if it's gone */
    suspend fun copyOf(key: String, name: String): Copy?

    /** Drops copies a process that died left behind, all but [keep] */
    suspend fun sweepCopies(keep: String?)

    /** The bytes MuPDF may cache */
    val maxStore: Long

    /** The author new annotations get, as other readers show them; null for none */
    suspend fun setAnnotAuthor(name: String?)

    /** Trapezist native core version string */
    val appVersion: String

    /** Whether OCR text recognition (Tesseract + tessdata) is available in this build */
    val ocrAvailable: Boolean

    /** Installed Tesseract language codes; empty when OCR is unavailable */
    suspend fun ocrLanguages(): List<String>

    /** Whether certificate signing (OpenSSL libcrypto) is available in this build */
    val signingAvailable: Boolean

    /** Whether MuPDF grayscale recoloring is available in this build */
    val recolorAvailable: Boolean

    /** Merges all pages of [copies] in order into a new PDF copy */
    @Throws(IOException::class)
    suspend fun mergePdfs(copies: List<Copy>, passwords: List<String?>): Copy

    /** Splits [copy] according to [mode] into `(fileName, Copy)` outputs */
    @Throws(IOException::class)
    suspend fun splitPdf(copy: Copy, password: String?, mode: SplitMode): List<Pair<String, Copy>>

    /** Analyzes textual differences between [oldCopy] and [newCopy] */
    @Throws(IOException::class)
    suspend fun compareAnalyze(oldCopy: Copy, oldPassword: String?, newCopy: Copy, newPassword: String?): CompareResult

    /** Generates a side-by-side comparison report PDF between [oldCopy] and [newCopy] */
    @Throws(IOException::class)
    suspend fun compareReport(oldCopy: Copy, oldPassword: String?, newCopy: Copy, newPassword: String?): Copy

    /** Signs [copy] with a PKCS#12 certificate into a new signed PDF copy */
    @Throws(IOException::class)
    suspend fun signPdf(copy: Copy, password: String?, certBytes: ByteArray, certPassword: String, reason: String?, location: String?): Copy

    /** Removes the latest removable certificate signature from [copy] into a new PDF copy */
    @Throws(IOException::class)
    suspend fun removeLatestSignature(copy: Copy, password: String?): Copy
}

/** Pictures of signatures, kept to sign with again */
interface Signatures {
    /** Newest first */
    suspend fun list(): List<Signature>

    /** Null if it can't be kept */
    suspend fun save(picture: ImageBitmap): Signature?

    suspend fun delete(signature: Signature)

    /** Null if it can't be read */
    suspend fun picture(signature: Signature): ImageBitmap?
}

/** What the reader needs from the system it runs on */
interface Platform {
    val documents: Documents

    val settings: JsonStore<Settings>
    val recentList: JsonStore<RecentList>
    val recovery: JsonStore<Recovery?>

    /** Keeps the right to read [place], and to write it where allowed, so it opens after a restart */
    fun keepGrant(place: Place)

    /** Lets go of what [keepGrant] kept */
    fun releaseGrant(place: Place)

    suspend fun hasCover(place: Place): Boolean

    suspend fun cover(place: Place): ImageBitmap?

    suspend fun saveCover(place: Place, cover: ImageBitmap)

    suspend fun deleteCover(place: Place)

    /** Null where signatures can't be put on pages yet */
    val signatures: Signatures?

    /** Says [message] briefly, out of the way */
    fun notify(message: String)

    fun copyText(label: String, text: String)

    /** Whether [copyImageToClipboard] is supported on this platform */
    val copiesImages: Boolean get() = false

    /** Copies PNG image bytes to the system clipboard; false where unsupported */
    fun copyImageToClipboard(pngBytes: ByteArray): Boolean = false

    fun shareText(text: String)

    /** Whether [shareDocument] can */
    val sharesDocuments: Boolean

    /** Offers [copy], under the document's name, to other apps to send it on */
    @Throws(IOException::class)
    suspend fun shareDocument(copy: Copy)

    /** False if nothing can open it */
    fun openUri(uri: String): Boolean

    /** A date and time, short, in the reader's language */
    fun formatDateTime(epochSeconds: Long): String

    /** Where files are read and written */
    val io: CoroutineDispatcher

    /**
     * Whether back leaves the document. On the web only Escape goes back, and it shouldn't
     * close what was being read.
     */
    val backLeavesDocument: Boolean

    /** Whether a file that can't be written in place is saved as a downloaded copy */
    val savesByDownload: Boolean
}

val LocalPlatform = staticCompositionLocalOf<Platform> { error("No platform") }

/** Toggles window fullscreen on platforms that support it (Desktop); null elsewhere */
val LocalToggleFullscreen = staticCompositionLocalOf<(() -> Unit)?> { null }

/** The theme's colors: the wallpaper's where the platform has them */
@Composable
expect fun platformColorScheme(dark: Boolean): ColorScheme

/** Asks for a document to open; [onPick] gets it */
@Composable
expect fun rememberOpenDocument(onPick: (Place) -> Unit): () -> Unit

/** Asks for one or more documents to open; [onPick] gets them in chosen order */
@Composable
expect fun rememberOpenDocuments(onPick: (List<Place>) -> Unit): () -> Unit

/** Asks where to save a copy, suggesting a name; [onPick] gets the place, or null if none was chosen */
@Composable
expect fun rememberSaveCopy(onPick: (Place?) -> Unit): (name: String) -> Unit

/** Asks where to save a copy with a given MIME type; [onPick] gets the place, or null if cancelled */
@Composable
expect fun rememberSaveCopyAs(onPick: (Place?) -> Unit): (name: String, mimeType: String) -> Unit

/**
 * Saves arbitrary [bytes] under a suggested [name] and [mimeType]. [onResult] receives true when
 * written, false on cancel or failure.
 */
@Composable
expect fun rememberSaveBytes(onResult: (Boolean) -> Unit = {}): (name: String, mimeType: String, bytes: ByteArray) -> Unit

/** Convenience wrapper over [rememberSaveBytes] bound to a single [mimeType] */
@Composable
fun rememberSaveFile(mimeType: String, onResult: (Boolean) -> Unit = {}): (name: String, bytes: ByteArray) -> Unit {
    val save = rememberSaveBytes(onResult)
    return remember(save, mimeType) { { name, bytes -> save(name, mimeType, bytes) } }
}

/** Asks for a single file matching [mimeTypes]; [onPick] gets it, or null on cancel or read failure */
@Composable
expect fun rememberPickFile(mimeTypes: List<String>, onPick: (PickedFile?) -> Unit): () -> Unit

/** Asks for one or more files matching [mimeTypes]; [onPick] gets those that could be read */
@Composable
expect fun rememberPickFiles(mimeTypes: List<String>, onPick: (List<PickedFile>) -> Unit): () -> Unit

/**
 * Asks for a picture; [onPick] gets it, or null if it can't be read. Nothing if the person changes
 * their mind.
 */
@Composable
expect fun rememberPickImage(onPick: (io.arrufat.trapezist.core.Picture?) -> Unit): () -> Unit

/**
 * Hides the status and navigation bars while [hidden], for reading undisturbed; a swipe in from
 * an edge shows them a moment. Nothing where there are no such bars.
 */
@Composable
expect fun ImmersiveBars(hidden: Boolean)

/** Where the status bar is, shown or hidden: the room kept for it so nothing jumps as it comes and goes */
expect val WindowInsets.Companion.statusBarsAlways: WindowInsets
    @Composable get

/** Where the navigation bar is, shown or hidden */
expect val WindowInsets.Companion.navigationBarsAlways: WindowInsets
    @Composable get

/** Hands a document to the system's printing; null where there's none */
@Composable
expect fun rememberPrint(): ((io.arrufat.trapezist.core.Document) -> Unit)?

/** Whether [KeepScreenOn] can */
expect val canKeepScreenOn: Boolean

/** Keeps the screen from going to sleep while in composition */
@Composable
expect fun KeepScreenOn()

/** A dialog over the whole window, edge to edge where the platform draws behind its bars */
expect fun fullScreenDialog(): DialogProperties

/** Kept from shrinking: JNI makes these by their constructors */
@OptIn(ExperimentalMultiplatform::class)
@OptionalExpectation
@Target(AnnotationTarget.CLASS)
expect annotation class Keep()
