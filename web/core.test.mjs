// The bridge's calls in Node, without a worker:
//   zig build web -Dtarget=wasm32-wasi && node --test web/core.test.mjs

import { test } from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import { Core } from './core.js';
import { TrapezistError } from './error.js';

const wasm = new URL('../zig-out/web/trapezist.wasm', import.meta.url);
const core = await Core.load(fs.readFileSync(wasm));

/** Two pages, labelled i and ii: text, a link to the second page and one out, an outline */
function samplePdf(text = 'BT /F1 24 Tf 72 700 Td (Hello trapezist world) Tj ET') {
    const objects = [
        '<< /Type /Catalog /Pages 2 0 R /Outlines 7 0 R /PageLabels << /Nums [0 << /S /r >>] >> >>',
        '<< /Type /Pages /Kids [3 0 R 4 0 R] /Count 2 >>',
        '<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] /Contents 5 0 R /Resources << /Font << /F1 6 0 R >> >> /Annots [9 0 R 10 0 R] >>',
        '<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] >>',
        `<< /Length ${text.length} >>\nstream\n${text}\nendstream`,
        '<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>',
        '<< /Type /Outlines /First 8 0 R /Last 8 0 R /Count 1 >>',
        '<< /Title (Second page) /Parent 7 0 R /Dest [4 0 R /XYZ 0 792 0] >>',
        '<< /Type /Annot /Subtype /Link /Rect [72 690 300 730] /Border [0 0 0] /Dest [4 0 R /XYZ 0 792 0] >>',
        '<< /Type /Annot /Subtype /Link /Rect [72 600 300 640] /Border [0 0 0] /A << /S /URI /URI (https://example.com/) >> >>',
    ];
    let pdf = '%PDF-1.7\n';
    const offsets = [];
    objects.forEach((body, i) => {
        offsets.push(pdf.length);
        pdf += `${i + 1} 0 obj\n${body}\nendobj\n`;
    });
    const xref = pdf.length;
    pdf += `xref\n0 ${objects.length + 1}\n0000000000 65535 f \n`;
    for (const o of offsets) pdf += `${String(o).padStart(10, '0')} 00000 n \n`;
    pdf += `trailer\n<< /Size ${objects.length + 1} /Root 1 0 R >>\nstartxref\n${xref}\n%%EOF\n`;
    return new TextEncoder().encode(pdf);
}

test('opens from memory and reads what the reader needs', () => {
    const doc = core.open(samplePdf(), 'sample.pdf');
    try {
        assert.equal(doc.pageCount, 2);
        assert.ok(doc.isPdf);
        assert.ok(!doc.isReflowable);
        assert.deepEqual(Array.from(doc.pageSizes), [612, 792, 612, 792]);
        assert.match(core.metadata(doc.handle, 'format'), /^PDF/);
        assert.equal(core.metadata(doc.handle, 'info:Title'), null);

        assert.deepEqual(core.outline(doc.handle), [{ title: 'Second page', page: 1, y: 0, depth: 0 }]);
        assert.deepEqual(core.pageLabels(doc.handle), ['i', 'ii']);

        const links = core.pageLinks(doc.handle, 0);
        assert.equal(links.length, 2);
        const [inside, out] = links.sort((a, b) => a.y0 - b.y0);
        assert.equal(inside.page, 1);
        assert.equal(inside.uri, null);
        assert.equal(out.page, -1);
        assert.equal(out.uri, 'https://example.com/');
        assert.deepEqual(core.pageLinks(doc.handle, 1), []);

        const [match] = core.search(doc.handle, 0, 'TRAPEZIST');
        assert.equal(match.context.slice(match.matchStart, match.matchStart + match.matchLen), 'trapezist');
        assert.equal(match.rects.length, 1);
        assert.deepEqual(core.search(doc.handle, 0, 'missing'), []);

        // Text 24 points high from 92 points down
        const y = 92 - 8;
        assert.ok(core.textAt(doc.handle, 0, 100, y));
        assert.ok(!core.textAt(doc.handle, 0, 100, 400));
        const word = core.snapSelection(doc.handle, 0, 80, y, 80, y, 1);
        assert.ok(word[0] <= 80 && word[2] > 80);
        assert.equal(core.selectionText(doc.handle, 0, word[0], word[1], word[2], word[3]), 'Hello');
        assert.equal(core.selectionRects(doc.handle, 0, word[0], word[1], word[2], word[3]).length, 1);
        assert.equal(core.selectionText(doc.handle, 0, 100, 400, 200, 400), null);

        assert.match(core.wordsFrom(doc.handle, 0, 80), /^Hello trapezist/);
        assert.equal(core.findNear(doc.handle, 'Hello trapezist world', 1).page, 0);
        assert.equal(core.findNear(doc.handle, 'not on any page', 0), null);
    } finally {
        core.close(doc.handle);
    }
});

