package io.arrufat.trapezist

import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.padding
import androidx.compose.material3.ExperimentalMaterial3ExpressiveApi
import androidx.compose.material3.FloatingToolbarDefaults
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.IconButtonDefaults
import androidx.compose.material3.MaterialTheme
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.ui.Alignment
import androidx.compose.ui.ImageComposeScene
import androidx.compose.ui.Modifier
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.geometry.Rect
import androidx.compose.ui.graphics.Canvas
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.ImageBitmap
import androidx.compose.ui.graphics.Paint
import androidx.compose.ui.graphics.toPixelMap
import androidx.compose.ui.input.pointer.PointerEventType
import androidx.compose.ui.input.pointer.PointerType
import io.arrufat.trapezist.resources.Res
import io.arrufat.trapezist.resources.ic_ink_highlighter
import org.jetbrains.compose.resources.painterResource
import androidx.compose.ui.layout.boundsInRoot
import androidx.compose.ui.layout.onGloballyPositioned
import androidx.compose.ui.unit.Density
import androidx.compose.ui.unit.IntRect
import androidx.compose.ui.unit.dp
import io.arrufat.trapezist.core.Annot
import io.arrufat.trapezist.core.AttachmentInfo
import io.arrufat.trapezist.core.BookmarkEdit
import io.arrufat.trapezist.core.CompareResult
import io.arrufat.trapezist.core.CompareSummary
import io.arrufat.trapezist.core.Copy
import io.arrufat.trapezist.core.Document
import io.arrufat.trapezist.core.ExportFormat
import io.arrufat.trapezist.core.ExtractedImage
import io.arrufat.trapezist.core.FieldProps
import io.arrufat.trapezist.core.FontInfo
import io.arrufat.trapezist.core.FormDataFormat
import io.arrufat.trapezist.core.Layer
import io.arrufat.trapezist.core.Link
import io.arrufat.trapezist.core.OutlineItem
import io.arrufat.trapezist.core.PageNumbering
import io.arrufat.trapezist.core.Picture
import io.arrufat.trapezist.core.Renderer
import io.arrufat.trapezist.core.Rewrite
import io.arrufat.trapezist.core.SearchMatch
import io.arrufat.trapezist.core.SearchOptions
import io.arrufat.trapezist.core.Signature
import io.arrufat.trapezist.core.SignatureInfo
import io.arrufat.trapezist.core.Size
import io.arrufat.trapezist.core.SplitMode
import io.arrufat.trapezist.core.TextBlock
import io.arrufat.trapezist.core.Zip
import io.arrufat.trapezist.data.JsonStore
import io.arrufat.trapezist.data.Position
import io.arrufat.trapezist.data.RecentList
import io.arrufat.trapezist.data.Recovery
import io.arrufat.trapezist.data.Settings
import io.arrufat.trapezist.data.SignatureInk
import io.arrufat.trapezist.reader.AnnotateMainToolbar
import io.arrufat.trapezist.reader.AnnotateOptionsBar
import io.arrufat.trapezist.reader.OptionsBarActions
import io.arrufat.trapezist.reader.ReaderToolsCallbacks
import io.arrufat.trapezist.reader.Tool
import io.arrufat.trapezist.reader.ToolsHost
import io.arrufat.trapezist.reader.ToolsSheet
import io.arrufat.trapezist.reader.optionsKindFor
import io.arrufat.trapezist.reader.tintSignatureBitmap
import java.io.ByteArrayInputStream
import java.io.File
import java.util.zip.ZipInputStream
import kotlin.test.Test
import kotlin.test.assertContentEquals
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertNotNull
import kotlin.test.assertTrue
import kotlinx.coroutines.CoroutineDispatcher
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.runBlocking
import org.jetbrains.skia.Bitmap
import org.jetbrains.skia.EncodedImageFormat
import org.jetbrains.skia.Image

class UiParityRenderTest {

