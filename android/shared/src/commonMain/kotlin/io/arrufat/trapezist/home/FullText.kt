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
import kotlin.coroutines.coroutineContext
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.NonCancellable
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.launch
import kotlinx.coroutines.sync.Semaphore
import kotlinx.coroutines.sync.withPermit
import kotlinx.coroutines.withContext
import kotlinx.io.IOException

private const val StoreBytes = 8L * 1024 * 1024
private const val OpenMax = 8
private const val Parallel = 3
private const val PagesPerCall = 32
private const val PastMax = 16

/** Match summary for a single document: total match [count] and 0-based [firstPage]. */
class Found(val count: Int, val firstPage: Int)

/**
 * Full-text search across recent documents with per-document query caching and prefix narrowing.
 */
@Stable
class FullText(
    private val documents: Documents,
    private val closing: CoroutineScope,
    private val options: suspend () -> Document.Options,
) {
    private class Entry(val place: Place) {
        var document: Document? = null
        var failed = false
        val past = LinkedHashMap<Pair<String, SearchOptions>, Map<Int, Int>>()
    }

    private val entries = mutableMapOf<String, Entry>()
    private val open = ArrayDeque<Entry>()
    private var generation = 0

    /** Matches indexed by [Recent.uri]; entries with zero matches or not yet searched are absent. */
    val found = mutableStateMapOf<String, Found>()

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

    /** Searches [recents] concurrently (up to [Parallel]) for [query] with [options]. */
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

    private suspend fun searchRecent(recent: Recent, key: Pair<String, SearchOptions>) {
        if (invalidRegex) return
        val entry = entries.getOrPut(recent.uri) { Entry(recent.place) }
        val outcome = entry.past[key]?.let(SearchOutcome::Matches) ?: searchIn(entry, key.first, key.second)
        when (outcome) {
            SearchOutcome.InvalidRegex -> invalidRegex = true
            SearchOutcome.Failed -> failed++
            is SearchOutcome.Matches -> {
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

    private suspend fun searchIn(entry: Entry, query: String, options: SearchOptions): SearchOutcome {
        if (entry.failed) return SearchOutcome.Failed
        val shorter = entry.past.entries.lastOrNull { (k, _) -> narrows(k.first, k.second, query, options) }?.value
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

    private suspend fun documentOf(entry: Entry): Pair<Document, Boolean>? {
        entry.document?.let { return it to true }
        val was = generation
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

    /** Closes cached open documents while retaining per-query match history. */
    fun release() {
        generation++
        for (entry in open) {
            entry.document?.let(::dispose)
            entry.document = null
        }
        open.clear()
    }

    /** Closes all open documents and clears cached match history and counters. */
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
 * Returns `true` if [query] can only match pages already matched by [prev] under the same options
 * (ASCII case-insensitive prefix check when `matchCase` is false; disabled for whole-word/regex).
 */
internal fun narrows(prev: String, prevOptions: SearchOptions, query: String, options: SearchOptions): Boolean {
    if (prevOptions != options || options.wholeWords || options.regex || query.length < prev.length) return false
    return prev.indices.all { i ->
        val a = prev[i]
        val b = query[i]
        a == b || (!options.matchCase && a.code < 128 && b.code < 128 && a.lowercaseChar() == b.lowercaseChar())
    }
}
