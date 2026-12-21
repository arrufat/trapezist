//! PDF certificate signing workflows, signature field creation, appearance generation,
//! verification, and incremental signature removal.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const mc = @import("mupdf_c");
const mupdf = @import("../mupdf.zig");
const geometry = @import("../geometry.zig");
const signing = @import("../signing.zig");
const name = mupdf.pdfName;
const Document = @import("../Document.zig");
const Edit = @import("Edit.zig");
const FormEdit = @import("FormEdit.zig");
const Read = @import("Read.zig");
const Files = @import("Files.zig");

const Rect = mc.fz_rect;
const Annot = mc.pdf_annot;
const Page = mc.pdf_page;
const Error = Edit.Error;

/// Target location for a certificate signature: an existing unsigned field widget, a new
/// visible box (in page points), or a zero-sized invisible field.
pub const SignTarget = union(enum) {
    field: i32,
    rect: geometry.RectPt,
    invisible,
};

/// Appearance, metadata, locking, timestamping, and cancellation options for signing.
pub const SignOptions = struct {
    /// Handwritten signature image path; when null and `show_name` is true, renders the signer name.
    image_path: ?[:0]const u8 = null,
    show_name: bool = true,
    /// Optional RGB tint applied to transparent signature images.
    ink: ?[3]u8 = null,
    /// Right-hand appearance text (signer, date, etc.).
    text: ?[:0]const u8 = null,
    reason: ?[:0]const u8 = null,
    location: ?[:0]const u8 = null,
    /// Lock all form fields after signing (`/Lock /Action /All`).
    lock_fields: bool = false,
    /// Optional RFC 3161 TSA endpoint URL.
    timestamp_url: ?[:0]const u8 = null,
    /// Cooperative cancellation handle; when triggered before commit, no file is written.
    stop: ?*signing.Stop = null,
    /// Fail with `error.SignedAlready` if the certificate already signed this document.
    once: bool = false,
};

/// Byte offsets of a PDF signature hex placeholder `<...>` and the tail byte range it covers.
pub const SignatureSlot = struct {
    start: u64,
    end: u64,
    tail_end: u64,
};

/// Outcome of a completed certificate signing operation.
pub const SignResult = struct {
    /// PDF object number of the signed widget field.
    obj: i32,
    /// Byte slot of the signature value in the written file.
    slot: SignatureSlot = .{ .start = 0, .end = 0, .tail_end = 0 },
    /// True if timestamping was requested but the TSA failed.
    timestamp_failed: bool,
    /// True if an issuer could not be reached for revocation status.
    revocation_failed: bool,
};

pub const SignError = error{
    SignFailed,
    /// Signer certificate was reported revoked by its issuer.
    Revoked,
    SaveFailed,
    /// Document requires a full rewrite, which would invalidate existing signatures.
    WouldBreakSignatures,
    /// Certificate already signed the document and `SignOptions.once` was set.
    SignedAlready,
    NotPdf,
    OutOfMemory,
};

pub const RemoveSignatureError = error{
    /// No signature is removable (not latest or no prior saved revision).
    NotRemovable,
    /// Prior revision `%%EOF` boundary could not be identified.
    NoVersionBefore,
    NotPdf,
    SaveFailed,
    OutOfMemory,
} || Document.OpenError;

/// Metadata for a prior signature made by a given certificate.
pub const SignedBefore = struct {
    /// Signing time in Unix seconds, or null if absent.
    date: ?i64,
};

