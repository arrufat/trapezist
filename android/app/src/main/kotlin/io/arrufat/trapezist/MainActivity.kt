package io.arrufat.trapezist

import android.content.Intent
import android.graphics.Rect
import androidx.compose.animation.core.animate
import androidx.compose.foundation.Canvas
import androidx.compose.foundation.gestures.Orientation
import androidx.compose.foundation.gestures.rememberScrollableState
import androidx.compose.foundation.gestures.scrollable
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.snapshotFlow
import androidx.compose.ui.layout.ContentScale
import androidx.compose.ui.layout.layout
import androidx.compose.ui.layout.onGloballyPositioned
import androidx.compose.ui.layout.positionInRoot
import androidx.compose.ui.unit.Constraints
import androidx.compose.ui.unit.IntOffset
import androidx.compose.ui.unit.IntSize
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.collectLatest
import kotlinx.coroutines.launch
import kotlin.math.roundToInt
import android.os.Bundle
import androidx.activity.ComponentActivity
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.compose.setContent
import androidx.activity.enableEdgeToEdge
import androidx.activity.result.contract.ActivityResultContracts
import androidx.activity.viewModels
import androidx.compose.animation.AnimatedVisibility
import androidx.compose.animation.fadeIn
import androidx.compose.animation.fadeOut
import androidx.compose.animation.slideInVertically
import androidx.compose.animation.slideOutVertically
import androidx.compose.foundation.Image
import androidx.compose.foundation.background
import androidx.compose.foundation.gestures.detectTapGestures
import androidx.compose.foundation.isSystemInDarkTheme
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.BoxWithConstraints
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.WindowInsets
import androidx.compose.foundation.layout.asPaddingValues
import androidx.compose.foundation.layout.aspectRatio
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.navigationBars
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.safeDrawing
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.statusBars
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.layout.windowInsetsPadding
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.foundation.lazy.LazyListState
import androidx.compose.foundation.lazy.rememberLazyListState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.Button
import androidx.compose.material3.ButtonDefaults
import androidx.compose.material3.ExperimentalMaterial3ExpressiveApi
import androidx.compose.material3.FloatingToolbarDefaults
import androidx.compose.material3.FloatingToolbarDefaults.VibrantFloatingActionButton
import androidx.compose.material3.HorizontalFloatingToolbar
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButtonDefaults
import androidx.compose.material3.IconToggleButton
import androidx.compose.material3.LoadingIndicator
import androidx.compose.material3.MaterialShapes
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.material3.toShape
import androidx.compose.runtime.Composable
import androidx.compose.runtime.derivedStateOf
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.produceState
import androidx.compose.runtime.remember
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.draw.shadow
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.graphics.Brush
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.ImageBitmap
import androidx.compose.ui.graphics.asImageBitmap
import androidx.compose.ui.input.nestedscroll.NestedScrollConnection
import androidx.compose.ui.input.nestedscroll.NestedScrollSource
import androidx.compose.ui.input.nestedscroll.nestedScroll
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp
import java.io.IOException

/** What the file picker offers: the formats MuPDF opens */
private val documentTypes = arrayOf(
    "application/pdf",
    "application/epub+zip",
    "application/oxps",
    "application/vnd.ms-xpsdocument",
    "application/vnd.comicbook+zip",
    "application/x-cbz",
)

/** The widest a page is drawn, Material's limit for comfortable reading */
private val MaxPageWidth = 840.dp

/** Room the floating toolbar takes at the bottom, so the last page can scroll clear of it */
private val ToolbarRoom = 96.dp

/** Where a double tap zooms in to */
private const val DoubleTapZoom = 2.5f

/**
 * The most a whole page is rendered at, from fitting the width. Past it a page's bitmap would take
 * hundreds of megabytes, so a sharp tile covers only what's on screen.
 */
private const val BaseZoom = 2f

