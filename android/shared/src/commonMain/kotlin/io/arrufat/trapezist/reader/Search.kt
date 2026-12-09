package io.arrufat.trapezist.reader

import kotlinx.io.IOException
import io.arrufat.trapezist.resources.*
import org.jetbrains.compose.resources.StringResource
import androidx.compose.animation.AnimatedVisibility
import androidx.compose.animation.fadeIn
import androidx.compose.animation.fadeOut
import androidx.compose.animation.scaleIn
import androidx.compose.animation.scaleOut
import androidx.compose.animation.slideInVertically
import androidx.compose.animation.slideOutVertically
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.statusBarsPadding
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.LazyListState
import androidx.compose.foundation.lazy.itemsIndexed
import androidx.compose.foundation.lazy.rememberLazyListState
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
import androidx.compose.material3.LinearWavyProgressIndicator
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.material3.TextField
import androidx.compose.material3.TextFieldDefaults
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.Stable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateListOf
import androidx.compose.runtime.mutableStateMapOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.saveable.listSaver
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.focus.focusRequester
import androidx.compose.ui.geometry.CornerRadius
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.geometry.Size
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.TransformOrigin
import androidx.compose.ui.graphics.drawscope.DrawScope
import androidx.compose.ui.graphics.drawscope.Stroke
import org.jetbrains.compose.resources.painterResource
import org.jetbrains.compose.resources.pluralStringResource
import org.jetbrains.compose.resources.stringResource
import androidx.compose.ui.text.SpanStyle
import androidx.compose.ui.text.buildAnnotatedString
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.input.ImeAction
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.text.withStyle
import androidx.compose.ui.unit.dp
import io.arrufat.trapezist.core.Document
import io.arrufat.trapezist.core.SearchMatch
import io.arrufat.trapezist.core.SearchOptions
import kotlin.math.roundToInt

/** Characters of context kept before a match in the results */
private const val ContextBefore = 32