test('renders pages, tiles and thumbnails', () => {
    const doc = core.open(samplePdf(), 'application/pdf');
    try {
        const page = core.renderPage(doc.handle, 0, { scale: 0.5 });
        assert.equal(page.width, 306);
        assert.equal(page.height, 396);
        assert.equal(page.pixels.length, 306 * 396 * 4);
        assert.deepEqual(Array.from(page.pixels.subarray(0, 4)), [255, 255, 255, 255]);
        // Some ink where the text is
        assert.ok(page.pixels.some((v, i) => i % 4 !== 3 && v < 128));

        const turned = core.renderPage(doc.handle, 0, { scale: 0.5, rotation: 90 });
        assert.equal(turned.width, 396);
        const tile = core.renderPage(doc.handle, 0, { scale: 2, clip: { x: 10, y: 20, w: 64, h: 32 } });
        assert.deepEqual([tile.width, tile.height], [64, 32]);
        const dark = core.renderPage(doc.handle, 1, { scale: 0.25, dark: true });
        assert.ok(dark.pixels[0] < 64);

        const thumb = core.renderThumbnail(doc.handle, 1, 100, 100);
        assert.equal(thumb.height, 100);
        assert.throws(() => core.renderPage(doc.handle, 2), (e) => e instanceof TrapezistError && e.status === 'out_of_range');
    } finally {
        core.close(doc.handle);
    }
});

test('saves to memory, whole or appended, and opens the result', () => {
    const bytes = samplePdf();
    const doc = core.open(bytes.slice(), 'sample.pdf');
    let saved;
    try {
        assert.ok(core.canSaveIncrementally(doc.handle));
        const appended = core.save(doc.handle, true);
        assert.deepEqual(appended.subarray(0, bytes.length), bytes);
        saved = core.save(doc.handle, false);
        assert.match(new TextDecoder().decode(saved.subarray(0, 8)), /^%PDF-/);
    } finally {
        core.close(doc.handle);
    }
    const again = core.open(saved, 'sample.pdf');
    assert.equal(again.pageCount, 2);
    core.close(again.handle);
});

test('lists a certificate signature unchecked, and removes it', () => {
    // One blank page signed by a self-signed "Test Signer", from the native C API tests
    const bytes = new Uint8Array(fs.readFileSync(new URL('./fixtures/signed.pdf', import.meta.url)));
    const doc = core.open(bytes.slice(), 'signed.pdf');
    try {
        const listed = core.listSignatures(doc.handle);
        assert.equal(listed.length, 1);
        const [sig] = listed;
        assert.equal(sig.signer, 'Test Signer');
        assert.equal(sig.reason, 'Approval');
        assert.equal(sig.page, 0);
        assert.ok(sig.date > 0);
        assert.equal(sig.verdict, 0); // TPZ_SIG_UNCHECKED
        assert.equal(sig.severity, 0); // TPZ_SIG_SEVERITY_NONE
        assert.equal(sig.changed, 1); // TPZ_SIG_CHANGE_UNCHANGED
        assert.ok(sig.removable);
        // Signing isn't built in: "checked" ones read the same, not verified
        assert.equal(core.signingAvailable(), false);
        assert.deepEqual(core.signatures(doc.handle), listed);
    } finally {
        core.close(doc.handle);
    }
    const unsigned = core.open(core.removeLatestSignatureMemory(bytes), 'unsigned.pdf');
    try {
        assert.equal(unsigned.pageCount, 1);
        assert.deepEqual(core.listSignatures(unsigned.handle), []);
    } finally {
        core.close(unsigned.handle);
    }
});

