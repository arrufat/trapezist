package io.arrufat.trapezist.reader

import io.arrufat.trapezist.core.DocumentFamily
import io.arrufat.trapezist.core.ListKind
import io.arrufat.trapezist.core.StyleRun
import io.arrufat.trapezist.core.TextBlock
import io.arrufat.trapezist.core.TextFont

/**
 * Per-character style for edited text, tracking whether family, size, or color was modified.
 * [family] is null for non-standard named families; [documentFont] identifies an embedded document font.
 */
internal data class Look(
    val family: TextFont?,
    val familyName: String?,
    val size: Float,
    val color: Int,
    val bold: Boolean = false,
    val italic: Boolean = false,
    val underline: Boolean = false,
    val strikethrough: Boolean = false,
    /** ARGB highlight color, or null when unhighlighted. */
    val highlight: Int? = null,
    val familyChanged: Boolean = false,
    val sizeChanged: Boolean = false,
    val colorChanged: Boolean = false,
    val documentFont: Int? = null,
) {
    /** Returns a copy using standard [family]. */
    fun withFamily(family: TextFont) = copy(family = family, familyName = null, documentFont = null, familyChanged = true)

    /** Returns a copy using named family [name] and optional closest standard [family]. */
    fun withFamilyName(name: String, family: TextFont?) =
        copy(family = family, familyName = name, documentFont = null, familyChanged = true)

    /** Returns a copy using embedded document [family]. */
    fun withDocumentFamily(family: DocumentFamily) =
        copy(family = family.family, familyName = family.name, documentFont = family.id, familyChanged = true)

    fun withSize(size: Float) = copy(size = size, sizeChanged = true)

    fun withColor(color: Int) = copy(color = color, colorChanged = true)

    /** Copy with underline, strikethrough, and highlight cleared (for list markers). */
    val plain get() = copy(underline = false, strikethrough = false, highlight = null)
}

/** Per-UTF-16-unit styles for this block derived from its style runs. */
internal fun TextBlock.looks(): List<Look> {
    val fallback = Look(family, null, fontSize, color, bold, italic)
    val looks = MutableList(text.length) { fallback }
    var unit = 0
    var point = 0
    for (run in styles.sortedBy { it.start }) {
        while (point < run.start && unit < text.length) {
            unit += charCount(text, unit)
            point++
        }
        val look = Look(
            family = run.family,
            familyName = run.familyName,
            size = run.size ?: fontSize,
            color = run.color ?: color,
            bold = run.bold ?: bold,
            italic = run.italic ?: italic,
            underline = run.underline ?: false,
            strikethrough = run.strikethrough ?: false,
            highlight = run.highlight,
            documentFont = run.documentFont,
        )
        repeat(run.length) {
            if (unit >= text.length) return@repeat
            val n = charCount(text, unit)
            for (k in 0 until n) looks[unit + k] = look
            unit += n
            point++
        }
    }
    return looks
}

private fun charCount(text: String, at: Int) =
    if (text[at].isHighSurrogate() && at + 1 < text.length && text[at + 1].isLowSurrogate()) 2 else 1

