package io.arrufat.trapezist

import androidx.compose.ui.graphics.ImageBitmap
import androidx.compose.ui.unit.IntRect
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
import io.arrufat.trapezist.core.StyleRun
import io.arrufat.trapezist.core.TextBlock
import io.arrufat.trapezist.core.TextWrap
import io.arrufat.trapezist.data.JsonStore
import io.arrufat.trapezist.data.Position
import io.arrufat.trapezist.data.RecentList
import io.arrufat.trapezist.data.Recovery
import io.arrufat.trapezist.data.Settings
import io.arrufat.trapezist.reader.ToolId
import io.arrufat.trapezist.reader.ToolProgress
import io.arrufat.trapezist.reader.ToolRun
import io.arrufat.trapezist.reader.tools.SplitRequest
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertNull
import kotlin.test.assertTrue
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineDispatcher
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.yield

class DocumentToolRunnerTest {

    @Test
    fun resetDuringInFlightSplitMultiClosesReturnedCopiesAndLeavesStateIdle() = runBlocking {
        val splitStarted = CompletableDeferred<Unit>()
        val releaseSplit = CompletableDeferred<Unit>()
        val splitFinished = CompletableDeferred<Unit>()
        val part1 = TrackingCopy("part-1")
        val part2 = TrackingCopy("part-2")

        val docs = StubDocuments(
            onSplitPdf = { _, _, _ ->
                splitStarted.complete(Unit)
                releaseSplit.await()
                splitFinished.complete(Unit)
                listOf("doc-page-1.pdf" to part1, "doc-page-2.pdf" to part2)
            },
        )
        val platform = StubPlatform(docs)
        val doc = StubPdfDocument("doc-a")
        val opened = Opened.create(doc, Place("test://doc-a.pdf"), Position(), Stamp(null, null))
        val runnerScope = CoroutineScope(coroutineContext + SupervisorJob())
        try {
            val runner = DocumentToolRunner(
                platform = platform,
                scope = runnerScope,
                currentOpened = { opened },
                isOpening = { false },
                saveThen = { it() },
                openCopy = { _, _ -> },
            )

            runner.runSplitMulti(SplitRequest(SplitMode.EachPage))
            splitStarted.await()
            assertEquals(ToolProgress.Running, runner.progress)

            // Reset while splitPdf is suspended.
            runner.reset()
            assertNull(runner.progress)
            assertNull(runner.pendingSplitPart)

            // Let splitPdf return its copies; runner must close them all and stay idle.
            releaseSplit.complete(Unit)
            splitFinished.await()
            repeat(5) { yield() }

            assertTrue(part1.closed, "part1 must be closed after stale runSplitMulti completes")
            assertTrue(part2.closed, "part2 must be closed after stale runSplitMulti completes")
            assertNull(runner.pendingSplitPart)
            assertNull(runner.progress)
        } finally {
            runnerScope.cancel()
            opened.close()
        }
    }

    @Test
    fun resetAndNewToolDuringInFlightSplitDestinationWriteDoesNotClobberDocBProgress() = runBlocking {
        val writeStarted = CompletableDeferred<Unit>()
        val releaseWrite = CompletableDeferred<Unit>()
        val docBRewriteStarted = CompletableDeferred<Unit>()
        val releaseDocBRewrite = CompletableDeferred<Unit>()

        val docAPart = TrackingCopy("docA-part-1")
        val docBResult = TrackingCopy("docB-rewritten")

        val docs = StubDocuments(
            onSplitPdf = { _, _, _ -> listOf("docA-page-1.pdf" to docAPart) },
            onWrite = { _, _ ->
                writeStarted.complete(Unit)
                releaseWrite.await()
            },
        )
        val platform = StubPlatform(docs)
        val docA = StubPdfDocument("doc-a")
        val docB = StubPdfDocument(
            name = "doc-b",
            onRewrite = { _, _ ->
                docBRewriteStarted.complete(Unit)
                releaseDocBRewrite.await()
                docBResult
            },
        )
        val openedA = Opened.create(docA, Place("test://doc-a.pdf"), Position(), Stamp(null, null))
        val openedB = Opened.create(docB, Place("test://doc-b.pdf"), Position(), Stamp(null, null))
        var active: Opened? = openedA
        val runnerScope = CoroutineScope(coroutineContext + SupervisorJob())
        try {
            val runner = DocumentToolRunner(
                platform = platform,
                scope = runnerScope,
                currentOpened = { active },
                isOpening = { false },
                saveThen = { it() },
                openCopy = { _, _ -> },
            )

            // Queue single split part on Doc A and begin writing it.
            runner.runSplitMulti(SplitRequest(SplitMode.EachPage))
            repeat(5) { yield() }
            assertEquals("docA-page-1.pdf", runner.consumePendingSplitPart())

            runner.onSplitDestination(Place("test://out-a-1.pdf"))
            writeStarted.await()

            // Switch to Doc B and start a new tool while Doc A's write is still in flight.
            runner.reset()
            active = openedB
            runner.runRewrite(ToolRun(ToolId.Compress, Rewrite()), Place("test://out-b.pdf"), "doc-b-compressed.pdf")
            docBRewriteStarted.await()
            assertEquals(ToolProgress.Running, runner.progress)

            // Complete Doc A's stale write; Doc B's Running progress must not be cleared.
            releaseWrite.complete(Unit)
            repeat(5) { yield() }

            assertTrue(docAPart.closed, "Doc A's written split copy must be closed")
            assertEquals(ToolProgress.Running, runner.progress, "Stale Doc A split write must not clobber Doc B progress")

            // Cleanly finish Doc B.
            releaseDocBRewrite.complete(Unit)
            repeat(5) { yield() }
            assertNull(runner.progress)
        } finally {
            runnerScope.cancel()
            openedA.close()
            openedB.close()
        }
    }

