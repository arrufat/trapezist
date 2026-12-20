@file:OptIn(ExperimentalComposeUiApi::class)

package io.arrufat.trapezist

import io.arrufat.trapezist.resources.*
import androidx.compose.animation.AnimatedContent
import androidx.compose.animation.SharedTransitionLayout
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
import androidx.compose.ui.ExperimentalComposeUiApi
import androidx.compose.animation.core.animateFloatAsState
import androidx.compose.animation.core.snap
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.runtime.mutableFloatStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import kotlinx.coroutines.delay
import androidx.compose.runtime.produceState
import androidx.compose.runtime.setValue
import androidx.compose.ui.graphics.graphicsLayer
import androidx.compose.ui.platform.LocalDensity
import androidx.navigationevent.NavigationEvent
import androidx.navigationevent.NavigationEventInfo
import androidx.navigationevent.NavigationEventTransitionState
import androidx.navigationevent.compose.NavigationBackHandler
import androidx.navigationevent.compose.rememberNavigationEventState
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.getValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import org.jetbrains.compose.resources.painterResource
import org.jetbrains.compose.resources.stringResource
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.unit.dp
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import io.arrufat.trapezist.core.Copy
import io.arrufat.trapezist.core.SplitMode
import io.arrufat.trapezist.home.Home
import io.arrufat.trapezist.home.PasswordDialog
import io.arrufat.trapezist.reader.LeaveDialog
import io.arrufat.trapezist.reader.OrganizePages
import io.arrufat.trapezist.reader.Reader
import io.arrufat.trapezist.reader.SaveProblemDialog
import io.arrufat.trapezist.reader.ToolRun
import io.arrufat.trapezist.reader.ToolsHost
import io.arrufat.trapezist.reader.tools.CompareRequest
import io.arrufat.trapezist.reader.tools.ExportRequest
import io.arrufat.trapezist.reader.tools.MergeRequest
import io.arrufat.trapezist.reader.tools.SignRequest
import io.arrufat.trapezist.reader.tools.SplitRequest

