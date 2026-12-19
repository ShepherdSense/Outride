import java.util.Properties

plugins {
    id("com.android.application")
    // The Flutter Gradle Plugin must be applied after the Android and Kotlin Gradle plugins.
    id("dev.flutter.flutter-gradle-plugin")
}

// Release signing: put android/key.properties (storeFile, storePassword,
// keyAlias, keyPassword) next to this build to sign with your own key.
// Without it the release build falls back to the debug key (dev only).
val keyProps = Properties().apply {
    val f = rootProject.file("key.properties")
    if (f.exists()) f.inputStream().use { load(it) }
}

// Single source for the ORT version used by both the direct
// dependency and the AAR extraction task below; bumping one
// without the other recreates the symbol-version freeze.
val ortVersion = "1.28.0"

android {
    namespace = "com.example.rf_sentry"
    compileSdk = 37
    ndkVersion = flutter.ndkVersion

    compileOptions {
    sourceCompatibility = JavaVersion.VERSION_17
    targetCompatibility = JavaVersion.VERSION_17
    isCoreLibraryDesugaringEnabled = true
}
dependencies {
    coreLibraryDesugaring("com.android.tools:desugar_jdk_libs:2.1.5")
    // Dec 18 2026 EUD freeze fix: sherpa_onnx (Whisper voice
    // input is Windows-gated; Supertonic TTS would degrade to
    // Kokoro/system TTS on Android) and flutter_onnxruntime
    // (Kokoro TTS) both ship libonnxruntime.so. pickFirst kept
    // sherpa's copy (ORT 1.28.2, symbol version VERS_1.28.2),
    // so libonnxruntime4j_jni.so (needs OrtGetApiBase@
    // VERS_1.28.0) failed to load; the UnsatisfiedLinkError
    // aborted GeneratedPluginRegistrant and left Flutter
    // half-initialized (black/frozen, no window focus).
    // Declaring ORT directly pins the Java/4j_jni version but
    // does NOT by itself change pickFirst merge order (built
    // APK still carried sherpa's copy, size-verified); the
    // extractOnnxRuntimeJniLibs task at the bottom of this
    // file is what actually forces the Maven copy in.
    implementation("com.microsoft.onnxruntime:onnxruntime-android:$ortVersion")
    // EUD camera sensor (Dec 15 2026, experimental, unverified on
    // a real EUD): CameraX analysis in a camera foreground
    // service + ML Kit bundled object detection (coarse classes
    // only, on-device, no person/facial ID). Versions verified
    // present on Google Maven 2026-12-15; first real APK build
    // on the operator's machine is the integration check.
    implementation("androidx.camera:camera-core:1.3.4")
    implementation("androidx.camera:camera-camera2:1.3.4")
    implementation("androidx.camera:camera-lifecycle:1.3.4")
    implementation("com.google.mlkit:object-detection:17.0.2")
}
    defaultConfig {
        // TODO: Specify your own unique Application ID (https://developer.android.com/studio/build/application-id.html).
        applicationId = "com.example.rf_sentry"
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
    }

    signingConfigs {
        if (keyProps.containsKey("storeFile")) {
            create("release") {
                storeFile = rootProject.file(keyProps.getProperty("storeFile"))
                storePassword = keyProps.getProperty("storePassword")
                keyAlias = keyProps.getProperty("keyAlias")
                keyPassword = keyProps.getProperty("keyPassword")
            }
        }
    }

    packaging {
        jniLibs {
            pickFirsts += "lib/*/libonnxruntime.so"
            // Sherpa native libs need ORT VERS_1.28.2 and can
            // never load against the Maven 1.28.0 copy above;
            // don't ship dead weight (see dependency note).
            excludes += "lib/*/libsherpa-onnx-*.so"
        }
    }

    buildTypes {
        release {
            signingConfig = if (keyProps.containsKey("storeFile"))
                signingConfigs.getByName("release")
            else
                signingConfigs.getByName("debug")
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

// Dec 18 2026 EUD freeze fix, part 2: the direct ORT dependency
// above did NOT change pickFirst merge order (built APK still
// carried sherpa's libonnxruntime.so, size-verified). The app
// module's own jniLibs are the one source AGP always merges
// first, so extract the Maven ORT 1.28.0 native libs there at
// build time. Generated files are gitignored; no binary in repo.
val onnxRuntimeAar = configurations.create("onnxRuntimeAar") {
    isCanBeConsumed = false
    isCanBeResolved = true
    isTransitive = false
}
dependencies {
    onnxRuntimeAar("com.microsoft.onnxruntime:onnxruntime-android:$ortVersion@aar")
}
val extractOnnxRuntimeJniLibs by tasks.registering(Copy::class) {
    from(zipTree(onnxRuntimeAar.singleFile)) {
        include("jni/*/libonnxruntime.so")
        eachFile { path = path.removePrefix("jni/") }
    }
    into(layout.projectDirectory.dir("src/main/jniLibs"))
}
tasks.configureEach {
    if (name.startsWith("merge") && name.contains("JniLibFolders")) {
        dependsOn(extractOnnxRuntimeJniLibs)
    }
}
