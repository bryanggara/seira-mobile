import com.android.build.api.artifact.SingleArtifact
import java.util.Properties
import javax.xml.parsers.DocumentBuilderFactory
import org.w3c.dom.Element

plugins {
    id("com.android.application")
    kotlin("plugin.compose")
    kotlin("plugin.serialization")
    id("org.gradle.test-retry")
}

// Remote push needs the Firebase client config of the maintainer's project. It
// stays out of git (see .gitignore): a maintainer copies `google-services.json`
// into `android/app/` before a release build. Without it the Google services
// plugin is not applied, `REMOTE_PUSH` is false, and the app calls no Firebase
// API, so a fork or a CI run builds and tests without any secret.
private val hasGoogleServices = file("google-services.json").isFile
if (hasGoogleServices) apply(plugin = "com.google.gms.google-services")

// The release signing key belongs to the maintainer and never enters this
// repository. It reaches a build from one of two places outside version
// control:
//
//   * `android/keystore.properties` — gitignored, for signing by hand. Four
//     keys: `storeFile` (a path, absolute or relative to `android/`),
//     `storePassword`, `keyAlias`, and optionally `keyPassword`.
//   * the environment — for CI, where the material arrives as secrets:
//     SEIRA_KEYSTORE_FILE, SEIRA_KEYSTORE_PASSWORD,
//     SEIRA_KEY_ALIAS, and optionally SEIRA_KEY_PASSWORD.
//
// The environment wins over the file, so a runner cannot silently inherit a
// stale `keystore.properties` left behind in a cached workspace.
//
// When none of it is present the release build is unsigned, and that is a
// supported outcome rather than a degraded one: `assembleRelease` writes
// `app-release-unsigned.apk` for the maintainer to sign with his own key on his
// own machine. A signed build writes `app-release.apk` instead, so the filename
// alone says which of the two happened.
private val keystoreProperties = Properties().apply {
    val file = rootProject.file("keystore.properties")
    if (file.isFile) file.inputStream().use(::load)
}

// Up to 1.2.1 the environment names began with OPENMAUSBOT_ instead of SEIRA_.
// A host that still sets them meant to sign this build. Without this check the
// build would come out unsigned, or signed with a stale `keystore.properties`.
// It stops instead, and it never reads the retired values.
private val retiredSigningVariables = listOf(
    "OPENMAUSBOT_KEYSTORE_FILE",
    "OPENMAUSBOT_KEYSTORE_PASSWORD",
    "OPENMAUSBOT_KEY_ALIAS",
    "OPENMAUSBOT_KEY_PASSWORD",
).filter { !System.getenv(it).isNullOrBlank() }
if (retiredSigningVariables.isNotEmpty()) {
    error(
        retiredSigningVariables.joinToString(
            prefix = "Release signing variables were renamed. Use ",
            separator = ", ",
            postfix = ", and unset the old names.",
        ) { "SEIRA_${it.removePrefix("OPENMAUSBOT_")} instead of $it" }
    )
}

private fun signingMaterial(property: String, environment: String): String? =
    (System.getenv(environment) ?: keystoreProperties.getProperty(property))
        ?.takeIf(String::isNotBlank)

private val storeFilePath = signingMaterial("storeFile", "SEIRA_KEYSTORE_FILE")
private val storePasswordValue = signingMaterial("storePassword", "SEIRA_KEYSTORE_PASSWORD")
private val keyAliasValue = signingMaterial("keyAlias", "SEIRA_KEY_ALIAS")
// A PKCS12 keystore — keytool's default since JDK 9, and what `-storetype PKCS12`
// produces — holds one password for the store and the key alike, so the key
// password may be left out rather than repeated.
private val keyPasswordValue =
    signingMaterial("keyPassword", "SEIRA_KEY_PASSWORD") ?: storePasswordValue

