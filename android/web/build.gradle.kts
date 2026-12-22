import org.jetbrains.kotlin.gradle.ExperimentalWasmDsl
import org.jetbrains.kotlin.gradle.tasks.IncrementalSyncTask

plugins {
    alias(libs.plugins.kotlin.multiplatform)
    alias(libs.plugins.kotlin.compose)
    alias(libs.plugins.compose.multiplatform)
}

/** The repository, where build.zig is */
val trapezistRoot: File = rootDir.parentFile

@Suppress("UNCHECKED_CAST")
val appVersion = rootProject.extra["appVersion"] as Provider<String>

/**
 * trapezist.wasm and web/'s worker bridge, from `zig build web`, served beside the page
 * in web/ and loaded at run time rather than bundled: the bridge finds its worker and
 * module by its own address
 */
val bridge = tasks.register<Exec>("zigWeb") {
    val out = layout.buildDirectory.dir("generated/bridge")
    inputs.dir(trapezistRoot.resolve("src"))
    inputs.dir(trapezistRoot.resolve("web"))
    inputs.file(trapezistRoot.resolve("build.zig"))
    inputs.file(trapezistRoot.resolve("build.zig.zon"))
    inputs.dir(trapezistRoot.resolve("deps"))
    inputs.property("version", appVersion)
    outputs.dir(out)
    workingDir = trapezistRoot
    executable = "zig"
    argumentProviders.add {
        listOf(
            "build",
            "web",
            "-Dtarget=wasm32-wasi",
            "-Doptimize=ReleaseSmall",
            "-Dversion-string=${appVersion.get()}",
            "--prefix",
            out.get().asFile.path,
        )
    }
}

/** The app icon, served beside the page. */
val webIcon = tasks.register<Sync>("copyWebIcon") {
    from(trapezistRoot.resolve("site")) { include("icon.svg") }
    into(layout.buildDirectory.dir("generated/webIcon"))
}

// The browser app: the shared reader, Compose drawn on a canvas, over the bridge
kotlin {
    @OptIn(ExperimentalWasmDsl::class)
    wasmJs {
        browser()
        binaries.executable()
    }

    sourceSets {
        wasmJsMain {
            resources.srcDir(bridge.map { it.outputs.files.singleFile })
            resources.srcDir(webIcon)
            dependencies {
                implementation(project(":shared"))
                implementation(libs.compose.runtime)
                implementation(libs.compose.ui)
                implementation(libs.jetbrains.lifecycle.viewmodel.savedstate)
            }
        }
    }
}

// Both binaries sync into the one folder webpack bundles; empty it first so switching
// between development and production doesn't leave stale files behind.
listOf("Development", "Production").forEach { binary ->
    val sync = tasks.named<IncrementalSyncTask>("wasmJs${binary}ExecutableCompileSync")
    val empty = tasks.register<Delete>("emptyWasmJs${binary}Package") { delete(sync.flatMap { it.destinationDirectory }) }
    sync.configure { dependsOn(empty) }
}
