import java.io.ByteArrayOutputStream
import java.io.OutputStream
import javax.inject.Inject

plugins {
    alias(libs.plugins.android.application) apply false
    alias(libs.plugins.android.kotlin.multiplatform.library) apply false
    alias(libs.plugins.kotlin.compose) apply false
    alias(libs.plugins.kotlin.serialization) apply false
    alias(libs.plugins.kotlin.multiplatform) apply false
    alias(libs.plugins.kotlin.jvm) apply false
    alias(libs.plugins.compose.multiplatform) apply false
}

/** build.zig.zon's version, shared with GTK and C API; drop `-dev` when tagging a release. */
val baseVersion: Provider<String> = providers.fileContents(layout.projectDirectory.file("../build.zig.zon")).asText
    .map { text ->
        Regex("""\.version\s*=\s*"([^"]+)"""").find(text)?.groupValues?.get(1)
            ?: error("No .version in build.zig.zon")
    }

/**
 * Asks git while tasks run, not while Gradle configures, so a new commit doesn't throw away the configuration cache;
 * only the tasks that take the version run again.
 */
abstract class Git<T : Any> : ValueSource<T, Git.Params> {
    interface Params : ValueSourceParameters {
        val repo: DirectoryProperty
        val base: Property<String>
    }

    @get:Inject
    abstract val exec: ExecOperations

    /** Git's trimmed answer, or null when it fails: no git, not a repo, not on a tag. */
    protected fun git(vararg args: String): String? = runCatching {
        val out = ByteArrayOutputStream()
        val result = exec.exec {
            commandLine("git", "-C", parameters.repo.get().asFile.path, *args)
            standardOutput = out
            errorOutput = OutputStream.nullOutputStream()
            isIgnoreExitValue = true
        }
        out.toString().trim().takeIf { result.exitValue == 0 && it.isNotEmpty() }
    }.getOrNull()
}

/** Tag version, else e.g. `0.6.0-dev.5+7468261` (commits since last `.0` tag, short hash), matching build.zig. */
abstract class GitVersionName : Git<String>() {
    override fun obtain(): String {
        val base = parameters.base.get()
        if (!base.endsWith("-dev") || git("describe", "--tags", "--exact-match") != null) return base
        val hash = git("rev-parse", "--short", "HEAD") ?: return base
        val since = git("describe", "--tags", "--match=*.0", "--abbrev=0")?.let { "$it..HEAD" } ?: "HEAD"
        val count = git("rev-list", "--count", since) ?: return base
        return "$base.$count+$hash"
    }
}

/** Every commit raises it, so a newer build always installs over an older one. */
abstract class GitVersionCode : Git<Int>() {
    override fun obtain(): Int = git("rev-list", "--count", "HEAD")?.toIntOrNull() ?: 1
}

fun Git.Params.here() {
    repo.set(layout.projectDirectory.dir(".."))
    base.set(baseVersion)
}

// `-Pversion-string=` and `-Pversion-code=` override git's. Lazy providers so git only runs when a task needs them.
val appVersion: Provider<String> = providers.gradleProperty("version-string")
    .orElse(providers.of(GitVersionName::class) { parameters.here() })
val appVersionCode: Provider<Int> = providers.gradleProperty("version-code").map(String::toInt)
    .orElse(providers.of(GitVersionCode::class) { parameters.here() })

extra["appBaseVersion"] = baseVersion
extra["appVersion"] = appVersion
extra["appVersionCode"] = appVersionCode

// `./gradlew -q printVersion`, for the web app's deploy workflow.
tasks.register("printVersion") {
    val version = appVersion
    doLast { println(version.get()) }
}

// The web app's Node, Yarn and Binaryen come from the repositories in settings.gradle.kts
allprojects {
    plugins.withType<org.jetbrains.kotlin.gradle.targets.wasm.nodejs.WasmNodeJsPlugin> {
        the<org.jetbrains.kotlin.gradle.targets.wasm.nodejs.WasmNodeJsEnvSpec>().downloadBaseUrl = null
    }
    @OptIn(org.jetbrains.kotlin.gradle.ExperimentalWasmDsl::class)
    plugins.withType<org.jetbrains.kotlin.gradle.targets.wasm.binaryen.BinaryenPlugin> {
        the<org.jetbrains.kotlin.gradle.targets.wasm.binaryen.BinaryenEnvSpec>().downloadBaseUrl = null
    }
}
plugins.withType<org.jetbrains.kotlin.gradle.targets.wasm.yarn.WasmYarnPlugin> {
    the<org.jetbrains.kotlin.gradle.targets.wasm.yarn.WasmYarnRootEnvSpec>().downloadBaseUrl = null
}
