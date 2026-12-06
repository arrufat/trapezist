package io.arrufat.trapezist.reader

import androidx.compose.material3.AlertDialog
import androidx.compose.material3.Button
import androidx.compose.material3.ButtonDefaults
import androidx.compose.material3.ExperimentalMaterial3ExpressiveApi
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.ui.res.stringResource
import io.arrufat.trapezist.R
import io.arrufat.trapezist.SaveProblem

@OptIn(ExperimentalMaterial3ExpressiveApi::class)
@Composable
fun LeaveDialog(name: String, onSave: () -> Unit, onDiscard: () -> Unit, onStay: () -> Unit) {
    AlertDialog(
        onDismissRequest = onStay,
        title = { Text(stringResource(R.string.save_changes, name)) },
        text = { Text(stringResource(R.string.save_changes_body)) },
        confirmButton = {
            Button(onClick = onSave, shapes = ButtonDefaults.shapes()) {
                Text(stringResource(R.string.save))
            }
        },
        dismissButton = {
            TextButton(
                onClick = onDiscard,
                shapes = ButtonDefaults.shapes(),
                colors = ButtonDefaults.textButtonColors(contentColor = MaterialTheme.colorScheme.error),
            ) {
                Text(stringResource(R.string.discard))
            }
            TextButton(onClick = onStay, shapes = ButtonDefaults.shapes()) {
                Text(stringResource(android.R.string.cancel))
            }
        },
    )
}

@OptIn(ExperimentalMaterial3ExpressiveApi::class)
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
        confirmButton = {
            Button(onClick = onSaveCopy, shapes = ButtonDefaults.shapes()) {
                Text(stringResource(R.string.save_copy))
            }
        },
        dismissButton = {
            if (problem == SaveProblem.Changed) {
                TextButton(
                    onClick = onOverwrite,
                    shapes = ButtonDefaults.shapes(),
                    colors = ButtonDefaults.textButtonColors(contentColor = MaterialTheme.colorScheme.error),
                ) {
                    Text(stringResource(R.string.overwrite))
                }
            }
            TextButton(onClick = onDismiss, shapes = ButtonDefaults.shapes()) {
                Text(stringResource(android.R.string.cancel))
            }
        },
    )
}