    @Test
    fun resetDuringInFlightCopyToolClosesUnclaimedCopyAndSkipsDelivery() = runBlocking {
        val rewriteStarted = CompletableDeferred<Unit>()
        val releaseRewrite = CompletableDeferred<Unit>()
        val produced = TrackingCopy("unclaimed-reset")
        val openedCopies = mutableListOf<Copy>()

        val docs = StubDocuments()
        val platform = StubPlatform(docs)
        val doc = StubPdfDocument(
            name = "doc",
            onRewrite = { _, _ ->
                rewriteStarted.complete(Unit)
                releaseRewrite.await()
                produced
            },
        )
        val opened = Opened.create(doc, Place("test://doc.pdf"), Position(), Stamp(null, null))
        val runnerScope = CoroutineScope(coroutineContext + SupervisorJob())
        try {
            val runner = DocumentToolRunner(
                platform = platform,
                scope = runnerScope,
                currentOpened = { opened },
                isOpening = { false },
                saveThen = { it() },
                openCopy = { _, copy -> openedCopies += copy },
            )

            runner.runRewrite(ToolRun(ToolId.Compress, Rewrite()), Place("test://out.pdf"), "doc-compressed.pdf")
            rewriteStarted.await()
            assertEquals(ToolProgress.Running, runner.progress)

            runner.reset()
            assertNull(runner.progress)

            releaseRewrite.complete(Unit)
            repeat(5) { yield() }

            assertTrue(produced.closed, "Unclaimed copy produced before reset must be closed")
            assertTrue(openedCopies.isEmpty(), "openCopy must not be called for a stale tool run")
            assertNull(runner.progress)
        } finally {
            runnerScope.cancel()
            opened.close()
        }
    }

    @Test
    fun cancellationDuringInFlightCopyToolClosesUnclaimedCopyAndSkipsDelivery() = runBlocking {
        val rewriteStarted = CompletableDeferred<Unit>()
        val releaseRewrite = CompletableDeferred<Unit>()
        val rewriteReturned = CompletableDeferred<Unit>()
        val produced = TrackingCopy("unclaimed-cancel")
        val openedCopies = mutableListOf<Copy>()

        val docs = StubDocuments()
        val platform = StubPlatform(docs)
        val doc = StubPdfDocument(
            name = "doc",
            onRewrite = { _, _ ->
                rewriteStarted.complete(Unit)
                releaseRewrite.await()
                rewriteReturned.complete(Unit)
                produced
            },
        )
        val opened = Opened.create(doc, Place("test://doc.pdf"), Position(), Stamp(null, null))
        val runnerScope = CoroutineScope(coroutineContext + SupervisorJob())
        try {
            val runner = DocumentToolRunner(
                platform = platform,
                scope = runnerScope,
                currentOpened = { opened },
                isOpening = { false },
                saveThen = { it() },
                openCopy = { _, copy -> openedCopies += copy },
            )

            runner.runRewrite(ToolRun(ToolId.Compress, Rewrite()), Place("test://out.pdf"), "doc-compressed.pdf")
            rewriteStarted.await()
            assertEquals(ToolProgress.Running, runner.progress)

            // Cancel the runner scope while make(opened) is executing inside NonCancellable.
            runnerScope.cancel()
            releaseRewrite.complete(Unit)
            rewriteReturned.await()
            repeat(5) { yield() }

            assertTrue(produced.closed, "Unclaimed copy produced before cancellation must be closed")
            assertTrue(openedCopies.isEmpty(), "openCopy must not be called after cancellation")
            assertEquals(ToolProgress.Running, runner.progress, "Cancelled run must not mutate progress after cancellation")
        } finally {
            opened.close()
        }
    }