// All three required values, or none of them. A build handed some of them is a
// build somebody meant to sign, and answering that with an unsigned APK would
// hand back something that looks finished and cannot be published. It stops here
// instead, naming what is missing.
private val releaseSigningMaterial = mapOf(
    "storeFile / SEIRA_KEYSTORE_FILE" to storeFilePath,
    "storePassword / SEIRA_KEYSTORE_PASSWORD" to storePasswordValue,
    "keyAlias / SEIRA_KEY_ALIAS" to keyAliasValue,
)
private val releaseKeystore: java.io.File? = when {
    releaseSigningMaterial.values.all { it == null } -> null
    releaseSigningMaterial.values.any { it == null } -> error(
        releaseSigningMaterial.filterValues { it == null }.keys.joinToString(
            prefix = "Release signing is half-configured. Missing: ",
            separator = ", ",
            postfix = ". Supply all of it, or none of it for an unsigned build.",
        )
    )
    else -> rootProject.file(storeFilePath!!).also {
        if (!it.isFile) error("Release keystore not found at ${it.absolutePath}.")
    }
}

// The one line to edit at a release. `versionCode` is derived from it below, so
// there is no second number to bump and no way to build a new version under a
// code the Play Store has already accepted.
private val appVersionName = "1.5.0"

// Play orders uploads by `versionCode` alone and refuses one it has already
// seen, so the code has to rise whenever the name does — and rise in the
// direction a human reads the name. MAJOR * 10000 + MINOR * 100 + PATCH does
// that for any `X.Y.Z` with each part in 0..99: 1.0.0 is 10000, 1.0.1 is 10001,
// 1.2.0 is 10200, 2.0.0 is 20000. A name outside that shape fails the build
// rather than resolving to some number nobody chose.
//
// Nothing has shipped under `versionCode = 1`, so opening at 10000 costs
// nothing; it could not be undone later, because an installer refuses to
// replace an app with a lower code and Play refuses the upload outright.
private val appVersionCode = run {
    val parts = appVersionName.split(".").map { it.toIntOrNull() ?: -1 }
    check(parts.size == 3 && parts.all { it in 0..99 }) {
        "versionName must be MAJOR.MINOR.PATCH with each part in 0..99 for a " +
            "versionCode to be derived from it; got \"$appVersionName\"."
    }
    parts[0] * 10_000 + parts[1] * 100 + parts[2]
}