test('signs from an image\'s bytes, undoes, redoes and keeps it saved', () => {
    // 200 by 100 pixels of black, as a PNM file
    const header = new TextEncoder().encode('P6\n200 100\n255\n');
    const image = new Uint8Array(header.length + 200 * 100 * 3);
    image.set(header);
    const doc = core.open(samplePdf(), 'sample.pdf');
    let saved;
    try {
        assert.throws(() => core.addSignature(doc.handle, 0, new TextEncoder().encode('not an image'), 100, 100, 200, 200),
            (e) => e instanceof TrapezistError && e.status === 'edit_failed');
        assert.throws(() => core.addSignature(doc.handle, 2, image, 100, 100, 200, 200),
            (e) => e instanceof TrapezistError && e.status === 'out_of_range');
        // As wide as the box, so half as high
        const id = core.addSignature(doc.handle, 0, image, 100, 300, 100, 100);
        const signature = () => core.pageAnnots(doc.handle, 0).find((a) => a.id === id);
        assert.equal(signature().contents, 'Signature');
        assert.equal(signature().x1 - signature().x0, 100);
        assert.equal(signature().y1 - signature().y0, 50);
        assert.deepEqual(core.undo(doc.handle).page, 0);
        assert.equal(signature(), undefined);
        core.redo(doc.handle);
        assert.ok(signature());
        // In ink, as handwriting is
        const inked = core.addSignature(doc.handle, 0, image, 100, 400, 100, 100, [0, 0, 1]);
        assert.equal(core.pageAnnots(doc.handle, 0).find((a) => a.id === inked).contents, 'Signature');
        core.undo(doc.handle);
        saved = core.save(doc.handle, false);
    } finally {
        core.close(doc.handle);
    }
    const again = core.open(saved, 'sample.pdf');
    try {
        assert.ok(core.pageAnnots(again.handle, 0).some((a) => a.contents === 'Signature'));
    } finally {
        core.close(again.handle);
    }
});

test('crops a page in from its edges and back, writes metadata, and lists no layers', () => {
    const doc = core.open(samplePdf(), 'sample.pdf');
    try {
        const [w, h] = core.pageSizes(doc.handle).slice(2, 4);
        core.cropPages(doc.handle, [1], 10, false, false);
        const [cw, ch] = core.pageSizes(doc.handle).slice(2, 4);
        assert.ok(Math.abs(cw - (w - 20)) < 0.01 && Math.abs(ch - (h - 20)) < 0.01);
        assert.deepEqual(core.croppedPages(doc.handle), [false, true]);
        core.cropPages(doc.handle, [1], 0, false, false);
        assert.deepEqual(core.croppedPages(doc.handle), [false, false]);
        core.setMetadata(doc.handle, 'info:Title', 'Crops');
        assert.equal(core.metadata(doc.handle, 'info:Title'), 'Crops');
        assert.equal(core.metadataDate(doc.handle, 'info:ModDate'), null);
        core.setMetadata(doc.handle, 'info:ModDate', 'D:20240102030405Z');
        assert.equal(core.metadataDate(doc.handle, 'info:ModDate'), 1704164645);
        assert.deepEqual(core.layers(doc.handle), []);
    } finally {
        core.close(doc.handle);
    }
});