/**
 * What is looked for and the matches so far, in page order. Only the query and options are saved;
 * the matches are found again.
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

    var scanned by mutableIntStateOf(0)
        private set

    var scanning by mutableStateOf(false)
        private set

    private val _byPage = mutableStateMapOf<Int, List<SearchMatch>>()
    val byPage: Map<Int, List<SearchMatch>> get() = _byPage

    val currentMatch: SearchMatch? get() = current?.let { matches.getOrNull(it) }

    /** Whether its toolbar shows: once there's something to look for */
    val showsToolbar: Boolean get() = active && query.isNotBlank()

    fun close() {
        active = false
        query = ""
        reset()
    }

    /** No matches; [pending] if a search is about to start, so nothing says there are none meanwhile */
    fun reset(pending: Boolean = false) {
        matches.clear()
        _byPage.clear()
        current = null
        scanned = 0
        scanning = pending
    }

    /**
     * From [anchor] round to it again, a page at a time so other calls get the document's thread in
     * between. The first match becomes current and goes to [onFirst].
     */
    suspend fun scan(document: Document, anchor: Int, onFirst: (SearchMatch) -> Unit) {
        val count = document.pageCount
        scanning = count > 0
        if (count == 0) return
        try {
            for (k in 0 until count) {
                val page = (anchor + k) % count
                val found = try {
                    document.search(page, query, options)
                } catch (_: IOException) {
                    emptyList()
                }
                if (found.isNotEmpty()) {
                    _byPage[page] = found
                    val at = insertionIndex(page)
                    matches.addAll(at, found)
                    val was = current
                    if (was == null) {
                        current = at
                        onFirst(found[0])
                    } else if (at <= was) {
                        current = was + found.size
                    }
                }
                if (k % 16 == 15 || k == count - 1) scanned = k + 1
            }
        } finally {
            scanning = false
        }
    }

    private fun insertionIndex(page: Int): Int {
        var lo = 0
        var hi = matches.size
        while (lo < hi) {
            val mid = (lo + hi) ushr 1
            if (matches[mid].page <= page) lo = mid + 1 else hi = mid
        }
        return lo
    }

    /** [by] matches on from the current one, round the ends; null if none */
    fun step(by: Int): SearchMatch? {
        val n = matches.size
        val from = current ?: return null
        if (n == 0) return null
        return select((from + by).mod(n))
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
 * Scrolls [match] a third of the way down, unless it's already on screen between [top] and
 * [bottom]; pans to it too when zoomed
 */
internal suspend fun reveal(list: LazyListState, zoom: ZoomState, rows: Rows, match: SearchMatch, top: Int, bottom: Int) {
    if (zoom.paged) {
        turnTo(list, zoom, rows.rowOf(match.page))
        panTo(zoom, rows, match.page, match.rects[0], match.rects[2], match.top)
        return
    }
    val scale = rows.scale(match.page, zoom)
    val left = rows.left(match.page, zoom)
    // As the page shows, turned
    val shown = rows.turn(match.page, match.rects[0], match.top, match.rects[2], match.bottom)
    val x0 = shown.left * scale + left
    val x1 = shown.right * scale + left
    if (x0 < 0 || x1 > zoom.viewport) zoom.panBy(zoom.viewport / 2f - (x0 + x1) / 2f)
    val info = list.layoutInfo
    val height = info.viewportSize.height
    val row = rows.rowOf(match.page)
    val item = info.visibleItemsInfo.firstOrNull { it.index == row }
    if (item != null) {
        val pageTop = item.offset - info.viewportStartOffset
        if (pageTop + shown.top * scale >= top && pageTop + shown.bottom * scale <= height - bottom) return
    }
    list.scrollToItem(row, (shown.top * scale - height / 3f + info.beforeContentPadding).roundToInt())
}

/** Amber for matches and orange for the current one, legible on light and dark pages */
private val MatchFill = Color(0xFFFFC107).copy(alpha = 0.4f)
private val CurrentColor = Color(0xFFFF6D00)
private val CurrentFill = CurrentColor.copy(alpha = 0.45f)

internal fun DrawScope.drawMatches(matches: List<SearchMatch>, current: SearchMatch?, scale: Float) {
    val pad = 2.dp.toPx()
    val corner = CornerRadius(3.dp.toPx())
    val stroke = Stroke(2.dp.toPx())
    for (match in matches) {
        val isCurrent = match === current
        val fill = if (isCurrent) CurrentFill else MatchFill
        val r = match.rects
        for (i in r.indices step 4) {
            val at = Offset(r[i] * scale - pad, r[i + 1] * scale - pad)
            val extent = Size((r[i + 2] - r[i]) * scale + pad * 2, (r[i + 3] - r[i + 1]) * scale + pad * 2)
            drawRoundRect(fill, at, extent, corner)
            if (isCurrent) drawRoundRect(CurrentColor, at, extent, corner, style = stroke)
        }
    }
}

/**
 * In the top bar's place: the query, a way out and the options, with a wavy line along its lower
 * edge while pages are being searched
 */
@OptIn(ExperimentalMaterial3ExpressiveApi::class)
@Composable
internal fun SearchTopBar(search: SearchState, pageCount: Int, onSubmit: () -> Unit, modifier: Modifier = Modifier) {
    val focus = remember { FocusRequester() }
    var menu by remember { mutableStateOf(false) }
    LaunchedEffect(Unit) { if (search.query.isEmpty()) focus.requestFocus() }
    Surface(
        modifier = modifier.fillMaxWidth(),
        color = MaterialTheme.colorScheme.surfaceContainer,
    ) {
        // Over the lower edge, so the bar keeps its height and the pages their room
        Box(Modifier.statusBarsPadding()) {
            Row(Modifier.fillMaxWidth().heightIn(min = 64.dp), verticalAlignment = Alignment.CenterVertically) {
                IconButton(onClick = search::close, shapes = IconButtonDefaults.shapes(), modifier = Modifier.padding(start = 4.dp)) {
                    Icon(painterResource(Res.drawable.ic_arrow_back), contentDescription = stringResource(Res.string.close_search))
                }
                TextField(
                    value = search.query,
                    onValueChange = { search.query = it },
                    placeholder = { Text(stringResource(Res.string.search_hint)) },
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
                    IconButton(
                        onClick = {
                            search.query = ""
                            focus.requestFocus()
                        },
                        shapes = IconButtonDefaults.shapes(),
                    ) {
                        Icon(painterResource(Res.drawable.ic_close), contentDescription = stringResource(Res.string.clear))
                    }
                }
                Box(Modifier.padding(end = 4.dp)) {
                    IconButton(onClick = { menu = true }, shapes = IconButtonDefaults.shapes()) {
                        Icon(painterResource(Res.drawable.ic_tune), contentDescription = stringResource(Res.string.search_options))
                    }
                    DropdownMenu(expanded = menu, onDismissRequest = { menu = false }) {
                        val options = search.options
                        Option(Res.string.match_case, options.matchCase) { search.options = options.copy(matchCase = it) }
                        Option(Res.string.whole_words, options.wholeWords) { search.options = options.copy(wholeWords = it) }
                        Option(Res.string.ignore_accents, options.ignoreAccents) { search.options = options.copy(ignoreAccents = it) }
                    }
                }
            }
            if (search.scanning && pageCount > 0) {
                LinearWavyProgressIndicator(
                    progress = { search.scanned.toFloat() / pageCount },
                    modifier = Modifier.align(Alignment.BottomCenter).fillMaxWidth().padding(horizontal = 16.dp),
                )
            }
        }
    }
}

@Composable
private fun Option(label: StringResource, checked: Boolean, onChange: (Boolean) -> Unit) {
    DropdownMenuItem(
        text = { Text(stringResource(label)) },
        trailingIcon = { Checkbox(checked = checked, onCheckedChange = null) },
        onClick = { onChange(!checked) },
    )
}

/**
 * [SearchToolbar] while [SearchState.showsToolbar]: it springs up from the bottom edge as the first
 * letter is typed and sinks away as the query is cleared. [toolbarModifier] is the toolbar's own.
 */
@Composable
internal fun ShownSearchToolbar(
    search: SearchState,
    results: Boolean,
    onPrevious: () -> Unit,
    onNext: () -> Unit,
    onResultsChange: (Boolean) -> Unit,
    toolbarModifier: Modifier,
    modifier: Modifier = Modifier,
) {
    val motion = MaterialTheme.motionScheme
    val origin = TransformOrigin(0.5f, 1f)
    // Clearing the query drops the matches at once: leaving, it still says what it last did
    val kept = remember { SearchStatus.Kept() }
    val status = if (search.showsToolbar) SearchStatus(search.matches.size, search.current, search.scanning).also { kept.status = it } else kept.status
    AnimatedVisibility(
        visible = search.showsToolbar,
        modifier = modifier,
        enter = scaleIn(motion.defaultSpatialSpec(), initialScale = 0.6f, transformOrigin = origin) +
            slideInVertically(motion.defaultSpatialSpec()) { it / 2 } +
            fadeIn(motion.defaultEffectsSpec()),
        exit = scaleOut(motion.fastSpatialSpec(), targetScale = 0.6f, transformOrigin = origin) +
            slideOutVertically(motion.fastSpatialSpec()) { it / 2 } +
            fadeOut(motion.fastEffectsSpec()),
    ) {
        SearchToolbar(status, results, onPrevious, onNext, onResultsChange, toolbarModifier)
    }
}

/** What the search toolbar says: how many matches, which is shown, and whether it's still looking */
private data class SearchStatus(val count: Int = 0, val current: Int? = null, val scanning: Boolean = false) {
    /** The last one shown, not to be read anew */
    class Kept(var status: SearchStatus = SearchStatus())
}

@OptIn(ExperimentalMaterial3ExpressiveApi::class)
@Composable
private fun SearchToolbar(
    status: SearchStatus,
    results: Boolean,
    onPrevious: () -> Unit,
    onNext: () -> Unit,
    onResultsChange: (Boolean) -> Unit,
    modifier: Modifier = Modifier,
) {
    val count = status.count
    val any = count > 0
    HorizontalFloatingToolbar(expanded = true, modifier = modifier, colors = FloatingToolbarDefaults.vibrantFloatingToolbarColors()) {
        IconButton(onClick = onPrevious, enabled = any, shapes = IconButtonDefaults.shapes()) {
            Icon(painterResource(Res.drawable.ic_keyboard_arrow_up), contentDescription = stringResource(Res.string.previous_match))
        }
        Text(
            when {
                any -> stringResource(Res.string.match_of, (status.current ?: 0) + 1, count)
                status.scanning -> stringResource(Res.string.searching)
                else -> stringResource(Res.string.no_matches)
            },
            style = MaterialTheme.typography.labelLarge,
            maxLines = 1,
            textAlign = TextAlign.Center,
            modifier = Modifier.align(Alignment.CenterVertically).widthIn(min = 72.dp).padding(horizontal = 8.dp),
        )
        IconButton(onClick = onNext, enabled = any, shapes = IconButtonDefaults.shapes()) {
            Icon(painterResource(Res.drawable.ic_keyboard_arrow_down), contentDescription = stringResource(Res.string.next_match))
        }
        VibrantToggleButton(results, onResultsChange, Res.drawable.ic_list, Res.string.results, enabled = any)
    }
}

@Composable
internal fun Results(search: SearchState, label: (Int) -> String, onSelect: (Int) -> Unit, modifier: Modifier = Modifier) {
    val matches = search.matches
    if (matches.isEmpty()) {
        PanelEmptyState(if (search.scanning) Res.string.searching else Res.string.no_matches, modifier, icon = Res.drawable.ic_search)
        return
    }
    val list = rememberLazyListState()
    LaunchedEffect(Unit) {
        val row = search.current ?: return@LaunchedEffect
        list.scrollToUpperThird(row)
    }
    val colors = MaterialTheme.colorScheme
    val mark = SpanStyle(fontWeight = FontWeight.Bold, background = colors.tertiaryContainer, color = colors.onTertiaryContainer)
    Column(modifier) {
        Text(
            pluralStringResource(Res.plurals.results_count, matches.size, matches.size),
            style = MaterialTheme.typography.labelLarge,
            color = colors.onSurfaceVariant,
            modifier = Modifier.padding(horizontal = 24.dp, vertical = 8.dp),
        )
        LazyColumn(
            state = list,
            contentPadding = panelListPadding(),
            verticalArrangement = Arrangement.spacedBy(2.dp),
        ) {
            itemsIndexed(matches) { i, match ->
                val current = i == search.current
                Row(
                    Modifier
                        .fillMaxWidth()
                        .heightIn(min = 56.dp)
                        .clip(MaterialTheme.shapes.large)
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
