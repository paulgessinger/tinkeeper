plugins {
    alias(libs.plugins.android.application)
    alias(libs.plugins.compose.compiler)
    alias(libs.plugins.kotlin.serialization)
}

android {
    namespace = "com.paulgessinger.tinkeeper"
    compileSdk {
        version = release(37) { minorApiLevel = 2 }
    }

    defaultConfig {
        applicationId = "com.paulgessinger.tinkeeper"
        minSdk = 31
        targetSdk = 37
        versionCode = 1
        versionName = "0.1"
    }

    buildTypes {
        release {
            isMinifyEnabled = true
            isShrinkResources = true
            proguardFiles(getDefaultProguardFile("proguard-android-optimize.txt"))
        }
    }

    buildFeatures {
        compose = true
        buildConfig = true
    }

    // Answers for running without a server, in debug builds only.
    sourceSets["debug"].assets.directories += "../../api/examples"
}

/** Copies `brand/packages.json` into the assets. */
abstract class CopyDrawings : DefaultTask() {
    @get:InputFile
    @get:PathSensitive(PathSensitivity.NONE)
    abstract val drawings: RegularFileProperty

    @get:OutputDirectory
    abstract val assets: DirectoryProperty

    @TaskAction
    fun copy() {
        drawings.get().asFile.copyTo(assets.file("packages.json").get().asFile, overwrite = true)
    }
}

androidComponents.onVariants { variant ->
    val name = variant.name.replaceFirstChar(Char::uppercase)
    val task = tasks.register<CopyDrawings>("copy${name}Drawings") {
        drawings = rootProject.layout.projectDirectory.file("../brand/packages.json")
    }
    variant.sources.assets?.addGeneratedSourceDirectory(task, CopyDrawings::assets)
}

// Read by the tests, so they have to run again when these change.
tasks.withType<Test>().configureEach {
    inputs.dir("../../api/examples").withPathSensitivity(PathSensitivity.NAME_ONLY)
    inputs.file("../../brand/packages.json").withPathSensitivity(PathSensitivity.NAME_ONLY)
}

dependencies {
    implementation(platform(libs.compose.bom))
    implementation(platform(libs.okhttp.bom))
    implementation(libs.activity.compose)
    implementation(libs.browser)
    implementation(libs.compose.material3)
    implementation(libs.compose.ui)
    implementation(libs.core)
    implementation(libs.coroutines.android)
    implementation(libs.navigation3.runtime)
    implementation(libs.navigation3.ui)
    implementation(libs.okhttp.coroutines)
    implementation(libs.serialization.json)

    testImplementation(libs.coroutines.test)
    testImplementation(libs.junit)
    testImplementation(libs.okhttp.mockwebserver)
}
