plugins {
    id("com.android.application")
}

val koreVersion = rootProject.projectDir.resolve("../VERSION").readText().trim()
val koreVersionCode = koreVersion.split(".").map { it.toInt() }.let { (a, b, c) -> a * 1_000_000 + b * 1_000 + c }

android {
    namespace = "dev.kore.phone"
    compileSdk = 35
    defaultConfig {
        applicationId = "dev.kore.android"
        minSdk = 31
        targetSdk = 35
        versionCode = koreVersionCode
        versionName = koreVersion
        ndk { abiFilters += "arm64-v8a" }
    }
    buildTypes {
        release {
            isMinifyEnabled = true
            isShrinkResources = true
            proguardFiles(getDefaultProguardFile("proguard-android-optimize.txt"), "proguard-rules.pro")
        }
    }
    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }
    packaging { jniLibs { useLegacyPackaging = false } }
    testOptions { unitTests.isReturnDefaultValues = true }
    lint { checkReleaseBuilds = false }
}

dependencies {
    implementation(project(":tailnet"))
    implementation("androidx.recyclerview:recyclerview:1.4.0")
    testImplementation("junit:junit:4.13.2")
    testImplementation("org.jetbrains.kotlinx:kotlinx-coroutines-test:1.11.0")
}

tasks.withType<Test>().configureEach {
    systemProperty("kore.fixturesV1", rootProject.projectDir.resolve("../Tests/Fixtures/link/v1").canonicalPath)
    testLogging { events("failed"); exceptionFormat = org.gradle.api.tasks.testing.logging.TestExceptionFormat.FULL }
}
