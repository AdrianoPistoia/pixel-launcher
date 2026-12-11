plugins { id("com.android.application") }

android {
    namespace = "ar.spike.adb"
    compileSdk = 36
    defaultConfig {
        applicationId = (project.findProperty("appId") as String?) ?: "ar.spike.adb"
        minSdk = 30
        targetSdk = 36
        versionCode = 1
        versionName = "0.1"
    }
    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }
}

dependencies {
    // libadb-android: licencia dual GPL-3.0-or-later OR Apache-2.0 (verificado en su README)
    implementation("com.github.MuntashirAkon:libadb-android:3.1.1")
    implementation("com.github.MuntashirAkon:sun-security-android:1.1") // genera el certificado X.509
    implementation("org.conscrypt:conscrypt-android:2.5.3")              // TLS 1.3 para el emparejado
    implementation("androidx.annotation:annotation:1.9.1")
}
