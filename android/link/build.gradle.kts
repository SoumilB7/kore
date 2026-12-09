plugins {
    kotlin("jvm")
}

kotlin { jvmToolchain(17) }

dependencies {
    implementation("com.google.crypto.tink:tink-android:1.24.0")
    api("org.jetbrains.kotlinx:kotlinx-coroutines-core:1.11.0")
    api("org.jetbrains.kotlinx:kotlinx-serialization-json:1.12.0")
    testImplementation("junit:junit:4.13.2")
    testImplementation("org.jetbrains.kotlinx:kotlinx-coroutines-test:1.11.0")
}

val repoRoot = rootProject.projectDir.resolve("..").canonicalFile
tasks.test {
    systemProperty("kore.fixtures", repoRoot.resolve("Tests/Fixtures/link/v2").path)
    systemProperty("kore.fixturesV1", repoRoot.resolve("Tests/Fixtures/link/v1").path)
    systemProperty("kore.releaseKey", repoRoot.resolve("Sources/KoreCore/ReleaseKey.swift").path)
    systemProperty("kore.signerDoc", repoRoot.resolve("docs/android.md").path)
    for (name in listOf("KORE_REHEARSAL", "KORE_REHEARSAL_KEY", "KORE_REHEARSAL_CERT")) System.getenv(name)?.let { inputs.property(name, it); environment(name, it) }
    testLogging { events("failed"); exceptionFormat = org.gradle.api.tasks.testing.logging.TestExceptionFormat.FULL }
}

val noAndroid = tasks.register("noAndroid") {
    val sources = fileTree("src") { include("**/*.kt") }
    inputs.files(sources)
    doLast {
        val bad = sources.files.filter { f -> f.readLines().any { it.trimStart().startsWith("import android.") || it.contains("android.") && it.trimStart().startsWith("import ") } }
        if (bad.isNotEmpty()) throw GradleException("android imports in :link: " + bad.joinToString { it.name })
        println("noAndroid: ${sources.files.size} files, no android imports")
    }
}
tasks.named("check") { dependsOn(noAndroid) }
tasks.named("test") { dependsOn(noAndroid) }
