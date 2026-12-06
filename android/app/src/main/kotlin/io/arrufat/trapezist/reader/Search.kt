package io.arrufat.trapezist.reader

import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.WindowInsets
import androidx.compose.foundation.layout.asPaddingValues
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.navigationBars
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.LazyListState
import androidx.compose.foundation.lazy.itemsIndexed
import androidx.compose.foundation.lazy.rememberLazyListState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.KeyboardActions
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.material3.Checkbox
import androidx.compose.material3.DropdownMenu
import androidx.compose.material3.DropdownMenuItem
import androidx.compose.material3.ExperimentalMaterial3ExpressiveApi
import androidx.compose.material3.FloatingToolbarDefaults
import androidx.compose.material3.HorizontalFloatingToolbar
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.IconButtonDefaults
import androidx.compose.material3.IconToggleButton
import androidx.compose.material3.LinearWavyProgressIndicator
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.material3.TextField
import androidx.compose.material3.TextFieldDefaults
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.Stable
import androidx.compose.runtime.derivedStateOf
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateListOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.saveable.listSaver
import androidx.compose.runtime.setValue
import androidx.compose.runtime.snapshotFlow
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.focus.focusRequester
import androidx.compose.ui.geometry.CornerRadius
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.geometry.Size
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.drawscope.DrawScope
import androidx.compose.ui.graphics.drawscope.Stroke
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.res.pluralStringResource
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.text.SpanStyle
import androidx.compose.ui.text.buildAnnotatedString
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.input.ImeAction
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.text.withStyle
import androidx.compose.ui.unit.dp
import io.arrufat.trapezist.R
import io.arrufat.trapezist.core.Document
import io.arrufat.trapezist.core.SearchMatch
import io.arrufat.trapezist.core.SearchOptions
import java.io.IOException
import kotlin.math.roundToInt
import kotlinx.coroutines.flow.first

/** Characters of context kept before a match in the results */
private const val ContextBefore = 32

/**
 * A search through the document: what is looked for, and the matches found so far, in page
 * order, one of them [current]. Only the query and its options are saved; the matches are
 * found again.
 */
@Stable
internal class SearchState(active: Boolean = false, query: String = "", options: SearchOptions = SearchOptions()) {
    var active by mutableStateOf(active)
    var query by mutableStateOf(query)
    var options by mutableStateOf(options)

    /** In page order, then reading order */
    val matches = mutableStateListOf<SearchMatch>()

    /** The index in [matches] of the one shown */
    var current by mutableStateOf<Int?>(null)
        private set

    /** Pages searched so far, of the document's */
    var scanned by mutableIntStateOf(0)
        private set

    var scanning by mutableStateOf(false)
        private set

    /** The matches on each page */
    val byPage: Map<Int, List<SearchMatch>> by derivedStateOf { matches.groupBy { it.page } }

    val currentMatch: SearchMatch? get() = current?.let { matches.getOrNull(it) }

    fun close() {
        active = false
        query = ""
        reset()
    }

    fun reset() {
        matches.clear()
        current = null
        scanned = 0
        scanning = false
    }

    /**
     * Searches every page, from [anchor] on and round to it again, a page at a time so
     * other calls get the document's thread in between. The first match found becomes
     * current and goes to [onFirst].
     */
    suspend fun scan(document: Document, anchor: Int, onFirst: (SearchMatch) -> Unit) {
        reset()
        val count = document.pageCount
        if (count == 0) return
        scanning = true
        try {
            for (k in 0 until count) {
                val page = (anchor + k) % count
                val found = try {
                    document.search(page, query, options)
                } catch (_: IOException) {
                    emptyList()
                }
                if (found.isNotEmpty()) {
                    val at = matches.indexOfFirst { it.page > page }.let { if (it < 0) matches.size else it }
                    matches.addAll(at, found)
                    val was = current
                    if (was == null) {
                        current = at
                        onFirst(found[0])
                    } else if (at <= was) {
                        current = was + found.size
                    }
                }
                scanned = k + 1
            }
        } finally {
            scanning = false
        }
    }

