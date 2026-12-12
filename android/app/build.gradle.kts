plugins {
    id("com.android.application")
    id("kotlin-android")
    // The Flutter Gradle Plugin must be applied after the Android and Kotlin Gradle plugins.
    id("dev.flutter.flutter-gradle-plugin")
}

android {
    namespace = "com.adrip.pixel_launcher"
    compileSdk = flutter.compileSdkVersion
    ndkVersion = flutter.ndkVersion
    // En el teléfono (arm64) no hay NDK que corra, y Flutter agrega un CMake vacío solo para forzar que
    // se baje (lo usa para pelar símbolos). termux/setup.sh pone pixel.noNdk=true en ~/.gradle/gradle.properties.
    if (providers.gradleProperty("pixel.noNdk").isPresent) externalNativeBuild.cmake.path = null

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_11
        targetCompatibility = JavaVersion.VERSION_11
    }

    kotlinOptions {
        jvmTarget = JavaVersion.VERSION_11.toString()
    }

    defaultConfig {
        // TODO: Specify your own unique Application ID (https://developer.android.com/studio/build/application-id.html).
        applicationId = "com.adrip.pixel_launcher"
        // You can update the following values to match your application needs.
        // For more information, see: https://flutter.dev/to/review-gradle-config.
        minSdk = flutter.minSdkVersion
        targetSdk = flutter.targetSdkVersion
        versionCode = flutter.versionCode
        // Rama pc/shell-propio: las compilaciones se identifican como "Alfa N". pubspec exige semver, por eso va acá.
        versionName = "Alfa 1"
    }

    buildTypes {
        release {
            // TODO: Add your own signing config for the release build.
            // Signing with the debug keys for now, so `flutter run --release` works.
            signingConfig = signingConfigs.getByName("debug")
        }
    }
}

flutter {
    source = "../.."
}

// Shell nivel adb sin root (pestaña TERMINAL: ajustes, instalar APKs).
dependencies {
    implementation("dev.rikka.shizuku:api:13.1.5")
    implementation("dev.rikka.shizuku:provider:13.1.5")
    // TTS neuronal sin red (solo Piper). Va la 1.12.x: la 2.0 sacó espeak de Piper. El AAR se baja a mano (docs/terminal.md)
    implementation(files("libs/sherpa-onnx-1.12.40.aar"))
    // Shell propio (hito 2). libadb-android: licencia dual GPL-3.0-or-later OR Apache-2.0; se usa bajo Apache-2.0
    implementation("com.github.MuntashirAkon:libadb-android:3.1.1")
    implementation("com.github.MuntashirAkon:sun-security-android:1.1") // genera el certificado X.509
    implementation("org.conscrypt:conscrypt-android:2.5.3")              // TLS 1.3 para el emparejado
    implementation("androidx.annotation:annotation:1.9.1")
    // Test JVM del parser de ShellClient (app/src/test/kotlin)
    testImplementation("junit:junit:4.13.2")
}
