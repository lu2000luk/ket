plugins {
    kotlin("jvm") version "2.4.21" apply false
    // AGP 9 compiles Kotlin itself (built-in Kotlin) with the KGP above.
    id("com.android.library") version "9.4.1" apply false
}
