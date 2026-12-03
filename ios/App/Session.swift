// The app's one long-lived object: who we are paired with, what we know,
// and the stream that keeps it current.
//
// The parsing and folding live in CompanionCore. What lives here is the
// part that cannot be unit-tested and is the actual hard problem in a phone
// client — lifecycle. A phone loses its connection constantly: it locks, it
// backgrounds, it moves between wifi and cellular. So the stream is torn
// down deliberately when the app leaves the screen, and on the way back the
// server is asked what was missed rather than being asked for everything.
import Combine
import Foundation
import OSLog
import SwiftUI
import CompanionCore
import UserNotifications
import UIKit

/// Stream lifecycle, in Console.app and the Xcode console. A companion that
/// is silently not connected looks exactly like one with nothing to say, so
/// the transitions are worth being able to read.
private let log = Logger(subsystem: "bot.seira.companion", category: "stream")

private final class CachedAttachmentDownload: NSObject {
    let value: DownloadedFile

    init(_ value: DownloadedFile) {
        self.value = value
    }
}

/// An immutable, ciphertext-only credential write prepared on the main
/// actor before any asynchronous work begins. HPKE uses fresh randomness for
/// every seal, so retries must reuse this exact value rather than encrypting
/// the same credential again after an ambiguous network failure.
struct PreparedPhoneCredential: Equatable, Sendable {
    fileprivate let requestIdentity: String
    fileprivate let connectionID: String
    fileprivate let botID: String
    fileprivate let messageID: String
    fileprivate let envelope: PhoneSecretEnvelope
}

@MainActor
final class Session: ObservableObject {
    enum Status: Equatable {
        case unpaired
        case connecting
        case live
        /// The token stopped working — revoked on the computer, most likely.
        case unauthorized
        case offline(String)
    }

    @Published private(set) var state = CompanionState()
    @Published private(set) var connection: Connection?
    @Published private(set) var connections: [Connection] = []
    let threadSelection = BotThreadSelection()
    /// Whether the live pairing may administer the workspace — see
    /// `Connection.canAdminister`. Views hide owner-only controls when this
    /// is false rather than offer buttons the server would answer 403 to.
    var canAdminister: Bool { connection?.canAdminister ?? false }
    var canChangeVoiceEngine: Bool { connection?.canChangeVoiceEngine ?? false }
    /// Paired with a server directly rather than through the companion
    /// sidecar: see `Connection.pairedWithServer`.
    var pairedWithServer: Bool { connection?.pairedWithServer ?? false }
    @Published private(set) var status: Status = .unpaired
    /// Transient, user-facing failures from an action they just took.
    @Published var actionError: String?
    /// One exact message the next opened chat should reveal.
    @Published private(set) var focusedMessageId: String?
    @Published private(set) var notificationAuthorization: UNAuthorizationStatus = .notDetermined
    /// Distinguishes a real `.notDetermined` result from the in-memory value
    /// used while notification settings are still loading at launch.
    @Published private(set) var notificationAuthorizationResolved = false
    @Published private(set) var steeringInstanceIds: Set<String> = []
    @Published private(set) var agentInstanceIds: Set<String> = []
    /// A short-lived desktop handoff waiting for PairingView to present it.
    @Published private(set) var pairingInvite: PairingInvite?
    /// Why the last pairing link could not be used. PairingView shows it
    /// inline, beside "Scan QR code", and takes it — never a modal over
    /// whatever screen the phone happened to be on.
    @Published private(set) var pairingLinkError: String?
    /// Pairing can be opened while another computer remains connected. The
    /// working session is only replaced after the new credential commits.
    @Published private(set) var pairingRequested = false
    /// Views with sensitive input observe this value so an explicit runtime
    /// disconnect clears the field even when the selected connection itself
    /// has not changed.
    @Published private(set) var credentialEntryResetGeneration = 0

    /// A notification response that should be pushed by the roster's
    /// NavigationStack after the exact detached task has been activated.
    @Published private(set) var notificationChat: Chat?

    /// A chat a deep link asked for, consumed by the roster's
    /// NavigationStack the same way a notification response is.
    @Published private(set) var pendingChat: Chat?
    /// A chat whose message field should take focus: the Live Activity's Next task.
    @Published private(set) var composeThreadId: String?

    private var client: CompanionClient?
    /// Sent just before the phone stops talking to the active computer (a
    /// new pairing, a switch, forgetting it), while `client` and `state`
    /// still belong to it. A Live call hangs up here, so its end request
    /// reaches the computer that holds the call.
    let leavingComputer = PassthroughSubject<Void, Never>()
    /// Only receipt-changing runtime events, not token deltas.
    let activityUpdates = PassthroughSubject<String, Never>()
    private var editingTeamMemory = false
    /// Ciphertext-only operations survive navigation and transient
    /// disconnects so a retry cannot accidentally reseal the same value with
    /// a different HPKE operation id. Nothing here is persisted to disk.
    private var preparedPhoneCredentials: [String: PreparedPhoneCredential] = [:]
    /// The device token, kept in memory so the client can be rebuilt when the
    /// dial moves to another stored host. The keychain remains the only place
    /// it is persisted.
    private var token: String?
    /// A workspace switch this phone started, and the proof it needs before the pin moves.
    private let workspaceSwitch = WorkspaceSwitchFlow()
    /// Which of the connection's stored hosts the next attempt dials. The
    /// walk advances on address-shaped failures and the winner is promoted —
    /// and persisted — when a stream goes live.
    private var rotation = CandidateRotation(hosts: [])
    private var streamTask: Task<Void, Never>?
    /// Best-effort authenticated route refresh started by the latest live SSE
    /// hello. Kept separate so endpoint discovery never stalls event delivery.
    private var endpointRefreshTask: Task<Void, Never>?
    /// Identifies the task currently stored in `streamTask`. A cancelled task
    /// can finish after its replacement starts; its cleanup must not clear
    /// the replacement's handle.
    private var streamGeneration = 0
    /// Published so a screen shown for one runtime (the approval sheet) can close when the runtime changes.
    @Published private(set) var runtimeGeneration = 0

    private func bindRuntime() -> RuntimeBinding {
        RuntimeBinding(generation: runtimeGeneration, connectionID: client?.connection.id)
    }

    /// The runtime the app serves right now. A screen takes it when it is shown and hands it back at dispatch.
    func currentRuntimeBinding() -> RuntimeBinding { bindRuntime() }

    func isCurrent(_ binding: RuntimeBinding) -> Bool {
        binding.isCurrent(generation: runtimeGeneration, connectionID: client?.connection.id)
    }

    /// Fold a result into the state only while the runtime it came from is the active one.
    @discardableResult
    private func commit(_ frame: Frame, for binding: RuntimeBinding) -> Bool {
        guard isCurrent(binding) else { return false }
        state.apply(frame)
        return true
    }

    /// Show an error only while the runtime it came from is the active one.
    private func report(_ error: Error, for binding: RuntimeBinding) {
        if isCurrent(binding) { actionError = error.localizedDescription }
    }

    /// Bumped as each Live-call lookup starts. Only the newest one may write
    /// its answer: an older one still out (from before a reconnect, or from
    /// a computer this phone left and came back to) is not newer than it.
    private var liveCallLookup = 0
    private var reconnectDelay: UInt64 = 0
    /// Resumes that closed right after hello; enough of them start over (MOCA-179).
    private var streamResume = StreamResume()
    /// How many computer panels are open. A count rather than a flag: the
    /// panel can be pushed twice in a navigation stack, and the last one to
    /// close is the one that should turn screens back off.
    private var screenWatchers = 0
    /// Threads a chat screen shows now, and how many screens show each.
    private var openThreads: [String: Int] = [:]
    /// Text deltas for threads that no screen shows, held while a chat is
    /// open. See `deliver(_:)`.
    private var heldFrames: [StreamFrame] = []
    private var heldGeneration = 0
    private var heldFlush: Task<Void, Never>?
#if DEBUG
    private var listingDemo: ListingDemo?
    private var listingDemoHeld: [Message] = []
#endif
    /// Authenticated avatar bytes shared by roster, header, group and task
    /// surfaces. Both entry count and byte cost are bounded because one valid
    /// uploaded image may be 10 MB.
    private let avatarCache: NSCache<NSString, NSData> = {
        let cache = NSCache<NSString, NSData>()
        cache.countLimit = 64
        cache.totalCostLimit = 32 * 1_024 * 1_024
        return cache
    }()
    /// Concurrent first renders share one download. The id prevents an old
    /// request finishing after sign-out from removing a newer pairing's task
    /// for the same attachment path.
    private var avatarFetches: [String: (id: UUID, task: Task<Data?, Never>)] = [:]
    private var avatarCacheGeneration = 0
    /// Voice-note bytes for the transcript bubbles. Clips are short but a
    /// busy thread can carry several; a small cost-bounded window keeps
    /// replay from refetching without pinning the whole transcript.
    private let voiceNoteCache: NSCache<NSString, NSData> = {
        let cache = NSCache<NSString, NSData>()
        cache.countLimit = 32
        cache.totalCostLimit = 32 * 1_024 * 1_024
        return cache
    }()
    private var voiceNoteFetches: [String: (id: UUID, task: Task<Data?, Never>)] = [:]
    private var voiceNoteCacheGeneration = 0
    /// Full image bytes are already fetched to draw a thumbnail. Keep a small,
    /// cost-bounded window so tapping that thumbnail opens immediately instead
    /// of downloading the same image twice.
    private let attachmentCache: NSCache<NSString, CachedAttachmentDownload> = {
        let cache = NSCache<NSString, CachedAttachmentDownload>()
        cache.countLimit = 12
        cache.totalCostLimit = 32 * 1_024 * 1_024
        return cache
    }()
    private var attachmentCacheGeneration = 0
    /// An ambiguous network failure may happen after the server accepted a
    /// message. Reusing this id for the exact same retained draft makes Retry
    /// idempotent instead of sending the attachment twice.
    private var attachmentSendIDs: [AttachmentDraftKey: String] = [:]
    /// A saved connection exists, but its token could not be read yet. Keeps
    /// "the keychain is locked" from being mistaken for "not paired".
    private var restorePending = false
    /// A notification can cold-launch the app before protected Keychain data
    /// is available. Retain the last explicitly tapped destination until the
    /// paired client can be rebuilt after unlock.
    private var pendingNotification: NotificationTarget?

    /// The exact route the current client will use for a credential write.
    var phoneCredentialTransportIsProtected: Bool {
        client?.connection.activeEndpoint?.protectsCredentials == true
    }

    private struct AttachmentDraftKey: Hashable {
        let destination: MessageDestination
        let text: String
        let attachmentIDs: [UUID]
    }

    private var registry = CompanionConnectionRegistry()
    // MARK: - Pairing

    private let pathWatcher = NetworkPathWatcher()

    init() {
        Self.removeStaleFilePreviews()
        pathWatcher.start { [weak self] in self?.networkPathChanged() }
        _ = NotificationCoordinator.shared
        NotificationCoordinator.shared.responseHandler = { [weak self] target in
            Task { @MainActor in await self?.openNotification(target) }
        }
        NotificationCoordinator.shared.avatarProvider = { [weak self] botId in
            guard let self, let bot = self.state.bot(botId) else { return nil }
            guard let path = bot.avatarUrl, (bot.avatarCrop ?? .mascot) != .mascot else {
                return SeiraPlate.plateImage(look: SeiraLook(bot: bot), size: 128, scale: 2)?.pngData()
            }
            if let cached = self.avatarCache.object(forKey: path as NSString) { return cached as Data }
            Task { _ = await self.avatarData(for: bot) }
            return nil
        }
#if DEBUG
        let arguments = ProcessInfo.processInfo.arguments
        if (arguments.contains("-store-preview") || arguments.contains("-computer-switcher-preview")),
           let url = Bundle.main.url(
               forResource: Self.listingFixtureName(arguments) ?? (arguments.contains("-images-preview") ? "ImagePreview" : arguments.contains("-approval-preview") ? "ApprovalPreview" : arguments.contains("-question-preview") ? "QuestionPreview" : arguments.contains("-chat-update-preview") ? "ChatUpdatePreview" : arguments.contains("-chat-presentation-preview") ? "ChatPresentationPreview" : arguments.contains("-roster-preview") ? "RosterPreview" : arguments.contains("-threads-preview") ? "ThreadPreview" : "StorePreview"),
               withExtension: "json"
           ),
           let data = try? Data(contentsOf: url),
           let fleet = try? JSONDecoder().decode(Fleet.self, from: data) {
            let preview = Connection(
                id: "preview-current",
                name: "Milind’s MacBook Pro",
                host: "preview.tailnet.ts.net",
                port: 8810
            )
            connection = preview
            if arguments.contains("-computer-switcher-preview") {
                let other = Connection(
                    id: "preview-other",
                    name: "MacBook Air",
                    host: "air.tailnet.ts.net",
                    port: 8810
                )
                registry = CompanionConnectionRegistry(
                    connections: [preview, other],
                    activeConnectionID: preview.id
                )
                connections = registry.connections
            } else {
                connections = [preview]
            }
            if arguments.contains("-images-preview") {
                let config = URLSessionConfiguration.ephemeral
                config.protocolClasses = [ImagePreviewProtocol.self]
                client = CompanionClient(connection: preview, token: "image-fixture-token", session: URLSession(configuration: config))
            }
            if arguments.contains("-voice-preview") {
                let config = URLSessionConfiguration.ephemeral
                config.protocolClasses = [VoicePreviewProtocol.self]
                client = CompanionClient(connection: preview, token: "voice-fixture-token", session: URLSession(configuration: config))
            }
            if arguments.contains("-live-call-preview") {
                let config = URLSessionConfiguration.ephemeral
                config.protocolClasses = [LiveCallPreviewProtocol.self]
                client = CompanionClient(connection: preview, token: "live-call-fixture-token", session: URLSession(configuration: config))
            }
            if arguments.contains("-memory-preview") {
                let config = URLSessionConfiguration.ephemeral
                config.protocolClasses = [MemoryPreviewProtocol.self]
                let transport = URLSession(configuration: config)
                client = CompanionClient(connection: preview, token: "memory-fixture-current", session: transport)
                MemoryPreviewProtocol.onMutation = { [weak self] in
                    guard arguments.contains("-memory-stale-preview"), let self else { return }
                    var changed = preview
                    changed.id = "memory-preview-new"
                    self.connection = changed
                    self.client = CompanionClient(connection: changed, token: "memory-fixture-new", session: transport)
                }
            }
            var fleet = fleet
            if arguments.contains("-live-call-long-name-preview"),
               let pepper = fleet.bots.firstIndex(where: { $0.id == "preview-pepper" }) {
                // Forty characters, too long for the call bar's line: the
                // name gives way there, the clock does not.
                fleet.bots[pepper].name = "Pepper, the Quarterly Planning Assistant"
            }
            if arguments.contains("-listing-demo"),
               let name = Self.listingFixtureName(arguments),
               let demoURL = Bundle.main.url(forResource: name, withExtension: "json"),
               let demoData = try? Data(contentsOf: demoURL),
               let demo = try? JSONDecoder().decode(ListingDemoFile.self, from: demoData).demo,
               let index = fleet.bots.firstIndex(where: { $0.threadId == demo.threadId }) {
                let messages = fleet.bots[index].messages ?? []
                listingDemo = demo
                listingDemoHeld = messages.filter { demo.held.contains($0.id) }
                fleet.bots[index].messages = messages.filter { !demo.held.contains($0.id) }
                fleet.bots[index].activeLeafId = fleet.bots[index].messages?.last?.id
                fleet.bots[index].busy = true
                fleet.bots[index].activity = "working"
                fleet.bots[index].unread = false
                fleet.bots[index].tasks = fleet.bots[index].tasks?.map { task in
                    guard task.threadId == demo.threadId else { return task }
                    var task = task
                    task.busy = true
                    task.activity = "working"
                    task.unread = false
                    return task
                }
            }
            state.hydrate(fleet)
            if arguments.contains("-glance-preview") { state.applyGlancePreview() }
            if arguments.contains("-live-call-room-preview"),
               let room = try? JSONDecoder().decode(Room.self, from: Data(LiveCallPreviewProtocol.room.utf8)) {
                // A room beside Pepper, to show the call banner in.
                state.rooms.append(room)
                state.messages[room.threadId] = []
            }
            if arguments.contains("-live-call-remote-preview") {
                // The Mac on a call with Pepper's Gmail thread, a minute in:
                // what the remote bar shows and counts up from.
                state.liveCall = LiveCallPreviewProtocol.remoteCall(startedAt: Date().addingTimeInterval(-65))
            }
            if arguments.contains("-chat-focus-preview") {
                // Put the requested reply several screens inside the fold.
                var messages = state.messages["preview-gmail"] ?? []
                if let index = messages.firstIndex(where: { $0.id == "progress2" }) {
                    var parent = "progress"
                    let narration = (1...12).map { number -> Message in
                        var step = messages[index]
                        step.id = "preview-long-\(number)"
                        step.at = 1789088401000 + Double(number)
                        step.text = String(repeating: "Inspecting the dependency graph for step \(number). ", count: 8)
                        step.turnId = "preview-turn"
                        step.parentId = parent
                        parent = step.id
                        return step
                    }
                    messages[index].parentId = parent
                    messages.insert(contentsOf: narration, at: index)
                    state.messages["preview-gmail"] = messages
                }
                focusedMessageId = "progress2"
            }
            // A turn still running: no reply marked final yet, so its
            // narration is live (Hidden's status line, 2026-10-03).
            if arguments.contains("-chat-live-narration-preview"),
               var messages = state.messages["preview-gmail"],
               let index = messages.lastIndex(where: { $0.turnTerminal == true }) {
                messages[index].turnTerminal = nil
                state.messages["preview-gmail"] = messages
            }
            // The moment after you send: your message is the newest row and
            // the thread is idle; ChatView starts the turn a beat after the
            // chat opens, the order the computer sends them in.
            if arguments.contains("-chat-typing-preview"),
               let sent = try? JSONDecoder().decode(Message.self, from: Data(
                #"{"id":"preview-sent","role":"user","kind":"text","at":1789088460000,"text":"Can you check the Android build too?","parentId":"answer"}"#.utf8
               )) {
                setPreviewTurn(busy: false, threadId: "preview-gmail")
                state.apply(.message(threadId: "preview-gmail", message: sent))
            }
            if arguments.contains("-chat-compaction-preview"),
               var receipt = state.messages["preview-gmail"]?.last {
                receipt.id = "preview-compaction"
                receipt.kind = .compaction
                receipt.at = 1789088405000
                receipt.turnId = nil
                receipt.turnTerminal = nil
                receipt.parentId = "answer"
                receipt.compaction = Compaction(summary: "Earlier context preserved for the next turn.", tokensBefore: 12345)
                state.apply(.message(threadId: "preview-gmail", message: receipt))
                var digest = receipt
                digest.id = "preview-digest"
                digest.kind = .digest
                digest.compaction = nil
                digest.at = 1789088406000
                digest.parentId = receipt.id
                // The raw receipt never reaches the screen: it becomes a chip,
                // and the reply part — this sentence — is dropped from its sheet.
                digest.text = "[digest] · tools: shell ×2 · reply: Digest must stay hidden"
                state.apply(.message(threadId: "preview-gmail", message: digest))
            }
            if arguments.contains("-chat-reasoning-preview"),
               let frameURL = Bundle.main.url(forResource: "ChatReasoningPreview", withExtension: "json"),
               let frameData = try? Data(contentsOf: frameURL),
               let frame = try? JSONDecoder().decode(Frame.self, from: frameData) {
                state.apply(frame)
            }
            if arguments.contains("-threads-preview"),
               let pagesURL = Bundle.main.url(forResource: "ThreadPreviewPages", withExtension: "json"),
               let pagesData = try? Data(contentsOf: pagesURL),
               let pages = try? JSONDecoder().decode([String: ThreadPage].self, from: pagesData) {
                for (threadID, page) in pages { state.merge(page, intoThread: threadID) }
            }
            if arguments.contains("-listing-preview"),
               let listingURL = Bundle.main.url(
                   forResource: Self.listingFixtureName(arguments),
                   withExtension: "json"
               ),
               let listingData = try? Data(contentsOf: listingURL),
               let listing = try? JSONDecoder().decode(ListingPreviewPages.self, from: listingData) {
                for (threadID, page) in listing.pages { state.merge(page, intoThread: threadID) }
            }
            if arguments.contains("-reset-list-density") {
                // The fresh-install default is checked in UI tests; an
                // earlier run on the same simulator may have saved a choice.
                UserDefaults.standard.removeObject(forKey: PrefKey.rosterDensity)
            }
            if arguments.contains("-busy-fleet-preview") { startBusyFleetPreview() }
            status = .live
            return
        }
#endif
        restore()
        Task { await refreshNotificationAuthorization() }
    }

#if DEBUG
    private static func listingFixtureName(_ arguments: [String]) -> String? {
        guard arguments.contains("-listing-preview") else { return nil }
        return arguments.contains("-listing-id") ? "ListingPreview-id" : "ListingPreview"
    }

