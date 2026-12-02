import java.io.FileInputStream
import java.util.Properties

plugins {
    id("com.android.application")
    // START: FlutterFire Configuration
    id("com.google.gms.google-services")
    // END: FlutterFire Configuration
    id("org.jetbrains.kotlin.android")
    // The Flutter Gradle Plugin must be applied after the Android and Kotlin Gradle plugins.
    id("dev.flutter.flutter-gradle-plugin")
}

// Load release signing credentials from android/key.properties (git-ignored,
// never committed). It's absent on a fresh clone / CI, in which case the
// release build falls back to debug signing so it still succeeds.
val keystoreProperties = Properties()
val keystorePropertiesFile = rootProject.file("key.properties")
val hasReleaseSigning = keystorePropertiesFile.exists()
if (hasReleaseSigning) {
    keystoreProperties.load(FileInputStream(keystorePropertiesFile))
}

android {
    namespace = "com.nexgrid.ino"
    // Pinned to 36 explicitly: transitive plugins (flutter_plugin_android_lifecycle,
    // file_picker) declare minCompileSdk=36 in their AAR metadata, so the app must
    // compile against SDK 36 or `checkDebugAarMetadata` fails. Flutter 3.44's
    // `flutter.compileSdkVersion` already defaults to 36; pinning it here guarantees
    // the build stays correct regardless of Flutter version.
    compileSdk = 36
    ndkVersion = flutter.ndkVersion

    compileOptions {
        // Required by flutter_local_notifications, which uses java.time on API
        // levels that predate it. Without this the build fails outright at
        // checkDebugAarMetadata - it is not an optimisation.
        isCoreLibraryDesugaringEnabled = true
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }

    defaultConfig {
        // Production Application ID for INO App
        applicationId = "com.nexgrid.ino"
        // You can update the following values to match your application needs.
        // For more information, see: https://flutter.dev/to/review-gradle-config.
        minSdk = flutter.minSdkVersion
        targetSdk = flutter.targetSdkVersion
        versionCode = flutter.versionCode
        versionName = flutter.versionName
    }

    signingConfigs {
        getByName("debug") {
            val projectDebugKeystore = file("debug.keystore")
            if (projectDebugKeystore.exists()) {
                storeFile = projectDebugKeystore
                storePassword = "android"
                keyAlias = "androiddebugkey"
                keyPassword = "android"
            }
        }

        // The real release key, loaded from android/key.properties (git-ignored).
        // Created ONLY when that file exists, so a fresh clone / CI without the
        // keystore still configures and builds cleanly.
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
            // Sign with the real release key when android/key.properties is
            // present; otherwise fall back to debug signing so the build still
            // succeeds (fresh clone, CI, or `flutter run --release` without the
            // keystore). No passwords are hardcoded - they come from the
            // git-ignored key.properties. See RELEASE_SIGNING.md.
            signingConfig = if (hasReleaseSigning) {
                signingConfigs.getByName("release")
            } else {
                // No key.properties → debug-signed. Fine for `flutter run`, but
                // this build must NEVER be distributed (Google Sign-In and Play
                // require the registered release key). Warn loudly so a
                // debug-signed release can't be shipped by accident.
                logger.warn(
                    "INO: android/key.properties not found - the RELEASE build " +
                    "is DEBUG-signed. Do NOT distribute it. See RELEASE_SIGNING.md.",
                )
                signingConfigs.getByName("debug")
            }

            // Keep R8 code-shrinking ENABLED for release (smaller AAB). We attach
            // our own ProGuard rules so R8's full-mode missing-class check doesn't
            // fail on ML Kit's optional non-Latin text recognizers, and so the
            // reflectively-loaded ML Kit classes are kept. See proguard-rules.pro.
            isMinifyEnabled = true
            proguardFiles(
                getDefaultProguardFile("proguard-android-optimize.txt"),
                "proguard-rules.pro",
            )
        }
    }

    packaging {
        jniLibs {
            useLegacyPackaging = false
        }
    }
}

kotlin {
    compilerOptions {
        jvmTarget = org.jetbrains.kotlin.gradle.dsl.JvmTarget.JVM_17
    }
}

dependencies {
    // Backports java.time (and friends) to older Android versions - the actual
    // implementation behind `isCoreLibraryDesugaringEnabled` above.
    coreLibraryDesugaring("com.android.tools:desugar_jdk_libs:2.1.5")
}

// document_scan 0.5.0 depends on org.opencv:opencv:4.11.0, whose bundled
// libc++_shared.so is 4 KB-aligned and fails Google Play's 16 KB memory page
// size requirement. Force 4.12.0 which ships 16 KB-aligned native libraries.
configurations.all {
    resolutionStrategy {
        force("org.opencv:opencv:4.12.0")
    }
}

flutter {
    source = "../.."
}