    @Test
    fun zipWriterRoundTripsThroughStandardJvmZipInputStream() {
        val entries = listOf(
            "page-01.png" to ByteArray(64) { (it * 7).toByte() },
            "sub/résumé.txt" to "Trapezist UTF-8 entry ✓".encodeToByteArray(),
            "empty.bin" to ByteArray(0),
        )
        val zipBytes = Zip.write(entries)

        val decoded = mutableListOf<Pair<String, ByteArray>>()
        ZipInputStream(ByteArrayInputStream(zipBytes)).use { zis ->
            while (true) {
                val entry = zis.nextEntry ?: break
                decoded += entry.name to zis.readBytes()
                zis.closeEntry()
            }
        }
        assertEquals(entries.size, decoded.size)
        for (i in entries.indices) {
            assertEquals(entries[i].first, decoded[i].first)
            assertContentEquals(entries[i].second, decoded[i].second)
        }
    }

    @Test
    fun tintSignatureBitmapPreservesTransparentBackgroundAndRecolorsStrokes() {
        val source = ImageBitmap(16, 16)
        val canvas = Canvas(source)
        val strokePaint = Paint().apply { color = Color(0xFF112233.toInt()) }
        canvas.drawRect(4f, 4f, 12f, 12f, strokePaint)

        val blue = assertNotNull(SignatureInk.Blue.color)
        val tinted = tintSignatureBitmap(source, blue)
        val pixels = tinted.toPixelMap()

        // Corner background pixel stays fully transparent
        val bg = pixels[0, 0]
        assertEquals(0f, bg.alpha, 0.01f, "Transparent background must remain alpha == 0")

        // Interior stroke pixel adopts SignatureInk.Blue RGB while staying opaque
        val expected = Color(blue)
        val stroke = pixels[8, 8]
        assertEquals(1f, stroke.alpha, 0.01f, "Opaque stroke must remain opaque")
        assertEquals(expected.red, stroke.red, 0.02f, "Stroke red channel mismatch")
        assertEquals(expected.green, stroke.green, 0.02f, "Stroke green channel mismatch")
        assertEquals(expected.blue, stroke.blue, 0.02f, "Stroke blue channel mismatch")
    }

    @OptIn(ExperimentalMaterial3ExpressiveApi::class)
    @Test
    fun annotationUiRendersRightToolbarAndTopOptionsBarOnTablet() {
        val width = 1280
        val height = 800
        val toolsToCheck = listOf(Tool.Marker, Tool.Redact, Tool.Text, Tool.Shape, Tool.FormField)

        for (activeTool in toolsToCheck) {
            var mainBounds: Rect? = null
            var optionsBounds: Rect? = null

            val scene = ImageComposeScene(width = width, height = height, density = Density(1f)) {
                TrapezistTheme {
                    Box(Modifier.fillMaxSize().background(MaterialTheme.colorScheme.surface)) {
                        AnnotateOptionsBar(
                            visible = true,
                            kind = optionsKindFor(activeTool),
                            tool = activeTool,
                            settings = Settings(),
                            picked = null,
                            selectedField = null,
                            polygonCorners = 0,
                            fromTop = true,
                            actions = noopOptionsActions(),
                            modifier = Modifier
                                .align(Alignment.TopCenter)
                                .padding(top = 12.dp, start = 16.dp, end = 88.dp)
                                .onGloballyPositioned { optionsBounds = it.boundsInRoot() },
                        )
                        AnnotateMainToolbar(
                            tool = activeTool,
                            onTool = {},
                            settings = Settings(),
                            onSign = {},
                            onPicture = {},
                            onDone = {},
                            modifier = Modifier
                                .align(Alignment.CenterEnd)
                                .padding(top = 12.dp, bottom = 12.dp, end = FloatingToolbarDefaults.ScreenOffset)
                                .onGloballyPositioned { mainBounds = it.boundsInRoot() },
                        )
                    }
                }
            }
            try {
                val image = renderSettled(scene)
                if (activeTool == Tool.Marker) {
                    saveScreenshot(image, "annotate_tablet_1280x800.png")
                }
                val main = assertNotNull(mainBounds, "Main toolbar bounds missing for $activeTool")
                val opts = assertNotNull(optionsBounds, "Options bar bounds missing for $activeTool")

                assertTrue(main.width > 0f && main.height > 0f, "Main toolbar must have non-zero size ($main)")
                assertTrue(opts.width > 0f && opts.height > 0f, "Options bar must have non-zero size ($opts)")
                assertTrue(opts.height < 120f, "Options bar must be a compact horizontal pill for $activeTool, got $opts")
                assertTrue(main.left > width / 2f, "Tablet main toolbar must sit on right half: $main")
                assertTrue(opts.bottom < height / 2f, "Tablet options bar must sit near top: $opts (main=$main)")
                assertFalse(main.overlaps(opts), "Main toolbar $main and top options bar $opts must not overlap")
                assertNonBlank(image, "Tablet annotation UI ($activeTool)")
                assertRegionHasContent(
                    image = image,
                    left = main.left.toInt().coerceIn(0, width - 1),
                    top = (main.top + main.height * 0.15f).toInt().coerceIn(0, height - 1),
                    right = main.right.toInt().coerceIn(1, width),
                    bottom = (main.top + main.height * 0.65f).toInt().coerceIn(1, height),
                    label = "Tablet right annotation toolbar icons ($activeTool)",
                )
            } finally {
                scene.close()
            }
        }
    }

