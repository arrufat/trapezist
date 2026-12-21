package io.arrufat.trapezist.reader

import androidx.compose.runtime.saveable.Saver
import io.arrufat.trapezist.core.Selection

/** Active modal sheet or dialog presented by the reader. */
internal sealed interface ReaderModal {
    /** Whether this modal accepts text input and suppresses page-level keyboard shortcuts. */
    val blocksKeyboard: Boolean get() = false

    data object GoToPage : ReaderModal {
        override val blocksKeyboard: Boolean get() = true
    }

    data object Display : ReaderModal {
        override val blocksKeyboard: Boolean get() = true
    }

    data object Properties : ReaderModal

    data object Shortcuts : ReaderModal {
        override val blocksKeyboard: Boolean get() = true
    }

    data object About : ReaderModal {
        override val blocksKeyboard: Boolean get() = true
    }

    data object ExportFormData : ReaderModal {
        override val blocksKeyboard: Boolean get() = true
    }

    data object SignaturePicker : ReaderModal {
        override val blocksKeyboard: Boolean get() = true
    }

    data object SignaturePad : ReaderModal {
        override val blocksKeyboard: Boolean get() = true
    }

    data object ConfirmRedactions : ReaderModal

    data object RedactOverlayText : ReaderModal {
        override val blocksKeyboard: Boolean get() = true
    }

    data class ConfirmLink(val uri: String) : ReaderModal

    data class Crop(val page: Int) : ReaderModal

    data class Tools(val target: ToolsTarget) : ReaderModal

    data class Note(val noting: Noting) : ReaderModal {
        override val blocksKeyboard: Boolean get() = true
    }

    data class WriteText(val writing: Writing) : ReaderModal {
        override val blocksKeyboard: Boolean get() = true
    }

    data class BookmarkName(val naming: Naming) : ReaderModal {
        override val blocksKeyboard: Boolean get() = true
    }

    data class EditText(val editing: EditingText) : ReaderModal {
        override val blocksKeyboard: Boolean get() = true
    }

    data class AddWholeFont(val retype: PendingRetype) : ReaderModal

    data class FillChoice(val choice: ChoiceFilling) : ReaderModal

    data class FieldProps(val editing: FieldPropsEditing) : ReaderModal {
        override val blocksKeyboard: Boolean get() = true
    }

    data class AddLink(val selection: Selection) : ReaderModal {
        override val blocksKeyboard: Boolean get() = true
    }

    data class PageAttachment(val viewing: PageAttachmentViewing) : ReaderModal

    companion object {
        /** Persists simple configuration-safe modals across recreation; transient modals restore as `null`. */
        val Saver: Saver<ReaderModal?, Any> = Saver(
            save = { modal ->
                when (modal) {
                    GoToPage -> "goTo"
                    Display -> "display"
                    Properties -> "properties"
                    Shortcuts -> "shortcuts"
                    About -> "about"
                    ExportFormData -> "exportFormData"
                    SignaturePicker -> "signaturePicker"
                    SignaturePad -> "signaturePad"
                    is ConfirmLink -> listOf("confirmLink", modal.uri)
                    else -> ""
                }
            },
            restore = { saved ->
                when (saved) {
                    "goTo" -> GoToPage
                    "display" -> Display
                    "properties" -> Properties
                    "shortcuts" -> Shortcuts
                    "about" -> About
                    "exportFormData" -> ExportFormData
                    "signaturePicker" -> SignaturePicker
                    "signaturePad" -> SignaturePad
                    is List<*> -> if (saved.firstOrNull() == "confirmLink" && saved.size == 2) {
                        (saved[1] as? String)?.let(::ConfirmLink)
                    } else {
                        null
                    }
                    else -> null
                }
            },
        )
    }
}
