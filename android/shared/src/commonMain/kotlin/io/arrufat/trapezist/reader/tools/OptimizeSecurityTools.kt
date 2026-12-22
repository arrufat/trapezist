package io.arrufat.trapezist.reader.tools

import androidx.compose.animation.AnimatedVisibility
import androidx.compose.animation.expandVertically
import androidx.compose.animation.fadeIn
import androidx.compose.animation.fadeOut
import androidx.compose.animation.shrinkVertically
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.text.input.TextFieldState
import androidx.compose.material3.ExperimentalMaterial3ExpressiveApi
import androidx.compose.material3.Icon
import androidx.compose.material3.ListItemDefaults
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedSecureTextField
import androidx.compose.material3.RadioButton
import androidx.compose.material3.SegmentedListItem
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableFloatStateOf
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.produceState
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.unit.dp
import io.arrufat.trapezist.Opened
import io.arrufat.trapezist.core.Compression
import io.arrufat.trapezist.core.CustomCompress
import io.arrufat.trapezist.core.PasswordChange
import io.arrufat.trapezist.core.Rewrite
import io.arrufat.trapezist.reader.SliderRow
import io.arrufat.trapezist.reader.SwitchRow
import io.arrufat.trapezist.reader.ToolId
import io.arrufat.trapezist.reader.ToolProgress
import io.arrufat.trapezist.reader.ToolRun
import io.arrufat.trapezist.resources.*
import kotlin.math.roundToInt
import kotlinx.io.IOException
import org.jetbrains.compose.resources.StringResource
import org.jetbrains.compose.resources.painterResource
import org.jetbrains.compose.resources.stringResource

private val BalancedCustom =
    CustomCompress(garbage = 3, objectStreams = true, cleanContent = true, imageDpi = 150, jpegQuality = 75)

private enum class CompressPreset(
    val label: StringResource,
    val detail: StringResource,
    val compression: Compression?,
    /** What the custom options start from after this preset. */
    val custom: CustomCompress,
) {
    Lossless(Res.string.lossless, Res.string.lossless_detail, Compression.Lossless, CustomCompress(garbage = 3, objectStreams = true)),
    Balanced(Res.string.balanced, Res.string.balanced_detail, Compression.Balanced, BalancedCustom),
    Smallest(
        Res.string.smallest,
        Res.string.smallest_detail,
        Compression.Smallest,
        CustomCompress(
            garbage = 4,
            objectStreams = true,
            maxEffort = true,
            cleanContent = true,
            sanitize = true,
            imageDpi = 100,
            jpegQuality = 50,
        ),
    ),
    Custom(Res.string.compress_custom, Res.string.compress_custom_detail, null, BalancedCustom),
}

private val GarbageDescriptions = listOf(
    Res.string.compress_garbage_0,
    Res.string.compress_garbage_1,
    Res.string.compress_garbage_2,
    Res.string.compress_garbage_3,
    Res.string.compress_garbage_4,
)

