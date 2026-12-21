@file:OptIn(ExperimentalComposeUiApi::class)

package io.arrufat.trapezist

import androidx.compose.animation.AnimatedContent
import androidx.compose.animation.SharedTransitionLayout
import androidx.compose.animation.core.animateFloatAsState
import androidx.compose.animation.core.snap
import androidx.compose.animation.fadeIn
import androidx.compose.animation.fadeOut
import androidx.compose.animation.togetherWith
import androidx.compose.foundation.background
import androidx.compose.foundation.isSystemInDarkTheme
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.BoxWithConstraints
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.WindowInsets
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.safeDrawing
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.layout.windowInsetsPadding
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.Button
import androidx.compose.material3.ButtonDefaults
import androidx.compose.material3.ExperimentalMaterial3ExpressiveApi
import androidx.compose.material3.Icon
import androidx.compose.material3.LoadingIndicator
import androidx.compose.material3.MaterialShapes
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.material3.toShape
import androidx.compose.runtime.Composable
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableFloatStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.produceState
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.ExperimentalComposeUiApi
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.graphicsLayer
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.unit.dp
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import androidx.navigationevent.NavigationEvent
import androidx.navigationevent.NavigationEventInfo
import androidx.navigationevent.NavigationEventTransitionState
import androidx.navigationevent.compose.NavigationBackHandler
import androidx.navigationevent.compose.rememberNavigationEventState
import io.arrufat.trapezist.core.SplitMode
import io.arrufat.trapezist.home.Home
import io.arrufat.trapezist.home.PasswordDialog
import io.arrufat.trapezist.reader.LeaveDialog
import io.arrufat.trapezist.reader.OrganizePages
import io.arrufat.trapezist.reader.Reader
import io.arrufat.trapezist.reader.SaveProblemDialog
import io.arrufat.trapezist.reader.ToolsHost
import io.arrufat.trapezist.resources.*
import kotlinx.coroutines.delay
import org.jetbrains.compose.resources.painterResource
import org.jetbrains.compose.resources.stringResource

