package io.arrufat.trapezist.reader

import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import androidx.compose.ui.text.font.FontFamily
import io.arrufat.trapezist.core.Document
import io.arrufat.trapezist.core.DocumentFamily
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext

/** [document]'s font families, as the font menu lists them, and their faces as the editor shows them, each read once */
internal class DocumentFaces(private val document: Document) {
    var families by mutableStateOf<List<DocumentFamily>>(emptyList())
        private set
    private var loaded = false
    private val faces = mutableMapOf<String, FontFamily?>()

    suspend fun load() {
        if (loaded) return
        families = document.documentFamilies()
        loaded = true
    }

    /** The family named [name]'s faces, from the programs the document embeds; null if none shows */
    suspend fun face(name: String): FontFamily? = faces.getOrPut(name.lowercase()) {
        val family = families.firstOrNull { it.name.equals(name, ignoreCase = true) }
        val programs = family?.faces.orEmpty().filter { it.hasFile }.mapNotNull { f ->
            document.documentFontFile(f.id)?.let { FontProgram(it, f.bold, f.italic) }
        }
        if (programs.isEmpty()) null else withContext(Dispatchers.Default) { fontFamilyFromPrograms(programs) }
    }
}