test('draws shapes, stamps a picture, and marks and applies a redaction', () => {
    const doc = core.open(samplePdf(), 'sample.pdf');
    try {
        const arrow = core.addShape(doc.handle, 0, 0, 10, 10, 100, 100, [1, 0, 0], 2);
        const ellipse = core.addShape(doc.handle, 0, 2, 120, 120, 200, 180, [0, 0, 1], 3);
        const types = new Map(core.pageAnnots(doc.handle, 0).map((a) => [a.id, a.type]));
        assert.equal(types.get(arrow), 3);
        assert.equal(types.get(ellipse), 5);
        assert.throws(() => core.addShape(doc.handle, 0, 9, 0, 0, 1, 1, [0, 0, 0], 2),
            (e) => e instanceof TrapezistError && e.status === 'invalid_argument');

        // A 1×1 PNG
        const png = Uint8Array.from(atob('iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR4nGP4z8DwHwAFAAH/iZk9HQAAAABJRU5ErkJggg=='), (c) => c.charCodeAt(0));
        const stamp = core.addImage(doc.handle, 1, png, 20, 20, 100, 100);
        assert.equal(core.pageAnnots(doc.handle, 1).find((a) => a.id === stamp).type, 13);

        assert.equal(core.hasRedactions(doc.handle), false);
        core.addRedactionEx(doc.handle, 1, [10, 10, 60, 40]);
        assert.equal(core.hasRedactions(doc.handle), true);
        assert.equal(core.applyRedactions(doc.handle), 1);
        assert.equal(core.hasRedactions(doc.handle), false);
        core.addRedactionEx(doc.handle, 1, [10, 10, 60, 40], [1, 0, 0], 'REDACTED');
        assert.equal(core.hasRedactions(doc.handle), true);
    } finally {
        core.close(doc.handle);
    }
});

test('writes text on a page, restyles it, and replies to it', () => {
    const doc = core.open(samplePdf(), 'sample.pdf');
    try {
        const id = core.addFreeText(doc.handle, 0, 100, 200, 'Two\nlines', 2, 12, [0, 0, 1]);
        const text = () => core.pageAnnots(doc.handle, 0).find((a) => a.id === id);
        assert.equal(text().type, 2);
        assert.equal(text().font, 2);
        assert.equal(text().contents, 'Two\nlines');
        assert.ok(text().hasColor && text().blue > 0.99);
        assert.equal(text().x0, 100);
        const height = text().y1 - text().y0;
        core.updateFreeText(doc.handle, 0, id, 'Two\nlines', 0, 24, [1, 0, 0]);
        assert.equal(text().font, 0);
        assert.equal(text().x0, 100);
        assert.ok(text().y1 - text().y0 > height);
        assert.throws(() => core.addFreeText(doc.handle, 0, 100, 200, 'Hi', 7, 12, [0, 0, 0]),
            (e) => e instanceof TrapezistError && e.status === 'invalid_argument');

        const reply = core.addReply(doc.handle, 0, id, 'Agreed');
        const answer = core.pageAnnots(doc.handle, 0).find((a) => a.id === reply);
        assert.equal(answer.inReplyTo, id);
        assert.equal(answer.contents, 'Agreed');
    } finally {
        core.close(doc.handle);
    }
});

