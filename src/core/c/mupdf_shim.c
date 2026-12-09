#include <mupdf/fitz.h>
#include <mupdf/pdf.h>

#include "mupdf_shim.h"

int tpz_fail(fz_context *fz, const char *msg) {
    fz_try(fz) fz_throw(fz, FZ_ERROR_ARGUMENT, "%s", msg);
    fz_catch(fz) {}
    return -1;
}

void tpz_forget_added_resources(fz_context *fz, pdf_document *doc) {
    /* Frees the tables but leaves the pointers; the next addition makes new ones */
    pdf_drop_resource_tables(fz, doc);
    doc->resources.fonts = NULL;
    doc->resources.colorspaces = NULL;
    doc->resources.images = NULL;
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
