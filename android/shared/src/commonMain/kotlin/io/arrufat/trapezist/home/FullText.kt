package io.arrufat.trapezist.home

import androidx.compose.runtime.Stable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateMapOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import io.arrufat.trapezist.Documents
import io.arrufat.trapezist.Place
import io.arrufat.trapezist.core.Copy
import io.arrufat.trapezist.core.Document
import io.arrufat.trapezist.core.SearchOptions
import io.arrufat.trapezist.data.Recent
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.NonCancellable
import kotlinx.coroutines.launch
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.withContext
import kotlinx.io.IOException
import kotlin.coroutines.coroutineContext

/** What MuPDF may keep per document searched: only text is read */
private const val StoreBytes = 8L * 1024 * 1024

/** Documents kept open between searches, the latest searched */
private const val OpenMax = 8

/** Finished searches kept per document, for the queries typed before */
private const val PastMax = 16

/** A document holding the text: how many times, and the first page it's on */
class Found(val count: Int, val firstPage: Int)

/**
 * Home's search of the recent documents' text, as the desktop start page's: each document opens as
 * its turn comes, and what it held is kept by query, so a longer query looks again only where the
 * shorter one matched, and one typed before, as on backspace, is found again at once.
 */
@Stable
class FullText(
    private val documents: Documents,
    /** Where documents close, as that waits on them */
    private val closing: CoroutineScope,
    private val options: suspend () -> Document.Options,
) {
    private class Entry(val place: Place) {
        var document: Document? = null

        /** Couldn't be opened, as with a password */
        var failed = false

        /** Matches by page, for each query searched, by [key] */
        val past = LinkedHashMap<String, Map<Int, Int>>()
    }

    private val entries = mutableMapOf<String, Entry>()

    /** The documents open, least lately searched first */
    private val open = ArrayDeque<Entry>()

    /** Bumped as the documents close, for one opening meanwhile to close too */
    private var generation = 0

    /** Those holding the text, by URI; those without it, or not searched yet, are missing */
    val found = mutableStateMapOf<String, Found>()

    /** Those searched of [total], and those that couldn't be */
    var searched by mutableIntStateOf(0)
        private set
    var total by mutableIntStateOf(0)
        private set
    var failed by mutableIntStateOf(0)
        private set
    var running by mutableStateOf(false)
        private set

    /** Searches [recents], in that order, for [query]; cancelled by the next */
    suspend fun search(recents: List<Recent>, query: String, options: SearchOptions) {
        val key = key(query, options)
        found.clear()
        searched = 0
        failed = 0
        total = recents.size
        running = true
        try {
            for (recent in recents) {
                val entry = entries.getOrPut(recent.uri) { Entry(recent.place) }
                val pages = entry.past[key] ?: searchIn(entry, query, options)
                if (pages == null) {
                    failed++
                } else {
                    // Most recent last, the oldest dropped
                    entry.past.remove(key)
                    entry.past[key] = pages
                    if (entry.past.size > PastMax) entry.past.remove(entry.past.keys.first())
                    if (pages.isNotEmpty()) found[recent.uri] = Found(pages.values.sum(), pages.keys.min())
                }
                searched++
            }
        } finally {
            running = false
        }
    }

    /** Matches by page; null if it couldn't be opened */
    private suspend fun searchIn(entry: Entry, query: String, options: SearchOptions): Map<Int, Int>? {
        if (entry.failed) return null
        val document = documentOf(entry) ?: return null
        // Only where a query this one begins with matched; not for whole words, as "foo" isn't
        // one in "foob"
        val shorter = if (options.wholeWords) null else entry.past.entries.lastOrNull { (k, _) ->
            val (q, o) = unkey(k)
            o == options && query.startsWith(q, ignoreCase = !options.matchCase)
        }?.value
        val pages = shorter?.keys?.sorted() ?: (0 until document.pageCount).toList()
        val matches = mutableMapOf<Int, Int>()
        for (page in pages) {
            coroutineContext.ensureActive()
            val n = try {
                document.search(page, query, options).size
            } catch (_: IOException) {
                0
            }
            if (n > 0) matches[page] = n
        }
        return matches
    }

    /** [entry]'s document, opened if it isn't, closing the one least lately searched past [OpenMax] */
    private suspend fun documentOf(entry: Entry): Document? {
        entry.document?.let {
            open.remove(entry)
            open.addLast(entry)
            return it
        }
        val was = generation
        // Not left half open when the search moves on
        val document = withContext(NonCancellable) {
            var copy: Copy? = null
            try {
                copy = documents.fetch(entry.place)
                documents.open(copy, null, options().copy(maxStore = StoreBytes))
            } catch (_: IOException) {
                copy?.close()
                null
            }
        }
        if (document == null) {
            entry.failed = true
            return null
        }
        if (generation != was) {
            dispose(document)
            coroutineContext.ensureActive()
            return null
        }
        entry.document = document
        open.addLast(entry)
        while (open.size > OpenMax) {
            val oldest = open.removeFirst()
            oldest.document?.let(::dispose)
            oldest.document = null
        }
        return document
    }

    /** Closes the documents, keeping what they held for the queries searched */
    fun release() {
        generation++
        for (entry in open) {
            entry.document?.let(::dispose)
            entry.document = null
        }
        open.clear()
    }

    /** Closes the documents and forgets what they held, as the search ends */
    fun clear() {
        release()
        entries.clear()
        found.clear()
        searched = 0
        total = 0
        failed = 0
    }

    private fun dispose(document: Document) {
        closing.launch { document.close() }
    }

    private fun key(query: String, options: SearchOptions) = "${options.flags}:$query"

    private fun unkey(key: String): Pair<String, SearchOptions> {
        val flags = key.substringBefore(':').toInt()
        return key.substringAfter(':') to SearchOptions(flags and 1 != 0, flags and 2 != 0, flags and 4 != 0)
    }
}
