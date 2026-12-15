plugins {
    id("com.android.application")
    id("kotlin-android")
    // The Flutter Gradle Plugin must be applied after the Android and Kotlin Gradle plugins.
    id("dev.flutter.flutter-gradle-plugin")
}

android {
    namespace = "com.example.open_car_app"
    // flutter_reactive_ble 5.6 needs 37; Flutter 3.50 defaults to 36. targetSdk
    // stays on the Flutter default.
    compileSdk = 37
    ndkVersion = flutter.ndkVersion

    compileOptions {
        // flutter_local_notifications needs the newer Java APIs on older
        // Android versions.
        isCoreLibraryDesugaringEnabled = true
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }

    defaultConfig {
        // TODO: Specify your own unique Application ID (https://developer.android.com/studio/build/application-id.html).
        applicationId = "com.example.open_car_app"
        // You can update the following values to match your application needs.
        // For more information, see: https://flutter.dev/to/review-gradle-config.
        minSdk = flutter.minSdkVersion
        targetSdk = flutter.targetSdkVersion
        versionCode = flutter.versionCode
        versionName = flutter.versionName
    }

    buildTypes {
        release {
            // TODO: Add your own signing config for the release build.
            // Signing with the debug keys for now, so `flutter run --release` works.
            signingConfig = signingConfigs.getByName("debug")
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
    coreLibraryDesugaring("com.android.tools:desugar_jdk_libs:2.1.4")
    // The background check of the last-known state (StateCheckWorker.kt).
    implementation("androidx.work:work-runtime-ktx:2.11.2")
    // RxJava 2 and RxAndroidBle are dependencies of reactive_ble_mobile, but
    // the plugin doesn't expose them to this module, so OpenCarApplication.kt
    // can only import them if they are declared here. Keep the RxAndroidBle
    // version in line with the plugin's; Gradle resolves to the higher one.
    implementation("io.reactivex.rxjava2:rxjava:2.2.21")
    implementation("com.polidea.rxandroidble2:rxandroidble:1.19.1")
}
