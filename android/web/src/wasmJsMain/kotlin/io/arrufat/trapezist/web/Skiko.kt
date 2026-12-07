@file:JsModule("./skiko.mjs")
@file:OptIn(ExperimentalWasmJsInterop::class)

package io.arrufat.trapezist.web

import kotlin.js.Promise

/** Skiko's Emscripten module, once loaded: HEAPU8 is its memory */
internal external val awaitSkiko: Promise<JsAny>
