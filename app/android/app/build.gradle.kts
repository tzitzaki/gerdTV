import java.util.Properties

plugins {
    id("com.android.application")
    // The Flutter Gradle Plugin must be applied after the Android and Kotlin Gradle plugins.
    id("dev.flutter.flutter-gradle-plugin")
}

// Release signing: release.yml writes android/key.properties (+ the keystore) from the `release` environment's
// secrets (docs/RELEASING.md). Without that file (local and CI debug builds) release builds use the debug key, so
// `flutter build apk --release` still works on the dev machine but can never produce an installable update.
val keyProperties = Properties().apply {
    val file = rootProject.file("key.properties")
    if (file.exists()) file.inputStream().use { load(it) }
}

android {
    namespace = "world.zakis.gerdtv"
    compileSdk = flutter.compileSdkVersion
    ndkVersion = flutter.ndkVersion

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
        // flutter_local_notifications (reminders) needs Java 8+ library APIs on older Android: desugared.
        isCoreLibraryDesugaringEnabled = true
    }

    defaultConfig {
        applicationId = "world.zakis.gerdtv"
        // You can update the following values to match your application needs.
        // For more information, see: https://flutter.dev/to/review-gradle-config.
        minSdk = flutter.minSdkVersion
        targetSdk = flutter.targetSdkVersion
        // Uses the version code from pubspec.yaml. When using split APKs, 1000 * ABI_VERSION
        // is added automatically by Flutter. (https://developer.android.com/studio/build/configure-apk-splits#configure-APK-versions)
        // You can force using the value of versionCode by specifying the `-P force-version-code-ignoring-abi=true`
        // flag during build.
        versionCode = flutter.versionCode
        versionName = flutter.versionName
        // Every device gerdTV supports is arm64. Flutter's --target-platform limits only Flutter's own libraries:
        // without this the APK also carries media_kit's libmpv for 32-bit ARM and x86_64 (27 MB nobody loads).
        // Flutter's plugin has filled the set with all three by now, so it is emptied first.
        ndk {
            abiFilters.clear()
            abiFilters += "arm64-v8a"
        }
    }

    // The tray's and window's library (tray_manager, window_manager): loaded at its first call, which only the
    // desktops make. 1.4 MB nobody loads here.
    packaging {
        jniLibs {
            excludes += "**/libcnativeapi.so"
        }
    }

    signingConfigs {
        if (keyProperties.containsKey("storeFile")) {
            create("release") {
                storeFile = file(keyProperties.getProperty("storeFile"))
                storePassword = keyProperties.getProperty("storePassword")
                keyAlias = keyProperties.getProperty("keyAlias")
                keyPassword = keyProperties.getProperty("keyPassword")
            }
        }
    }

    buildTypes {
        release {
            signingConfig = signingConfigs.findByName("release") ?: signingConfigs.getByName("debug")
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
    // The version flutter_local_notifications' README names (desugaring for reminders, see compileOptions).
    coreLibraryDesugaring("com.android.tools:desugar_jdk_libs:2.1.4")
}
