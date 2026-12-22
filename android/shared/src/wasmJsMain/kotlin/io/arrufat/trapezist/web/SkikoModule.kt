@file:OptIn(ExperimentalWasmJsInterop::class)
@file:JsModule("./skiko.mjs")

package io.arrufat.trapezist.web

import kotlin.js.Promise

/** Skiko Emscripten module promise (`HEAPU8` exposes Skia linear memory for zero-intermediate pixel copies). */
internal external val awaitSkiko: Promise<JsAny>