    @OptIn(ExperimentalMaterial3ExpressiveApi::class)
    @Test
    fun tooltipAppearsOnMouseHoverAndDismissesOnExit() {
        val width = 400
        val height = 200
        var buttonBounds: Rect? = null
        val scene = ImageComposeScene(width = width, height = height, density = Density(1f)) {
            TrapezistTheme {
                Box(Modifier.fillMaxSize().background(MaterialTheme.colorScheme.surface)) {
                    Box(Modifier.align(Alignment.CenterEnd).padding(end = 24.dp)) {
                        Tooltip("Highlight", TooltipPosition.Start) {
                            IconButton(
                                onClick = {},
                                shapes = IconButtonDefaults.shapes(),
                                modifier = Modifier.onGloballyPositioned { buttonBounds = it.boundsInRoot() },
                            ) {
                                Icon(painterResource(Res.drawable.ic_ink_highlighter), contentDescription = "Highlight")
                            }
                        }
                    }
                }
            }
        }
        try {
            val before = renderSettled(scene)
            val bounds = assertNotNull(buttonBounds, "Button bounds missing")
            val center = bounds.center

            // Region to the left of the button is blank before hover
            val tipLeft = (bounds.left - 140f).toInt().coerceAtLeast(0)
            val tipRight = (bounds.left - 4f).toInt().coerceAtLeast(tipLeft + 1)
            val tipTop = (bounds.top - 16f).toInt().coerceAtLeast(0)
            val tipBottom = (bounds.bottom + 16f).toInt().coerceAtMost(height)
            assertEquals(
                1,
                distinctColorsInRegion(before, tipLeft, tipTop, tipRight, tipBottom),
                "Expected blank area left of button before hover",
            )

            // Hover enters: PlainTooltip appears to the Start (left) of the button
            scene.sendPointerEvent(PointerEventType.Enter, position = center, type = PointerType.Mouse)
            val hovered = renderSettled(scene)
            assertTrue(
                distinctColorsInRegion(hovered, tipLeft, tipTop, tipRight, tipBottom) >= 2,
                "Expected tooltip to render to the left of button on mouse hover",
            )

            // Hover exits: tooltip dismisses
            scene.sendPointerEvent(PointerEventType.Exit, position = Offset(4f, 4f), type = PointerType.Mouse)
            val after = renderSettled(scene)
            assertEquals(
                1,
                distinctColorsInRegion(after, tipLeft, tipTop, tipRight, tipBottom),
                "Expected tooltip to dismiss after mouse exit",
            )
        } finally {
            scene.close()
        }
    }

    private fun distinctColorsInRegion(image: Image, left: Int, top: Int, right: Int, bottom: Int): Int {
        val bmp = Bitmap.makeFromImage(image)
        val colors = HashSet<Int>()
        for (y in top until bottom step 2) {
            for (x in left until right step 2) {
                colors += bmp.getColor(x, y)
            }
        }
        return colors.size
    }