/// A signed signature field read from a PDF, with optional cryptographic verification.
pub const Signature = struct {
    field: ?[:0]u8 = null,
    signer: ?[:0]u8 = null,
    /// Unix seconds.
    date: ?i64 = null,
    reason: ?[:0]u8 = null,
    location: ?[:0]u8 = null,
    /// Whether an incremental save followed signing; null if undetermined.
    changed: ?bool,
    widget: ?i32 = null,
    page: ?usize = null,
    check: ?signing.Check = null,
    /// True for the latest signature when a pre-signing revision can be truncated back to.
    removable: bool = false,

    pub fn deinit(self: Signature, allocator: Allocator) void {
        inline for (.{ self.field, self.signer, self.reason, self.location }) |s| if (s) |t| allocator.free(t);
        if (self.check) |c| c.deinit(allocator);
    }

    /// Best available signer display name (certificate, signature `/Name`, or field `/T`).
    pub fn signerName(self: Signature) ?[:0]const u8 {
        if (self.check) |ch| if (ch.signer) |s| {
            if (s.display_name.len > 0) return s.display_name;
            if (s.name.len > 0) return s.name;
        };
        if (self.signer) |s| if (s.len > 0) return s;
        if (self.field) |f| if (f.len > 0) return f;
        return null;
    }

    pub const Verdict = enum { unchecked, broken, revoked, trusted, untrusted, self_signed, expired, not_yet_valid, invalid };

    pub fn verdict(self: Signature) Verdict {
        const ch = self.check orelse return .unchecked;
        if (!ch.intact) return .broken;
        if (ch.revoked()) return .revoked;
        return switch (ch.trust) {
            inline else => |t| @field(Verdict, @tagName(t)),
        };
    }

    pub const Severity = enum { none, good, warning, bad };

    pub fn severity(self: Signature) Severity {
        const changed = self.changed orelse false;
        return switch (self.verdict()) {
            .unchecked => if (changed) .warning else .none,
            .broken, .revoked => .bad,
            .trusted => if (changed) .warning else .good,
            .untrusted, .self_signed, .expired, .not_yet_valid, .invalid => .warning,
        };
    }

    pub const RevocationNote = enum {
        revoked_after,
        stored,
        good,
        unknown,
        unchecked,
    };

    /// Secondary revocation status note when the verdict itself is not `.revoked`.
    pub fn revocationNote(self: Signature) ?RevocationNote {
        const ch = self.check orelse return null;
        if (ch.trust != .trusted and ch.trust != .expired) return null;
        const r = ch.revocation;
        return switch (r.status) {
            .revoked => null,
            .good => if (r.revoked_at != null) .revoked_after else if (r.stored) .stored else .good,
            .unknown => .unknown,
            .unchecked => .unchecked,
        };
    }

    /// Post-signing change flag, suppressed when broken and unchanged to avoid misleading UI.
    pub fn changeNote(self: Signature) ?bool {
        const changed = self.changed orelse return null;
        if (!changed and self.verdict() == .broken) return null;
        return changed;
    }
};

// ---- Edit-level signature field & appearance helpers ----

