pluginManagement {
    repositories {
        google()
        mavenCentral()
        gradlePluginPortal()
    }
}

rootProject.name = "ket-kotlin"

dependencyResolutionManagement {
    repositories {
        google()
        mavenCentral()
    }
}

include(":wire")
include(":flags")
include(":core")
include(":sdk")
include(":server")
include(":openfeature")
include(":otel-extension")
include(":tracing-plugin")
