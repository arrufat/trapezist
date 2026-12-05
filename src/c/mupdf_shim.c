/* For recursive mutexes, outside strict C11 */
#define _XOPEN_SOURCE 700

#include <mupdf/fitz.h>
#include <mupdf/pdf.h>

#include "mupdf_shim.h"

#include <math.h>
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

typedef struct TpzLocks {
    pthread_mutex_t mutexes[FZ_LOCK_MAX];
    fz_locks_context fz_locks;
} TpzLocks;

struct TpzDoc {
    fz_document *doc;
    pthread_mutex_t doc_mutex;
};


static void lock_mutex(void *user, int lock) {
    TpzLocks *locks = (TpzLocks *)user;
    pthread_mutex_lock(&locks->mutexes[lock]);
}

static void unlock_mutex(void *user, int lock) {
    TpzLocks *locks = (TpzLocks *)user;
    pthread_mutex_unlock(&locks->mutexes[lock]);
}

static void noop_log_cb(void *user, const char *message) {
    (void)user;
    (void)message;
}

int tpz_fail(fz_context *fz, const char *msg) {
    fz_try(fz) fz_throw(fz, FZ_ERROR_ARGUMENT, "%s", msg);
    fz_catch(fz) {}
    return -1;
}

TpzContext *tpz_context_new(size_t max_store_bytes) {
    TpzContext *ctx = (TpzContext *)calloc(1, sizeof(TpzContext));
    if (!ctx) return NULL;

    TpzLocks *locks = (TpzLocks *)calloc(1, sizeof(TpzLocks));
    if (!locks) {
        free(ctx);
        return NULL;
    }

    for (int i = 0; i < FZ_LOCK_MAX; i++) {
        pthread_mutex_init(&locks->mutexes[i], NULL);
    }
    locks->fz_locks.user = locks;
    locks->fz_locks.lock = lock_mutex;
    locks->fz_locks.unlock = unlock_mutex;

    size_t store = max_store_bytes > 0 ? max_store_bytes : (size_t)FZ_STORE_DEFAULT;
    ctx->fz = fz_new_context(NULL, &locks->fz_locks, store);
    if (!ctx->fz) {
        for (int i = 0; i < FZ_LOCK_MAX; i++) {
            pthread_mutex_destroy(&locks->mutexes[i]);
        }
        free(locks);
        free(ctx);
        return NULL;
    }

    ctx->locks = locks;
    fz_set_warning_callback(ctx->fz, noop_log_cb, NULL);
    fz_set_error_callback(ctx->fz, noop_log_cb, NULL);

    fz_try(ctx->fz) {
        fz_register_document_handlers(ctx->fz);
    } fz_catch(ctx->fz) {
        tpz_context_free(ctx);
        return NULL;
    }

    return ctx;
}

TpzContext *tpz_context_clone(TpzContext *root) {
    if (!root || !root->fz) return NULL;
    TpzContext *clone = (TpzContext *)calloc(1, sizeof(TpzContext));
    if (!clone) return NULL;

    clone->fz = fz_clone_context(root->fz);
    if (!clone->fz) {
        free(clone);
        return NULL;
    }
    clone->locks = NULL; /* Borrowed from root */
    fz_set_warning_callback(clone->fz, noop_log_cb, NULL);
    fz_set_error_callback(clone->fz, noop_log_cb, NULL);
    return clone;
}

void tpz_context_free(TpzContext *ctx) {
    if (!ctx) return;
    if (ctx->fz) {
        fz_drop_context(ctx->fz);
    }
    if (ctx->locks) {
        for (int i = 0; i < FZ_LOCK_MAX; i++) {
            pthread_mutex_destroy(&ctx->locks->mutexes[i]);
        }
        free(ctx->locks);
    }
    free(ctx);
}

pdf_document *tpz_doc_pdf(TpzContext *ctx, TpzDoc *doc) {
    return pdf_specifics(ctx->fz, doc->doc);
}

fz_document *tpz_doc_fz(TpzDoc *doc) {
    return doc->doc;
}

/* ---- Document ---- */

TpzDoc *tpz_doc_open(
    TpzContext *ctx,
    const char *path,
    const char *password,
    float em,
    int document_css,
    const char *user_css,
    TpzDocInfo *out_info
) {
    *out_info = (TpzDocInfo){ 0 };
    fz_document *fz_doc = NULL;

    fz_var(fz_doc);
    fz_try(ctx->fz) {
        /* Read when the document is laid out; the context is this document's alone */
        fz_set_use_document_css(ctx->fz, document_css);
        if (user_css) fz_set_user_css(ctx->fz, user_css);
        fz_doc = fz_open_document(ctx->fz, path);
        if (fz_needs_password(ctx->fz, fz_doc) && !(password && fz_authenticate_password(ctx->fz, fz_doc, password))) {
            out_info->needs_password = 1;
            fz_throw(ctx->fz, FZ_ERROR_ARGUMENT, password ? "Incorrect password" : "Document is password-protected");
        }
        if (em > 0 && fz_is_document_reflowable(ctx->fz, fz_doc))
            fz_layout_document(ctx->fz, fz_doc, FZ_DEFAULT_LAYOUT_W, FZ_DEFAULT_LAYOUT_H, em);
        out_info->page_count = fz_count_pages(ctx->fz, fz_doc);
        out_info->is_pdf = pdf_specifics(ctx->fz, fz_doc) != NULL;
        out_info->is_reflowable = fz_is_document_reflowable(ctx->fz, fz_doc);
    } fz_catch(ctx->fz) {
        fz_drop_document(ctx->fz, fz_doc);
        return NULL;
    }

    TpzDoc *doc = (TpzDoc *)calloc(1, sizeof(TpzDoc));
    if (!doc) {
        fz_drop_document(ctx->fz, fz_doc);
        tpz_fail(ctx->fz, "out of memory");
        return NULL;
    }
    doc->doc = fz_doc;
    /* Recursive, as calls in an undo step take it again */
    pthread_mutexattr_t attr;
    pthread_mutexattr_init(&attr);
    pthread_mutexattr_settype(&attr, PTHREAD_MUTEX_RECURSIVE);
    pthread_mutex_init(&doc->doc_mutex, &attr);
    pthread_mutexattr_destroy(&attr);
    return doc;
}

void tpz_doc_close(TpzContext *ctx, TpzDoc *doc) {
    fz_drop_document(ctx->fz, doc->doc);
    pthread_mutex_destroy(&doc->doc_mutex);
    free(doc);
}

/* ---- Structured text: search, selection, images ---- */



/* ---- Undo steps ---- */

void tpz_doc_lock(TpzDoc *doc) {
    pthread_mutex_lock(&doc->doc_mutex);
}

void tpz_doc_unlock(TpzDoc *doc) {
    pthread_mutex_unlock(&doc->doc_mutex);
}


/* ---- Text measurement ---- */

/* ---- MuPDF calls that may throw, made from Zig ---- */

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