test('retypes a paragraph wrapping as it did', () => {
    // A ragged 10 pt paragraph on baselines 12 pt apart
    const doc = core.open(samplePdf('BT /F1 10 Tf 12 TL 72 700 Td (The quick brown fox jumps over) Tj T* (the lazy dog, and then it runs) Tj T* (away into the woodland.) Tj ET'), 'paragraph.pdf');
    try {
        const tb = core.textBlockAt(doc.handle, 0, 80, 102);
        assert.ok(tb.wrap);
        assert.ok(Math.abs(tb.wrap.pitch - 12) < 0.1);
        assert.equal(tb.wrap.alignment, 0);
        assert.ok(tb.band.y0 > tb.y0 && tb.band.y1 < tb.y1);
        const longer = 'The quick brown fox jumps over the lazy dog, and then it runs far, far away, over the hills and through the fields, into the deep and dark woodland.';
        const band = [tb.band.x0, tb.band.y0, tb.band.x1, tb.band.y1];
        // Room to grow on the page
        assert.equal(core.replaceText(doc.handle, 0, band, longer, tb.originX, tb.originY, tb.wrap, tb.recognized), false);
        const again = core.textBlockAt(doc.handle, 0, 80, 92);
        assert.equal(again.text, longer);
        assert.ok(again.wrap);
        assert.ok(again.x1 <= tb.wrap.right + 0.5);
        assert.ok(Math.abs(again.spacing - 1.2) < 0.05);
        assert.equal(again.runs.length, 1);
        assert.equal(again.runs[0].length, [...longer].length);
        // "quick" bold and underlined on yellow, centred, one and a half spaced
        const againBand = [again.band.x0, again.band.y0, again.band.x1, again.band.y1];
        core.replaceText(doc.handle, 0, againBand, longer, again.originX, again.originY, again.wrap, false, 1, 1.5,
            [{ start: 4, length: 5, bold: true, underline: true, highlight: [1, 1, 0] }]);
        const styled = core.textBlockAt(doc.handle, 0, (again.wrap.left + again.wrap.right) / 2, 92);
        assert.equal(styled.wrap.alignment, 1);
        assert.ok(Math.abs(styled.spacing - 1.5) < 0.1);
        const quick = styled.runs.find((r) => r.start === 4);
        assert.ok(quick && quick.bold && quick.underline && quick.highlight);
        // Its Helvetica, and the bold one embedded for "quick", by the name people know them
        const families = core.documentFamilies(doc.handle);
        assert.equal(families.length, 1);
        assert.equal(families[0].name, 'Helvetica');
        const fonts = families[0].faces;
        assert.equal(fonts[0].id, 6);
        assert.equal(fonts[0].hasFile, false);
        assert.ok(fonts.every((f) => f.familyName === 'Helvetica'));
        assert.ok(fonts.some((f) => f.bold));
        assert.equal(core.documentFontFile(doc.handle, 6), null);
        assert.equal(styled.runs[0].documentFont, 6);
        // "quick" back in it, by id
        const styledBand = [styled.band.x0, styled.band.y0, styled.band.x1, styled.band.y1];
        core.replaceText(doc.handle, 0, styledBand, longer, styled.originX, styled.originY, styled.wrap, false, -1, 0,
            [{ start: 4, length: 5, bold: false, documentFont: 6 }]);
        const plain = core.textBlockAt(doc.handle, 0, (again.wrap.left + again.wrap.right) / 2, 92);
        assert.ok(plain.runs.every((r) => r.documentFont === 6 && !r.bold));
    } finally {
        core.close(doc.handle);
    }
});

test('adds a bookmark, renames and moves it, and undoes', () => {
    const doc = core.open(samplePdf(), 'sample.pdf');
    try {
        const titles = () => core.outline(doc.handle).map((item) => item.title);
        assert.deepEqual(titles(), ['Second page']);
        // Before the item on the second page
        assert.equal(core.addBookmark(doc.handle, 'First', 0, 100), 0);
        assert.deepEqual(titles(), ['First', 'Second page']);
        assert.deepEqual(core.countMatches(doc.handle, [0], 'zzz', 0), [0]);
        assert.equal(core.bookmarkEdits(doc.handle, 0, 1), 0);
        assert.equal(core.bookmarkEdits(doc.handle, 1, 1), 1);
        assert.equal(core.editBookmark(doc.handle, 0, 5, 'Opening'), 0);
        assert.equal(core.editBookmark(doc.handle, 0, 1, null), 1);
        assert.deepEqual(titles(), ['Second page', 'Opening']);
        assert.throws(() => core.editBookmark(doc.handle, 0, 0, null),
            (e) => e instanceof TrapezistError && e.status === 'invalid_argument');
        assert.equal(core.undo(doc.handle).kind, 3);
        assert.deepEqual(titles(), ['Opening', 'Second page']);
    } finally {
        core.close(doc.handle);
    }
});

test('rewrites a PDF from memory: protected with a restriction, then unprotected with the owner\'s password', () => {
    const locked = core.rewriteExMemory(samplePdf(), null, { compress: 2, password: 2, userPassword: 'open', ownerPassword: 'own', denyCopy: true });
    assert.throws(() => core.open(locked, 'locked.pdf'), (e) => e instanceof TrapezistError && e.status === 'needs_password');
    assert.equal(core.isUnrestrictedMemory(locked, 'open'), false);
    assert.equal(core.isUnrestrictedMemory(locked, 'own'), true);
    assert.throws(() => core.rewriteExMemory(locked, 'open', { password: 1 }),
        (e) => e instanceof TrapezistError && e.status === 'save_failed' && e.message.length > 0);
    const open = core.rewriteExMemory(locked, 'own', { password: 1 });
    const doc = core.open(open, 'open.pdf');
    try {
        assert.equal(doc.pageCount, 2);
    } finally {
        core.close(doc.handle);
    }
    assert.throws(() => core.rewriteExMemory(samplePdf(), null, { compress: 9 }),
        (e) => e instanceof TrapezistError && e.status === 'invalid_argument');
});