    /** The match [by] places on from the current one, round the ends; null if none */
    fun step(by: Int): SearchMatch? {
        val n = matches.size
        val from = current ?: return null
        if (n == 0) return null
        return select(((from + by) % n + n) % n)
    }

    fun select(index: Int): SearchMatch? {
        current = index
        return matches.getOrNull(index)
    }

    companion object {
        val Saver = listSaver<SearchState, Any>(
            save = { listOf(it.active, it.query, it.options.matchCase, it.options.wholeWords, it.options.ignoreAccents) },
            restore = {
                SearchState(it[0] as Boolean, it[1] as String, SearchOptions(it[2] as Boolean, it[3] as Boolean, it[4] as Boolean))
            },
        )
    }
}

/**
 * Scrolls [match] into view, a third of the way down, unless it's on screen already
 * between [top] and [bottom] pixels from the viewport's edges; pans to it too when zoomed
 */
internal suspend fun reveal(list: LazyListState, zoom: ZoomState, rows: Rows, match: SearchMatch, top: Int, bottom: Int) {
    // Pixels per point
    val scale = rows.scale(match.page, zoom)
    val left = rows.left(match.page, zoom)
    val x0 = match.rects[0] * scale + left
    val x1 = match.rects[2] * scale + left
    if (x0 < 0 || x1 > zoom.viewport) zoom.panBy(zoom.viewport / 2f - (x0 + x1) / 2f)
    val info = list.layoutInfo
    val height = info.viewportSize.height
    val row = rows.rowOf(match.page)
    val item = info.visibleItemsInfo.firstOrNull { it.index == row }
    if (item != null) {
        val pageTop = item.offset - info.viewportStartOffset
        if (pageTop + match.top * scale >= top && pageTop + match.bottom * scale <= height - bottom) return
    }
    list.scrollToItem(row, (match.top * scale - height / 3f + info.beforeContentPadding).roundToInt())
}

/** A highlighter's amber for matches, and orange for the current one: legible on any page, light or dark */
private val MatchColor = Color(0xFFFFC107)
private val CurrentColor = Color(0xFFFF6D00)

/** Every match on a page drawn [scale] pixels a point, the current one stronger */
internal fun DrawScope.drawMatches(matches: List<SearchMatch>, current: SearchMatch?, scale: Float) {
    val pad = 2.dp.toPx()
    val corner = CornerRadius(3.dp.toPx())
    for (match in matches) {
        val isCurrent = match === current
        val r = match.rects
        for (i in r.indices step 4) {
            val at = Offset(r[i] * scale - pad, r[i + 1] * scale - pad)
            val extent = Size((r[i + 2] - r[i]) * scale + pad * 2, (r[i + 3] - r[i + 1]) * scale + pad * 2)
            drawRoundRect(if (isCurrent) CurrentColor.copy(alpha = 0.45f) else MatchColor.copy(alpha = 0.4f), at, extent, corner)
            if (isCurrent) drawRoundRect(CurrentColor, at, extent, corner, style = Stroke(2.dp.toPx()))
        }
    }
}

/**
 * Where the title was: the query, a way out, and the options, over a wavy line while pages
 * are still being searched
 */
