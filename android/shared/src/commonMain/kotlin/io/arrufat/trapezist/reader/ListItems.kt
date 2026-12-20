package io.arrufat.trapezist.reader

import io.arrufat.trapezist.core.ListKind

// List items in edited text, each a paragraph (text between "\n") starting with a marker:
// the core's rules, as src/core/Document/lists.zig has them, for the field to apply as it is
// typed in, which on the web can't wait for the core's worker. Offsets are UTF-16 units: a
// marker's characters are all of one unit.

private const val Bullet = "• "

/** The marker a paragraph starts with: its [length] with the spaces after it, and its [kind] */
internal data class ListMarker(val length: Int, val kind: ListKind)

/**
 * The marker starting list item [text] from [start] until [end], with the spaces after it: a
 * bullet or dash, or a number, letter or roman numeral with "." or ")"; null if it starts none
 */
internal fun listMarker(text: CharSequence, start: Int, end: Int): ListMarker? {
    if (end - start < 2) return null
    val bullet = text[start] in "•◦–-*▪‣●"
    var i = start + if (bullet) 1 else 0
    if (!bullet) {
        while (i < end && i - start < 6 && text[i].isAsciiLetterOrDigit()) i++
        if (i == start || i >= end || (text[i] != '.' && text[i] != ')')) return null
        val label = text.subSequence(start, i)
        val number = label.all { it in '0'..'9' }
        val roman = label.all { it in "ivxlcIVXLC" }
        if (!number && !roman && label.length != 1) return null
        i++
    }
    if (i >= end || (text[i] != ' ' && text[i] != '\t')) return null
    while (i < end && (text[i] == ' ' || text[i] == '\t')) i++
    return ListMarker(i - start, if (bullet) ListKind.Bulleted else ListKind.Numbered)
}

private fun Char.isAsciiLetterOrDigit() = this in 'a'..'z' || this in 'A'..'Z' || this in '0'..'9'

/** A paragraph from [start] until [end], its [marker]'s length with its spaces, 0 for none */
private class Paragraph(val start: Int, val end: Int, val marker: Int, val kind: ListKind) {
    /** Nothing but spaces after its marker */
    fun isEmpty(text: String) = (start + marker until end).all { text[it] == ' ' || text[it] == '\t' || text[it] == '\r' }

    /** A number's value, and what follows its digits: "." or ")" and the spaces */
    fun number(text: String): Pair<Int, String>? {
        if (kind != ListKind.Numbered) return null
        val head = text.substring(start, start + marker)
        val digits = head.takeWhile { it in '0'..'9' }
        if (digits.isEmpty()) return null
        return (digits.toIntOrNull() ?: Int.MAX_VALUE) to head.substring(digits.length)
    }

    companion object {
        fun of(text: String, start: Int, end: Int): Paragraph {
            val m = listMarker(text, start, end)
            return Paragraph(start, end, m?.length ?: 0, m?.kind ?: ListKind.None)
        }

        fun at(text: String, at: Int): Paragraph {
            val pos = at.coerceIn(0, text.length)
            val start = text.lastIndexOf('\n', pos - 1) + 1
            val end = text.indexOf('\n', pos).let { if (it < 0) text.length else it }
            return of(text, start, end)
        }

        /** [text]'s paragraphs from the one starting at [from] */
        fun from(text: String, from: Int = 0): Sequence<Paragraph> = generateSequence(of(text, from, text.indexOf('\n', from).let { if (it < 0) text.length else it })) { p ->
            if (p.end >= text.length) null else of(text, p.end + 1, text.indexOf('\n', p.end + 1).let { if (it < 0) text.length else it })
        }
    }
}

/** The kind of item the paragraph at [at] of [text] is */
internal fun listKindAt(text: String, at: Int): ListKind = Paragraph.at(text, at).kind

/** The length of the marker, with its spaces, the paragraph starting at [at] of [text] starts with; 0 for none */
internal fun markerLength(text: String, at: Int): Int = Paragraph.at(text, at).marker