/** Root application screen coordinating Home, document loading, Organize Pages, and Reader. */
@Composable
fun Viewer(model: ViewerModel) = CompositionLocalProvider(LocalPlatform provides model.platform) {
    val tools = model.tools
    val pick = rememberOpenDocument { model.open(it) }
    val copier = rememberSaveCopy { target ->
        if (target != null) model.save(to = target) else model.dismissSaveProblem()
    }
    var pendingSave by remember { mutableStateOf<((Place) -> Unit)?>(null) }
    val toolSaver = rememberSaveCopyAs { target ->
        val pending = pendingSave ?: return@rememberSaveCopyAs
        pendingSave = null
        if (target != null) pending(target)
    }
    fun saveToolOutput(name: String, mimeType: String = "application/pdf", run: (Place) -> Unit) {
        pendingSave = run
        toolSaver(name, mimeType)
    }
    val formDataSavedMsg = stringResource(Res.string.form_data_exported)
    val formDataSaver = rememberSaveBytes { ok ->
        if (ok) model.platform.notify(formDataSavedMsg)
    }
    val splitSaver = rememberSaveCopy { target ->
        tools.onSplitDestination(target)
    }
    LaunchedEffect(tools.pendingSplitPart) {
        tools.consumePendingSplitPart()?.let(splitSaver)
    }

    val recents by model.recentItems.collectAsStateWithLifecycle(initialValue = null)
    Surface(Modifier.fillMaxSize(), color = MaterialTheme.colorScheme.surfaceContainer) {
        val motion = MaterialTheme.motionScheme
        val opening = model.viewing == Viewing.Opening
        val slowOpening by produceState(false, opening) {
            value = false
            if (opening) {
                delay(SlowOpening)
                value = true
            }
        }
        val screenKey: Any = when (val viewing = model.viewing) {
            Viewing.Nothing, is Viewing.Failed, is Viewing.NeedsPassword -> 0
            Viewing.Opening -> if (slowOpening) 1 else 0
            is Viewing.Open -> if (model.organizing != null) Organizing(viewing.opened) else viewing.opened
        }
        val home: @Composable () -> Unit = {
            val failure = model.viewing as? Viewing.Failed
            val list = recents
            when {
                list == null -> {}
                list.isEmpty() -> Prompt(onOpen = pick, failure = failure)
                else -> Home(
                    recents = list,
                    failure = failure,
                    settings = model.settings,
                    onSettings = model::updateSettings,
                    onOpen = pick,
                    onPick = { model.open(it.place) },
                    search = model.homeSearch,
                    fullText = model.fullText,
                    onPickFound = { recent, query, options, page -> model.openFound(recent.place, query, options, page) },
                    onForget = model::forget,
                    onDismissFailure = model::dismissFailure,
                )
            }
        }
        SharedTransitionLayout {
            AnimatedContent(
                targetState = screenKey,
                transitionSpec = {
                    fadeIn(motion.defaultEffectsSpec()) togetherWith fadeOut(motion.fastEffectsSpec())
                },
                label = "viewer",
            ) { target ->
                CompositionLocalProvider(LocalScreenScopes provides ScreenScopes(this@SharedTransitionLayout, this)) {
                    when (target) {
                        0 -> home()
                        1 -> Opening(model.opening)
                        // Stop rendering immediately once superseded because the old document is closing or reloading.
                        is Organizing -> if ((model.viewing as? Viewing.Open)?.opened === target.opened) {
                            model.organizing?.let { page -> OrganizePages(target.opened, page, dark = model.settings.dark ?: isSystemInDarkTheme(), onDone = model::doneOrganizing) }
                        }
                        is Opened -> {
                            val open = (model.viewing as? Viewing.Open)?.opened === target && model.organizing == null
                            val leave = { model.leave(model::closeDocument) }
                            LeavingByGesture(
                                enabled = open && model.platform.backLeavesDocument,
                                onLeave = {
                                    leave()
                                    model.leaving == null
                                },
                                behind = home,
                                modifier = Modifier.documentBounds(target.place, MaterialTheme.shapes.large),
                            ) {
                                if (open) {
                                    val host = remember(target, pick, copier, toolSaver, formDataSaver) {
                                        val toolsHost = ToolsHost(
                                            onRewrite = { run ->
                                                val suffix = run.tool.suffix ?: "copy"
                                                val name = "${target.document.name}-$suffix.pdf"
                                                saveToolOutput(name) { tools.runRewrite(run, it, name) }
                                            },
                                            onExport = { req ->
                                                val ext = req.outputExtension(target.document.pageCount)
                                                val mime = req.outputMimeType(target.document.pageCount)
                                                val name = "${target.document.name}.$ext"
                                                saveToolOutput(name, mime) { tools.runExport(req, it, name) }
                                            },
                                            onMerge = { req ->
                                                val name = "${target.document.name}-merged.pdf"
                                                saveToolOutput(name) { tools.runMerge(req, it, name) }
                                            },
                                            onSplit = { req ->
                                                if (req.mode is SplitMode.Range) {
                                                    val name = "${target.document.name}-split.pdf"
                                                    saveToolOutput(name) { tools.runSplitSingle(req, it, name) }
                                                } else {
                                                    tools.runSplitMulti(req)
                                                }
                                            },
                                            compared = { tools.compared },
                                            comparing = { tools.comparing },
                                            onCompare = tools::compare,
                                            onCompareForget = tools::forgetCompared,
                                            onCompareReport = { comparison ->
                                                val name = "${target.document.name}-comparison.pdf"
                                                saveToolOutput(name) { tools.runCompareReport(comparison, it, name) }
                                            },
                                            onSign = { req ->
                                                val name = "${target.document.name}-signed.pdf"
                                                saveToolOutput(name) { tools.runSignPdf(req, it, name) }
                                            },
                                        )
                                        ViewerHost(
                                            onUpdateSettings = model::updateSettings,
                                            onBack = leave,
                                            onOpen = { model.leave(pick) },
                                            onSave = { model.save() },
                                            onSaveCopy = {
                                                model.beginCopy()
                                                copier("${target.document.name}.pdf")
                                            },
                                            onShare = model::share.takeIf { model.platform.sharesDocuments },
                                            onMoved = { model.moved(target, it) },
                                            onBookLayout = model::changeBookLayout,
                                            onOrganize = model::organize,
                                            onPagesChanged = { at, tool -> model.pagesChanged(target, at, tool) },
                                            toolProgress = { tools.progress },
                                            toolsHost = toolsHost,
                                            onToolsClosed = tools::dismiss,
                                            onExportFormData = { format ->
                                                tools.exportFormData(format) { name, mime, bytes ->
                                                    formDataSaver(name, mime, bytes)
                                                }
                                            },
                                            onImportFormData = tools::importFormData,
                                            onRemoveLatestSignature = {
                                                val name = "${target.document.name}-unsigned.pdf"
                                                saveToolOutput(name) { tools.removeLatestSignature(it, name) }
                                            },
                                            searchOnOpen = { model.searchOnOpen },
                                            onSearchStarted = model::searchStarted,
                                        )
                                    }
                                    // Temporary Wave-2 bridge unpacking ViewerHost into Reader's pre-M7 signature.
                                    Reader(
                                        opened = target,
                                        settings = model.settings,
                                        onUpdateSettings = host.onUpdateSettings,
                                        onBack = host.onBack,
                                        onOpen = host.onOpen,
                                        onSave = host.onSave,
                                        onSaveCopy = host.onSaveCopy,
                                        onShare = host.onShare,
                                        onMoved = host.onMoved,
                                        onBookLayout = host.onBookLayout,
                                        onOrganize = host.onOrganize,
                                        onPagesChanged = host.onPagesChanged,
                                        toolProgress = host.toolProgress(),
                                        toolsHost = host.toolsHost,
                                        onToolsClosed = host.onToolsClosed,
                                        onExportFormData = host.onExportFormData,
                                        onImportFormData = host.onImportFormData,
                                        onRemoveLatestSignature = host.onRemoveLatestSignature,
                                        searchOnOpen = host.searchOnOpen(),
                                        onSearchStarted = host.onSearchStarted,
                                    )
                                }
                            }
                        }
                    }
                }
            }
        }
        val viewing = model.viewing
        if (viewing is Viewing.NeedsPassword) {
            PasswordDialog(viewing, onSubmit = model::submitPassword, onCancel = model::cancelPassword)
        }
        if (viewing is Viewing.Open) {
            val opened = viewing.opened
            val saveCopy = {
                model.beginCopy()
                copier("${opened.document.name}.pdf")
            }
            if (model.leaving != null) {
                LeaveDialog(opened.document.name, onSave = model::saveAndLeave, onDiscard = model::discardAndLeave, onStay = model::stay)
            }
            model.saveProblem?.let { problem ->
                SaveProblemDialog(problem, onOverwrite = { model.save(overwrite = true) }, onSaveCopy = saveCopy, onDismiss = model::dismissSaveProblem)
            }
        }
    }
}

