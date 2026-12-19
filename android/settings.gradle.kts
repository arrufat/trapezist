pluginManagement {
    repositories {
        google()
        mavenCentral()
        gradlePluginPortal()
    }
}

dependencyResolutionManagement {
    repositoriesMode.set(RepositoriesMode.FAIL_ON_PROJECT_REPOS)
    repositories {
        google()
        mavenCentral()
        // What Kotlin/Wasm runs and shrinks the web app with, named here as project
        // repositories are refused
        exclusiveContent {
            forRepository {
                ivy("https://nodejs.org/dist/") {
                    name = "Node distributions"
                    patternLayout { artifact("v[revision]/[artifact](-v[revision]-[classifier]).[ext]") }
                    metadataSources { artifact() }
                }
            }
            filter { includeGroup("org.nodejs") }
        }
        exclusiveContent {
            forRepository {
                ivy("https://github.com/yarnpkg/yarn/releases/download") {
                    name = "Yarn distributions"
                    patternLayout { artifact("v[revision]/[artifact](-v[revision]).[ext]") }
                    metadataSources { artifact() }
                }
            }
            filter { includeGroup("com.yarnpkg") }
        }
        exclusiveContent {
            forRepository {
                ivy("https://github.com/WebAssembly/binaryen/releases/download") {
                    name = "Binaryen distributions"
                    patternLayout { artifact("version_[revision]/[module]-version_[revision]-[classifier].[ext]") }
                    metadataSources { artifact() }
                }
            }
            filter { includeGroup("com.github.webassembly") }
        }
        // MuPDF's Android build, from Artifex's own repository
        exclusiveContent {
            forRepository {
                maven("https://maven.ghostscript.com") { name = "Artifex" }
            }
            filter { includeGroup("com.artifex.mupdf") }
        }
        // MuPDF's sources at a release tag, for the C headers libtrapezist builds against
        exclusiveContent {
            forRepository {
                ivy("https://github.com/ArtifexSoftware/mupdf/archive/refs/tags") {
                    name = "MuPDF sources"
                    patternLayout { artifact("[revision].[ext]") }
                    metadataSources { artifact() }
                }
            }
            filter { includeGroup("com.artifex.mupdf.source") }
        }
    }
}

rootProject.name = "Trapezist"
include(":app", ":shared", ":web", ":desktop")
