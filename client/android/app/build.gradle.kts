import java.util.Properties

plugins {
    id("com.android.application")
    // The Flutter Gradle Plugin must be applied after the Android and Kotlin Gradle plugins.
    id("dev.flutter.flutter-gradle-plugin")
}

// 发布签名：android/key.properties 指向本机的签名库（两者都不进仓库，见 android/.gitignore）。
// 没有这个文件时（例如别人自己构建），release 包退回调试签名，照样能装。
val signing = Properties().apply {
    val file = rootProject.file("key.properties")
    if (file.isFile) file.inputStream().use { load(it) }
}
val hasReleaseKey = signing.getProperty("storeFile")?.let { file(it).isFile } == true

android {
    namespace = "io.github.gurara_nya.agents"
    compileSdk = flutter.compileSdkVersion
    // 没有原生代码，不需要 NDK。

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }

    defaultConfig {
        applicationId = "io.github.gurara_nya.agents"
        minSdk = flutter.minSdkVersion
        targetSdk = flutter.targetSdkVersion
        versionCode = flutter.versionCode
        versionName = flutter.versionName
        manifestPlaceholders["appLabel"] = "Agents"
    }

    signingConfigs {
        if (hasReleaseKey) {
            create("release") {
                storeFile = file(signing.getProperty("storeFile"))
                storePassword = signing.getProperty("storePassword")
                keyAlias = signing.getProperty("keyAlias")
                keyPassword = signing.getProperty("keyPassword")
            }
        }
    }

    buildTypes {
        debug {
            // 调试版（flutter run / VS Code F5）用单独的包名，能和正式签名的 APK 同时装在手机上，互不覆盖。
            applicationIdSuffix = ".debug"
            manifestPlaceholders["appLabel"] = "Agents 调试版"
        }
        release {
            signingConfig = signingConfigs.getByName(if (hasReleaseKey) "release" else "debug")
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
    // FileProvider：把下载好的新版 APK 交给系统安装程序。
    implementation("androidx.core:core:1.13.1")
}