@OptIn(ExperimentalMaterial3ExpressiveApi::class)
@Composable
internal fun SearchBar(search: SearchState, pageCount: Int, onSubmit: () -> Unit, modifier: Modifier = Modifier) {
    val focus = remember { FocusRequester() }
    var menu by remember { mutableStateOf(false) }
    LaunchedEffect(Unit) { if (search.query.isEmpty()) focus.requestFocus() }
    Surface(
        modifier = modifier.widthIn(max = 560.dp).fillMaxWidth(),
        shape = RoundedCornerShape(28.dp),
        color = MaterialTheme.colorScheme.surfaceContainerHighest,
        shadowElevation = 3.dp,
    ) {
        Column {
            Row(verticalAlignment = Alignment.CenterVertically) {
                IconButton(onClick = search::close, modifier = Modifier.padding(start = 4.dp)) {
                    Icon(painterResource(R.drawable.ic_arrow_back), contentDescription = stringResource(R.string.close_search))
                }
                TextField(
                    value = search.query,
                    onValueChange = { search.query = it },
                    placeholder = { Text(stringResource(R.string.search_hint)) },
                    singleLine = true,
                    keyboardOptions = KeyboardOptions(imeAction = ImeAction.Search),
                    keyboardActions = KeyboardActions(onSearch = { onSubmit() }),
                    colors = TextFieldDefaults.colors(
                        focusedContainerColor = Color.Transparent,
                        unfocusedContainerColor = Color.Transparent,
                        focusedIndicatorColor = Color.Transparent,
                        unfocusedIndicatorColor = Color.Transparent,
                    ),
                    modifier = Modifier.weight(1f).focusRequester(focus),
                )
                if (search.query.isNotEmpty()) {
                    IconButton(onClick = {
                        search.query = ""
                        focus.requestFocus()
                    }) {
                        Icon(painterResource(R.drawable.ic_close), contentDescription = stringResource(R.string.clear))
                    }
                }
                Box(Modifier.padding(end = 4.dp)) {
                    IconButton(onClick = { menu = true }) {
                        Icon(painterResource(R.drawable.ic_tune), contentDescription = stringResource(R.string.search_options))
                    }
                    DropdownMenu(expanded = menu, onDismissRequest = { menu = false }) {
                        val options = search.options
                        Option(R.string.match_case, options.matchCase) { search.options = options.copy(matchCase = it) }
                        Option(R.string.whole_words, options.wholeWords) { search.options = options.copy(wholeWords = it) }
                        Option(R.string.ignore_accents, options.ignoreAccents) { search.options = options.copy(ignoreAccents = it) }
                    }
                }
            }
            if (search.scanning && pageCount > 0) {
                LinearWavyProgressIndicator(
                    progress = { search.scanned.toFloat() / pageCount },
                    modifier = Modifier.fillMaxWidth().padding(start = 20.dp, end = 20.dp, bottom = 6.dp),
                )
            }
        }
    }
}

@Composable
private fun Option(label: Int, checked: Boolean, onChange: (Boolean) -> Unit) {
    DropdownMenuItem(
        text = { Text(stringResource(label)) },
        trailingIcon = { Checkbox(checked = checked, onCheckedChange = null) },
        onClick = { onChange(!checked) },
    )
}

/** In place of the reader's toolbar while searching: where among the matches, and on */
@OptIn(ExperimentalMaterial3ExpressiveApi::class)
@Composable
internal fun SearchToolbar(
    search: SearchState,
    results: Boolean,
    onPrevious: () -> Unit,
    onNext: () -> Unit,
    onResultsChange: (Boolean) -> Unit,
    modifier: Modifier = Modifier,
) {
    val count = search.matches.size
    val any = count > 0
    HorizontalFloatingToolbar(expanded = true, modifier = modifier, colors = FloatingToolbarDefaults.vibrantFloatingToolbarColors()) {
        IconButton(onClick = onPrevious, enabled = any) {
            Icon(painterResource(R.drawable.ic_keyboard_arrow_up), contentDescription = stringResource(R.string.previous_match))
        }
        Text(
            when {
                any -> stringResource(R.string.match_of, (search.current ?: 0) + 1, count)
                search.scanning -> stringResource(R.string.searching)
                search.query.isBlank() -> ""
                else -> stringResource(R.string.no_matches)
            },
            style = MaterialTheme.typography.labelLarge,
            maxLines = 1,
            textAlign = TextAlign.Center,
            modifier = Modifier.align(Alignment.CenterVertically).widthIn(min = 72.dp).padding(horizontal = 8.dp),
        )
        IconButton(onClick = onNext, enabled = any) {
            Icon(painterResource(R.drawable.ic_keyboard_arrow_down), contentDescription = stringResource(R.string.next_match))
        }
        IconToggleButton(
            checked = results,
            onCheckedChange = onResultsChange,
            enabled = any,
            shapes = IconButtonDefaults.toggleableShapes(),
            colors = IconButtonDefaults.iconToggleButtonVibrantColors(
                checkedContainerColor = MaterialTheme.colorScheme.onPrimaryContainer,
                checkedContentColor = MaterialTheme.colorScheme.primaryContainer,
            ),
        ) {
            Icon(painterResource(R.drawable.ic_list), contentDescription = stringResource(R.string.results))
        }
    }
}