android {
    namespace = "bot.seira.companion"
    compileSdk = 37

    defaultConfig {
        applicationId = "bot.seira.companion"
        minSdk = 26
        targetSdk = 37
        versionCode = appVersionCode
        versionName = appVersionName
        buildConfigField("boolean", "LIVE_CALLS", "true")
        buildConfigField("boolean", "ALWAYS_ON", "true")
        buildConfigField("boolean", "REMOTE_PUSH", hasGoogleServices.toString())
        buildConfigField("boolean", "IN_APP_UPDATES", "false")
    }

    signingConfigs {
        // Created only when the material above resolved. Absent otherwise, which
        // is what leaves `release` unsigned.
        if (releaseKeystore != null) {
            create("release") {
                storeFile = releaseKeystore
                storePassword = storePasswordValue
                keyAlias = keyAliasValue
                keyPassword = keyPasswordValue
                // v2 covers every device this app runs on (minSdk 26), and v3
                // is what makes the key rotatable later — without a v3 block in
                // the APK there is no signing lineage for a new key to prove it
                // descends from the old one. AGP leaves v3 off by default;
                // `apksigner sign` turns it on by default, so setting it here is
                // what keeps a Gradle-signed release byte-for-byte comparable to
                // one the maintainer signs by hand. v1 stays off: it is JAR
                // signing, for Android 6 and below, which minSdk already excludes.
                enableV2Signing = true
                enableV3Signing = true
            }
        }
    }

    buildTypes {
        create("preview") {
            initWith(getByName("debug"))
            applicationIdSuffix = ".preview"
            versionNameSuffix = "-threads-preview"
            matchingFallbacks += "debug"
            // Reuse Gradle's local debug key; this package installs alongside
            // the separately signed release and keeps its own pairing/data.
            signingConfig = signingConfigs.getByName("debug")
        }
        release {
            // The Play listing offers no calls, and a microphone foreground
            // service needs a Play declaration. Release leaves calls out.
            // Always-on stays out too: no listing claim, and its foreground
            // service needs its own declaration.
            buildConfigField("boolean", "LIVE_CALLS", "false")
            buildConfigField("boolean", "ALWAYS_ON", "false")
            // Only Play can install an update, and only release is on Play.
            buildConfigField("boolean", "IN_APP_UPDATES", "true")
            // Null whenever no signing material was supplied — the unsigned
            // handover build — and the "release" config whenever it was.
            signingConfig = signingConfigs.findByName("release")

            // Google Play warns on a release without R8 ("DEX code optimization
            // below our threshold"). A unit test cannot find a missing keep
            // rule: verify each change to these rules with
            // docs/verification/android-release-r8.md.
            isMinifyEnabled = true
            isShrinkResources = true
            proguardFiles(
                getDefaultProguardFile("proguard-android-optimize.txt"),
                "proguard-rules.pro",
            )
        }
    }

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }

    androidResources {
        generateLocaleConfig = true
    }

    buildFeatures {
        buildConfig = true
        compose = true
    }

    packaging {
        resources {
            excludes += "/META-INF/{AL2.0,LGPL2.1}"
        }
    }

    testOptions {
        unitTests {
            // Robolectric needs the merged manifest and the compiled resources
            // to stand a real Android runtime up inside the JVM suite. Only the
            // handful of tests that mount a composition ask for it; the rest of
            // the suite never loads Robolectric at all.
            isIncludeAndroidResources = true
            // Composition tests render real frames, and the conversation screen
            // in particular drives enough of them that the Gradle default heap
            // runs out before the swipe being tested can land.
            all { test ->
                test.maxHeapSize = "2g"
                // Robolectric 4.16.1 downloads android-all with its own client,
                // outside Gradle. Point it at the mirror that settings.gradle.kts uses.
                test.systemProperty("robolectric.dependency.repo.id", "central-mirror")
                test.systemProperty(
                    "robolectric.dependency.repo.url",
                    "https://maven-central.storage-download.googleapis.com/maven2/",
                )
            }
        }
    }
}

kotlin {
    jvmToolchain(17)
}

// A build with LIVE_CALLS false (the Play build) must not offer the Talk
// shortcut or the Talk tile, because the listing declares no calls. The other
// builds keep both. The launcher alias must stay, or icons that phones pinned
// before 1.2.2 stop working. This reads the merged manifest of the variant.
abstract class VerifyLauncherManifest : DefaultTask() {
    @get:InputFile
    @get:PathSensitive(PathSensitivity.NONE)
    abstract val manifest: RegularFileProperty

    @get:Input
    abstract val liveCalls: Property<Boolean>

    @TaskAction
    fun verify() {
        val ns = "http://schemas.android.com/apk/res/android"
        val document = DocumentBuilderFactory.newInstance()
            .apply { isNamespaceAware = true }
            .newDocumentBuilder()
            .parse(manifest.get().asFile)
        fun elements(tag: String) = document.getElementsByTagName(tag)
            .let { nodes -> (0 until nodes.length).map { nodes.item(it) as Element } }
        fun Element.name() = getAttributeNS(ns, "name")

        val alias = elements("activity-alias").singleOrNull { it.name() == LEGACY_LAUNCHER }
            ?: throw GradleException("The launcher alias $LEGACY_LAUNCHER is missing.")
        val categories = alias.getElementsByTagName("category")
        if ((0 until categories.length).none { (categories.item(it) as Element).name() == "android.intent.category.LAUNCHER" }) {
            throw GradleException("The launcher alias $LEGACY_LAUNCHER has no LAUNCHER category.")
        }

        val shortcutHosts = elements("meta-data")
            .filter { it.name() == "android.app.shortcuts" }
            .map { (it.parentNode as Element).name() }
        val expectedHosts = if (liveCalls.get()) listOf(LEGACY_LAUNCHER) else emptyList()
        if (shortcutHosts != expectedHosts) {
            throw GradleException("Static shortcuts are on $shortcutHosts. Expected $expectedHosts.")
        }

        val talkTile = elements("service").any { it.name().endsWith(".tile.TalkTileService") }
        if (talkTile != liveCalls.get()) {
            throw GradleException("TalkTileService is ${if (talkTile) "present" else "missing"} with LIVE_CALLS ${liveCalls.get()}.")
        }
    }

