package io.arrufat.trapezist.data

import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.net.Uri
import android.os.Process
import android.provider.DocumentsContract
import android.provider.OpenableColumns
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext
import java.io.File
import java.io.FileOutputStream
import java.io.IOException

/**
 * Where a document came from, which saving writes back to: a content URI, as a file
 * manager, Drive or a mail app gives it
 */
object Source {
    /** A file's size and last change as its provider tells them, to see whether it changed meanwhile */
    data class Stamp(val size: Long?, val modified: Long?)

    suspend fun stamp(context: Context, uri: Uri): Stamp = withContext(Dispatchers.IO) {
        val columns = arrayOf(OpenableColumns.SIZE, DocumentsContract.Document.COLUMN_LAST_MODIFIED)
        try {
            context.contentResolver.query(uri, columns, null, null, null)?.use { cursor ->
                if (!cursor.moveToFirst()) return@use null
                fun long(name: String) = cursor.getColumnIndex(name).takeIf { it >= 0 && !cursor.isNull(it) }?.let { cursor.getLong(it) }
                Stamp(long(OpenableColumns.SIZE), long(DocumentsContract.Document.COLUMN_LAST_MODIFIED))
            }
        } catch (_: Exception) {
            // Some providers refuse columns they don't know
            null
        } ?: Stamp(null, null)
    }

    /**
     * Whether [uri] may be written: granted, and a document its provider can change; a mail
     * attachment, say, is only lent to read
     */
    suspend fun canWrite(context: Context, uri: Uri): Boolean = withContext(Dispatchers.IO) {
        val granted = context.checkUriPermission(uri, Process.myPid(), Process.myUid(), Intent.FLAG_GRANT_WRITE_URI_PERMISSION)
        if (granted != PackageManager.PERMISSION_GRANTED) return@withContext false
        if (!DocumentsContract.isDocumentUri(context, uri)) return@withContext true
        try {
            context.contentResolver.query(uri, arrayOf(DocumentsContract.Document.COLUMN_FLAGS), null, null, null)?.use { cursor ->
                cursor.moveToFirst() && cursor.getInt(0) and DocumentsContract.Document.FLAG_SUPPORTS_WRITE != 0
            } ?: false
        } catch (_: Exception) {
            false
        }
    }

    /**
     * Writes [file] over [uri]'s contents, truncated first, as "rwt" asks; a provider that
     * won't open it so gets "wt"
     */
    @Throws(IOException::class)
    suspend fun write(context: Context, uri: Uri, file: File) = withContext(Dispatchers.IO) {
        val resolver = context.contentResolver
        val descriptor = try {
            resolver.openFileDescriptor(uri, "rwt")
        } catch (_: Exception) {
            null
        } ?: resolver.openFileDescriptor(uri, "wt") ?: throw IOException("Can't write $uri")
        descriptor.use { fd ->
            FileOutputStream(fd.fileDescriptor).use { out ->
                // "w" alone doesn't truncate on some versions: never leave the old tail behind
                runCatching { out.channel.truncate(0) }
                file.inputStream().use { it.copyTo(out) }
                out.flush()
                runCatching { out.fd.sync() }
            }
        }
    }
}
