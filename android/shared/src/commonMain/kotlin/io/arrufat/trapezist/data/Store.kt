package io.arrufat.trapezist.data

import kotlinx.coroutines.flow.Flow
import kotlinx.serialization.json.Json

/** A value kept as JSON between runs: in a DataStore file on Android, in localStorage on the web */
interface JsonStore<T> {
    val data: Flow<T>

    suspend fun update(transform: (T) -> T)
}

/** How every [JsonStore] reads and writes its JSON */
internal val StoreJson = Json {
    ignoreUnknownKeys = true
    // An enum value the app no longer has reads as the default
    coerceInputValues = true
}