/** PDF compression tool with presets, custom options, and capability-gated grayscale conversion. */
@OptIn(ExperimentalMaterial3ExpressiveApi::class)
@Composable
internal fun CompressToolView(
    recolorAvailable: Boolean,
    progress: ToolProgress?,
    onBack: () -> Unit,
    onRun: (ToolRun) -> Unit,
) {
    val running = progress == ToolProgress.Running
    var preset by remember { mutableStateOf(CompressPreset.Balanced) }
    var grayscale by remember { mutableStateOf(false) }

    var garbage by remember { mutableIntStateOf(BalancedCustom.garbage) }
    var objectStreams by remember { mutableStateOf(BalancedCustom.objectStreams) }
    var maxEffort by remember { mutableStateOf(BalancedCustom.maxEffort) }
    var cleanContent by remember { mutableStateOf(BalancedCustom.cleanContent) }
    var sanitize by remember { mutableStateOf(BalancedCustom.sanitize) }
    var subsetFonts by remember { mutableStateOf(BalancedCustom.subsetFonts) }
    var downsample by remember { mutableStateOf(BalancedCustom.imageDpi > 0) }
    var imageDpi by remember { mutableFloatStateOf(BalancedCustom.imageDpi.toFloat()) }
    var recompress by remember { mutableStateOf(BalancedCustom.jpegQuality > 0) }
    var jpegQuality by remember { mutableFloatStateOf(BalancedCustom.jpegQuality.toFloat()) }

    fun applyPresetToCustom(next: CompressPreset) {
        if (next != CompressPreset.Custom) {
            val d = next.custom
            garbage = d.garbage
            objectStreams = d.objectStreams
            maxEffort = d.maxEffort
            cleanContent = d.cleanContent
            sanitize = d.sanitize
            subsetFonts = d.subsetFonts
            downsample = d.imageDpi > 0
            if (d.imageDpi > 0) imageDpi = d.imageDpi.toFloat()
            recompress = d.jpegQuality > 0
            if (d.jpegQuality > 0) jpegQuality = d.jpegQuality.toFloat()
        }
        preset = next
    }

    Column(verticalArrangement = Arrangement.spacedBy(ListItemDefaults.SegmentedGap)) {
        CompressPreset.entries.forEachIndexed { index, entry ->
            SegmentedListItem(
                selected = preset == entry,
                onClick = { applyPresetToCustom(entry) },
                enabled = !running,
                shapes = ListItemDefaults.segmentedShapes(index = index, count = CompressPreset.entries.size),
                colors = ListItemDefaults.segmentedColors(),
                leadingContent = { RadioButton(selected = preset == entry, onClick = null) },
                supportingContent = { Text(stringResource(entry.detail)) },
            ) {
                Text(stringResource(entry.label))
            }
        }
    }

    if (recolorAvailable) {
        SwitchRow(
            Res.string.compress_grayscale,
            Res.string.compress_grayscale_detail,
            checked = grayscale,
            onChange = { if (!running) grayscale = it },
        )
    }

    AnimatedVisibility(preset == CompressPreset.Custom, enter = expandVertically() + fadeIn(), exit = shrinkVertically() + fadeOut()) {
        Column(verticalArrangement = Arrangement.spacedBy(8.dp)) {
            SliderRow(
                label = stringResource(Res.string.compress_garbage),
                detail = stringResource(GarbageDescriptions[garbage.coerceIn(0, 4)]),
                valueText = garbage.toString(),
                value = garbage.toFloat(),
                valueRange = 0f..4f,
                steps = 3,
                onValueChange = { garbage = it.roundToInt().coerceIn(0, 4) },
                enabled = !running,
            )
            SwitchRow(Res.string.compress_object_streams, Res.string.compress_object_streams_detail, objectStreams) { if (!running) objectStreams = it }
            SwitchRow(Res.string.compress_max_effort, Res.string.compress_max_effort_detail, maxEffort) { if (!running) maxEffort = it }
            SwitchRow(Res.string.compress_clean_content, Res.string.compress_clean_content_detail, cleanContent) { if (!running) cleanContent = it }
            SwitchRow(Res.string.compress_sanitize, Res.string.compress_sanitize_detail, sanitize) { if (!running) sanitize = it }
            SwitchRow(Res.string.compress_subset_fonts, Res.string.compress_subset_fonts_detail, subsetFonts) { if (!running) subsetFonts = it }

            SwitchRow(Res.string.compress_downsample, Res.string.compress_downsample_detail, downsample) { if (!running) downsample = it }
            AnimatedVisibility(downsample, enter = expandVertically() + fadeIn(), exit = shrinkVertically() + fadeOut()) {
                SliderRow(
                    label = stringResource(Res.string.export_resolution),
                    valueText = stringResource(Res.string.tool_dpi_value, imageDpi.roundToInt()),
                    value = imageDpi,
                    valueRange = 36f..600f,
                    onValueChange = { imageDpi = ((it / 12f).roundToInt() * 12).toFloat().coerceIn(36f, 600f) },
                    enabled = !running,
                )
            }

            SwitchRow(Res.string.compress_recompress, Res.string.compress_recompress_detail, recompress) { if (!running) recompress = it }
            AnimatedVisibility(recompress, enter = expandVertically() + fadeIn(), exit = shrinkVertically() + fadeOut()) {
                SliderRow(
                    label = stringResource(Res.string.compress_quality),
                    valueText = jpegQuality.roundToInt().toString(),
                    value = jpegQuality,
                    valueRange = 1f..100f,
                    onValueChange = { jpegQuality = it.roundToInt().toFloat().coerceIn(1f, 100f) },
                    enabled = !running,
                )
            }
        }
    }

    ToolStatusBar(progress)

    ToolActionRow(
        actionLabel = stringResource(ToolId.Compress.action),
        enabled = !running,
        running = running,
        onBack = onBack,
        onAction = {
            val useGrayscale = recolorAvailable && grayscale
            val rewrite = if (preset == CompressPreset.Custom || useGrayscale) {
                val base = if (preset == CompressPreset.Custom) {
                    CustomCompress(
                        garbage = garbage,
                        objectStreams = objectStreams,
                        maxEffort = maxEffort,
                        cleanContent = cleanContent,
                        sanitize = sanitize,
                        subsetFonts = subsetFonts,
                        imageDpi = if (downsample) imageDpi.roundToInt() else 0,
                        jpegQuality = if (recompress) jpegQuality.roundToInt() else 0,
                        grayscale = useGrayscale,
                    )
                } else {
                    preset.custom.copy(grayscale = useGrayscale)
                }
                Rewrite(customCompress = base)
            } else {
                Rewrite(compression = preset.compression ?: Compression.Balanced)
            }
            onRun(ToolRun(ToolId.Compress, rewrite))
        },
    )
}