    private class TrackingCopy(name: String) : Copy(name) {
        override val key: String = "track://$name"
        var closed: Boolean = false
            private set

        override fun close() {
            closed = true
        }
    }

    private class MemoryStore<T>(initial: T) : JsonStore<T> {
        private val state = MutableStateFlow(initial)
        override val data: Flow<T> = state
        override suspend fun update(transform: (T) -> T) {
            state.value = transform(state.value)
        }
    }

    private class StubRenderer : Renderer {
        override suspend fun render(page: Int, scale: Float, dark: Boolean, tile: IntRect?, rotation: Int): ImageBitmap = ImageBitmap(1, 1)
        override suspend fun thumbnail(page: Int, width: Int, height: Int, dark: Boolean): ImageBitmap = ImageBitmap(1, 1)
        override fun close() {}
    }

    private class StubComparison : Comparison(CompareResult(CompareSummary(0, 0, 0, 0, 0), emptyList())) {
        override suspend fun report(): Copy = TrackingCopy("report")
        override fun close() {}
    }

    private class StubDocuments(
        private val onSplitPdf: suspend (Copy, String?, SplitMode) -> List<Pair<String, Copy>> = { _, _, _ -> emptyList() },
        private val onWrite: suspend (Copy, Place) -> Unit = { _, _ -> },
    ) : Documents {
        override suspend fun fetch(place: Place): Copy = TrackingCopy(place.key)
        override suspend fun stamp(place: Place): Stamp = Stamp(null, null)
        override suspend fun canWrite(place: Place): Boolean = true
        override suspend fun write(copy: Copy, place: Place) = onWrite(copy, place)
        override suspend fun writeAsCopy(copy: Copy, place: Place): Copy = copy
        override suspend fun discard(place: Place) {}
        override suspend fun open(copy: Copy, password: String?, options: Document.Options): Document = StubPdfDocument(copy.name)
        override suspend fun copyOf(key: String, name: String): Copy? = null
        override suspend fun sweepCopies(keep: String?) {}
        override val maxStore: Long = 0L
        override suspend fun setAnnotAuthor(name: String?) {}
        override val appVersion: String = "0.0.0-test"
        override val ocrAvailable: Boolean = false
        override suspend fun ocrLanguages(): List<String> = emptyList()
        override val signingAvailable: Boolean = false
        override val recolorAvailable: Boolean = false
        override suspend fun mergePdfs(copies: List<Copy>, passwords: List<String?>): Copy = TrackingCopy("merged")
        override suspend fun splitPdf(copy: Copy, password: String?, mode: SplitMode): List<Pair<String, Copy>> = onSplitPdf(copy, password, mode)
        override suspend fun compare(oldCopy: Copy, oldPassword: String?, newCopy: Copy, newPassword: String?, owned: List<Copy>): Comparison = StubComparison()
        override suspend fun signPdf(copy: Copy, password: String?, certBytes: ByteArray, certPassword: String, reason: String?, location: String?): Copy = TrackingCopy("signed")
        override suspend fun removeLatestSignature(copy: Copy, password: String?): Copy = TrackingCopy("unsigned")
    }

    private class StubPlatform(override val documents: Documents) : Platform {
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

    private class StubPdfDocument(
        name: String,
        private val onRewrite: suspend (Rewrite, String?) -> Copy = { _, _ -> TrackingCopy("rewritten") },
    ) : Document() {
        override val copy: Copy = TrackingCopy(name)
        override val isReflowable: Boolean = false
        override val isPdf: Boolean = true

        init {
            pageSizes = listOf(Size(595.28f, 841.89f))
        }

        override suspend fun renderer(name: String): Renderer = StubRenderer()
        override suspend fun croppedPages(): BooleanArray = BooleanArray(pageCount)
        override suspend fun layers(): List<Layer> = emptyList()
        override suspend fun toggleLayer(index: Int) {}
        override suspend fun setMetadata(key: String, value: String) {}
        override suspend fun setMetadataDate(key: String, epochSeconds: Long?) {}
        override suspend fun pageNumbering(page: Int): PageNumbering? = null
        override suspend fun extractPages(pages: IntArray): Copy = TrackingCopy("extracted")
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
        override suspend fun hasRecognizedText(): Boolean = false
        override suspend fun recognizePages(pages: IntArray, language: String, skipText: Boolean, onProgress: (done: Int) -> Unit): Int = 0
        override suspend fun removeRecognizedText(pages: IntArray): Int = 0
        override suspend fun needsRepair(): Boolean = false
        override suspend fun isUnrestricted(password: String?): Boolean = true
        override suspend fun export(format: ExportFormat, pages: IntArray?, dpi: Int): Copy = TrackingCopy("export")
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
        override suspend fun rewrite(rewrite: Rewrite, password: String?): Copy = onRewrite(rewrite, password)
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
}
