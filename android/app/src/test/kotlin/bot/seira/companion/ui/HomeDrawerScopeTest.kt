package bot.seira.companion.ui

import android.content.Context
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.remember
import androidx.compose.ui.MotionDurationScale
import androidx.compose.ui.test.ExperimentalTestApi
import androidx.compose.ui.test.hasAnyAncestor
import androidx.compose.ui.test.hasClickAction
import androidx.compose.ui.test.hasTestTag
import androidx.compose.ui.test.hasText
import androidx.compose.ui.test.junit4.createComposeRule
import androidx.compose.ui.test.onNodeWithTag
import androidx.compose.ui.test.onFirst
import androidx.compose.ui.test.performClick
import bot.seira.companion.core.Connection
import bot.seira.companion.core.Frame
import bot.seira.companion.core.StreamFrame
import bot.seira.companion.storage.ChatPreferences
import bot.seira.companion.ui.home.HomeShell
import bot.seira.companion.waitFor
import java.util.concurrent.ConcurrentLinkedQueue
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlinx.coroutines.awaitCancellation
import kotlinx.coroutines.flow.flow
import okhttp3.mockwebserver.Dispatcher
import okhttp3.mockwebserver.MockResponse
import okhttp3.mockwebserver.MockWebServer
import okhttp3.mockwebserver.RecordedRequest
import org.junit.After
import org.junit.Before
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.annotation.Config
import org.robolectric.annotation.GraphicsMode

/** The drawer, Settings and Computers offer the admin-only pages only to a pairing that may open them. */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34], qualifiers = "w393dp-h852dp-xxhdpi")
@GraphicsMode(GraphicsMode.Mode.NATIVE)
@OptIn(ExperimentalTestApi::class)
class HomeDrawerScopeTest {
    @get:Rule val compose = createComposeRule(
        effectContext = object : MotionDurationScale { override val scaleFactor = 0f },
    )

    private lateinit var server: MockWebServer
    private lateinit var scene: WiringScene
    private val paths = ConcurrentLinkedQueue<String>()

    @Before
    fun start() {
        server = MockWebServer()
        server.dispatcher = object : Dispatcher() {
            override fun dispatch(request: RecordedRequest): MockResponse {
                val path = request.requestUrl?.encodedPath.orEmpty()
                paths.add(path)
                return when (path) {
                    "/.well-known/seira/environment", "/.well-known/openmausbot/environment" -> MockResponse()
                        .setHeader("Content-Type", "application/json")
                        .setBody("""{"environmentId":"environment-1","label":"Fixture"}""")
                    "/api/limit-resets" -> MockResponse()
                        .setHeader("Content-Type", "application/json")
                        .setBody("""{"checkedAt":1,"engines":[{"engine":"a","name":"A","driver":"claude","usedPercent":1}]}""")
                    else -> MockResponse().setResponseCode(404)
                }
            }
        }
        server.start()
    }

    @After
    fun stop() {
        if (::scene.isInitialized) scene.session.disconnect()
        server.shutdown()
    }

    @Test
    fun aClientOnlyPairingHidesTheAdminOnlyPages() {
        openDrawer(listOf("client"))
        assertEquals(0, rows("Department memory"))
        assertEquals(0, rows("Connected apps"))
        assertEquals(0, rows("AI usage"))
        assertEquals(1, rows("Team map"))
        assertEquals(1, rows("Routine calendar"))
    }

    @Test
    fun anAdminPairingKeepsTheAdminOnlyPages() {
        openDrawer(listOf("admin", "client"))
        assertEquals(1, rows("Department memory"))
        assertEquals(1, rows("Connected apps"))
        assertEquals(1, rows("AI usage"))
        assertEquals(1, rows("Team map"))
    }

    @Test
    fun aClientOnlyPairingLeavesConnectedAppsAndAiUsageOutOfSettingsAndComputers() {
        openDrawer(listOf("client"), wholeApp = true)

        openSettings()
        assertEquals(0, count("Connected apps"))
        assertEquals(0, count("AI usage"))

        openComputers()
        assertEquals(0, count("Connected apps"))
        assertEquals(0, count("AI usage"))
        assertFalse("/api/limit-resets" in paths, "a client-only pairing asked for the admin-only AI usage")
    }

    @Test
    fun anAdminPairingKeepsConnectedAppsAndAiUsageInSettingsAndComputers() {
        openDrawer(listOf("admin", "client"), wholeApp = true)

        openSettings()
        compose.waitFor { "/api/limit-resets" in paths }
        compose.waitForIdle()
        assertEquals(1, count("Connected apps"))
        assertEquals(1, count("AI usage"))

        openComputers()
        assertEquals(1, count("Connected apps"))
        assertEquals(1, count("AI usage"))
    }

    private fun openDrawer(scopes: List<String>, wholeApp: Boolean = false) {
        val context: Context = RuntimeEnvironment.getApplication()
        context.getSharedPreferences(ChatPreferences.NAME, Context.MODE_PRIVATE).edit().clear().commit()
        scene = WiringScene(
            connection = Connection(
                id = "fx", name = "Fixture", host = "127.0.0.1", port = server.port,
                serverEnvironmentId = "environment-1",
                serverScopes = scopes,
            ),
            fleet = RosterFixture.fleet(),
            events = {
                flow {
                    emit(StreamFrame(Frame.Hello(cursor = "fixture:1", resumed = false), seq = 1))
                    awaitCancellation()
                }
            },
        )
        compose.setContent {
            val navigator = remember { CompanionNavigator() }
            val state by scene.session.state.collectAsState()
            CompositionLocalProvider(
                LocalCompanion provides scene.environment,
                LocalHomeHour provides { 9 },
            ) {
                CompanionTheme(darkTheme = false) {
                    if (state.bots.isNotEmpty()) {
                        if (wholeApp) {
                            PairedScreen(resolution = null, bondGeneration = 0, onCommit = { _, _ -> })
                        } else {
                            HomeShell(navigator)
                        }
                    }
                }
            }
        }
        compose.runOnIdle { scene.session.connect() }
        compose.waitFor { compose.onAllNodes(hasTestTag("home-menu")).fetchSemanticsNodes().isNotEmpty() }
        compose.onNodeWithTag("home-menu").performClick()
        compose.waitFor { rows("Team map") > 0 }
    }

    private fun openSettings() {
        compose.onNodeWithTag("home-drawer-settings").performClick()
        compose.waitFor { count("Your computer") > 0 }
    }

    private fun openComputers() {
        compose.onAllNodes(hasText("Fixture") and hasClickAction()).onFirst().performClick()
        compose.waitFor { compose.onAllNodes(hasTestTag("computers-screen")).fetchSemanticsNodes().isNotEmpty() }
    }

    private fun count(label: String): Int = compose.onAllNodes(hasText(label)).fetchSemanticsNodes().size

    private fun rows(label: String): Int = compose
        .onAllNodes(hasText(label) and hasAnyAncestor(hasTestTag("home-drawer")))
        .fetchSemanticsNodes()
        .size
}