/** Tool baking annotations and/or form fields into page content. */
@Composable
internal fun FlattenToolView(
    progress: ToolProgress?,
    onBack: () -> Unit,
    onRun: (ToolRun) -> Unit,
) {
    val running = progress == ToolProgress.Running
    var annots by remember { mutableStateOf(true) }
    var fields by remember { mutableStateOf(true) }

    Text(
        stringResource(Res.string.flatten_note),
        style = MaterialTheme.typography.bodyMedium,
        color = MaterialTheme.colorScheme.onSurfaceVariant,
    )
    SwitchRow(Res.string.flatten_annotations, Res.string.flatten_annotations_detail, annots) { if (!running) annots = it }
    SwitchRow(Res.string.form_fields, Res.string.flatten_fields_detail, fields) { if (!running) fields = it }

    ToolStatusBar(progress)

    ToolActionRow(
        actionLabel = stringResource(ToolId.Flatten.action),
        enabled = !running && (annots || fields),
        running = running,
        onBack = onBack,
        onAction = { onRun(ToolRun(ToolId.Flatten, Rewrite(flattenAnnots = annots, flattenFields = fields))) },
    )
}

/** PDF repair tool showing document integrity diagnostics and optional field appearance regeneration. */
@Composable
internal fun RepairToolView(
    opened: Opened,
    progress: ToolProgress?,
    onBack: () -> Unit,
    onRun: (ToolRun) -> Unit,
) {
    val running = progress == ToolProgress.Running
    var redraw by remember { mutableStateOf(false) }
    val damaged by produceState<Boolean?>(null, opened.document) {
        value = try {
            opened.document.needsRepair()
        } catch (_: IOException) {
            null
        }
    }

    damaged?.let { isDamaged ->
        Surface(
            shape = MaterialTheme.shapes.large,
            color = if (isDamaged) MaterialTheme.colorScheme.errorContainer else MaterialTheme.colorScheme.secondaryContainer,
            contentColor = if (isDamaged) MaterialTheme.colorScheme.onErrorContainer else MaterialTheme.colorScheme.onSecondaryContainer,
            modifier = Modifier.fillMaxWidth(),
        ) {
            Row(
                Modifier.padding(horizontal = 16.dp, vertical = 12.dp),
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.spacedBy(12.dp),
            ) {
                Icon(
                    painterResource(if (isDamaged) Res.drawable.ic_healing else Res.drawable.ic_check),
                    contentDescription = null,
                )
                Column {
                    Text(
                        stringResource(if (isDamaged) Res.string.repair_status_damaged else Res.string.repair_status_intact),
                        style = MaterialTheme.typography.titleSmall,
                    )
                    Text(
                        stringResource(if (isDamaged) Res.string.repair_status_damaged_detail else Res.string.repair_status_intact_detail),
                        style = MaterialTheme.typography.bodySmall,
                    )
                }
            }
        }
    }

    SwitchRow(Res.string.redraw_fields, Res.string.redraw_fields_detail, redraw) { if (!running) redraw = it }

    ToolStatusBar(progress)

    ToolActionRow(
        actionLabel = stringResource(ToolId.Repair.action),
        enabled = !running && ((damaged != false) || redraw),
        running = running,
        onBack = onBack,
        onAction = { onRun(ToolRun(ToolId.Repair, Rewrite(redrawFields = redraw))) },
    )
}

