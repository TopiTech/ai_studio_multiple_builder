import java.io.FileInputStream
import java.util.Properties
import org.gradle.api.GradleException

plugins {
    id("com.android.application")
    // The Flutter Gradle Plugin must be applied after the Android and Kotlin Gradle plugins.
    id("dev.flutter.flutter-gradle-plugin")
}

val keystoreProperties = Properties()
val keystorePropertiesFile = rootProject.file("key.properties")
if (keystorePropertiesFile.exists()) {
    FileInputStream(keystorePropertiesFile).use { keystoreProperties.load(it) }
}

fun releaseSigningProp(propName: String, envName: String): String? =
    keystoreProperties.getProperty(propName)?.trim()?.takeIf { it.isNotEmpty() }
        ?: System.getenv(envName)?.trim()?.takeIf { it.isNotEmpty() }

val releaseStoreFilePath = releaseSigningProp("storeFile", "ANDROID_KEYSTORE_PATH")
val releaseStorePassword = releaseSigningProp("storePassword", "ANDROID_KEYSTORE_PASSWORD")
val releaseKeyAlias = releaseSigningProp("keyAlias", "ANDROID_KEY_ALIAS")
val releaseKeyPassword = releaseSigningProp("keyPassword", "ANDROID_KEY_PASSWORD")
val releaseSigningEntries = listOf(
    "storeFile / ANDROID_KEYSTORE_PATH" to releaseStoreFilePath,
    "storePassword / ANDROID_KEYSTORE_PASSWORD" to releaseStorePassword,
    "keyAlias / ANDROID_KEY_ALIAS" to releaseKeyAlias,
    "keyPassword / ANDROID_KEY_PASSWORD" to releaseKeyPassword,
)
val missingReleaseSigningKeys = releaseSigningEntries
    .filter { it.second == null }
    .map { it.first }
val hasAnyReleaseSigningProp = missingReleaseSigningKeys.size < releaseSigningEntries.size
val hasAllReleaseSigningProps = missingReleaseSigningKeys.isEmpty()
val requireReleaseSigning =
    providers.gradleProperty("requireReleaseSigning").orNull.equals("true", ignoreCase = true)

if (hasAnyReleaseSigningProp && !hasAllReleaseSigningProps) {
    throw GradleException(
        "Incomplete release signing configuration. Missing: ${missingReleaseSigningKeys.joinToString(", ")}.",
    )
}
if (requireReleaseSigning && !hasAllReleaseSigningProps) {
    throw GradleException(
        "Release signing is required (-PrequireReleaseSigning=true), but no signing properties or ANDROID_KEYSTORE_* env vars were provided.",
    )
}
val releaseStoreFile = releaseStoreFilePath?.let { rootProject.file(it) }
if (hasAllReleaseSigningProps && (releaseStoreFile == null || !releaseStoreFile.isFile)) {
    throw GradleException(
        "Release keystore file does not exist or is not a file: ${releaseStoreFile?.path ?: releaseStoreFilePath}",
    )
}

android {
    namespace = "com.topitech.ai_studio_multiple_builder"
    compileSdk = flutter.compileSdkVersion
    ndkVersion = flutter.ndkVersion

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }

    defaultConfig {
        // TODO: Specify your own unique Application ID (https://developer.android.com/studio/build/application-id.html).
        applicationId = "com.topitech.ai_studio_multiple_builder"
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
        if (hasAllReleaseSigningProps) {
            create("release") {
                storeFile = releaseStoreFile
                storePassword = releaseStorePassword
                keyAlias = releaseKeyAlias
                keyPassword = releaseKeyPassword
            }
        }
    }

    buildTypes {
        release {
            signingConfig = if (hasAllReleaseSigningProps) {
                signingConfigs.getByName("release")
            } else {
                // Local/CI builds without key.properties or ANDROID_KEYSTORE_* fall back to debug signing.
                logger.warn(
                    "WARNING: Building release without release signing credentials; falling back to debug signing. " +
                        "Provide android/key.properties or ANDROID_KEYSTORE_* env vars, or pass -PrequireReleaseSigning=true to fail.",
                )
                signingConfigs.getByName("debug")
            }
            // Keep R8/minify disabled until flutter_inappwebview and plugin keep rules are verified on Android.
            isMinifyEnabled = false
            isShrinkResources = false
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