/// Signs `target` on `page_index` with a placeholder digest using `signer` and writes
/// PAdES `/SubFilter`, `/Name`, `/Reason`, and `/Location`. Returns the widget object number.
pub fn signField(ed: Edit, page_index: usize, target: SignTarget, signer: *mc.pdf_pkcs7_signer, opts: SignOptions, holder: [:0]const u8, shown: [:0]const u8) Error!i32 {
    const page = try ed.loadPage(ed.pdf, page_index);
    defer ed.dropPage(page);
    const created = switch (target) {
        .field => null,
        .rect => |rect| try addSignatureField(ed, page, mupdf.fzRect(rect), opts.lock_fields),
        .invisible => try addSignatureField(ed, page, .{ .x0 = 0, .y0 = 0, .x1 = 0, .y1 = 0 }, opts.lock_fields),
    };
    defer if (created) |a| mc.pdf_drop_annot(ed.fz, a);
    const annot = created orelse try ed.findAnnot(page, target.field);
    const obj = mc.pdf_annot_obj(ed.fz, annot);
    if (try ed.call(.pdf_signature_is_signed, .{ ed.pdf, obj }) != 0) return ed.fail("The field is signed already");

    const rect = try ed.call(.pdf_annot_rect, .{annot});
    const appearance = if (mc.fz_is_empty_rect(rect) != 0) null else try signatureAppearance(ed.fz, rect, opts, shown);
    defer mc.fz_drop_display_list(ed.fz, appearance);
    if (appearance) |list| {
        const turn = mc.fz_rotate(@floatFromInt(try mupdf.widgetTurn(ed.fz, annot)));
        try ed.call(.pdf_set_annot_appearance_from_display_list, .{ annot, "N", null, turn, list });
    }
    try ed.call(.pdf_sign_signature_with_appearance, .{ annot, signer, ed.now, null });
    // Prevent MuPDF from opening a second increment for /SubFilter and save-time date updates.
    ed.pdf.disallow_new_increments = 1;
    errdefer ed.pdf.disallow_new_increments = 0;

    const v = try mupdf.get(ed.fz, obj, "V") orelse return ed.fail("The signature has no value");
    try ed.call(.pdf_dict_put_name, .{ v, name("SubFilter"), "ETSI.CAdES.detached" });
    if (holder.len > 0) try ed.call(.pdf_dict_put_text_string, .{ v, name("Name"), holder.ptr });
    if (opts.reason) |r| if (r.len > 0) try ed.call(.pdf_dict_put_text_string, .{ v, name("Reason"), r.ptr });
    if (opts.location) |l| if (l.len > 0) try ed.call(.pdf_dict_put_text_string, .{ v, name("Location"), l.ptr });
    return ed.objNum(annot);
}

fn signatureAppearance(fz: *mc.fz_context, rect: Rect, opts: SignOptions, shown: [:0]const u8) mupdf.Error!*mc.fz_display_list {
    const image = if (opts.image_path) |p| try signatureImage(fz, p, opts.ink) else null;
    defer if (image) |i| mc.fz_drop_image(fz, i);
    return appearanceWith(fz, rect, image, opts, shown);
}

/// Loads a handwritten signature image from `path` and applies optional `ink` tint. Caller drops.
pub fn signatureImage(fz: *mc.fz_context, path: [:0]const u8, ink: ?[3]u8) mupdf.Error!*mc.fz_image {
    return Edit.inInk(fz, (try mupdf.call(fz, .fz_new_image_from_file, .{path.ptr})).?, ink);
}

/// Builds a signed signature appearance display list inside `rect`. Caller drops.
pub fn appearanceWith(fz: *mc.fz_context, rect: Rect, image: ?*mc.fz_image, opts: SignOptions, shown: [:0]const u8) mupdf.Error!*mc.fz_display_list {
    return (try mupdf.call(fz, .pdf_signature_appearance_signed, .{
        rect,
        @as(mc.fz_text_language, mc.FZ_LANG_UNSET),
        image,
        if (image == null and opts.show_name) shown.ptr else null,
        if (opts.text) |t| t.ptr else null,
        @as(c_int, 0),
    })) orelse error.MuPdf;
}

/// Creates a new signature widget dictionary in `rect`. Built directly because
/// `pdf_create_signature_widget` unconditionally locks all fields and leaks a deleted widget on error.
pub fn addSignatureField(ed: Edit, page: *Page, rect: Rect, lock: bool) Error!*Annot {
    const annot: *Annot = (try ed.call(.pdf_create_annot, .{ page, mc.PDF_ANNOT_WIDGET })).?;
    errdefer mc.pdf_drop_annot(ed.fz, annot);
    const obj = mc.pdf_annot_obj(ed.fz, annot);
    var buf: [128:0]u8 = @splat(0);
    try ed.call(.pdf_dict_put_text_string, .{ obj, name("T"), (try FormEdit.newFieldName(ed, "Signature", obj, &buf)).ptr });
    try ed.call(.pdf_array_push, .{ try FormEdit.formFields(ed), obj });
    try ed.call(.pdf_set_annot_rect, .{ annot, rect });
    try ed.call(.pdf_dict_put, .{ obj, name("FT"), name("Sig") });
    try ed.call(.pdf_dict_put_int, .{ obj, name("F"), @as(i64, mc.PDF_ANNOT_IS_PRINT) });
    try ed.call(.pdf_dict_put_text_string, .{ obj, name("DA"), "/Helv 0 Tf 0 g" });
    try mupdf.turnWithPage(ed.fz, page, obj);
    if (lock) {
        const l = (try ed.call(.pdf_dict_put_dict, .{ obj, name("Lock"), @as(c_int, 1) })).?;
        try ed.call(.pdf_dict_put, .{ l, name("Action"), name("All") });
    }
    return annot;
}