/** PDF password encryption and permission restriction tool. */
@Composable
internal fun ProtectToolView(
    progress: ToolProgress?,
    onBack: () -> Unit,
    onRun: (ToolRun) -> Unit,
) {
    val running = progress == ToolProgress.Running
    var require by remember { mutableStateOf(true) }
    var restrict by remember { mutableStateOf(false) }
    var print by remember { mutableStateOf(true) }
    var copy by remember { mutableStateOf(true) }
    var edit by remember { mutableStateOf(false) }
    val password = remember { TextFieldState() }
    val confirm = remember { TextFieldState() }
    val owner = remember { TextFieldState() }

    val mismatch = require && confirm.text.isNotEmpty() && password.text.toString() != confirm.text.toString()
    val sameAsOpening = require && owner.text.isNotEmpty() && owner.text.toString() == password.text.toString()
    val ready = !running && (require || restrict) &&
        (!require || (password.text.isNotEmpty() && password.text.toString() == confirm.text.toString())) &&
        (!restrict || (owner.text.isNotEmpty() && !sameAsOpening))

    SwitchRow(Res.string.require_password, Res.string.require_password_detail, require) { if (!running) require = it }
    AnimatedVisibility(require, enter = expandVertically() + fadeIn(), exit = shrinkVertically() + fadeOut()) {
        Column(verticalArrangement = Arrangement.spacedBy(8.dp)) {
            OutlinedSecureTextField(password, Modifier.fillMaxWidth(), enabled = !running, label = { Text(stringResource(Res.string.password)) })
            OutlinedSecureTextField(
                confirm,
                Modifier.fillMaxWidth(),
                enabled = !running,
                label = { Text(stringResource(Res.string.confirm_password)) },
                isError = mismatch,
                supportingText = if (mismatch) ({ Text(stringResource(Res.string.passwords_differ)) }) else null,
            )
        }
    }

    SwitchRow(Res.string.restrict_permissions, Res.string.restrict_permissions_detail, restrict) { if (!running) restrict = it }
    AnimatedVisibility(restrict, enter = expandVertically() + fadeIn(), exit = shrinkVertically() + fadeOut()) {
        Column(verticalArrangement = Arrangement.spacedBy(4.dp)) {
            SwitchRow(Res.string.allow_printing, checked = print) { if (!running) print = it }
            SwitchRow(Res.string.allow_copying, Res.string.allow_copying_detail, copy) { if (!running) copy = it }
            SwitchRow(Res.string.allow_editing, Res.string.allow_editing_detail, edit) { if (!running) edit = it }
            OutlinedSecureTextField(
                owner,
                Modifier.fillMaxWidth(),
                enabled = !running,
                label = { Text(stringResource(Res.string.permissions_password)) },
                isError = sameAsOpening,
                supportingText = {
                    Text(stringResource(if (sameAsOpening) Res.string.permissions_password_same else Res.string.permissions_password_detail))
                },
            )
        }
    }

    ToolStatusBar(progress)

    ToolActionRow(
        actionLabel = stringResource(ToolId.ProtectWithPassword.action),
        enabled = ready,
        running = running,
        onBack = onBack,
        onAction = {
            val ownerText = owner.text.toString().ifEmpty { null }
            onRun(
                ToolRun(
                    ToolId.ProtectWithPassword,
                    Rewrite(
                        password = PasswordChange.Set,
                        userPassword = if (require) password.text.toString() else null,
                        ownerPassword = if (restrict) ownerText else null,
                        denyPrint = restrict && !print,
                        denyCopy = restrict && !copy,
                        denyEdit = restrict && !edit,
                    ),
                ),
            )
        },
    )
}

/** PDF password removal tool; prompts for owner password only when restricted. */
@Composable
internal fun RemovePasswordToolView(
    opened: Opened,
    progress: ToolProgress?,
    onBack: () -> Unit,
    onRun: (ToolRun) -> Unit,
) {
    val running = progress == ToolProgress.Running
    val owner = remember { TextFieldState() }
    val unrestricted by produceState<Boolean?>(null, opened.document) {
        value = try {
            opened.document.isUnrestricted()
        } catch (_: IOException) {
            false
        }
    }

    if (unrestricted == true) {
        Text(
            stringResource(Res.string.remove_password_unrestricted),
            style = MaterialTheme.typography.bodyMedium,
            color = MaterialTheme.colorScheme.onSurfaceVariant,
        )
    } else {
        OutlinedSecureTextField(
            owner,
            Modifier.fillMaxWidth(),
            enabled = !running,
            label = { Text(stringResource(Res.string.owner_password)) },
            supportingText = { Text(stringResource(Res.string.owner_password_detail)) },
        )
    }

    ToolStatusBar(progress)

    ToolActionRow(
        actionLabel = stringResource(ToolId.RemovePassword.action),
        enabled = !running && (unrestricted == true || owner.text.isNotEmpty() || unrestricted == null),
        running = running,
        onBack = onBack,
        onAction = {
            val ownerText = if (unrestricted == true) null else owner.text.toString().ifEmpty { null }
            onRun(ToolRun(ToolId.RemovePassword, Rewrite(password = PasswordChange.Remove), ownerText))
        },
    )
}