/** Editable text paired with per-UTF-16-unit [looks] and selection range `[start, end)`. */
internal data class RichText(
    val text: String,
    val looks: List<Look>,
    val start: Int = text.length,
    val end: Int = start,
) {
    init {
        require(looks.size == text.length) { "a look per character" }
    }

    val collapsed get() = start == end

    /**
     * Applies a text edit with new selection [newStart]..[newEnd], handling list Enter/Backspace
     * and styling inserted text with [typing] or the adjacent style.
     */
    fun edited(newText: String, newStart: Int, newEnd: Int, typing: Look? = null): RichText {
        enteredInList(newText, newStart, newEnd)?.let { return it }
        backspacedInList(newText, newStart, newEnd)?.let { return it }
        return synced(newText, newStart, newEnd, typing)
    }

    private fun synced(newText: String, newStart: Int, newEnd: Int, typing: Look? = null): RichText {
        if (newText == text) return copy(start = minOf(newStart, newEnd), end = maxOf(newStart, newEnd))
        var prefix = 0
        val shortest = minOf(text.length, newText.length)
        while (prefix < shortest && text[prefix] == newText[prefix]) prefix++
        var suffix = 0
        while (suffix < shortest - prefix && text[text.length - 1 - suffix] == newText[newText.length - 1 - suffix]) suffix++
        val inserted = newText.length - prefix - suffix
        val look = typing ?: looks.getOrNull(prefix - 1) ?: looks.getOrNull(prefix) ?: looks.lastOrNull()
        val newLooks = looks.subList(0, prefix) + List(inserted) { look!! } + looks.subList(text.length - suffix, text.length)
        return RichText(newText, newLooks, minOf(newStart, newEnd), maxOf(newStart, newEnd))
    }

    /** Applies [change] to the selected range, or all characters when collapsed. */
    fun restyled(change: (Look) -> Look): RichText {
        val (from, to) = if (collapsed) 0 to text.length else start to end
        return copy(looks = looks.mapIndexed { i, look -> if (i in from until to) change(look) else look })
    }

    /** Styles of the selected range, or the active insertion style when collapsed. */
    fun selectedLooks(): List<Look> =
        if (collapsed) listOfNotNull(looks.getOrNull(start - 1) ?: looks.getOrNull(start)) else looks.subList(start, end)

    /** Styles of the selected range, or all characters when collapsed. */
    fun targetLooks(): List<Look> = if (collapsed) looks else looks.subList(start, end)

    /** Merges adjacent equal styles into code-point [StyleRun]s for `Document.replaceText`. */
    fun runs(): List<StyleRun> {
        val runs = mutableListOf<StyleRun>()
        var unit = 0
        var point = 0
        while (unit < text.length) {
            val look = looks[unit]
            val from = point
            while (unit < text.length && looks[unit] == look) {
                unit += charCount(text, unit)
                point++
            }
            runs += StyleRun(
                start = from,
                length = point - from,
                family = look.family.takeIf { look.familyChanged && look.familyName == null },
                familyName = look.familyName.takeIf { look.familyChanged && look.documentFont == null },
                size = look.size.takeIf { look.sizeChanged },
                color = look.color.takeIf { look.colorChanged },
                bold = look.bold,
                italic = look.italic,
                underline = look.underline,
                strikethrough = look.strikethrough,
                highlight = look.highlight,
                documentFont = look.documentFont.takeIf { look.familyChanged },
            )
        }
        return runs
    }

    /** Whether every paragraph intersecting the selection has list kind [kind]. */
    fun isList(kind: ListKind): Boolean =
        touchedParagraphs().all { (listMarker(text, it.first, it.last + 1)?.kind ?: ListKind.None) == kind }

    private fun touchedParagraphs(): List<IntRange> = paragraphs(text).filter { p ->
        start <= p.last + 1 && (p.first < end || p.first == start)
    }

    /** Toggles list [kind] across paragraphs intersecting the selection and renumbers numbered runs. */
    fun toggledList(kind: ListKind): RichText = replaced(listToggled(text, start, end, kind)).renumbered()

    private fun renumbered(): RichText = replaced(listRenumbered(text, start, end))

    private fun enteredInList(newText: String, newStart: Int, newEnd: Int): RichText? {
        if (!collapsed || newStart != newEnd || newStart != start + 1) return null
        if (newText.length != text.length + 1 || newText[start] != '\n') return null
        val edit = listEnter(text, start) ?: return null
        if (!newText.regionMatches(0, text, 0, start) || !newText.regionMatches(newStart, text, start, text.length - start)) return null
        if (edit.end > edit.start) return replaced(listOf(edit)).renumbered()
        val item = text.lastIndexOf('\n', start - 1) + 1
        return synced(newText, newStart, newEnd)
            .replaced(listOf(Replacement(newStart, newStart, edit.text.drop(1))), looks.getOrNull(item))
            .renumbered()
    }

    private fun backspacedInList(newText: String, newStart: Int, newEnd: Int): RichText? {
        if (!collapsed || newStart != newEnd || newStart != start - 1 || start == 0) return null
        if (newText.length != text.length - 1) return null
        val edit = listBackspace(text, start) ?: return null
        if (!newText.regionMatches(0, text, 0, newStart) || !newText.regionMatches(newStart, text, start, text.length - start)) return null
        return replaced(listOf(edit)).renumbered()
    }

    /** Applies non-overlapping [edits], updating the selection and styling inserted text from [look] or adjacent text. */
    fun replaced(edits: List<Replacement>, look: Look? = null): RichText {
        if (edits.isEmpty()) return this
        var text = this.text
        var looks = this.looks
        var start = this.start
        var end = this.end
        for (e in edits.sortedByDescending { it.start }) {
            val inserted = look?.plain ?: if (e.end > e.start) looks[e.start] else (looks.getOrNull(e.start) ?: looks.getOrNull(e.start - 1))?.plain
            val newLooks = List(e.text.length) { inserted ?: Look(TextFont.Sans, null, 12f, 0xFF000000.toInt()) }
            text = text.substring(0, e.start) + e.text + text.substring(e.end)
            looks = looks.subList(0, e.start) + newLooks + looks.subList(e.end, looks.size)
            fun moved(at: Int) = when {
                at >= e.end -> at + e.text.length - (e.end - e.start)
                at > e.start -> e.start + e.text.length
                else -> at
            }
            start = moved(start)
            end = moved(end)
        }
        return RichText(text, looks, start, end)
    }
}

/** Half-open UTF-16 range `[start, end)` to replace with [text]. */
internal data class Replacement(val start: Int, val end: Int, val text: String)

/** Half-open UTF-16 ranges of paragraphs separated by `'\n'` in [text]. */
internal fun paragraphs(text: String): List<IntRange> {
    val result = mutableListOf<IntRange>()
    var from = 0
    while (true) {
        val nl = text.indexOf('\n', from)
        if (nl < 0) {
            result += from until text.length
            return result
        }
        result += from until nl
        from = nl + 1
    }
}