// ---- Document-level & standalone signing workflows ----

/// Three-stage signing transaction for UIs splitting document-thread save and worker-thread signing.
pub const PendingSignature = struct {
    work: Files.Beside,
    result: SignResult,

    /// Saves `doc` with a signature placeholder to a sibling temp file. Must run on the document thread.
    pub fn save(doc: *Document, page_index: usize, target: SignTarget, cert: signing.Certificate, signer: signing.Prepared, opts: SignOptions, dest_path_z: [:0]const u8) SignError!PendingSignature {
        const work = Files.Beside.init(doc.io, dest_path_z) catch return error.SaveFailed;
        errdefer work.abandon(doc.io);
        return .{ .work = work, .result = try signPrepared(doc, page_index, target, cert, signer, opts, work.path()) };
    }

    /// Computes the CMS signature (and optional timestamp) and writes it into the temp file's slot.
    /// Safe to run off the UI thread.
    pub fn complete(self: *PendingSignature, allocator: Allocator, online: signing.Online, signer: signing.Prepared, url: ?[:0]const u8) SignError!void {
        self.result.timestamp_failed = try completeSignatureFile(allocator, online, self.work.path(), self.result.slot, signer, url);
    }

    /// Atomically moves the signed temp file to `dest_path_z`, unless `stop` was triggered first.
    pub fn commit(self: *const PendingSignature, io: Io, dest_path_z: [:0]const u8, stop: ?*signing.Stop) SignError!void {
        errdefer self.abandon(io);
        if (stop) |s| if (!s.hold()) return error.SignFailed;
        defer if (stop) |s| s.release();
        self.work.commit(io, dest_path_z) catch return error.SaveFailed;
    }

    /// Deletes the uncommitted sibling temp file.
    pub fn abandon(self: *const PendingSignature, io: Io) void {
        self.work.abandon(io);
    }
};

/// Prepares a MuPDF signer for `cert`, querying issuers online for revocation status.
/// Caller releases with `signing.releaseSigner`.
pub fn prepareSigner(io: Io, cert: signing.Certificate) SignError!signing.Prepared {
    return cert.signer(.{ .online = .{ .io = io } }) catch |e| signerError(e);
}

fn signerError(e: signing.SignerError) SignError {
    return switch (e) {
        error.Revoked => error.Revoked,
        else => keepOom(e, error.SignFailed),
    };
}

fn keepOom(e: anyerror, other: SignError) SignError {
    return if (e == error.OutOfMemory) error.OutOfMemory else other;
}

/// Signs `target` on `page_index` with `cert` and writes the signed PDF to `dest_path_z`.
pub fn signWithCertificate(doc: *Document, page_index: usize, target: SignTarget, cert: signing.Certificate, opts: SignOptions, dest_path_z: [:0]const u8) SignError!SignResult {
    const signer = try prepareSigner(doc.io, cert);
    defer signing.releaseSigner(signer);
    return signWithSigner(doc, page_index, target, cert, signer, opts, dest_path_z);
}

