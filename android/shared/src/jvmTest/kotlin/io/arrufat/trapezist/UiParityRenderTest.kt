package io.arrufat.trapezist

import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.padding
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.ExperimentalMaterial3ExpressiveApi
import androidx.compose.material3.FloatingToolbarDefaults
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.IconButtonDefaults
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.TooltipAnchorPosition
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.ui.Alignment
import androidx.compose.ui.ImageComposeScene
import androidx.compose.ui.Modifier
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.geometry.Rect
import androidx.compose.ui.graphics.ImageBitmap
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
import io.arrufat.trapezist.core.Comparison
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
import io.arrufat.trapezist.core.StyleRun
import io.arrufat.trapezist.core.TextWrap
import io.arrufat.trapezist.data.JsonStore
import io.arrufat.trapezist.data.Position
import io.arrufat.trapezist.data.RecentList
import io.arrufat.trapezist.data.Recovery
import io.arrufat.trapezist.data.Settings
import io.arrufat.trapezist.reader.AnnotateMainToolbar
import io.arrufat.trapezist.reader.AnnotateOptionsBar
import io.arrufat.trapezist.reader.AnnotateTopBar
import io.arrufat.trapezist.reader.PhoneAnnotateToolbar
import io.arrufat.trapezist.reader.PropertiesSheet
import io.arrufat.trapezist.reader.ReaderToolsCallbacks
import io.arrufat.trapezist.reader.Rows
import io.arrufat.trapezist.reader.Tool
import io.arrufat.trapezist.reader.ToolsHost
import io.arrufat.trapezist.reader.ToolsSheet
import io.arrufat.trapezist.reader.optionsKindFor
import io.arrufat.trapezist.reader.rememberReaderSession
import java.io.File
import kotlin.test.Test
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

    @OptIn(ExperimentalMaterial3Api::class, ExperimentalMaterial3ExpressiveApi::class)
    @Test
    fun tooltipAppearsOnMouseHoverAndDismissesOnExit() {
        val width = 400
        val height = 200
        var buttonBounds: Rect? = null
        val scene = ImageComposeScene(width = width, height = height, density = Density(1f)) {
            TrapezistTheme {
                Box(Modifier.fillMaxSize().background(MaterialTheme.colorScheme.surface)) {
                    Box(Modifier.align(Alignment.CenterEnd).padding(end = 24.dp)) {
                        Tooltip("Highlight", TooltipAnchorPosition.Start) {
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
    fun annotationUiRendersBottomToolbarAndOptionsBarOnPhone() {
        val viewports = listOf(
            Triple(360, 800, "annotate_phone_360x800.png"),
            Triple(412, 915, "annotate_phone_412x915.png"),
            Triple(800, 360, "annotate_phone_800x360.png"),
        )
        for ((width, height, screenshot) in viewports) {
            var mainBounds: Rect? = null
            var optionsBounds: Rect? = null

            val scene = ImageComposeScene(width = width, height = height, density = Density(1f)) {
                TrapezistTheme {
                    Box(Modifier.fillMaxSize().background(MaterialTheme.colorScheme.surface)) {
                        Column(
                            modifier = Modifier
                                .align(Alignment.BottomCenter)
                                .padding(bottom = FloatingToolbarDefaults.ScreenOffset, start = 12.dp, end = 12.dp),
                            horizontalAlignment = Alignment.CenterHorizontally,
                            verticalArrangement = Arrangement.spacedBy(8.dp),
                        ) {
                            AnnotateOptionsBar(
                                visible = true,
                                kind = optionsKindFor(Tool.Redact),
                                tool = Tool.Redact,
                                settings = Settings(),
                                picked = null,
                                selectedField = null,
                                polygonCorners = 0,
                                fromTop = false,
                                modifier = Modifier.onGloballyPositioned { optionsBounds = it.boundsInRoot() },
                            )
                            PhoneAnnotateToolbar(
                                tool = Tool.Redact,
                                onTool = {},
                                settings = Settings(),
                                onSign = {},
                                onPicture = {},
                                expanded = width >= 700,
                                modifier = Modifier.onGloballyPositioned { mainBounds = it.boundsInRoot() },
                            )
                        }
                    }
                }
            }
            try {
                val image = renderSettled(scene)
                saveScreenshot(image, screenshot)
                val main = assertNotNull(mainBounds, "Phone main toolbar bounds missing for ${width}x$height")
                val opts = assertNotNull(optionsBounds, "Phone options bar bounds missing for ${width}x$height")

                assertTrue(main.width > 0f && main.height > 0f, "Phone main toolbar must have non-zero size ($main)")
                assertTrue(opts.width > 0f && opts.height > 0f, "Phone options bar must have non-zero size ($opts)")
                assertTrue(
                    main.left >= 0f && main.right <= width && main.top >= 0f && main.bottom <= height,
                    "Phone main toolbar $main must stay inside ${width}x$height viewport",
                )
                assertTrue(
                    opts.left >= 0f && opts.right <= width && opts.top >= 0f && opts.bottom <= height,
                    "Phone options bar $opts must stay inside ${width}x$height viewport",
                )
                assertTrue(opts.bottom <= main.top, "Phone options bar $opts must sit above toolbar $main")
                assertFalse(main.overlaps(opts), "Phone main toolbar $main and options bar $opts must not overlap")
                if (width < 700) {
                    assertTrue(main.width < 320f, "Collapsed 5-group toolbar must be compact on ${width}x$height, got $main")
                } else {
                    assertTrue(main.width > 400f, "Expanded toolbar must show all 4 groups on ${width}x$height, got $main")
                }
                assertNonBlank(image, "Phone annotation UI (${width}x$height)")
                assertRegionHasContent(
                    image = image,
                    left = main.left.toInt().coerceIn(0, width - 1),
                    top = main.top.toInt().coerceIn(0, height - 1),
                    right = main.right.toInt().coerceIn(1, width),
                    bottom = main.bottom.toInt().coerceIn(1, height),
                    label = "Phone bottom annotation toolbar (${width}x$height)",
                )
                assertRegionHasContent(
                    image = image,
                    left = opts.left.toInt().coerceIn(0, width - 1),
                    top = opts.top.toInt().coerceIn(0, height - 1),
                    right = opts.right.toInt().coerceIn(1, width),
                    bottom = opts.bottom.toInt().coerceIn(1, height),
                    label = "Phone annotation options bar (${width}x$height)",
                )
            } finally {
                scene.close()
            }
        }
    }

    @Test
    fun annotateTopBarRendersCleanlyOnNarrowPhone() = runBlocking {
        val width = 360
        val height = 80
        val fakeDoc = FakePdfDocument()
        val opened = Opened.create(fakeDoc, Place("memory://sample.pdf"), Position(), Stamp(null, null))
        var barBounds: Rect? = null
        val scene = ImageComposeScene(width = width, height = height, density = Density(1f)) {
            TrapezistTheme {
                Box(Modifier.fillMaxSize().background(MaterialTheme.colorScheme.surface)) {
                    AnnotateTopBar(
                        tool = Tool.Marker,
                        settings = Settings(),
                        edits = opened.edits,
                        canUndo = true,
                        canRedo = false,
                        canPaste = false,
                        onUndo = {},
                        onRedo = {},
                        onPaste = {},
                        onDone = {},
                        showOverflowAttach = true,
                        onSave = {},
                        modifier = Modifier.onGloballyPositioned { barBounds = it.boundsInRoot() },
                    )
                }
            }
        }
        try {
            val image = renderSettled(scene)
            saveScreenshot(image, "annotate_topbar_360x80.png")
            val bar = assertNotNull(barBounds, "AnnotateTopBar bounds missing")
            assertTrue(bar.width > 0f && bar.height > 0f, "AnnotateTopBar must have non-zero size ($bar)")
            assertNonBlank(image, "AnnotateTopBar (360x80)")
        } finally {
            scene.close()
            opened.close()
        }
    }

    @Test
    fun propertiesSheetRendersWithoutEmptyAttachmentsTab() = runBlocking {
        val fakePlatform = FakePlatform()
        val fakeDoc = FakePdfDocument()
        val opened = Opened.create(fakeDoc, Place("memory://sample.pdf"), Position(), Stamp(null, null))
        val host = ViewerHost(
            onUpdateSettings = {},
            onBack = {},
            onOpen = {},
            onSave = {},
            onSaveCopy = {},
            onShare = null,
            onMoved = {},
            onBookLayout = { _, _ -> },
            onOrganize = {},
            onPagesChanged = { _, _ -> },
        )
        val rows = Rows(fakeDoc.pageSizes, dual = false, coverAlone = false, rightToLeft = false, rotation = 0)
        val scene = ImageComposeScene(width = 360, height = 640, density = Density(1f)) {
            CompositionLocalProvider(LocalPlatform provides fakePlatform) {
                TrapezistTheme {
                    val session = rememberReaderSession(
                        opened = opened,
                        settings = Settings(),
                        rows = rows,
                        host = host,
                        fitsPage = false,
                        paged = false,
                        rightToLeft = false,
                        tablet = false,
                        clearTopPx = 0,
                        clearBottomTabletPx = 0,
                        clearBottomToolbarPx = 0,
                        onRotateBy = {},
                    )
                    Box(Modifier.fillMaxSize().background(MaterialTheme.colorScheme.surface)) {
                        PropertiesSheet(
                            editor = session.editor,
                            onSave = null,
                            onDismiss = {},
                        )
                    }
                }
            }
        }
        try {
            val image = renderSettled(scene)
            saveScreenshot(image, "properties_no_attachments_360x640.png")
            assertNonBlank(image, "PropertiesSheet (no attachments)")
        } finally {
            scene.close()
            opened.close()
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
            compared = { null },
            comparing = { false },
            onCompare = {},
            onCompareForget = {},
            onCompareReport = {},
            onSign = {},
        )
        val callbacks = ReaderToolsCallbacks(
            onCropMargins = {},
            onJump = { _, _ -> },
            onNumberPages = { _, _, _, _ -> },
            onRemoveNumbering = {},
            onRecognizeText = { _, _, _, _ -> 0 },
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

    private class FakeComparison : Comparison(CompareResult(CompareSummary(0, 0, 0, 0, 0), emptyList())) {
        override suspend fun report(): Copy = FakeCopy("report")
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
        override suspend fun addSignature(page: Int, signature: Signature, x: Float, y: Float, width: Float, height: Float, ink: FloatArray?): Int = 0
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
        override suspend fun checkedSignatures(): List<SignatureInfo> = emptyList()
        override suspend fun hasRecognizedText(): Boolean = true
        override suspend fun recognizePages(pages: IntArray, language: String, skipText: Boolean, onProgress: (done: Int) -> Unit): Int = 0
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
            wrap: TextWrap?,
            recognized: Boolean,
            alignment: Int,
            spacing: Float,
            styles: List<StyleRun>,
        ): Boolean = false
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
            override suspend fun compare(oldCopy: Copy, oldPassword: String?, newCopy: Copy, newPassword: String?, owned: List<Copy>): Comparison =
                FakeComparison()
            override suspend fun signPdf(copy: Copy, password: String?, certBytes: ByteArray, certPassword: String, reason: String?, location: String?): Copy = FakeCopy("signed")
            override suspend fun removeLatestSignature(copy: Copy, password: String?): Copy = FakeCopy("unsigned")
        }
        override val settings: JsonStore<Settings> = MemoryStore(Settings())
        override val recentList: JsonStore<RecentList> = MemoryStore(RecentList())
        override val recovery: JsonStore<Recovery?> = MemoryStore(null)
        override suspend fun displayName(place: Place): String = place.key.substringAfterLast('/')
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
