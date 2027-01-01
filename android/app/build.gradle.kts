import java.util.Properties
import java.io.FileInputStream

plugins {
    id("com.android.application")
    // The Flutter Gradle Plugin must be applied after the Android and Kotlin Gradle plugins.
    id("dev.flutter.flutter-gradle-plugin")
}

// Release signing is driven by android/key.properties (kept out of VCS — see
// android/.gitignore). When absent (e.g. a developer running `flutter run
// --release` locally), the build falls back to the debug keystore so it still
// runs, but such an APK must not be distributed.
val keystorePropertiesFile = rootProject.file("key.properties")
val keystoreProperties = Properties().apply {
    if (keystorePropertiesFile.exists()) {
        load(FileInputStream(keystorePropertiesFile))
    }
}
val hasReleaseSigning = keystorePropertiesFile.exists()

// `flutter build apk -P carVideo=true` builds "Quantum Video", a second
// package that shows the app, including video, on the Android Auto screen
// while parked. See src/carVideo/AndroidManifest.xml.
val carVideo = (findProperty("carVideo") as String?).toBoolean()

android {
    namespace = "com.filebrowser_quantum_mobile"
    compileSdk = 37
    ndkVersion = flutter.ndkVersion

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }

    defaultConfig {
        // Must match the package name registered in Play Console — permanent once published.
        applicationId = "com.filebrowser_quantum_mobile"
        // You can update the following values to match your application needs.
        // For more information, see: https://flutter.dev/to/review-gradle-config.
        minSdk = flutter.minSdkVersion
        targetSdk = flutter.targetSdkVersion
        versionCode = flutter.versionCode
        versionName = flutter.versionName
        if (carVideo) applicationIdSuffix = ".video"
    }

    if (carVideo) {
        sourceSets {
            // Overlays for both build types; main already has INTERNET.
            getByName("debug").manifest.srcFile("src/carVideo/AndroidManifest.xml")
            getByName("release").manifest.srcFile("src/carVideo/AndroidManifest.xml")
        }
    }

    signingConfigs {
        // Fixed, committed debug key (public android/android creds) so every
        // CI debug APK installs as an update over the previous one.
        getByName("debug") {
            storeFile = file("debug.keystore")
            storePassword = "android"
            keyAlias = "androiddebugkey"
            keyPassword = "android"
        }
        if (hasReleaseSigning) {
            create("release") {
                keyAlias = keystoreProperties["keyAlias"] as String
                keyPassword = keystoreProperties["keyPassword"] as String
                storeFile = (keystoreProperties["storeFile"] as String?)?.let { file(it) }
                storePassword = keystoreProperties["storePassword"] as String
            }
        }
    }

    buildTypes {
        release {
            signingConfig = if (hasReleaseSigning) {
                signingConfigs.getByName("release")
            } else {
                signingConfigs.getByName("debug")
            }
            isMinifyEnabled = true
            isShrinkResources = true
            proguardFiles(
                getDefaultProguardFile("proguard-android-optimize.txt"),
                "proguard-rules.pro",
            )
        }
    }
}

kotlin {
    compilerOptions {
        jvmTarget = org.jetbrains.kotlin.gradle.dsl.JvmTarget.JVM_17
    }
}

flutter {
    source = "../.."
}

dependencies {
    implementation("androidx.core:core-ktx:1.15.0")
}
