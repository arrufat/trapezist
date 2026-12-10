package io.arrufat.trapezist.reader

import androidx.compose.animation.AnimatedContent
import androidx.compose.animation.AnimatedVisibility
import androidx.compose.animation.expandVertically
import androidx.compose.animation.fadeIn
import androidx.compose.animation.fadeOut
import androidx.compose.animation.shrinkVertically
import androidx.compose.animation.togetherWith
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.selection.selectable
import androidx.compose.foundation.text.input.TextFieldState
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.Button
import androidx.compose.material3.ExperimentalMaterial3ExpressiveApi
import androidx.compose.material3.Icon
import androidx.compose.material3.LinearWavyProgressIndicator
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedSecureTextField
import androidx.compose.material3.RadioButton
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.produceState
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.unit.dp
import io.arrufat.trapezist.Opened
import io.arrufat.trapezist.core.Compression
import io.arrufat.trapezist.core.PasswordChange
import io.arrufat.trapezist.core.Rewrite
import io.arrufat.trapezist.resources.*
import org.jetbrains.compose.resources.DrawableResource
import org.jetbrains.compose.resources.StringResource
import org.jetbrains.compose.resources.painterResource
import org.jetbrains.compose.resources.stringResource

/** The desktop's tools on the open PDF, each writing a copy named with its [suffix]; in
 *  the desktop's order, the file's tools before its password's */
enum class PdfTool(val title: StringResource, val detail: StringResource, val action: StringResource, val icon: DrawableResource, val suffix: String) {
    Compress(Res.string.compress_pdf, Res.string.compress_detail, Res.string.compress, Res.drawable.ic_compress, "compressed"),
    Flatten(Res.string.flatten_pdf, Res.string.flatten_detail, Res.string.flatten, Res.drawable.ic_layers, "flattened"),
    Repair(Res.string.repair_pdf, Res.string.repair_detail, Res.string.repair, Res.drawable.ic_healing, "repaired"),
    Protect(Res.string.protect_pdf, Res.string.protect_detail, Res.string.protect, Res.drawable.ic_lock, "protected"),
    Unprotect(Res.string.remove_password, Res.string.remove_password_detail, Res.string.remove, Res.drawable.ic_lock_open, "unlocked"),
}

/** A tool's run, as the sheet asked for it: [password] opens the PDF, null for the document's own */
class ToolRun(val tool: PdfTool, val rewrite: Rewrite, val password: String?)

/** What the sheet shows of a run under way, or that failed */
sealed interface ToolProgress {
    data object Running : ToolProgress
    data class Failed(val message: String?) : ToolProgress
}

private val Levels = listOf(
    Triple(Compression.Lossless, Res.string.lossless, Res.string.lossless_detail),
    Triple(Compression.Balanced, Res.string.balanced, Res.string.balanced_detail),
    Triple(Compression.Smallest, Res.string.smallest, Res.string.smallest_detail),
)

/**
 * The tools, then one's options; [onRun] asks where to write the copy, saving the document's
 * changes first. [progress] shows what became of it, the sheet staying until the copy opens.
 */
@Composable
internal fun ToolsSheet(opened: Opened, progress: ToolProgress?, onRun: (ToolRun) -> Unit, onDismiss: () -> Unit) {
    var chosen by remember { mutableStateOf<PdfTool?>(null) }
    val encrypted by produceState(false, opened.document) {
        value = opened.document.metadata("encryption")?.let { it.isNotBlank() && it != "None" } ?: false
    }
    val running = progress == ToolProgress.Running
    val motion = MaterialTheme.motionScheme
    ReaderSheet(stringResource(chosen?.title ?: Res.string.tools), onDismiss, Modifier.verticalScroll(rememberScrollState())) {
        AnimatedContent(chosen, transitionSpec = { fadeIn(motion.defaultEffectsSpec()) togetherWith fadeOut(motion.fastEffectsSpec()) }) { tool ->
            Column(verticalArrangement = Arrangement.spacedBy(12.dp)) {
                if (tool == null) {
                    PdfTool.entries.filter { it != PdfTool.Unprotect || encrypted }.forEach { ToolRow(it) { chosen = it } }
                } else {
                    if (opened.edits.unsaved) {
                        Text(stringResource(Res.string.unsaved_saved_first), style = MaterialTheme.typography.bodyMedium, color = MaterialTheme.colorScheme.onSurfaceVariant)
                    }
                    ToolOptions(tool, progress, onBack = { chosen = null }, onRun = onRun)
                }
            }
        }
    }
}