test('deletes, moves, rotates, inserts and extracts pages, from and to memory', () => {
    const doc = core.open(samplePdf(), 'sample.pdf');
    const sizes = () => Array.from(core.pageSizes(doc.handle));
    try {
        core.rotatePages(doc.handle, [0], 90);
        assert.deepEqual(sizes(), [792, 612, 612, 792]);
        assert.equal(core.undo(doc.handle).kind, 2);
        assert.deepEqual(sizes(), [612, 792, 612, 792]);

        core.movePages(doc.handle, [1], 0);
        assert.deepEqual(core.search(doc.handle, 1, 'trapezist').length, 1);
        core.undo(doc.handle);

        const two = core.extractPages(doc.handle, [1, 0]);
        assert.match(new TextDecoder().decode(two.subarray(0, 8)), /^%PDF-/);
        assert.equal(core.insertPages(doc.handle, 2, two), 2);
        assert.equal(core.pageSizes(doc.handle).length, 8);
        // The inserted copy of the first page, now third of four
        assert.equal(core.search(doc.handle, 3, 'trapezist').length, 1);
        assert.throws(() => core.insertPages(doc.handle, 0, new TextEncoder().encode('not a PDF')),
            (e) => e instanceof TrapezistError && e.status === 'edit_failed');

        core.deletePages(doc.handle, [0, 1]);
        assert.equal(core.pageSizes(doc.handle).length, 4);
        assert.throws(() => core.deletePages(doc.handle, [0, 1]),
            (e) => e instanceof TrapezistError);
    } finally {
        core.close(doc.handle);
    }
});

test('fails with a status and MuPDF\'s message', () => {
    assert.throws(
        () => core.open(new TextEncoder().encode('%PDF-1.7\ngarbage'), 'bad.pdf'),
        (e) => e instanceof TrapezistError && e.status === 'open_failed' && e.message.length > 0,
    );
    // tpz_open_memory frees what it failed to open: 200 MB of failures leave memory as it was
    assert.throws(() => core.open(new Uint8Array(1 << 20), 'bad.pdf'));
    const before = core.memorySize;
    for (let i = 0; i < 200; i++) {
        assert.throws(() => core.open(new Uint8Array(1 << 20), 'bad.pdf'));
    }
    assert.ok(core.memorySize - before < 4 << 20, `memory grew from ${before} to ${core.memorySize}`);
});

