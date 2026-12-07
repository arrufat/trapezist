/* What libtrapezist needs on wasm32-wasi beyond Zig's wasi-libc */

#include <stdlib.h>

/* The exception tag longjmp throws, which wasi-libc's setjmp runtime uses but, in the
 * version Zig ships, doesn't define */
__asm__(".globl __c_longjmp\n"
        ".tagtype __c_longjmp i32\n"
        "__c_longjmp:\n");

/* For the JS side to pass strings and buffers in */
__attribute__((export_name("malloc"))) void *tpz_wasm_malloc(size_t size) { return malloc(size); }
__attribute__((export_name("free"))) void tpz_wasm_free(void *p) { free(p); }