    private struct ListingPreviewPages: Decodable {
        var pages: [String: ThreadPage]
    }

    /// The `demo` of a listing fixture, played with `-listing-demo` for the
    /// App Store preview video: the `held` messages of `threadId` arrive once
    /// its chat opens, and `reply` streams after the card is allowed.
    private struct ListingDemo: Decodable, Sendable {
        var threadId: String
        var held: [String]
        var reply: Message
    }

    private struct ListingDemoFile: Decodable {
        var demo: ListingDemo
    }

    func playListingDemo(_ threadId: String) {
        guard listingDemo?.threadId == threadId, !listingDemoHeld.isEmpty else { return }
        let held = listingDemoHeld
        listingDemoHeld = []
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: 1_200_000_000)
            for message in held {
                guard let self else { return }
                if message.card == nil {
                    await self.streamListingDemo(message, threadId: threadId)
                } else {
                    self.setPreviewTurn(busy: false, threadId: threadId, activity: "waiting-on-you")
                    self.deliver([StreamFrame(frame: .message(threadId: threadId, message: message), seq: nil)])
                }
            }
        }
    }

    private func answerListingDemo(threadId: String, requestId: String, choice: String) -> Bool {
        guard let demo = listingDemo, demo.threadId == threadId,
              var asked = state.messages[threadId]?.first(where: { $0.card?.requestId == requestId })
        else { return false }
        listingDemo = nil
        asked.card?.answered = choice
        deliver([StreamFrame(frame: .messagePatch(threadId: threadId, message: asked), seq: nil)])
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: 800_000_000)
            guard let self else { return }
            await self.streamListingDemo(demo.reply, threadId: threadId)
            self.deliver([StreamFrame(frame: .runtime(RuntimeEvent(type: "turn.completed", threadId: threadId)), seq: nil)])
            self.setPreviewTurn(busy: false, threadId: threadId)
        }
        return true
    }

    private func streamListingDemo(_ message: Message, threadId: String) async {
        setPreviewTurn(busy: true, threadId: threadId)
        deliver([StreamFrame(frame: .runtime(RuntimeEvent(type: "turn.started", threadId: threadId)), seq: nil)])
        for piece in Self.listingDemoPieces(message.text ?? "") {
            try? await Task.sleep(nanoseconds: 120_000_000)
            let delta = RuntimeEvent(type: "content.delta", threadId: threadId, delta: piece, streamKind: "assistant_text")
            deliver([StreamFrame(frame: .runtime(delta), seq: nil)])
        }
        try? await Task.sleep(nanoseconds: 500_000_000)
        deliver([StreamFrame(frame: .message(threadId: threadId, message: message), seq: nil)])
    }

    /// Three words at a time, and a table one whole row at a time.
    private static func listingDemoPieces(_ text: String) -> [String] {
        let lines = text.components(separatedBy: "\n")
        var pieces: [String] = []
        for (index, line) in lines.enumerated() {
            let end = index == lines.count - 1 ? "" : "\n"
            if line.isEmpty || line.hasPrefix("|") {
                pieces.append(line + end)
                continue
            }
            let words = line.components(separatedBy: " ")
            var start = 0
            while start < words.count {
                let stop = min(start + 3, words.count)
                pieces.append(words[start..<stop].joined(separator: " ") + (stop < words.count ? " " : end))
                start = stop
            }
        }
        return pieces.filter { !$0.isEmpty }
    }

    /// The preview fixtures' turn switch: flips one thread busy or idle with
    /// the same metadata-only bot frame the computer sends.
    func setPreviewTurn(busy: Bool, threadId: String, activity: String? = nil) {
        guard var bot = state.bots.first(where: {
            $0.threadId == threadId || $0.tasks?.contains { $0.threadId == threadId } == true
        }) else { return }
        let word = activity ?? (busy ? "working" : "idle")
        if bot.threadId == threadId {
            bot.busy = busy
            bot.activity = word
        }
        bot.tasks = bot.tasks?.map { task in
            guard task.threadId == threadId else { return task }
            var task = task
            task.busy = busy
            task.activity = word
            return task
        }
        bot.messages = nil
        state.apply(.bot(bot))
    }

    /// Ordinary chat under synthetic fleet traffic: no client, pairing,
    /// microphone or provider. Uses the same delivery/fold as the live stream.
    private func startBusyFleetPreview() {
        guard let template = state.bots.first,
              let messageTemplate = state.transcript(forThread: template.threadId).first,
              let event = try? JSONDecoder().decode(RuntimeEvent.self, from: Data(
                #"{"type":"content.delta","threadId":"fixture","delta":"busy ","streamKind":"assistant_text"}"#.utf8
              )) else { return }
        var fleet = state
        fleet.resetCursor("busy-preview:0")
        for number in 0..<20 {
            var bot = template
            bot.id = "busy-preview-\(number)"
            bot.threadId = "busy-thread-\(number)"
            bot.name = "Busy fixture \(number)"
            bot.tasks = nil
            bot.projects = nil
            bot.unread = false
            bot.messages = (0..<50).map { index in
                var message = messageTemplate
                message.id = "busy-\(number)-\(index)"
                message.role = .bot
                message.kind = .text
                message.at = Double(index)
                message.parentId = nil
                message.attachments = nil
                message.card = nil
                message.text = "Synthetic completed message \(index)."
                return message
            }
            bot.activeLeafId = bot.messages?.last?.id
            fleet.apply(.bot(bot))
        }
        state = fleet
        BusyFleetProbe.start()
        streamTask = Task { [weak self] in
            let events = AsyncThrowingStream<StreamFrame, Error> { continuation in
                let producer = Task.detached {
                    for sequence in 1...36_000 {
                        if Task.isCancelled { break }
                        var next = event
                        next.threadId = "busy-thread-\(sequence % 20)"
                        continuation.yield(StreamFrame(frame: .runtime(next), seq: sequence))
                        if sequence % 20 == 0 {
                            do { try await Task.sleep(nanoseconds: 50_000_000) } catch { break }
                        }
                    }
                    continuation.finish()
                }
                continuation.onTermination = { _ in producer.cancel() }
            }
            do {
                for try await batch in eventBatches(events) {
                    guard !Task.isCancelled, let self else { return }
                    BusyFleetProbe.measure("fold") { self.deliver(batch) }
                }
            } catch { /* offline fixture cancellation */ }
        }
    }
