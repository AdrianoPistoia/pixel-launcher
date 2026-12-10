pluginManagement {
    repositories { google(); mavenCentral(); gradlePluginPortal() }
}
dependencyResolutionManagement {
    repositories { google(); mavenCentral(); maven { url = uri("https://jitpack.io") } }
}
plugins { id("com.android.application") version "8.9.1" apply false }
rootProject.name = "s1-adb"
include(":app")
