package io.arrufat.trapezist.reader

import androidx.compose.material3.AlertDialog
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.ui.res.stringResource
import io.arrufat.trapezist.R
import io.arrufat.trapezist.SaveProblem

/** Asks whether to save [name]'s changes before leaving it */
@Composable
fun LeaveDialog(name: String, onSave: () -> Unit, onDiscard: () -> Unit, onStay: () -> Unit) {
    AlertDialog(
        onDismissRequest = onStay,
        title = { Text(stringResource(R.string.save_changes, name)) },
        text = { Text(stringResource(R.string.save_changes_body)) },
        confirmButton = { TextButton(onClick = onSave) { Text(stringResource(R.string.save)) } },
        dismissButton = {
            TextButton(onClick = onDiscard) { Text(stringResource(R.string.discard)) }
            TextButton(onClick = onStay) { Text(stringResource(android.R.string.cancel)) }
        },
    )
}

/** Says why a save stopped short, offering what can be done instead */
@Composable
fun SaveProblemDialog(problem: SaveProblem, onOverwrite: () -> Unit, onSaveCopy: () -> Unit, onDismiss: () -> Unit) {
    val (title, body) = when (problem) {
        SaveProblem.ReadOnly -> stringResource(R.string.read_only) to stringResource(R.string.read_only_body)
        SaveProblem.Changed -> stringResource(R.string.changed_elsewhere) to stringResource(R.string.changed_elsewhere_body)
        is SaveProblem.Failed -> stringResource(R.string.save_failed) to (problem.detail ?: stringResource(R.string.save_failed_body))
    }
    AlertDialog(
        onDismissRequest = onDismiss,
        title = { Text(title) },
        text = { Text(body) },
        confirmButton = { TextButton(onClick = onSaveCopy) { Text(stringResource(R.string.save_copy)) } },
        dismissButton = {
            if (problem == SaveProblem.Changed) TextButton(onClick = onOverwrite) { Text(stringResource(R.string.overwrite)) }
            TextButton(onClick = onDismiss) { Text(stringResource(android.R.string.cancel)) }
        },
    )
}
