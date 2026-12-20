package io.arrufat.trapezist.reader

import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import androidx.compose.ui.text.font.FontFamily
import io.arrufat.trapezist.core.Document
import io.arrufat.trapezist.core.DocumentFont
import io.arrufat.trapezist.core.TextFont
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext

/**
 * A family of the document's fonts, as the font menu lists it: [name] as people know it,
 * [family] its closest standard one, [id] the font text set in it takes (a regular face if it
 * has one) and [ids] all of its fonts.
 */
internal data class DocFamily(val name: String, val family: TextFont?, val id: Int, val ids: List<Int>)

/** [fonts]' families, one per name whatever its case, in the order the document first uses them */
internal fun documentFamilies(fonts: List<DocumentFont>): List<DocFamily> =
    fonts.groupBy { it.familyName.lowercase() }.values.map { faces ->
        val regular = faces.firstOrNull { !it.bold && !it.italic } ?: faces.first()
        DocFamily(faces.first().familyName, faces.first().family, regular.id, faces.map { it.id })
    }

/** [document]'s font families, and their faces as the editor shows them, each read once */
internal class DocumentFaces(private val document: Document) {
    var families by mutableStateOf<List<DocFamily>>(emptyList())
        private set
    private var fonts: List<DocumentFont>? = null
    private val faces = mutableMapOf<String, FontFamily?>()

    suspend fun load() {
        if (fonts != null) return
        val all = document.documentFonts()
        fonts = all
        families = documentFamilies(all)
    }

    /** The family named [name]'s faces, from the programs the document embeds; null if none shows */
    suspend fun face(name: String): FontFamily? = faces.getOrPut(name.lowercase()) {
        val programs = fonts.orEmpty().filter { it.hasFile && it.familyName.equals(name, ignoreCase = true) }.mapNotNull { f ->
            document.documentFontFile(f.id)?.let { FontProgram(it, f.bold, f.italic) }
        }
        if (programs.isEmpty()) null else withContext(Dispatchers.Default) { fontFamilyFromPrograms(programs) }
    }
}
