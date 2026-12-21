package io.arrufat.trapezist

import androidx.compose.runtime.Stable
import io.arrufat.trapezist.core.FormDataFormat
import io.arrufat.trapezist.data.Position
import io.arrufat.trapezist.data.Settings
import io.arrufat.trapezist.reader.Tool
import io.arrufat.trapezist.reader.ToolProgress
import io.arrufat.trapezist.reader.ToolsHost

/**
 * Host callbacks and reactive tool/search hooks supplied by [Viewer] to `Reader`.
 */
@Stable
class ViewerHost(
    val onUpdateSettings: ((Settings) -> Settings) -> Unit,
    val onBack: () -> Unit,
    val onOpen: () -> Unit,
    val onSave: () -> Unit,
    val onSaveCopy: () -> Unit,
    /** Shares the current document with external apps; `null` when unsupported by the platform. */
    val onShare: (() -> Unit)?,
    val onMoved: (Position) -> Unit,
    /** Updates reflowable book settings and reloads from the given [Position]. */
    val onBookLayout: ((Settings) -> Settings, Position) -> Unit,
    val onOrganize: (page: Int) -> Unit,
    /** Reloads the reader after structural page edits, resuming annotation with the optional [Tool]. */
    val onPagesChanged: (Position, Tool?) -> Unit,
    val toolProgress: () -> ToolProgress? = { null },
    val toolsHost: ToolsHost? = null,
    val onToolsClosed: () -> Unit = {},
    val onExportFormData: ((FormDataFormat) -> Unit)? = null,
    val onImportFormData: ((ByteArray) -> Unit)? = null,
    val onRemoveLatestSignature: (() -> Unit)? = null,
    val searchOnOpen: () -> SearchOnOpen? = { null },
    val onSearchStarted: () -> Unit = {},
)
