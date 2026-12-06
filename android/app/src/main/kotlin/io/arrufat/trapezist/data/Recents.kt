package io.arrufat.trapezist.data

import android.annotation.SuppressLint
import android.content.Context
import android.content.Intent
import android.net.Uri
import android.util.AtomicFile
import androidx.core.net.toUri
import androidx.datastore.core.DataStore
import androidx.datastore.core.DataStoreFactory
import androidx.datastore.core.handlers.ReplaceFileCorruptionHandler
import java.io.File
import java.io.OutputStream
import java.security.MessageDigest
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.flow.map
import kotlinx.coroutines.withContext
import kotlinx.serialization.Serializable

/** Where reading stopped: a page, and how far down it the top of the screen was, 0 to 1 */
@Serializable
data class Position(val page: Int = 0, val offset: Float = 0f)

@Serializable
data class Recent(
    val uri: String,
    val name: String,
    val pageCount: Int,
    val position: Position = Position(),
    /** Counts the times its cover was drawn, for one drawn again to replace the one shown */
    val cover: Int = 0,
) {
    /** Read up to the page shown, 0 to 1 */
    val progress: Float get() = if (pageCount > 0) (position.page + 1f) / pageCount else 0f
}

@Serializable
private data class RecentList(val items: List<Recent> = emptyList())

/**
 * The documents opened lately, newest first, with their covers and where reading stopped. Holds
 * their read grants and lets go of them as they leave the list.
 */
class Recents private constructor(private val context: Context) {
    private val store: DataStore<RecentList> = DataStoreFactory.create(
        serializer = JsonSerializer(RecentList.serializer(), RecentList()),
        corruptionHandler = ReplaceFileCorruptionHandler { RecentList() },
        produceFile = { File(context.filesDir, "recents.json") },
    )

    private val covers = File(context.filesDir, "covers")

    val items: Flow<List<Recent>> = store.data.map { it.items }

    suspend fun find(uri: Uri): Recent? = items.first().firstOrNull { it.uri == uri.toString() }

    /** Puts [uri] first, keeping where reading stopped */
    suspend fun opened(uri: Uri, name: String, pageCount: Int) {
        var dropped = emptyList<Recent>()
        store.updateData { list ->
            val key = uri.toString()
            val old = list.items.firstOrNull { it.uri == key }
            val entry = old?.copy(name = name, pageCount = pageCount) ?: Recent(key, name, pageCount)
            val all = listOf(entry) + list.items.filter { it.uri != key }
            dropped = all.drop(MAX)
            RecentList(all.take(MAX))
        }
        dropped.forEach(::forget)
    }

    suspend fun moved(uri: Uri, position: Position) {
        val key = uri.toString()
        store.updateData { list ->
            val existing = list.items.firstOrNull { it.uri == key }
            if (existing == null || existing.position == position) return@updateData list
            RecentList(list.items.map { if (it.uri == key) it.copy(position = position) else it })
        }
    }

    suspend fun remove(uri: Uri) {
        var removed: Recent? = null
        val key = uri.toString()
        store.updateData { list ->
            removed = list.items.firstOrNull { it.uri == key }
            RecentList(list.items.filter { it.uri != key })
        }
        removed?.let(::forget)
    }

    /** Where [uri]'s cover is kept, if it has one yet */
    fun cover(uri: String): File = File(covers, digest(uri) + ".webp")

    suspend fun saveCover(uri: Uri, write: (OutputStream) -> Unit) {
        val key = uri.toString()
        withContext(Dispatchers.IO) {
            covers.mkdirs()
            val atomic = AtomicFile(cover(key))
            val out = atomic.startWrite()
            try {
                write(out)
                atomic.finishWrite(out)
            } catch (e: Exception) {
                atomic.failWrite(out)
                throw e
            }
        }
        store.updateData { list ->
            RecentList(list.items.map { if (it.uri == key) it.copy(cover = it.cover + 1) else it })
        }
    }

    /**
     * Keeps the grant to read [uri], and to write it where the provider allows, so it opens again
     * after a restart; not every grant can be kept
     */
    fun keepGrant(uri: Uri) {
        val resolver = context.contentResolver
        for (flags in intArrayOf(READ or WRITE, READ)) {
            try {
                resolver.takePersistableUriPermission(uri, flags)
                return
            } catch (_: SecurityException) {
            }
        }
    }

    private fun forget(recent: Recent) {
        cover(recent.uri).delete()
        val uri = recent.uri.toUri()
        val kept = context.contentResolver.persistedUriPermissions.firstOrNull { it.uri == uri } ?: return
        val flags = (if (kept.isReadPermission) READ else 0) or (if (kept.isWritePermission) WRITE else 0)
        try {
            context.contentResolver.releasePersistableUriPermission(uri, flags)
        } catch (_: SecurityException) {
        }
    }

    companion object {
        /** Far below the grants Android lets an app keep */
        private const val MAX = 60
        private const val READ = Intent.FLAG_GRANT_READ_URI_PERMISSION
        private const val WRITE = Intent.FLAG_GRANT_WRITE_URI_PERMISSION

        // Holds the application's context only, which lives as long
        @SuppressLint("StaticFieldLeak")
        @Volatile
        private var instance: Recents? = null

        /** One per process, as DataStore requires one instance per file. */
        fun get(context: Context): Recents = instance ?: synchronized(this) {
            instance ?: Recents(context.applicationContext).also { instance = it }
        }

        @OptIn(ExperimentalStdlibApi::class)
        private fun digest(text: String): String =
            MessageDigest.getInstance("SHA-256").digest(text.encodeToByteArray()).toHexString(endIndex = 16)
    }
}
