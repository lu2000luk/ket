plugins {
    `java-library`
}

// dev.ket:ket-otel-extension (21 §6.4): an OpenTelemetry Java agent extension that points the agent at Ket.
// Plain Java with no runtime dependency (the agent provides the SDK), so the jar loads as is with
// -Dotel.javaagent.extensions=ket-otel-extension.jar.
base { archivesName.set("ket-otel-extension") }

java {
    toolchain { languageVersion.set(JavaLanguageVersion.of(21)) }
}

tasks.named<JavaCompile>("compileJava") { options.release.set(11) }

val otel = "1.68.0"

dependencies {
    compileOnly("io.opentelemetry:opentelemetry-sdk-extension-autoconfigure-spi:$otel")
    testImplementation("io.opentelemetry:opentelemetry-sdk-extension-autoconfigure:$otel")
    testImplementation("io.opentelemetry:opentelemetry-exporter-otlp:$otel")
    testImplementation(platform("org.junit:junit-bom:5.14.4"))
    testImplementation("org.junit.jupiter:junit-jupiter")
    testRuntimeOnly("org.junit.platform:junit-platform-launcher")
}

tasks.test { useJUnitPlatform() }