class MainActivity : ComponentActivity() {
    private val model: ViewerModel by viewModels()

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        enableEdgeToEdge()
        // May be the task's old intent, its read grant gone with the last process
        if (savedInstanceState == null) intent?.data?.let { model.open(it, quiet = true) }
        setContent {
            TrapezistTheme {
                Viewer(model)
            }
        }
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        intent.data?.let(model::open)
    }
}

@Composable
private fun Viewer(model: ViewerModel) {
    val picker = rememberLauncherForActivityResult(ActivityResultContracts.OpenDocument()) { picked ->
        if (picked != null) model.open(picked)
    }
    val pick = { picker.launch(documentTypes) }
    // A Surface, so text everywhere takes the theme's content color
    Surface(Modifier.fillMaxSize(), color = MaterialTheme.colorScheme.surfaceContainer) {
        when (val viewing = model.viewing) {
            Viewing.Nothing -> Prompt(onOpen = pick)
            Viewing.Opening -> Opening()
            is Viewing.Failed -> Prompt(onOpen = pick, failure = viewing)
            is Viewing.Open -> Reader(viewing.opened, onOpen = pick)
        }
    }
}

@OptIn(ExperimentalMaterial3ExpressiveApi::class)
@Composable
private fun Opening() {
    Box(Modifier.fillMaxSize(), contentAlignment = Alignment.Center) {
        LoadingIndicator(Modifier.size(96.dp))
    }
}

/** Nothing open yet, or it failed: a big invitation to open something */
@OptIn(ExperimentalMaterial3ExpressiveApi::class)
@Composable
private fun Prompt(onOpen: () -> Unit, failure: Viewing.Failed? = null) = BoxWithConstraints(
    Modifier.fillMaxSize().windowInsetsPadding(WindowInsets.safeDrawing),
) {
    // Centered when it fits, scrolling when it doesn't, as in landscape
    Column(
        Modifier.verticalScroll(rememberScrollState()).heightIn(min = maxHeight).fillMaxWidth().padding(32.dp),
        verticalArrangement = Arrangement.Center,
        horizontalAlignment = Alignment.CenterHorizontally,
    ) {
        val colors = MaterialTheme.colorScheme
        Box(
            Modifier
                .size(176.dp)
                .clip(MaterialShapes.Cookie9Sided.toShape())
                .background(if (failure == null) colors.primaryContainer else colors.errorContainer),
            contentAlignment = Alignment.Center,
        ) {
            Icon(
                painterResource(R.drawable.ic_description),
                contentDescription = null,
                modifier = Modifier.size(72.dp),
                tint = if (failure == null) colors.onPrimaryContainer else colors.onErrorContainer,
            )
        }
        Spacer(Modifier.height(32.dp))
        Text(
            stringResource(if (failure == null) R.string.open_document else failure.message),
            style = MaterialTheme.typography.headlineSmall,
            textAlign = TextAlign.Center,
        )
        val detail = if (failure == null) stringResource(R.string.formats) else failure.detail
        if (detail != null) {
            Spacer(Modifier.height(8.dp))
            Text(
                detail,
                style = MaterialTheme.typography.bodyLarge,
                color = colors.onSurfaceVariant,
                textAlign = TextAlign.Center,
                modifier = Modifier.widthIn(max = 360.dp),
            )
        }
        Spacer(Modifier.height(32.dp))
        Button(
            onClick = onOpen,
            shapes = ButtonDefaults.shapes(),
            contentPadding = ButtonDefaults.contentPaddingFor(ButtonDefaults.MediumContainerHeight),
            modifier = Modifier.height(ButtonDefaults.MediumContainerHeight),
        ) {
            Icon(painterResource(R.drawable.ic_folder_open), contentDescription = null, Modifier.size(ButtonDefaults.MediumIconSize))
            Spacer(Modifier.size(ButtonDefaults.MediumIconSpacing))
            Text(
                stringResource(if (failure == null) R.string.open else R.string.open_another),
                style = ButtonDefaults.textStyleFor(ButtonDefaults.MediumContainerHeight),
            )
        }
    }
}

