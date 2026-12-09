import java.util.Properties

plugins {
    id("com.android.application")
    // START: FlutterFire Configuration
    id("com.google.gms.google-services")
    // END: FlutterFire Configuration
    // The Flutter Gradle Plugin must be applied after the Android and Kotlin Gradle plugins.
    id("dev.flutter.flutter-gradle-plugin")
}

val localProperties = Properties().apply {
    val localPropertiesFile = rootProject.file("local.properties")
    if (localPropertiesFile.exists()) {
        localPropertiesFile.inputStream().use { load(it) }
    }
}

android {
    namespace = "com.innovotribe.locallens"
    compileSdk = flutter.compileSdkVersion
    ndkVersion = flutter.ndkVersion

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }

    defaultConfig {
        // TODO: Specify your own unique Application ID (https://developer.android.com/studio/build/application-id.html).
        applicationId = "com.innovotribe.locallens"
        // You can update the following values to match your application needs.
        // For more information, see: https://flutter.dev/to/review-gradle-config.
        minSdk = 26 // Required by com.google.mlkit:genai-prompt (API 26+)
        targetSdk = flutter.targetSdkVersion
        // Uses the version code from pubspec.yaml. When using split APKs, 1000 * ABI_VERSION
        // is added automatically by Flutter. (https://developer.android.com/studio/build/configure-apk-splits#configure-APK-versions)
        // You can force using the value of versionCode by specifying the `-P force-version-code-ignoring-abi=true`
        // flag during build.
        versionCode = flutter.versionCode
        versionName = flutter.versionName
        // Google Maps Android SDK API key placeholder:
        // Pass a valid API key for live map tiles via: `flutter build apk --dart-define=...` or `-P MAPS_API_KEY="..."`.
        // If omitted, falls back to a non-functional placeholder solely to allow local build compilation without committing secrets.
        // WARNING: This placeholder is NOT a valid production key and will not authenticate with Google Maps servers.
        val mapsApiKeyProperty = (project.findProperty("MAPS_API_KEY") as String?)?.takeIf { it.isNotBlank() }
            ?: localProperties.getProperty("MAPS_API_KEY")?.takeIf { it.isNotBlank() }
        manifestPlaceholders["MAPS_API_KEY"] = mapsApiKeyProperty ?: "PLACEHOLDER_DEV_KEY_NOT_FOR_PRODUCTION"
    }

    buildTypes {
        release {
            // TODO: Add your own signing config for the release build.
            // Signing with the debug keys for now, so `flutter run --release` works.
            signingConfig = signingConfigs.getByName("debug")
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

configurations.all {
    resolutionStrategy {
        // Lock Razorpay transitive LATEST ranges to exact verified v2.0.0 releases
        force(
            "com.razorpay:core:1.0.22",
            "com.razorpay:standard-core:1.7.22",
        )
    }
}

dependencies {
    implementation("com.google.mlkit:genai-prompt:1.0.0-beta5")
    implementation("com.google.mlkit:genai-summarization:1.0.0-beta1")
    implementation("com.google.mlkit:text-recognition-devanagari:16.0.1")
    // Pinned to 0.19.1 (verified working in v2.0.0; avoids 0.20.x transitive alpha ai-delivery & WorkManager/Lifecycle 2.10 crash)
    implementation("com.google.ai.edge.litertlm:litertlm-android:0.19.1")
    implementation("org.jetbrains.kotlinx:kotlinx-coroutines-android:1.11.0")
}
