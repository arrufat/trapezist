package io.arrufat.trapezist.reader

import io.arrufat.trapezist.core.DocumentFamily
import io.arrufat.trapezist.core.DocumentFont
import io.arrufat.trapezist.core.ListKind
import io.arrufat.trapezist.core.StyleRun
import io.arrufat.trapezist.core.TextBlock
import io.arrufat.trapezist.core.TextFont
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertNull
import kotlin.test.assertTrue

class RichTextTest {
    private val black = 0xFF000000.toInt()
    private val red = 0xFFE01C24.toInt()
    private val plain = Look(TextFont.Serif, "Times", 12f, black)
    private val bold = plain.copy(bold = true)

    private fun rich(text: String, start: Int = text.length, end: Int = start) =
        RichText(text, List(text.length) { plain }, start, end)

    @Test
    fun typedTextTakesThePreviousCharactersLook() {
        val t = RichText("ab", listOf(plain, bold), 2).edited("abc", 3, 3)
        assertEquals(listOf(plain, bold, bold), t.looks)
    }

    @Test
    fun typedTextTakesThePendingLook() {
        val t = rich("ab", 1).edited("aXb", 2, 2, typing = bold)
        assertEquals(listOf(plain, bold, plain), t.looks)
    }

    @Test
    fun deletedTextDropsItsLooks() {
        val t = RichText("abc", listOf(plain, bold, plain), 0, 3).edited("ac", 1, 1)
        assertEquals(listOf(plain, plain), t.looks)
    }

    @Test
    fun replacedSelectionTakesTheLookBeforeIt() {
        val t = RichText("abcd", listOf(plain, bold, bold, plain), 1, 3).edited("aXd", 2, 2)
        assertEquals(listOf(plain, plain, plain), t.looks)
    }

    @Test
    fun restyleAppliesToSelectionOrAll() {
        val some = rich("abcd", 1, 3).restyled { it.copy(bold = true) }
        assertEquals(listOf(false, true, true, false), some.looks.map { it.bold })
        val all = rich("abcd", 2).restyled { it.withSize(20f) }
        assertTrue(all.looks.all { it.size == 20f && it.sizeChanged })
    }

    @Test
    fun runsMergeLooksAndSendOnlyChangedFamilySizeColour() {
        val t = rich("abcd", 1, 3).restyled { it.copy(bold = true).withColor(red) }
        assertEquals(
            listOf(
                StyleRun(0, 1, bold = false, italic = false, underline = false, strikethrough = false),
                StyleRun(1, 2, color = red, bold = true, italic = false, underline = false, strikethrough = false),
                StyleRun(3, 1, bold = false, italic = false, underline = false, strikethrough = false),
            ),
            t.runs(),
        )
        val named = rich("ab").restyled { it.withFamilyName("DejaVu Sans", null) }.runs().single()
        assertEquals("DejaVu Sans", named.familyName)
        assertNull(named.family)
        val standard = rich("ab").restyled { it.withFamily(TextFont.Mono) }.runs().single()
        assertEquals(TextFont.Mono, standard.family)
        assertNull(standard.familyName)
    }

    @Test
    fun runsCountCodePoints() {
        val text = "a\uD83D\uDE00b"
        val t = RichText(text, listOf(plain, bold, bold, plain))
        assertEquals(listOf(0 to 1, 1 to 1, 2 to 1), t.runs().map { it.start to it.length })
    }

    @Test
    fun looksFollowTheBlocksRuns() {
        val block = TextBlock(
            0f, 0f, 100f, 20f, 0f, 15f, "ab\uD83D\uDE00c", 12f, false, listOf(0f, 0f, 100f, 20f), null,
            TextFont.Sans, black, false, false,
            styles = listOf(
                StyleRun(0, 1, TextFont.Sans, "Arial", 12f, black, false, false, false, false, null),
                StyleRun(1, 3, TextFont.Sans, "Arial", 12f, red, true, false, true, false, red),
            ),
        )
        val looks = block.looks()
        assertEquals(5, looks.size)
        assertFalse(looks[0].bold)
        assertTrue(looks.drop(1).all { it.bold && it.underline && it.color == red && it.highlight == red })
    }