/// Signs `doc` using a pre-prepared `signer` via save-placeholder, complete, and atomic commit.
fn signWithSigner(doc: *Document, page_index: usize, target: SignTarget, cert: signing.Certificate, signer: signing.Prepared, opts: SignOptions, dest_path_z: [:0]const u8) SignError!SignResult {
    var pending: PendingSignature = try .save(doc, page_index, target, cert, signer, opts, dest_path_z);
    pending.complete(doc.allocator, .{ .io = doc.io }, signer, opts.timestamp_url) catch |e| {
        pending.abandon(doc.io);
        return e;
    };
    try pending.commit(doc.io, dest_path_z, opts.stop);
    return pending.result;
}

/// Inserts a placeholder signature field into `doc`, saves to `dest_path_z`, and returns its byte slot.
pub fn signPrepared(doc: *Document, page_index: usize, target: SignTarget, cert: signing.Certificate, signer: signing.Prepared, opts: SignOptions, dest_path_z: [:0]const u8) SignError!SignResult {
    if (opts.once and signedBy(doc, cert) != null) return error.SignedAlready;
    const incremental = doc.canSaveIncrementally();
    if (!incremental and (doc.read(doc.root_ctx, Read.isSigned, .{}) catch return error.SignFailed)) return error.WouldBreakSignatures;
    const info = cert.info(doc.allocator) catch |e| return keepOom(e, error.SignFailed);
    defer info.deinit(doc.allocator);

    if (target == .rect and !(target.rect.x1 > target.rect.x0 and target.rect.y1 > target.rect.y0)) return error.SignFailed;
    const obj = try doc.editStep("Sign", false, error.SignFailed, signField, .{ page_index, target, signer, opts, info.name, info.display_name });
    if (opts.lock_fields) doc.editedAll() else doc.edited(page_index);
    defer {
        doc.doc.lock(doc.io);
        defer doc.doc.unlock(doc.io);
        if (doc.needPdf()) |pdf| pdf.disallow_new_increments = 0 else |_| {}
    }
    doc.save(dest_path_z, incremental) catch |e| return keepOom(e, error.SaveFailed);
    const slot = (doc.read(doc.root_ctx, Read.signatureSlot, .{obj}) catch |e| return keepOom(e, error.SignFailed)) orelse return error.SignFailed;
    return .{ .obj = obj, .slot = slot, .timestamp_failed = false, .revocation_failed = signing.revocationFailed(signer) };
}

/// Computes the detached CMS signature over `slot`'s byte ranges in `path_z` and writes the
/// hex-encoded DER into the placeholder. Returns true if the requested timestamp failed.
pub fn completeSignatureFile(allocator: Allocator, online: signing.Online, path_z: [:0]const u8, slot: SignatureSlot, signer: signing.Prepared, url: ?[:0]const u8) SignError!bool {
    const io = online.io;
    if (slot.end < slot.start + 2 or slot.tail_end < slot.end) return error.SignFailed;
    const file = Io.Dir.openFileAbsolute(io, path_z, .{ .mode = .read_write }) catch return error.SaveFailed;
    defer file.close(io);

    const Covered = struct {
        io: Io,
        file: Io.File,
        ranges: [2][2]u64,
        i: usize = 0,

        pub fn next(self: *@This(), buf: []u8) !usize {
            while (self.i < self.ranges.len) {
                const r = &self.ranges[self.i];
                if (r[0] == r[1]) {
                    self.i += 1;
                    continue;
                }
                const want: usize = @intCast(@min(buf.len, r[1] - r[0]));
                const n = try self.file.readPositionalAll(self.io, buf[0..want], r[0]);
                if (n == 0) return error.EndOfStream;
                r[0] += n;
                return n;
            }
            return 0;
        }
    };
    var covered: Covered = .{ .io = io, .file = file, .ranges = .{ .{ 0, slot.start }, .{ slot.end, slot.tail_end } } };
    const signed = signing.signLater(allocator, signer, online, url, &covered) catch |e| return keepOom(e, error.SignFailed);
    defer allocator.free(signed.der);

    if (signed.der.len * 2 > slot.end - slot.start - 2) return error.SignFailed;
    const hex = try std.fmt.allocPrint(allocator, "{x}", .{signed.der});
    defer allocator.free(hex);
    var marks: [2]u8 = undefined;
    if ((file.readPositionalAll(io, marks[0..1], slot.start) catch return error.SaveFailed) != 1 or
        (file.readPositionalAll(io, marks[1..2], slot.end - 1) catch return error.SaveFailed) != 1 or
        marks[0] != '<' or marks[1] != '>') return error.SignFailed;
    file.writePositionalAll(io, hex, slot.start + 1) catch return error.SaveFailed;
    file.sync(io) catch return error.SaveFailed;
    return signed.timestamp_failed;
}

