package io.arrufat.trapezist.data

import kotlinx.coroutines.flow.Flow
import kotlinx.serialization.Serializable
import kotlinx.serialization.json.Json

/** Persistent JSON-backed store for a single serialized value. */
interface JsonStore<T> {
    val data: Flow<T>

    suspend fun update(transform: (T) -> T)
}

/** Shared JSON codec for persistent stores; ignores unknown keys and coerces removed enum values to defaults. */
val StoreJson = Json {
    ignoreUnknownKeys = true
    coerceInputValues = true
}

/** Checkpoint metadata linking a source document [uri] to its recovered working copy [path]. */
@Serializable
data class Recovery(
    val uri: String,
    val path: String,
    val name: String,
    val size: Long? = null,
    val modified: Long? = null,
)