    @OptIn(ExperimentalMaterial3ExpressiveApi::class)
    @Test
    fun annotationUiRendersRightToolbarAndBottomOptionsBarOnPhone() {
        val width = 412
        val height = 915
        var mainBounds: Rect? = null
        var optionsBounds: Rect? = null

        val scene = ImageComposeScene(width = width, height = height, density = Density(1f)) {
            TrapezistTheme {
                Box(Modifier.fillMaxSize().background(MaterialTheme.colorScheme.surface)) {
                    AnnotateOptionsBar(
                        visible = true,
                        kind = optionsKindFor(Tool.Redact),
                        tool = Tool.Redact,
                        settings = Settings(),
                        picked = null,
                        selectedField = null,
                        polygonCorners = 0,
                        fromTop = false,
                        actions = noopOptionsActions(),
                        modifier = Modifier
                            .align(Alignment.BottomCenter)
                            .padding(bottom = FloatingToolbarDefaults.ScreenOffset, start = 12.dp, end = 88.dp)
                            .onGloballyPositioned { optionsBounds = it.boundsInRoot() },
                    )
                    AnnotateMainToolbar(
                        tool = Tool.Redact,
                        onTool = {},
                        settings = Settings(),
                        onSign = {},
                        onPicture = {},
                        onDone = {},
                        modifier = Modifier
                            .align(Alignment.CenterEnd)
                            .padding(top = 72.dp, bottom = 84.dp, end = FloatingToolbarDefaults.ScreenOffset)
                            .onGloballyPositioned { mainBounds = it.boundsInRoot() },
                    )
                }
            }
        }
        try {
            val image = renderSettled(scene)
            saveScreenshot(image, "annotate_phone_412x915.png")
            val main = assertNotNull(mainBounds, "Phone main toolbar bounds missing")
            val opts = assertNotNull(optionsBounds, "Phone options bar bounds missing")

            assertTrue(main.width > 0f && main.height > 0f, "Phone main toolbar must have non-zero size ($main)")
            assertTrue(opts.width > 0f && opts.height > 0f, "Phone options bar must have non-zero size ($opts)")
            assertTrue(opts.height < 120f, "Phone options bar must be a compact horizontal pill, got $opts")
            assertTrue(main.left > width / 2f, "Phone main toolbar must sit on right half: $main")
            assertTrue(opts.top > height / 2f, "Phone options bar must sit near bottom: $opts (main=$main)")
            assertFalse(main.overlaps(opts), "Phone main toolbar $main and bottom options bar $opts must not overlap")
            assertNonBlank(image, "Phone annotation UI")
            assertRegionHasContent(
                image = image,
                left = main.left.toInt().coerceIn(0, width - 1),
                top = (main.top + main.height * 0.15f).toInt().coerceIn(0, height - 1),
                right = main.right.toInt().coerceIn(1, width),
                bottom = (main.top + main.height * 0.65f).toInt().coerceIn(1, height),
                label = "Phone right annotation toolbar icons",
            )
        } finally {
            scene.close()
        }
    }

    @Test
    fun toolsSheetRendersAllSevenSectionsWithoutExceptions() = runBlocking {
        val fakePlatform = FakePlatform()
        val fakeDoc = FakePdfDocument()
        val opened = Opened.create(fakeDoc, Place("memory://sample.pdf"), Position(), Stamp(null, null))
        val host = ToolsHost(
            onRewrite = {},
            onExport = {},
            onMerge = {},
            onSplit = {},
            onCompareAnalyze = { CompareResult(CompareSummary(0, 0, 0, 0, 0), emptyList()) },
            onCompareReport = {},
            onSign = {},
        )
        val callbacks = ReaderToolsCallbacks(
            onCropMargins = {},
            onJump = { _, _ -> },
            onNumberPages = { _, _, _, _ -> },
            onRemoveNumbering = {},
            onRecognizeText = { _, _, _ -> 0 },
            onRemoveRecognizedText = { 0 },
            ocrLanguage = "eng",
        )

        val scene = ImageComposeScene(width = 720, height = 1280, density = Density(1f)) {
            CompositionLocalProvider(LocalPlatform provides fakePlatform) {
                TrapezistTheme {
                    Box(Modifier.fillMaxSize().background(MaterialTheme.colorScheme.surface)) {
                        ToolsSheet(
                            opened = opened,
                            currentPage = 0,
                            progress = null,
                            host = host,
                            reader = callbacks,
                            initialTool = null,
                            onDismiss = {},
                        )
                    }
                }
            }
        }
        try {
            val image = renderSettled(scene)
            saveScreenshot(image, "tools_sheet_7_sections.png")
            assertNonBlank(image, "ToolsSheet (7 sections)")
        } finally {
            scene.close()
            opened.close()
        }
    }