#endif

    /// Rebuild the selected connection at launch, migrating the previous
    /// single-computer record the first time a multi-computer build runs.
    ///
    /// Three outcomes, and keeping them apart is the whole point. No saved
    /// connection: stay unpaired. A saved connection whose token reads back:
    /// connect. A saved connection whose token cannot be read *yet* — the
    /// locked keychain before a phone's first unlock after reboot, which is
    /// when iOS is most likely to have launched us in the background — hold
    /// on to it and try again. Only the middle case is a real pairing, and
    /// only the first should ever send someone back to the pairing screen.
    private func restore() {
        restorePending = false
        registry = SeiraSharedConnectionStore.loadRegistry()
        connections = registry.connections
        // The Share extension can target any saved computer, not only the
        // one active at launch. Move every inactive pre-extension token into
        // the shared Keychain group now; the active token is read below so
        // its locked/error state can still drive the visible connection UI.
        for saved in registry.connections where saved.id != registry.activeConnectionID {
            _ = try? Keychain.token(for: saved.id)
        }
        restoreSelectedConnection()
    }

    /// Find the first selected pairing whose Keychain token still exists.
    /// A missing token is a genuinely unusable saved record; a locked
    /// Keychain is temporary and must leave the record untouched.
    private func restoreSelectedConnection() {
        guard let saved = registry.activeConnection else {
            clearActiveConnection()
            return
        }

        let stored: String?
        do {
            stored = try Keychain.token(for: saved.id)
        } catch {
            // Keep the connection and say why. `.offline` rather than
            // `.unpaired` matters: the latter is what puts PairingView on
            // screen, and asking for a new code is the one recovery that
            // costs a walk to the computer.
            connection = saved
            restorePending = true
            status = .offline(
                (error as? KeychainError)?.isLocked == true
                    ? "Unlock this device to reach your computer."
                    : error.localizedDescription
            )
            return
        }
        guard let stored else {
            registry.remove(id: saved.id)
            persistRegistry()
            connections = registry.connections
            restoreSelectedConnection()
            return
        }

        configureActiveConnection(saved, token: stored)
    }

    /// Redeem a one-time pairing credential. On success the device token goes
    /// to the keychain and the connection to defaults — deliberately apart,
    /// so the thing that gets backed up is never the credential.
    func pair(
        with connection: Connection,
        credential: String,
        deviceName: String,
        pairRequestId: String
    ) async throws {
        var invited = connection
        // QR invites already carry this policy. Manual entry reaches the
        // session as a parsed Connection, so establish the same consent
        // boundary here before any health probe or credential redemption.
        if invited.allowedRouteKinds == nil {
            invited.establishRoutePolicyFromInvite()
        }
        // A 12-character code pairs with a server directly (its own sessions,
        // a bearer with the code's scopes); anything else is the companion's.
        if let code = PairingInvite.normalizedServerCode(credential) {
            let outcome = try await CompanionClient.pairWithServerFirstReachable(
                connection: invited,
                code: code,
                label: deviceName,
                attemptId: pairRequestId
            )
            let paired = outcome.response
            let winner = outcome.connection.activeEndpoint
            var stored = outcome.connection
            stored.pinRouteConsent(afterPairingThrough: winner, invite: invited)
            if let winner { stored.promote(winner) }
            if !paired.environment.label.isEmpty { stored.name = paired.environment.label }
            stored.serverEnvironmentId = paired.environment.environmentId
            stored.serverScopes = paired.session.scopes
            stored.companionDeviceId = nil
            if let existing = registry.matchingConnection(for: stored) {
                stored.id = existing.id
            }
            try commitPairing(stored, token: paired.token, winner: winner)
            return
        }
        let outcome = try await CompanionClient.pairFirstReachable(
            connection: invited,
            credential: credential,
            deviceName: deviceName,
            pairRequestId: pairRequestId
        )
        let paired = outcome.response
        let winner = outcome.connection.activeEndpoint ?? CompanionEndpoint.direct(
            host: outcome.connection.host,
            port: outcome.connection.port,
            priority: 10_000
        )
        // prefer the name the computer calls itself over the Bonjour label
        var stored = outcome.connection
        // A desktop QR may have consented to every local address of the
        // computer for this one walk; the device token is bound to the one
        // that answered.
        stored.pinRouteConsent(afterPairingThrough: winner, invite: invited)
        if !paired.serverName.isEmpty { stored.name = paired.serverName }
        stored.companionDeviceId = paired.device.id
        // The computer knows every address it answers on, but redemption may
        // not widen the explicit route consent carried by the invite.
        stored.applyPairingAdvertisement(hosts: paired.hosts, endpoints: paired.endpoints)
        if let winner { stored.promote(winner) }
        if stored.endpoints?.isEmpty != false {
            stored.hosts = Array(stored.orderedHosts.prefix(8))
        }
        if let existing = registry.matchingConnection(for: stored) {
            stored.id = existing.id
        }
        try commitPairing(stored, token: paired.token, winner: winner)
    }

    /// The device token goes to the keychain and the connection to defaults —
    /// deliberately apart, so the thing that gets backed up is never the
    /// credential. Shared by companion and server pairing; `winner` is the
    /// route that answered, which a server pairing (one route) has no use for.
    private func commitPairing(_ stored: Connection, token: String, winner: CompanionEndpoint? = nil) throws {
        try Keychain.save(token, for: stored.id)
        let firstPairing = registry.connections.isEmpty
        var updatedRegistry = registry
        updatedRegistry.upsert(stored)
        // Write the first-pair education marker before making the connection
        // restorable. If the process stops between these writes, an orphan
        // marker is harmless while unpaired; the reverse order could restore
        // a pairing which permanently skipped this step.
        // RootView may not have received iOS's notification status yet, and
        // the app may be relaunched before that asynchronous lookup finishes.
        CompanionPairingCommitSequence.persist {
            if firstPairing {
                UserDefaults.standard.set(
                    true,
                    forKey: CompanionOnboardingPreferences.pendingNotificationOnboardingKey
                )
            }
        } saveConnection: {
            SeiraSharedConnectionStore.saveRegistry(updatedRegistry)
        }

        stopActiveRuntime()
        pairingInvite = CompanionPairingInvitePolicy.nextInvite(
            current: pairingInvite,
            after: .pairingSucceeded
        )
        pairingRequested = false
        registry = updatedRegistry
        connections = registry.connections
        self.connection = stored
        self.token = token
        let liveRoutes = winner.map { route in
            [route] + stored.orderedEndpoints.filter { $0.url != route.url }
        } ?? stored.orderedEndpoints
        self.rotation = CandidateRotation(endpoints: liveRoutes)
        self.client = CompanionClient(
            connection: winner.map(stored.dialing) ?? stored,
            token: token
        )
        self.state = CompanionState()
        // A fresh pairing settles any restore that was still waiting on the
        // keychain — the token is in hand, so there is nothing left to retry.
        restorePending = false
        connect()
    }

    /// A browser-live transport on the route the session is already using.
    ///
    /// Built on demand rather than held: the browser screen is the only thing
    /// that wants one, it is rarely open, and a stream that outlived the
    /// session's current route would keep talking to the wrong address.
    func browserLiveClient() -> BrowserLiveClient? {
        #if DEBUG
        if ProcessInfo.processInfo.arguments.contains("-browser-preview") { return BrowserPreview.client }
        #endif
        guard let route = client?.connection ?? connection, let token else { return nil }
        return BrowserLiveClient(connection: route, token: token)
    }

    func receiveURL(_ url: URL) {
        guard let link = CompanionDeepLink.parse(url) else {
            // A link this app does not know — the desktop's own
            // seira://thread/… or seira://cloud among them. Not
            // the person's mistake, and not a pairing, so nothing to say.
            log.notice("ignored link \(url.scheme ?? "", privacy: .public)://\(url.host ?? "", privacy: .public)")
            return
        }
        switch link {
        case let .pairing(invite):
            pairingInvite = CompanionPairingInvitePolicy.nextInvite(
                current: pairingInvite,
                after: .received(invite)
            )
            pairingLinkError = nil
            pairingRequested = true
        case .invalidPairing:
            pairingLinkError = "That pairing invitation is not valid. Start pairing again on your computer."
            pairingRequested = true
        case let .chat(threadId):
            openChat(threadId: threadId)
        case let .compose(threadId):
            openCompose(threadId: threadId)
        }
    }

    /// The chat, with the cursor in its message field. It sends nothing.
    func openCompose(threadId: String) {
        guard state.chat(forThread: threadId) != nil else { return }
        openChat(threadId: threadId)
        composeThreadId = threadId
    }

    func consumeCompose() {
        composeThreadId = nil
    }

    func consumePairingLinkError() {
        pairingLinkError = nil
    }

    /// A deep link that names a chat. An id this phone does not know — a
    /// stale widget row, a thread deleted since — lands on the roster
    /// silently: it is not the person's mistake, so it is not worth a banner.
    func openChat(threadId: String) {
        guard let chat = state.chat(forThread: threadId) else { return }
        pendingChat = chat
    }

    func consumePendingChat() {
        pendingChat = nil
    }

    func beginPairing() {
        pairingRequested = true
    }

    func endPairing() {
        pairingRequested = false
        pairingLinkError = nil
        consumePairingInvite()
    }

    func consumePairingInvite() {
        pairingInvite = CompanionPairingInvitePolicy.nextInvite(
            current: pairingInvite,
            after: .consumed
        )
    }

    func switchComputer(to id: String) {
        guard let saved = registry.connection(id: id) else { return }
        if connection?.id == id {
            restartStream()
            connect()
            return
        }

        let stored: String?
        do {
            stored = try Keychain.token(for: id)
        } catch {
            actionError = (error as? KeychainError)?.isLocked == true
                ? "Unlock this device, then try switching computers again."
                : error.localizedDescription
            return
        }
        guard let stored else {
            actionError = "This saved connection is no longer available on this device. Remove it and pair again."
            return
        }

        stopActiveRuntime()
        registry.select(id: id)
        persistRegistry()
        connections = registry.connections
        configureActiveConnection(saved, token: stored)
        connect()
    }

    // MARK: - Workspaces

    /// Counts the times the computer moved to another workspace; the roster leaves the chats of the
    /// old one when it changes.
    @Published private(set) var workspaceEpoch = 0

    /// The workspace picker. It is read-only: it reads the list through the active client of the pairing it is bound
    /// to, holds no pin, moves none, and starts no switch.
    private(set) lazy var workspacePicker = WorkspacePickerModel(source: WorkspaceSessionSource(session: self))

    private final class WorkspaceSessionSource: WorkspaceSource {
        private unowned let session: Session

        init(session: Session) {
            self.session = session
        }

        var activePairingID: String? { session.connection?.id }

        func workspaces(pairingID: String) async throws -> [PhoneWorkspace]? {
            guard session.connection?.id == pairingID, let client = session.client else {
                throw APIError.transport("The computer changed.")
            }
            let list = try await client.workspaces()
            // The pairing may have changed while the read ran: the list of the old computer is dropped.
            guard session.connection?.id == pairingID else { throw APIError.transport("The computer changed.") }
            return list
        }

        func workspaceChanged(pairingID: String) async {
            guard session.connection?.id == pairingID else { return }
            session.reloadAfterWorkspaceChange()
        }
    }

    /// The computer now serves another workspace. Forget the bots, threads, unread count and prepared
    /// sends of the old one, read the new one from the start, and tell the screens through
    /// `workspaceEpoch`.
    func reloadAfterWorkspaceChange() {
        guard client != nil else { return }
        leavingComputer.send()
        resetCredentialEntry()
        preparedPhoneCredentials.removeAll()
        runtimeGeneration += 1
        steeringInstanceIds = []
        agentInstanceIds = []
        streamResume = StreamResume()
        state = CompanionState()
        resetAvatarCache()
        resetAttachmentCache()
        attachmentSendIDs.removeAll()
        NotificationCoordinator.shared.setBadge(0)
        workspaceEpoch += 1
        streamGeneration += 1
        streamTask?.cancel()
        streamTask = nil
        connect()
    }

    func forgetConnection(id: String) {
        guard let forgotten = registry.connection(id: id) else { return }
        let wasActive = registry.activeConnectionID == id
        // A server session is ended on the server too, best effort: the
        // bearer is discarded locally either way.
        if forgotten.pairedWithServer, let token = try? Keychain.token(for: id) {
            let client = CompanionClient(connection: forgotten, token: token)
            Task.detached { try? await client.logout() }
        }
        if wasActive { stopActiveRuntime() }
        preparedPhoneCredentials = preparedPhoneCredentials.filter { $0.value.connectionID != id }
        Keychain.remove(id)
        registry.remove(id: id)
        persistRegistry()
        connections = registry.connections
        guard wasActive else { return }

        connection = nil
        client = nil
        token = nil
        rotation = CandidateRotation(hosts: [])
        state = CompanionState()
        resetAvatarCache()
        NotificationCoordinator.shared.setBadge(0)
        restoreSelectedConnection()
        if connection != nil { connect() }
        if connections.isEmpty {
            UserDefaults.standard.removeObject(
                forKey: CompanionOnboardingPreferences.pendingNotificationOnboardingKey
            )
        }
    }

    /// Compatibility for the existing revoked-pairing and detail actions:
    /// sign out now means remove only the selected computer.
    func signOut() {
        guard let id = connection?.id ?? registry.activeConnectionID else {
            clearActiveConnection()
            return
        }
        forgetConnection(id: id)
    }

    /// "Pair again" on the revoked screen: sign the refused computer out and
    /// open pairing. A link opened while that screen was up waited behind it
    /// (the router puts recovery first); signing out on its own would drop
    /// it and leave an empty form, so it is carried across.
    func pairAgain() {
        let held = pairingInvite
        signOut()
        pairingInvite = CompanionPairingInvitePolicy.nextInvite(
            current: pairingInvite,
            after: .pairAgain(held: held)
        )
        beginPairing()
    }

    private func clearActiveConnection() {
        runtimeGeneration += 1
        resetCredentialEntry()
        streamResume = StreamResume()
        streamTask?.cancel()
        streamTask = nil
        endpointRefreshTask?.cancel()
        endpointRefreshTask = nil
        restorePending = false
        pendingNotification = nil
        pairingInvite = CompanionPairingInvitePolicy.nextInvite(
            current: pairingInvite,
            after: .signedOut
        )
        pairingRequested = false
        connection = nil
        client = nil
        token = nil
        rotation = CandidateRotation(hosts: [])
        state = CompanionState()
        resetAvatarCache()
        resetAttachmentCache()
        attachmentSendIDs.removeAll()
        NotificationCoordinator.shared.setBadge(0)
        status = .unpaired
    }

    private func configureActiveConnection(_ saved: Connection, token stored: String) {
        runtimeGeneration += 1
        connection = saved
        token = stored
        // New connections honor the desktop's transport policy. Automatic
        // walking is credential-safe: protected routes stay protected, while
        // a legacy/local route is only tried when it was the exact saved route.
        rotation = CandidateRotation(endpoints: saved.orderedEndpoints)
        let first = rotation.currentEndpoint.map(saved.dialing) ?? saved
        client = CompanionClient(connection: first, token: stored)
        status = .connecting
    }

    private func stopActiveRuntime() {
        leavingComputer.send()
        resetCredentialEntry()
        runtimeGeneration += 1
        steeringInstanceIds = []
        agentInstanceIds = []
        streamGeneration += 1
        streamTask?.cancel()
        streamTask = nil
        endpointRefreshTask?.cancel()
        endpointRefreshTask = nil
        restorePending = false
        endLinger()
        pendingNotification = nil
        screenWatchers = 0
        client = nil
        token = nil
        state = CompanionState()
        resetAvatarCache()
        resetAttachmentCache()
        attachmentSendIDs.removeAll()
        NotificationCoordinator.shared.setBadge(0)
    }

    private func persistRegistry() {
        SeiraSharedConnectionStore.saveRegistry(registry)
    }

    private func persistActiveConnection(_ updated: Connection) {
        registry.upsert(updated, makeActive: false)
        connection = updated
        connections = registry.connections
        persistRegistry()
    }

    // MARK: - Lifecycle

    /// Called when the app comes to the front, and once at launch.
    func connect() {
        // A restore that found the keychain locked left `client` nil on
        // purpose. Coming to the front is the moment worth retrying on: the
        // app is on screen, so the phone is in someone's hand and unlocked.
        if client == nil, restorePending { restore() }
        if client != nil, let pendingNotification {
            self.pendingNotification = nil
            Task { [weak self] in await self?.openNotification(pendingNotification) }
        }
        // back before the grace period ran out: keep the stream, drop the task
        endLinger()
        guard client != nil, streamTask == nil else { return }
        reconnectDelay = 0
        streamGeneration += 1
        let generation = streamGeneration
        streamTask = Task { [weak self] in
            guard let self else { return }
            await self.run()
            guard self.streamGeneration == generation else { return }
            self.streamTask = nil
        }
    }

    /// Pull-to-refresh: reopen the stream, and hold the control open until
    /// the connection has actually settled one way or the other.
    ///
    /// `connect()` returns the moment the task is spawned, so a `refreshable`
    /// that only calls it snaps the spinner shut before a single byte has
    /// arrived — the gesture reads as "nothing happened", on precisely the
    /// occasion it exists for. Waiting for `status` to leave `.connecting`
    /// makes the spinner mean what it appears to mean; the deadline is there
    /// so a network that never answers still gives the control back.
    func refresh() async {
        restartStream()
        connect()
        let deadline = Date().addingTimeInterval(10)
        while status == .connecting, !Task.isCancelled, Date() < deadline {
            try? await Task.sleep(nanoseconds: 120_000_000)
        }
    }

    /// Ask the harness to include this bot's computer in the stream, for as
    /// long as something is showing it.
    ///
    /// This costs a reconnect, which is the right trade: the alternative is
    /// a base64 desktop capture arriving every few seconds for the whole
    /// session, including on cellular, whether or not anyone is looking.
    /// The reconnect resumes from the cursor, so nothing is missed.
    func watchScreen(of botId: String) {
        screenWatchers += 1
        if screenWatchers == 1 { restartStream() }
    }

    func stopWatchingScreen(of botId: String) {
        screenWatchers = max(0, screenWatchers - 1)
        if screenWatchers == 0 {
            state.clearScreen(botId)
            restartStream()
        }
    }

    /// Reopen the stream so its query string matches what we now want. The
    /// cursor survives, so this is a gap, not a reset.
    private func restartStream() {
        guard streamTask != nil else { return }
        streamTask?.cancel()
        streamTask = nil
        connect()
    }

    /// Called when the app leaves the screen. iOS will kill the connection
    /// anyway; dropping it deliberately means the cursor is written down at
    /// a known point instead of wherever the socket happened to die.
    func disconnect() {
        resetCredentialEntry()
        streamTask?.cancel()
        streamTask = nil
        endpointRefreshTask?.cancel()
        endpointRefreshTask = nil
        endLinger()
    }

    private func resetCredentialEntry() {
        credentialEntryResetGeneration &+= 1
    }

    private var lingerTask: UIBackgroundTaskIdentifier = .invalid
    private var lingerSleep: Task<Void, Never>?

    /// Leaving the screen: keep the stream alive for the grace period iOS
    /// allows (~30 s) rather than cutting it at once, so an approval that
    /// lands right after you swipe home still reaches the Live Activity and
    /// the island. After that, iOS suspends us anyway; disconnect cleanly so
    /// the cursor is written down at a known point.
    func linger() {
        guard streamTask != nil, lingerTask == .invalid else { disconnect(); return }
        // A previous request can leave a sleeper behind when iOS refuses the
        // background assertion. Never let it outlive the assertion it belongs
        // to or disconnect a later linger window.
        lingerSleep?.cancel()
        lingerSleep = nil
        let task = UIApplication.shared.beginBackgroundTask(withName: "companion.linger") { [weak self] in
            // time is up before our own timer — the system wants us gone now
            self?.disconnect()
        }
        guard task != .invalid else { disconnect(); return }
        lingerTask = task
        lingerSleep = Task { [weak self] in
            try? await Task.sleep(for: .seconds(25))
            guard !Task.isCancelled, let self, self.lingerTask != .invalid else { return }
            self.disconnect()
        }
    }

    private func endLinger() {
        lingerSleep?.cancel()
        lingerSleep = nil
        guard lingerTask != .invalid else { return }
        UIApplication.shared.endBackgroundTask(lingerTask)
        lingerTask = .invalid
    }

    private func run() async {
        while !Task.isCancelled {
            guard let client else { return }
            status = .connecting
            // A server connection first checks it is still the same server.
            // The descriptor is public, so this spends no credential; a
            // changed environment id (the address now belongs to another
            // server, or its data directory was recreated) means "pair
            // again", exactly like a revoked token — the bearer would be
            // refused anyway, and a fresh install must not be shown the old
            // one. Unreachable is not "different": the stream attempt below
            // reports that the usual way.
            if let expected = client.connection.serverEnvironmentId {
                let live = try? await client.environment()
                if Task.isCancelled { return }
                if let live, live.environmentId != expected {
                    log.error("server identity changed: \(expected, privacy: .public) is now \(live.environmentId, privacy: .public)")
                    status = .unauthorized
                    return
                }
            }
            log.info("opening stream, cursor=\(self.state.cursor ?? "none", privacy: .public)")
            do {
                // The query is fixed when the connection opens, so changing
                // it means a new connection — `restartStream()` cancels this
                // task and starts another. Cancellation is the only exit;
                // breaking out here instead would fall through to the "the
                // harness went away" path and flash a lost-connection banner
                // on what is actually a deliberate reconnect.
                // With somewhere else to go, find out in seconds whether this
                // route answers at all rather than in the stream's ninety.
                let client = try await routedClient(current: client)
                if Task.isCancelled { return }
                var receivedHello = false
                var framesAfterHello = 0
                let events = try client.events(
                    since: streamResume.cursor(resuming: state.cursor),
                    screens: screenWatchers > 0
                )
                for try await batch in eventBatches(events) {
                    if Task.isCancelled { return }

                    if let first = batch.first, case let .hello(cursor, resumed) = first.frame {
                        receivedHello = true
                        log.info("stream live, resumed=\(resumed, privacy: .public)")
                        // false means the server could not replay the gap —
                        // the one case that costs a full hydrate. Commit the
                        // hello cursor only after that hydrate succeeds: if
                        // the request dies halfway through replay/hydration,
                        // reconnecting must still ask for the missing gap.
                        if !resumed {
                            try await hydrate(using: client)
                            state.resetCursor(cursor)
                        }
                        status = .live
                        // Remember what actually carried the stream for
                        // display and legacy ordering. Typed routes retain
                        // their explicit security priority next launch.
                        rememberWorkingRoute()
                        refreshConnectionMetadata(using: client)
                        continue
                    }
                    // A frame after hello is the stream working. Only that
                    // resets the backoff, so hello-then-close slows down.
                    reconnectDelay = 0
                    framesAfterHello += batch.count
                    deliver(batch)
                }
                // A live stream that closes reopens on its route. One that
                // never said hello never connected: report it as a route
                // failure, so another allowed route gets a turn.
                if !receivedHello { throw StreamClosedBeforeHello() }
                streamResume.ended(framesAfterHello: framesAfterHello)
                // the stream ended without an error — the harness went away
                log.notice("stream ended without an error")
                status = .offline("Lost the connection.")
            } catch let error as APIError where error.isUnauthorized {
                log.error("stream refused: unauthorized")
                status = .unauthorized
                return
            } catch {
                // backgrounding cancels the stream on purpose; that is not a
                // failure to report, and it must not be retried
                if Task.isCancelled || error is CancellationError {
                    log.info("stream closed by us")
                    return
                }
                log.error("stream failed: \(error.localizedDescription, privacy: .public)")
                // Another request found that the computer refused this
                // phone. A retry cannot fix that, and a network error must
                // not cover the unpaired screen (CI, 2026-11-28).
                if status == .unauthorized { return }
                status = .offline(failureMessage(for: error))
            }

            if Task.isCancelled { return }
            // 1s, 2s, 4s… to 15s. A phone that woke on a network which is
            // not the laptop's should not hammer it.
            reconnectDelay = reconnectDelay == 0 ? 1 : min(reconnectDelay * 2, 15)
            try? await Task.sleep(nanoseconds: reconnectDelay * 1_000_000_000)
            if status == .unauthorized { return }
        }
    }

    /// Counts `threadId` as on screen until the calling task is cancelled.
    /// ChatView calls it from `.task(id:)`, so a covered or closed chat
    /// stops counting.
    func keepOpen(_ threadId: String) async {
        openThreads[threadId, default: 0] += 1
        flushHeldFrames()
        defer {
            let count = (openThreads[threadId] ?? 1) - 1
            openThreads[threadId] = count > 0 ? count : nil
            if openThreads.isEmpty { flushHeldFrames() }
        }
        while !Task.isCancelled {
            try? await Task.sleep(nanoseconds: 3_600_000_000_000)
        }
    }

    /// Folds a batch from the stream. While a chat is open, text deltas for
    /// threads that no screen shows wait up to a second and fold as one
    /// batch. Each fold redraws every view that observes the session, and a
    /// busy fleet sends about ten batches a second (CI, 2026-11-28).
    private func deliver(_ batch: [StreamFrame]) {
        guard !openThreads.isEmpty, !batch.isEmpty, batch.allSatisfy({ isHiddenDelta($0) }) else {
            applyStreamBatch(takeHeldFrames() + batch)
            return
        }
        if heldGeneration != streamGeneration {
            heldFrames = []
            heldGeneration = streamGeneration
        }
        heldFrames += batch
        guard heldFlush == nil else { return }
        heldFlush = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            guard let self, !Task.isCancelled else { return }
            self.heldFlush = nil
            self.flushHeldFrames()
        }
    }

    private func isHiddenDelta(_ frame: StreamFrame) -> Bool {
        guard case let .runtime(event) = frame.frame, event.type == "content.delta" else { return false }
        return openThreads[event.threadId] == nil
    }

    /// Empties the held deltas. Deltas from an older stream are dropped:
    /// the cursor did not move past them, so the new stream sends them again.
    private func takeHeldFrames() -> [StreamFrame] {
        heldFlush?.cancel()
        heldFlush = nil
        defer { heldFrames = [] }
        return heldGeneration == streamGeneration ? heldFrames : []
    }

    private func flushHeldFrames() {
        let held = takeHeldFrames()
        if !held.isEmpty { applyStreamBatch(held) }
    }

    private func applyStreamBatch(_ batch: [StreamFrame]) {
        var updated = state
        updated.applyBatch(batch)
        state = updated
        for frame in batch {
            if case let .runtime(event) = frame.frame,
               ["turn.completed", "runtime.error", "request.opened", "request.resolved", "item.completed"].contains(event.type) {
                activityUpdates.send(event.threadId)
            }
            if case let .notify(notification) = frame.frame {
                NotificationCoordinator.shared.deliver(notification, sequence: frame.seq)
            }
        }
        NotificationCoordinator.shared.setBadge(state.unreadCount)
    }

    private func hydrate(using client: CompanionClient) async throws {
        let generation = streamGeneration
        // Notification navigation can refresh while run() continues folding
        // live events. Retry once if that makes the fetched snapshot stale.
        for _ in 0..<2 {
            flushHeldFrames()
            let expectedCursor = state.cursor
            let snapshot = try await client.fleetForHydration(messages: 50)
            try Task.checkCancellation()
            guard streamGeneration == generation, self.client?.connection.id == client.connection.id else {
                throw CancellationError()
            }
            // Deltas held during the fetch move the cursor here, as live
            // folds did, so a stale snapshot is still caught.
            flushHeldFrames()
            guard state.hydrate(snapshot.fleet, waitingThreads: snapshot.waitingThreads,
                                ifCursorMatches: expectedCursor) else { continue }
            log.info("hydrated \(snapshot.fleet.bots.count, privacy: .public) bots, \(snapshot.fleet.groups.count, privacy: .public) rooms")
            NotificationCoordinator.shared.setBadge(state.unreadCount)
            // Wording must not delay hydration or the stream's cursor commit.
            let runtime = runtimeGeneration
            Task { [weak self] in
                let engines = (try? await client.instances()) ?? []
                guard let self, self.runtimeGeneration == runtime else { return }
                self.steeringInstanceIds = Set(engines.filter { $0.capabilities?.queueing == true }.map(\.instanceId))
                self.agentInstanceIds = Set(engines.filter { $0.capabilities?.agentsMcp == true }.map(\.instanceId))
            }
            // Nor must the line: run() waits for this hydrate before it folds
            // another frame, so awaiting the lookup here held the whole
            // stream behind one more request (up to its 20 s timeout).
            Task { [weak self] in await self?.refreshLiveCall(using: client) }
            return
        }
        throw APIError.status(code: 409, message: "Conversations changed while loading. Please try opening this notification again.")
    }

    // MARK: - Which address to dial

    /// Turn a stream failure into advice a person can act on — and, when the
    /// failure is about the address rather than the pairing, move the dial to
    /// the next stored host so the retry that follows tries somewhere new.
    /// A 401 never reaches here: the unauthorized path returns above, which
    /// is what keeps a token problem from masquerading as an address walk.
    private func failureMessage(for error: Error) -> String {
        guard let connection else { return error.localizedDescription }
        if let routeError = error as? PairingRouteError {
            return routeError.advice().message + " The app keeps retrying automatically."
        }
        let failed = rotation.currentEndpoint ?? connection.activeEndpoint ??
            CompanionEndpoint.direct(host: connection.host, port: connection.port, priority: 10_000)
        if let urlError = error as? URLError,
           ConnectionAdvice.shouldTryAnotherHost(urlError.code),
           let failed, failed.host.lowercased().hasSuffix(".ts.net") {
            let single = PairingRouteError(
                attemptedHosts: [failed.url],
                computerName: connection.name,
                failures: [failed.url: RouteFailureReason(urlError)]
            )
            return single.advice().message + " The app keeps retrying automatically."
        }
        var next: String?
        if let candidate = rotation.advanceEndpoint(after: error), let token {
            client = CompanionClient(connection: connection.dialing(candidate), token: token)
            next = candidate.displayAddress
            log.info("advancing to companion route \(candidate.url, privacy: .public)")
        }
        if let urlError = error as? URLError {
            return ConnectionAdvice.message(
                for: urlError,
                host: failed?.displayAddress ?? connection.host,
                port: failed?.port ?? connection.port,
                tryingNext: next
            )
        }
        if let apiError = error as? APIError,
           case let .status(code, _) = apiError,
           ConnectionAdvice.shouldTryAnotherRoute(after: error) {
            return ConnectionAdvice.message(
                forGatewayStatus: code,
                host: failed?.displayAddress ?? connection.host,
                tryingNext: next
            )
        }
        // Only the stream comes through here, so a refusal is the route's,
        // not "that can only be done on the computer".
        if let message = ConnectionAdvice.message(
            forStreamFailure: error,
            host: failed?.displayAddress ?? connection.host,
            tryingNext: next
        ) {
            return message
        }
        return error.localizedDescription
    }

    /// Probe every stored route together and dial the first in priority order
    /// that answers. Throws `PairingRouteError` when none does.
    private func routedClient(current: CompanionClient) async throws -> CompanionClient {
        guard rotation.count > 1, let connection, let token else { return current }
        let routes = connection.automaticEndpoints
        let selection = await CompanionClient.firstAnsweringRoute(among: routes, of: connection)
        if Task.isCancelled { throw CancellationError() }
        guard let winner = selection.winner else {
            throw PairingRouteError(
                attemptedHosts: routes.map(\.url),
                computerName: connection.name,
                failures: selection.failures
            )
        }
        guard rotation.currentEndpoint?.url != winner.url
                || current.connection.activeEndpoint?.url != winner.url else { return current }
        rotation = CandidateRotation(endpoints: [winner] + routes.filter { $0.url != winner.url })
        let next = CompanionClient(connection: connection.dialing(winner), token: token)
        client = next
        return next
    }

    /// The phone moved to another network: dial again now instead of waiting
    /// for the stream to notice.
    func networkPathChanged() {
        guard client != nil, streamTask != nil else { return }
        restartStream()
    }

    /// Persist the route that carried a live stream. Legacy host lists promote
    /// it for the next launch; typed lists keep their explicit policy order.
    private func rememberWorkingRoute() {
        guard let winner = rotation.currentEndpoint, var updated = connection,
              updated.activeEndpoint?.url != winner.url else { return }
        updated.promote(winner)
        persistActiveConnection(updated)
    }

    /// Learn routes enabled after this phone originally paired. The endpoint
    /// response is authenticated with the existing device token and is a
    /// replacement snapshot, but failure is deliberately non-fatal: older
    /// sidecars return 404 and a transient refresh error must not tear down a
    /// perfectly healthy event stream.
    private func refreshConnectionMetadata(using sourceClient: CompanionClient) {
        guard let connectionID = connection?.id else { return }
        let workingEndpoint = rotation.currentEndpoint ?? sourceClient.connection.activeEndpoint
        endpointRefreshTask?.cancel()
        endpointRefreshTask = Task { [weak self] in
            do {
                let metadata = try await sourceClient.connectionMetadata()
                try Task.checkCancellation()
                guard let self,
                      self.connection?.id == connectionID,
                      self.client?.connection.baseURL == sourceClient.connection.baseURL,
                      var updated = self.connection
                else { return }

                updated.reconcile(metadata)
                self.persistActiveConnection(updated)

                // Keep the currently live route first until this stream ends.
                // CandidateRotation applies the same no-downgrade policy used
                // by pairing, while the saved connection uses advertised
                // security priorities on the next launch.
                let liveRoutes = workingEndpoint.map { route in
                    [route] + updated.orderedEndpoints.filter { $0.url != route.url }
                } ?? updated.orderedEndpoints
                self.rotation = CandidateRotation(endpoints: liveRoutes)
                log.info("refreshed \(metadata.endpoints.count, privacy: .public) companion routes")
            } catch is CancellationError {
                return
            } catch {
                log.debug("endpoint refresh unavailable: \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    /// Replace the stored address by hand, keeping the pairing and its token.
    /// False when the text does not parse as a host or host:port.
    @discardableResult
    func updateAddress(_ text: String) -> Bool {
        guard var updated = connection, let parsed = Connection.parse(text) else { return false }
        guard let endpoint = parsed.activeEndpoint ?? CompanionEndpoint.direct(
            host: parsed.host,
            port: parsed.port,
            priority: 0
        ) else { return false }
        updated.resetRoutePolicy(selecting: endpoint)
        persistActiveConnection(updated)
        rotation = CandidateRotation(endpoints: updated.orderedEndpoints)
        if let token {
            client = CompanionClient(connection: updated.dialing(endpoint), token: token)
        }
        // Dial the new address now rather than on the next backoff tick —
        // someone who just typed an address is watching the banner.
        restartStream()
        connect()
        return true
    }

    // MARK: - Workspace switch

    /// Opens `workspaceId` on the computer. The path is inert until the app gives the flow a proof of the paired
    /// computer's key: without it the result is `.inactive` and no request leaves the phone. This slice is
    /// plumbing. It does not guarantee that a bearer reaches the pinned computer: the identity read before a
    /// request is a check at one moment, not authentication of the peer (seira#540, seira#546). A pairing with no
    /// pinned server identity does not start: the result is `.needsPairing`. The pin moves only as
    /// `WorkspaceSwitchGuard` allows. A result that is not `.switched` keeps the old pin.
    @discardableResult
    func switchWorkspace(_ workspaceId: String) async throws -> WorkspaceSwitchResult {
        guard let client, let current = connection else { return .needsPairing }
        let result = try await workspaceSwitch.start(
            workspaceId: workspaceId,
            pairingId: current.id,
            pin: current.serverEnvironmentId,
            transport: client
        )
        return applyWorkspaceSwitch(result, pairingId: current.id)
    }

    /// Reads the switch that waits, once. Call it again later while it answers `.waiting`.
    @discardableResult
    func finishWorkspaceSwitch() async -> WorkspaceSwitchResult {
        guard let client, let current = connection else { return .needsPairing }
        let result = await workspaceSwitch.finish(pairingId: current.id, transport: client)
        return applyWorkspaceSwitch(result, pairingId: current.id)
    }

    /// The one place the pin moves: one write of the pairing, then a new client and a new stream.
    private func applyWorkspaceSwitch(_ result: WorkspaceSwitchResult, pairingId: String) -> WorkspaceSwitchResult {
        guard case let .switched(environmentId) = result else { return result }
        // The person may have changed pairing while the switch ran: the pin of the old pairing stays.
        guard var updated = connection, updated.id == pairingId else { return .rejected(.pairingChanged) }
        updated.serverEnvironmentId = environmentId
        persistActiveConnection(updated)
        if let token, let active = client {
            // The new client keeps the route the old one dialed; only the pin differs.
            var dialed = active.connection
            dialed.serverEnvironmentId = environmentId
            client = CompanionClient(connection: dialed, token: token)
        }
        restartStream()
        return result
    }

    // MARK: - Actions
    //
    // Each of these does the thing and lets the event stream deliver the
    // result. Nothing here writes to `state` optimistically: the harness is
    // the source of truth, and a phone that draws its own version of events
    // is a phone that disagrees with the laptop.

    /// Called after a message the person wrote reaches the computer, with the bot that got it.
    var onPersonSent: ((String, Bot) -> Void)?

    func send(_ text: String, to chat: Chat) async {
        let runtime = runtimeGeneration
        let connectionID = client?.connection.id
        var receipt: SendReceipt?
        await perform {
            switch chat {
            case let .bot(bot): receipt = try await $0.send(text: text, toBot: bot.id, threadId: bot.threadId)
            case let .room(room): receipt = try await $0.send(text: text, toRoom: room.id)
            }
        }
        // The receipt describes a queue on the computer this request went
        // to. A machine switched mid-flight has already reset state for the
        // computer now on screen, and that row must not land in it.
        guard runtimeGeneration == runtime, client?.connection.id == connectionID else { return }
        if receipt != nil, case let .bot(bot) = chat { onPersonSent?(text, bot) }
        rememberQueuedSend(from: receipt, text: text)
    }

    /// Send a composer draft with app-owned attachments. The destination
    /// includes the exact active thread at tap time, so neither a desktop task
    /// switch nor an upload delay can move the message elsewhere. Callers only
    /// clear their draft when this returns true.
    func send(
        text: String,
        attachments: [PendingMessageAttachment],
        to chat: Chat
    ) async -> Bool {
        guard let client else {
            actionError = "This computer is offline."
            return false
        }
        let connectionID = client.connection.id
        let runtime = runtimeGeneration
        actionError = nil
        do {
            try AttachmentPolicy.validate(attachments)
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty || !attachments.isEmpty else {
                actionError = "Write a message or attach a file first."
                return false
            }

            if attachments.contains(where: { $0.kind == .image }) {
                let capable: Set<String>?
                do {
                    capable = try await client.imageCapableInstanceIDsIfVisible()
                } catch APIError.status(code: 404, message: _) {
                    actionError = "Update Seira on this computer before sending images."
                    return false
                }
                if let capable, !imageSupported(by: chat, capableInstances: capable) {
                    actionError = imageCompatibilityMessage(for: chat)
                    return false
                }
            }

            let destination = chat.destination
            let draftKey = AttachmentDraftKey(
                destination: destination,
                text: text,
                attachmentIDs: attachments.map(\.id)
            )
            if attachmentSendIDs.count >= 20, attachmentSendIDs[draftKey] == nil {
                attachmentSendIDs.removeAll(keepingCapacity: true)
            }
            let sendID = attachmentSendIDs[draftKey] ?? UUID().uuidString
            attachmentSendIDs[draftKey] = sendID

            var uploaded: [SharedAttachmentReference] = []
            uploaded.reserveCapacity(attachments.count)
            for attachment in attachments {
                try Task.checkCancellation()
                let mime = AttachmentPolicy.normalizedMIME(attachment.mime)
                switch attachment.kind {
                case .image:
                    let path = try await client.uploadImage(
                        data: attachment.data,
                        mime: mime,
                        uploadId: attachment.id.uuidString
                    )
                    uploaded.append(SharedAttachmentReference(
                        path: path,
                        kind: .image,
                        displayName: attachment.name
                    ))
                case .file:
                    let file = try await client.uploadFile(
                        data: attachment.data,
                        name: attachment.name,
                        mime: mime,
                        uploadId: attachment.id.uuidString
                    )
                    uploaded.append(SharedAttachmentReference(
                        path: file.path,
                        kind: .file,
                        displayName: file.name
                    ))
                }
            }

            let message = SharedMessageComposer.compose(
                instruction: text,
                text: [],
                urls: [],
                attachments: uploaded
            )
            let receipt = try await client.send(text: message, to: destination, sendId: sendID)
            // The send succeeded on the computer it was addressed to, so the
            // draft clears either way. Its queue row belongs to that computer,
            // and must not be drawn on one selected mid-upload.
            if runtimeGeneration == runtime, self.client?.connection.id == connectionID {
                rememberQueuedSend(from: receipt, text: trimmed.isEmpty ? message : trimmed)
                if attachments.isEmpty, case let .bot(bot) = chat { onPersonSent?(trimmed, bot) }
                attachmentSendIDs.removeValue(forKey: draftKey)
                actionError = nil
            }
            return true
        } catch is CancellationError {
            return false
        } catch let error as APIError where error.isUnauthorized {
            guard runtimeGeneration == runtime else { return false }
            status = .unauthorized
            actionError = error.localizedDescription
            return false
        } catch {
            guard runtimeGeneration == runtime else { return false }
            actionError = error.localizedDescription
            return false
        }
    }

    /// The harness's answer to a send, when it held the message instead of
    /// delivering it. This is wire state, not optimism: the row exists
    /// because the computer said it does, identified by its queueId.
    private func rememberQueuedSend(from receipt: SendReceipt?, text: String) {
        guard let receipt, receipt.queued == true,
              let queueId = receipt.queueId, let threadId = receipt.threadId
        else { return }
        state.rememberQueued(
            QueuedSend(
                queueId: queueId,
                text: text,
                reason: receipt.reason == "capacity" ? "capacity" : nil
            ),
            threadId: threadId
        )
    }

    /// Take back a held message. The row only goes when the computer agrees;
    /// an entry that already drained counts as agreement.
    /// True only when the computer confirmed cancellation, so an
    /// edit never hands back words that already joined a turn.
    @discardableResult
    func cancelQueued(_ send: QueuedSend, threadId: String, in chat: Chat) async -> Bool {
        let runtime = runtimeGeneration
        let connectionID = client?.connection.id
        let destination: MessageDestination
        switch chat {
        case let .bot(bot): destination = .bot(id: bot.id, threadId: threadId)
        case let .room(room): destination = .room(id: room.id, threadId: threadId)
        }
        var agreed = false
        var cancelled = false
        await perform {
            cancelled = try await $0.cancelQueued(queueId: send.queueId, to: destination)
            agreed = true
        }
        // The cancel landed on the computer that owned the row. One selected
        // mid-request has already reset state; its rows are not this cancel's
        // to retire.
        guard agreed, runtimeGeneration == runtime, client?.connection.id == connectionID else { return false }
        state.cancelQueued(queueId: send.queueId, threadId: threadId)
        return cancelled
    }

    /// Run Claude Code's updater for one engine instance on the computer.
    /// Returns the version it now reports. Throws with the harness's own
    /// message (already written for people) so the card can show it; an
    /// unpaired device is flagged the same way `perform` does.
    func updateClaude(instanceId: String) async throws -> String {
        guard let client else { throw APIError.transport("Not connected to a computer.") }
        let binding = bindRuntime()
        do {
            return try await client.updateClaude(instanceId: instanceId)
        } catch let error as APIError where error.isUnauthorized {
            // A computer this phone has left does not speak for the next one.
            guard isCurrent(binding) else { throw CancellationError() }
            status = .unauthorized
            throw error
        }
    }

    private func imageSupported(by chat: Chat, capableInstances: Set<String>) -> Bool {
        switch chat {
        case let .bot(bot):
            return capableInstances.contains(bot.currentTaskModelSelection.instanceId)
        case let .room(room):
            return !room.memberIds.isEmpty && room.memberIds.allSatisfy { id in
                guard let bot = state.bot(id) else { return false }
                return capableInstances.contains(bot.modelSelection.instanceId)
            }
        }
    }

    private func imageCompatibilityMessage(for chat: Chat) -> String {
        switch chat {
        case let .bot(bot):
            return "\(bot.name)'s current model doesn't support images. Choose another model or remove the image."
        case .room:
            return "Every bot that may answer in this channel must use a model that supports images."
        }
    }

    /// Fetch one app-owned attachment through the message that introduced it.
    /// The caller owns presentation errors so a failed thumbnail or preview can
    /// explain itself beside the attachment that was tapped.
    func fetchAttachment(
        threadId: String,
        messageId: String,
        path: String,
        cacheResult: Bool = false
    ) async throws -> DownloadedFile {
        guard let client else {
            throw APIError.transport("This computer is offline.")
        }
        let cacheKey = "\(threadId)\u{1F}\(messageId)\u{1F}\(path)"
        if cacheResult,
           let cached = attachmentCache.object(forKey: cacheKey as NSString) {
            return cached.value
        }
        let generation = attachmentCacheGeneration
        do {
            // Keep this structured. When the row scrolls away SwiftUI cancels
            // its task, which now propagates directly into URLSession instead
            // of leaving a shared unstructured download running.
            let download = try await client.downloadFile(
                threadId: threadId,
                messageId: messageId,
                path: path
            )
            try Task.checkCancellation()
            guard generation == attachmentCacheGeneration else { throw CancellationError() }
            if cacheResult {
                attachmentCache.setObject(
                    CachedAttachmentDownload(download),
                    forKey: cacheKey as NSString,
                    cost: download.data.count
                )
            }
            return download
        } catch let error as APIError where error.isUnauthorized {
            // A cancelled request from the previous computer may finish after
            // a switch. Its 401 belongs to that old token and must not evict
            // the current live session.
            guard generation == attachmentCacheGeneration, !Task.isCancelled else {
                throw CancellationError()
            }
            status = .unauthorized
            throw error
        } catch {
            if Task.isCancelled || generation != attachmentCacheGeneration {
                throw CancellationError()
            }
            throw error
        }
    }

    /// Fetch and materialize an attachment in a protected temporary directory
    /// for Quick Look, markdown/text preview, and the system share sheet.
    func prepareAttachmentPreview(
        threadId: String,
        messageId: String,
        path: String,
        cacheResult: Bool = false
    ) async throws -> DownloadedFile {
        let download = try await fetchAttachment(
            threadId: threadId,
            messageId: messageId,
            path: path,
            cacheResult: cacheResult
        )
        try Task.checkCancellation()
        let preparation = Task.detached(priority: .userInitiated) {
            // Content-Disposition is the server's canonical, sanitised name.
            // The transport tag's `name` is presentation-only and must never
            // choose the on-disk preview/share filename.
            try Self.materializePreview(download: download, filename: download.filename)
        }
        let prepared = try await withTaskCancellationHandler {
            try await preparation.value
        } onCancel: {
            preparation.cancel()
        }
        do {
            try Task.checkCancellation()
            return prepared
        } catch {
            Self.removePreview(at: prepared.localURL)
            throw error
        }
    }

    /// Compatibility for file links in assistant markdown. User attachment
    /// cards use the throwing API above so their feedback remains local.
    func downloadFile(
        threadId: String,
        messageId: String,
        path: String
    ) async -> DownloadedFile? {
        actionError = nil
        do {
            let download = try await prepareAttachmentPreview(
                threadId: threadId,
                messageId: messageId,
                path: path
            )
            actionError = nil
            return download
        } catch is CancellationError {
            return nil
        } catch {
            actionError = error.localizedDescription
            return nil
        }
    }

    private func resetAttachmentCache() {
        attachmentCacheGeneration += 1
        attachmentCache.removeAllObjects()
    }

    nonisolated private static func materializePreview(
        download: DownloadedFile,
        filename: String
    ) throws -> DownloadedFile {
        let manager = FileManager.default
        let root = manager.temporaryDirectory
            .appendingPathComponent("SeiraFilePreviews", isDirectory: true)
        let directory = root.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try Task.checkCancellation()
        try manager.createDirectory(
            at: directory,
            withIntermediateDirectories: true,
            attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication]
        )
        let fileURL = directory.appendingPathComponent(filename, isDirectory: false)
        do {
            try download.data.write(
                to: fileURL,
                options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication]
            )
            try Task.checkCancellation()
            return DownloadedFile(
                data: download.data,
                filename: filename,
                contentType: download.contentType,
                localURL: fileURL
            )
        } catch {
            try? manager.removeItem(at: directory)
            throw error
        }
    }

    nonisolated private static func removePreview(at fileURL: URL?) {
        guard let fileURL else { return }
        try? FileManager.default.removeItem(at: fileURL.deletingLastPathComponent())
    }

    private static func removeStaleFilePreviews() {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("SeiraFilePreviews", isDirectory: true)
        try? FileManager.default.removeItem(at: root)
    }

    func answer(chat: Chat, card: OptionCard, choice: String, rememberingPermission: Bool = true) async {
        guard let requestId = card.requestId else { return }
        if rememberingPermission, card.shouldRememberPermission(for: choice), case let .bot(bot) = chat {
            await alwaysAllow(bot: bot, card: card)
        }
        await answer(
            threadId: chat.threadId,
            requestId: requestId,
            choice: choice,
            isPermission: card.isPermission,
            behavior: card.responseBehavior(for: choice),
            reviewedSha256: card.skillRequest?.reviewedSha256
        )
    }

    /// Synchronously seal a credential before the caller starts an async
    /// request. The caller can then erase its input immediately and retain
    /// only this ciphertext value for an exact, idempotent retry.
    func prepareCredential(
        _ value: String,
        chat: Chat,
        message: Message,
        secret: SecretRequestCardData
    ) throws -> PreparedPhoneCredential {
        guard let client, let connection else {
            throw APIError.transport("This computer is offline.")
        }
        guard let publicKey = connection.secretPublicKey,
              let deviceId = connection.companionDeviceId,
              let target = secret.target,
              let requestKey = secret.requestKey
        else { throw PhoneSecretError.unavailable }
        guard client.connection.activeEndpoint?.protectsCredentials == true else {
            throw PhoneSecretError.insecureTransport
        }

        let botId = try credentialBotID(chat: chat, message: message)
        let context = PhoneSecretRequestContext(
            deviceId: deviceId,
            botId: botId,
            threadId: chat.threadId,
            messageId: message.id,
            target: target,
            requestKey: requestKey
        )
        let keyId = try PhoneSecretCrypto.publicKeyId(publicKey)
        let requestIdentity = phoneCredentialRequestIdentity(
            connectionID: connection.id,
            botID: botId,
            context: context,
            keyID: keyId
        )
        if let prepared = preparedPhoneCredentials[requestIdentity] {
            return prepared
        }
        guard #available(iOS 17.0, *) else {
            // HPKE, which seals the credential end to end, is iOS 17 and up.
            // There is no weaker path worth offering for a secret.
            throw PhoneSecretError.requiresNewerOS
        }
        let envelope = try PhoneSecretCrypto.encrypt(
            value,
            publicKey: publicKey,
            context: context
        )

        let prepared = PreparedPhoneCredential(
            requestIdentity: requestIdentity,
            connectionID: connection.id,
            botID: botId,
            messageID: message.id,
            envelope: envelope
        )
        preparedPhoneCredentials[requestIdentity] = prepared
        return prepared
    }

    /// Recover an ambiguous ciphertext-only operation when a card view is
    /// recreated. This is deliberately in-memory: a force-quit forgets it,
    /// while ordinary navigation, AutoFill, and reconnects do not.
    func preparedCredential(
        chat: Chat,
        message: Message,
        secret: SecretRequestCardData
    ) -> PreparedPhoneCredential? {
        guard let connection,
              let publicKey = connection.secretPublicKey,
              let deviceId = connection.companionDeviceId,
              let target = secret.target,
              let requestKey = secret.requestKey,
              let botId = try? credentialBotID(chat: chat, message: message),
              let keyId = try? PhoneSecretCrypto.publicKeyId(publicKey)
        else { return nil }
        let context = PhoneSecretRequestContext(
            deviceId: deviceId,
            botId: botId,
            threadId: chat.threadId,
            messageId: message.id,
            target: target,
            requestKey: requestKey
        )
        return preparedPhoneCredentials[phoneCredentialRequestIdentity(
            connectionID: connection.id,
            botID: botId,
            context: context,
            keyID: keyId
        )]
    }

    func discardPreparedCredential(_ prepared: PreparedPhoneCredential) {
        if preparedPhoneCredentials[prepared.requestIdentity] == prepared {
            preparedPhoneCredentials.removeValue(forKey: prepared.requestIdentity)
        }
    }

    private func credentialBotID(chat: Chat, message: Message) throws -> String {
        switch chat {
        case let .bot(bot): return bot.id
        case .room:
            guard let sender = message.from?.botId else {
                throw PhoneSecretError.invalidRequest
            }
            return sender
        }
    }

    private func phoneCredentialRequestIdentity(
        connectionID: String,
        botID: String,
        context: PhoneSecretRequestContext,
        keyID: String
    ) -> String {
        [
            connectionID,
            keyID,
            botID,
            context.threadId,
            context.messageId,
            context.target,
            context.requestKey,
        ].joined(separator: "\u{0}")
    }

    /// Send one already-sealed operation. A retry deliberately reuses the
    /// same HPKE envelope; the desktop derives its idempotency key from these
    /// bytes, so a lost response cannot cause a second provider save.
    func provideCredential(_ prepared: PreparedPhoneCredential) async throws {
        guard let client, let connection else {
            throw APIError.transport("This computer is offline.")
        }
        guard connection.id == prepared.connectionID,
              connection.companionDeviceId == prepared.envelope.deviceId,
              let publicKey = connection.secretPublicKey,
              (try? PhoneSecretCrypto.publicKeyId(publicKey)) == prepared.envelope.keyId
        else { throw PhoneSecretError.unavailable }
        guard client.connection.activeEndpoint?.protectsCredentials == true else {
            throw PhoneSecretError.insecureTransport
        }

        let binding = bindRuntime()
        do {
            try await client.provideCredential(
                botId: prepared.botID,
                messageId: prepared.messageID,
                envelope: prepared.envelope
            )
        } catch let error as APIError where error.isUnauthorized {
            guard isCurrent(binding) else { throw CancellationError() }
            status = .unauthorized
            throw error
        }
    }

    /// The same answer, from something that only has the ids — the Live
    /// Activity's buttons.
    func answer(
        threadId: String,
        requestId: String,
        choice: String,
        isPermission: Bool,
        behavior preset: String? = nil,
        reviewedSha256: String? = nil
    ) async {
#if DEBUG
        if answerListingDemo(threadId: threadId, requestId: requestId, choice: choice) { return }
#endif
        await perform {
            _ = try await $0.answer(
                option: choice,
                isPermission: isPermission,
                threadId: threadId,
                requestId: requestId,
                behavior: preset,
                reviewedSha256: reviewedSha256
            )
        }
    }

    /// What became of an answer typed in words.
    enum TypedAnswerResult: Equatable {
        /// The computer took it as the answer; the card settles with it.
        case answered
        /// The question went away first and took nothing. The words are
        /// still the person's to send as an ordinary message.
        case gone
        /// Not delivered (offline, refused). Carries what to show.
        case failed(String)
    }

    /// A question answered in words, from its card's field or the composer:
    /// the same respond route the card's buttons use, but reporting back so
    /// the caller can keep the words when they did not land.
    func answer(chat: Chat, card: OptionCard, inWords answer: String) async -> TypedAnswerResult {
        guard let client, let requestId = card.requestId else {
            return .failed(String(localized: "This computer is offline."))
        }
        let runtime = runtimeGeneration
        do {
            let outcome = try await client.respond(
                threadId: chat.threadId,
                requestId: requestId,
                behavior: "answer",
                message: answer
            )
            return outcome == "unavailable" ? .gone : .answered
        } catch let error as APIError where error.isUnauthorized {
            if runtimeGeneration == runtime { status = .unauthorized }
            return .failed(error.localizedDescription)
        } catch {
            return .failed(error.localizedDescription)
        }
    }

    /// "Always allow" — the grant key comes from the card, never from
    /// anything derived here, so the phone and the harness cannot disagree
    /// about what was just permitted.
    func alwaysAllow(bot: Bot, card: OptionCard) async {
        guard let key = card.allowKey else { return }
        await perform { try await $0.alwaysAllow(botId: bot.id, key: key, threadId: bot.threadId) }
    }

    /// Allow this tool for the rest of the session. Sent only when the card says the
    /// computer honors it; the phone never invents the grant.
    func allowForSession(chat: Chat, card: OptionCard, advancedMode: Bool) async {
        guard card.offersSessionAllow(advancedMode: advancedMode), let requestId = card.requestId else { return }
        await perform {
            try await $0.respond(
                threadId: chat.threadId,
                requestId: requestId,
                behavior: "allow",
                reviewedSha256: nil,
                always: true
            )
        }
    }

    /// Summarize the older messages of a bot's thread. True once the computer accepted the request.
    func compact(bot: Bot) async -> Bool {
        guard let client else { return false }
        let binding = bindRuntime()
        do {
            try await client.compact(botId: bot.id, threadId: bot.threadId)
            return isCurrent(binding)
        } catch { report(error, for: binding); return false }
    }

    /// Make a new bot. The harness chooses its name, colour and greeting, so
    /// one made here is indistinguishable from one made on the desktop.
    ///
    /// Creating a bot does not broadcast — the desktop adds it optimistically
    /// too — so the new bot is folded in here rather than waited for. Return
    /// it so the caller can open it, which is the only reason anyone taps the
    /// button.
    @discardableResult
    func createBot() async -> Bot? {
        guard let client else { return nil }
        let binding = bindRuntime()
        do {
            let bot = try await client.createBot()
            guard commit(.bot(bot), for: binding) else { return nil }
            return bot
        } catch {
            report(error, for: binding)
            return nil
        }
    }

    /// Make a room from the phone. Same shape as `createBot`: fold it in
    /// rather than wait for a broadcast, and hand it back so it can be opened.
    @discardableResult
    func createRoom(name: String?, memberIds: [String]) async -> Room? {
        guard let client else { return nil }
        let binding = bindRuntime()
        do {
            let room = try await client.createRoom(name: name, memberIds: memberIds)
            guard commit(.room(room), for: binding) else { return nil }
            return room
        } catch {
            report(error, for: binding)
            return nil
        }
    }

    /// Create a sidebar section by assigning its complete starting set in one
    /// request. The server commits the batch before returning, then these
    /// folds make the roster move immediately instead of waiting for SSE.
    @discardableResult
    func assignSection(name: String, botIds: [String], reportsError: Bool = true) async -> [Bot]? {
        guard let client else { return nil }
        let binding = bindRuntime()
        do {
            let assignment = try await client.assignSection(name: name, botIds: botIds)
            guard isCurrent(binding) else { return nil }
            for bot in assignment.bots { state.apply(.bot(bot)) }
            if let names = assignment.sections { state.setDeclaredSections(names) }
            return assignment.bots
        } catch {
            if reportsError { report(error, for: binding) }
            return nil
        }
    }

    func interrupt(bot: Bot) async {
        await perform { try await $0.interrupt(botId: bot.id, threadId: bot.threadId) }
    }

    /// Sends the person's newest message of this thread again, in place of the failed turn. The
    /// Live Activity's Try again runs it; the chat's own button does the same through `edit`.
    func retryLast(botId: String, threadId: String) async {
        guard let bot = state.bot(forThread: threadId), bot.id == botId, bot.busy != true,
              state.pendingEdits[threadId] == nil,
              let message = lastUserMessage(in: state.visibleTranscript(forThread: threadId)) else { return }
        await edit(message, for: bot, text: message.text ?? "")
    }

    /// Stop the turn running in this conversation — a bot's thread or a room.
    func interrupt(_ chat: Chat) async {
        switch chat {
        case let .bot(bot): await interrupt(bot: bot)
        case let .room(room): await perform { try await $0.interrupt(groupId: room.id, threadId: room.threadId) }
        }
    }

    /// Run one call against the active computer, marking the pairing
    /// unauthorized when the computer says so.
    private func withClient<T>(_ call: (CompanionClient) async throws -> T) async throws -> T {
        guard let client else { throw APIError.transport("This computer is offline.") }
        return try await withClient(client, call: call)
    }

    /// Run one call against a particular computer. Local VM control holds on
    /// to the client that granted its lease, so joining the desktop and
    /// handing back reach that computer even after the phone has switched
    /// to another one in Settings. While that computer is still the active
    /// one, the call goes down its current route: a lease must not be
    /// released through an address the session has since moved away from.
    private func withClient<T>(_ client: CompanionClient, call: (CompanionClient) async throws -> T) async throws -> T {
        let servesThisComputer = self.client?.connection.id == client.connection.id
        let binding = bindRuntime()
        let client = servesThisComputer ? self.client ?? client : client
        do {
            return try await call(client)
        } catch let error as APIError where error.isUnauthorized {
            // As for screenshots: a call answered by the computer the phone
            // has since switched away from, or by an earlier runtime of the
            // same pairing, must not evict the new session.
            guard !Task.isCancelled, servesThisComputer, isCurrent(binding) else {
                throw CancellationError()
            }
            status = .unauthorized
            throw error
        }
    }

    /// The control lease this phone uses for one bot on one computer. Kept
    /// across launches, so a session the app never got to hand back (it was
    /// killed while driving) can be taken again and released, rather than
    /// leaving the bot locked behind a lease nobody remembers.
    private func localVmLease(for bot: Bot, on client: CompanionClient) -> String {
        let key = "localVmControlLease.\(client.connection.id).\(bot.id)"
        if let saved = UserDefaults.standard.string(forKey: key) { return saved }
        let lease = "phone-" + UUID().uuidString
        UserDefaults.standard.set(lease, forKey: key)
        return lease
    }

    /// Take the bot's computer under this phone's lease and open its Local
    /// VM's relayed desktop. Any failure after asking hands the computer
    /// straight back, so a failed attempt never leaves the bot locked out —
    /// except when someone else holds it: then there is nothing of ours to
    /// release, and closing viewers could disturb theirs.
    ///
    /// The client that answered the take comes back with the lease: the
    /// caller hands back through it, so a computer switched away from in
    /// Settings is still released rather than left paused under our lease.
    func takeLocalVm(for bot: Bot) async throws -> (request: URLRequest, password: String?, leaseId: String, client: CompanionClient) {
        guard let client else { throw APIError.transport("This computer is offline.") }
        let leaseId = localVmLease(for: bot, on: client)
        var handBackOnFailure = true
        do {
            let state = try await withClient(client) { try await $0.computerControl(botId: bot.id, take: true, leaseId: leaseId) }
            if state.held, state.owned == false {
                handBackOnFailure = false
                throw APIError.transport("Someone else is already controlling this computer.")
            }
            guard state.held else { throw APIError.transport("The computer could not be taken. Try again.") }
            return try await withClient(client) { client in
                let viewer = try await client.localVmViewer(botId: bot.id, threadId: bot.threadId, leaseId: leaseId)
                return (try client.viewerSocketRequest(viewer), viewer.password, leaseId, client)
            }
        } catch {
            if handBackOnFailure { await handBackDetached(bot: bot, leaseId: leaseId, client: client) }
            throw error
        }
    }

    /// Hand back from a task of its own, so cancelling whatever asked (the
    /// person left mid-take) cannot cancel the release with it.
    func handBackDetached(bot: Bot, leaseId: String, client: CompanionClient) async {
        await Task { await self.handBackLocalVm(for: bot, leaseId: leaseId, client: client) }.value
    }

    /// Close this device's viewer and release the lease on the computer that
    /// granted it, finishing even if the app is on its way to the background.
    /// Best effort: releasing a lease that no longer holds anything is a
    /// no-op on the harness.
    func handBackLocalVm(for bot: Bot, leaseId: String, client: CompanionClient) async {
        let task = UIApplication.shared.beginBackgroundTask(withName: "Hand back the Local VM")
        defer { if task != .invalid { UIApplication.shared.endBackgroundTask(task) } }
        _ = try? await withClient(client) { try await $0.closeViewer(botId: bot.id) }
        _ = try? await withClient(client) { try await $0.computerControl(botId: bot.id, take: false, leaseId: leaseId) }
    }

    func localVmScreenshot(for bot: Bot) async throws -> LocalVmScreenshot {
        guard let client else { throw APIError.transport("This computer is offline.") }
        let binding = bindRuntime()
        do {
            return try await client.localVmScreenshot(botId: bot.id, threadId: bot.threadId)
        } catch let error as APIError where error.isUnauthorized {
            // A poll still in flight when the phone switched computers must
            // not evict the new session with the old token's 401.
            guard !Task.isCancelled, isCurrent(binding) else {
                throw CancellationError()
            }
            status = .unauthorized
            throw error
        }
    }

    func markRead(_ chat: Chat) async {
        await perform(quietly: true) {
            switch chat {
            case let .bot(bot): try await $0.markRead(botId: bot.id, threadId: bot.threadId)
            case let .room(room): try await $0.markRead(roomId: room.id)
            }
        }
    }

    func loadOlder(threadId: String) async {
        guard let client, let oldest = state.transcript(forThread: threadId).first else { return }
        let binding = bindRuntime()
        do {
            let page = try await client.messages(threadId: threadId, before: oldest.id, limit: 50)
            guard isCurrent(binding) else { return }
            state.prepend(page, toThread: threadId)
        } catch {
            report(error, for: binding)
        }
    }

    /// A pinned background thread may not be in a fresh fleet snapshot.
    func loadThreadIfNeeded(_ threadId: String) async {
        guard let client, !state.hasLoadedPage(forThread: threadId) else { return }
        let binding = bindRuntime()
        do {
            let page = try await client.messages(threadId: threadId)
            guard isCurrent(binding) else { return }
            state.merge(page, intoThread: threadId)
        } catch { if !Task.isCancelled { report(error, for: binding) } }
    }

    func image(threadId: String, messageId: String) async -> Data? {
        try? await client?.image(threadId: threadId, messageId: messageId)
    }

    func search(_ query: String) async -> [SearchHit] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count >= 2, let client else { return [] }
        let binding = bindRuntime()
        do {
            let hits = try await client.search(trimmed)
            return isCurrent(binding) ? hits : []
        } catch {
            report(error, for: binding)
            return []
        }
    }

    /// Resolve a SQLite search hit into the live task/branch, load a page
    /// around it, and hand navigation the current chat record.
    func open(_ hit: SearchHit) async -> Chat? {
        guard let client else { return nil }
        let binding = bindRuntime()
        do {
            if let botId = hit.botId, var bot = state.bot(botId) {
                if bot.threadId != hit.threadId {
                    bot = try await client.switchTask(botId: bot.id, threadId: hit.threadId)
                    guard commit(.bot(bot), for: binding) else { return nil }
                }
                if !hit.onActivePath {
                    let leaf = try await client.setActiveBranch(botId: bot.id, messageId: hit.messageId, threadId: hit.threadId)
                    guard commit(.thread(threadId: hit.threadId, activeLeafId: leaf), for: binding) else { return nil }
                }
                let page = try await client.messages(threadId: hit.threadId, around: hit.messageId)
                guard isCurrent(binding) else { return nil }
                state.merge(page, intoThread: hit.threadId)
                focusedMessageId = hit.messageId
                return state.bot(forThread: hit.threadId).map(Chat.bot)
            }
            if let groupId = hit.groupId,
               var room = state.rooms.first(where: { $0.id == groupId }) {
                if room.threadId != hit.threadId {
                    room = try await client.switchTask(groupId: room.id, threadId: hit.threadId)
                    guard commit(.room(room), for: binding) else { return nil }
                }
                let page = try await client.messages(threadId: hit.threadId, around: hit.messageId)
                guard isCurrent(binding) else { return nil }
                state.merge(page, intoThread: hit.threadId)
                focusedMessageId = hit.messageId
                return state.rooms.first(where: { $0.id == groupId }).map(Chat.room)
            }
        } catch { report(error, for: binding) }
        return nil
    }

    func consumeFocus(_ messageId: String) {
        if focusedMessageId == messageId { focusedMessageId = nil }
    }

    @discardableResult
    func createTask(for bot: Bot, title: String?) async -> Bot? {
        guard let client else { return nil }
        let binding = bindRuntime()
        do {
            let updated = try await client.createTask(botId: bot.id, title: title)
            guard commit(.bot(updated), for: binding) else { return nil }
            return updated
        } catch { report(error, for: binding); return nil }
    }

    @discardableResult
    func switchTask(_ task: BotTask, for bot: Bot) async -> Bot? {
        guard let client else { return nil }
        let binding = bindRuntime()
        do {
            let updated = try await client.switchTask(botId: bot.id, threadId: task.threadId)
            guard commit(.bot(updated), for: binding) else { return nil }
            return updated
        } catch { report(error, for: binding); return nil }
    }

    @discardableResult
    func renameTask(_ task: BotTask, for bot: Bot, title: String) async -> Bool {
        guard let client else { return false }
        let binding = bindRuntime()
        do {
            try await client.renameTask(botId: bot.id, threadId: task.threadId, title: title)
            guard isCurrent(binding) else { return false }
            await refresh()
            return true
        } catch { report(error, for: binding); return false }
    }

    /// Snooze or wake a bot thread. Desktop parity: bots only — group
    /// threads have no snooze on the wire either.
    func snoozeTask(_ task: BotTask, for bot: Bot, snoozedUntil: Double?) async -> Bool {
        guard let client else { return false }
        let binding = bindRuntime()
        do {
            try await client.snoozeTask(botId: bot.id, threadId: task.threadId, snoozedUntil: snoozedUntil)
            guard isCurrent(binding) else { return false }
            await refresh()
            return true
        } catch { report(error, for: binding); return false }
    }

    @discardableResult
    func setTaskPinned(_ task: BotTask, pinned: Bool, in chat: Chat) async -> Bool {
        guard let client else { return false }
        let binding = bindRuntime()
        setPinnedLocally(task, pinned: pinned, in: chat)
        do {
            switch chat {
            case let .bot(bot):
                try await client.setTaskPinned(botId: bot.id, threadId: task.threadId, pinned: pinned)
            case let .room(room):
                try await client.setRoomTaskPinned(groupId: room.id, threadId: task.threadId, pinned: pinned, title: task.title)
            }
            guard isCurrent(binding) else { return false }
            await refresh()
            return true
        } catch {
            // The row belongs to the runtime that was paired when it moved; another runtime has its own rows.
            guard isCurrent(binding) else { return false }
            setPinnedLocally(task, pinned: task.pinned == true, in: chat)
            report(error, for: binding)
            return false
        }
    }

    /// Move the row before the server answers, and put it back if the write fails.
    private func setPinnedLocally(_ task: BotTask, pinned: Bool, in chat: Chat) {
        let value: Bool? = pinned ? true : nil
        switch chat {
        case let .bot(bot):
            guard let botIndex = state.bots.firstIndex(where: { $0.id == bot.id }),
                  var tasks = state.bots[botIndex].tasks,
                  let taskIndex = tasks.firstIndex(where: { $0.threadId == task.threadId }) else { return }
            tasks[taskIndex].pinned = value
            state.bots[botIndex].tasks = tasks
        case let .room(room):
            guard let roomIndex = state.rooms.firstIndex(where: { $0.id == room.id }),
                  var tasks = state.rooms[roomIndex].tasks,
                  let taskIndex = tasks.firstIndex(where: { $0.threadId == task.threadId }) else { return }
            tasks[taskIndex].pinned = value
            state.rooms[roomIndex].tasks = tasks
        }
    }

    @discardableResult
    func setTaskArchived(_ task: BotTask, for bot: Bot, archivedAt: Double?) async -> Bool {
        guard let client else { return false }
        let binding = bindRuntime()
        do {
            try await client.archiveTask(botId: bot.id, threadId: task.threadId, archivedAt: archivedAt)
            guard isCurrent(binding) else { return false }
            await refresh()
            return true
        } catch { report(error, for: binding); return false }
    }

    @discardableResult
    func deleteTask(_ task: BotTask, for bot: Bot) async -> Bot? {
#if DEBUG
        // The native UI fixture has no paired client. This explicit launch
        // mode exercises list updates and a partial batch failure entirely
        // offline, without touching a person's conversations.
        let arguments = ProcessInfo.processInfo.arguments
        if arguments.contains("-threads-preview-deletion"),
           var updated = state.bot(bot.id),
           task.threadId != bot.threadId,
           updated.visibleTasks.contains(where: { $0.threadId == task.threadId && !$0.isWorking }) {
            if arguments.contains("-threads-preview-deletion-fails-weekend")
                && task.threadId == "preview-weekend" {
                actionError = "Synthetic deletion failure"
                return nil
            }
            updated.tasks?.removeAll { $0.threadId == task.threadId }
            state.apply(.bot(updated))
            return updated
        }
#endif
        guard let client else { return nil }
        let binding = bindRuntime()
        do {
            let updated = try await client.deleteTask(botId: bot.id, threadId: task.threadId)
            guard commit(.bot(updated), for: binding) else { return nil }
            return updated
        } catch { report(error, for: binding); return nil }
    }

    @discardableResult
    func createTask(for room: Room, title: String?) async -> Bool {
        guard let client else { return false }
        let binding = bindRuntime()
        do { return commit(.room(try await client.createTask(groupId: room.id, title: title)), for: binding) }
        catch { report(error, for: binding); return false }
    }

    @discardableResult
    func switchTask(_ task: BotTask, for room: Room) async -> Bool {
        guard task.threadId != room.threadId else { return true }
        guard let client else { return false }
        let binding = bindRuntime()
        do { return commit(.room(try await client.switchTask(groupId: room.id, threadId: task.threadId)), for: binding) }
        catch { report(error, for: binding); return false }
    }

    @discardableResult
    func renameTask(_ task: BotTask, for room: Room, title: String) async -> Bool {
        guard let client else { return false }
        do {
            try await client.renameTask(groupId: room.id, threadId: task.threadId, title: title)
            await refresh()
            return true
        } catch { actionError = error.localizedDescription; return false }
    }

    @discardableResult
    func deleteTask(_ task: BotTask, for room: Room) async -> Bool {
        guard let client else { return false }
        let binding = bindRuntime()
        do { return commit(.room(try await client.deleteTask(groupId: room.id, threadId: task.threadId)), for: binding) }
        catch { report(error, for: binding); return false }
    }

    // MARK: - Agent profile

    /// The model catalog lives on the paired computer because availability
    /// depends on which engines are installed and signed in there.
    func modelInstances() async -> [Instance] {
        guard let client else { return [] }
        do {
            return try await client.instances()
        } catch {
            if !Task.isCancelled { actionError = error.localizedDescription }
            return []
        }
    }

    enum UsageLoad {
        case report(EngineLimitsReport)
        /// The computer does not share usage with this phone.
        case unavailable
        case failed
    }

    /// Usage never goes to `actionError`: a screen that cannot read it hides
    /// it or says so in place.
    func loadEngineLimits(refresh: Bool = false) async -> UsageLoad {
        guard canAdminister, let client else { return .unavailable }
        do {
            guard let report = try await client.engineLimits(refresh: refresh) else { return .unavailable }
            return .report(report)
        } catch {
            return .failed
        }
    }

    /// The model's name as the catalog words it, or its id when the catalog
    /// cannot be read.
    func modelLabel(for selection: ModelSelection) async -> String {
        guard let client, let instances = try? await client.instances() else { return selection.model }
        let instance = instances.first { $0.instanceId == selection.instanceId }
        return instance?.models.options.first { $0.id == selection.model }?.label ?? selection.model
    }

    func updateModel(_ selection: ModelSelection, for bot: Bot, updateBotDefault: Bool = false) async -> Bot? {
        guard let client else { return nil }
        let binding = bindRuntime()
        do {
            let updated = try await client.updateModel(
                botId: bot.id, selection: selection, threadId: bot.threadId, updateBotDefault: updateBotDefault
            )
            guard !Task.isCancelled, commit(.bot(updated), for: binding) else { return nil }
            return updated
        } catch {
            if !Task.isCancelled { report(error, for: binding) }
            return nil
        }
    }

    /// Pins a bot or marks it unread. True only after the computer answers; the bot then shows its new state.
    func setBotFlags(botId: String, pinned: Bool? = nil, unread: Bool? = nil) async -> Bool {
        guard let client else { return false }
        let binding = bindRuntime()
        do {
            let updated = try await client.setBotFlags(botId: botId, pinned: pinned, unread: unread)
            return commit(.bot(updated), for: binding)
        } catch {
            return false
        }
    }

    /// Marks every unread conversation of one bot read, one request for each.
    /// True only after every request succeeds; a partial failure reloads the bot.
    func markAllRead(botId: String) async -> Bool {
        guard let client, let bot = state.bot(botId) else { return false }
        let binding = bindRuntime()
        // The batch stops before its next request once the runtime retires.
        let outcome = await RuntimeBatch.run(bot.unreadThreadIds, isCurrent: { self.isCurrent(binding) }) { threadId in
            try await client.markRead(botId: botId, threadId: threadId)
        }
        guard case let .finished(failures) = outcome else { return false }
        if failures > 0 { Task { await refresh() } }
        return failures == 0
    }

    /// Moves one bot to a department; an empty name means General. True only after the computer answers.
    func moveToDepartment(botId: String, name: String) async -> Bool {
        await assignSection(name: name, botIds: [botId], reportsError: false) != nil
    }

    func setWorksOn(botId: String, ownServer: Bool) async -> WorksOnOutcome {
        guard let client else { return .refused(.failed) }
        let binding = bindRuntime()
        do {
            let updated = try await client.setWorksOn(botId: botId, ownServer: ownServer)
            guard commit(.bot(updated), for: binding) else { return .refused(.failed) }
            return .changed
        } catch {
            guard isCurrent(binding) else { return .refused(.failed) }
            return .refused(WorksOnChoice.refusal(error))
        }
    }

    func updateProfile(_ patch: BotProfilePatch, for bot: Bot) async -> Bot? {
        guard let client else { return nil }
        let binding = bindRuntime()
        do {
            let updated = try await client.updateProfile(botId: bot.id, patch: patch)
            guard !Task.isCancelled, commit(.bot(updated), for: binding) else { return nil }
            return updated
        } catch {
            if !Task.isCancelled { report(error, for: binding) }
            return nil
        }
    }

    /// Sends only the look fields that differ from `original`. Gives true when nothing needed sending.
    /// A failure is not put in `actionError`: the Change look sheet shows it in place.
    func saveLook(_ look: SeiraLook, from original: SeiraLook, for bot: Bot) async -> Bool {
        let patch = BotLookPatch(from: original, to: look)
        if patch.isEmpty { return true }
        guard let client else { return false }
        let binding = bindRuntime()
        do {
            let updated = try await client.updateLook(botId: bot.id, patch: patch)
            return commit(.bot(updated), for: binding)
        } catch {
            return false
        }
    }

    func uploadAvatar(_ data: Data, mime: String, for bot: Bot, crop: AvatarCrop) async -> Bot? {
        guard let client else { return nil }
        do {
            let avatarUrl = try await client.uploadAvatar(data: data, mime: mime)
            guard !Task.isCancelled else { return nil }
            let current = state.bot(bot.id) ?? bot
            return await updateProfile(
                BotProfilePatch(avatarUrl: .set(avatarUrl), avatarCrop: crop),
                for: current
            )
        } catch {
            if !Task.isCancelled { actionError = error.localizedDescription }
            return nil
        }
    }

    func generateAvatar(prompt: String, for bot: Bot) async -> Bot? {
        guard let client else { return nil }
        let binding = bindRuntime()
        do {
            let updated = try await client.generateAvatar(botId: bot.id, prompt: prompt)
            guard !Task.isCancelled, commit(.bot(updated), for: binding) else { return nil }
            return updated
        } catch {
            if !Task.isCancelled { report(error, for: binding) }
            return nil
        }
    }

    func avatarData(for bot: Bot) async -> Data? {
        guard let path = bot.avatarUrl, let client else { return nil }
        let key = path as NSString
        if let cached = avatarCache.object(forKey: key) { return cached as Data }
        let generation = avatarCacheGeneration
        let fetch: (id: UUID, task: Task<Data?, Never>)
        if let pending = avatarFetches[path] {
            fetch = pending
        } else {
            let pending = (
                id: UUID(),
                task: Task<Data?, Never> { try? await client.avatar(path: path) }
            )
            avatarFetches[path] = pending
            fetch = pending
        }
        let data = await fetch.task.value
        if avatarFetches[path]?.id == fetch.id { avatarFetches.removeValue(forKey: path) }
        guard !Task.isCancelled, generation == avatarCacheGeneration, let data else { return nil }
        avatarCache.setObject(data as NSData, forKey: key, cost: data.count)
        return data
    }

    private func resetAvatarCache() {
        avatarCacheGeneration += 1
        for fetch in avatarFetches.values { fetch.task.cancel() }
        avatarFetches.removeAll()
        avatarCache.removeAllObjects()
        voiceNoteCacheGeneration += 1
        for fetch in voiceNoteFetches.values { fetch.task.cancel() }
        voiceNoteFetches.removeAll()
        voiceNoteCache.removeAllObjects()
    }

    func voiceOptions() async -> [Voice] {
        await call { try await $0.voices() } ?? []
    }

    /// Cached voice-note bytes for the transcript bubble, shaped like
    /// avatarData so replay and scroll-back never refetch the same clip.
    func voiceNoteData(for note: MessageVoiceNote) async -> Data? {
        guard let client else { return nil }
        let key = note.path as NSString
        if let cached = voiceNoteCache.object(forKey: key) { return cached as Data }
        let generation = voiceNoteCacheGeneration
        let fetch: (id: UUID, task: Task<Data?, Never>)
        if let pending = voiceNoteFetches[note.path] {
            fetch = pending
        } else {
            let pending = (
                id: UUID(),
                task: Task<Data?, Never> { try? await client.voiceNote(path: note.path) }
            )
            voiceNoteFetches[note.path] = pending
            fetch = pending
        }
        let data = await fetch.task.value
        if voiceNoteFetches[note.path]?.id == fetch.id { voiceNoteFetches.removeValue(forKey: note.path) }
        guard !Task.isCancelled, generation == voiceNoteCacheGeneration, let data else { return nil }
        voiceNoteCache.setObject(data as NSData, forKey: key, cost: data.count)
        return data
    }

    /// Switch the workspace's voice engine. The fresh status comes back so
    /// the caller can re-derive every provider-dependent row in place.
    func setVoiceProvider(_ provider: VoiceProvider) async -> ConfigStatus? {
        await call { try await $0.setVoiceProvider(provider) }
    }

    func saveChatterboxServer(baseURL: String, model: String) async -> ConfigStatus? {
        await call { try await $0.saveChatterboxServer(baseURL: baseURL, model: model) }
    }

    /// The host's platform, which decides whether its built-in voices are a
    /// real engine choice there or a row that must stay disabled.
    func serverEnvironment() async -> ServerEnvironment? {
        guard let client else { return nil }
        return try? await client.environment()
    }

    func previewVoice(_ voiceId: String, for bot: Bot) async -> Data? {
        await call { try await $0.previewVoice(text: "Hello, I'm \(bot.name).", voiceId: voiceId) }
    }

    func configStatus() async -> ConfigStatus? {
        guard let client else { return nil }
        return try? await client.config()
    }

    // MARK: - Live calls

    /// Start a Live call on the Mac with this phone's SDP offer. Throws so
    /// LiveCallController can tell a missing key from a busy line from a
    /// dead network; it turns each into words. A revoked token still goes
    /// back to pairing first, as it does from every other action.
    func startLiveCall(botId: String, threadId: String, sdp: String) async throws -> (
        start: LiveCallStart, end: @MainActor () -> Task<LiveCallState?, Never>
    ) {
        guard let client else { throw APIError.transport("This computer is offline.") }
        let binding = bindRuntime()
        do {
            let answer = try await client.startLiveCall(botId: botId, threadId: threadId, sdp: sdp)
            guard isCurrent(binding) else {
                _ = try? await Task { try await client.endLiveCall(callId: answer.call.callId) }.value
                throw APIError.transport("The computer changed while the call was starting.")
            }
            // The controller may be suspended applying the answer when the
            // computer changes. Its abandoned-start cleanup still belongs here.
            return (answer, { self.endLiveCall(callId: answer.call.callId, using: client) })
        } catch let error as APIError where error.isUnauthorized {
            // A computer this phone just left does not speak for the next one.
            if isCurrent(binding) { status = .unauthorized }
            throw error
        }
    }

    /// Hang up on the Mac. Nothing to show on failure: the bar is already
    /// closing, and the Mac's idle timer ends a call a dead network kept.
    /// This is the controller's end, for this phone's own call; the remote
    /// bar's hang-up is `hangUpRemoteLiveCall`, which does show.
    ///
    /// The request goes to the computer connected when this is called, not
    /// when it is sent: changing computers hangs up first
    /// (`leavingComputer`), then replaces `client` before the task runs.
    @discardableResult
    func endLiveCall(callId: String) -> Task<LiveCallState?, Never> {
        endLiveCall(callId: callId, using: client)
    }

    private func endLiveCall(callId: String, using client: CompanionClient?) -> Task<LiveCallState?, Never> {
        return Task {
            guard let client else { return nil }
            let current = { self.client?.connection.id == client.connection.id }
            do {
                let answer = try await client.endLiveCall(callId: callId)
                // The answer is the Mac's word that the call ended: apply it
                // now, as the remote bar's hang-up does, rather than leave the
                // line reading as this call until the frame that follows it.
                guard current() else { return answer }
                if state.applyLiveCallEnd(callId: callId, answer: answer) {
                    await refreshLiveCall(using: client)
                }
                return answer
            } catch let error as APIError where error.isUnauthorized {
                // A computer this phone just left does not speak for the next one.
                if current() { status = .unauthorized }
                return nil
            } catch {
                log.error("live call end failed: \(error.localizedDescription, privacy: .public)")
                return nil
            }
        }
    }

    /// Hang up a call another device holds, from this chat's remote bar.
    /// Unlike the controller's end, nothing else is closing here: the bar
    /// stays until the Mac says so. A failure shows the Mac's (or the
    /// sidecar's) own words in the usual alert, and the Mac's answer takes
    /// the bar down now instead of on the frame that follows it.
    func hangUpRemoteLiveCall(callId: String) async {
        guard let client else {
            actionError = String(localized: "This computer is offline.")
            return
        }
        let binding = bindRuntime()
        let current = { self.isCurrent(binding) }
        do {
            let answer = try await client.endLiveCall(callId: callId)
            guard current() else { return }
            if state.applyLiveCallEnd(callId: callId, answer: answer) {
                await refreshLiveCall(using: client)
            }
        } catch let error as APIError where error.isUnauthorized {
            // A computer this phone just left does not speak for the next one.
            if current() { status = .unauthorized }
        } catch {
            if current() { actionError = error.localizedDescription }
        }
    }

    /// Nil when the change did not reach the Mac; `actionError` then says
    /// why, so the settings sheet never shows an unsaved change as saved.
    func updateLiveSettings(_ patch: LiveSettingsPatch) async -> LiveSettings? {
        guard let client else {
            actionError = String(localized: "This computer is offline.")
            return nil
        }
        let binding = bindRuntime()
        let current = { self.isCurrent(binding) }
        do {
            return try await client.updateLiveSettings(patch)
        } catch let error as APIError where error.isUnauthorized {
            // A computer this phone just left does not speak for the next one.
            if current() { status = .unauthorized }
            return nil
        } catch {
            if current() { actionError = error.localizedDescription }
            return nil
        }
    }

    /// A phone that connects mid-call must learn about it: hydrate carries
    /// the fleet, not the line. Resumed streams replay the frame instead.
    /// An older computer has no such route; the stream will say if a call
    /// starts, so that failure is only logged.
    ///
    /// The stream keeps running while the lookup is out. A `live.call` frame
    /// (or a hang-up's answer) that lands meanwhile is newer than the
    /// lookup, so the answer is applied only if nothing wrote the line in
    /// the meantime; frames about anything else do not void it. Lookups can
    /// overlap now that hydrate no longer waits for one, and the revision
    /// starts again at 0 with every fresh state, so an answer also needs to
    /// be from the newest lookup of the same runtime.
    private func refreshLiveCall(using client: CompanionClient) async {
        liveCallLookup &+= 1
        let lookup = liveCallLookup
        let runtime = runtimeGeneration
        let revision = state.liveCallRevision
        do {
            let call = try await client.liveCall()
            guard runtimeGeneration == runtime, liveCallLookup == lookup,
                  self.client?.connection.id == client.connection.id else { return }
            if !state.applyLiveCallLookup(call, ifRevisionIs: revision) {
                log.info("live call lookup dropped: the stream moved on while it was out")
            }
        } catch {
            log.info("live call lookup skipped: \(error.localizedDescription, privacy: .public)")
        }
    }

    func botOverview(for bot: Bot) async -> BotOverview? {
        guard let client else { return nil }
        let binding = bindRuntime()
        do {
            let overview = try await client.overview(botId: bot.id)
            guard !Task.isCancelled, isCurrent(binding) else { return nil }
            return overview
        } catch {
            guard !Task.isCancelled, isCurrent(binding) else { return nil }
            guard !(error is CancellationError), (error as? URLError)?.code != .cancelled else { return nil }
            actionError = error.localizedDescription
            return nil
        }
    }

    /// What the bot did, with the outcome. Read-only, like the overview.
    func botActivity(for bot: Bot) async -> [ActivityRow]? {
        guard let client else { return nil }
        let binding = bindRuntime()
        do {
            let rows = try await client.activity(botId: bot.id)
            guard !Task.isCancelled, isCurrent(binding) else { return nil }
            return rows
        } catch {
            guard !Task.isCancelled, isCurrent(binding) else { return nil }
            guard !(error is CancellationError), (error as? URLError)?.code != .cancelled else { return nil }
            actionError = error.localizedDescription
            return nil
        }
    }

    // MARK: - Team memory

    /// The section's shared people, places, decisions and terms.
    func teamMemory(section: String) async -> TeamMemoryPage? {
        guard let client else { return nil }
        let binding = bindRuntime()
        do {
            let page = try await client.teamMemory(section: section)
            guard !Task.isCancelled, isCurrent(binding) else { return nil }
            return page
        } catch {
            guard !Task.isCancelled, isCurrent(binding) else { return nil }
            guard !(error is CancellationError), (error as? URLError)?.code != .cancelled else { return nil }
            actionError = error.localizedDescription
            return nil
        }
    }

    /// One edit, and the page as it is afterwards; nil when it failed, with
    /// the failure already shown.
    func editTeamMemory(_ body: (CompanionClient) async throws -> [TeamMemoryEntry]) async -> [TeamMemoryEntry]? {
        guard !editingTeamMemory, !Task.isCancelled, let client else { return nil }
        let binding = bindRuntime()
        editingTeamMemory = true
        defer { editingTeamMemory = false }
        do {
            let entries = try await body(client)
            guard !Task.isCancelled, isCurrent(binding) else { return nil }
            return entries
        } catch let error as APIError where error.isUnauthorized {
            guard !Task.isCancelled, isCurrent(binding) else { return nil }
            status = .unauthorized
            return nil
        } catch {
            guard !Task.isCancelled, isCurrent(binding) else { return nil }
            guard !(error is CancellationError), (error as? URLError)?.code != .cancelled else { return nil }
            actionError = error.localizedDescription
            return nil
        }
    }

    // MARK: - Routines

    /// The routines for the widgets. A failure is silent: the widgets keep what they hold.
    func widgetRoutines() async -> [Routine]? {
        guard let client else { return nil }
        return try? await withClient(client) { try await $0.routines().routines }
    }

    func loadRoutines() async -> (routines: [Routine], runs: [RoutineRun]) {
        await call { try await $0.routines() } ?? ([], [])
    }

    func loadRoutineRunAvailability() async -> RoutineRunAvailability? {
        await call { (client: CompanionClient) async throws -> RoutineRunAvailability in
            async let config = client.config()
            async let instances = client.instances()
            return try await RoutineRunAvailability(config: config, instances: instances)
        }
    }

    func saveRoutine(_ input: RoutineInput, id: String?) async -> Routine? {
        await call { (client: CompanionClient) async throws -> Routine in
            if let id { return try await client.updateRoutine(id: id, input: input) }
            return try await client.createRoutine(input)
        }
    }

    func setRoutineEnabled(_ routine: Routine, enabled: Bool) async -> Routine? {
        await call { try await $0.setRoutineEnabled(id: routine.id, enabled: enabled) }
    }

    func runRoutine(_ routine: Routine) async -> RoutineRun? {
        await call { try await $0.runRoutine(id: routine.id) }
    }

    func deleteRoutine(_ routine: Routine) async -> Bool {
        await call({ try await $0.deleteRoutine(id: routine.id) }) != nil
    }

    // MARK: - Notification navigation

    func openNotification(_ target: NotificationTarget) async {
        guard let client else {
            // Do not carry a stale destination into a future, unrelated
            // pairing. Only a saved connection waiting for Keychain access is
            // eligible for replay.
            if restorePending {
                pendingNotification = target
                connect()
            } else {
                actionError = "Pair this device with your computer to open that task."
            }
            return
        }
        pendingNotification = nil
        let binding = bindRuntime()
        do {
            var bot = state.bot(target.botId)
            if bot == nil {
                try await hydrate(using: client)
                guard isCurrent(binding) else { return }
                bot = state.bot(target.botId)
            }
            // A room's approval/question notification carries the asker bot
            // with the ROOM's thread id — open the room rather than asking
            // the bot to switch to a thread it does not own (a 404).
            if var room = state.rooms.first(where: {
                $0.threadId == target.threadId || ($0.tasks ?? []).contains(where: { $0.threadId == target.threadId })
            }) {
                if room.threadId != target.threadId {
                    do {
                        room = try await client.switchTask(groupId: room.id, threadId: target.threadId)
                        guard commit(.room(room), for: binding) else { return }
                    } catch {
                        // A stale notification should still open the channel's
                        // current task instead of leaving the person nowhere.
                    }
                }
                guard isCurrent(binding) else { return }
                notificationChat = .room(room)
                return
            }
            guard var selected = bot else { throw APIError.status(code: 404, message: "That agent no longer exists.") }
            if target.requiresTaskSwitch(activeThreadId: selected.threadId) {
                do {
                    selected = try await client.switchTask(botId: selected.id, threadId: target.threadId)
                    guard commit(.bot(selected), for: binding) else { return }
                } catch {
                    // The thread may be gone (task deleted, stale payload).
                    // Landing in the bot's current chat still beats an error
                    // banner and no navigation at all.
                }
            }
            guard isCurrent(binding) else { return }
            notificationChat = .bot(selected)
        } catch is CancellationError {
            // A refresh from the previous computer must not alert on the
            // newly selected connection after its generation guard rejects it.
        } catch { report(error, for: binding) }
    }

    func consumeNotificationChat() { notificationChat = nil }

    // MARK: - Thread chips

    /// A tapped "Opened thread #Title on Scout" chip. Lands on that thread by
    /// the route a thread row uses, which only changes what this phone is
    /// looking at — a bot mid-turn keeps working where it was. A thread the
    /// computer no longer has still lands on the bot, with a notice, rather
    /// than nowhere.
    ///
    /// Returns the thread to select in place when the chip's bot is the one
    /// already on screen. Any other bot is pushed the way a notification is,
    /// and nil comes back.
    func openThread(_ ref: ThreadRef, shownBotId: String?) async -> String? {
        guard !Task.isCancelled else { return nil }
        guard let client else {
            actionError = "Pair this device with your computer to open that thread."
            return nil
        }
        let generation = streamGeneration
        let binding = bindRuntime()
        let requestIsCurrent = {
            !Task.isCancelled && self.streamGeneration == generation && self.isCurrent(binding)
        }
        actionError = nil
        do {
            var bot = state.bot(ref.botId)
            if bot == nil {
                try await hydrate(using: client)
                guard requestIsCurrent() else { return nil }
                bot = state.bot(ref.botId)
            }
            guard var selected = bot else { throw APIError.status(code: 404, message: "That agent no longer exists.") }
            if selected.threadId != ref.threadId {
                do {
                    selected = try await client.switchTask(botId: selected.id, threadId: ref.threadId)
                    guard requestIsCurrent() else { return nil }
                    state.apply(.bot(selected))
                } catch APIError.status(code: 404, message: _) {
                    guard requestIsCurrent() else { return nil }
                    // The thread may be gone (deleted since the chip was
                    // written). The bot's current thread, and a word about
                    // it, beats a dead tap.
                    actionError = "That thread is no longer on your computer."
                }
            }
            guard requestIsCurrent() else { return nil }
            if selected.id == shownBotId { return selected.threadId }
            notificationChat = .bot(selected)
        } catch is CancellationError {
        } catch {
            guard requestIsCurrent() else { return nil }
            actionError = error.localizedDescription
        }
        return nil
    }

    func react(to message: Message, in threadId: String, emoji: String) async {
        guard let client else { return }
        let binding = bindRuntime()
        do {
            let patched = try await client.toggleReaction(threadId: threadId, messageId: message.id, emoji: emoji)
            commit(.messagePatch(threadId: threadId, message: patched), for: binding)
        } catch { report(error, for: binding) }
    }

    /// Edit and retry. The edited text replaces the old message on screen
    /// the moment it is sent, hiding the old answer, and the computer's fork
    /// takes over as soon as either its response or its stream frames land.
    /// A failed edit simply drops the stand-in, so the old branch returns.
    func edit(_ message: Message, for bot: Bot, text: String) async {
        guard client != nil else { return }
        let threadId = bot.threadId
        let binding = bindRuntime()
        let pending = PendingEdit(sourceId: message.id, text: text, baseLeafId: state.bot(forThread: threadId)?.activeLeafId)
        state.pendingEdits[threadId] = pending
        defer {
            if state.pendingEdits[threadId] == pending { state.pendingEdits[threadId] = nil }
        }
        await perform {
            let fork = try await $0.edit(
                botId: bot.id,
                messageId: message.id,
                text: text,
                threadId: threadId,
                sendId: pending.requestId
            )
            if let fork, self.isCurrent(binding) {
                self.state.adoptEdit(fork, inThread: threadId, expectedPending: pending)
            }
        }
    }

    func switchVersion(to message: Message, for bot: Bot) async {
        guard let client else { return }
        let binding = bindRuntime()
        do {
            let leaf = try await client.setActiveBranch(botId: bot.id, messageId: message.id, threadId: bot.threadId)
            commit(.thread(threadId: bot.threadId, activeLeafId: leaf), for: binding)
        } catch { report(error, for: binding) }
    }

    func export(threadId: String, format: String) async -> URL? {
        guard let client else { return nil }
        let binding = bindRuntime()
        do {
            let exported = try await client.export(threadId: threadId, format: format)
            guard isCurrent(binding) else { return nil }
            let name = URL(fileURLWithPath: exported.filename).lastPathComponent
            let url = FileManager.default.temporaryDirectory.appendingPathComponent(name)
            try exported.data.write(to: url, options: .atomic)
            return url
        } catch {
            report(error, for: binding)
            return nil
        }
    }

    // MARK: - Connected apps

    func loadConnectorCatalog() async -> ConnectorCatalog? {
        await call { try await $0.connectorCatalog() }
    }

    func loadAllConnectorStatuses() async -> ConnectorStatuses? {
        await call { try await $0.allConnectorStatuses() }
    }

    func authorizeConnector(_ slug: String, alias: String?) async -> URL? {
        await call { try await $0.authorizeConnector(slug: slug, alias: alias) }
    }

    func refreshNotificationAuthorization() async {
        notificationAuthorization = await NotificationCoordinator.shared.authorizationStatus()
        notificationAuthorizationResolved = true
    }

    func enableNotifications() async {
        if notificationAuthorization == .denied {
            if let url = URL(string: UIApplication.openSettingsURLString) {
                await UIApplication.shared.open(url)
            }
            return
        }
        _ = await NotificationCoordinator.shared.requestAuthorization()
        await refreshNotificationAuthorization()
        NotificationCoordinator.shared.setBadge(state.unreadCount)
    }

    var notificationStatusText: String {
        switch notificationAuthorization {
        case .authorized: return "On"
        case .provisional: return "Quietly on"
        case .ephemeral: return "Temporarily on"
        case .denied: return "Off in Settings"
        case .notDetermined: return "Not enabled"
        @unknown default: return "Unknown"
        }
    }

    // MARK: - Bot tools, team and computer

    /// One call to the computer. Nil when it failed, with the failure shown.
    private func call<T>(_ body: (CompanionClient) async throws -> T) async -> T? {
        guard let client else { return nil }
        return await callBound(for: bindRuntime(), using: client, body)
    }

    /// The same call for a runtime the caller already bound. The value comes back, and the error shows, only while
    /// that runtime is still the active one, so a caller that commits the value can trust it.
    private func callBound<T>(
        for binding: RuntimeBinding,
        using client: CompanionClient,
        _ body: (CompanionClient) async throws -> T
    ) async -> T? {
        do {
            let value = try await withClient(client, call: body)
            guard !Task.isCancelled, isCurrent(binding) else { return nil }
            return value
        } catch {
            guard !Task.isCancelled, isCurrent(binding) else { return nil }
            guard !(error is CancellationError), (error as? URLError)?.code != .cancelled else { return nil }
            actionError = error.localizedDescription
            return nil
        }
    }

    /// Make a bot from the person's answers. The bot joins the list at once.
    func createBot(_ spec: NewBot) async -> Bot? {
        guard let client else { return nil }
        let binding = bindRuntime()
        guard let bot = await callBound(for: binding, using: client, { try await $0.createBot(spec) }),
              commit(.bot(bot), for: binding) else { return nil }
        return bot
    }

    /// True once the computer removed the bot; the bot leaves the list at once.
    func deleteBot(_ bot: Bot) async -> Bool {
        guard let client else { return false }
        let binding = bindRuntime()
        guard await callBound(for: binding, using: client, { try await $0.deleteBot(botId: bot.id) }) != nil else { return false }
        return commit(.botDeleted(botId: bot.id), for: binding)
    }

    /// Send a held message into the turn that is running, in place of stopping the turn.
    /// A steered or vanished entry leaves the queue; one the turn cannot take stays.
    func steerQueued(_ send: QueuedSend, threadId: String, in chat: Chat) async -> SteerResult? {
        let destination: MessageDestination
        switch chat {
        case let .bot(bot): destination = .bot(id: bot.id, threadId: threadId)
        case let .room(room): destination = .room(id: room.id, threadId: threadId)
        }
        guard let client else { return nil }
        let binding = bindRuntime()
        guard let result = await callBound(for: binding, using: client, { try await $0.steerQueued(queueId: send.queueId, to: destination) }),
              isCurrent(binding) else { return nil }
        switch result {
        case let .steered(ids):
            for id in ids + [send.queueId] { state.cancelQueued(queueId: id, threadId: threadId) }
        case .gone:
            state.cancelQueued(queueId: send.queueId, threadId: threadId)
        case .stillQueued:
            break
        }
        return result
    }

    /// Change how much one conversation may do before it asks. A refusal comes
    /// back typed so the screen can answer in words; it is not the app-wide error.
    ///
    /// `expected` is the runtime the person saw when the sheet opened. A request for any other runtime is refused
    /// here, before anything goes on the wire.
    func setApprovalMode(
        bot: Bot,
        threadId: String,
        mode: ApprovalMode,
        acknowledgeLocalAuto: Bool = false,
        expected: RuntimeBinding
    ) async -> ApprovalModeResult {
        guard let client, isCurrent(expected) else { return .refused(.other(nil)) }
        let binding = expected
        do {
            let updated = try await client.setApprovalMode(
                botId: bot.id, threadId: threadId, mode: mode, acknowledgeLocalAuto: acknowledgeLocalAuto
            )
            // The answer of a computer that is no longer the paired one says nothing about this one.
            guard !Task.isCancelled, commit(.bot(updated), for: binding) else { return .refused(.other(nil)) }
            return .changed(updated, updated.approvalLevel(in: threadId))
        } catch {
            guard isCurrent(binding) else { return .refused(.other(nil)) }
            return .refused(ApprovalModeRefusal.from(error))
        }
    }

    /// The level a conversation runs at now, from the record of the paired runtime only. A bot this runtime does
    /// not hold has no level here, and a view bound to a runtime that is gone gets none either.
    func approvalMode(bot: Bot, threadId: String, for binding: RuntimeBinding? = nil) -> ApprovalMode? {
        if let binding, !isCurrent(binding) { return nil }
        return state.bot(bot.id)?.approvalLevel(in: threadId)
    }

    func botSkills(for bot: Bot) async -> [BotSkill]? {
        await call { try await $0.skills(botId: bot.id) }
    }

    func botData(for bot: Bot) async -> BotData? {
        await call { try await $0.botData(botId: bot.id) }
    }

    func botDataPage(for bot: Bot, request: DataPageRequest) async -> DataPage? {
        await call { try await $0.dataPage(botId: bot.id, request: request) }
    }

    func teamMap() async -> TeamMap? {
        await call { try await $0.teamMap() }
    }

    func deleteConnectorAccount(connectorId: String, accountId: String) async -> Bool {
        await call({ try await $0.deleteConnectorAccount(connectorId: connectorId, accountId: accountId) }) != nil
    }

    func computerControl(for bot: Bot, threadId: String? = nil) async -> ComputerControlState? {
        await call { try await $0.computerControl(botId: bot.id, threadId: threadId) }
    }

    func controlComputer(
        for bot: Bot,
        action: ComputerControlAction,
        leaseId: String? = nil,
        threadId: String? = nil
    ) async -> ComputerControlState? {
        await call { try await $0.controlComputer(botId: bot.id, action: action, leaseId: leaseId, threadId: threadId) }
    }

    private func perform(quietly: Bool = false, _ body: (CompanionClient) async throws -> Void) async {
        guard let client else { return }
        let binding = bindRuntime()
        do {
            try await body(client)
        } catch let error as APIError where error.isUnauthorized {
            guard isCurrent(binding) else { return }
            status = .unauthorized
        } catch {
            guard isCurrent(binding) else { return }
            if !quietly { actionError = error.localizedDescription }
        }
    }
}

