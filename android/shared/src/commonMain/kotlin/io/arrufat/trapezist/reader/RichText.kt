package io.arrufat.trapezist.reader

import io.arrufat.trapezist.core.DocumentFamily
import io.arrufat.trapezist.core.ListKind
import io.arrufat.trapezist.core.StyleRun
import io.arrufat.trapezist.core.TextBlock
import io.arrufat.trapezist.core.TextFont

/**
 * How one character of edited text looks, and whether the user changed its family, size or
 * colour: only those changed are sent, so the rest keep their own embedded fonts. [family] is
 * null for a named family that isn't one of the standard three; [documentFont] the id of its
 * font among the document's, if it is in one.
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
    /** ARGB, null for none */
    val highlight: Int? = null,
    val familyChanged: Boolean = false,
    val sizeChanged: Boolean = false,
    val colorChanged: Boolean = false,
    val documentFont: Int? = null,
) {
    /** In [family], standard */
    fun withFamily(family: TextFont) = copy(family = family, familyName = null, documentFont = null, familyChanged = true)

    /** In the family named [name], [family] its closest standard one if known */
    fun withFamilyName(name: String, family: TextFont?) =
        copy(family = family, familyName = name, documentFont = null, familyChanged = true)

    /** In [family] of the document's fonts, its faces as the document embeds them */
    fun withDocumentFamily(family: DocumentFamily) =
        copy(family = family.family, familyName = family.name, documentFont = family.id, familyChanged = true)

    fun withSize(size: Float) = copy(size = size, sizeChanged = true)

    fun withColor(color: Int) = copy(color = color, colorChanged = true)

    /** As a list marker shows: the item's font, but no decoration */
    val plain get() = copy(underline = false, strikethrough = false, highlight = null)
}

/** The block's characters' looks, one per UTF-16 unit of its text, as its runs report them */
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

/**
 * Text being edited with each character's [looks], selected from [start] to [end] (UTF-16
 * offsets, [start] <= [end]). Its changes keep [looks] in step with [text].
 */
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
     * After the field's edit to [newText], selected from [newStart] to [newEnd]: inserted text
     * looks like [typing] if given, else like the character before it. Enter in a list item
     * starts the next item, or ends the list on an empty one; Backspace right after an item's
     * marker removes the marker.
     */
    fun edited(newText: String, newStart: Int, newEnd: Int, typing: Look? = null): RichText {
        listEnter(newText, newStart, newEnd)?.let { return it }
        listBackspace(newText, newStart, newEnd)?.let { return it }
        return synced(newText, newStart, newEnd, typing)
    }

    /** As [edited], without what lists do */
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

    /** The selected characters, or all when none is, changed by [change] */
    fun restyled(change: (Look) -> Look): RichText {
        val (from, to) = if (collapsed) 0 to text.length else start to end
        return copy(looks = looks.mapIndexed { i, look -> if (i in from until to) change(look) else look })
    }

    /** The selected characters changed by [change]; none when nothing is selected */
    fun restyledSelection(change: (Look) -> Look): RichText =
        if (collapsed) this else restyled(change)

    /** The selection's characters' looks, or the one typing would take when nothing is selected */
    fun selectedLooks(): List<Look> =
        if (collapsed) listOfNotNull(looks.getOrNull(start - 1) ?: looks.getOrNull(start)) else looks.subList(start, end)

    /** The selection's, or all characters' when nothing is selected */
    fun targetLooks(): List<Look> = if (collapsed) looks else looks.subList(start, end)

    /** As [StyleRun]s for `Document.replaceText`: offsets in code points, each run's looks merged */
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

    /** The paragraphs (between "\n") the selection touches, as `start until end` of their text */
    fun touchedParagraphs(): List<IntRange> = paragraphs(text).filter { p ->
        start <= p.last + 1 && (p.first < end || p.first == start)
    }

    /** Whether every paragraph the selection touches is a list item of [kind] */
    fun isList(kind: ListKind): Boolean =
        touchedParagraphs().all { listKindOf(text, it.first) == kind }

    /**
     * Each touched paragraph made a [kind] item, or, when all already are, plain again; numbered
     * items renumbered within their run
     */
    fun toggledList(kind: ListKind): RichText {
        val off = isList(kind)
        val edits = touchedParagraphs().map { p ->
            val marker = markerLength(text, p.first)
            Replacement(p.first, p.first + marker, if (off) "" else newMarker(kind))
        }
        return replaced(edits).renumbered()
    }

    /** Runs of consecutive numbered items numbered on from each run's first */
    fun renumbered(): RichText {
        val edits = mutableListOf<Replacement>()
        var next: Int? = null
        var delimiter = '.'
        for (p in paragraphs(text)) {
            val number = numberOf(text, p.first)
            if (number == null) {
                next = null
                continue
            }
            val digits = number.first
            if (next == null) {
                next = digits + 1
                delimiter = text[p.first + number.second]
                continue
            }
            val wanted = "$next$delimiter "
            val marker = markerLength(text, p.first)
            if (text.substring(p.first, p.first + marker) != wanted) edits += Replacement(p.first, p.first + marker, wanted)
            next++
        }
        return replaced(edits)
    }

    private fun listEnter(newText: String, newStart: Int, newEnd: Int): RichText? {
        if (newStart != newEnd || newText != text.substring(0, start) + "\n" + text.substring(end) || newStart != start + 1) return null
        val p = paragraphs(text).firstOrNull { start in it.first..it.last + 1 } ?: return null
        val marker = markerLength(text, p.first)
        if (marker == 0 || start < p.first + marker) return null
        if (collapsed && p.last + 1 == p.first + marker) {
            // Enter on an empty item ends the list
            return replaced(listOf(Replacement(p.first, p.first + marker, ""))).renumbered()
        }
        val next = nextMarker(text.substring(p.first, p.first + marker))
        val broken = synced(newText, newStart, newEnd)
        if (next == null) return broken
        return broken.replaced(listOf(Replacement(newStart, newStart, next)), looks.getOrNull(p.first)).renumbered()
    }

    private fun listBackspace(newText: String, newStart: Int, newEnd: Int): RichText? {
        if (!collapsed || newStart != newEnd || newStart != start - 1 || start == 0) return null
        if (newText != text.removeRange(start - 1, start)) return null
        val p = paragraphs(text).firstOrNull { start in it.first..it.last + 1 } ?: return null
        val marker = markerLength(text, p.first)
        if (marker == 0 || start != p.first + marker) return null
        return replaced(listOf(Replacement(p.first, p.first + marker, ""))).renumbered()
    }

    /**
     * [edits] (not overlapping) made, the selection moved along: text replacing other text
     * looks like the first character it replaces, inserted text like [look] or the character it
     * goes before, without decoration
     */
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

