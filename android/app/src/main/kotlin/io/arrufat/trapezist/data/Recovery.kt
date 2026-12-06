package io.arrufat.trapezist.data

import android.annotation.SuppressLint
import android.content.Context
import androidx.datastore.core.DataMigration
import androidx.datastore.core.DataStore
import androidx.datastore.core.DataStoreFactory
import androidx.datastore.core.handlers.ReplaceFileCorruptionHandler
import java.io.File
import kotlinx.coroutines.flow.first
import kotlinx.serialization.Serializable
import kotlinx.serialization.builtins.nullable

@Serializable
data class Recovery(
    val uri: String,
    val path: String,
    val name: String,
    val size: Long? = null,
    val modified: Long? = null,
)

/** Persists a checkpointed document copy so a restarted process can recover unsaved edits. */
class RecoveryStore private constructor(context: Context) {
    private val store: DataStore<Recovery?> = DataStoreFactory.create(
        serializer = JsonSerializer(Recovery.serializer().nullable, null),
        corruptionHandler = ReplaceFileCorruptionHandler { null },
        migrations = listOf(LegacyRecoveryMigration(context)),
        produceFile = { File(context.filesDir, "recovery.json") },
    )

    suspend fun get(): Recovery? = store.data.first()

    suspend fun save(recovery: Recovery) {
        store.updateData { recovery }
    }

    suspend fun clear() {
        store.updateData { null }
    }

    companion object {
        @SuppressLint("StaticFieldLeak")
        @Volatile
        private var instance: RecoveryStore? = null

        fun get(context: Context): RecoveryStore = instance ?: synchronized(this) {
            instance ?: RecoveryStore(context.applicationContext).also { instance = it }
        }
    }
}

private class LegacyRecoveryMigration(private val context: Context) : DataMigration<Recovery?> {
    private val prefs by lazy { context.getSharedPreferences("recovery", Context.MODE_PRIVATE) }

    override suspend fun shouldMigrate(currentData: Recovery?): Boolean = prefs.all.isNotEmpty()

    override suspend fun migrate(currentData: Recovery?): Recovery? {
        val uri = prefs.getString("uri", null) ?: return currentData
        val path = prefs.getString("path", null) ?: return currentData
        return Recovery(
            uri = uri,
            path = path,
            name = prefs.getString("name", null).orEmpty(),
            size = prefs.getLong("size", -1).takeIf { it >= 0 },
            modified = prefs.getLong("modified", -1).takeIf { it >= 0 },
        )
    }

    override suspend fun cleanUp() {
        context.deleteSharedPreferences("recovery")
    }
}
