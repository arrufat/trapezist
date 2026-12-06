package io.arrufat.trapezist

import androidx.activity.compose.BackHandler
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.animation.AnimatedContent
import androidx.compose.animation.fadeIn
import androidx.compose.animation.fadeOut
import androidx.compose.animation.togetherWith
import androidx.compose.foundation.background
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
import androidx.compose.runtime.getValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.unit.dp
import androidx.core.net.toUri
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import io.arrufat.trapezist.home.Home
import io.arrufat.trapezist.home.PasswordDialog
import io.arrufat.trapezist.reader.LeaveDialog
import io.arrufat.trapezist.reader.OrganizePages
import io.arrufat.trapezist.reader.Reader
import io.arrufat.trapezist.reader.SaveProblemDialog

/** The formats MuPDF opens */
private val documentTypes = arrayOf(
    "application/pdf",
    "application/epub+zip",
    "application/oxps",
    "application/vnd.ms-xpsdocument",
    "application/vnd.comicbook+zip",
    "application/x-cbz",
)

@Composable
fun Viewer(model: ViewerModel) {
    val picker = rememberLauncherForActivityResult(ActivityResultContracts.OpenDocument()) { picked ->
        if (picked != null) model.open(picked)
    }
    val pick = { picker.launch(documentTypes) }
    val copier = rememberLauncherForActivityResult(ActivityResultContracts.CreateDocument("application/pdf")) { target ->
        if (target != null) model.save(to = target) else model.dismissSaveProblem()
    }
    // Null until read from storage, so the prompt doesn't flash before them
    val recents by model.recentItems.collectAsStateWithLifecycle(initialValue = null)
    // A Surface, so text everywhere takes the theme's content color
    Surface(Modifier.fillMaxSize(), color = MaterialTheme.colorScheme.surfaceContainer) {
        val motion = MaterialTheme.motionScheme
        val screenKey: Any = when (val viewing = model.viewing) {
            Viewing.Nothing, is Viewing.Failed, is Viewing.NeedsPassword -> 0
            Viewing.Opening -> 1
            is Viewing.Open -> if (model.organizing != null) Organizing(viewing.opened) else viewing.opened
        }
        AnimatedContent(
            targetState = screenKey,
            transitionSpec = {
                fadeIn(motion.defaultEffectsSpec()) togetherWith fadeOut(motion.fastEffectsSpec())
            },
            label = "viewer",
        ) { target ->
            when (target) {
                0 -> {
                    val failure = model.viewing as? Viewing.Failed
                    val list = recents
                    when {
                        list == null -> {}
                        list.isEmpty() -> Prompt(onOpen = pick, failure = failure)
                        else -> Home(
                            recents = list,
                            failure = failure,
                            onOpen = pick,
                            onPick = { model.open(it.uri.toUri()) },
                            onForget = model::forget,
                            onDismissFailure = model::dismissFailure,
                        )
                    }
                }
                1 -> Opening()
                // Gone as soon as it isn't the one open, not when it has faded: its document is
                // being closed or opened again, and nothing may draw from it meanwhile
                is Organizing -> if ((model.viewing as? Viewing.Open)?.opened === target.opened) {
                    model.organizing?.let { page -> OrganizePages(target.opened, page, onDone = model::doneOrganizing) }
                }
                is Opened -> if ((model.viewing as? Viewing.Open)?.opened === target && model.organizing == null) {
                    val saveCopy = {
                        model.beginCopy()
                        copier.launch("${target.document.name}.pdf")
                    }
                    val leave = { model.leave(model::closeDocument) }
                    BackHandler(onBack = leave)
                    Reader(
                        target,
                        settings = model.settings,
                        onUpdateSettings = model::updateSettings,
                        onBack = leave,
                        onOpen = { model.leave(pick) },
                        onSave = { model.save() },
                        onSaveCopy = saveCopy,
                        onMoved = { model.moved(target, it) },
                        onTextSize = model::changeTextSize,
                        onSpreads = model::changeSpreads,
                        onOrganize = model::organize,
                        onPagesChanged = { at, tool -> model.pagesChanged(target, at, tool) },
                    )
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
                copier.launch("${opened.document.name}.pdf")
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

@OptIn(ExperimentalMaterial3ExpressiveApi::class)
@Composable
private fun Opening() {
    Box(Modifier.fillMaxSize(), contentAlignment = Alignment.Center) {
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
                painterResource(if (failure == null) R.drawable.ic_launcher_monochrome else R.drawable.ic_description),
                contentDescription = null,
                modifier = Modifier.size(if (failure == null) 148.dp else 72.dp),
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

/** The screen that organizes [opened]'s pages, told apart from reading it */
private data class Organizing(val opened: Opened)