@Composable
fun Viewer(model: ViewerModel) = CompositionLocalProvider(LocalPlatform provides model.platform) {
    val pick = rememberOpenDocument { model.open(it) }
    val copier = rememberSaveCopy { target ->
        if (target != null) model.save(to = target) else model.dismissSaveProblem()
    }
    // A tool's output while a destination place is chosen
    var pendingSave by remember { mutableStateOf<PendingToolSave?>(null) }
    val toolSaver = rememberSaveCopyAs { target ->
        val pending = pendingSave ?: return@rememberSaveCopyAs
        pendingSave = null
        if (target == null) return@rememberSaveCopyAs
        when (pending) {
            is PendingToolSave.RewriteRun -> model.runTool(pending.run, target, pending.name)
            is PendingToolSave.Export -> model.runExport(pending.request, target, pending.name)
            is PendingToolSave.Merge -> model.runMerge(pending.request, target, pending.name)
            is PendingToolSave.SplitSingle -> model.runSplitSingle(pending.request, target, pending.name)
            is PendingToolSave.CompareReport -> model.runCompareReport(pending.request, target, pending.name)
            is PendingToolSave.Sign -> model.runSignPdf(pending.request, target, pending.name)
            is PendingToolSave.RemoveSignature -> model.removeLatestSignature(target, pending.name)
        }
    }
    val formDataSavedMsg = stringResource(Res.string.form_data_exported)
    val formDataSaver = rememberSaveBytes { ok ->
        if (ok) model.platform.notify(formDataSavedMsg)
    }
    // Sequential save queue for multi-file Split PDF outputs (EveryN / EachPage)
    var splitQueue by remember { mutableStateOf<Pair<List<Pair<String, Copy>>, Int>?>(null) }
    val launchSplitPart = remember { arrayOfNulls<(String) -> Unit>(1) }
    val splitSaver = rememberSaveCopy { target ->
        val (parts, savedCount) = splitQueue ?: return@rememberSaveCopy
        splitQueue = null
        if (target == null) {
            model.finishMultiSplit(savedCount, parts)
            return@rememberSaveCopy
        }
        val (_, copy) = parts.first()
        val rest = parts.drop(1)
        model.writeSplitPart(copy, target) { ok ->
            if (!ok) {
                model.finishMultiSplit(savedCount, rest, failed = true)
            } else if (rest.isEmpty()) {
                model.finishMultiSplit(savedCount + 1, emptyList())
            } else {
                splitQueue = rest to (savedCount + 1)
                launchSplitPart[0]?.invoke(rest.first().first)
            }
        }
    }
    launchSplitPart[0] = splitSaver
    // Null until read from storage, so the prompt doesn't flash before them
    val recents by model.recentItems.collectAsStateWithLifecycle(initialValue = null)
    // A Surface, so text everywhere takes the theme's content color
    Surface(Modifier.fillMaxSize(), color = MaterialTheme.colorScheme.surfaceContainer) {
        val motion = MaterialTheme.motionScheme
        // A document that opens quickly goes straight from its card; one that takes a while
        // shows it's opening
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
        // What there is when nothing's open: the recent documents, else an invitation to open one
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
        // A document's card and its screen share their bounds, one growing into the other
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
                        // Gone as soon as it isn't the one open, not when it has faded: its document is
                        // being closed or opened again, and nothing may draw from it meanwhile
                        is Organizing -> if ((model.viewing as? Viewing.Open)?.opened === target.opened) {
                            model.organizing?.let { page -> OrganizePages(target.opened, page, dark = model.settings.dark ?: isSystemInDarkTheme(), onDone = model::doneOrganizing) }
                        }
                        is Opened -> {
                            val open = (model.viewing as? Viewing.Open)?.opened === target && model.organizing == null
                            val saveCopy = {
                                model.beginCopy()
                                copier("${target.document.name}.pdf")
                            }
                            val leave = { model.leave(model::closeDocument) }
                            // Its bounds stay as it goes, shrinking back into its card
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
                                    val toolsHost = remember(target) {
                                        ToolsHost(
                                            onRewrite = { run ->
                                                val suffix = run.tool.suffix ?: "copy"
                                                val name = "${target.document.name}-$suffix.pdf"
                                                pendingSave = PendingToolSave.RewriteRun(run, name)
                                                toolSaver(name, "application/pdf")
                                            },
                                            onExport = { req ->
                                                val ext = req.outputExtension(target.document.pageCount)
                                                val mime = req.outputMimeType(target.document.pageCount)
                                                val name = "${target.document.name}.$ext"
                                                pendingSave = PendingToolSave.Export(req, name)
                                                toolSaver(name, mime)
                                            },
                                            onMerge = { req ->
                                                val name = "${target.document.name}-merged.pdf"
                                                pendingSave = PendingToolSave.Merge(req, name)
                                                toolSaver(name, "application/pdf")
                                            },
                                            onSplit = { req ->
                                                if (req.mode is SplitMode.Range) {
                                                    val name = "${target.document.name}-split.pdf"
                                                    pendingSave = PendingToolSave.SplitSingle(req, name)
                                                    toolSaver(name, "application/pdf")
                                                } else {
                                                    model.prepareMultiSplit(req) { parts ->
                                                        splitQueue = parts to 0
                                                        splitSaver(parts.first().first)
                                                    }
                                                }
                                            },
                                            onCompareAnalyze = model::analyzeCompare,
                                            onCompareReport = { req ->
                                                val name = "${target.document.name}-comparison.pdf"
                                                pendingSave = PendingToolSave.CompareReport(req, name)
                                                toolSaver(name, "application/pdf")
                                            },
                                            onSign = { req ->
                                                val name = "${target.document.name}-signed.pdf"
                                                pendingSave = PendingToolSave.Sign(req, name)
                                                toolSaver(name, "application/pdf")
                                            },
                                        )
                                    }
                                    Reader(
                                        target,
                                        settings = model.settings,
                                        onUpdateSettings = model::updateSettings,
                                        onBack = leave,
                                        onOpen = { model.leave(pick) },
                                        onSave = { model.save() },
                                        onSaveCopy = saveCopy,
                                        onShare = model::share.takeIf { model.platform.sharesDocuments },
                                        onMoved = { model.moved(target, it) },
                                        onBookLayout = model::changeBookLayout,
                                        onOrganize = model::organize,
                                        onPagesChanged = { at, tool -> model.pagesChanged(target, at, tool) },
                                        toolProgress = model.toolProgress,
                                        toolsHost = toolsHost,
                                        onToolsClosed = model::dismissTool,
                                        onExportFormData = { format ->
                                            model.exportFormData(format) { name, mime, bytes ->
                                                formDataSaver(name, mime, bytes)
                                            }
                                        },
                                        onImportFormData = model::importFormData,
                                        onRemoveLatestSignature = {
                                            val name = "${target.document.name}-unsigned.pdf"
                                            pendingSave = PendingToolSave.RemoveSignature(name)
                                            toolSaver(name, "application/pdf")
                                        },
                                        searchOnOpen = model.searchOnOpen,
                                        onSearchStarted = model::searchStarted,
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

/**
 * The back gesture leaving [content], as Android's predictive back: it shrinks with the swipe over
 * what's gone back to, its corners rounding, away from the edge swiped from; let go, [onLeave] says if it's gone, else (as
 * to ask about changes first) it springs back, as when the swipe is given up
 */
@Composable
private fun LeavingByGesture(
    enabled: Boolean,
    onLeave: () -> Boolean,
    /** What's gone back to, shown behind while swiping */
    behind: @Composable () -> Unit,
    modifier: Modifier = Modifier,
    content: @Composable () -> Unit,
) {
    val back = rememberNavigationEventState(NavigationEventInfo.None)
    // Where the swipe was let go, held while the content fades away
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
    // Not a screen of the transition between them: its cards mustn't pair with this
    if (progress > 0f) CompositionLocalProvider(LocalScreenScopes provides null) { behind() }
    Box(
        modifier.graphicsLayer {
            val scale = 1f - 0.1f * progress
            scaleX = scale
            scaleY = scale
            // Away from the edge swiped from, as far as Material's predictive back goes
            translationX = last[1] * (size.width / 20f - shift) * progress
            shape = RoundedCornerShape(corner * progress)
            clip = progress > 0f
        }
            .background(MaterialTheme.colorScheme.surfaceContainer),
    ) {
        content()
    }
}

/** How long opening goes on before it shows, in milliseconds */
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

/** Nothing open yet, or it failed: an invitation to open something */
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

/** The screen that organizes [opened]'s pages, told apart from reading it */
private data class Organizing(val opened: Opened)

/** A pending tool output waiting for the platform save destination */
private sealed interface PendingToolSave {
    class RewriteRun(val run: ToolRun, val name: String) : PendingToolSave
    class Export(val request: ExportRequest, val name: String) : PendingToolSave
    class Merge(val request: MergeRequest, val name: String) : PendingToolSave
    class SplitSingle(val request: SplitRequest, val name: String) : PendingToolSave
    class CompareReport(val request: CompareRequest, val name: String) : PendingToolSave
    class Sign(val request: SignRequest, val name: String) : PendingToolSave
    class RemoveSignature(val name: String) : PendingToolSave
}