    @Test
    fun numberingThreeParagraphs() {
        val t = rich("one\ntwo\nthree", 0, 13).toggledList(ListKind.Numbered)
        assertEquals("1. one\n2. two\n3. three", t.text)
        assertEquals(t.text.length, t.looks.size)
        assertTrue(t.isList(ListKind.Numbered))
        val off = t.copy(start = 0, end = t.text.length).toggledList(ListKind.Numbered)
        assertEquals("one\ntwo\nthree", off.text)
    }

    @Test
    fun bulletsReplaceNumbers() {
        val t = rich("1. one\n2. two", 0, 13).toggledList(ListKind.Bulleted)
        assertEquals("• one\n• two", t.text)
    }

    @Test
    fun numberingContinuesARun() {
        val t = rich("1. one\n2. two\nthree", 15).toggledList(ListKind.Numbered)
        assertEquals("1. one\n2. two\n3. three", t.text)
        assertEquals(18, t.end)
    }

    @Test
    fun removingAnItemRenumbersTheRest() {
        val t = rich("1. one\n2. two\n3. three", 8).toggledList(ListKind.Numbered)
        assertEquals("1. one\ntwo\n1. three", t.text)
    }

    @Test
    fun markersAreTheCoresBulletsNumbersLettersAndRomanNumerals() {
        assertEquals(ListMarker(2, ListKind.Bulleted), listMarker("‣ a", 0, 3))
        assertEquals(ListMarker(4, ListKind.Numbered), listMarker("iv)\ta", 0, 5))
        assertEquals(ListMarker(3, ListKind.Numbered), listMarker("b. c", 0, 4))
        assertNull(listMarker("word. a", 0, 7))
        assertNull(listMarker("1.5", 0, 3))
        val t = rich("a) one", 6).edited("a) one\n", 7, 7)
        assertEquals("a) one\nb) ", t.text)
    }

    @Test
    fun enterStartsTheNextItem() {
        val before = rich("1. one\n2. two", 6)
        val t = before.edited("1. one\n\n2. two", 7, 7)
        assertEquals("1. one\n2. \n3. two", t.text)
        assertEquals(10, t.start)
        val bullets = rich("• one", 5).edited("• one\n", 6, 6)
        assertEquals("• one\n• ", bullets.text)
    }

    @Test
    fun enterOnAnEmptyItemEndsTheList() {
        val t = rich("• one\n• ", 8).edited("• one\n• \n", 9, 9)
        assertEquals("• one\n", t.text)
        assertEquals(6, t.start)
    }

    @Test
    fun backspaceAfterAMarkerRemovesIt() {
        val t = rich("1. one\n2. two\n3. x\n4. y", 10).edited("1. one\n2.two\n3. x\n4. y", 9, 9)
        assertEquals("1. one\ntwo\n1. x\n2. y", t.text)
        assertEquals(7, t.start)
    }

    @Test
    fun textSetInADocumentFamilySendsItsFontAndNoName() {
        val sans = Look(TextFont.Sans, "Helvetica", 12f, black)
        val face = { id: Int, bold: Boolean -> DocumentFont(id, "PS$id", "Times", TextFont.Serif, bold, false, hasFile = false) }
        val times = DocumentFamily("Times", TextFont.Serif, listOf(face(7, false), face(9, true)))
        val run = RichText("ab", List(2) { sans }).restyled { it.withDocumentFamily(times) }.runs().single()
        assertEquals(7, run.documentFont)
        assertEquals(null, run.familyName)
        assertEquals(null, run.family)
        // Another family after it drops the document's font
        val named = RichText("ab", List(2) { sans.withDocumentFamily(times) }).restyled { it.withFamilyName("DejaVu Sans", null) }.runs().single()
        assertEquals(null, named.documentFont)
        assertEquals("DejaVu Sans", named.familyName)
    }
}