/** Every match with the text around it, the current one standing out */
@Composable
internal fun Results(search: SearchState, label: (Int) -> String, onSelect: (Int) -> Unit, modifier: Modifier = Modifier) {
    val matches = search.matches
    if (matches.isEmpty()) {
        Box(modifier.fillMaxSize().padding(32.dp), contentAlignment = Alignment.Center) {
            Text(
                stringResource(if (search.scanning) R.string.searching else R.string.no_matches),
                style = MaterialTheme.typography.bodyLarge,
                color = MaterialTheme.colorScheme.onSurfaceVariant,
            )
        }
        return
    }
    val list = rememberLazyListState()
    LaunchedEffect(Unit) {
        val row = search.current ?: return@LaunchedEffect
        val height = snapshotFlow { list.layoutInfo.viewportSize.height }.first { it > 0 }
        list.scrollToItem(row, -height / 3)
    }
    val colors = MaterialTheme.colorScheme
    val mark = SpanStyle(fontWeight = FontWeight.Bold, background = colors.tertiaryContainer, color = colors.onTertiaryContainer)
    Column(modifier) {
        Text(
            pluralStringResource(R.plurals.results_count, matches.size, matches.size),
            style = MaterialTheme.typography.labelLarge,
            color = colors.onSurfaceVariant,
            modifier = Modifier.padding(horizontal = 24.dp, vertical = 8.dp),
        )
        LazyColumn(
            state = list,
            contentPadding = PaddingValues(
                start = 12.dp,
                end = 12.dp,
                bottom = WindowInsets.navigationBars.asPaddingValues().calculateBottomPadding() + 24.dp,
            ),
            verticalArrangement = Arrangement.spacedBy(2.dp),
        ) {
            itemsIndexed(matches) { i, match ->
                val current = i == search.current
                Row(
                    Modifier
                        .fillMaxWidth()
                        .heightIn(min = 56.dp)
                        .clip(RoundedCornerShape(16.dp))
                        .background(if (current) colors.secondaryContainer else Color.Transparent)
                        .clickable { onSelect(i) }
                        .padding(horizontal = 16.dp, vertical = 10.dp),
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.spacedBy(16.dp),
                ) {
                    Text(
                        label(match.page),
                        style = MaterialTheme.typography.labelMedium,
                        color = if (current) colors.onSecondaryContainer else colors.onSurfaceVariant,
                        maxLines = 1,
                        modifier = Modifier.widthIn(min = 32.dp),
                    )
                    Text(
                        snippet(match, mark),
                        style = MaterialTheme.typography.bodyMedium,
                        color = if (current) colors.onSecondaryContainer else colors.onSurface,
                        maxLines = 2,
                        overflow = TextOverflow.Ellipsis,
                        modifier = Modifier.weight(1f),
                    )
                }
            }
        }
    }
}

/** The match in its context, cut short before it so it shows */
private fun snippet(match: SearchMatch, mark: SpanStyle) = buildAnnotatedString {
    val text = match.context ?: return@buildAnnotatedString
    val start = match.start.coerceIn(0, text.length)
    val end = (start + match.length).coerceIn(start, text.length)
    var from = maxOf(0, start - ContextBefore)
    // Not halfway through a word, nor a surrogate pair
    if (from > 0) {
        val space = text.indexOf(' ', from)
        if (space in from until start) from = space + 1 else if (text[from].isLowSurrogate()) from++
        append('…')
    }
    append(text, from, start)
    withStyle(mark) { append(text, start, end) }
    append(text, end, text.length)
}
