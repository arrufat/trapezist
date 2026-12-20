plugins {
    alias(libs.plugins.kotlin.jvm)
    alias(libs.plugins.compose.multiplatform)
    alias(libs.plugins.kotlin.compose)
}

/** The checkout this app lives in, whose Zig core it builds */
val trapezistRoot: File = rootDir.parentFile

val jdkHome = javaToolchains.launcherFor { languageVersion = JavaLanguageVersion.of(25) }
    .map { it.metadata.installationPath.asFile.absolutePath }

kotlin {
    jvmToolchain(25)
}

dependencies {
    implementation(project(":shared"))
    implementation(libs.compose.ui)
    implementation(libs.compose.foundation)
    implementation(libs.compose.material3)
    implementation(libs.kotlinx.coroutines.swing)
    implementation(libs.jetbrains.lifecycle.viewmodel.savedstate)
    testImplementation(kotlin("test"))
    testImplementation(libs.kotlinx.coroutines.core)
}

/** libtrapezist.so for the host Linux JVM, with JNI glue over the system MuPDF */
val zigLib = tasks.register<Exec>("zigLib") {
    val out = layout.buildDirectory.dir("zig")
    inputs.dir(trapezistRoot.resolve("src"))
    inputs.file(trapezistRoot.resolve("build.zig"))
    inputs.file(trapezistRoot.resolve("build.zig.zon"))
    outputs.dir(out)
    workingDir = trapezistRoot
    executable = "zig"
    argumentProviders.add {
        val hasLibCrypto = runCatching {
            ProcessBuilder("pkg-config", "--exists", "libcrypto").start().waitFor() == 0
        }.getOrDefault(false)
        listOf(
            "build",
            "lib",
            "-Doptimize=ReleaseSafe",
            "-Djni-jdk=${jdkHome.get()}",
            "-Dsigning=$hasLibCrypto",
            "--prefix",
            out.get().asFile.absolutePath,
        )
    }
}

val nativeDir = layout.buildDirectory.dir("native/linux-x64")

val syncNative = tasks.register<Sync>("syncNative") {
    dependsOn(zigLib)
    from(zigLib.map { it.outputs.files.singleFile.resolve("lib") }) {
        include("libtrapezist.so")
    }
    into(nativeDir)
}

val nativeLibPath = nativeDir.map { it.file("libtrapezist.so").asFile.absolutePath }

compose.desktop {
    application {
        mainClass = "io.arrufat.trapezist.desktop.MainKt"
        javaHome = jdkHome.get()
        jvmArgs("--enable-native-access=ALL-UNNAMED")
        jvmArgs("-Dtpz.jni=${nativeLibPath.get()}")
        nativeDistributions {
            packageName = "trapezist-desktop"
            appResourcesRootDir = layout.buildDirectory.dir("native")
        }
    }
}

tasks.matching { it.name == "run" || it.name == "prepareAppResources" }.configureEach {
    dependsOn(syncNative)
}

tasks.test {
    dependsOn(syncNative)
    jvmArgs("--enable-native-access=ALL-UNNAMED")
    systemProperty("tpz.jni", nativeLibPath.get())
}
