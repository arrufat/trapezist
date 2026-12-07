package io.arrufat.trapezist.data

import android.content.Context
import androidx.datastore.core.DataMigration
import androidx.datastore.core.DataStore
import androidx.datastore.core.DataStoreFactory
import androidx.datastore.core.handlers.ReplaceFileCorruptionHandler
import io.arrufat.trapezist.core.Markup
import java.io.File
import kotlinx.coroutines.flow.Flow
import kotlinx.serialization.KSerializer

/** A DataStore of JSON in the app's files; one per file and process, as DataStore requires */
internal class DataStoreJson<T>(
    context: Context,
    name: String,
    serializer: KSerializer<T>,
    default: T,
    migrations: List<DataMigration<T>> = emptyList(),
) : JsonStore<T> {
    private val store: DataStore<T> = DataStoreFactory.create(
        serializer = JsonSerializer(serializer, default),
        corruptionHandler = ReplaceFileCorruptionHandler { default },
        migrations = migrations,
        produceFile = { File(context.filesDir, "$name.json") },
    )

    override val data: Flow<T> = store.data

    override suspend fun update(transform: (T) -> T) {
        store.updateData(transform)
    }
}

/** Settings from before DataStore, in SharedPreferences */
internal class LegacySettingsMigration(private val context: Context) : DataMigration<Settings> {
    private val prefs by lazy { context.getSharedPreferences("settings", Context.MODE_PRIVATE) }

    override suspend fun shouldMigrate(currentData: Settings): Boolean = prefs.all.isNotEmpty()

    override suspend fun migrate(currentData: Settings): Settings = currentData.copy(
        textSize = prefs.getFloat("text_size", currentData.textSize),
        spreads = prefs.getString("spreads", null)?.let { name -> Spreads.entries.firstOrNull { it.name == name } } ?: currentData.spreads,
        markKind = prefs.getString("mark_kind", null)?.let { name -> Markup.entries.firstOrNull { it.name == name } } ?: currentData.markKind,
        markColor = prefs.getInt("mark_color", currentData.markColor),
        penWidth = prefs.getFloat("pen_width", currentData.penWidth),
        penColor = prefs.getInt("pen_color", currentData.penColor),
    )

    override suspend fun cleanUp() {
        context.deleteSharedPreferences("settings")
    }
}

/** A recovery entry from before DataStore, in SharedPreferences */
internal class LegacyRecoveryMigration(private val context: Context) : DataMigration<Recovery?> {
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
