#include <mupdf/fitz.h>
#include <mupdf/pdf.h>

#include "mupdf_shim.h"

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