test('capabilities, numbering, polygon, caret, forms, attachments, rewriteEx, merge, split, export, compare', () => {
    assert.equal(typeof core.ocrAvailable(), 'boolean');
    assert.equal(typeof core.signingAvailable(), 'boolean');
    assert.equal(typeof core.recolorAvailable(), 'boolean');
    assert.ok(Array.isArray(core.ocrLanguages()));

    const doc = core.open(samplePdf(), 'sample.pdf');
    try {
        assert.equal(core.needsRepair(doc.handle), false);
        core.setMetadataDate(doc.handle, 'info:CreationDate', 1704164645);
        assert.equal(core.metadataDate(doc.handle, 'info:CreationDate'), 1704164645);
        core.setMetadataDate(doc.handle, 'info:CreationDate', null);
        assert.equal(core.metadataDate(doc.handle, 'info:CreationDate'), null);

        core.insertBlankPage(doc.handle, 1, 595, 842);
        assert.equal(core.pageSizes(doc.handle).length, 6);

        core.setPageNumbering(doc.handle, 0, 2, 'P-', 1);
        assert.equal(core.pageNumbering(doc.handle, 0).prefix, 'P-');

        const polyId = core.addPolygon(doc.handle, 0, [10, 10, 80, 10, 45, 70], [0, 0, 1], 2);
        assert.ok(polyId > 0);
        const caretId = core.addCaret(doc.handle, 0, 20, 20, 32, 32, [0, 1, 0], 'note');
        assert.ok(caretId > 0);

        const redId = core.addRedactionEx(doc.handle, 0, [10, 100, 100, 130], null, 'CONFIDENTIAL', true);
        assert.equal(core.overlayRepeats(doc.handle, 0, redId), true);
        assert.equal(core.overlayText(doc.handle, 0, redId), 'CONFIDENTIAL');
        core.setOverlayText(doc.handle, 0, redId, 'HIDDEN');
        core.setOverlayRepeat(doc.handle, 0, redId, false);
        assert.equal(core.overlayRepeats(doc.handle, 0, redId), false);

        const clip = core.copyAnnot(doc.handle, 0, caretId);
        assert.ok(clip.length > 0);
        assert.ok(core.pasteAnnot(doc.handle, 1, clip, 50, 50) > 0);

        core.addLinks(doc.handle, 1, [10, 10, 100, 30], 'https://example.org');
        assert.equal(core.pageLinks(doc.handle, 1).length, 1);

        const fieldId = core.addField(doc.handle, 1, 3, 20, 50, 150, 75, 0);
        assert.equal(core.hasFormFields(doc.handle), true);
        core.setFieldProps(doc.handle, 1, fieldId, {
            name: 'Color',
            tooltip: 'Pick a color',
            value: '',
            readOnly: false,
            required: true,
            multiline: false,
            options: [{ label: 'Red', exportValue: 'R' }, { label: 'Blue', exportValue: 'B' }],
        });
        const props = core.fieldProps(doc.handle, 1, fieldId);
        assert.equal(props.name, 'Color');
        assert.equal(props.options.length, 2);
        core.setTextWidgetValue(doc.handle, 1, fieldId, 'B');
        const xfdf = core.exportFormData(doc.handle, 1, 'sample.pdf');
        assert.ok(new TextDecoder().decode(xfdf).includes('Color'));
        assert.ok(core.importFormData(doc.handle, xfdf) >= 1);

        const payload = new TextEncoder().encode('attached bytes');
        core.addAttachment(doc.handle, 'a.txt', payload);
        assert.ok(core.addAttachmentIcon(doc.handle, 1, 200, 200, 'b.txt', payload) > 0);
        const atts = core.attachments(doc.handle);
        assert.equal(atts.length, 2);
        assert.deepEqual(core.attachmentData(doc.handle, -1, 0), payload);
        core.removeAttachment(doc.handle, -1, 0);

        assert.ok(Array.isArray(core.fonts(doc.handle)));
        assert.deepEqual(core.signatures(doc.handle), []);
        assert.deepEqual(core.listSignatures(doc.handle), []);
        assert.equal(core.hasRecognizedText(doc.handle), false);
        assert.equal(core.removeRecognizedText(doc.handle, null), 0);

        const areaPng = core.renderAreaPng(doc.handle, 0, 0, 0, 100, 100, 1);
        assert.deepEqual(Array.from(areaPng.subarray(0, 4)), [0x89, 0x50, 0x4E, 0x47]);

        const txt = new TextDecoder().decode(core.exportMemory(doc.handle, 4, [0], 72));
        assert.ok(txt.includes('trapezist'));
        const png = core.exportMemory(doc.handle, 1, [0], 72);
        assert.deepEqual(Array.from(png.subarray(0, 4)), [0x89, 0x50, 0x4E, 0x47]);
        const svg = new TextDecoder().decode(core.exportMemory(doc.handle, 2, [0], 72));
        assert.ok(svg.includes('<svg'));
        // Several pages of PNG or SVG: a zip of an image per page
        for (const [format, ext] of [[1, 'png'], [2, 'svg']]) {
            const zip = core.exportMemory(doc.handle, format, [0, 2], 72, 'doc');
            const local = [...new TextDecoder('latin1').decode(zip).matchAll(/PK\x03\x04[^]{26}(doc-\d\.\w+)/g)].map((m) => m[1]);
            assert.deepEqual(local, [`doc-1.${ext}`, `doc-3.${ext}`]);
        }

        const tb = core.textBlockAt(doc.handle, 0, 100, 84);
        assert.ok(tb && tb.text.includes('Hello'));
        assert.equal(tb.wrap, null);
        // Helvetica, black: TPZ_FONT_SANS
        assert.equal(tb.family, 0);
        assert.deepEqual(tb.rgb, [0, 0, 0]);
        assert.equal(tb.bold, false);
        assert.equal(tb.italic, false);
        const band = [tb.band.x0, tb.band.y0, tb.band.x1, tb.band.y1];
        core.replaceText(doc.handle, 0, band, 'Updated text', tb.originX, tb.originY, tb.wrap, tb.recognized);
        assert.equal(core.search(doc.handle, 0, 'Updated').length, 1);
    } finally {
        core.close(doc.handle);
    }

    const pageCountOf = (bytes) => {
        const s = core.openSplitMemory(bytes);
        try {
            return s.pageCount;
        } finally {
            core.closeSplit(s.handle);
        }
    };
    const v1 = samplePdf();
    const v2 = new TextEncoder().encode(new TextDecoder().decode(v1).replace('Hello trapezist world', 'Hello updated   world'));
    const merged = core.mergeMemory([v1, v1]);
    assert.equal(pageCountOf(merged), 4);
    const split = core.openSplitMemory(merged);
    try {
        assert.equal(split.pageCount, 4);
        assert.equal(pageCountOf(core.splitPartMemory(split.handle, [0, 3])), 2);
        assert.equal(pageCountOf(core.splitPartMemory(split.handle, [2])), 1);
        assert.throws(() => core.splitPartMemory(split.handle, [4]), { status: 'out_of_range' });
    } finally {
        core.closeSplit(split.handle);
    }
    assert.throws(() => core.openSplitMemory(new TextEncoder().encode('junk')), { status: 'open_failed' });
    const nup = core.rewriteExMemory(v1, null, { hasNUp: true, nUpPerSheet: 2, nUpBorders: true });
    assert.equal(pageCountOf(nup), 1);
    assert.equal(core.isUnrestrictedMemory(v1), true);
    const cmp = core.compareAnalyzeMemory(v1, null, v2, null);
    assert.ok(cmp.replaced >= 1 && cmp.changes.length >= 1);
    try {
        const report = core.comparisonReportMemory(cmp.handle, 'v1.pdf', 'v2.pdf');
        assert.ok(report.length > 0);
        assert.equal(pageCountOf(report), pageCountOf(core.comparisonReportMemory(cmp.handle, 'v1.pdf', 'v2.pdf')));
    } finally {
        core.freeComparison(cmp.handle);
    }
});