@Composable
private fun ToolRow(tool: PdfTool, onClick: () -> Unit) {
    Row(
        Modifier.fillMaxWidth().heightIn(min = 56.dp).clip(MaterialTheme.shapes.large).clickable(onClick = onClick).padding(horizontal = 4.dp, vertical = 8.dp),
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(16.dp),
    ) {
        Icon(painterResource(tool.icon), contentDescription = null, tint = MaterialTheme.colorScheme.onSurfaceVariant)
        Column(Modifier.weight(1f)) {
            Text(stringResource(tool.title), style = MaterialTheme.typography.bodyLarge)
            Text(stringResource(tool.detail), style = MaterialTheme.typography.bodyMedium, color = MaterialTheme.colorScheme.onSurfaceVariant)
        }
    }
}

@OptIn(ExperimentalMaterial3ExpressiveApi::class)
@Composable
private fun ToolOptions(tool: PdfTool, progress: ToolProgress?, onBack: () -> Unit, onRun: (ToolRun) -> Unit) {
    val running = progress == ToolProgress.Running
    // Each tool's choices, as the desktop's dialogs offer them
    var level by remember { mutableStateOf(Compression.Balanced) }
    var annots by remember { mutableStateOf(true) }
    var fields by remember { mutableStateOf(true) }
    var redraw by remember { mutableStateOf(false) }
    var require by remember { mutableStateOf(true) }
    var restrict by remember { mutableStateOf(false) }
    var print by remember { mutableStateOf(true) }
    var copy by remember { mutableStateOf(true) }
    var edit by remember { mutableStateOf(false) }
    val password = remember { TextFieldState() }
    val confirm = remember { TextFieldState() }
    val owner = remember { TextFieldState() }

    val mismatch = require && confirm.text.isNotEmpty() && password.text.toString() != confirm.text.toString()
    // Restrictions an opening password would lift aren't any
    val sameAsOpening = require && owner.text.isNotEmpty() && owner.text.toString() == password.text.toString()
    val ready = !running && when (tool) {
        PdfTool.Protect -> (require || restrict) &&
            (!require || (password.text.isNotEmpty() && password.text.toString() == confirm.text.toString())) &&
            (!restrict || (owner.text.isNotEmpty() && !sameAsOpening))
        PdfTool.Flatten -> annots || fields
        else -> true
    }
    when (tool) {
        PdfTool.Compress -> Levels.forEach { (value, label, detail) ->
            Row(
                Modifier.fillMaxWidth().clip(MaterialTheme.shapes.large).selectable(level == value, role = Role.RadioButton) { level = value }.padding(vertical = 4.dp),
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.spacedBy(12.dp),
            ) {
                RadioButton(selected = level == value, onClick = null)
                Column {
                    Text(stringResource(label), style = MaterialTheme.typography.bodyLarge)
                    Text(stringResource(detail), style = MaterialTheme.typography.bodyMedium, color = MaterialTheme.colorScheme.onSurfaceVariant)
                }
            }
        }
        PdfTool.Protect -> {
            SwitchRow(Res.string.require_password, Res.string.require_password_detail, require, onChange = { require = it })
            AnimatedVisibility(require, enter = expandVertically() + fadeIn(), exit = shrinkVertically() + fadeOut()) {
                Column(verticalArrangement = Arrangement.spacedBy(8.dp)) {
                    OutlinedSecureTextField(password, Modifier.fillMaxWidth(), label = { Text(stringResource(Res.string.password)) })
                    OutlinedSecureTextField(
                        confirm,
                        Modifier.fillMaxWidth(),
                        label = { Text(stringResource(Res.string.confirm_password)) },
                        isError = mismatch,
                        supportingText = if (mismatch) ({ Text(stringResource(Res.string.passwords_differ)) }) else null,
                    )
                }
            }
            SwitchRow(Res.string.restrict_permissions, Res.string.restrict_permissions_detail, restrict, onChange = { restrict = it })
            AnimatedVisibility(restrict, enter = expandVertically() + fadeIn(), exit = shrinkVertically() + fadeOut()) {
                Column(verticalArrangement = Arrangement.spacedBy(4.dp)) {
                    SwitchRow(Res.string.allow_printing, checked = print, onChange = { print = it })
                    SwitchRow(Res.string.allow_copying, Res.string.allow_copying_detail, copy, onChange = { copy = it })
                    SwitchRow(Res.string.allow_editing, Res.string.allow_editing_detail, edit, onChange = { edit = it })
                    OutlinedSecureTextField(
                        owner,
                        Modifier.fillMaxWidth(),
                        label = { Text(stringResource(Res.string.permissions_password)) },
                        isError = sameAsOpening,
                        supportingText = { Text(stringResource(if (sameAsOpening) Res.string.permissions_password_same else Res.string.permissions_password_detail)) },
                    )
                }
            }
        }
        PdfTool.Unprotect -> OutlinedSecureTextField(
            owner,
            Modifier.fillMaxWidth(),
            label = { Text(stringResource(Res.string.owner_password)) },
            supportingText = { Text(stringResource(Res.string.owner_password_detail)) },
        )
        PdfTool.Flatten -> {
            Text(stringResource(Res.string.flatten_note), style = MaterialTheme.typography.bodyMedium, color = MaterialTheme.colorScheme.onSurfaceVariant)
            SwitchRow(Res.string.flatten_annotations, Res.string.flatten_annotations_detail, annots, onChange = { annots = it })
            SwitchRow(Res.string.form_fields, Res.string.flatten_fields_detail, fields, onChange = { fields = it })
        }
        PdfTool.Repair -> SwitchRow(Res.string.redraw_fields, Res.string.redraw_fields_detail, redraw, onChange = { redraw = it })
    }
    when (progress) {
        ToolProgress.Running -> LinearWavyProgressIndicator(Modifier.fillMaxWidth())
        is ToolProgress.Failed -> Text(
            progress.message ?: stringResource(Res.string.tool_failed),
            style = MaterialTheme.typography.bodyMedium,
            color = MaterialTheme.colorScheme.error,
        )
        null -> {}
    }
    Row(Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.spacedBy(8.dp, Alignment.End)) {
        TextButton(onClick = onBack, enabled = !running) { Text(stringResource(Res.string.back)) }
        Button(
            enabled = ready,
            onClick = {
                val ownerText = owner.text.toString().ifEmpty { null }
                val rewrite = when (tool) {
                    PdfTool.Compress -> Rewrite(compression = level)
                    PdfTool.Protect -> Rewrite(
                        password = PasswordChange.Set,
                        userPassword = if (require) password.text.toString() else null,
                        ownerPassword = if (restrict) ownerText else null,
                        denyPrint = restrict && !print,
                        denyCopy = restrict && !copy,
                        denyEdit = restrict && !edit,
                    )
                    PdfTool.Unprotect -> Rewrite(password = PasswordChange.Remove)
                    PdfTool.Flatten -> Rewrite(flattenAnnots = annots, flattenFields = fields)
                    PdfTool.Repair -> Rewrite(redrawFields = redraw)
                }
                onRun(ToolRun(tool, rewrite, if (tool == PdfTool.Unprotect) ownerText else null))
            },
        ) { Text(stringResource(tool.action)) }
    }
}
