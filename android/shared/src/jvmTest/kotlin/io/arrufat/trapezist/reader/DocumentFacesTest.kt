package io.arrufat.trapezist.reader

import io.arrufat.trapezist.core.DocumentFont
import io.arrufat.trapezist.core.TextFont
import kotlin.test.Test
import kotlin.test.assertEquals

class DocumentFacesTest {
    private fun font(id: Int, family: String, bold: Boolean = false, italic: Boolean = false, standard: TextFont? = TextFont.Serif) =
        DocumentFont(id, "PS$id", family, standard, bold, italic, hasFile = false)

    @Test
    fun familiesAreListedOnceEachInTheOrderTheDocumentUsesThem() {
        val families = documentFamilies(
            listOf(
                font(9, "Times", bold = true),
                font(4, "Helvetica", standard = TextFont.Sans),
                font(7, "Times"),
                font(12, "times", italic = true),
                font(3, "Courier", standard = TextFont.Mono),
            ),
        )
        assertEquals(listOf("Times", "Helvetica", "Courier"), families.map { it.name })
        assertEquals(listOf(TextFont.Serif, TextFont.Sans, TextFont.Mono), families.map { it.family })
        // Text set in a family takes its regular face
        assertEquals(7, families[0].id)
        assertEquals(listOf(9, 7, 12), families[0].ids)
    }

    @Test
    fun aFamilyWithoutARegularFaceTakesItsFirst() {
        val families = documentFamilies(listOf(font(5, "Times", italic = true), font(6, "Times", bold = true)))
        assertEquals(5, families.single().id)
    }

    @Test
    fun textSetInADocumentFamilySendsItsFontAndNoName() {
        val plain = Look(TextFont.Sans, "Helvetica", 12f, 0xFF000000.toInt())
        val times = DocFamily("Times", TextFont.Serif, 7, listOf(7, 9))
        val run = RichText("ab", List(2) { plain }).restyled { it.withDocumentFamily(times) }.runs().single()
        assertEquals(7, run.documentFont)
        assertEquals(null, run.familyName)
        assertEquals(null, run.family)
        // Another family after it drops the document's font
        val named = RichText("ab", List(2) { plain.withDocumentFamily(times) }).restyled { it.withFamilyName("DejaVu Sans", null) }.runs().single()
        assertEquals(null, named.documentFont)
        assertEquals("DejaVu Sans", named.familyName)
    }
}