/** Text from [start] until [end] to become [text] */
internal data class Replacement(val start: Int, val end: Int, val text: String)

/** Each paragraph of [text] (between "\n"), as `start until end` */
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

private const val Bullet = "• "
private val BulletMarker = Regex("^[•◦–*-] ")
private val NumberMarker = Regex("^(\\d{1,4})([.)]) ")
private val LetterMarker = Regex("^([a-zA-Z]|[ivxlcdmIVXLCDM]{1,6})[.)] ")

/** The list marker's length (with its space) the paragraph at [at] of [text] starts with, 0 for none */
internal fun markerLength(text: String, at: Int): Int {
    val rest = text.substring(at, minOf(text.length, at + 12))
    for (r in listOf(BulletMarker, NumberMarker, LetterMarker)) r.find(rest)?.let { return it.value.length }
    return 0
}

/** What the paragraph at [at] of [text] is, by its marker */
internal fun listKindOf(text: String, at: Int): ListKind {
    val rest = text.substring(at, minOf(text.length, at + 12))
    return when {
        BulletMarker.containsMatchIn(rest) -> ListKind.Bulleted
        NumberMarker.containsMatchIn(rest) || LetterMarker.containsMatchIn(rest) -> ListKind.Numbered
        else -> ListKind.None
    }
}

/** The number of the numbered item at [at] of [text] and its digits' length, null if not one */
private fun numberOf(text: String, at: Int): Pair<Int, Int>? {
    val m = NumberMarker.find(text.substring(at, minOf(text.length, at + 12))) ?: return null
    return m.groupValues[1].toInt() to m.groupValues[1].length
}

private fun newMarker(kind: ListKind) = when (kind) {
    ListKind.None -> ""
    ListKind.Bulleted -> Bullet
    ListKind.Numbered -> "1. "
}

/** The marker for the item after one marked [marker], null if it has no obvious next */
private fun nextMarker(marker: String): String? {
    if (BulletMarker.matches(marker)) return marker
    NumberMarker.matchEntire(marker)?.let { return "${it.groupValues[1].toInt() + 1}${it.groupValues[2]} " }
    if (marker.length == 3 && marker[0].isLetter() && marker[0] != 'z' && marker[0] != 'Z') {
        return "${marker[0] + 1}${marker.substring(1)}"
    }
    return null
}
