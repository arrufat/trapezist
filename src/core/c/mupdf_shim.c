#include <mupdf/fitz.h>
#include <mupdf/pdf.h>

#include "mupdf_shim.h"

#ifdef _WIN32
#include <windows.h>
#include <fcntl.h>
#include <io.h>
#endif

static fz_document *open_document_sharing_delete(fz_context *fz, const char *filename);

int tpz_fail(fz_context *fz, const char *msg) {
    fz_try(fz) fz_throw(fz, FZ_ERROR_ARGUMENT, "%s", msg);
    fz_catch(fz) {}
    return -1;
}

#define TPZ_DEFINE_DO(f, params, args) \
    int tpz_##f params { \
        fz_try(fz) f args; \
        fz_catch(fz) return -1; \
        return 0; \
    }
#define TPZ_DEFINE_GET(T, f, params, args) \
    int tpz_##f(TPZ_ARGS params, T *out) { \
        fz_try(fz) *out = f args; \
        fz_catch(fz) return -1; \
        return 0; \
    }
TPZ_CALLS(TPZ_DEFINE_DO, TPZ_DEFINE_GET)

typedef struct {
    fz_device super;
    fz_rect area;
    tpz_glyph *out;
    int max, count;
} glyph_device;

static void collect_glyphs(fz_context *fz, fz_device *dev, const fz_text *text, fz_matrix ctm) {
    glyph_device *g = (glyph_device *)dev;
    for (const fz_text_span *span = text->head; span; span = span->next)
        for (int i = 0; i < span->len && g->count < g->max; i++) {
            fz_point p = fz_transform_point_xy(span->items[i].x, span->items[i].y, ctm);
            if (!fz_is_point_inside_rect(p, g->area)) continue;
            g->out[g->count++] = (tpz_glyph){ span->font, span->items[i].gid, span->items[i].ucs, p };
        }
}

static void glyphs_fill_text(fz_context *fz, fz_device *dev, const fz_text *text, fz_matrix ctm, fz_colorspace *cs, const float *color, float alpha, fz_color_params params) {
    collect_glyphs(fz, dev, text, ctm);
}

static void glyphs_stroke_text(fz_context *fz, fz_device *dev, const fz_text *text, const fz_stroke_state *stroke, fz_matrix ctm, fz_colorspace *cs, const float *color, float alpha, fz_color_params params) {
    collect_glyphs(fz, dev, text, ctm);
}

static void glyphs_clip_text(fz_context *fz, fz_device *dev, const fz_text *text, fz_matrix ctm, fz_rect scissor) {
    collect_glyphs(fz, dev, text, ctm);
}

static void glyphs_clip_stroke_text(fz_context *fz, fz_device *dev, const fz_text *text, const fz_stroke_state *stroke, fz_matrix ctm, fz_rect scissor) {
    collect_glyphs(fz, dev, text, ctm);
}

fz_buffer *tpz_font_buffer(fz_font *font) {
    return font->buffer;
}

const char *tpz_font_family(fz_font *font) {
    return font->family;
}

void tpz_image_size(fz_image *image, int *w, int *h) {
    *w = image->w;
    *h = image->h;
}

tpz_text_span tpz_text_span_info(const fz_text_span *span) {
    return (tpz_text_span){ span->trm, span->items, span->len, span->next };
}

int tpz_glyphs_in(fz_context *fz, fz_display_list *dl, fz_rect area, tpz_glyph *out, int max, int *count) {
    glyph_device *dev = NULL;
    *count = 0;
    fz_var(dev);
    fz_try(fz) {
        dev = (glyph_device *)fz_new_device_of_size(fz, sizeof(glyph_device));
        dev->super.fill_text = glyphs_fill_text;
        dev->super.stroke_text = glyphs_stroke_text;
        dev->super.clip_text = glyphs_clip_text;
        dev->super.clip_stroke_text = glyphs_clip_stroke_text;
        dev->super.ignore_text = collect_glyphs;
        dev->area = area;
        dev->out = out;
        dev->max = max;
        fz_run_display_list(fz, dl, &dev->super, fz_identity, fz_infinite_rect, NULL);
        fz_close_device(fz, &dev->super);
        *count = dev->count;
    }
    fz_always(fz) if (dev) fz_drop_device(fz, &dev->super);
    fz_catch(fz) return -1;
    return 0;
}