/**
 * The pages, edge to edge, with a title at the top and a floating toolbar at the bottom.
 * Both slide away while scrolling down and come back scrolling up or on a tap.
 */
@Composable
private fun Reader(opened: Opened, onOpen: () -> Unit) {
    val document = opened.document
    var chrome by rememberSaveable { mutableStateOf(true) }
    // Null follows the system's theme
    var darkChoice by rememberSaveable { mutableStateOf<Boolean?>(null) }
    val dark = darkChoice ?: isSystemInDarkTheme()
    val list = rememberLazyListState()
    val page by remember { derivedStateOf { centerPage(list) } }
    val zoom = rememberSaveable(saver = ZoomState.Saver) { ZoomState() }
    val canPan by remember { derivedStateOf { zoom.canPan } }
    val scope = rememberCoroutineScope()
    val zoomSpec = MaterialTheme.motionScheme.defaultSpatialSpec<Float>()
    val hideOnScroll = remember {
        object : NestedScrollConnection {
            override fun onPostScroll(consumed: Offset, available: Offset, source: NestedScrollSource): Offset {
                if (consumed.y < -4f) chrome = false else if (consumed.y > 4f) chrome = true
                return Offset.Zero
            }
        }
    }

    BoxWithConstraints(
        Modifier
            .fillMaxSize()
            .nestedScroll(hideOnScroll)
            .pinchToZoom(onPinch = { factor, from, to -> zoom.zoomBy(factor, from, to, list) }, onEnd = zoom::settle)
            .scrollable(rememberScrollableState(zoom::panBy), Orientation.Horizontal, enabled = canPan)
            .pointerInput(Unit) {
                detectTapGestures(
                    onTap = { chrome = !chrome },
                    onDoubleTap = { at ->
                        scope.launch {
                            val target = if (zoom.zoom > 1.01f) 1f else DoubleTapZoom
                            animate(zoom.zoom, target, animationSpec = zoomSpec) { value, _ ->
                                zoom.zoomBy(value / zoom.zoom, at, at, list)
                            }
                            zoom.settle()
                        }
                    },
                )
            },
    ) {
        val margin = 12.dp
        val density = LocalDensity.current
        // Fitting the width, but a comfortable reading width on tablets and in landscape
        val fitWidth = with(density) { minOf(maxWidth - margin * 2, MaxPageWidth).roundToPx() }
        zoom.fitWidth = fitWidth
        zoom.margin = with(density) { margin.roundToPx() }
        zoom.viewport = constraints.maxWidth
        val viewport = IntSize(constraints.maxWidth, constraints.maxHeight)
        val bars = WindowInsets.statusBars.asPaddingValues()
        val nav = WindowInsets.navigationBars.asPaddingValues()
        LazyColumn(
            state = list,
            contentPadding = PaddingValues(
                top = bars.calculateTopPadding() + 72.dp,
                bottom = nav.calculateBottomPadding() + ToolbarRoom,
            ),
            verticalArrangement = Arrangement.spacedBy(margin),
            horizontalAlignment = Alignment.CenterHorizontally,
        ) {
            items(document.pageCount) { index ->
                // As wide as the zoom makes it, and panned: read at layout, so a pinch only relays out
                val zoomed = Modifier.fillMaxWidth().layout { measurable, constraints ->
                    val placeable = measurable.measure(Constraints.fixedWidth(zoom.pageWidth))
                    layout(constraints.maxWidth, placeable.height) { placeable.place(zoom.pageLeft, 0) }
                }
                Page(opened, index, fitWidth, zoom.settled, dark, viewport, zoomed)
            }
        }

        StatusBarScrim(bars.calculateTopPadding())

        AnimatedVisibility(
            visible = chrome,
            modifier = Modifier.align(Alignment.TopCenter),
            enter = slideInVertically(MaterialTheme.motionScheme.defaultSpatialSpec()) { -it } + fadeIn(),
            exit = slideOutVertically(MaterialTheme.motionScheme.fastSpatialSpec()) { -it } + fadeOut(),
        ) {
            TitlePill(document.name, Modifier.padding(top = bars.calculateTopPadding() + 12.dp, start = 24.dp, end = 24.dp))
        }

        AnimatedVisibility(
            visible = chrome,
            modifier = Modifier.align(Alignment.BottomCenter),
            enter = slideInVertically(MaterialTheme.motionScheme.defaultSpatialSpec()) { it } + fadeIn(),
            exit = slideOutVertically(MaterialTheme.motionScheme.fastSpatialSpec()) { it } + fadeOut(),
        ) {
            Toolbar(
                page = page,
                pageCount = document.pageCount,
                dark = dark,
                onDarkChange = { darkChoice = it },
                onOpen = onOpen,
                modifier = Modifier.padding(bottom = nav.calculateBottomPadding() + FloatingToolbarDefaults.ScreenOffset),
            )
        }
    }
}

