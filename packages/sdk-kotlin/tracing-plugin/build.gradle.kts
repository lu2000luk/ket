import org.jetbrains.kotlin.gradle.dsl.JvmTarget

plugins {
    kotlin("jvm")
    `java-gradle-plugin`
}

// dev.ket.tracing (21 §6.3): an optional Gradle plugin for Android apps that rewrites every
// OkHttpClient.Builder.build() call to KetOkHttp.build(builder) at build time (AGP's ASM instrumentation API).
kotlin {
    compilerOptions { jvmTarget.set(JvmTarget.JVM_17) }
    explicitApi()
}

java {
    sourceCompatibility = JavaVersion.VERSION_17
    targetCompatibility = JavaVersion.VERSION_17
}

gradlePlugin {
    plugins {
        create("ketTracing") {
            id = "dev.ket.tracing"
            implementationClass = "dev.ket.tracing.KetTracingPlugin"
        }
    }
}

dependencies {
    // AGP and its ASM are on the build classpath of the app that applies the plugin
    compileOnly("com.android.tools.build:gradle-api:9.4.1")
    compileOnly("org.ow2.asm:asm:9.11.1")
    testImplementation("org.ow2.asm:asm:9.11.1")
    testImplementation(kotlin("test"))
    testImplementation(platform("org.junit:junit-bom:5.14.4"))
    testImplementation("org.junit.jupiter:junit-jupiter")
    testRuntimeOnly("org.junit.platform:junit-platform-launcher")
}

tasks.test { useJUnitPlatform() }