#ifdef _WIN32
/* MuPDF's own file streams come from _wfopen, which doesn't share delete access: then a
 * file a document reads can't be replaced, as saving does. These share it, so that, as
 * on other systems, the document reads on from the file it opened. */
typedef struct {
    FILE *file;
    unsigned char buffer[4096];
} shared_file;

static int next_shared_file(fz_context *fz, fz_stream *stm, size_t max) {
    shared_file *state = stm->state;
    size_t n = fread(state->buffer, 1, sizeof state->buffer, state->file);
    (void)max;
    if (n < sizeof state->buffer && ferror(state->file))
        fz_throw(fz, FZ_ERROR_SYSTEM, "read error");
    stm->rp = state->buffer;
    stm->wp = state->buffer + n;
    stm->pos += (int64_t)n;
    if (n == 0)
        return EOF;
    return *stm->rp++;
}

static void seek_shared_file(fz_context *fz, fz_stream *stm, int64_t offset, int whence) {
    shared_file *state = stm->state;
    if (_fseeki64(state->file, offset, whence) != 0)
        fz_throw(fz, FZ_ERROR_SYSTEM, "cannot seek");
    stm->pos = _ftelli64(state->file);
    stm->rp = state->buffer;
    stm->wp = state->buffer;
}

static void drop_shared_file(fz_context *fz, void *state_) {
    shared_file *state = state_;
    fclose(state->file);
    fz_free(fz, state);
}

static fz_stream *open_file_sharing_delete(fz_context *fz, const char *filename) {
    wchar_t *wname = fz_wchar_from_utf8(fz, filename);
    HANDLE handle = CreateFileW(wname, GENERIC_READ, FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE, NULL, OPEN_EXISTING, FILE_ATTRIBUTE_NORMAL, NULL);
    fz_free(fz, wname);
    if (handle == INVALID_HANDLE_VALUE)
        fz_throw(fz, FZ_ERROR_SYSTEM, "cannot open file '%s'", filename);
    int fd = _open_osfhandle((intptr_t)handle, _O_RDONLY | _O_BINARY);
    if (fd < 0) {
        CloseHandle(handle);
        fz_throw(fz, FZ_ERROR_SYSTEM, "cannot open file '%s'", filename);
    }
    FILE *file = _fdopen(fd, "rb");
    if (file == NULL) {
        _close(fd);
        fz_throw(fz, FZ_ERROR_SYSTEM, "cannot open file '%s'", filename);
    }
    shared_file *state = NULL;
    fz_try(fz) state = fz_malloc_struct(fz, shared_file);
    fz_catch(fz) {
        fclose(file);
        fz_rethrow(fz);
    }
    state->file = file;
    /* Drops the state if it fails */
    fz_stream *stm = fz_new_stream(fz, state, next_shared_file, drop_shared_file);
    stm->seek = seek_shared_file;
    return stm;
}
#endif

/* As fz_open_document, but on Windows the file may be replaced while the document is open */
static fz_document *open_document_sharing_delete(fz_context *fz, const char *filename) {
#ifdef _WIN32
    if (filename != NULL && !fz_is_directory(fz, filename)) {
        char dirname[PATH_MAX];
        fz_stream *file = open_file_sharing_delete(fz, filename);
        fz_archive *dir = NULL;
        fz_document *doc = NULL;
        fz_var(dir);
        fz_var(doc);
        fz_try(fz) {
            /* For formats that read files beside them, as fz_open_document gives them */
            fz_dirname(dirname, filename, sizeof dirname);
            dir = fz_open_directory(fz, dirname);
            doc = fz_open_document_with_stream_and_dir(fz, filename, file, dir);
        }
        fz_always(fz) {
            fz_drop_archive(fz, dir);
            fz_drop_stream(fz, file);
        }
        fz_catch(fz) fz_rethrow(fz);
        return doc;
    }
#endif
    return fz_open_document(fz, filename);
}
