package io.arrufat.trapezist.data

import kotlinx.coroutines.flow.Flow

/** A value kept as JSON between runs: in a DataStore file on Android, in localStorage on the web */
interface JsonStore<T> {
    val data: Flow<T>

    suspend fun update(transform: (T) -> T)
}
