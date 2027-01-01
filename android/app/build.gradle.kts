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

// `flutter build apk -P carMusic=true` builds "Quantum Music", a second
// package that is a media app in Android Auto. The default build is the main
// app, shown in the car only while parked. Android Auto does not allow both
// roles in one package. See src/carFiles and src/carMusic.
val carMusic = (findProperty("carMusic") as String?).toBoolean()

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
        if (carMusic) applicationIdSuffix = ".music"
    }

    val carRole = if (carMusic) "src/carMusic" else "src/carFiles"
    sourceSets {
        // Overlays for every build type; main already has INTERNET.
        for (type in listOf("debug", "profile", "release")) {
            maybeCreate(type).apply {
                manifest.srcFile("$carRole/AndroidManifest.xml")
                res.srcDir("$carRole/res")
            }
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
