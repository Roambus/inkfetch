import java.util.Properties

plugins {
    id("com.android.application")
    // The Flutter Gradle Plugin must be applied after the Android and Kotlin Gradle plugins.
    id("dev.flutter.flutter-gradle-plugin")
}

// 发布签名从 android/key.properties 读取（该文件不提交到仓库）。
// 缺少该文件、或其中指向的 keystore 已随项目迁移/丢失时回退到 debug 签名，
// 保证本地 `flutter run --release` 与测试构建仍可用，而不会被
// validateSigningRelease 直接卡死。
val keystoreProperties = Properties()
val keystorePropertiesFile = rootProject.file("key.properties")
var configuredStoreFile: File? = null
if (keystorePropertiesFile.exists()) {
    keystorePropertiesFile.inputStream().use { keystoreProperties.load(it) }
    val storePath = keystoreProperties.getProperty("storeFile")?.trim()
    if (!storePath.isNullOrEmpty()) {
        val rawStoreFile = File(storePath)
        // 兼容三种写法：绝对路径、相对 android/ 目录（如 inkfetch-release.jks）
        // 以及 Flutter 旧模板相对 android/app/ 目录（如 ../inkfetch-release.jks）。
        // 项目从 C: 迁移到 E: 后旧绝对路径失效，曾长期悄悄回退 debug 签名。
        val candidates = if (rawStoreFile.isAbsolute) {
            listOf(rawStoreFile)
        } else {
            listOf(rootProject.file(storePath), file(storePath))
        }
        configuredStoreFile = candidates.firstOrNull { it.exists() } ?: candidates.first()
    }
}
val releaseStoreFile = configuredStoreFile?.takeIf { it.exists() }
val hasReleaseKeystore = releaseStoreFile != null
val missingStoreFile = configuredStoreFile
if (missingStoreFile != null && !hasReleaseKeystore) {
    logger.warn(
        "InkFetch: release keystore not found at ${missingStoreFile.absolutePath}; " +
            "falling back to debug signing. Fix storeFile in android/key.properties."
    )
}

android {
    namespace = "app.inkfetch.downloader"
    compileSdk = flutter.compileSdkVersion

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }

    defaultConfig {
        applicationId = "app.inkfetch.downloader"
        minSdk = 24
        targetSdk = flutter.targetSdkVersion
        // Uses the version code from pubspec.yaml. When using split APKs, 1000 * ABI_VERSION
        // is added automatically by Flutter. (https://developer.android.com/studio/build/configure-apk-splits#configure-APK-versions)
        // You can force using the value of versionCode by specifying the `-P force-version-code-ignoring-abi=true`
        // flag during build.
        versionCode = flutter.versionCode
        versionName = flutter.versionName
    }

    signingConfigs {
        if (hasReleaseKeystore) {
            create("release") {
                storeFile = releaseStoreFile
                storePassword = keystoreProperties.getProperty("storePassword")
                keyAlias = keystoreProperties.getProperty("keyAlias")
                keyPassword = keystoreProperties.getProperty("keyPassword")
            }
        }
    }

    buildTypes {
        release {
            signingConfig = if (hasReleaseKeystore) {
                signingConfigs.getByName("release")
            } else {
                signingConfigs.getByName("debug")
            }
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

dependencies {
    implementation("androidx.core:core-ktx:1.13.1")
}

flutter {
    source = "../.."
}
