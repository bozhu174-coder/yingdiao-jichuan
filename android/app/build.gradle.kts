plugins {
    id("com.android.application")
    id("org.jetbrains.kotlin.android")
}

android {
    namespace = "com.evelyn.ztransfer"
    compileSdk = 35
    buildToolsVersion = "35.0.0"

    defaultConfig {
        applicationId = "com.evelyn.ztransfer"
        minSdk = 26
        targetSdk = 35
        versionCode = 9
        versionName = "1.5分享正式版"
    }

    signingConfigs {
        create("release") {
            // Formal release keystore lives in the project root (see README);
            // override via env vars when building elsewhere.
            storeFile = file(System.getenv("ZT_KEYSTORE") ?: "../release.keystore")
            storePassword = System.getenv("ZT_KEYSTORE_PASSWORD") ?: ""
            keyAlias = System.getenv("ZT_KEY_ALIAS") ?: "ztransfer"
            keyPassword = System.getenv("ZT_KEY_PASSWORD") ?: ""
        }
    }
    buildTypes {
        release {
            signingConfig = signingConfigs.getByName("release")
            isMinifyEnabled = false
            proguardFiles(
                getDefaultProguardFile("proguard-android-optimize.txt"),
                "proguard-rules.pro"
            )
        }
    }
    lint {
        // Offline build environment has no lint artifacts; compile +
        // packaging + aapt/apksigner verification are the release gate.
        checkReleaseBuilds = false
    }
    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }
    kotlinOptions {
        jvmTarget = "17"
    }
}

dependencies {
    // Only external dependency: RecyclerView for the photo / preset grids.
    // Everything else is Android framework (Views, UsbManager, MediaStore, sockets).
    implementation("androidx.recyclerview:recyclerview:1.3.2")
    implementation("androidx.core:core:1.7.0")
}