/** Keeps the status bar's icons legible over pages of any color */
@Composable
private fun StatusBarScrim(height: Dp) {
    val ground = MaterialTheme.colorScheme.surfaceContainer
    Box(
        Modifier
            .fillMaxWidth()
            .height(height + 16.dp)
            .background(Brush.verticalGradient(0.6f to ground, 1f to ground.copy(alpha = 0f))),
    )
}

/** The page under the middle of the viewport */
private fun centerPage(list: LazyListState): Int {
    val info = list.layoutInfo
    val middle = (info.viewportStartOffset + info.viewportEndOffset) / 2
    return info.visibleItemsInfo.firstOrNull { it.offset <= middle && it.offset + it.size > middle }?.index
        ?: list.firstVisibleItemIndex
}

@Composable
private fun TitlePill(title: String, modifier: Modifier = Modifier) {
    Surface(
        modifier = modifier,
        shape = CircleShape,
        color = MaterialTheme.colorScheme.surfaceContainerHighest,
        shadowElevation = 3.dp,
    ) {
        Text(
            title,
            style = MaterialTheme.typography.titleMedium,
            color = MaterialTheme.colorScheme.onSurface,
            maxLines = 1,
            overflow = TextOverflow.MiddleEllipsis,
            modifier = Modifier.padding(horizontal = 20.dp, vertical = 10.dp),
        )
    }
}

@Composable
private fun Toolbar(
    page: Int,
    pageCount: Int,
    dark: Boolean,
    onDarkChange: (Boolean) -> Unit,
    onOpen: () -> Unit,
    modifier: Modifier = Modifier,
) {
    HorizontalFloatingToolbar(
        expanded = true,
        modifier = modifier,
        colors = FloatingToolbarDefaults.vibrantFloatingToolbarColors(),
        floatingActionButton = {
            VibrantFloatingActionButton(onClick = onOpen) {
                Icon(painterResource(R.drawable.ic_folder_open), contentDescription = stringResource(R.string.open))
            }
        },
    ) {
        Text(
            stringResource(R.string.page_of, page + 1, pageCount),
            style = MaterialTheme.typography.labelLarge,
            modifier = Modifier.padding(horizontal = 12.dp),
        )
        IconToggleButton(
            checked = dark,
            onCheckedChange = onDarkChange,
            shapes = IconButtonDefaults.toggleableShapes(),
            // Filled in the toolbar's colors, inverted, so "on" reads at a glance
            colors = IconButtonDefaults.iconToggleButtonVibrantColors(
                checkedContainerColor = MaterialTheme.colorScheme.onPrimaryContainer,
                checkedContentColor = MaterialTheme.colorScheme.primaryContainer,
            ),
        ) {
            Icon(painterResource(R.drawable.ic_contrast), contentDescription = stringResource(R.string.dark_pages))
        }
    }
}

