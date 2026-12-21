package io.arrufat.trapezist.data

import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.net.Uri
import android.os.Process
import android.provider.DocumentsContract
import android.provider.OpenableColumns
import io.arrufat.trapezist.Stamp
import java.io.File
import java.io.FileOutputStream
import java.io.IOException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext

/** SAF content URI inspection and write-back helpers. */
internal object Source {
    suspend fun stamp(context: Context, uri: Uri): Stamp = withContext(Dispatchers.IO) {
        val columns = arrayOf(OpenableColumns.SIZE, DocumentsContract.Document.COLUMN_LAST_MODIFIED)
        try {
            context.contentResolver.query(uri, columns, null, null, null)?.use { cursor ->
                if (!cursor.moveToFirst()) return@use null
                fun long(name: String) = cursor.getColumnIndex(name).takeIf { it >= 0 && !cursor.isNull(it) }?.let { cursor.getLong(it) }
                Stamp(long(OpenableColumns.SIZE), long(DocumentsContract.Document.COLUMN_LAST_MODIFIED))
            }
        } catch (_: Exception) {
            null
        } ?: Stamp(null, null)
    }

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
                // Explicitly truncate: "w" alone does not truncate on some Android providers.
                val _ = runCatching { out.channel.truncate(0) }
                file.inputStream().use { it.copyTo(out) }
                out.flush()
                val _ = runCatching { out.fd.sync() }
            }
        }
    }
}
