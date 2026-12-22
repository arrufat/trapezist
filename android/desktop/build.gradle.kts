plugins {
    alias(libs.plugins.kotlin.jvm)
    alias(libs.plugins.compose.multiplatform)
    alias(libs.plugins.kotlin.compose)
    alias(libs.plugins.kotlin.serialization)
}

val trapezistRoot: File = rootDir.parentFile

@Suppress("UNCHECKED_CAST")
val appVersion = rootProject.extra["appVersion"] as Provider<String>

@Suppress("UNCHECKED_CAST")
val appBaseVersion = rootProject.extra["appBaseVersion"] as Provider<String>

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
    implementation(libs.kotlinx.serialization.json)
    implementation(libs.jetbrains.lifecycle.viewmodel.savedstate)
    testImplementation(kotlin("test"))
    testImplementation(libs.kotlinx.coroutines.core)
}

val zigLib = tasks.register<Exec>("zigLib") {
    val out = layout.buildDirectory.dir("zig")
    inputs.dir(trapezistRoot.resolve("src"))
    inputs.file(trapezistRoot.resolve("build.zig"))
    inputs.file(trapezistRoot.resolve("build.zig.zon"))
    inputs.property("version", appVersion)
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
            "-Dversion-string=${appVersion.get()}",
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
            packageVersion = appBaseVersion.get().substringBefore('-')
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