/** A sharp part of a page: [rect] in the pixels of the page drawn [pageWidth] wide */
private class Tile(val bitmap: ImageBitmap, val rect: Rect, val pageWidth: Int)

/**
 * One page, a blank sheet until it's drawn. Its bitmap stops getting sharper at [BaseZoom]; past it
 * a [Tile] covers what's on screen, rendered again once scrolling rests somewhere it doesn't.
 */
@Composable
private fun Page(
    opened: Opened,
    index: Int,
    fitWidth: Int,
    zoom: Float,
    dark: Boolean,
    viewport: IntSize,
    modifier: Modifier = Modifier,
) {
    val points = remember(index) { opened.document.pageSize(index) }
    val baseWidth = (fitWidth * minOf(zoom, BaseZoom)).roundToInt()
    val base by produceState<ImageBitmap?>(null, index, baseWidth, dark) {
        value = try {
            opened.renderer.render(index, baseWidth / points.width, dark).asImageBitmap()
        } catch (_: IOException) {
            null
        }
    }
    // Where the page is on screen, in pixels; read only below, so scrolling doesn't recompose
    var placed by remember { mutableStateOf<Rect?>(null) }
    val tile by produceState<Tile?>(null, index, fitWidth, zoom, dark, viewport) {
        if (zoom <= BaseZoom) {
            value = null
            return@produceState
        }
        val width = (fitWidth * zoom).roundToInt()
        snapshotFlow { placed?.let { onScreen(it, viewport) } }.collectLatest { visible ->
            val current = value
            when {
                visible == null -> value = null
                // Mid-pinch, the page isn't at the zoom it would render for
                placed?.width() != width -> {}
                current != null && current.pageWidth == width && current.rect.contains(visible) -> {}
                else -> {
                    delay(100)
                    // A margin around the screen, so short scrolls stay sharp
                    val rect = Rect(visible).apply {
                        inset(-viewport.width / 4, -viewport.height / 4)
                        intersect(0, 0, width, placed!!.height())
                    }
                    value = try {
                        Tile(opened.renderer.render(index, width / points.width, dark, rect).asImageBitmap(), rect, width)
                    } catch (_: IOException) {
                        null
                    }
                }
            }
        }
    }
    val shape = RoundedCornerShape(12.dp)
    Box(
        modifier
            .aspectRatio(points.width / points.height)
            .onGloballyPositioned { coordinates ->
                val at = coordinates.positionInRoot()
                val left = at.x.roundToInt()
                val top = at.y.roundToInt()
                placed = Rect(left, top, left + coordinates.size.width, top + coordinates.size.height)
            }
            .shadow(2.dp, shape)
            .clip(shape)
            .background(if (dark) Color(0xFF1E1E1E) else Color.White),
    ) {
        base?.let {
            Image(
                it,
                contentDescription = stringResource(R.string.page_n, index + 1),
                contentScale = ContentScale.FillBounds,
                modifier = Modifier.fillMaxSize(),
            )
        }
        tile?.let { tile ->
            Canvas(Modifier.fillMaxSize()) {
                // Scaled, while a pinch moves away from the zoom it was rendered for
                val scale = size.width / tile.pageWidth
                drawImage(
                    tile.bitmap,
                    dstOffset = IntOffset((tile.rect.left * scale).roundToInt(), (tile.rect.top * scale).roundToInt()),
                    dstSize = IntSize((tile.rect.width() * scale).roundToInt(), (tile.rect.height() * scale).roundToInt()),
                )
            }
        }
    }
}

/** The part of a page [placed] on screen that the screen shows, in the page's pixels */
private fun onScreen(placed: Rect, viewport: IntSize): Rect? {
    val visible = Rect(0, 0, viewport.width, viewport.height)
    if (!visible.intersect(placed)) return null
    visible.offset(-placed.left, -placed.top)
    return visible
}
