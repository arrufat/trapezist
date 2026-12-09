/* Included before each of MuPDF's sources on wasm32-wasi, by deps/mupdf/build.zig */

#include <errno.h>

/* wasi-libc has no mkstemp; MuPDF calls it only for temporary files, which a browser
 * doesn't have */
static inline int mkstemp(char *template_) {
    (void)template_;
    errno = ENOTSUP;
    return -1;
}