@Composable
private fun LeavingByGesture(
    enabled: Boolean,
    onLeave: () -> Boolean,
    behind: @Composable () -> Unit,
    modifier: Modifier = Modifier,
    content: @Composable () -> Unit,
) {
    val back = rememberNavigationEventState(NavigationEventInfo.None)
    var held by remember { mutableFloatStateOf(0f) }
    val last = remember { floatArrayOf(0f, 0f) }
    NavigationBackHandler(back, isBackEnabled = enabled) {
        held = last[0]
        if (!onLeave()) held = 0f
    }
    val live = (back.transitionState as? NavigationEventTransitionState.InProgress)?.latestEvent
    if (live != null) {
        last[0] = live.progress
        last[1] = if (live.swipeEdge == NavigationEvent.EDGE_RIGHT) -1f else 1f
    }
    val progress by animateFloatAsState(
        live?.progress ?: held,
        if (live != null) snap() else MaterialTheme.motionScheme.defaultSpatialSpec<Float>(),
        label = "leaving",
    )
    val density = LocalDensity.current
    val corner = with(density) { 32.dp.toPx() }
    val shift = with(density) { 8.dp.toPx() }
    // Disable shared bounds on the preview behind the swipe so cards don't pair mid-gesture.
    if (progress > 0f) CompositionLocalProvider(LocalScreenScopes provides null) { behind() }
    Box(
        modifier.graphicsLayer {
            val scale = 1f - 0.1f * progress
            scaleX = scale
            scaleY = scale
            translationX = last[1] * (size.width / 20f - shift) * progress
            shape = RoundedCornerShape(corner * progress)
            clip = progress > 0f
        }
            .background(MaterialTheme.colorScheme.surfaceContainer),
    ) {
        content()
    }
}

private const val SlowOpening = 400L

@OptIn(ExperimentalMaterial3ExpressiveApi::class)
@Composable
private fun Opening(place: Place?) {
    Box(
        Modifier
            .fillMaxSize()
            .documentBounds(place, MaterialTheme.shapes.large)
            .background(MaterialTheme.colorScheme.surfaceContainer),
        contentAlignment = Alignment.Center,
    ) {
        LoadingIndicator(Modifier.size(96.dp))
    }
}

@OptIn(ExperimentalMaterial3ExpressiveApi::class)
@Composable
private fun Prompt(onOpen: () -> Unit, failure: Viewing.Failed? = null) = BoxWithConstraints(
    Modifier.fillMaxSize().windowInsetsPadding(WindowInsets.safeDrawing),
) {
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
                painterResource(if (failure == null) Res.drawable.ic_launcher_monochrome else Res.drawable.ic_description),
                contentDescription = null,
                modifier = Modifier.size(if (failure == null) 148.dp else 72.dp),
                tint = if (failure == null) colors.onPrimaryContainer else colors.onErrorContainer,
            )
        }
        Spacer(Modifier.height(32.dp))
        Text(
            stringResource(if (failure == null) Res.string.open_document else failure.message),
            style = MaterialTheme.typography.headlineSmall,
            textAlign = TextAlign.Center,
        )
        val detail = if (failure == null) stringResource(Res.string.formats) else failure.detail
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
            Icon(painterResource(Res.drawable.ic_folder_open), contentDescription = null, Modifier.size(ButtonDefaults.MediumIconSize))
            Spacer(Modifier.size(ButtonDefaults.MediumIconSpacing))
            Text(
                stringResource(if (failure == null) Res.string.open else Res.string.open_another),
                style = ButtonDefaults.textStyleFor(ButtonDefaults.MediumContainerHeight),
            )
        }
    }
}

private data class Organizing(val opened: Opened)