/// Opens `src_path_z`, adds an invisible signature using `signer`, and writes to `dest_path_z`.
pub fn signFile(
    allocator: Allocator,
    io: Io,
    src_path_z: [:0]const u8,
    dest_path_z: [:0]const u8,
    password_z: ?[:0]const u8,
    cert: signing.Certificate,
    signer: signing.Prepared,
    opts: SignOptions,
) !SignResult {
    var err_buf: [256]u8 = @splat(0);
    const doc = try Document.open(allocator, io, src_path_z, password_z, &err_buf);
    defer doc.deinit();
    if (!doc.isPdf()) return error.NotPdf;
    return signWithSigner(doc, 0, .invisible, cert, signer, opts, dest_path_z);
}

/// Checks if `doc` contains a signature naming `cert`; returns the latest date if so.
pub fn signedBy(doc: *Document, cert: signing.Certificate) ?SignedBefore {
    return doc.read(doc.root_ctx, Read.signedBy, .{cert}) catch null;
}

/// Checks if the PDF at `path_z` contains a signature naming `cert`.
pub fn signedByFile(allocator: Allocator, io: Io, path_z: [:0]const u8, password_z: ?[:0]const u8, cert: signing.Certificate) Document.OpenError!?SignedBefore {
    _ = allocator;
    const ctx = mupdf.Ctx.init(io, 0) orelse return error.ContextInitFailed;
    defer ctx.deinit();
    const fz = mupdf.context(ctx);
    const pdf = (mupdf.call(fz, .pdf_open_document, .{path_z.ptr}) catch return error.OpenFailed) orelse return error.OpenFailed;
    defer mc.pdf_drop_document(fz, pdf);
    const r = try authPdf(fz, pdf, password_z);
    return r.signedBy(cert) catch null;
}

/// Truncates `src` back to the exact byte revision preceding its latest removable signature
/// and writes it to `dest`.
pub fn removeLatestSignature(allocator: Allocator, io: Io, src: Files.Source, dest: Files.Dest) RemoveSignatureError!void {
    const bytes = switch (src.from) {
        .bytes => |b| b,
        .path => |p| Io.Dir.cwd().readFileAlloc(io, p, allocator, .unlimited) catch |e| return switch (e) {
            error.OutOfMemory => error.OutOfMemory,
            else => error.OpenFailed,
        },
    };
    defer if (src.from == .path) allocator.free(bytes);
    const trimmed = bytes[0..try beforeLatestSignature(io, bytes, src.password)];
    switch (dest) {
        .bytes => |out| out.* = try std.heap.c_allocator.dupe(u8, trimmed),
        .path => |p| {
            const work = Files.Beside.init(io, p) catch return error.SaveFailed;
            errdefer work.abandon(io);
            Io.Dir.cwd().writeFile(io, .{ .sub_path = work.path(), .data = trimmed }) catch return error.SaveFailed;
            work.commit(io, p) catch return error.SaveFailed;
        },
    }
}