/**
 * Turn [kind] items on for the paragraphs that [from] until [to] touches, replacing other
 * markers, or off if all are such items already. New numbers are 1: [listRenumbered] after.
 */
internal fun listToggled(text: String, from: Int, to: Int, kind: ListKind): List<Replacement> {
    val first = Paragraph.at(text, minOf(from, to)).start
    val last = Paragraph.at(text, maxOf(from, to)).end
    // Blank lines between the items stay so
    val several = Paragraph.at(text, minOf(from, to)).end < last
    val touched = Paragraph.from(text, first).takeWhile { it.start <= last }.filter { !(several && it.end == it.start) }.toList()
    val allOn = touched.all { it.kind == kind }
    return touched.mapNotNull { p ->
        when {
            allOn -> Replacement(p.start, p.start + p.marker, "")
            p.kind != kind -> Replacement(p.start, p.start + p.marker, if (kind == ListKind.Bulleted) Bullet else "1. ")
            else -> null
        }
    }
}

/**
 * Number each run of consecutive numbered items that [from] until [to], or the paragraph
 * after, takes part in: from the run's first number if it starts before them, else from 1.
 * Only numbers are renumbered, not letters.
 */
internal fun listRenumbered(text: String, from: Int, to: Int): List<Replacement> {
    val edits = mutableListOf<Replacement>()
    val first = Paragraph.at(text, minOf(from, to)).start
    val touchedEnd = Paragraph.at(text, maxOf(from, to)).end
    // The paragraph after counts too: removing an item renumbers those after it
    val last = if (touchedEnd < text.length) Paragraph.at(text, touchedEnd + 1).start else touchedEnd
    val all = Paragraph.from(text).toList()
    // The run being numbered: its next number, and its delimiter
    var next: Int? = null
    var delimiter = '.'
    var inRun = false
    for ((i, p) in all.withIndex()) {
        if (p.kind != ListKind.Numbered) {
            inRun = false
            next = null
            continue
        }
        if (!inRun) {
            inRun = true
            // A run is renumbered only if it reaches the touched paragraphs
            val end = all.drop(i).takeWhile { it.kind == ListKind.Numbered }.last().start
            if (p.start > last || end < first) continue
            val number = p.number(text)
            next = if (p.start < first && number != null) number.first else 1
            delimiter = if (number?.second?.firstOrNull() == ')') ')' else '.'
        }
        val n = next ?: continue
        next = n + 1
        val number = p.number(text) ?: continue
        val want = "$n$delimiter${number.second.drop(1)}"
        if (text.substring(p.start, p.start + p.marker) != want) edits += Replacement(p.start, p.start + p.marker, want)
    }
    return edits
}

/**
 * Enter at [caret] with nothing selected: in an item, starts the next one, or ends the list on
 * an empty one, removing its marker; null if not in an item
 */
internal fun listEnter(text: String, caret: Int): Replacement? {
    val p = Paragraph.at(text, caret)
    if (p.marker == 0 || caret < p.start + p.marker) return null
    if (p.isEmpty(text)) return Replacement(p.start, p.end, "")
    val own = text.substring(p.start, p.start + p.marker)
    val number = p.number(text)
    val next = when {
        number != null -> "${number.first + 1}${number.second}"
        // "a)" goes on to "b)"
        p.kind == ListKind.Numbered && own[0].isAsciiLetterOrDigit() && !own[0].isDigit() && own.length > 1 &&
            (own[1] == '.' || own[1] == ')') && own[0] != 'z' && own[0] != 'Z' -> "${own[0] + 1}${own.substring(1)}"
        else -> own
    }
    return Replacement(caret, caret, "\n$next")
}

/** Backspace at [caret] with nothing selected: removes the marker it follows; null if it follows none */
internal fun listBackspace(text: String, caret: Int): Replacement? {
    val p = Paragraph.at(text, caret)
    if (p.marker == 0 || caret != p.start + p.marker) return null
    return Replacement(p.start, p.start + p.marker, "")
}
