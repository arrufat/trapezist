@file:OptIn(ExperimentalEncodingApi::class)

package io.arrufat.trapezist.web

import androidx.compose.ui.graphics.ImageBitmap
import androidx.compose.ui.graphics.asSkiaBitmap
import androidx.compose.ui.graphics.toComposeImageBitmap
import io.arrufat.trapezist.Signatures
import io.arrufat.trapezist.core.Signature
import kotlin.io.encoding.Base64
import kotlin.io.encoding.ExperimentalEncodingApi
import kotlin.time.Clock
import kotlinx.browser.localStorage
import org.jetbrains.skia.EncodedImageFormat
import org.jetbrains.skia.Image

/**
 * Signatures kept in localStorage as PNG files in base64, one item each, named for when
 * they were drawn: a few kilobytes apiece, they outlive the page as on a phone.
 */
internal object WebSignatures : Signatures {
    private const val PREFIX = "trapezist.signature."

    override suspend fun list(): List<Signature> =
        (0 until localStorage.length).mapNotNull { localStorage.key(it) }
            .filter { it.startsWith(PREFIX) }
            .sortedByDescending { it.removePrefix(PREFIX).toLongOrNull() ?: 0 }
            .map(::Signature)

    override suspend fun save(picture: ImageBitmap): Signature? {
        val image = Image.makeFromBitmap(picture.asSkiaBitmap())
        val png = try {
            image.encodeToData(EncodedImageFormat.PNG)?.bytes
        } finally {
            image.close()
        } ?: return null
        val key = PREFIX + Clock.System.now().toEpochMilliseconds()
        // Full, or turned off
        runCatching { localStorage.setItem(key, Base64.encode(png)) }.getOrElse { return null }
        return Signature(key)
    }

    override suspend fun delete(signature: Signature) {
        localStorage.removeItem(signature.key)
    }

    override suspend fun picture(signature: Signature): ImageBitmap? {
        val png = png(signature) ?: return null
        return runCatching { Image.makeFromEncoded(png).toComposeImageBitmap() }.getOrNull()
    }

    /** The PNG file's bytes; null if gone or unreadable */
    fun png(signature: Signature): ByteArray? =
        localStorage.getItem(signature.key)?.let { runCatching { Base64.decode(it) }.getOrNull() }
}
