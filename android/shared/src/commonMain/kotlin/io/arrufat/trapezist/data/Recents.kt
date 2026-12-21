package io.arrufat.trapezist.data

import androidx.compose.ui.graphics.ImageBitmap
import io.arrufat.trapezist.Place
import io.arrufat.trapezist.Platform
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.flow.map
import kotlinx.serialization.Serializable

/** Reading position: 0-based [page] and vertical fraction [offset] (`0f..1f`) down the page. */
@Serializable
data class Position(val page: Int = 0, val offset: Float = 0f)

/** Entry in the recent documents list; [uri] stores [Place.key] and [cover] is a cache-busting revision. */
@Serializable
data class Recent(
    val uri: String,
    val name: String,
    val pageCount: Int,
    val position: Position = Position(),
    val cover: Int = 0,
) {
    val place: Place get() = Place(uri)

    /** Reading progress fraction in `0f..1f` inclusive of the current page. */
    val progress: Float get() = if (pageCount > 0) (position.page + 1f) / pageCount else 0f
}

/** Serializable wrapper for the recent documents list. */
@Serializable
data class RecentList(val items: List<Recent> = emptyList())

/** Manages recently opened documents (most recent first), their covers, reading positions, and URI grants. */
class Recents(private val platform: Platform) {
    private val store = platform.recentList

    val items: Flow<List<Recent>> = store.data.map { it.items }

    suspend fun find(place: Place): Recent? = items.first().firstOrNull { it.uri == place.key }

    /** Moves [place] to the front, preserving its saved reading position, and evicts entries past [MAX]. */
    suspend fun opened(place: Place, name: String, pageCount: Int) {
        var dropped = emptyList<Recent>()
        store.update { list ->
            val old = list.items.firstOrNull { it.uri == place.key }
            val entry = old?.copy(name = name, pageCount = pageCount) ?: Recent(place.key, name, pageCount)
            val all = listOf(entry) + list.items.filter { it.uri != place.key }
            dropped = all.drop(MAX)
            RecentList(all.take(MAX))
        }
        dropped.forEach { forget(it) }
    }

    suspend fun moved(place: Place, position: Position) {
        store.update { list ->
            val existing = list.items.firstOrNull { it.uri == place.key }
            if (existing == null || existing.position == position) return@update list
            RecentList(list.items.map { if (it.uri == place.key) it.copy(position = position) else it })
        }
    }

    suspend fun remove(place: Place) {
        var removed: Recent? = null
        store.update { list ->
            removed = list.items.firstOrNull { it.uri == place.key }
            RecentList(list.items.filter { it.uri != place.key })
        }
        removed?.let { forget(it) }
    }

    suspend fun hasCover(place: Place): Boolean = platform.hasCover(place)

    suspend fun saveCover(place: Place, cover: ImageBitmap) {
        platform.saveCover(place, cover)
        store.update { list ->
            RecentList(list.items.map { if (it.uri == place.key) it.copy(cover = it.cover + 1) else it })
        }
    }

    fun keepGrant(place: Place) = platform.keepGrant(place)

    private suspend fun forget(recent: Recent) {
        platform.deleteCover(recent.place)
        platform.releaseGrant(recent.place)
    }

    private companion object {
        // Safely below Android's per-app persistable URI permission quota.
        const val MAX = 60
    }
}
