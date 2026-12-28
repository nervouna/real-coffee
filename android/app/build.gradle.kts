plugins {
    id("com.android.application") version "9.0.1"
    id("org.jetbrains.kotlin.plugin.compose") version "2.2.10"
}

val bindings = file(providers.gradleProperty("ffiDir").get()).canonicalFile
require(bindings.parentFile == rootProject.layout.buildDirectory.get().asFile.canonicalFile)
require(bindings.resolve("kotlin/uniffi/rc_ffi/rc_ffi.kt").isFile)

android {
    namespace = "io.damao.realcoffee"
    compileSdk = 36
    buildToolsVersion = "36.0.0"
    ndkVersion = "27.2.12479018"

    defaultConfig {
        applicationId = "io.damao.realcoffee"
        minSdk = 33
        targetSdk = 36
        versionCode = 1
        versionName = providers.gradleProperty("coreVersion").get()
        testInstrumentationRunner = "androidx.test.runner.AndroidJUnitRunner"
        ndk {
            abiFilters += listOf("arm64-v8a", "x86_64")
        }
    }

    buildFeatures {
        buildConfig = true
        compose = true
    }

    sourceSets.named("main") {
        kotlin.srcDir(bindings.resolve("kotlin"))
        jniLibs.srcDir(bindings.resolve("jniLibs"))
    }

    packaging {
        jniLibs {
            keepDebugSymbols += "**/librc_ffi.so"
            keepDebugSymbols += "**/libjnidispatch.so"
            useLegacyPackaging = false
        }
    }
}

dependencies {
    implementation("net.java.dev.jna:jna:5.18.1@aar")
    implementation("androidx.activity:activity-compose:1.11.0")
    implementation("androidx.compose.ui:ui:1.9.4")
    implementation("androidx.compose.foundation:foundation:1.9.4")
    implementation("androidx.compose.material3:material3:1.3.2")
    implementation("org.jetbrains.kotlinx:kotlinx-coroutines-android:1.10.2")

    androidTestImplementation("androidx.compose.ui:ui-test-junit4:1.9.4")
    androidTestImplementation("androidx.test.ext:junit:1.3.0")
    androidTestImplementation("androidx.test:runner:1.7.0")
    androidTestImplementation("androidx.test.espresso:espresso-core:3.7.0")
    androidTestImplementation("junit:junit:4.13.2")
}