    private fun renderSettled(scene: ImageComposeScene): Image {
        var img = scene.render(0L)
        for (i in 1..40) {
            img = scene.render(i * 16_000_000L)
        }
        return img
    }

    private fun assertNonBlank(image: Image, label: String) {
        val bitmap = Bitmap.makeFromImage(image)
        try {
            val pixels = bitmap.readPixels() ?: error("Failed to read pixels for $label")
            assertTrue(pixels.size >= 16)
            val first0 = pixels[0]
            val first1 = pixels[1]
            val first2 = pixels[2]
            val first3 = pixels[3]
            var distinct = false
            var i = 4
            while (i + 3 < pixels.size) {
                if (pixels[i] != first0 || pixels[i + 1] != first1 || pixels[i + 2] != first2 || pixels[i + 3] != first3) {
                    distinct = true
                    break
                }
                i += 4
            }
            assertTrue(distinct, "$label rendered a uniform blank frame")
        } finally {
            bitmap.close()
        }
    }

    /** Verifies a rectangular region differs from the page background at (0, 0) (catches collapsed toolbars) */
    private fun assertRegionHasContent(image: Image, left: Int, top: Int, right: Int, bottom: Int, label: String) {
        val bitmap = Bitmap.makeFromImage(image)
        try {
            val pixels = bitmap.readPixels() ?: error("Failed to read pixels for $label")
            val stride = image.width * 4
            val bg0 = pixels[0]
            val bg1 = pixels[1]
            val bg2 = pixels[2]
            val bg3 = pixels[3]
            var found = false
            for (y in top until bottom) {
                val row = y * stride
                for (x in left until right) {
                    val idx = row + x * 4
                    if (pixels[idx] != bg0 || pixels[idx + 1] != bg1 || pixels[idx + 2] != bg2 || pixels[idx + 3] != bg3) {
                        found = true
                        break
                    }
                }
                if (found) break
            }
            assertTrue(found, "$label has no visible pixels in region [$left,$top..$right,$bottom] (collapsed toolbar?)")
        } finally {
            bitmap.close()
        }
    }

    private fun saveScreenshot(image: Image, fileName: String) {
        val png = image.encodeToData(EncodedImageFormat.PNG)?.bytes ?: error("PNG encoding failed for $fileName")
        assertTrue(png.size > 8 && png[0] == 0x89.toByte() && png[1] == 'P'.code.toByte())
        val dir = File("/home/adria/.gemini/antigravity-cli/scratch/teamwork_tmp/ui_screenshots")
        if (dir.mkdirs() || dir.isDirectory) {
            File(dir, fileName).writeBytes(png)
        }
    }

    private fun noopOptionsActions(): OptionsBarActions = OptionsBarActions(
        onMarkupKind = {},
        onMarkupColor = {},
        onNoteColor = {},
        onCaretColor = {},
        onFreeTextFont = {},
        onFreeTextSize = {},
        onFreeTextColor = {},
        onPenWidth = {},
        onPenColor = {},
        onShapeKind = {},
        onShapeWidth = {},
        onShapeColor = {},
        onPolygonUndoCorner = {},
        onPolygonClose = {},
        onPolygonCancel = {},
        onFieldKind = {},
        onFieldProperties = {},
        onRedactColor = {},
        onEditOverlayText = {},
        onRedactRepeat = {},
        onApplyRedactions = {},
        onChangeImage = {},
        onCommentSelected = {},
        onCopySelected = {},
        onCutSelected = {},
        onDeleteSelected = {},
    )

    private class MemoryStore<T>(initial: T) : JsonStore<T> {
        private val state = MutableStateFlow(initial)
        override val data: Flow<T> = state
        override suspend fun update(transform: (T) -> T) {
            state.value = transform(state.value)
        }
    }

    private class FakeCopy(name: String) : Copy(name) {
        override val key: String = "fake://$name"
        override fun close() {}
    }

