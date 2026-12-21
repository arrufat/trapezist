package io.arrufat.trapezist.reader

import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.Button
import androidx.compose.material3.ButtonDefaults
import androidx.compose.material3.ExperimentalMaterial3ExpressiveApi
import androidx.compose.material3.FilledTonalButton
import androidx.compose.material3.Icon
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.unit.dp
import io.arrufat.trapezist.core.FormDataFormat
import io.arrufat.trapezist.resources.*
import org.jetbrains.compose.resources.DrawableResource
import org.jetbrains.compose.resources.StringResource
import org.jetbrains.compose.resources.painterResource
import org.jetbrains.compose.resources.stringResource

/** Confirmation dialog for irreversible actions with an error-styled [confirm] button. */
@OptIn(ExperimentalMaterial3ExpressiveApi::class)
@Composable
internal fun ConfirmDestructiveDialog(
    title: StringResource,
    body: StringResource,
    confirm: StringResource,
    onConfirm: () -> Unit,
    onDismiss: () -> Unit,
    icon: DrawableResource? = null,
) {
    AlertDialog(
        onDismissRequest = onDismiss,
        icon = icon?.let { { Icon(painterResource(it), contentDescription = null) } },
        title = { Text(stringResource(title)) },
        text = { Text(stringResource(body)) },
        confirmButton = {
            Button(
                onClick = onConfirm,
                shapes = ButtonDefaults.shapes(),
                colors = ButtonDefaults.buttonColors(
                    containerColor = MaterialTheme.colorScheme.error,
                    contentColor = MaterialTheme.colorScheme.onError,
                ),
            ) { Text(stringResource(confirm)) }
        },
        dismissButton = {
            TextButton(onClick = onDismiss, shapes = ButtonDefaults.shapes()) {
                Text(stringResource(Res.string.cancel))
            }
        },
    )
}

/** Confirmation dialog before permanently applying redaction marks. */
@Composable
internal fun ApplyRedactionsDialog(onApply: () -> Unit, onDismiss: () -> Unit) = ConfirmDestructiveDialog(
    title = Res.string.apply_redactions_title,
    body = Res.string.apply_redactions_body,
    confirm = Res.string.apply,
    onConfirm = onApply,
    onDismiss = onDismiss,
    icon = Res.drawable.ic_redact,
)

/** Dialog editing overlay text printed over redacted areas (up to 120 characters). */
@OptIn(ExperimentalMaterial3ExpressiveApi::class)
@Composable
internal fun RedactOverlayTextDialog(
    initialText: String,
    onSave: (String) -> Unit,
    onDismiss: () -> Unit,
) {
    var value by rememberSaveable(initialText) { mutableStateOf(initialText) }
    AlertDialog(
        onDismissRequest = onDismiss,
        icon = { Icon(painterResource(Res.drawable.ic_redact), contentDescription = null) },
        title = { Text(stringResource(Res.string.overlay_text)) },
        text = {
            OutlinedTextField(
                value = value,
                onValueChange = { if (it.length <= 120) value = it },
                placeholder = { Text(stringResource(Res.string.overlay_text_hint)) },
                singleLine = true,
                modifier = Modifier.fillMaxWidth(),
            )
        },
        confirmButton = {
            Button(onClick = { onSave(value) }, shapes = ButtonDefaults.shapes()) {
                Text(stringResource(Res.string.apply))
            }
        },
        dismissButton = {
            TextButton(onClick = onDismiss, shapes = ButtonDefaults.shapes()) {
                Text(stringResource(Res.string.cancel))
            }
        },
    )
}

/** Dialog choosing FDF or XFDF format for exporting PDF form data. */
@OptIn(ExperimentalMaterial3ExpressiveApi::class)
@Composable
internal fun ExportFormDataDialog(onExport: (FormDataFormat) -> Unit, onDismiss: () -> Unit) {
    AlertDialog(
        onDismissRequest = onDismiss,
        title = { Text(stringResource(Res.string.export_form_data_title)) },
        text = {
            Column(verticalArrangement = Arrangement.spacedBy(12.dp)) {
                Text(stringResource(Res.string.export_form_data_prompt), style = MaterialTheme.typography.bodyMedium)
                FilledTonalButton(
                    onClick = { onExport(FormDataFormat.Fdf) },
                    shapes = ButtonDefaults.shapes(),
                    modifier = Modifier.fillMaxWidth(),
                ) {
                    Text(stringResource(Res.string.form_format_fdf))
                }
                FilledTonalButton(
                    onClick = { onExport(FormDataFormat.Xfdf) },
                    shapes = ButtonDefaults.shapes(),
                    modifier = Modifier.fillMaxWidth(),
                ) {
                    Text(stringResource(Res.string.form_format_xfdf))
                }
            }
        },
        confirmButton = {},
        dismissButton = {
            TextButton(onClick = onDismiss, shapes = ButtonDefaults.shapes()) {
                Text(stringResource(Res.string.cancel))
            }
        },
    )
}
