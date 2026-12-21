// SPDX-License-Identifier: Apache-2.0
//
// Android-конфиг Flutter-проекта.
//
// csqtt-link упаковывается как ELF-бинарник в jniLibs/<abi>/libcsqtt-link.so.
// ВАЖНО: APK-упаковщик по умолчанию сжимает .so → ProcessBuilder не сможет
// exec-нуть файл (EACCES). Поэтому useLegacyPackaging = true +
// keepDebugSymbols для libcsqtt-link.so, чтобы файл шёл в APK без сжатия.
//
// LuaJ — чистый Java Lua 5.2 интерпретатор, используется в LuaRuntime.kt.

import java.util.Properties

plugins {
    id("com.android.application")
    id("kotlin-android")
    id("dev.flutter.flutter-gradle-plugin")
}

// Release signing is configured by CI through Frontend/android/key.properties.
// CI caches the unsigned APK and signs it separately with apksigner.
val releaseSigningProperties = Properties().apply {
    val propertiesFile = rootProject.file("key.properties")
    if (propertiesFile.isFile) {
        propertiesFile.inputStream().use { load(it) }
    }
}
val releaseKeystorePath = releaseSigningProperties.getProperty(
    "storeFile",
    "../../Assets/apk-key/my-release-key.jks",
)

// Separate preview package, without sharing production data or loopback port.
val sideBySidePreview = System.getenv("LALUNE_ANDROID_PREVIEW") == "true"

android {
    namespace = "com.lalune.lalune"
    compileSdk = flutter.compileSdkVersion
    ndkVersion = "27.0.12077973"

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }

    kotlinOptions {
        jvmTarget = JavaVersion.VERSION_17.toString()
    }

    defaultConfig {
        applicationId = "com.lalune.lalune"
        manifestPlaceholders["laluneAppLabel"] = if (sideBySidePreview) "LaLune Test" else "LaLune"
        minSdk = 24
        targetSdk = flutter.targetSdkVersion
        versionCode = flutter.versionCode
        versionName = flutter.versionName
    }

    signingConfigs {
        create("release") {
            storeFile = rootProject.file(releaseKeystorePath)
            storePassword = releaseSigningProperties.getProperty("storePassword")
            keyAlias = releaseSigningProperties.getProperty("keyAlias", "my-key")
            keyPassword = releaseSigningProperties.getProperty("keyPassword")
        }
    }

    buildTypes {
        configureEach {
            if (sideBySidePreview) applicationIdSuffix = ".test"
        }
        release {
            if (System.getenv("LALUNE_CI_UNSIGNED") != "true") {
                signingConfig = signingConfigs.getByName("release")
            }
            // LuaJ is used through reflective library registration; R8 removed
            // an inner LuaJ class in the release APK on Android 7.
            isMinifyEnabled = false
            isShrinkResources = false
        }
    }

    packaging {
        jniLibs {
            // Оставляем .so без сжатия — это критично для csqtt-link,
            // потому что он запускается как ELF-бинарник через ProcessBuilder,
            // а не грузится через System.loadLibrary.
            useLegacyPackaging = true
            excludes += setOf("**/libmrtt.so", "**/libmdtt.so", "**/libwdtt.so")

            // Явно просим не сжимать и не резать debug symbols у нашего ELF.
            // В большинстве AGP-версий этого достаточно вместе с
            // useLegacyPackaging = true.
            keepDebugSymbols += setOf(
                "**/libcsqtt-link.so",
                "**/libtots.so",
                "**/libjorey.so",
            )
        }
        resources {
            excludes += setOf(
                "META-INF/DEPENDENCIES",
                "META-INF/LICENSE",
                "META-INF/LICENSE.txt",
                "META-INF/NOTICE",
                "META-INF/NOTICE.txt",
            )
        }
    }
}

dependencies {
    implementation("androidx.webkit:webkit:1.12.1")
    // Lua 5.2 интерпретатор (чистый Java, без NDK/JNI).
    // Используется в com.lalune.lalune.LuaRuntime.
    implementation("org.luaj:luaj-jse:3.0.1")
}

flutter {
    source = "../.."
}
