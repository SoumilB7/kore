pluginManagement {
    repositories {
        google()
        mavenCentral()
        gradlePluginPortal { content { includeGroupByRegex("org\\.gradle.*") } }
    }
    plugins {
        id("com.android.application") version "9.4.1"
        id("com.android.library") version "9.4.1"
    }
}

dependencyResolutionManagement {
    repositoriesMode.set(RepositoriesMode.FAIL_ON_PROJECT_REPOS)
    repositories {
        google()
        mavenCentral()
    }
}

rootProject.name = "kore-android"
include(":link")
if (!providers.gradleProperty("kore.jvmOnly").isPresent) {
    include(":tailnet")
    include(":app")
}
