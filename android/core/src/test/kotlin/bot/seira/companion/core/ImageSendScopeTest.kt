package bot.seira.companion.core

import java.util.concurrent.CopyOnWriteArrayList
import kotlin.test.AfterTest
import kotlin.test.BeforeTest
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFailsWith
import kotlin.test.assertFalse
import kotlin.test.assertNull
import kotlin.test.assertTrue
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.flow.emptyFlow
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.test.TestScope
import kotlinx.coroutines.test.runTest
import okhttp3.mockwebserver.Dispatcher
import okhttp3.mockwebserver.MockResponse
import okhttp3.mockwebserver.MockWebServer
import okhttp3.mockwebserver.RecordedRequest

@OptIn(ExperimentalCoroutinesApi::class)
class ImageSendScopeTest {
    private lateinit var server: MockWebServer
    private val paths = CopyOnWriteArrayList<String>()
    @Volatile
    private var instancesResponse: MockResponse = json("""{"instances":[]}""")

    @BeforeTest
    fun setUp() {
        server = MockWebServer()
        server.dispatcher = object : Dispatcher() {
            override fun dispatch(request: RecordedRequest): MockResponse {
                val path = request.path.orEmpty()
                // A server pairing checks the server's identity before each action.
                if (path in DesktopWireIds.ENVIRONMENT_PATHS) {
                    return json("""{"environmentId":"env","label":"Fixture"}""")
                }
                paths += path
                return when {
                    path == "/api/instances" -> instancesResponse
                    path.startsWith("/api/attachments") ->
                        json("""{"path":"/srv/attachments/photo.png","mime":"image/png","bytes":4}""", 201)
                    path == "/api/bots/b1/messages" -> json("{}")
                    else -> json("""{"error":"not found"}""", 404)
                }
            }
        }
        server.start()
    }

    @AfterTest
    fun tearDown() {
        server.shutdown()
    }

    @Test
    fun aClientScopeSessionSendsAnImageWithoutReadingTheInstanceList() = runTest {
        val session = session(clientScope())

        assertTrue(session.send("Look", listOf(image()), Chat.BotChat(bot())))

        val sent = paths.map { it.substringBefore('?') }
        assertFalse("/api/instances" in sent)
        assertTrue(sent.indexOf("/api/attachments") in 0 until sent.indexOf("/api/bots/b1/messages"))
        assertNull(session.actionError)
    }

    @Test
    fun anInstanceListRefusalStillSendsTheImage() = runTest {
        instancesResponse = json("""{"error":"forbidden: this session lacks the admin scope"}""", 403)
        val session = session(desktop())

        assertTrue(session.send("Look", listOf(image()), Chat.BotChat(bot())))

        assertEquals(
            listOf("/api/instances", "/api/attachments", "/api/bots/b1/messages"),
            paths.map { it.substringBefore('?') },
        )
        assertNull(session.actionError)
    }

    @Test
    fun anAdminSessionStillRefusesAnImageForATextOnlyModel() = runTest {
        val session = session(desktop())

        assertFalse(session.send("Look", listOf(image()), Chat.BotChat(bot())))

        assertEquals(listOf("/api/instances"), paths)
        assertEquals(
            "b1's current model doesn't support images. Choose another model or remove the image.",
            session.actionError,
        )
    }

    @Test
    fun anAdminSessionStillAsksForAnUpdateWhenTheComputerPredatesImages() = runTest {
        instancesResponse = json("""{"error":"not found"}""", 404)
        val session = session(desktop())

        assertFalse(session.send("Look", listOf(image()), Chat.BotChat(bot())))

        assertEquals(listOf("/api/instances"), paths)
        assertEquals("Update Seira on this computer before sending images.", session.actionError)
    }

    @Test
    fun anAdminSessionSendsAnImageToAnImageCapableModel() = runTest {
        instancesResponse = json(
            """{"instances":[{"instanceId":"claude","driverKind":"claude-code","snapshot":{"state":"available"},""" +
                """"models":{"default":"opus","options":[]},"capabilities":{"images":true}}]}""",
        )
        val session = session(desktop())

        assertTrue(session.send("Look", listOf(image()), Chat.BotChat(bot())))

        assertEquals(
            listOf("/api/instances", "/api/attachments", "/api/bots/b1/messages"),
            paths.map { it.substringBefore('?') },
        )
    }

    @Test
    fun visibleImageSupportIsUnknownWithoutTheAdminScope() = runBlocking {
        assertNull(CompanionClient(clientScope(), "device-token").imageCapableInstanceIdsIfVisible())
        assertTrue(paths.isEmpty())

        instancesResponse = json("""{"error":"forbidden"}""", 403)
        assertNull(CompanionClient(desktop(), "device-token").imageCapableInstanceIdsIfVisible())
        assertEquals(listOf("/api/instances"), paths)

        instancesResponse = json("""{"error":"not found"}""", 404)
        val missing = assertFailsWith<APIError.Status> {
            CompanionClient(desktop(), "device-token").imageCapableInstanceIdsIfVisible()
        }
        assertEquals(404, missing.code)

        instancesResponse = json("""{"instances":[]}""")
        val admin = CompanionClient(adminScope(), "device-token")
        assertEquals(emptySet<String>(), admin.imageCapableInstanceIdsIfVisible())
    }

    private fun desktop(): Connection = requireNotNull(Connection.parse(server.url("/").toString()))

    private fun clientScope(): Connection =
        desktop().copy(serverEnvironmentId = "env", serverScopes = listOf("client"))

    private fun adminScope(): Connection =
        desktop().copy(serverEnvironmentId = "env", serverScopes = listOf("admin", "client"))

    private fun image() = PendingMessageAttachment(
        data = byteArrayOf(1, 2, 3, 4),
        name = "photo.png",
        mime = "image/png",
        kind = PendingMessageAttachment.Kind.IMAGE,
    )

    private suspend fun TestScope.session(connection: Connection): Session = Session(
        scope = backgroundScope,
        connectionStore = object : ConnectionStore {
            override suspend fun load(): Connection = connection
            override suspend fun save(connection: Connection) = Unit
            override suspend fun clear() = Unit
            override suspend fun loadRegistry() = ConnectionRegistryRestore(
                ConnectionRegistry(listOf(connection), connection.id),
                migratedLegacyConnection = false,
            )
        },
        tokenStore = object : TokenStore {
            override suspend fun save(connectionId: String, token: String) = Unit
            override suspend fun read(connectionId: String): TokenStore.ReadResult =
                TokenStore.ReadResult.Found("device-token")
            override suspend fun remove(connectionId: String) = Unit
        },
        onboardingStore = InMemoryOnboardingStore(),
        deviceNameProvider = { "Pixel" },
        eventsFn = { _, _, _ -> emptyFlow() },
        hydrateFn = { _, _ -> Fleet(listOf(bot()), emptyList()) },
    ).also { it.awaitRestored() }

    private fun bot(): Bot = Bot(
        id = "b1",
        threadId = "task-a",
        name = "b1",
        title = "",
        description = "",
        notifications = true,
        color = "green",
        unread = false,
        modelSelection = ModelSelection("claude", "opus"),
        createdAt = 1.0,
        tasks = listOf(BotTask("task-a", "Task 1", 0.0)),
    )

    private fun json(body: String, code: Int = 200): MockResponse = MockResponse()
        .setResponseCode(code)
        .setHeader("Content-Type", "application/json")
        .setBody(body)
}
