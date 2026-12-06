package io.arrufat.trapezist.data

import android.annotation.SuppressLint
import android.content.Context
import androidx.datastore.core.DataMigration
import androidx.datastore.core.DataStore
import androidx.datastore.core.DataStoreFactory
import androidx.datastore.core.handlers.ReplaceFileCorruptionHandler
import io.arrufat.trapezist.core.Markup
import java.io.File
import kotlinx.coroutines.flow.Flow
import kotlinx.serialization.Serializable

/** MuPDF's own text size for books, in points */
const val DefaultTextSize = 12f

val TextSizes = 8f..32f

enum class Spreads {
    /** Two in landscape on a wide screen when most pages are portrait. */
    Auto,
    Single,
    Pairs,

    /** First page alone as a cover, then pairs. */
    Cover,
}

val MarkupColors = listOf(0xFFF5D42E, 0xFFF57800, 0xFFE01C24, 0xFFBF61D9, 0xFF3685E3, 0xFF33D17A).map { it.toInt() }
val PenColors = listOf(0xFF241F31, 0xFFE01C24, 0xFF3685E3, 0xFF33D17A, 0xFFF57800, 0xFFBF61D9).map { it.toInt() }

/** Stroke widths in points. */
val PenWidths = listOf(1f, 2f, 4f, 8f)

@Serializable
data class Settings(
    val textSize: Float = DefaultTextSize,
    val spreads: Spreads = Spreads.Auto,
    val markKind: Markup = Markup.Highlight,
    val markColor: Int = MarkupColors[0],
    val penWidth: Float = PenWidths[1],
    val penColor: Int = PenColors[0],
)

class SettingsStore private constructor(context: Context) {
    private val store: DataStore<Settings> = DataStoreFactory.create(
        serializer = JsonSerializer(Settings.serializer(), Settings()),
        corruptionHandler = ReplaceFileCorruptionHandler { Settings() },
        migrations = listOf(LegacySettingsMigration(context)),
        produceFile = { File(context.filesDir, "settings.json") },
    )

    val data: Flow<Settings> = store.data

    suspend fun update(transform: (Settings) -> Settings) {
        store.updateData(transform)
    }

    companion object {
        // Holds the application context only
        @SuppressLint("StaticFieldLeak")
        @Volatile
        private var instance: SettingsStore? = null

        /** One per process, as DataStore requires one instance per file. */
        fun get(context: Context): SettingsStore = instance ?: synchronized(this) {
            instance ?: SettingsStore(context.applicationContext).also { instance = it }
        }
    }
}

private class LegacySettingsMigration(private val context: Context) : DataMigration<Settings> {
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