fn authPdf(fz: *mc.fz_context, pdf: *mc.pdf_document, password_z: ?[:0]const u8) Document.OpenError!Read {
    if ((mupdf.call(fz, .pdf_needs_password, .{pdf}) catch return error.OpenFailed) != 0) {
        const ok = if (Files.cPassword(password_z)) |p|
            (mupdf.call(fz, .pdf_authenticate_password, .{ pdf, p }) catch return error.OpenFailed) != 0
        else
            false;
        if (!ok) return error.NeedsPassword;
    }
    return .{ .fz = fz, .doc = &pdf.super, .pdf = pdf };
}

fn beforeLatestSignature(io: Io, bytes: []const u8, password_z: ?[:0]const u8) RemoveSignatureError!usize {
    const ctx = mupdf.Ctx.init(io, 0) orelse return error.ContextInitFailed;
    defer ctx.deinit();
    const fz = mupdf.context(ctx);

    const latest = blk: {
        const stm = (mupdf.call(fz, .fz_open_memory, .{ bytes.ptr, bytes.len }) catch return error.OpenFailed) orelse return error.OpenFailed;
        defer mc.fz_drop_stream(fz, stm);
        const pdf = (mupdf.call(fz, .pdf_open_document_with_stream, .{stm}) catch return error.OpenFailed) orelse return error.OpenFailed;
        defer mc.pdf_drop_document(fz, pdf);
        const r = try authPdf(fz, pdf, password_z);
        break :blk (r.removableSignature() catch return error.NotRemovable) orelse return error.NotRemovable;
    };

    return versionBefore(fz, bytes[0..@min(latest.start, bytes.len)], password_z, latest.prior) orelse error.NoVersionBefore;
}

fn versionBefore(fz: *mc.fz_context, head: []const u8, password_z: ?[:0]const u8, signed: usize) ?usize {
    const marker = "%%EOF";
    var tries: usize = 0;
    var before = head.len;
    while (tries < 8) : (tries += 1) {
        const at = std.mem.findLast(u8, head[0..before], marker) orelse return null;
        before = at;
        var end = at + marker.len;
        if (end < head.len and head[end] == '\r') end += 1;
        if (end < head.len and head[end] == '\n') end += 1;
        if (opensWith(fz, head[0..end], password_z, signed)) return end;
    }
    return null;
}

fn opensWith(fz: *mc.fz_context, bytes: []const u8, password_z: ?[:0]const u8, signed: usize) bool {
    const stm = (mupdf.call(fz, .fz_open_memory, .{ bytes.ptr, bytes.len }) catch return false) orelse return false;
    defer mc.fz_drop_stream(fz, stm);
    const pdf = (mupdf.call(fz, .pdf_open_document_with_stream, .{stm}) catch return false) orelse return false;
    defer mc.pdf_drop_document(fz, pdf);
    const r = authPdf(fz, pdf, password_z) catch return false;
    const count = r.signedCount() catch return false;
    return count == signed and !r.wasRepaired();
}

/// Reads signed signature fields from `doc`; passes `checking` to verify cryptographically when non-null.
pub fn readSignatures(doc: *Document, allocator: Allocator, checking: ?signing.CheckOptions) ![]Signature {
    return doc.read(doc.root_ctx, Read.signatures, .{ allocator, checking }) catch |e| switch (e) {
        error.OutOfMemory => e,
        error.MuPdf => doc.fail(error.SignaturesFailed),
    };
}

/// Opens `path_z` independently and checks all signatures (optionally querying issuers online).
pub fn checkSignaturesOf(allocator: Allocator, io: Io, path_z: [:0]const u8, password_z: ?[:0]const u8, checking: signing.CheckOptions) ![]Signature {
    var err_buf: [256]u8 = @splat(0);
    const doc = try Document.open(allocator, io, path_z, password_z, &err_buf);
    defer doc.deinit();
    return readSignatures(doc, allocator, checking);
}

/// Frees a slice of `Signature` values returned by `signatures` / `listSignatures` / `checkedSignaturesOf`.
pub fn freeSignatures(allocator: Allocator, items: []const Signature) void {
    for (items) |s| s.deinit(allocator);
    allocator.free(items);
}
