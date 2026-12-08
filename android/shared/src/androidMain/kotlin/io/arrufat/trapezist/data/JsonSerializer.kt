package io.arrufat.trapezist.data

import androidx.datastore.core.CorruptionException
import androidx.datastore.core.Serializer
import java.io.InputStream
import java.io.OutputStream
import kotlinx.serialization.ExperimentalSerializationApi
import kotlinx.serialization.KSerializer
import kotlinx.serialization.SerializationException
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.decodeFromStream
import kotlinx.serialization.json.encodeToStream

@OptIn(ExperimentalSerializationApi::class)
internal class JsonSerializer<T>(
    private val serializer: KSerializer<T>,
    override val defaultValue: T,
) : Serializer<T> {
    private val json = Json {
        ignoreUnknownKeys = true
        // An enum value the app no longer has reads as the default
        coerceInputValues = true
    }

    override suspend fun readFrom(input: InputStream): T = try {
        json.decodeFromStream(serializer, input)
    } catch (e: SerializationException) {
        throw CorruptionException("Corrupt JSON store", e)
    }

    override suspend fun writeTo(t: T, output: OutputStream) {
        json.encodeToStream(serializer, t, output)
    }
}