    private companion object {
        const val LEGACY_LAUNCHER = "com.openmausbot.companion.MainActivity"
    }
}

androidComponents {
    onVariants { variant ->
        val suffix = variant.name.replaceFirstChar(Char::uppercase)
        val verify = tasks.register<VerifyLauncherManifest>("verify${suffix}LauncherManifest") {
            manifest.set(variant.artifacts.get(SingleArtifact.MERGED_MANIFEST))
            liveCalls.set(
                variant.buildConfigFields!!.getting("LIVE_CALLS").map { it.value.toString() == "true" },
            )
        }
        tasks.matching { it.name == "assemble$suffix" || it.name == "bundle$suffix" }
            .configureEach { dependsOn(verify) }
    }
}

dependencies {
    implementation(project(":core"))
    // Live calls: a prebuilt libwebrtc (BSD-3), the phone's own audio path to
    // OpenAI GPT-Live. Only `audio/WebRtcLiveCallTransport.kt` may import
    // `org.webrtc` (LiveCallNativeIsolationTest pins it), so the JVM suite
    // never loads libjingle_peerconnection_so. Measured 2026-09-25: +53 MB on
    // the universal debug APK (four ABIs); +12 MB on an arm64 phone.
    implementation("io.github.webrtc-sdk:android:150.7871.01")

    val composeBom = platform("androidx.compose:compose-bom:2025.10.01")
    implementation(composeBom)
    implementation("androidx.compose.ui:ui")
    implementation("androidx.compose.material3:material3")
    // Part of Compose, version-managed by the BOM above: the ~40 icons in the
    // core set cover all but one glyph these screens draw, and that one — the
    // display in the chat header — is a vector in `res/drawable`. The
    // `-extended` artifact is deliberately not used: it is thousands of vectors
    // for a handful of uses.
    implementation("androidx.compose.material:material-icons-core")
    // Already on the classpath through material3; declared because the chat's +
    // sheet and the composer's + use `AnimatedVisibility` and `animateFloatAsState`
    // directly, and a direct use deserves a direct dependency.
    implementation("androidx.compose.animation:animation")
    implementation("androidx.activity:activity-compose:1.11.0")
    implementation("androidx.lifecycle:lifecycle-runtime-ktx:2.9.4")
    implementation("androidx.lifecycle:lifecycle-process:2.9.4")
    implementation("androidx.lifecycle:lifecycle-runtime-compose:2.9.4")
    implementation("androidx.datastore:datastore-preferences:1.1.7")
    implementation("androidx.security:security-crypto:1.1.0-alpha07")
    implementation("org.jetbrains.kotlinx:kotlinx-coroutines-android:1.10.2")
    implementation("androidx.core:core-ktx:1.17.0")
    implementation("androidx.core:core-splashscreen:1.0.1")
    // Share inbound: apply EXIF orientation while downsampling shared photos.
    implementation("androidx.exifinterface:exifinterface:1.3.7")

    // Play in-app updates. 2.1.0 is the newest release; targetSdk 34 and up
    // needs 2.1.0 or later. It ships its own consumer R8 rules.
    implementation("com.google.android.play:app-update-ktx:2.1.0")

    // Chrome Custom Tabs, the Android counterpart of the SFSafariViewController iOS
    // uses: a hardened browser process with its own visible origin and cookie jar,
    // for sign-in pages. ~200 KB, no transitive weight beyond androidx.core.
    implementation("androidx.browser:browser:1.9.0")

    // The host page that shows a bot's page: a web view whose only bridge is a message listener bound to the
    // bundled page's origin, which no JavaScript interface object can give.
    implementation("androidx.webkit:webkit:1.18.0")

    // Remote push: Firebase Cloud Messaging only. The BoM pins the one artifact.
    implementation(platform("com.google.firebase:firebase-bom:35.2.0"))
    implementation("com.google.firebase:firebase-messaging")

    // Pairing QR scanner. CameraX gives the preview and frame pipeline; ML Kit's
    // *bundled* barcode model reads them. Bundled rather than the Play-services
    // variants (`play-services-code-scanner` / unbundled ML Kit) because pairing
    // happens on a LAN, often on a phone whose Google Play services cannot be
    // assumed — a scanner that needs a module download at the moment a two-minute
    // pairing window is open is a scanner that fails when it matters. It also
    // keeps the confirm-before-pair step in this process, where the app can show
    // the computer's name and address before anything is redeemed (§6).
    // Cost, measured on this APK: libbarhopper_v3.so is 4.95 MB per ABI plus
    // 0.88 MB of model assets — call it 6 MB on a device, since an app bundle
    // ships one ABI. That is the price of scanning without Play services; the
    // lever if it ever matters is `play-services-mlkit-barcode-scanning`, which
    // is a few hundred KB and downloads the model on demand. Scanning is
    // restricted to FORMAT_QR_CODE.
    implementation("androidx.camera:camera-core:1.5.0")
    implementation("androidx.camera:camera-camera2:1.5.0")
    implementation("androidx.camera:camera-lifecycle:1.5.0")
    implementation("androidx.camera:camera-view:1.5.0")
    implementation("com.google.mlkit:barcode-scanning:17.3.0")

    // Home screen widget. Glance draws RemoteViews from Compose-style code; it
    // runs in this process and reads a snapshot file, never the live session.
    // WorkManager (a Glance dependency) schedules the redraw when content ages.
    implementation("androidx.glance:glance-appwidget:1.2.0")
    implementation("androidx.glance:glance-material3:1.2.0")
    implementation("androidx.work:work-runtime-ktx:2.10.0")

    testImplementation("org.jetbrains.kotlin:kotlin-test-junit:2.2.21")
    testImplementation("org.jetbrains.kotlinx:kotlinx-coroutines-test:1.10.2")
    testImplementation("junit:junit:4.13.2")
    // The approval card's two buttons are only correct in what they put on the
    // wire — one standing grant, one answer, never two grants — so the test that
    // pins them drives a real Session against a real socket rather than a stub
    // that could agree with the wrong thing. Same server the :core tests use.
    testImplementation("com.squareup.okhttp3:mockwebserver:4.12.0")
    // The table card is only correct in the *order* a screen reader walks it,
    // and that order lives in the semantics tree — not in any value a pure
    // function could return. Robolectric stands the Android runtime up in the
    // JVM suite so `createComposeRule` can mount the card and the test can read
    // the tree it actually produces; without it the assertion would be about a
    // list the composable is free to ignore.
    testImplementation("org.robolectric:robolectric:4.16.1")
    testImplementation(composeBom)
    testImplementation("androidx.glance:glance-appwidget-testing:1.2.0")
    testImplementation("androidx.compose.ui:ui-test-junit4")
    debugImplementation(composeBom)
    debugImplementation("androidx.compose.ui:ui-test-manifest")
}

// On CI a failed test runs again, up to two times, so the report shows
// whether the failure repeats. A failure on the first attempt still fails the
// build: a retry must not hide an intermittent defect.
tasks.withType<Test>().configureEach {
    retry {
        if (providers.environmentVariable("CI").orNull == "true") {
            maxRetries.set(2)
            maxFailures.set(10)
        }
        failOnPassedAfterRetry.set(true)
    }
}