/// A chat plus the two things a roster row shows that the record itself does
/// not carry: the preview line, and when the thread last moved. Both come out
/// of the same message — the last one in the transcript.
struct ChatSummary: Identifiable, Hashable {
    let chat: Chat
    let preview: String
    let lastActivity: Double
    let pinned: Bool

    var id: String { chat.id }
}

extension CompanionState {
    /// Everything worth showing in the chat list: pinned first, then unread,
    /// then most recently active. Hidden bots stay hidden.
    ///
    /// The derived fields are computed once here rather than asked for as the
    /// list is sorted and filtered. Each one walks a thread's messages to
    /// reach the last of them, and a comparator is called O(n log n) times
    /// while the search predicate runs over every chat on every keystroke —
    /// so the same transcript was being traversed dozens of times per frame
    /// to produce an answer that had not changed. One pass, then sort the
    /// results.
    /// - Parameter activity: how much of a bot's working-out the reader has
    ///   asked to see. The preview honours it the same way the transcript
    ///   does; `lastActivity` deliberately does not, because a thread that
    ///   just ran a tool has still moved and should still rise in the list.
    /// - Parameter previews: false leaves every preview empty. Compact rows
    ///   never show one, and without it a summary needs only the thread's
    ///   last message rather than its whole visible branch and a fold of it,
    ///   for every chat, on every render of a busy roster.
    func chatSummaries(activity: ActivityDetail = .full, previews: Bool = true) -> [ChatSummary] {
        let bots = self.bots.filter { $0.hidden != true }.map(Chat.bot)
        let rooms = self.rooms.map(Chat.room)
        return (bots + rooms)
            .map { chat in
                guard previews else {
                    return ChatSummary(
                        chat: chat,
                        preview: "",
                        lastActivity: lastVisibleMessage(forThread: chat.threadId)?.at ?? 0,
                        pinned: Self.pinned(chat)
                    )
                }
                let messages = visibleTranscript(forThread: chat.threadId)
                return ChatSummary(
                    chat: chat,
                    preview: rosterPreview(messages, detail: activity),
                    lastActivity: messages.last?.at ?? 0,
                    pinned: Self.pinned(chat)
                )
            }
            .sorted { left, right in
                if left.pinned != right.pinned { return left.pinned }
                if left.chat.unread != right.chat.unread { return left.chat.unread }
                return left.lastActivity > right.lastActivity
            }
    }

    private static func pinned(_ chat: Chat) -> Bool {
        if case let .bot(bot) = chat { return bot.pinned ?? false }
        return false
    }

}