    private class FakeRenderer : Renderer {
        override suspend fun render(page: Int, scale: Float, dark: Boolean, tile: IntRect?, rotation: Int): ImageBitmap =
            ImageBitmap(1, 1)

        override suspend fun thumbnail(page: Int, width: Int, height: Int, dark: Boolean): ImageBitmap =
            ImageBitmap(1, 1)

        override fun close() {}
    }

    private class FakePdfDocument : Document() {
        override val copy: Copy = FakeCopy("sample")
        override val isReflowable: Boolean = false
        override val isPdf: Boolean = true

        init {
            pageSizes = listOf(Size(595.28f, 841.89f))
        }

        override suspend fun renderer(name: String): Renderer = FakeRenderer()
        override suspend fun croppedPages(): BooleanArray = BooleanArray(pageCount)
        override suspend fun layers(): List<Layer> = emptyList()
        override suspend fun toggleLayer(index: Int) {}
        override suspend fun setMetadata(key: String, value: String) {}
        override suspend fun setMetadataDate(key: String, epochSeconds: Long?) {}
        override suspend fun pageNumbering(page: Int): PageNumbering? = null
        override suspend fun extractPages(pages: IntArray): Copy = FakeCopy("extracted")
        override suspend fun search(page: Int, query: String, options: SearchOptions): List<SearchMatch> = emptyList()
        override suspend fun annots(page: Int): List<Annot> = emptyList()
        override suspend fun deleteAnnot(page: Int, id: Int) {}
        override suspend fun setContents(page: Int, id: Int, text: String) {}
        override suspend fun addReply(page: Int, parent: Int, text: String): Int = 0
        override suspend fun toggle(page: Int, id: Int) {}
        override suspend fun fill(page: Int, id: Int, text: String) {}
        override suspend fun addSignature(page: Int, signature: Signature, x: Float, y: Float, width: Float, height: Float): Int = 0
        override suspend fun addImage(page: Int, image: Picture, x: Float, y: Float, maxWidth: Float, maxHeight: Float): Int = 0
        override suspend fun setStampImage(page: Int, id: Int, image: Picture) {}
        override suspend fun setOverlayText(page: Int, id: Int, text: String) {}
        override suspend fun overlayText(page: Int, id: Int): String? = null
        override suspend fun setOverlayRepeat(page: Int, id: Int, repeat: Boolean) {}
        override suspend fun overlayRepeats(page: Int, id: Int): Boolean = false
        override suspend fun copyAnnot(page: Int, id: Int): ByteArray = ByteArray(0)
        override suspend fun pasteAnnot(page: Int, data: ByteArray, x: Float?, y: Float?): Int = 0
        override suspend fun fieldProps(page: Int, id: Int): FieldProps = FieldProps("", "", false, false, false, "")
        override suspend fun setFieldProps(page: Int, id: Int, props: FieldProps) {}
        override suspend fun setChoiceValue(page: Int, id: Int, value: String) {}
        override suspend fun textBlockAt(page: Int, x: Float, y: Float): TextBlock? = null
        override suspend fun tableAt(page: Int, x: Float, y: Float, csv: Boolean): String? = null
        override suspend fun imageAt(page: Int, x: Float, y: Float): Boolean = false
        override suspend fun extractImage(page: Int, x: Float, y: Float): ExtractedImage? = null
        override suspend fun renderAreaPng(page: Int, x0: Float, y0: Float, x1: Float, y1: Float, scale: Float): ByteArray = ByteArray(0)
        override suspend fun hasFormFields(): Boolean = false
        override suspend fun exportFormData(format: FormDataFormat): ByteArray = ByteArray(0)
        override suspend fun importFormData(bytes: ByteArray): Int = 0
        override suspend fun fonts(): List<FontInfo> = emptyList()
        override suspend fun attachments(): List<AttachmentInfo> = emptyList()
        override suspend fun attachmentData(attachment: AttachmentInfo): ByteArray = ByteArray(0)
        override suspend fun addAttachment(name: String, data: ByteArray) {}
        override suspend fun addAttachmentIcon(page: Int, x: Float, y: Float, name: String, data: ByteArray): Int = 0
        override suspend fun removeAttachment(attachment: AttachmentInfo) {}
        override suspend fun signatures(): List<SignatureInfo> = emptyList()
        override suspend fun hasRecognizedText(): Boolean = true
        override suspend fun recognizePages(pages: IntArray, language: String, skipText: Boolean): Int = 0
        override suspend fun removeRecognizedText(pages: IntArray): Int = 0
        override suspend fun needsRepair(): Boolean = false
        override suspend fun isUnrestricted(password: String?): Boolean = true
        override suspend fun export(format: ExportFormat, pages: IntArray?, dpi: Int): Copy = FakeCopy("export")
        override suspend fun hasRedactions(): Boolean = false
        override suspend fun applyRedactions(): Int = 0
        override suspend fun undoable(): Pair<Boolean, Boolean> = false to false
        override suspend fun saveToCopy(): Boolean = false
        override suspend fun checkpoint(): Boolean = false
        override suspend fun reload(options: Options): Document = this
        override suspend fun readPageSizes(): List<Size> = pageSizes
        override suspend fun removePages(pages: IntArray) {}
        override suspend fun reorderPages(pages: IntArray, before: Int) {}
        override suspend fun turnPages(pages: IntArray, degrees: Int) {}
        override suspend fun crop(pages: IntArray, margin: Float, toContent: Boolean, sameSize: Boolean) {}
        override suspend fun insertCopy(at: Int, copy: Copy): Int = 0
        override suspend fun bookmarkEdits(index: Int): Set<BookmarkEdit> = emptySet()
        override suspend fun insertBookmark(title: String, page: Int, y: Float): Int = 0
        override suspend fun changeBookmark(index: Int, edit: BookmarkEdit, title: String?): Int = 0
        override suspend fun rewrite(rewrite: Rewrite, password: String?): Copy = FakeCopy("rewrite")
        override suspend fun countMatches(pages: IntArray, query: String, options: SearchOptions): IntArray = IntArray(pages.size)
        override suspend fun metadata(key: String): String? = null
        override suspend fun metadataDate(key: String): Long? = null
        override suspend fun readOutline(): List<OutlineItem> = emptyList()
        override suspend fun readPageLabels(): List<String?>? = null
        override suspend fun readLinks(page: Int): List<Link> = emptyList()
        override suspend fun textAt(page: Int, x: Float, y: Float): Boolean = false
        override suspend fun snapSelection(page: Int, points: FloatArray, mode: Int): FloatArray = points
        override suspend fun selectionRects(page: Int, ax: Float, ay: Float, bx: Float, by: Float): FloatArray = FloatArray(0)
        override suspend fun selectionText(page: Int, ax: Float, ay: Float, bx: Float, by: Float): String? = null
        override suspend fun wordsFrom(page: Int, y: Float): String? = null
        override suspend fun findNear(words: String, near: Int): FloatArray? = null
        override suspend fun addTextMarkup(page: Int, kind: Int, rects: FloatArray, rgb: FloatArray): Int = 0
        override suspend fun remark(page: Int, id: Int, kind: Int, rgb: FloatArray): Int = 0
        override suspend fun addInk(page: Int, strokes: IntArray, points: FloatArray, width: Float, rgb: FloatArray, opacity: Float): Int = 0
        override suspend fun addNote(page: Int, x: Float, y: Float, rgb: FloatArray, text: String): Int = 0
        override suspend fun addFreeText(page: Int, x: Float, y: Float, text: String, font: Int, size: Float, rgb: FloatArray): Int = 0
        override suspend fun updateFreeText(page: Int, id: Int, text: String, font: Int, size: Float, rgb: FloatArray) {}
        override suspend fun addShape(page: Int, shape: Int, ax: Float, ay: Float, bx: Float, by: Float, rgb: FloatArray, width: Float): Int = 0
        override suspend fun addPolygon(page: Int, points: FloatArray, rgb: FloatArray, width: Float): Int = 0
        override suspend fun addCaret(page: Int, x0: Float, y0: Float, x1: Float, y1: Float, rgb: FloatArray, text: String): Int = 0
        override suspend fun transformAnnot(page: Int, id: Int, matrix: FloatArray, borderScale: Float) {}
        override suspend fun setAnnotStyle(page: Int, id: Int, rgb: FloatArray?, width: Float) {}
        override suspend fun addRedaction(page: Int, rects: FloatArray, rgb: FloatArray?, text: String, repeat: Boolean): Int = 0
        override suspend fun insertLinks(page: Int, rects: FloatArray, uri: String) {}
        override suspend fun addField(page: Int, kind: Int, x0: Float, y0: Float, x1: Float, y1: Float, join: Int): Int = 0
        override suspend fun replaceText(
            page: Int,
            remove: FloatArray,
            text: String,
            originX: Float,
            originY: Float,
            font: Int,
            size: Float,
            rgb: FloatArray?,
            recognized: Boolean,
        ) {}
        override suspend fun addBlankPage(at: Int, width: Float, height: Float) {}
        override suspend fun applyPageNumbering(page: Int, style: Int, prefix: String, start: Int) {}
        override suspend fun clearPageNumbering(page: Int) {}
        override suspend fun undoEdit(): IntArray = intArrayOf(0, 0)
        override suspend fun redoEdit(): IntArray = intArrayOf(0, 0)
        override fun close() {}
    }

