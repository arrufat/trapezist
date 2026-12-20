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
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.launch
import kotlinx.coroutines.sync.Semaphore
import kotlinx.coroutines.sync.withPermit
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.withContext
import kotlinx.io.IOException
import kotlin.coroutines.coroutineContext

/** What MuPDF may keep per document searched: only text is read */
private const val StoreBytes = 8L * 1024 * 1024

/** Documents kept open between searches: the first searched, as each search goes in the same order */
private const val OpenMax = 8

/** Documents searched at once, each on its own thread on Android */
private const val Parallel = 3

/** Pages searched a call */
private const val PagesPerCall = 32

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

        /** Matches by page, for each query searched, with its options */
        val past = LinkedHashMap<Pair<String, SearchOptions>, Map<Int, Int>>()
    }

    private val entries = mutableMapOf<String, Entry>()

    /** The documents kept open */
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
    var invalidRegex by mutableStateOf(false)
        private set

    /** Searches [recents], a few at once in that order, for [query]; cancelled by the next */
    suspend fun search(recents: List<Recent>, query: String, options: SearchOptions) {
        val key = query to options
        found.clear()
        searched = 0
        failed = 0
        invalidRegex = false
        total = recents.size
        running = true
        try {
            val slots = Semaphore(Parallel)
            coroutineScope {
                for (recent in recents) launch { slots.withPermit { searchRecent(recent, key) } }
            }
        } finally {
            running = false
        }
    }

    private sealed interface SearchOutcome {
        class Matches(val pages: Map<Int, Int>) : SearchOutcome
        data object Failed : SearchOutcome
        data object InvalidRegex : SearchOutcome
    }

    /** [recent] searched for [key]'s query, or found again from before */
    private suspend fun searchRecent(recent: Recent, key: Pair<String, SearchOptions>) {
        if (invalidRegex) return
        val entry = entries.getOrPut(recent.uri) { Entry(recent.place) }
        val outcome = entry.past[key]?.let(SearchOutcome::Matches) ?: searchIn(entry, key.first, key.second)
        when (outcome) {
            SearchOutcome.InvalidRegex -> invalidRegex = true
            SearchOutcome.Failed -> failed++
            is SearchOutcome.Matches -> {
                // Most recent last, the oldest dropped
                entry.past.remove(key)
                entry.past[key] = outcome.pages
                if (entry.past.size > PastMax) entry.past.remove(entry.past.keys.first())
                if (outcome.pages.isNotEmpty()) {
                    found[recent.uri] = Found(outcome.pages.values.sum(), outcome.pages.keys.min())
                }
            }
        }
        searched++
    }

    /** Matches by page, [SearchOutcome.Failed] if it couldn't be opened, or [SearchOutcome.InvalidRegex] */
    private suspend fun searchIn(entry: Entry, query: String, options: SearchOptions): SearchOutcome {
        if (entry.failed) return SearchOutcome.Failed
        val shorter = entry.past.entries.lastOrNull { (k, _) -> narrows(k.first, k.second, query, options) }?.value
        // Not opened to search no pages
        if (shorter?.isEmpty() == true) return SearchOutcome.Matches(emptyMap())
        val (document, kept) = documentOf(entry) ?: return SearchOutcome.Failed
        try {
            return matchesIn(document, shorter, query, options)
        } finally {
            if (!kept) dispose(document)
        }
    }

    private suspend fun matchesIn(document: Document, shorter: Map<Int, Int>?, query: String, options: SearchOptions): SearchOutcome {
        val pages = shorter?.keys?.sorted()?.toIntArray() ?: IntArray(document.pageCount) { it }
        val matches = mutableMapOf<Int, Int>()
        // A batch a call, the search stopping between them as the query changes
        for (from in pages.indices step PagesPerCall) {
            coroutineContext.ensureActive()
            val batch = pages.copyOfRange(from, minOf(from + PagesPerCall, pages.size))
            val counts = try {
                document.countMatches(batch, query, options)
            } catch (_: IllegalArgumentException) {
                return SearchOutcome.InvalidRegex
            } catch (_: IOException) {
                continue
            }
            for (i in batch.indices) if (counts[i] > 0) matches[batch[i]] = counts[i]
        }
        return SearchOutcome.Matches(matches)
    }

    /**
     * [entry]'s document, opened if it isn't, and whether it's kept open: past [OpenMax], one opened
     * is only for this search, as evicting others would close each just before its turn comes again
     */
    private suspend fun documentOf(entry: Entry): Pair<Document, Boolean>? {
        entry.document?.let { return it to true }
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
        if (open.size >= OpenMax) return document to false
        entry.document = document
        open.addLast(entry)
        return document to true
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
        invalidRegex = false
    }

    private fun dispose(document: Document) {
        closing.launch { document.close() }
    }
}

/**
 * Whether [query] can only match where [prev] did, so need look nowhere else: as the core's
 * Search.start decides it, with the same options, beginning with it, ASCII letters in either
 * case unless [SearchOptions.matchCase]. Not for whole words, as "foo" isn't one in "foob".
 */
internal fun narrows(prev: String, prevOptions: SearchOptions, query: String, options: SearchOptions): Boolean {
    if (prevOptions != options || options.wholeWords || options.regex || query.length < prev.length) return false
    return prev.indices.all { i ->
        val a = prev[i]
        val b = query[i]
        a == b || (!options.matchCase && a.code < 128 && b.code < 128 && a.lowercaseChar() == b.lowercaseChar())
    }
}
