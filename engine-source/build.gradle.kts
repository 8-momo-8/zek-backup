plugins {
    id("com.android.application") version "9.0.1"
    id("org.jetbrains.kotlin.plugin.serialization") version "2.3.10"
}

android {
    namespace = "com.zek.backup.engine"
    compileSdk = 36

    defaultConfig {
        applicationId = "com.zek.backup.engine"
        minSdk = 26
        targetSdk = 36
        versionCode = 6
        versionName = "0.5.0"
        buildConfigField("int", "MAJOR", "8")
        buildConfigField("int", "MINOR", "5")
    }

    buildTypes {
        release {
            isMinifyEnabled = false
        }
        debug {
            applicationIdSuffix = ".debug"
            isMinifyEnabled = false
        }
    }

    buildFeatures {
        buildConfig = true
    }

    packaging {
        resources {
            excludes += listOf(
                "/META-INF/{AL2.0,LGPL2.1}",
                "/META-INF/**.kotlin_module",
                "/META-INF/LICENSE*",
                "/META-INF/NOTICE*",
            )
        }
    }
}

dependencies {
    implementation("org.jetbrains.kotlinx:kotlinx-serialization-json:1.10.0")
    implementation("com.charleskorn.kaml:kaml:0.104.0")
    implementation("com.jakewharton.timber:timber:5.0.1")
    implementation("com.github.luben:zstd-jni:1.5.7-4@aar")
}
