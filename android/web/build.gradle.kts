import org.jetbrains.kotlin.gradle.ExperimentalWasmDsl

plugins {
    alias(libs.plugins.kotlin.multiplatform)
    alias(libs.plugins.kotlin.compose)
    alias(libs.plugins.compose.multiplatform)
}

/** The repository, where build.zig is */
val trapezistRoot: File = rootDir.parentFile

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
    inputs.file(trapezistRoot.resolve("mupdf.zig"))
    outputs.dir(out)
    workingDir = trapezistRoot
    executable = "zig"
    argumentProviders.add {
        listOf("build", "web", "-Dtarget=wasm32-wasi", "-Doptimize=ReleaseSmall", "--prefix", out.get().asFile.path)
    }
}

// The browser app: Compose drawn on a canvas, over the bridge
kotlin {
    @OptIn(ExperimentalWasmDsl::class)
    wasmJs {
        browser()
        binaries.executable()
    }

    sourceSets {
        wasmJsMain {
            resources.srcDir(bridge.map { it.outputs.files.singleFile })
            dependencies {
                implementation(libs.compose.runtime)
                implementation(libs.compose.foundation)
                implementation(libs.compose.material3)
                implementation(libs.compose.ui)
                implementation(libs.kotlinx.browser)
                implementation(libs.kotlinx.coroutines.core)
            }
        }
    }
}