test('zeroes secrets containing embedded NUL bytes before freeing', async () => {
    const { Wasi } = await import('./wasi.js');
    const wasi = new Wasi();
    const { instance } = await WebAssembly.instantiate(fs.readFileSync(wasm), wasi.imports());
    wasi.memory = instance.exports.memory;
    instance.exports._initialize();
    const tail = new TextEncoder().encode('SECRET_TAIL_AFTER_NUL');
    const secret = 'pre\0SECRET_TAIL_AFTER_NUL';
    const secretLen = new TextEncoder().encode(secret).length + 1;
    const allocs = new Map();
    let checked = false;
    const target = instance.exports;
    const spy = {
        ...target,
        malloc(n) {
            const p = target.malloc(n);
            allocs.set(p, n);
            return p;
        },
        free(p) {
            const n = allocs.get(p);
            allocs.delete(p);
            if (n === secretLen) {
                const bytes = new Uint8Array(target.memory.buffer, p, n);
                assert.ok(bytes.every((b) => b === 0), 'secret buffer must be zeroed before free');
                checked = true;
            }
            return target.free(p);
        },
    };
    const spied = new Core(spy);
    assert.equal(spied.isUnrestrictedMemory(samplePdf(), secret), true);
    assert.ok(checked, 'expected secret allocation to be observed and zeroed');
    const mem = new Uint8Array(instance.exports.memory.buffer);
    let found = false;
    for (let i = 0; i <= mem.length - tail.length; i++) {
        if (mem[i] === tail[0] && tail.every((b, j) => mem[i + j] === b)) {
            found = true;
            break;
        }
    }
    assert.equal(found, false, 'secret tail must not remain in WASM linear memory');
});