    private class FakePlatform : Platform {
        override val documents: Documents = object : Documents {
            override suspend fun fetch(place: Place): Copy = FakeCopy("sample")
            override suspend fun stamp(place: Place): Stamp = Stamp(null, null)
            override suspend fun canWrite(place: Place): Boolean = true
            override suspend fun write(copy: Copy, place: Place) {}
            override suspend fun writeAsCopy(copy: Copy, place: Place): Copy = copy
            override suspend fun discard(place: Place) {}
            override suspend fun open(copy: Copy, password: String?, options: Document.Options): Document = FakePdfDocument()
            override suspend fun copyOf(key: String, name: String): Copy? = null
            override suspend fun sweepCopies(keep: String?) {}
            override val maxStore: Long = 0L
            override suspend fun setAnnotAuthor(name: String?) {}
            override val appVersion: String = "0.0.0-test"
            override val ocrAvailable: Boolean = true
            override suspend fun ocrLanguages(): List<String> = listOf("eng")
            override val signingAvailable: Boolean = true
            override val recolorAvailable: Boolean = true
            override suspend fun mergePdfs(copies: List<Copy>, passwords: List<String?>): Copy = FakeCopy("merged")
            override suspend fun splitPdf(copy: Copy, password: String?, mode: SplitMode): List<Pair<String, Copy>> = emptyList()
            override suspend fun compareAnalyze(oldCopy: Copy, oldPassword: String?, newCopy: Copy, newPassword: String?): CompareResult =
                CompareResult(CompareSummary(0, 0, 0, 0, 0), emptyList())
            override suspend fun compareReport(oldCopy: Copy, oldPassword: String?, newCopy: Copy, newPassword: String?): Copy = FakeCopy("report")
            override suspend fun signPdf(copy: Copy, password: String?, certBytes: ByteArray, certPassword: String, reason: String?, location: String?): Copy = FakeCopy("signed")
            override suspend fun removeLatestSignature(copy: Copy, password: String?): Copy = FakeCopy("unsigned")
        }
        override val settings: JsonStore<Settings> = MemoryStore(Settings())
        override val recentList: JsonStore<RecentList> = MemoryStore(RecentList())
        override val recovery: JsonStore<Recovery?> = MemoryStore(null)
        override fun keepGrant(place: Place) {}
        override fun releaseGrant(place: Place) {}
        override suspend fun hasCover(place: Place): Boolean = false
        override suspend fun cover(place: Place): ImageBitmap? = null
        override suspend fun saveCover(place: Place, cover: ImageBitmap) {}
        override suspend fun deleteCover(place: Place) {}
        override val signatures: Signatures? = null
        override fun notify(message: String) {}
        override fun copyText(label: String, text: String) {}
        override fun shareText(text: String) {}
        override val sharesDocuments: Boolean = false
        override suspend fun shareDocument(copy: Copy) {}
        override fun openUri(uri: String): Boolean = false
        override fun formatDateTime(epochSeconds: Long): String = "1970-01-01"
        override val io: CoroutineDispatcher = Dispatchers.IO
        override val backLeavesDocument: Boolean = false
        override val savesByDownload: Boolean = false
    }
}
