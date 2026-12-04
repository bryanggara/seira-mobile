package bot.seira.companion.ui

import android.content.Context
import android.provider.Settings
import androidx.activity.ComponentActivity
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.test.ExperimentalTestApi
import androidx.compose.ui.test.assertIsDisplayed
import androidx.compose.ui.test.hasText
import androidx.compose.ui.test.junit4.createAndroidComposeRule
import androidx.compose.ui.test.onNodeWithText
import androidx.test.core.app.ApplicationProvider
import bot.seira.companion.core.Connection
import bot.seira.companion.core.Fleet
import bot.seira.companion.core.Frame
import bot.seira.companion.core.StreamFrame
import bot.seira.companion.ui.profile.ActivityTab
import bot.seira.companion.waitFor
import java.time.Instant
import java.util.Collections
import kotlin.test.assertEquals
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
import org.robolectric.annotation.Config
import org.robolectric.annotation.GraphicsMode

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34], qualifiers = "w393dp-h852dp-xxhdpi")
@GraphicsMode(GraphicsMode.Mode.NATIVE)
@OptIn(ExperimentalTestApi::class)
class ActivityTabScopeTest {
    @get:Rule val compose = createAndroidComposeRule<ComponentActivity>()

    private lateinit var server: MockWebServer
    private lateinit var scene: WiringScene
    private val activityRequests = Collections.synchronizedList(mutableListOf<String>())
    @Volatile private var adminScopes = false

    @Before
    fun start() {
        val context = ApplicationProvider.getApplicationContext<Context>()
        Settings.Global.putFloat(context.contentResolver, Settings.Global.ANIMATOR_DURATION_SCALE, 0f)
        server = MockWebServer()
        server.dispatcher = object : Dispatcher() {
            override fun dispatch(request: RecordedRequest): MockResponse {
                val path = request.path.orEmpty()
                return when {
                    path.startsWith("/api/bots/bot-1/activity") -> {
                        activityRequests += path
                        if (adminScopes) json(activityJson()) else json("""{"error":"forbidden"}""", 403)
                    }
                    path == "/.well-known/seira/environment" || path == "/.well-known/openmausbot/environment" ->
                        json("""{"environmentId":"environment-1","label":"Fixture"}""")
                    path == "/api/routines" -> json(ROUTINES)
                    path == "/api/live/call" -> json("""{"call":null}""")
                    path.startsWith("/api/threads/") -> json("""{"messages":[],"hasMore":false}""")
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

    private fun show(scopes: List<String>) {
        adminScopes = "admin" in scopes
        val bot = bot()
        scene = WiringScene(
            connection = Connection(
                id = "fx", name = "Fixture", host = "127.0.0.1", port = server.port,
                serverEnvironmentId = "environment-1",
                serverScopes = scopes,
            ),
            fleet = Fleet(listOf(bot), emptyList()),
            events = {
                flow {
                    emit(StreamFrame(Frame.Hello(cursor = "fixture:1", resumed = false), seq = 1))
                    awaitCancellation()
                }
            },
        )
        compose.setContent {
            CompositionLocalProvider(LocalCompanion provides scene.environment) {
                CompanionTheme(darkTheme = false) {
                    val state by scene.session.state.collectAsState()
                    if (state.bot(bot.id) != null) {
                        Column(Modifier.fillMaxWidth().verticalScroll(rememberScrollState())) {
                            ActivityTab(bot = bot, onOpenChat = {})
                        }
                    }
                }
            }
        }
        compose.runOnIdle { scene.session.connect() }
        compose.waitFor { count("Now") > 0 }
    }

    private fun count(text: String) = compose.onAllNodes(hasText(text)).fetchSemanticsNodes().size

    @Test
    fun aClientOnlyPairingNeverAsksForTheActivityAndOffersNoRetry() {
        show(listOf("client"))
        compose.waitFor { count("Nightly") > 0 }
        compose.onNodeWithText("Activity needs admin access on this pairing.").assertIsDisplayed()
        assertEquals(0, count("Couldn't load the activity."))
        assertEquals(0, count("Try again"))
        assertEquals(emptyList(), activityRequests.toList())
        compose.onNodeWithText("Now").assertIsDisplayed()
        compose.onNodeWithText("Threads").assertIsDisplayed()
    }

    @Test
    fun anAdminPairingLoadsTheActivity() {
        show(listOf("admin", "client"))
        compose.waitFor { count("Searched the web") > 0 && count("Nightly") > 0 }
        assertEquals(0, count("Activity needs admin access on this pairing."))
        assertEquals(1, activityRequests.size)
        compose.onNodeWithText("Nightly").assertIsDisplayed()
    }

    private fun activityJson(): String =
        """{"rows":[{"at":"${Instant.now()}","threadId":"thread-bot-1","tool":"web_search","label":"Searched the web","outcome":"ran"}]}"""

    private fun json(body: String, code: Int = 200): MockResponse = MockResponse()
        .setResponseCode(code)
        .setHeader("Content-Type", "application/json")
        .setBody(body)

    private companion object {
        const val ROUTINES = """{"routines":[{"id":"routine-1","name":"Nightly","prompt":"Go","botId":"bot-1","runOn":"maus",""" +
            """"enabled":true,"schedule":{"type":"daily","time":"09:00","weekdays":[0,1,2,3,4,5,6]},"durationMinutes":30,""" +
            """"createdAt":0,"updatedAt":0}],"runs":[]}"""
    }
}
