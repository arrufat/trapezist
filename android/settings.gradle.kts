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
include(":app")
