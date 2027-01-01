import java.util.Base64

plugins {
    id("com.android.application")
    // The Flutter Gradle Plugin must be applied after the Android and Kotlin Gradle plugins.
    id("dev.flutter.flutter-gradle-plugin")
}

// CI explicitly selects a signer; ordinary local builds retain the existing debug-key behavior.
val ciSigningMode = System.getenv("LR_ANDROID_SIGNING_MODE")
fun ciSigningValue(name: String): String =
    System.getenv(name)?.takeIf { it.isNotBlank() }
        ?: error("Explicit CI signing requires $name")
if (ciSigningMode != null) {
    require(ciSigningMode in listOf("test", "release")) { "Unknown CI signing mode" }
}

// Distribution switches, all given as --dart-define (the Dart side reads the same ones; Flutter hands them to Gradle as
// base64 in -Pdart-defines). None given: the GitHub APK as before.
// - LR_STORE=true: an app-store build: no self-update, no REQUEST_INSTALL_PACKAGES or REQUEST_IGNORE_BATTERY_OPTIMIZATIONS
//   (src/store/AndroidManifest.xml), leftovers uploaded only from 上传's button.
// - LR_FDROID=true: the F-Droid build: no self-update and no REQUEST_INSTALL_PACKAGES (src/fdroid/AndroidManifest.xml),
//   everything else as the GitHub APK.
// - LR_APPLICATION_ID=com.example.app: the package name in place of com.suyiiyii.alldayrec.
val dartDefines = (findProperty("dart-defines") as String?).orEmpty().split(",").filter { it.isNotEmpty() }
    .map { String(Base64.getDecoder().decode(it)) }.associate { it.substringBefore("=") to it.substringAfter("=") }
val store = dartDefines["LR_STORE"] == "true"
val fdroid = dartDefines["LR_FDROID"] == "true"
require(!(store && fdroid)) { "LR_STORE and LR_FDROID are different builds: give one" }
val repoRootPath = rootProject.projectDir.parentFile.parentFile.absolutePath
val appRootPath = rootProject.projectDir.parentFile.absolutePath

android {
    namespace = "com.suyiiyii.live_record"
    compileSdk = 37
    compileSdkMinor = 0  // the SDK repository ships 37 as "android-37.0" only; plain 37 asks for "android-37"
    ndkVersion = flutter.ndkVersion

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }

    defaultConfig {
        applicationId = dartDefines["LR_APPLICATION_ID"]?.takeIf { it.isNotBlank() } ?: "com.suyiiyii.alldayrec"
        // You can update the following values to match your application needs.
        // For more information, see: https://flutter.dev/to/review-gradle-config.
        minSdk = 29
        targetSdk = 37
        // Uses the version code from pubspec.yaml. When using split APKs, 1000 * ABI_VERSION
        // is added automatically by Flutter. (https://developer.android.com/studio/build/configure-apk-splits#configure-APK-versions)
        // You can force using the value of versionCode by specifying the `-P force-version-code-ignoring-abi=true`
        // flag during build.
        versionCode = flutter.versionCode
        versionName = flutter.versionName
        buildConfigField("boolean", "STORE", "$store")
        buildConfigField("boolean", "SELF_UPDATE", "${!store && !fdroid}")
        // Strip build-machine paths from any NDK C/C++ debug info (DIF) built locally or in CI.
        externalNativeBuild {
            cmake {
                cFlags("-fdebug-prefix-map=$appRootPath=alldayrec/app", "-fdebug-prefix-map=$repoRootPath=alldayrec")
                cppFlags("-fdebug-prefix-map=$appRootPath=alldayrec/app", "-fdebug-prefix-map=$repoRootPath=alldayrec")
            }
            ndkBuild {
                cFlags("-fdebug-prefix-map=$appRootPath=alldayrec/app", "-fdebug-prefix-map=$repoRootPath=alldayrec")
                cppFlags("-fdebug-prefix-map=$appRootPath=alldayrec/app", "-fdebug-prefix-map=$repoRootPath=alldayrec")
            }
        }
    }

    buildFeatures {
        buildConfig = true  // BuildConfig.STORE, SELF_UPDATE
    }

    // these builds' manifests take permissions out: a build type's manifest outranks main's and the plugins'
    val channel = if (store) "store" else if (fdroid) "fdroid" else null
    if (channel != null) sourceSets.configureEach { if (name in setOf("debug", "profile", "release")) manifest.srcFile("src/$channel/AndroidManifest.xml") }

    // no dependency list encrypted to Google in the APK's signature: F-Droid refuses an APK with one
    dependenciesInfo { includeInApk = false }

    signingConfigs {
        // The installed app was first signed with another Mac's debug key; an update must carry the same key or it
        // cannot install over it (and an uninstall drops the pieces not yet sent). That key lives here, outside git.
        getByName("debug") {
            val ks = file(System.getProperty("user.home") + "/.android/live-record-debug.keystore")
            if (ks.exists()) storeFile = ks
        }
        if (ciSigningMode != null) {
            create("ci") {
                storeFile = file(ciSigningValue("LR_ANDROID_KEYSTORE_PATH"))
                storePassword = ciSigningValue("ANDROID_KEYSTORE_PASSWORD")
                keyAlias = ciSigningValue("ANDROID_KEY_ALIAS")
                keyPassword = ciSigningValue("ANDROID_KEY_PASSWORD")
            }
        }
    }

    testOptions {
        unitTests.isReturnDefaultValues = true  // android.util.Log in the code the JVM tests drive
    }

    buildTypes {
        release {
            signingConfig = signingConfigs.getByName(if (ciSigningMode != null) "ci" else "debug")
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

android.sourceSets.getByName("test").resources.srcDir("../../../fixtures")

dependencies {
    implementation("com.squareup.okhttp3:okhttp:4.12.0")
    implementation("com.google.crypto.tink:tink-android:1.15.0")
    implementation("com.google.zxing:core:3.5.4")
    implementation("androidx.camera:camera-camera2:1.6.1")
    implementation("androidx.camera:camera-lifecycle:1.6.1")
    implementation("androidx.camera:camera-view:1.6.1")
    implementation("no.nordicsemi.android:dfu:2.5.0")  // firmware updates over Bluetooth (legacy DFU, Adafruit bootloader)
    testImplementation("junit:junit:4.13.2")
    testImplementation("org.json:json:20240303")
}
