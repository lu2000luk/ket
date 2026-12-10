import org.jetbrains.kotlin.gradle.dsl.JvmTarget

plugins {
    id("com.android.library")
}

android {
    namespace = "dev.ket.android"
    // 37: OkHttp 5 (an optional integration, 21 §6.3) requires it of the libraries that compile against it
    compileSdk = 37
    defaultConfig {
        minSdk = 21
        // 19 §7.7: the KetUiHost instrumented test (connectedAndroidTest, needs a device or an emulator)
        testInstrumentationRunner = "androidx.test.runner.AndroidJUnitRunner"
    }
    // Robolectric (21 §6.3 tracing tests): the Android resources and a real Looper on the JVM
    testOptions { unitTests.isIncludeAndroidResources = true }
    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_11
        targetCompatibility = JavaVersion.VERSION_11
    }
}

kotlin {
    compilerOptions { jvmTarget.set(JvmTarget.JVM_11) }
    explicitApi()
}

dependencies {
    api(project(":core"))
    // optional integrations: the app brings OkHttp and androidx.fragment (21 §6.3)
    compileOnly("com.squareup.okhttp3:okhttp:5.5.1")
    compileOnly("androidx.fragment:fragment:1.9.1")
    testImplementation("junit:junit:4.13.2")
    testImplementation("org.robolectric:robolectric:4.18.1")
    testImplementation("androidx.test:core:1.7.0")
    testImplementation("androidx.fragment:fragment:1.9.1")
    testImplementation("com.squareup.okhttp3:okhttp:5.5.1")
    testImplementation("com.squareup.okhttp3:mockwebserver3:5.5.1")
    androidTestImplementation("androidx.test:runner:1.7.0")
    androidTestImplementation("androidx.test.ext:junit:1.3.0")
    androidTestImplementation("com.squareup.okhttp3:okhttp:5.5.1")
}
