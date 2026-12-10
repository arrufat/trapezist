plugins {
    alias(libs.plugins.android.application)
    alias(libs.plugins.kotlin.compose)
}

/** The checkout this app lives in, whose Zig core it builds */
val trapezistRoot: File = rootDir.parentFile

/** build.zig.zon's version, so the app and the desktop share one */
val zigVersion: String = Regex("""\.version = "([^"]+)"""")
    .find(trapezistRoot.resolve("build.zig.zon").readText())!!.groupValues[1]

/** MAJOR.MINOR.PATCH as one number that grows with every release, 0.3.0 being 300 */
val zigVersionCode: Int = zigVersion.substringBefore('-').split('.')
    .map(String::toInt)
    .let { (major, minor, patch) -> major * 10_000 + minor * 100 + patch }

/** Android ABI to Zig target; Zig's default API level, 29, is below minSdk */
val zigTargets = mapOf(
    "arm64-v8a" to "aarch64-linux-android",
    "x86_64" to "x86_64-linux-android",
)

android {
    namespace = "io.arrufat.trapezist"
    compileSdk {
        version = release(37) {
            minorApiLevel = 2
        }
    }
    ndkVersion = libs.versions.ndk.get()

    defaultConfig {
        applicationId = "io.arrufat.trapezist"
        minSdk = 33
        targetSdk = 37
        versionName = zigVersion
        versionCode = zigVersionCode
        // The MuPDF AAR also carries 32-bit libraries, which libtrapezist isn't built for
        ndk {
            abiFilters += zigTargets.keys
        }
    }

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_25
        targetCompatibility = JavaVersion.VERSION_25
    }

    buildFeatures {
        compose = true
    }

    sourceSets {
        getByName("main") {
            jniLibs.directories.add(layout.buildDirectory.dir("jniLibs").get().asFile.path)
        }
    }
}

kotlin {
    jvmToolchain(25)
}

// libtrapezist links the AAR's libmupdf_java.so, which exports MuPDF's C API, and builds
// against the headers of the same MuPDF release
val mupdfAar: Configuration = configurations.create("mupdfAar") { isTransitive = false }
val mupdfSource: Configuration = configurations.create("mupdfSource") { isTransitive = false }

dependencies {
    mupdfAar(variantOf(libs.mupdf.fitz) { artifactType("aar") })
    mupdfSource(variantOf(libs.mupdf.source) { artifactType("tar.gz") })

    // Its libmupdf_java.so goes in the APK beside libtrapezist.so
    implementation(libs.mupdf.fitz)
    implementation(project(":shared"))
    implementation(libs.androidx.activity.compose)
    implementation(libs.androidx.lifecycle.runtime.compose)
    implementation(libs.androidx.lifecycle.viewmodel.compose)
    implementation(platform(libs.androidx.compose.bom))
    implementation(libs.androidx.compose.ui)
    implementation(libs.androidx.compose.foundation)
    implementation(libs.androidx.compose.material3)
}

/** A MuPDF prefix per ABI for `zig build -Dmupdf-prefix`: include/ and lib/libmupdf_java.so */
val mupdfPrefix = tasks.register<Sync>("mupdfPrefix") {
    val version = libs.versions.mupdf.get()
    into(layout.buildDirectory.dir("mupdf"))
    includeEmptyDirs = false
    for (abi in zigTargets.keys) {
        from(mupdfAar.elements.map { zipTree(it.single()) }) {
            include("jni/$abi/libmupdf_java.so")
            eachFile { path = "$abi/lib/$name" }
        }
        from(mupdfSource.elements.map { tarTree(resources.gzip(it.single())) }) {
            include("mupdf-$version/include/**")
            eachFile { path = "$abi/" + path.removePrefix("mupdf-$version/") }
        }
    }
}

val ndkDirectory = androidComponents.sdkComponents.ndkDirectory

/** libtrapezist.so for each ABI: the Zig core, its C API and the JNI glue, all from ../src */
val zigLibs = zigTargets.map { (abi, target) ->
    tasks.register<Exec>("zigLib-$abi") {
        dependsOn(mupdfPrefix)
        val out = layout.buildDirectory.dir("zig/$abi")
        val prefix = layout.buildDirectory.dir("mupdf/$abi")
        inputs.dir(trapezistRoot.resolve("src"))
        inputs.file(trapezistRoot.resolve("build.zig"))
        inputs.file(trapezistRoot.resolve("build.zig.zon"))
        outputs.dir(out)
        workingDir = trapezistRoot
        executable = "zig"
        argumentProviders.add {
            listOf(
                "build",
                "lib",
                "-Dtarget=$target",
                "-Doptimize=ReleaseSafe",
                "-Dandroid-ndk=${ndkDirectory.get().asFile.path}",
                "-Dmupdf-prefix=${prefix.get().asFile.path}",
                "-Dmupdf-lib=mupdf_java",
                // The AAR leaves out pdf_recolor_page and the OCR device
                "-Dmupdf-recolor=false",
                "-Dmupdf-ocr=false",
                "--prefix",
                out.get().asFile.path,
            )
        }
    }
}

/** The libraries in jniLibs' layout, one folder per ABI */
val jniLibs = tasks.register<Sync>("jniLibs") {
    into(layout.buildDirectory.dir("jniLibs"))
    for ((task, abi) in zigLibs.zip(zigTargets.keys)) {
        from(task.map { it.outputs.files.singleFile.resolve("lib") }) {
            include("libtrapezist.so")
            into(abi)
        }
    }
}

tasks.named { it.startsWith("merge") && it.endsWith("JniLibFolders") }.configureEach {
    dependsOn(jniLibs)
}
