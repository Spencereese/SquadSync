import SwiftUI
import UIKit
import PhotosUI
import UserNotifications
import os

/// Opening a pushed message: each step, so a launch that doesn't open it can be read
/// back from the device log (subsystem com.spencereese.squadsync, category chat-open).
private let chatOpenLog = Logger(subsystem: "com.spencereese.squadsync", category: "chat-open")
private let sideThreadLog = Logger(subsystem: "com.spencereese.squadsync", category: "side-thread")
#if DEBUG
/// One line per poll: whether it changed the thread. Capture with
/// `log stream --level debug --predicate 'subsystem == "com.spencereese.squadsync"'`.
private let pollTrace = Logger(subsystem: "com.spencereese.squadsync", category: "poll")
#endif

@MainActor
@Observable
final class LiveSessionModel {
    var email = ""
    var code = ""
    var phase: Phase = .email
    var profile: UserProfile?
    var displayName = ""
    var defaultGame = "Call of Duty"
    var squad: SquadRecord?
    var log = ChatLog() {
        didSet {
            // A photo can end up sent without its own send finishing (the send's
            // answer was lost and a poll or the socket brought the row): its upload
            // state goes then too. Only written when there's something to drop.
            guard !photoUploads.isEmpty else { return }
            let finished = ChatPhotoUpload.finished(Array(photoUploads.keys), delivery: { id in log.entries.first { $0.id == id }?.delivery })
            for id in finished { photoUploads[id] = nil }
        }
    }
    var draft = ""
    var squadName = ""
    var squadNameError = ""
    var inviteCode = ""
    var joinCode = ""
    var membershipIsError = false
    var board = ReactionBoard()
    var reads: [MemberRead] = []
    var link: RealtimeLink = .down
    var presenceNote = ""
    var followSend: UUID?
    var selectedMessage: UUID?
    var reacting = false

    /// Who "mine" means in the thread: the signed-in account, the id sq8 writes
    /// as sender_id and user_id (auth.uid()). The profile id is the same row key,
    /// so it's only a fallback before the session is known.
    var chatViewerId: UUID? { viewerId ?? profile?.id }
    /// History read for the open squad: loading, loaded, or why it failed.
    var chatLoad = ChatHistoryState.idle
    /// The row at the top of the thread that pages older messages.
    var olderPaging = ChatOlderPaging()
    /// Older pages that came back for the open squad: the layout generation the
    /// tracked rows report positions in, and the UI tests' paging probe.
    var olderPagesLoaded = 0
    /// The previous oldest message while an older page goes in above it; its row
    /// keeps reporting where it is so the list can hold it in place.
    var olderHoldAnchor: UUID?
    /// Bumped with where to scroll when an older page goes in, so the topmost row
    /// the reader could fully see stays where it was (see ChatPrependHold).
    private(set) var olderRestore: ChatPrependRestore?
    private(set) var olderRestoreSerial = 0
    /// The message list's scroll view: paging trigger and place-keeping geometry.
    let scrollHold = ChatScrollController()
    /// Swipe right on a bubble to reply (the recognizer lives on the list's scroll view).
    let swipeReply = ChatSwipeReplyController()
    /// Bumped when the viewer calls spots, so the list brings the card into view.
    var spotCalledSerial = 0
    /// An older page has been added for the open squad, so a later full reload
    /// doesn't decide "start of chat" from the newest 200 alone.
    @ObservationIgnored private var olderPagedThisSquad = false
    /// A pushed message to open, held until the chat's first load has finished.
    @ObservationIgnored private var pendingOpen = ChatPendingOpen()
    /// Where the unread divider sits. Settled on the squad's first load, cleared when you send.
    var unreadMarker = ChatUnreadMarker()
    /// What the server lets the chat do. Replies stay off until `reply_to_id` is found.
    var chatCaps = ChatCapabilities.unknown
    /// The message the composer is replying to.
    var replyingTo: UUID?
    // Typing (ChatTyping.swift; 0037's private broadcast channel, no table).
    /// Who else is typing, by when their latest signal came in.
    var typingBoard = TypingBoard()
    /// The typing channel joined, so this device's signals go out. False on a
    /// server without 0037 or when Realtime refuses it; the chat doesn't change.
    var typingAvailable = false
    @ObservationIgnored private var typingSender = TypingSender()
    @ObservationIgnored private var typingExpiry: Task<Void, Never>?
    /// Mock only: the scripted typing channel (`-mock-typing …`).
    @ObservationIgnored private(set) var mockTyping: MockTypingChannel?
    /// Signals this device sent (true = typing). Read by tests; no view reads it.
    @ObservationIgnored private(set) var typingSignals: [Bool] = []
    // Unsend (ChatUnsend.swift, 0036).
    /// The message whose Unsend is waiting on the confirm dialog.
    var unsendTarget: UUID?
    /// Unsends on their way to the server.
    var unsending: Set<UUID> = []
    // Links (ChatLinks.swift).
    /// A web link open in the in-app Safari view.
    var safariLink: ChatSafariTarget?
    /// Hands mailto/tel links to the system. Tests swap it out.
    @ObservationIgnored var openSystemURL: (URL) -> Void = { UIApplication.shared.open($0) }
    /// DEBUG `-mock-capture-links`: links are recorded and announced instead of opened.
    @ObservationIgnored private(set) var capturesLinks = false
    /// The last link tapped (tests, and the capture toast).
    private(set) var lastOpenedLink: URL?
    // Photos (ChatPhotos.swift, 0034 + 0035).
    /// Picked photos, already downscaled and re-encoded, waiting in the tray over the composer.
    var photoDrafts: [ChatPhotoEncoded] = []
    /// Picked photos are being read and re-encoded.
    var photoPreparing = false
    /// Uploads by message id, while a photo message is going up or after it failed.
    var photoUploads: [UUID: ChatPhotoUpload] = [:]
    /// Load state of each photo in the thread, by object path (the bubble's accessibility value).
    var photoLoads: [String: ChatPhotoLoad] = [:]
    /// The full-screen viewer, when open.
    var photoViewer: ChatPhotoViewerTarget?
    /// Photo bytes by object path. Memory only on the mock backend, so a UI test
    /// never sees a cached photo from an earlier run.
    let mediaCache: ChatMediaCache
    /// Mock photo bucket. Internal so model tests can change it.
    let mockMedia: MockChatMediaService?
    /// Per-client photo pipe when two models share a mock world.
    let mockClientMedia: MockClientMedia?
    @ObservationIgnored private var liveMedia: (token: String, service: SupabaseChatMediaService)?
    /// Turns picked image data into an upload-ready JPEG. Tests swap it out.
    @ObservationIgnored var photoEncoder: @Sendable (Data) -> ChatPhotoEncoded? = { ChatPhotoEncoder.encode($0) }
    /// The original a bump card just jumped to. Its bubble is outlined (and its
    /// accessibility value says Highlighted) for a few seconds, then it clears.
    var highlightedMessage: UUID?
    /// Bumped on every jump from a bump card, so the list scrolls to the original
    /// even when it's the same one as last time.
    private(set) var highlightSerial = 0
    @ObservationIgnored private var highlightTask: Task<Void, Never>?
    /// Someone else's bumps that just arrived live (`ChatBumpArrival`). Their
    /// cards are outlined for a few seconds; the list doesn't move for them.
    private(set) var freshBumps: Set<UUID> = []
    @ObservationIgnored private var freshBumpTasks: [UUID: Task<Void, Never>] = [:]
    /// A short confirmation, like "Copied".
    var chatToast = ""
    /// Copies text to the clipboard. Tests swap it out.
    @ObservationIgnored var copyText: (String) -> Void = { UIPasteboard.general.string = $0 }
    var viewerId: UUID?
    var spot: SpotCall?
    var spotGame = "Warzone"
    var spotGate = SpotActionGate()
    var resumedAt = Date.distantPast
    var leaveAvailable = false
    var renameAvailable = false
    var renameDraft = ""
    var transferTo: UUID?
    var spotNote = ""
    /// How many times the spot card was read. A failed call increments it.
    /// No view reads it, so bumping it on every poll redraws nothing.
    @ObservationIgnored private(set) var spotLoads = 0
    /// Polls that finished. Read by tests; no view reads it.
    @ObservationIgnored private(set) var polls = 0
    var spotServer = SpotServerCapabilities.unavailable
    /// Finished calls from the server, shown as compact cards in the thread.
    var spotHistory: [SpotCall] = []
    /// Set when the history read fails. The thread says so instead of looking empty.
    var spotHistoryNote = ""
    var spotLoad = SpotLoadState.idle
    // Play sessions (PlaySessions.swift): a time to play, with In and Out.
    var playSessions: [PlaySession] = []
    var playLoad = PlaySessionLoad.idle
    var playSheetOpen = false
    /// The sheet opens straight on the form (the + menu) instead of the list.
    var playSheetSchedules = false
    var playDraft = PlaySessionDraft(startsAt: Date(), game: "", note: "")
    var playScheduling = false
    /// Why the form didn't schedule, in plain words.
    var playScheduleError = ""
    /// The last thing that happened ("Scheduled …", "Cancelled …").
    var playNote = ""
    /// Per session: why the last answer or cancel didn't save.
    var playErrors: [UUID: String] = [:]
    /// Sessions with a write in flight. Their buttons wait.
    var playBusy: Set<UUID> = []
    /// Bumped when you schedule one, so the chat brings its card into view.
    var playScheduledSerial = 0
    var playScheduledId: UUID?
    @ObservationIgnored private var playSquad: UUID?
    // Game on (GameOn.swift): what people are playing right now, pinned over the chat.
    var gameOns: [GameOn] = []
    var gameOnLoad = GameOnLoad.idle
    var gameOnSheetOpen = false
    var gameOnDraft = GameOnDraft.initial(defaultGame: "", games: [])
    var gameOnStarting = false
    /// Why the form didn't start one, in plain words.
    var gameOnSheetError = ""
    /// Per card: why the last join, leave, Ready or End didn't go through.
    var gameOnErrors: [UUID: String] = [:]
    /// Cards with a write in flight. Their buttons wait.
    var gameOnBusy: Set<UUID> = []
    /// A line over the cards, like "Two games are already on."
    var gameOnNote = ""
    @ObservationIgnored private var gameOnSquad: UUID?
    /// Mock Game on server. Internal so model tests can change what it holds.
    let mockGameOn: MockGameOnService?
    /// Per-client Game on pipe when two models share a mock world.
    let mockClientGameOn: MockClientGameOn?
    /// You just joined this group (an invite or a link): "I'm on" or Game on, once.
    var justJoined = false
    /// The small-group invite nudge, until you close it.
    var invitePromptDismissed = UserDefaults.standard.bool(forKey: "sq8.prompt.invite.dismissed")
    /// The photo nudge, until you add one or say not now.
    var photoPromptDismissed = UserDefaults.standard.bool(forKey: "sq8.prompt.photo.dismissed")
    /// Your photo, when you have one. Nil while unknown or when there isn't one.
    var avatarURL: URL?
    /// The `avatars` bucket answered, so photos can be added.
    var avatarReady = false
    var avatarUploading = false
    var avatarError = ""
    /// Mock photo storage. Internal so model tests can change it.
    let mockAvatars: MockAvatarService?
    /// When the shared invite stops working.
    var inviteExpires: Date?
    /// The text the share sheet sends: link, then the code.
    var inviteShareText = ""
    /// An invite link that arrived before it could be used.
    var pendingInvite: PendingInvite?
    /// The call sheet opened from the composer's + menu or a bare `/spots`.
    var spotSheetOpen = false
    var spotSheet = SpotSheetState.editing
    var status = ""
    var reconnecting = false
    /// The status line for this backend first, then any "not set up yet" gaps.
    var notes: [String] = []
    var busy = false
    /// The home header's voice pill. Mock backend: the in-memory room only.
    /// Live: `voicePill.live` mirrors the squad voice room (`squadVoice`).
    var voicePill = VoicePillState()
    /// Live only: the squad voice sheet (join, leave, mute, who's in).
    var voiceSheetOpen = false
    /// Live only: the squad's Stream voice room. Created on first use.
    @ObservationIgnored private var squadVoice: SquadVoiceSession?
    /// Speaker / earpiece for mock and live. Tests and Linux use the no-op.
    @ObservationIgnored private let voiceAudio: VoiceAudioRouting = LiveSessionModel.defaultVoiceAudio()
    /// Mock occupant ids currently in the in-memory room.
    @ObservationIgnored private var mockVoiceIds: [String] = []
    /// Which backend this model runs. Voice only ever reaches Stream on `.live`.
    private let backendMode: BackendMode
    /// The engine every live voice room gets: Stream's SDK where it's linked (the
    /// app), otherwise `UnlinkedSquadVoiceEngine` ("Voice isn't set up yet").
    /// Tests swap it for a fake. It gets the token source so it can refresh.
    /// Called only from `liveVoiceRoom()`: on the live backend, on the first
    /// join. The mock backend never calls it, so it never builds a Stream engine.
    static var makeVoiceEngine: (SquadVoiceTokenFetching) -> SquadVoiceEngine = defaultVoiceEngine
    /// How many voice engines models have built (tests prove the mock builds none).
    private(set) static var voiceEnginesBuilt = 0

    static func defaultVoiceEngine(_ tokens: SquadVoiceTokenFetching) -> SquadVoiceEngine {
        #if canImport(StreamVideo)
        return StreamVoiceEngine(tokens: tokens)
        #else
        return UnlinkedSquadVoiceEngine()
        #endif
    }

    static func defaultVoiceAudio() -> VoiceAudioRouting {
        #if canImport(AVFoundation) && os(iOS)
        return AVVoiceAudioSession()
        #else
        return NoopVoiceAudioRouting()
        #endif
    }
    /// The status line the last failed send wrote, so a later success can clear exactly that.
    var sendFailureStatus: String?
    // Who's in (S4): check-ins, what the server supports, and Steam when it's deployed.
    var checkIns: [CheckInRecord] = []
    var checkInCaps = CheckInCapabilities.unknown
    var steam = SteamRead.notChecked
    var whosInLoad = WhosInLoad.idle
    var whosInOpen = false
    /// The game and console typed into your own check-in. Only sent once the server has 0022's columns.
    var checkInGame = ""
    var checkInPlatform: CheckInPlatform?
    var checkInBusy = false
    /// Why the last check-in didn't save, in plain words. Cleared by the next success.
    var checkInError = ""
    // Onboarding (S5): sign-in, the first profile, and the first squad.
    /// Why the last send or verify failed, in plain words.
    var signInError = ""
    /// "We sent a new code to …" after a resend.
    var resentNote = ""
    var resend = ResendClock()
    var onboardingAction: OnboardingAction?
    /// False until the profile step is done once on this phone (or a squad exists).
    var profileConfirmed = true
    var profileDraft = ProfileDraft(name: "", defaultGame: "Call of Duty")
    var profileLoad = OnboardingLoad.idle
    var showProfileErrors = false
    var profileError = ""
    var gameEntry = ""
    var gamesError = ""
    var gamesHome: GamesHome?
    /// The squad panel's games editor (signed in, after onboarding).
    var gamesEditor = ProfileGamesEditor()
    /// Set when the profile step was finished in this launch, so the squad step
    /// counts "Step 4 of 4". Someone who left a squad later sees no count.
    var onboardedThisSession = false

    /// Which onboarding step the screen shows.
    var onboardingStep: OnboardingStep {
        OnboardingStep.current(
            signedIn: phase == .ready,
            codeSent: phase == .code,
            profileConfirmed: profileConfirmed,
            hasSquad: squad != nil
        )
    }

    private let config: BackendConfig
    /// Unsent messages on disk, so a kill doesn't lose them.
    let outbox: ChatOutbox
    private let voiceRoom: VoiceRoomService = InMemoryVoiceRoomService()
    private let sessionStore: SessionStoring
    private var auth: AuthService
    private let mockProfiles: ProfileService?
    private let mockSquads: SquadService?
    private let mockChat: ChatService?
    private let mockInvites: InviteServing?
    private let mockSpots: SpotServing?
    /// Internal so model tests can change what the mock server holds.
    let mockCheckIns: MockCheckInService?
    /// Mock play-session server. Internal so model tests can change what it holds.
    let mockPlay: MockPlaySessionService?
    /// Internal so model tests can read what the mock auth and games servers saw.
    let mockAuth: MockAuthService?
    let mockGames: MockProfileGames?
    /// Live only: remembers the finished profile step per account.
    private let marks: OnboardingMarks?
    private var liveSpotService: SupabaseSpotService?
    private var liveSpotToken: String?
    private var realtime: RealtimeClient?
    private var poll: Task<Void, Never>?
    private var expiryRead: Task<Void, Never>?
    private var loadedSquad: UUID?
    /// The side thread a reply's push opened, shown over the chat. Nil when closed.
    var sideThread: SideThreadPanel?
    /// The list of side threads, shown over the chat. A thread opened from the list
    /// sits over the list, so closing it comes back here; a push tap clears this.
    var sideThreadsOpen = false
    var sideThreadList = SideThreadListState()
    /// The new-thread form; nil when not making one.
    var sideThreadDraft: SideThreadDraft?
    @ObservationIgnored private var sideThreadsLoad: Task<Void, Never>?
    /// Bumped when the list closes (and on sign-out), so a read that was already in
    /// flight can't write its rows or a failure into the next state.
    @ObservationIgnored private var sideThreadsGeneration = 0
    /// Mock only: the side-thread server (one seeded side group).
    @ObservationIgnored private var mockSideThreads: MockSideThreadService?
    @ObservationIgnored private var sideThreadLoad: Task<Void, Never>?
    /// The coordinator's cover serial last seen, so a landed squad-chat tap closes an open side thread.
    @ObservationIgnored private var lastPushCover = 0

    enum Phase {
        case email
        case code
        case ready
    }

    init(config: BackendConfig, backend: BackendMode = .live, scenario: LaunchScenario = .seated, sessionStore: SessionStoring? = nil, outbox: ChatOutbox? = nil, mockWorld: MockChatWorld? = nil, mockViewer: UUID? = nil) {
        self.config = config
        self.backendMode = backend
        if let outbox {
            self.outbox = outbox
        } else if backend == .mock {
            // Mock launches start with an empty outbox unless a UI test relaunches
            // with -keepOutbox to check that a failed send survived.
            let mockOutbox = ChatOutbox.standard(mock: true)
            if !ProcessInfo.processInfo.arguments.contains("-keepOutbox") { mockOutbox.clearAll() }
            self.outbox = mockOutbox
        } else {
            self.outbox = ChatOutbox.standard(mock: false)
        }
        if backend == .mock {
            let store = sessionStore ?? MemorySessionStore()
            let viewer = mockViewer ?? mockWorld.map { _ in MockChatWorld.alex } ?? UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
            let session = mockWorld?.session(for: viewer) ?? AuthSession(
                accessToken: "mock-access",
                refreshToken: "mock-refresh",
                userId: viewer,
                email: "spencer@squadsync.app"
            )
            // Onboarding scenarios start signed out (or, for the profile one, signed in
            // before the profile step), so the mock session is only saved for the rest.
            let signedOut = scenario.startsSignedOut
            if !signedOut { try? store.save(session) }
            let squads = mockWorld?.squads ?? MockSquadService()
            let arguments = ProcessInfo.processInfo.arguments
            let chat = mockWorld?.chat ?? MockChatService(
                replies: scenario != .chatNoReplies,
                historyDown: scenario == .chatHistoryFailed,
                historyDelay: scenario == .chatHistorySlow ? 3 : 0,
                // UI tests: `-mock-no-bumps` is a server without 0032, so Bump stays hidden.
                bumps: !arguments.contains("-mock-no-bumps"),
                // UI tests: `-mock-no-photos` is a server without 0035, so Add photos stays hidden.
                photos: !arguments.contains("-mock-no-photos"),
                // UI tests: `-mock-no-unsend` is a server without 0036, so Unsend stays hidden.
                unsends: !arguments.contains("-mock-no-unsend")
            )
            // UI tests: `-mock-unsend-fails <n>` drops the next n unsends.
            chat.failingUnsends = Int(LaunchOptions.flag("-mock-unsend-fails", in: arguments) ?? "") ?? 0
            chat.callerId = session.userId
            #if DEBUG
            self.capturesLinks = arguments.contains("-mock-capture-links")
            #endif
            // UI tests: `-mock-no-photo-bucket` (no 0034), `-mock-photo-upload-delay <s>`
            // (each upload takes that long), `-mock-photo-fail-uploads <n>` (the next n
            // uploads drop), `-mock-photo-downloads-down` (photos in the thread don't load).
            let media = mockWorld?.media ?? MockChatMediaService(
                bucketMissing: arguments.contains("-mock-no-photo-bucket"),
                uploadDelay: Double(LaunchOptions.flag("-mock-photo-upload-delay", in: arguments) ?? "") ?? 0,
                failingUploads: Int(LaunchOptions.flag("-mock-photo-fail-uploads", in: arguments) ?? "") ?? 0,
                downloadsDown: arguments.contains("-mock-photo-downloads-down")
            )
            chat.media = media
            self.mockMedia = media
            if let mockWorld {
                self.mockClientMedia = mockWorld.mediaPipe(for: viewer)
            } else {
                self.mockClientMedia = nil
            }
            self.mediaCache = ChatMediaCache(directory: nil)
            // UI tests: a slow older page, so "before" and "after" a page lands can
            // both be read with nothing else moving the list.
            if let delay = Self.debugOlderDelay() { chat.olderDelay = delay }
            #if DEBUG
            if ProcessInfo.processInfo.arguments.contains("-mock-older-gate") { chat.olderGated = true }
            #endif
            self.sessionStore = store
            let mockAuth = MockAuthService(
                store: store,
                acceptedCode: scenario.isOnboardingScenario ? MockAuthService.onboardingCode : nil,
                sendFailure: scenario == .onboardingOffline ? .reconnecting : nil,
                delay: scenario == .onboardingSlow ? 2 : 0
            )
            self.auth = mockAuth
            self.mockAuth = mockAuth
            self.mockGames = MockProfileGames(home: .phone)
            self.marks = nil
            if scenario.isOnboardingScenario {
                self.profileConfirmed = false
                self.resend = ResendClock(cooldown: 5)
            }
            self.mockCheckIns = Self.mockCheckIns(for: scenario, viewerId: session.userId)
            self.mockPlay = Self.mockPlay(for: scenario, viewerId: session.userId, now: Date())
            self.mockProfiles = MockProfileService()
            self.mockSquads = squads
            if let mockWorld {
                self.mockChat = mockWorld.pipe(for: viewer)
            } else {
                self.mockChat = chat
            }
            let sideThreads = MockSideThreadService()
            // `-mock-side-threads empty|down` (UI tests): no threads at all, or a server that's down.
            let sideMode = LaunchOptions.flag("-mock-side-threads", in: ProcessInfo.processInfo.arguments)
            if sideMode != "empty" {
                sideThreads.seed(viewerId: session.userId, otherId: ChatSeed.otherId, squadId: ChatSeed.squadId)
            }
            if sideMode == "down" { sideThreads.failsReads = true }
            self.mockSideThreads = sideThreads
            self.mockInvites = MockInviteService(squads: squads)
            if let mockWorld {
                self.mockGameOn = mockWorld.gameOn
                self.mockClientGameOn = mockWorld.gamePipe(for: viewer)
            } else {
                self.mockGameOn = Self.mockGameOn(for: scenario, viewerId: session.userId, now: Date())
                self.mockClientGameOn = nil
            }
            self.mockAvatars = MockAvatarService(bucketMissing: !scenario.showsHomePrompts)
            if !scenario.showsHomePrompts {
                self.invitePromptDismissed = true
                self.photoPromptDismissed = true
            } else {
                self.invitePromptDismissed = false
                self.photoPromptDismissed = false
            }
            if scenario == .welcome { self.justJoined = true }
            if !signedOut {
                self.phase = .ready
                self.email = session.email
                self.viewerId = session.userId
            }
            if scenario == .spotCall || scenario == .spotCallMine || scenario == .spotCallNearlyFull || scenario == .spotCallExpired {
                let seeded = squads.seedSpotSquad(ownerId: session.userId)
                self.squad = seeded
                let card: SpotCall
                if scenario == .spotCallMine {
                    card = SpotSeed.calledByViewer(ownerId: session.userId, squadId: seeded.id, now: Date())
                } else if scenario == .spotCallNearlyFull {
                    card = SpotSeed.nearlyFull(ownerId: session.userId, squadId: seeded.id, now: Date())
                } else if scenario == .spotCallExpired {
                    card = SpotSeed.staleExpired(ownerId: session.userId, squadId: seeded.id, now: Date())
                } else {
                    card = SpotSeed.halfFilled(ownerId: session.userId, squadId: seeded.id, now: Date())
                }
                self.spot = card
                self.mockSpots = MockSpotService(viewerId: session.userId, ownerId: session.userId, call: card)
            } else if scenario.isChatScenario {
                // History comes from the mock server on the first load, so the
                // loading, empty, error, and unread states run like they do live.
                let seeded = mockWorld?.squad ?? squads.seedSpotSquad(ownerId: session.userId)
                self.squad = seeded
                self.mockSpots = MockSpotService(viewerId: session.userId, ownerId: session.userId, call: nil)
                // UI tests: `-mock-bump-seed` adds someone else's bump: of message 1 in
                // the long thread (pages back), or of "Who's on tonight?" in the polish one.
                let seedsBump = ProcessInfo.processInfo.arguments.contains("-mock-bump-seed")
                if scenario == .chatLongHistory {
                    let long = ChatLongSeed.messages(viewerId: session.userId, squadId: seeded.id, now: Date())
                    for message in long { chat.seed(message) }
                    if seedsBump { chat.seed(ChatLongSeed.bump(squadId: seeded.id, now: Date())) }
                } else if scenario != .chatEmpty {
                    let thread = ChatPolishSeed.thread(
                        viewerId: session.userId,
                        squadId: seeded.id,
                        now: Date(),
                        replies: scenario != .chatNoReplies
                    )
                    for message in thread.messages { chat.seed(message) }
                    if seedsBump { chat.seed(ChatPolishSeed.bump(squadId: seeded.id, now: Date())) }
                    // UI tests: `-mock-photo-seed` adds Alex's captioned screenshot and
                    // Jordan's three photos as the two newest messages.
                    if arguments.contains("-mock-photo-seed") {
                        for message in ChatPolishSeed.photos(squadId: seeded.id, now: Date()) {
                            chat.seed(message)
                            for (index, attachment) in message.attachments.enumerated() {
                                media.seed(ChatPhotoSamples.jpeg(width: attachment.width, height: attachment.height, hue: Double(index) * 0.27 + 0.1), at: attachment.path)
                            }
                        }
                    }
                    // UI tests: `-mock-link-seed` adds Jordan's message with a web
                    // link, an email address and a phone number as the newest.
                    if arguments.contains("-mock-link-seed") {
                        chat.seed(ChatPolishSeed.links(squadId: seeded.id, now: Date()))
                    }
                    for read in thread.reads { chat.seedRead(userId: read.userId, at: read.lastReadAt) }
                    for mark in thread.reactions { chat.seedReaction(mark) }
                }
            } else if scenario.isPlaySessionScenario || scenario.isGameOnScenario {
                let seeded = squads.seedSpotSquad(ownerId: session.userId)
                self.squad = seeded
                self.mockSpots = MockSpotService(viewerId: session.userId, ownerId: session.userId, call: nil)
                let now = Date()
                let lines: [(String, TimeInterval, UUID)] = [
                    ("Who's on tonight?", -35 * 60, SpotSeed.alex),
                    ("I can do 8", -15 * 60, SpotSeed.jordan),
                    ("Same", -5 * 60, session.userId)
                ]
                for (index, line) in lines.enumerated() {
                    let message = RemoteMessage(
                        id: UUID(uuidString: "00000000-0000-0000-0000-00000000060\(index + 1)")!,
                        squadId: seeded.id,
                        senderId: line.2,
                        body: line.0,
                        sentAt: now.addingTimeInterval(line.1)
                    )
                    chat.seed(message)
                }
            } else if scenario == .spotHistory || scenario == .spotServerMissing {
                let seeded = squads.seedSpotSquad(ownerId: session.userId)
                self.squad = seeded
                let now = Date()
                if scenario == .spotHistory {
                    let past = SpotSeed.history(ownerId: session.userId, squadId: seeded.id, now: now)
                    self.spotHistory = past
                    self.mockSpots = MockSpotService(viewerId: session.userId, ownerId: session.userId, call: nil, past: past)
                    let lines: [(String, TimeInterval, UUID)] = [
                        ("Who's on tonight?", -55 * 60, SpotSeed.alex),
                        ("Apex was fun", -20 * 60, SpotSeed.jordan),
                        ("Again later?", -5 * 60, session.userId)
                    ]
                    for (index, line) in lines.enumerated() {
                        let message = RemoteMessage(
                            id: UUID(uuidString: "00000000-0000-0000-0000-00000000020\(index + 1)")!,
                            squadId: seeded.id,
                            senderId: line.2,
                            body: line.0,
                            sentAt: now.addingTimeInterval(line.1)
                        )
                        chat.seed(message)
                        log.ingest([message.entry()])
                    }
                } else {
                    self.mockSpots = MockSpotService(viewerId: session.userId, ownerId: session.userId, call: nil, serverMissing: true)
                }
            } else {
                self.mockSpots = MockSpotService(viewerId: session.userId, ownerId: session.userId, call: nil)
                if scenario == .almostFull {
                    self.squad = squads.seedAlmostFull(ownerId: session.userId)
                } else if scenario == .whosInEmpty {
                    self.squad = squads.seed(ownerId: session.userId, name: "Friday")
                } else if scenario.isWhosInScenario {
                    self.squad = squads.seedSpotSquad(ownerId: session.userId)
                } else if scenario == .smallGroup {
                    var seeded = squads.seed(ownerId: session.userId, name: "Friday")
                    squads.addMember(id: ChatSeed.otherId, name: "Riley")
                    seeded.members.append(SquadMemberRecord(id: ChatSeed.otherId, displayName: "Riley", defaultGame: "", isOwner: false))
                    self.squad = seeded
                } else if scenario == .invite {
                    var seeded = squads.seed(ownerId: session.userId, name: "Friday")
                    squads.addMember(id: ChatSeed.otherId, name: "Riley")
                    seeded.members.append(SquadMemberRecord(id: ChatSeed.otherId, displayName: "Riley", defaultGame: "", isOwner: false))
                    self.squad = seeded
                    let message = RemoteMessage(
                        id: ChatSeed.messageId,
                        squadId: seeded.id,
                        senderId: ChatSeed.otherId,
                        body: "From Riley",
                        sentAt: Date(timeIntervalSince1970: 1_700_000_000)
                    )
                    chat.seed(message)
                    log.ingest([message.entry()])
                    for index in 1...8 {
                        let extra = RemoteMessage(
                            id: UUID(uuidString: "00000000-0000-0000-0000-00000000010\(index)")!,
                            squadId: seeded.id,
                            senderId: session.userId,
                            body: "Line \(index)",
                            sentAt: Date(timeIntervalSince1970: 1_700_000_000 + Double(index))
                        )
                        chat.seed(extra)
                        log.ingest([extra.entry()])
                    }
                }
            }
        } else {
            let store = sessionStore ?? KeychainSessionStore()
            self.sessionStore = store
            self.auth = SupabaseAuthService(config: config, store: store)
            self.mockProfiles = nil
            self.mockSquads = nil
            self.mockChat = nil
            self.mockInvites = nil
            self.mockSpots = nil
            self.mockCheckIns = nil
            self.mockPlay = nil
            self.mockGameOn = nil
            self.mockClientGameOn = nil
            self.mockAvatars = nil
            self.mockMedia = nil
            self.mockClientMedia = nil
            self.mediaCache = .shared
            self.mockAuth = nil
            self.mockGames = nil
            self.marks = OnboardingMarks()
        }
        if let live = auth as? SupabaseAuthService {
            live.onRefresh = { [weak self] session in
                Task { @MainActor in self?.sessionRefreshed(session) }
            }
        }
        notes.insert(LiveShellCopy.footer(for: backend), at: 0)
        if backend == .live { voicePill.live = SquadVoiceState() }
    }

    /// Every token refresh hands the open socket the new JWT, so realtime doesn't
    /// drop into polling when the old one expires.
    func sessionRefreshed(_ session: AuthSession) {
        realtime?.updateAccessToken(session.accessToken)
    }

    /// Mock check-in servers. Every mock scenario has check-ins like live (0006) with
    /// no game or console columns and Steam not set up; the who's-in scenarios vary that.
    private static func mockCheckIns(for scenario: LaunchScenario, viewerId: UUID) -> MockCheckInService {
        let squad = ChatSeed.squadId
        let now = Date()
        switch scenario {
        case .whosIn:
            return MockCheckInService(
                caps: CheckInCapabilities(table: true, details: true),
                rows: WhosInSeed.rows(viewerId: viewerId, squadId: squad, now: now, details: true),
                steam: WhosInSeed.steam
            )
        case .whosInBasic:
            return MockCheckInService(rows: WhosInSeed.rows(viewerId: viewerId, squadId: squad, now: now, details: false))
        case .whosInFailed:
            return MockCheckInService(rows: WhosInSeed.rows(viewerId: viewerId, squadId: squad, now: now, details: false), readsDown: true)
        case .whosInSlow:
            return MockCheckInService(rows: WhosInSeed.rows(viewerId: viewerId, squadId: squad, now: now, details: false), readDelay: 9, waitsForSheet: true)
        case .whosInNoServer:
            return MockCheckInService(caps: .unknown)
        default:
            return MockCheckInService()
        }
    }

    /// Mock play-session servers. Every mock squad has the session tables (like
    /// live since 0016) and nothing scheduled; the play-session scenarios vary that.
    private static func mockPlay(for scenario: LaunchScenario, viewerId: UUID, now: Date) -> MockPlaySessionService {
        let members: Set<UUID> = [viewerId, SpotSeed.alex, SpotSeed.jordan, SpotSeed.sam, SpotSeed.casey]
        switch scenario {
        case .playSessions:
            return MockPlaySessionService(
                sessions: PlaySessionSeed.squad(viewerId: viewerId, squadId: ChatSeed.squadId, alex: SpotSeed.alex, jordan: SpotSeed.jordan, sam: SpotSeed.sam, now: now),
                memberIds: members
            )
        case .playSessionsEmpty:
            return MockPlaySessionService(memberIds: members)
        case .plannedStarting:
            return MockPlaySessionService(
                sessions: [PlaySessionSeed.startingNow(squadId: ChatSeed.squadId, creator: SpotSeed.alex, now: now)],
                memberIds: members
            )
        case .playSessionsMissing:
            return MockPlaySessionService(serverMissing: true)
        case .playSessionsFailed:
            return MockPlaySessionService(
                sessions: PlaySessionSeed.squad(viewerId: viewerId, squadId: ChatSeed.squadId, alex: SpotSeed.alex, jordan: SpotSeed.jordan, sam: SpotSeed.sam, now: now),
                memberIds: members,
                readsDown: true
            )
        default:
            return MockPlaySessionService()
        }
    }

    /// Mock Game on servers. Every mock group has 0028 and nothing on; the Game on
    /// scenarios vary that.
    private static func mockGameOn(for scenario: LaunchScenario, viewerId: UUID, now: Date) -> MockGameOnService {
        let members: Set<UUID> = [viewerId, SpotSeed.alex, SpotSeed.jordan, SpotSeed.sam, SpotSeed.casey]
        let squad = ChatSeed.squadId
        switch scenario {
        case .gameOn:
            return MockGameOnService(viewerId: viewerId, memberIds: members, calls: [GameOnSeed.alexWarzone(squadId: squad, now: now)])
        case .gameOnFull:
            return MockGameOnService(viewerId: viewerId, memberIds: members, calls: [GameOnSeed.alexWarzone(squadId: squad, now: now, full: true)])
        case .gameOnMine:
            return MockGameOnService(viewerId: viewerId, memberIds: members, calls: [GameOnSeed.mine(viewerId: viewerId, squadId: squad, now: now)])
        case .gameOnTwo:
            return MockGameOnService(viewerId: viewerId, memberIds: members, calls: [
                GameOnSeed.alexWarzone(squadId: squad, now: now),
                GameOnSeed.jordanApex(squadId: squad, now: now)
            ])
        case .gameOnExpired:
            return MockGameOnService(viewerId: viewerId, memberIds: members, calls: [GameOnSeed.alexWarzone(squadId: squad, now: now, idle: true)])
        case .gameOnServerMissing:
            return MockGameOnService(viewerId: viewerId, memberIds: members, serverMissing: true)
        case .gameOnFailed:
            return MockGameOnService(viewerId: viewerId, memberIds: members, calls: [GameOnSeed.alexWarzone(squadId: squad, now: now)], readsDown: true)
        default:
            return MockGameOnService(viewerId: viewerId, memberIds: members)
        }
    }

    private func inviteService(_ session: AuthSession) -> InviteServing {
        mockInvites ?? SupabaseInviteService(config: config, accessToken: session.accessToken, refresher: tokenRefresher)
    }

    private func spotService(_ session: AuthSession) -> SpotServing {
        if let mockSpots { return mockSpots }
        if let liveSpotService, liveSpotToken == session.accessToken {
            return liveSpotService
        }
        let created = SupabaseSpotService(
            config: config,
            accessToken: session.accessToken,
            refresher: tokenRefresher
        )
        liveSpotService = created
        liveSpotToken = session.accessToken
        return created
    }

    func restore() async {
        expireStoredTokenIfRequested()
        do {
            guard let session = try await auth.prepareSession(now: Date()) else { return }
            phase = .ready
            email = session.email
            viewerId = session.userId
            reconnecting = false
            await refresh(session)
            if squad != nil { startLive(session) }
        } catch {
            handleSessionError(error)
        }
    }

    func sendCode() async {
        guard SignInEmail.isValid(email) else {
            signInError = SignInEmail.invalidMessage
            return
        }
        let address = SignInEmail.normalized(email)
        signInError = ""
        status = ""
        onboardingAction = .sending
        defer { onboardingAction = nil }
        do {
            try await auth.sendCode(to: address)
            email = address
            code = ""
            resentNote = ""
            resend.sentAt = Date()
            resend.serverWaitUntil = nil
            phase = .code
        } catch {
            noteSignInFailure(error, stage: .send)
        }
    }

    /// "Send a new code", once the cooldown (and any server wait) is over.
    func resendCode() async {
        guard resend.canResend(now: Date()) else { return }
        signInError = ""
        resentNote = ""
        onboardingAction = .resending
        defer { onboardingAction = nil }
        do {
            try await auth.sendCode(to: email)
            code = ""
            resend.sentAt = Date()
            resend.serverWaitUntil = nil
            resentNote = "We sent a new code to \(email). Use the newest one."
        } catch {
            noteSignInFailure(error, stage: .send)
        }
    }

    /// Back to the email step, keeping what was typed.
    func changeEmail() {
        phase = .email
        code = ""
        signInError = ""
        resentNote = ""
        resend = ResendClock(cooldown: resend.cooldown)
    }

    /// The code field keeps digits only. The sixth digit checks the code on its own.
    func codeChanged(_ raw: String) {
        let digits = OTPEntry.digits(raw)
        let before = code.count
        guard digits != code else { return }
        code = digits
        if !digits.isEmpty { signInError = "" }
        if digits.count == OTPEntry.length, before < OTPEntry.length, onboardingAction == nil {
            Task { await verify() }
        }
    }

    func verify() async {
        let digits = OTPEntry.digits(code)
        guard OTPEntry.isComplete(digits) else {
            signInError = "Enter the 6-digit code from your email."
            return
        }
        code = digits
        signInError = ""
        onboardingAction = .verifying
        defer { onboardingAction = nil }
        do {
            let session = try await auth.verify(email: email, code: digits)
            viewerId = session.userId
            status = ""
            resentNote = ""
            // Load the profile and squad before leaving the code step, so the next
            // step is the right one instead of flashing the squad form first.
            await refresh(session)
            // A refresh that ended the session already moved back to the email step.
            if phase == .email { return }
            phase = .ready
            startLive(session)
        } catch {
            noteSignInFailure(error, stage: .verify)
            if case .wrongCode = SignInProblem.from(error, stage: .verify).kind { code = "" }
        }
    }

    private func noteSignInFailure(_ error: Error, stage: SignInStage) {
        if RequestNoise.isCancellation(error) { return }
        let problem = SignInProblem.from(error, stage: stage)
        signInError = problem.message
        if let wait = problem.retryAfter {
            resend.serverWaitUntil = Date().addingTimeInterval(wait)
        }
    }

    /// The offline panel's Try again.
    func retryConnection() async {
        await restore()
    }

    // MARK: Onboarding profile

    /// Seeds the profile step from the server: name, default game, and the games list
    /// (from the server once 0023 is applied, from this phone until then).
    func loadOnboardingProfile() async {
        guard let session = try? requiredSession() else { return }
        profileLoad = .loading
        do {
            let loaded: UserProfile
            if let profile {
                loaded = profile
            } else {
                loaded = try await profileService(session).loadOrCreate(userId: session.userId, email: session.email)
                profile = loaded
            }
            let games = try await gamesService(session).load(userId: session.userId)
            profileDraft = ProfileDraft(name: loaded.displayName, defaultGame: loaded.defaultGame, games: games.games)
            gamesHome = games.home
            profileLoad = .loaded
        } catch {
            if RequestNoise.isCancellation(error) { return }
            profileLoad = .failed(Self.offline(error)
                ? "You're offline. Your profile will load when you're back online."
                : "Your profile didn't load. Try again.")
        }
    }

    func addGameFromEntry() {
        if let problem = profileDraft.addGame(gameEntry) {
            gamesError = problem
        } else {
            gamesError = ""
            gameEntry = ""
        }
    }

    func addSuggestedGame(_ game: String) {
        gamesError = profileDraft.addGame(game) ?? ""
    }

    func removeGame(_ game: String) {
        profileDraft.removeGame(game)
        gamesError = ""
    }

    /// Continue on the profile step: saves name and default game to the server, then
    /// the games list wherever it lives, then moves on to the squad step.
    func saveOnboardingProfile() async {
        showProfileErrors = true
        profileError = ""
        guard profileDraft.isValid, var current = profile, let session = try? requiredSession() else { return }
        let saved = profileDraft.saved
        onboardingAction = .savingProfile
        defer { onboardingAction = nil }
        do {
            current.displayName = saved.name
            current.defaultGame = saved.defaultGame
            try await profileService(session).save(current)
            profile = current
            displayName = saved.name
            defaultGame = saved.defaultGame
            gamesHome = try await gamesService(session).save(userId: session.userId, games: saved.games)
            profileDraft.games = saved.games
            marks?.confirmProfile(session.userId)
            showProfileErrors = false
            onboardedThisSession = true
            profileConfirmed = true
        } catch {
            if RequestNoise.isCancellation(error) { return }
            if let failure = error as? BackendFailure, case .signIn = SessionFailurePolicy.surface(failure) {
                handleSessionError(error)
                return
            }
            profileError = Self.offline(error)
                ? "You're offline. Your profile wasn't saved. Try again."
                : "Your profile didn't save. Try again."
        }
    }

    private static func offline(_ error: Error) -> Bool {
        if case .reconnecting = error as? BackendFailure { return true }
        return false
    }

    private func gamesService(_ session: AuthSession) -> ProfileGamesServing {
        mockGames ?? SupabaseProfileGames(config: config, accessToken: session.accessToken, refresher: tokenRefresher)
    }

    /// Reads the games list for the panel's editor. A failure says so and keeps
    /// editing off, so Save can't replace the server's list with an empty one.
    func loadProfileGames() async {
        guard let session = try? requiredSession() else { return }
        gamesEditor.begin()
        do {
            let read = try await gamesService(session).load(userId: session.userId)
            gamesEditor.loaded(read, defaultGame: defaultGame)
            gamesHome = read.home
        } catch {
            if RequestNoise.isCancellation(error) { return }
            gamesEditor.failed(offline: Self.offline(error))
        }
    }

    func addProfileGame() {
        gamesEditor.add(gamesEditor.entry)
    }

    func addSuggestedProfileGame(_ game: String) {
        gamesEditor.add(game)
    }

    func removeProfileGame(_ game: String) {
        gamesEditor.remove(game)
        if ProfileGamesEditor.isDefault(game, defaultGame: defaultGame) {
            // The default has to be one of your games; the next one takes over.
            defaultGame = gamesEditor.games.first ?? ""
        }
    }

    func makeDefaultGame(_ game: String) {
        defaultGame = game
        gamesEditor.message = ""
    }

    /// Name and default game go to `sq8_profiles`; the games list (default
    /// first) goes to `games` through ProfileGames, once it has loaded.
    func saveProfile() async {
        guard var profile else { return }
        let draft = ProfileDraft(name: displayName, defaultGame: defaultGame, games: gamesEditor.games)
        if let problem = draft.nameError ?? draft.gameError {
            gamesEditor.error = problem
            return
        }
        let saved = draft.saved
        profile.displayName = saved.name
        profile.defaultGame = saved.defaultGame
        let writesGames = gamesEditor.load == .loaded
        gamesEditor.error = ""
        gamesEditor.message = ""
        gamesEditor.saving = true
        defer { gamesEditor.saving = false }
        guard let session = try? requiredSession() else { return }
        do {
            try await profileService(session).save(profile)
            self.profile = profile
            displayName = saved.name
            defaultGame = saved.defaultGame
            if writesGames {
                let home = try await gamesService(session).save(userId: session.userId, games: saved.games)
                gamesHome = home
                gamesEditor.home = home
                gamesEditor.games = saved.games
            }
            gamesEditor.message = ProfileGamesEditor.savedMessage(writesGames ? gamesEditor.home : .server)
            status = "Profile saved."
        } catch {
            if RequestNoise.isCancellation(error) { return }
            if let failure = error as? BackendFailure, case .signIn = SessionFailurePolicy.surface(failure) {
                handleSessionError(error)
                return
            }
            gamesEditor.error = Self.offline(error) ? ProfileGamesEditor.offlineSaveText : ProfileGamesEditor.saveFailedText
        }
    }

    func createSquad() async {
        if let error = SquadName.validationError(squadName) {
            squadNameError = error
            return
        }
        squadNameError = ""
        let name = SquadName.normalized(squadName)
        onboardingAction = .creating
        defer { onboardingAction = nil }
        await run {
            let session = try requiredSession()
            let service = squadService(session)
            squad = try await service.createSquad(ownerId: session.userId, name: name)
            status = "Group created."
            await loadChat(session)
            startLive(session)
            settlePush(signedIn: true)
        }
    }

    func createInvite() async {
        membershipIsError = false
        status = "Creating invite…"
        await run {
            let session = try requiredSession()
            do {
                let ticket = try await inviteService(session).createInvite()
                inviteCode = ticket.code
                membershipIsError = false
                status = "Invite \(ticket.code) is ready."
            } catch let problem as InviteProblem {
                membershipIsError = true
                status = problem.message
            }
        }
    }

    func joinSquad() async {
        let trimmed = joinCode.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            membershipIsError = true
            status = "Enter an invite code."
            return
        }
        membershipIsError = false
        status = "Joining…"
        onboardingAction = .joining
        defer { onboardingAction = nil }
        await run {
            let session = try requiredSession()
            let beforeId = squad?.id
            let beforeCount = squad?.members.count ?? 0
            do {
                _ = try await inviteService(session).join(code: trimmed)
                squad = try await squadService(session).currentSquad(userId: session.userId)
                membershipIsError = false
                status = MembershipChange.note(
                    beforeId: beforeId,
                    beforeCount: beforeCount,
                    afterId: squad?.id,
                    afterCount: squad?.members.count ?? 0
                )
                if squad?.id != beforeId, squad != nil { justJoined = true }
                await loadChat(session)
                await loadGameOns(session)
                startLive(session)
                settlePush(signedIn: true)
            } catch let problem as InviteProblem {
                membershipIsError = true
                status = problem.message
            }
        }
    }

    func probeRename() async {
        let me = profile?.id ?? viewerId
        guard let session = try? requiredSession(), squad?.ownerId == me else {
            renameAvailable = false
            return
        }
        renameAvailable = await squadService(session).renameAvailable()
    }

    func renameSquad() async {
        let trimmed = SquadName.normalized(renameDraft)
        if let error = SquadName.renameError(trimmed) {
            membershipIsError = true
            status = error
            return
        }
        guard let session = try? requiredSession(), let current = squad else { return }
        membershipIsError = false
        busy = true
        defer {
            busy = false
            settlePush(signedIn: (try? requiredSession()) != nil)
        }
        do {
            try await squadService(session).renameSquad(
                squadId: current.id,
                name: trimmed.isEmpty ? nil : trimmed
            )
            squad = try await squadService(session).currentSquad(userId: session.userId)
            renameDraft = squad?.name ?? ""
            status = "Renamed."
        } catch let failure as BackendFailure {
            membershipIsError = true
            if case .notSetUp = failure {
                // The real call is the check: 404 / PGRST202 hides the control for the session.
                renameAvailable = false
                status = RenameAccess.unavailable
            } else if case .rejected(let message) = failure {
                status = message
            } else {
                status = "Could not rename the group."
            }
        } catch {
            membershipIsError = true
            status = error.localizedDescription
        }
    }

    func probeLeave() async {
        guard let session = try? requiredSession() else {
            leaveAvailable = false
            return
        }
        leaveAvailable = await squadService(session).leaveAvailable()
    }

    func leaveSquad() async {
        guard leaveAvailable, let squad else { return }
        let me = profile?.id ?? viewerId
        if squad.ownerId == me, squad.members.count > 1, transferTo == nil {
            membershipIsError = true
            status = InviteProblem.ownerMustTransfer.message
            return
        }
        membershipIsError = false
        status = "Leaving…"
        await run {
            let session = try requiredSession()
            do {
                try await squadService(session).leaveSquad(newOwner: squad.ownerId == me ? transferTo : nil)
                realtime?.stop()
                realtime = nil
                poll?.cancel()
                poll = nil
                self.squad = nil
                self.spot = nil
                self.spotLoad = .idle
                self.log = ChatLog()
                self.inviteCode = ""
                self.transferTo = nil
                self.loadedSquad = nil
                membershipIsError = false
                status = "You left the group."
            } catch let problem as InviteProblem {
                membershipIsError = true
                status = problem.message
            } catch BackendFailure.notSetUp {
                // The real call is the check: the function isn't on this server.
                leaveAvailable = false
                membershipIsError = true
                status = LeaveAvailabilityCopy.line(isOwner: squad.ownerId == me, leaveShown: false) ?? ""
            }
        }
    }

    func removeMember(_ member: SquadMemberRecord) async {
        guard let squad else { return }
        membershipIsError = false
        status = "Removing \(member.displayName)…"
        await run {
            let session = try requiredSession()
            do {
                try await squadService(session).removeMember(squadId: squad.id, userId: member.id)
                self.squad = try await squadService(session).currentSquad(userId: session.userId)
                membershipIsError = false
                status = "Removed \(member.displayName)."
            } catch let problem as InviteProblem {
                membershipIsError = true
                status = problem.message
            }
        }
    }

    func tap(_ reaction: Tapback, on id: UUID) async {
        guard let squad, let session = try? requiredSession() else { return }
        // Nothing to react to once it's unsent.
        if log.entries.contains(where: { $0.id == id && $0.isUnsent }) { return }
        let emoji = SquadReaction.emoji(for: reaction)
        let changes = board.toggle(messageId: id, userId: session.userId, emoji: emoji)
        if !changes.isEmpty { SQHaptics.play(chat: ChatFeedback.haptic(for: .reacted)) }
        do {
            let chat = chatService(session)
            for change in changes {
                switch change {
                case .insert(let symbol):
                    try await chat.setReaction(squadId: squad.id, messageId: id, userId: session.userId, emoji: symbol, active: true)
                case .remove(let symbol):
                    try await chat.setReaction(squadId: squad.id, messageId: id, userId: session.userId, emoji: symbol, active: false)
                }
            }
        } catch {
            report(error)
            if let marks = try? await chatService(session).reactions(squadId: squad.id) {
                board.replace(with: marks)
            } else {
                // Offline: the optimistic chip would otherwise stay with no server row.
                _ = board.toggle(messageId: id, userId: session.userId, emoji: emoji)
            }
        }
    }

    func loadSpot(_ session: AuthSession) async {
        guard let squad else { return }
        spotLoads += 1
        defer { scheduleExpiryRead(session) }
        quietly(\.spotLoad, SpotLoadState.beginning(spotLoad, hasCard: spot != nil))
        let service = spotService(session)
        quietly(\.spotServer, await service.serverCapabilities())
        await loadSpotHistory(service, squad: squad)
        do {
            let loaded = try await service.current(squadId: squad.id)
            if var loaded {
                loaded.rsvps = loaded.rsvps.map { seat in
                    var copy = seat
                    if copy.name == "Player" {
                        copy.name = squad.members.first { $0.id == seat.userId }?.displayName ?? "Player"
                    }
                    return copy
                }
                quietly(\.spot, loaded)
            } else if mockSpots == nil {
                quietly(\.spot, nil)
            }
            quietly(\.spotLoad, SpotLoadState.finished(failure: nil))
        } catch {
            quietly(\.spotLoad, SpotLoadState.finished(failure: SpotThread.loadFailed))
            report(error)
        }
    }

    /// Read-only. A failure keeps the cards already shown and adds an honest note.
    private func loadSpotHistory(_ service: SpotServing, squad: SquadRecord) async {
        do {
            let past = try await service.history(squadId: squad.id, limit: SpotThread.historyLimit)
            quietly(\.spotHistory, past)
            quietly(\.spotHistoryNote, "")
        } catch {
            quietly(\.spotHistoryNote, SpotThread.historyUnavailable)
        }
    }

    func retrySpotLoad() async {
        await reloadSpotAfterFailure()
    }

    /// The composer's + menu and a bare `/spots`. An active call keeps its card and
    /// says why instead of opening a second call.
    func openSpotCall(now: Date = Date()) {
        guard SpotThread.canCallNow(spot, now: now) else {
            spotNote = SpotProblem.alreadyOpen.message
            return
        }
        if spotGame.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let fallback = defaultGame.trimmingCharacters(in: .whitespacesAndNewlines)
            spotGame = fallback.isEmpty ? "Warzone" : fallback
        }
        spotSheet = .editing
        spotSheetOpen = true
    }

    func callSpotsFromSheet() async {
        spotSheet = .calling
        let called = await callSpots()
        spotSheet = SpotSheetState.after(success: called, message: spotNote)
        if called { spotSheetOpen = false }
    }

    /// `/spots` opens the sheet. `/spots Apex` calls right away.
    func runSpotCommand(_ command: SpotCommand, now: Date = Date()) async {
        switch command {
        case .call(let game):
            guard SpotThread.canCallNow(spot, now: now) else {
                spotNote = SpotProblem.alreadyOpen.message
                return
            }
            if let game {
                spotGame = game
                await callSpots()
            } else {
                openSpotCall(now: now)
            }
        }
    }

    /// True when the call went through.
    @discardableResult
    func callSpots() async -> Bool {
        let game = spotGame.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !game.isEmpty else {
            spotNote = SpotProblem.gameBlank.message
            return false
        }
        guard spotGate.begin() else { return false }
        defer { spotGate.finish() }
        do {
            let session = try requiredSession()
            guard let squad else { return false }
            let service = spotService(session)
            let created = try await service.call(squadId: squad.id, game: game, startsAt: Date())
            // Calling is joining: sq8_call_spot seats the caller as in with ready off.
            // If this doesn't go through, the caller's bar offers Join instead of Lock.
            if await service.serverCapabilities().ready {
                try? await service.setReady(callId: created, userId: session.userId, ready: true)
            }
            await loadSpot(session)
            spotNote = "Calling spots: \(game), 8 seats."
            spotCalledSerial += 1
            return true
        } catch let problem as SpotProblem {
            spotNote = problem.message
            await reloadSpotAfterFailure()
            return false
        } catch {
            report(error)
            spotNote = status.isEmpty ? SpotThread.loadFailed : status
            await reloadSpotAfterFailure()
            return false
        }
    }

    /// Join means ready: one tap answers in, then sets 0020's ready when the
    /// server has it. A seat the server already holds (a check-in starter, or
    /// the caller) only needs the ready half.
    func joinSpot() async {
        await changeSpot { session, call in
            let service = spotService(session)
            let me = viewerId ?? session.userId
            if call.seat(for: me)?.isIn != true {
                try await service.rsvp(callId: call.id, response: "in")
            }
            if SpotCallRules.joinMarksReady(call, server: await service.serverCapabilities()) {
                try await service.setReady(callId: call.id, userId: me, ready: true)
            }
            spotNote = "You're in."
        }
    }

    func leaveSpot() async {
        await changeSpot { session, call in
            try await spotService(session).rsvp(callId: call.id, response: "out")
            spotNote = "You left."
        }
    }

    func lockSpot() async {
        await changeSpot(reloadAfterFailure: true) { session, call in
            try await spotService(session).lock(callId: call.id)
            spotNote = "Locked."
        }
    }

    func endSpot() async {
        // sq8_end_spot updates the call row. The other client's sq8_spot_calls
        // subscription turns that into .spots, which reloads their card.
        await changeSpot(reloadAfterFailure: true) { session, call in
            try await spotService(session).end(callId: call.id)
            spotNote = "Ended."
        }
    }

    func cancelSpot() async {
        await changeSpot { session, call in
            try await spotService(session).cancel(callId: call.id)
            spotNote = "Cancelled."
        }
    }

    private func changeSpot(
        reloadAfterFailure: Bool = false,
        _ work: (AuthSession, SpotCall) async throws -> Void
    ) async {
        guard let call = spot, spotGate.begin() else { return }
        defer { spotGate.finish() }
        do {
            let session = try requiredSession()
            try await work(session, call)
            await loadSpot(session)
        } catch let problem as SpotProblem {
            spotNote = problem.message
            if reloadAfterFailure { await reloadSpotAfterFailure() }
        } catch {
            report(error)
            if reloadAfterFailure { await reloadSpotAfterFailure() }
        }
    }

    private func reloadSpotAfterFailure() async {
        guard let session = try? requiredSession() else { return }
        await loadSpot(session)
    }

    // MARK: Play sessions

    private func playService(_ session: AuthSession) -> PlaySessionServing {
        mockPlay ?? SupabasePlaySessionService(config: config, accessToken: session.accessToken, refresher: tokenRefresher)
    }

    /// Read-only. A failed refresh keeps what's showing and says so; a server
    /// without the tables turns the feature off with a plain line.
    func loadPlaySessions(_ session: AuthSession) async {
        guard let squad else { return }
        let requested = squad.id
        if playSquad != requested {
            playSquad = requested
            playSessions = []
            playErrors = [:]
            playNote = ""
            playLoad = .idle
        }
        quietly(\.playLoad, PlaySessionLoad.beginning(playLoad))
        do {
            let since = Date().addingTimeInterval(-PlaySessionRules.readWindow)
            let rows = try await playService(session).sessions(squadId: requested, since: since)
            guard self.squad?.id == requested else { return }
            quietly(\.playSessions, rows)
            quietly(\.playLoad, PlaySessionLoad.loaded)
        } catch {
            if RequestNoise.isCancellation(error) { return }
            guard self.squad?.id == requested else { return }
            if PlaySessionProblem.isSessionFailure(error) {
                handleSessionError(error)
                return
            }
            let problem = PlaySessionProblem.from(error)
            if problem == .unavailable {
                quietly(\.playSessions, [])
                quietly(\.playLoad, PlaySessionLoad.unavailable)
            } else {
                let text = problem == .offline ? problem.message : PlaySessionCopy.loadFailed
                quietly(\.playLoad, PlaySessionLoad.failed(text))
            }
        }
    }

    func retryPlaySessions() async {
        mockPlay?.recover()
        await refreshPlaySessions()
    }

    /// Opening the sheet reads again; only Retry tells the mock server to come back.
    func refreshPlaySessions() async {
        guard let session = try? requiredSession() else { return }
        await loadPlaySessions(session)
    }

    /// The + menu opens the form; the bar above the chat opens the list.
    func openPlaySessions(schedule: Bool = false) {
        if schedule { resetPlayDraft() }
        playSheetSchedules = schedule
        playScheduleError = ""
        playSheetOpen = true
    }

    /// Tonight at 8 (or soon), your default game, no note.
    func resetPlayDraft(now: Date = Date()) {
        playDraft = PlaySessionDraft(
            startsAt: PlaySessionTime.suggestedStart(now: now, calendar: .autoupdatingCurrent),
            game: defaultGame.trimmingCharacters(in: .whitespacesAndNewlines),
            note: ""
        )
        playScheduleError = ""
    }

    /// True when it was scheduled. You're put down as In right after; if that
    /// part doesn't save, the session still stands and the note says so.
    @discardableResult
    func schedulePlaySession(now: Date = Date()) async -> Bool {
        guard !playScheduling else { return false }
        if let problem = playDraft.problem(now: now, defaultGame: defaultGame) {
            playScheduleError = problem.message
            return false
        }
        guard let squad else { return false }
        playScheduling = true
        defer { playScheduling = false }
        playScheduleError = ""
        do {
            let session = try requiredSession()
            let me = viewerId ?? session.userId
            let service = playService(session)
            let created = try await service.schedule(PlaySessionRequest(
                squadId: squad.id,
                creatorId: me,
                game: playDraft.resolvedGame(defaultGame: defaultGame),
                startsAt: playDraft.startsAt,
                note: playDraft.resolvedNote
            ))
            playSessions = PlaySessionRules.replacing(created, in: playSessions)
            playLoad = .loaded
            let time = PlaySessionTime.label(created.startsAt, now: now, clock: .current)
            do {
                try await service.respond(sessionId: created.id, userId: me, response: .going)
                playSessions = PlaySessionRules.replacing(PlaySessionRules.setting(.going, for: me, in: created, at: now), in: playSessions)
                playNote = PlaySessionCopy.scheduledNote(game: created.game, time: time)
            } catch {
                playNote = PlaySessionCopy.scheduledButRSVPFailed(game: created.game, time: time)
            }
            playScheduledId = created.id
            playScheduledSerial += 1
            await loadPlaySessions(session)
            return true
        } catch {
            if PlaySessionProblem.isSessionFailure(error) {
                handleSessionError(error)
                return false
            }
            let problem = PlaySessionProblem.from(error)
            if problem == .unavailable { playLoad = .unavailable }
            playScheduleError = problem.message
            return false
        }
    }

    /// Shows your answer right away. If the server says no, it goes back to what
    /// it was and the card says why.
    func respondToPlaySession(_ id: UUID, _ response: PlaySessionResponse, now: Date = Date()) async {
        guard !playBusy.contains(id), let before = playSessions.first(where: { $0.id == id }) else { return }
        guard PlaySessionRules.canRespond(before, now: now) else { return }
        guard let session = try? requiredSession() else { return }
        let me = viewerId ?? session.userId
        if before.response(of: me) == response { return }
        playBusy.insert(id)
        defer { playBusy.remove(id) }
        playErrors[id] = nil
        playSessions = PlaySessionRules.replacing(PlaySessionRules.setting(response, for: me, in: before, at: now), in: playSessions)
        do {
            try await playService(session).respond(sessionId: id, userId: me, response: response)
            // A read that landed while this was saving may not have it yet.
            if let current = playSessions.first(where: { $0.id == id }), current.response(of: me) != response {
                playSessions = PlaySessionRules.replacing(PlaySessionRules.setting(response, for: me, in: current, at: now), in: playSessions)
            }
        } catch {
            if let current = playSessions.first(where: { $0.id == id }) {
                var restored = current
                restored.rsvps = before.rsvps
                playSessions = PlaySessionRules.replacing(restored, in: playSessions)
            }
            if PlaySessionProblem.isSessionFailure(error) {
                handleSessionError(error)
                return
            }
            let problem = PlaySessionProblem.from(error)
            playErrors[id] = problem == .failed ? "Your answer didn't save. Try again." : problem.message
            if problem == .cancelled || problem == .over || problem == .notAllowed || problem == .full || problem == .unavailable {
                await loadPlaySessions(session)
            }
        }
    }

    func cancelPlaySession(_ id: UUID, now: Date = Date()) async {
        guard !playBusy.contains(id), let current = playSessions.first(where: { $0.id == id }) else { return }
        guard let session = try? requiredSession() else { return }
        guard PlaySessionRules.canCancel(current, viewerId: viewerId ?? session.userId, now: now) else { return }
        playBusy.insert(id)
        defer { playBusy.remove(id) }
        playErrors[id] = nil
        do {
            let cancelled = try await playService(session).cancel(sessionId: id)
            playSessions = PlaySessionRules.replacing(cancelled, in: playSessions)
            let time = PlaySessionTime.label(current.startsAt, now: now, clock: .current)
            playNote = "Cancelled \(current.game) for \(time)."
        } catch {
            if PlaySessionProblem.isSessionFailure(error) {
                handleSessionError(error)
                return
            }
            let problem = PlaySessionProblem.from(error)
            playErrors[id] = problem == .failed ? "Couldn't cancel. Try again." : problem.message
            if problem == .cancelled || problem == .notAllowed || problem == .unavailable {
                await loadPlaySessions(session)
            }
        }
    }

    // MARK: Game on

    private func gameOnService(_ session: AuthSession) -> GameOnServing {
        if let mockClientGameOn {
            // Shared mock world: this client's pipe owns offline and identity.
            // Do not rewrite the shared member list from one model's squad.
            return mockClientGameOn
        }
        if let mockGameOn {
            // The mock counts seats against the group the screen shows.
            if let squad { mockGameOn.memberIds = Set(squad.members.map(\.id)) }
            return mockGameOn
        }
        return SupabaseGameOnService(config: config, accessToken: session.accessToken, refresher: tokenRefresher)
    }

    var groupMemberIds: Set<UUID>? {
        squad.map { Set($0.members.map(\.id)) }
    }

    /// The cards pinned over the chat right now: two at most, idle ones gone.
    func liveGameOns(now: Date = Date()) -> [GameOn] {
        GameOnRules.live(gameOns, now: now, memberIds: groupMemberIds)
    }

    /// Planned sessions whose start time has come: they show as Game on cards.
    func startingSessions(now: Date = Date()) -> [PlaySession] {
        PlannedGameOn.starting(playSessions, now: now)
    }

    /// Read-only. A failed refresh keeps what's showing and says so; a server
    /// without 0028 says Game on needs a server update.
    func loadGameOns(_ session: AuthSession) async {
        guard let squad else { return }
        let requested = squad.id
        if gameOnSquad != requested {
            // A write can fail before this group has ever been read. That first
            // load must keep the write error; only a switch to another group
            // drops the old cards' errors.
            if gameOnSquad != nil {
                gameOnErrors = [:]
                gameOnNote = ""
            }
            gameOnSquad = requested
            gameOns = []
            gameOnLoad = .idle
        }
        if gameOnLoad == .idle { quietly(\.gameOnLoad, GameOnLoad.loading) }
        do {
            let since = Date().addingTimeInterval(-GameOnRules.readWindow)
            let rows = try await gameOnService(session).recent(squadId: requested, since: since)
            guard self.squad?.id == requested else { return }
            quietly(\.gameOns, rows)
            quietly(\.gameOnLoad, GameOnLoad.loaded)
        } catch {
            if RequestNoise.isCancellation(error) { return }
            guard self.squad?.id == requested else { return }
            if PlaySessionProblem.isSessionFailure(error) {
                handleSessionError(error)
                return
            }
            let problem = GameOnProblem.from(error)
            if problem == .notSetUp {
                quietly(\.gameOns, [])
                quietly(\.gameOnLoad, GameOnLoad.unavailable)
            } else {
                quietly(\.gameOnLoad, GameOnLoad.failed(problem == .offline ? problem.message : GameOnCopy.loadFailed))
            }
        }
    }

    func retryGameOns() async {
        mockGameOn?.recover()
        guard let session = try? requiredSession() else { return }
        await loadGameOns(session)
    }

    /// The Game on button, the + menu and `/spots`. At the cap it says why instead.
    func openGameOn(game: String? = nil, now: Date = Date()) {
        gameOnNote = ""
        if gameOnLoad == .unavailable {
            gameOnNote = GameOnCopy.unavailable
            return
        }
        guard GameOnRules.canStart(live: liveGameOns(now: now)) else {
            gameOnNote = GameOnCopy.capReached
            return
        }
        var draft = GameOnDraft.initial(defaultGame: defaultGame, games: gamesEditor.games)
        if let game, !game.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            draft.game = game.trimmingCharacters(in: .whitespacesAndNewlines)
            if !draft.games.contains(where: { $0.caseInsensitiveCompare(draft.game) == .orderedSame }) {
                draft.games.append(draft.game)
            }
        }
        gameOnDraft = draft
        gameOnSheetError = ""
        gameOnSheetOpen = true
        if gamesEditor.load != .loaded {
            Task {
                await loadProfileGames()
                let choices = GameOnDraft.choices(defaultGame: defaultGame, games: gamesEditor.games + gameOnDraft.games)
                if gameOnSheetOpen { gameOnDraft.games = choices }
            }
        }
    }

    /// True when it started. The first Game on is when the app asks to send notifications.
    @discardableResult
    func startGameOn() async -> Bool {
        guard !gameOnStarting, let squad else { return false }
        if let problem = gameOnDraft.validationError {
            gameOnSheetError = problem
            return false
        }
        gameOnStarting = true
        defer { gameOnStarting = false }
        gameOnSheetError = ""
        do {
            let session = try requiredSession()
            _ = try await gameOnService(session).start(squadId: squad.id, game: gameOnDraft.trimmedGame, need: gameOnDraft.need)
            gameOnSheetOpen = false
            justJoined = false
            gameOnNote = ""
            askForNotificationsAtFirstGameOn()
            await loadGameOns(session)
            return true
        } catch {
            if PlaySessionProblem.isSessionFailure(error) {
                handleSessionError(error)
                return false
            }
            let problem = GameOnProblem.from(error)
            if problem == .notSetUp { gameOnLoad = .unavailable }
            gameOnSheetError = problem.message
            if problem == .cap, let session = try? requiredSession() { await loadGameOns(session) }
            return false
        }
    }

    func joinGameOn(_ id: UUID) async {
        await gameOnWrite(id, failure: "Couldn't join. Try again.") { service in
            try await service.join(callId: id)
        }
        if gameOnErrors[id] == nil {
            justJoined = false
            askForNotificationsAtFirstGameOn()
        }
    }

    func leaveGameOn(_ id: UUID) async {
        await gameOnWrite(id, failure: "Couldn't leave. Try again.") { service in
            try await service.leave(callId: id)
        }
    }

    func setGameOnReady(_ id: UUID, ready: Bool) async {
        await gameOnWrite(id, failure: "Couldn't save that. Try again.") { service in
            try await service.setReady(callId: id, ready: ready)
        }
    }

    func closeGameOn(_ id: UUID) async {
        await gameOnWrite(id, failure: "Couldn't end it. Try again.") { service in
            try await service.close(callId: id)
        }
    }

    /// One write, then a fresh read so the card shows what the server has.
    private func gameOnWrite(_ id: UUID, failure: String, _ work: (GameOnServing) async throws -> Void) async {
        guard !gameOnBusy.contains(id), let session = try? requiredSession() else { return }
        gameOnBusy.insert(id)
        defer { gameOnBusy.remove(id) }
        gameOnErrors[id] = nil
        do {
            try await work(gameOnService(session))
        } catch {
            if PlaySessionProblem.isSessionFailure(error) {
                handleSessionError(error)
                return
            }
            let problem = GameOnProblem.from(error)
            gameOnErrors[id] = problem == .failed ? failure : problem.message
            if problem == .notSetUp { gameOnLoad = .unavailable }
        }
        await loadGameOns(session)
    }

    /// Notifications are asked for at your first Game on or join, not at sign-in.
    private func askForNotificationsAtFirstGameOn() {
        // The mock backend (UI tests, previews, unit tests) never raises the system prompt.
        guard backendMode == .live else { return }
        PushCoordinator.shared.askIfReady(signedIn: true, hasSquad: squad != nil, moment: .gameOn)
    }

    /// "I'm on": a plain chat message, so everyone sees it the usual way.
    func sayImOn() async {
        draft = HomePrompts.imOnMessage
        justJoined = false
        await send()
    }

    func dismissWelcome() {
        justJoined = false
    }

    func dismissInvitePrompt() {
        invitePromptDismissed = true
        if backendMode == .live { UserDefaults.standard.set(true, forKey: "sq8.prompt.invite.dismissed") }
    }

    func dismissPhotoPrompt() {
        photoPromptDismissed = true
        if backendMode == .live { UserDefaults.standard.set(true, forKey: "sq8.prompt.photo.dismissed") }
    }

    // MARK: Invite link

    /// Any member can make the share link (0029). The same code comes back until
    /// it's close to expiring, so sharing twice doesn't break the first link.
    func shareInvite() async {
        membershipIsError = false
        status = "Making a link…"
        await run {
            let session = try requiredSession()
            do {
                let ticket = try await inviteService(session).memberInvite()
                inviteCode = ticket.code
                inviteExpires = ticket.expiresAt
                inviteShareText = InviteLink.shareText(groupName: squad?.name ?? "", code: ticket.code)
                membershipIsError = false
                status = "Link ready. Share it with a friend."
            } catch let problem as InviteProblem {
                membershipIsError = true
                status = problem.message
            }
        }
    }

    /// `squadsync://join/CODE`. Signed out, it waits for sign-in; already in a
    /// group, it says so instead of trying.
    func openInviteLink(_ url: URL) async {
        guard let code = InviteLink.code(from: url) else { return }
        await useInvite(code)
    }

    private func useInvite(_ code: String) async {
        switch PendingInvite.action(code: code, signedIn: phase == .ready, hasGroup: squad != nil) {
        case .wait:
            pendingInvite = PendingInvite(code: code)
        case .alreadyIn, .inAnotherGroup:
            pendingInvite = nil
            membershipIsError = true
            status = "You're already in a group. Leave it first to join another."
        case .join(let code):
            pendingInvite = nil
            joinCode = code
            await joinSquad()
        }
    }

    /// After sign-in finishes and the group read is back.
    func usePendingInvite() async {
        guard let pending = pendingInvite, phase == .ready, !busy else { return }
        await useInvite(pending.code)
    }

    // MARK: Profile photo

    private func avatarService(_ session: AuthSession) -> AvatarServing {
        mockAvatars ?? SupabaseAvatarService(config: config, accessToken: session.accessToken, refresher: tokenRefresher)
    }

    /// The photo URL for anyone in the group: public, so no request until it's shown.
    func photoURL(for userId: UUID) -> URL? {
        if userId == chatViewerId { return avatarURL }
        if let mockAvatars { return mockAvatars.photos[userId] }
        guard let base = config.url else { return nil }
        return AvatarPath.publicURL(base: base, userId: userId)
    }

    func loadAvatar() async {
        guard let session = try? requiredSession() else { return }
        do {
            avatarURL = try await avatarService(session).photoURL(userId: session.userId)
            avatarReady = true
        } catch {
            if RequestNoise.isCancellation(error) { return }
            // No bucket, or the check failed: no prompt, and nothing claims a photo.
            avatarReady = false
        }
    }

    /// A JPEG from the photo picker, already shrunk.
    func uploadAvatar(_ jpeg: Data) async {
        guard let session = try? requiredSession(), !avatarUploading else { return }
        guard jpeg.count <= AvatarPath.maxBytes else {
            avatarError = "That photo's too big. Pick a smaller one."
            return
        }
        avatarUploading = true
        defer { avatarUploading = false }
        avatarError = ""
        do {
            avatarURL = try await avatarService(session).upload(userId: session.userId, jpeg: jpeg)
            photoPromptDismissed = true
        } catch {
            if PlaySessionProblem.isSessionFailure(error) {
                handleSessionError(error)
                return
            }
            if let failure = error as? BackendFailure, case .notSetUp = failure {
                avatarReady = false
                avatarError = "Photos aren't set up on this server yet."
            } else if let failure = error as? BackendFailure, case .reconnecting = failure {
                avatarError = "You're offline. Try again when you're back."
            } else {
                avatarError = "Your photo didn't upload. Try again."
            }
        }
    }

    func send() async {
        let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, let squad else { return }
        if let command = SpotCommand.parse(text) {
            // `/spots` opens Game on now (spot calls are gone from the screen);
            // `/spots Apex` opens it with Apex picked.
            draft = ""
            switch command {
            case .call(let game): openGameOn(game: game)
            }
            return
        }
        let session: AuthSession
        do {
            session = try requiredSession()
        } catch {
            status = (error as? SessionStoreError)?.message ?? "Session restore failed. \(error)"
            return
        }
        let id = UUID()
        let now = Date()
        let reply = chatCaps.replies ? replyingTo : nil
        let message = RemoteMessage(id: id, squadId: squad.id, senderId: session.userId, body: text, sentAt: now, replyToId: reply)
        log.beginSend(id: id, senderId: session.userId, body: text, now: now, replyToId: reply)
        // On disk before the network, so a kill mid-send still has it.
        outbox.add(OutboxItem(message))
        followSend = id
        draft = ""
        typingStopped()
        replyingTo = nil
        unreadMarker.clear()
        await deliver(message, session: session)
    }

    /// Long-press Bump. Puts a bump card at the bottom of the thread straight
    /// away (Sending…), like a send, then lets the server decide. A refusal (too
    /// soon, bumped recently, a bump of a bump, gone, or no 0032 on the server)
    /// takes the card back out and says why; a network failure leaves it as Not
    /// delivered with Retry. The original message is never touched.
    func bump(_ originalId: UUID) async {
        guard chatCaps.bumps else {
            showToast(ChatCapabilities.bumpsUnavailable)
            return
        }
        guard let squad, let original = log.entries.first(where: { $0.id == originalId }), ChatBump.canBump(original) else { return }
        let session: AuthSession
        do {
            session = try requiredSession()
        } catch {
            status = (error as? SessionStoreError)?.message ?? "Session restore failed. \(error)"
            return
        }
        let id = UUID()
        let now = Date()
        let body = ChatBump.body(original: original)
        let message = RemoteMessage(id: id, squadId: squad.id, senderId: session.userId, body: body, sentAt: now, kind: .bump, bumpOfId: originalId)
        log.beginSend(id: id, senderId: session.userId, body: body, now: now, kind: .bump, bumpOfId: originalId)
        outbox.add(OutboxItem(message))
        followSend = id
        unreadMarker.clear()
        await deliver(message, session: session)
    }

    /// Tap on a reply's quote: jump to the original and outline it, paging back
    /// for it when it isn't loaded, like a bump card.
    func openReplied(_ originalId: UUID) async {
        if log.entries.contains(where: { $0.id == originalId && $0.isUnsent }) { return }
        await openMessage(originalId, highlight: true)
    }

    /// Tap on a bump card: jump to the original, paging back for it when it's
    /// older than what's loaded (the same path a push uses), and outline it.
    func openBumped(_ originalId: UUID?) async {
        guard let originalId else {
            showToast(ChatBumpCard.deleted)
            return
        }
        await openMessage(originalId, highlight: true)
    }

    // MARK: Photos

    /// Picked images: each is downscaled to 2048 px on the long edge and
    /// re-encoded as a JPEG with no metadata (no EXIF, no location) off the main
    /// thread, then waits in the tray. At most four in the tray.
    func addPickedPhotos(_ images: [Data]) async {
        guard chatCaps.photos else {
            showToast(ChatPhotoCopy.unavailable)
            return
        }
        let room = ChatPhotoPath.maxPhotos - photoDrafts.count
        guard room > 0 else {
            showToast(ChatPhotoCopy.tooMany)
            return
        }
        if images.count > room { showToast(ChatPhotoCopy.tooMany) }
        photoPreparing = true
        defer { photoPreparing = false }
        let encoder = photoEncoder
        var unreadable = false
        for data in images.prefix(room) {
            let encoded = await Task.detached(priority: .userInitiated) { encoder(data) }.value
            if let encoded, encoded.jpeg.count <= ChatPhotoPath.maxBytes {
                photoDrafts.append(encoded)
            } else {
                unreadable = true
            }
        }
        if unreadable { showToast(ChatPhotoCopy.unreadable) }
    }

    func removePhotoDraft(_ id: UUID) {
        photoDrafts.removeAll { $0.id == id }
    }

    /// Send with photos in the tray: one message with all of them and the
    /// composer text as the caption. The bubble shows straight away from the
    /// local JPEGs (Sending…, with upload progress); the photos go up first, then
    /// the message row. A failure leaves it as Not delivered with Retry, which
    /// keeps the same message id and object paths, so there's never a second one.
    func sendPhotos() async {
        guard !photoDrafts.isEmpty, let squad else { return }
        guard chatCaps.photos else {
            photoDrafts = []
            showToast(ChatPhotoCopy.unavailable)
            return
        }
        let session: AuthSession
        do {
            session = try requiredSession()
        } catch {
            status = (error as? SessionStoreError)?.message ?? "Session restore failed. \(error)"
            return
        }
        let id = UUID()
        let now = Date()
        let photos = Array(photoDrafts.prefix(ChatPhotoPath.maxPhotos))
        let attachments = ChatPhotoPath.attachments(squadId: squad.id, messageId: id, photos: photos)
        let body = ChatPhotoCopy.body(caption: draft)
        let reply = chatCaps.replies ? replyingTo : nil
        for (attachment, photo) in zip(attachments, photos) {
            mediaCache.store(photo.jpeg, for: attachment.path)
        }
        // On disk before the network, so Retry after a kill still has the photos.
        outbox.saveMedia(photos.map(\.jpeg), messageId: id)
        let message = RemoteMessage(id: id, squadId: squad.id, senderId: session.userId, body: body, sentAt: now, replyToId: reply, kind: .photo, attachments: attachments)
        log.beginSend(id: id, senderId: session.userId, body: body, now: now, replyToId: reply, kind: .photo, attachments: attachments)
        outbox.add(OutboxItem(message))
        photoUploads[id] = ChatPhotoUpload(phase: .uploading, total: attachments.count)
        followSend = id
        draft = ""
        typingStopped()
        photoDrafts = []
        replyingTo = nil
        unreadMarker.clear()
        await deliverPhotos(message, session: session)
    }

    /// Uploads whatever isn't stored yet, in order, then writes the message row.
    private func deliverPhotos(_ message: RemoteMessage, session: AuthSession) async {
        inFlightSends.insert(message.id)
        defer { inFlightSends.remove(message.id) }
        let media = mediaService(session)
        var upload = photoUploads[message.id] ?? ChatPhotoUpload(phase: .uploading, total: message.attachments.count)
        upload.phase = .uploading
        photoUploads[message.id] = upload
        for index in upload.pending where index < message.attachments.count {
            let attachment = message.attachments[index]
            guard let jpeg = mediaCache.data(for: attachment.path) ?? outbox.loadMedia(messageId: message.id, index: index) else {
                photoUploads[message.id]?.phase = .failed
                log.markFailed(id: message.id)
                showToast(ChatPhotoCopy.missingLocal)
                return
            }
            do {
                try await media.upload(path: attachment.path, jpeg: jpeg)
            } catch {
                if ChatPhotoRefusal.from(error) == .unavailable {
                    photosUnavailable(message)
                    return
                }
                photoUploads[message.id]?.phase = .failed
                log.markFailed(id: message.id)
                if !RequestNoise.isCancellation(error) {
                    report(error)
                    sendFailureStatus = status
                }
                return
            }
            photoUploads[message.id]?.markStored(index)
        }
        photoUploads[message.id]?.phase = .finishing
        await deliver(message, session: session)
    }

    /// The server has no photos (no column, or no bucket): the bubble comes back
    /// out, the caption goes back in the composer, and Add photos hides.
    private func photosUnavailable(_ message: RemoteMessage) {
        log.remove(id: message.id)
        outbox.remove(id: message.id, squadId: message.squadId, userId: message.senderId)
        photoUploads[message.id] = nil
        chatCaps.photos = false
        photoDrafts = []
        if followSend == message.id { followSend = nil }
        if draft.isEmpty, let caption = ChatPhotoCopy.caption(body: message.body) { draft = caption }
        showToast(ChatPhotoCopy.notSentUnavailable)
    }

    /// A photo's bytes: memory or disk cache, the outbox (your own unsent
    /// photo), or the bucket through a signed URL.
    func photoData(_ path: String) async throws -> Data {
        if let hit = mediaCache.data(for: path) { return hit }
        let parts = path.split(separator: "/")
        if parts.count == 3, let messageId = UUID(uuidString: String(parts[1])),
           let index = Int(parts[2].dropLast(4)),
           let local = outbox.loadMedia(messageId: messageId, index: index) {
            mediaCache.store(local, for: path)
            return local
        }
        let session = try requiredSession()
        let data = try await mediaService(session).download(path: path)
        mediaCache.store(data, for: path)
        return data
    }

    func photoLoad(_ path: String, _ state: ChatPhotoLoad) {
        if photoLoads[path] != state { photoLoads[path] = state }
    }

    /// Tap on a photo in the thread: the full-screen viewer at that photo.
    func openPhoto(_ messageId: UUID, index: Int) {
        guard let entry = log.entries.first(where: { $0.id == messageId }), entry.kind == .photo, !entry.attachments.isEmpty else { return }
        photoViewer = ChatPhotoViewerTarget(
            messageId: messageId,
            paths: entry.attachments.map(\.path),
            index: min(max(0, index), entry.attachments.count - 1)
        )
    }

    func closePhotoViewer() {
        photoViewer = nil
    }

    #if DEBUG
    /// DEBUG `-mock-photo-picks <n>`: the attach button skips the system picker
    /// (which XCUITest can't drive reliably) and picks n generated photos, a
    /// landscape camera-sized one, a tall screenshot, and so on, through the same
    /// downscale and re-encode as real picks.
    var debugPhotoPicks: Int? {
        guard backendMode == .mock, let text = LaunchOptions.flag("-mock-photo-picks", in: ProcessInfo.processInfo.arguments) else { return nil }
        return Int(text)
    }

    func addDebugPhotos() async {
        let count = debugPhotoPicks ?? 1
        let sizes = [(4032, 3024), (1179, 2556), (3000, 3000), (2048, 1536), (800, 600)]
        let images = (0..<count).map { index in
            let size = sizes[index % sizes.count]
            return ChatPhotoSamples.jpeg(width: size.0, height: size.1, hue: Double(index) * 0.21)
        }
        await addPickedPhotos(images)
    }
    #endif

    private func highlight(_ id: UUID) {
        highlightedMessage = id
        highlightSerial += 1
        highlightTask?.cancel()
        highlightTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 4_000_000_000)
            guard !Task.isCancelled else { return }
            if self?.highlightedMessage == id { self?.highlightedMessage = nil }
        }
    }

    /// Live rows are about to go in: outline someone else's new bumps and tap
    /// once. `known` is what the chat held before these rows.
    private func noteBumpArrivals(_ entries: [ChatEntry], known: Set<UUID>, chatWasLoaded: Bool) {
        let fresh = ChatBumpArrival.fresh(incoming: entries, known: known, viewerId: chatViewerId, chatWasLoaded: chatWasLoaded)
        guard !fresh.isEmpty else { return }
        freshBumps.formUnion(fresh)
        SQHaptics.play(chat: ChatFeedback.haptic(for: .bumpArrived))
        for id in fresh {
            freshBumpTasks[id]?.cancel()
            freshBumpTasks[id] = Task { [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(ChatBumpArrival.seconds * 1_000_000_000))
                guard !Task.isCancelled else { return }
                self?.freshBumps.remove(id)
                self?.freshBumpTasks[id] = nil
            }
        }
    }

    @ObservationIgnored private var remoteBumpScheduled = false

    /// DEBUG `-mock-remote-bump <s>`: that many seconds after the chat starts,
    /// Jordan bumps "Who's on tonight?" on the mock server, and the chat reads it
    /// at once, as the realtime INSERT would bring it live.
    private func scheduleDebugRemoteBump() {
        #if DEBUG
        guard !remoteBumpScheduled, let chat = mockChatService,
              let text = LaunchOptions.flag("-mock-remote-bump", in: ProcessInfo.processInfo.arguments),
              let delay = Double(text) else { return }
        remoteBumpScheduled = true
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            chat.remoteBump(of: ChatPolishSeed.question, by: SpotSeed.jordan, id: ChatPolishSeed.liveBumpOfQuestion)
            await self?.pollNow()
        }
        #endif
    }

    // MARK: Unsend (0036)

    /// Long-press Unsend: opens the confirm, never unsends straight away.
    func askUnsend(_ id: UUID) {
        guard chatCaps.unsend else {
            showToast(ChatUnsend.unavailable)
            return
        }
        guard let entry = log.entries.first(where: { $0.id == id }),
              ChatUnsend.canUnsend(entry, viewerId: chatViewerId) else { return }
        unsendTarget = id
    }

    func cancelUnsend() {
        unsendTarget = nil
    }

    /// The confirm's Unsend. Takes the id the dialog was showing, because the
    /// dialog closing can clear `unsendTarget` before this task runs.
    func confirmUnsend(_ id: UUID? = nil) async {
        guard let id = id ?? unsendTarget else { return }
        unsendTarget = nil
        await unsend(id)
    }

    /// Asks the server to unsend, and changes the bubble only once it said yes,
    /// so a failure never looks like success: the message stays as it was and a
    /// short line says why. Everyone else's copy changes through realtime (the
    /// row's UPDATE) or the next poll.
    func unsend(_ id: UUID) async {
        guard chatCaps.unsend, let squad, !unsending.contains(id) else { return }
        guard let entry = log.entries.first(where: { $0.id == id }),
              ChatUnsend.canUnsend(entry, viewerId: chatViewerId) else { return }
        let session: AuthSession
        do {
            session = try requiredSession()
        } catch {
            status = (error as? SessionStoreError)?.message ?? "Session restore failed. \(error)"
            return
        }
        unsending.insert(id)
        defer { unsending.remove(id) }
        do {
            let stamp = try await chatService(session).unsend(squadId: squad.id, messageId: id)
            unsentLocally(id, at: stamp)
            connectionProven()
        } catch {
            if RequestNoise.isCancellation(error) { return }
            if let failure = error as? BackendFailure, case .sessionEnded = failure {
                handleSessionError(error)
                return
            }
            if let refusal = ChatUnsend.refusal(error) {
                if refusal == .unavailable { chatCaps.unsend = false }
                showToast(refusal.text)
            } else {
                showToast(ChatUnsend.failed)
            }
        }
    }

    /// One message became a placeholder (yours, or anyone's through a read):
    /// nothing on this device keeps showing it.
    private func unsentLocally(_ id: UUID, at stamp: Date) {
        log.markUnsent(id: id, at: stamp)
        board.removeAll(messageId: id)
        if replyingTo == id { replyingTo = nil }
        if photoViewer?.messageId == id { photoViewer = nil }
        if selectedMessage == id {
            selectedMessage = nil
            reacting = false
        }
        if unsendTarget == id { unsendTarget = nil }
    }

    /// After a read or realtime update: the same clean-up for anything that
    /// arrived unsent (someone else unsent it, or you did on another device).
    private func settleUnsent(_ ids: [UUID]) {
        for id in ids {
            guard let entry = log.entries.first(where: { $0.id == id }), let stamp = entry.deletedAt else { continue }
            unsentLocally(id, at: stamp)
        }
    }

    // MARK: Typing (0037)

    /// The composer's text changed because the person edited it. Sends a start
    /// at most every 3 s while they type, and a stop once it's empty.
    func draftEdited(now: Date = Date()) {
        guard let signal = typingSender.edited(draft, now: now, channelUp: canSendTyping) else { return }
        emitTyping(signal == .start)
    }

    /// Group members as mention targets (id + display name).
    var mentionPeople: [ChatMentionPerson] {
        (squad?.members ?? []).map { ChatMentionPerson(id: $0.id, displayName: $0.displayName) }
    }

    /// Other members matching the trailing `@` query. Empty when the picker is hidden.
    var mentionCandidates: [ChatMentionPerson] {
        ChatMentions.candidates(in: draft, members: mentionPeople, viewerId: chatViewerId)
    }

    var showsMentionPicker: Bool { !mentionCandidates.isEmpty }

    /// Puts `@DisplayName ` in the draft in place of the active `@query`.
    func insertMention(_ person: ChatMentionPerson) {
        draft = ChatMentions.insert(displayName: person.displayName, into: draft)
        draftEdited()
    }

    /// Whether a typing signal would really go out right now.
    private var canSendTyping: Bool { typingAvailable && chatViewerId != nil }

    /// Send, background, leaving the chat: one stop if a start went out.
    func typingStopped() {
        guard let signal = typingSender.stop() else { return }
        emitTyping(signal == .start)
    }

    private func emitTyping(_ typing: Bool) {
        guard canSendTyping, let me = chatViewerId else { return }
        typingSignals.append(typing)
        if let mockTyping {
            mockTyping.send(userId: me, typing: typing)
        } else {
            realtime?.sendTyping(userId: me, typing: typing)
        }
    }

    /// Someone's signal. Ignored for you and for anyone not in the roster.
    func typingReceived(userId: UUID, typing: Bool, now: Date = Date()) {
        guard userId != chatViewerId, squad?.members.contains(where: { $0.id == userId }) == true else { return }
        typingBoard.receive(userId: userId, typing: typing, now: now)
        scheduleTypingExpiry()
    }

    /// The channel joined or went away. Going away clears the line silently.
    func typingChannelChanged(_ available: Bool) {
        typingAvailable = available
        if !available {
            typingSender.channelDown()
            typingExpiry?.cancel()
            if !typingBoard.seen.isEmpty { typingBoard.reset() }
        }
    }

    /// The people shown over the composer, by name, oldest signal first.
    func typingNames(now: Date = Date()) -> [String] {
        let members = Set((squad?.members ?? []).map(\.id))
        return typingBoard.typers(now: now, viewerId: chatViewerId, members: members).map { senderName($0) }
    }

    /// Their message landed: they're done typing it. From a poll, only a
    /// message written after their signal counts (a poll also re-reads old rows).
    private func typingSettled(by entries: [ChatEntry], afterSignalOnly: Bool = false) {
        for entry in entries {
            guard let signal = typingBoard.seen[entry.senderId] else { continue }
            if afterSignalOnly, entry.sentAt < signal.addingTimeInterval(-1) { continue }
            typingBoard.messageArrived(from: entry.senderId)
        }
    }

    /// One timer, set for the next typer to expire, so the line clears about 5 s
    /// after their last signal without polling.
    private func scheduleTypingExpiry() {
        typingExpiry?.cancel()
        guard let next = typingBoard.nextExpiry(now: Date()) else { return }
        let wait = max(0.05, next.timeIntervalSinceNow + 0.05)
        typingExpiry = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000))
            guard !Task.isCancelled, let self else { return }
            self.typingBoard.prune(now: Date())
            self.scheduleTypingExpiry()
        }
    }

    /// Mock backend: the scripted channel from launch arguments, if any. Without
    /// them the mock has no typing channel, like a server without 0037.
    private func startMockTyping() {
        guard mockTyping == nil, let me = chatViewerId else { return }
        guard let channel = MockTypingChannel.fromLaunch(ProcessInfo.processInfo.arguments, viewerId: me) else { return }
        channel.onTyping = { [weak self] user, typing in self?.typingReceived(userId: user, typing: typing) }
        channel.onAvailable = { [weak self] available in self?.typingChannelChanged(available) }
        mockTyping = channel
        channel.start()
    }

    @ObservationIgnored private var remoteUnsendScheduled = false

    #if DEBUG
    /// DEBUG `-mock-remote-unsend manual`: Alex's unsend waits for the UI test's
    /// `debug-remote-unsend` button, so the test can check the message before it
    /// goes, however long launch and scrolling take (a 4 s timer raced them).
    var debugRemoteUnsendManual: Bool {
        mockChatService != nil && LaunchOptions.flag("-mock-remote-unsend", in: ProcessInfo.processInfo.arguments) == "manual"
    }

    func debugRemoteUnsendNow() async {
        guard let chat = mockChatService else { return }
        chat.remoteUnsend(ChatPolishSeed.question)
        await pollNow()
    }
    #endif

    /// DEBUG `-mock-remote-unsend <s>`: that many seconds after the chat starts,
    /// Alex unsends "Who's on tonight?" on the mock server, and the chat reads it
    /// at once, as the realtime UPDATE would bring it live. `manual` waits for
    /// the test's button instead.
    private func scheduleDebugRemoteUnsend() {
        #if DEBUG
        guard !remoteUnsendScheduled, let chat = mockChatService,
              let text = LaunchOptions.flag("-mock-remote-unsend", in: ProcessInfo.processInfo.arguments),
              let delay = Double(text) else { return }
        remoteUnsendScheduled = true
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            chat.remoteUnsend(ChatPolishSeed.question)
            await self?.pollNow()
        }
        #endif
    }

    #if DEBUG
    /// Tests: a scripted typing channel in place of the launch arguments.
    func useMockTyping(_ channel: MockTypingChannel) {
        mockTyping?.stop()
        channel.onTyping = { [weak self] user, typing in self?.typingReceived(userId: user, typing: typing) }
        channel.onAvailable = { [weak self] available in self?.typingChannelChanged(available) }
        mockTyping = channel
        channel.start()
    }
    #endif

    // MARK: Links

    /// A tapped link: web links in the in-app Safari view, mailto and tel to the
    /// system, anything else refused. DEBUG `-mock-capture-links` only records it.
    func openLink(_ url: URL) {
        let target = ChatLinkOpen.target(for: url)
        guard target != .refuse else { return }
        lastOpenedLink = url
        if capturesLinks {
            showToast("Opening \(url.absoluteString)")
            return
        }
        switch target {
        case .safari: safariLink = ChatSafariTarget(url: url)
        case .system: openSystemURL(url)
        case .refuse: break
        }
    }

    /// Long-press Copy. Says so for a moment, since the clipboard shows nothing.
    func copy(_ id: UUID) {
        guard let entry = log.entries.first(where: { $0.id == id }), !entry.isUnsent else { return }
        if entry.kind == .photo {
            guard let caption = ChatPhotoCopy.caption(body: entry.body) else { return }
            copyText(caption)
            showToast("Copied")
            return
        }
        copyText(entry.body)
        showToast("Copied")
    }

    /// Long-press Reply. Only when the server has `reply_to_id`; otherwise it says why.
    func startReply(_ id: UUID) {
        guard chatCaps.replies else {
            showToast(ChatCapabilities.repliesUnavailable)
            return
        }
        guard log.entries.contains(where: { $0.id == id && $0.delivery == .sent && !$0.isUnsent }) else { return }
        replyingTo = id
    }

    func cancelReply() {
        replyingTo = nil
    }

    /// The quote for the reply banner, from the loaded thread.
    var replyQuote: ChatReplyQuote? {
        guard let replyingTo else { return nil }
        let original = log.entries.first { $0.id == replyingTo }
        return ChatReplyQuote(
            id: replyingTo,
            sender: original.map { senderName($0.senderId) },
            body: original.map(ChatThread.quoteText)
        )
    }

    func senderName(_ id: UUID) -> String {
        if id == (profile?.id ?? viewerId) { return ChatThread.you }
        return squad?.members.first { $0.id == id }?.displayName ?? ChatThread.unknownSender
    }

    /// Display names by user id for the thread rows.
    var memberNames: [UUID: String] {
        Dictionary((squad?.members ?? []).map { ($0.id, $0.displayName) }, uniquingKeysWith: { first, _ in first })
    }

    @ObservationIgnored private var toastTask: Task<Void, Never>?

    func showToast(_ text: String) {
        chatToast = text
        toastTask?.cancel()
        toastTask = Task { [weak self] in
            // Long enough to outlast the context menu closing and still be read.
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            guard !Task.isCancelled else { return }
            if self?.chatToast == text { self?.chatToast = "" }
        }
    }

    /// Retry on the history error row.
    func retryChatLoad() async {
        // The mock server comes back on Retry, so the UI test can see both states.
        if let mock = mockChat as? MockChatService, mock.historyDown { mock.historyDown = false }
        await reloadChat()
    }

    /// Reads the open squad's history, reactions, and receipts again.
    func reloadChat() async {
        guard let session = try? requiredSession() else { return }
        await loadChat(session)
    }

    func retry(_ id: UUID) async {
        guard let squad, let entry = log.entries.first(where: { $0.id == id }) else { return }
        let session: AuthSession
        do {
            session = try requiredSession()
        } catch {
            status = (error as? SessionStoreError)?.message ?? "Session restore failed. \(error)"
            return
        }
        log.retry(id: id)
        let message = RemoteMessage(
            id: id,
            squadId: squad.id,
            senderId: entry.senderId,
            body: entry.body,
            sentAt: entry.sentAt,
            replyToId: entry.replyToId,
            kind: entry.kind,
            bumpOfId: entry.bumpOfId,
            attachments: entry.attachments
        )
        // Same id as the first try, so the server's ignore-duplicates keeps one row.
        outbox.add(OutboxItem(message))
        if message.kind == .photo {
            // Same object paths too: photos already stored are skipped, and one the
            // bucket already has counts as stored, so there's still one bubble.
            await deliverPhotos(message, session: session)
        } else {
            await deliver(message, session: session)
        }
    }

    /// Presence strip rows for the home header. Only real signals: voice,
    /// Game on seats, spot seats, check-ins once the server is known to have
    /// them, and the viewer.
    func presenceEntries(now: Date) -> [SquadPresenceEntry] {
        guard let squad else { return [] }
        return SquadPresence.entries(
            members: squad.members,
            ownerId: squad.ownerId,
            viewerId: viewerId ?? profile?.id,
            spot: spot,
            now: now,
            availability: WhosIn.availabilityByMember(checkIns: checkIns, squadId: squad.id, caps: checkInCaps, now: now),
            voiceIds: voiceMemberIds,
            gameOns: liveGameOns(now: now)
        )
    }

    /// Who presence can honestly place in the voice room.
    var voiceMemberIds: Set<UUID> {
        if let live = voicePill.live, live.joined {
            var ids = Set(live.members.compactMap { UUID(uuidString: $0.userId) })
            if let viewer = viewerId ?? profile?.id { ids.insert(viewer) }
            return ids
        }
        if voicePill.joined {
            return Set(mockVoiceIds.compactMap(UUID.init(uuidString:)))
        }
        return []
    }

    /// True while the compact voice bar should sit under the header.
    var showsVoiceBar: Bool { voicePill.isIn }

    /// Rows for the who's-in sheet.
    func whosInEntries(now: Date) -> [WhosInEntry] {
        guard let squad else { return [] }
        return WhosIn.entries(
            members: squad.members,
            squadId: squad.id,
            ownerId: squad.ownerId,
            viewerId: viewerId ?? profile?.id,
            spot: spot,
            checkIns: checkIns,
            caps: checkInCaps,
            steam: steam,
            now: now
        )
    }

    /// Your own check-in as it reads now.
    func myAvailability(now: Date) -> WhosInAvailability {
        guard checkInCaps.table else { return .untracked }
        guard let me = viewerId ?? profile?.id else { return .notCheckedIn }
        return CheckInRules.availability(WhosIn.newest(checkIns, squadId: squad?.id)[me], now: now)
    }

    func openWhosIn() {
        whosInOpen = true
        checkInError = ""
        Task { await loadWhosIn(includeSteam: true) }
    }

    /// Reads capabilities (once), the squad's check-ins, and, when asked, Steam.
    /// A failure keeps earlier rows and says so instead of emptying the sheet.
    func loadWhosIn(includeSteam: Bool = false) async {
        guard let squad, let session = try? requiredSession() else { return }
        let service = checkInService(session)
        await readCheckIns(service, squadId: squad.id)
        // Steam is its own source: it's read even when check-ins aren't on the server.
        if includeSteam {
            steam = await service.steam()
        }
    }

    private func readCheckIns(_ service: CheckInServing, squadId requested: UUID) async {
        whosInLoad = .loading
        do {
            if !checkInCaps.table {
                checkInCaps = try await service.capabilities()
            }
            guard checkInCaps.table else {
                checkIns = []
                whosInLoad = .loaded
                return
            }
            let rows = try await service.checkIns(squadId: requested)
            guard squad?.id == requested else { return }
            checkIns = rows
            whosInLoad = .loaded
            seedCheckInDraft()
        } catch CheckInProblem.unavailable {
            checkInCaps = .unknown
            checkIns = []
            whosInLoad = .loaded
        } catch {
            if RequestNoise.isCancellation(error) { return }
            whosInLoad = WhosInLoad.failure(error)
        }
    }

    /// A realtime check-in delete. Every squad's deletes arrive, so this rereads
    /// only when the delete could be someone this squad shows.
    func checkInRemoved(userId: UUID?) async {
        guard let squad else { return }
        let members = Set(squad.members.map(\.id))
        guard CheckInChange.rereads(afterRemoving: userId, memberIds: members, loaded: checkIns) else { return }
        await loadWhosIn()
    }

    /// Retry from the sheet's error row. The mock server comes back so both states can be seen.
    func retryWhosIn() async {
        mockCheckIns?.recover()
        await loadWhosIn(includeSteam: steam == .notChecked || steam == .failed)
    }

    /// Fills the game and console fields from your saved check-in, once.
    private func seedCheckInDraft() {
        guard checkInGame.isEmpty, checkInPlatform == nil,
              let me = viewerId ?? profile?.id,
              let mine = WhosIn.newest(checkIns, squadId: squad?.id)[me] else { return }
        checkInGame = mine.game ?? ""
        checkInPlatform = mine.platform
    }

    /// Saves your check-in. "On now" gets its 60 minutes from the server clock.
    func checkIn(_ kind: CheckInKind, laterAt: Date? = nil) async {
        guard checkInCaps.table, let squad, let session = try? requiredSession() else { return }
        if kind == .availableLater, laterAt == nil { return }
        checkInBusy = true
        defer { checkInBusy = false }
        let write = CheckInWrite(
            userId: session.userId,
            squadId: squad.id,
            kind: kind,
            untilAt: laterAt,
            game: CheckInRules.normalizedGame(checkInGame),
            platform: checkInPlatform,
            includesDetails: checkInCaps.details
        )
        do {
            if let saved = try await checkInService(session).save(write) {
                checkIns.removeAll { $0.userId == saved.userId }
                checkIns.append(saved)
            } else {
                await loadWhosIn()
            }
            checkInError = ""
            SQHaptics.play(.success)
        } catch let problem as CheckInProblem {
            checkInError = problem.message
            if problem == .unavailable { checkInCaps = .unknown }
        } catch {
            if RequestNoise.isCancellation(error) { return }
            checkInError = CheckInRules.message(for: "")
            report(error)
        }
    }

    /// Removes your check-in, so you read as not checked in.
    func clearCheckIn() async {
        guard checkInCaps.table, let squad, let session = try? requiredSession() else { return }
        checkInBusy = true
        defer { checkInBusy = false }
        do {
            try await checkInService(session).clear(userId: session.userId, squadId: squad.id)
            checkIns.removeAll { $0.userId == session.userId }
            checkInError = ""
        } catch let problem as CheckInProblem {
            checkInError = problem.message
        } catch {
            if RequestNoise.isCancellation(error) { return }
            checkInError = "Couldn't clear your check-in. Try again."
        }
    }

    /// The header's voice pill. Mock backend: joins or leaves the in-memory room
    /// (nothing goes over the network). Live: opens the squad voice sheet.
    func toggleVoice() async {
        if voicePill.live != nil {
            voiceSheetOpen = true
            return
        }
        let user = (viewerId ?? profile?.id)?.uuidString ?? "viewer"
        if voicePill.joined {
            await leaveMockVoice(userId: user)
        } else {
            voicePill.connection = .connecting
            await voiceRoom.join(userId: user)
            try? voiceAudio.activate(speakerOn: voicePill.speakerOn)
        }
        syncMockVoicePill(userId: user)
    }

    private func leaveMockVoice(userId: String) async {
        await voiceRoom.leave(userId: userId)
        voiceAudio.deactivate()
        voicePill.muted = false
    }

    private func syncMockVoicePill(userId: String) {
        mockVoiceIds = voiceRoom.participants.map(\.id)
        voicePill.joined = voiceRoom.participants.contains { $0.id == userId }
        voicePill.count = voiceRoom.participants.count
        voicePill.connection = voiceRoom.connection
        if let index = voiceRoom.participants.firstIndex(where: { $0.id == userId }) {
            voicePill.muted = voiceRoom.participants[index].muted
        }
    }

    // MARK: Squad voice (live and mock bar)

    /// What the voice sheet and the inline bar show.
    var squadVoiceState: SquadVoiceState {
        if let live = voicePill.live { return live }
        guard voicePill.joined else {
            return SquadVoiceState(muted: voicePill.muted, speakerOn: voicePill.speakerOn)
        }
        let you = (viewerId ?? profile?.id)?.uuidString ?? "viewer"
        let members = voiceRoom.participants.map { person in
            SquadVoiceMember(
                id: person.id,
                userId: person.id,
                name: person.id == you ? (profile?.displayName ?? "You") : "Group member",
                muted: person.muted,
                speaking: person.speakingLevel > 0.2 && !person.muted,
                isYou: person.id == you
            )
        }
        return SquadVoiceState(phase: .connected, members: members, muted: voicePill.muted, speakerOn: voicePill.speakerOn)
    }

    /// Occupant names for the compact bar, you first.
    var voiceBarNames: String {
        let names = squadVoiceState.members.map { $0.isYou ? "You" : $0.name }
        return names.joined(separator: ", ")
    }

    /// The squad's room, built on the first live join. Nil on the mock backend:
    /// nothing there may construct the Stream engine.
    private func liveVoiceRoom() -> SquadVoiceSession? {
        guard backendMode == .live else { return nil }
        if let squadVoice { return squadVoice }
        let tokens = SupabaseSquadVoiceTokens(
            config: config,
            currentToken: { [weak self] in await self?.voiceAccessToken() },
            refresher: tokenRefresher
        )
        Self.voiceEnginesBuilt += 1
        let room = SquadVoiceSession(tokens: tokens, engine: Self.makeVoiceEngine(tokens), audio: voiceAudio)
        room.onChange = { [weak self] state in
            Task { @MainActor in self?.voicePill.live = state }
        }
        squadVoice = room
        return room
    }

    /// The signed-in session's token, read on the main actor for each voice request.
    private func voiceAccessToken() -> String? {
        (try? requiredSession())?.accessToken
    }

    func joinSquadVoice() async {
        if voicePill.live == nil {
            if !voicePill.joined { await toggleVoice() }
            return
        }
        guard let squad, let room = liveVoiceRoom() else { return }
        await room.join(squadId: squad.id, name: profile?.displayName ?? "You")
        voicePill.live = room.state
    }

    func leaveSquadVoice() async {
        if voicePill.live == nil {
            if voicePill.joined { await toggleVoice() }
            voiceSheetOpen = false
            return
        }
        guard let room = squadVoice else { return }
        await room.leave()
        voicePill.live = room.state
    }

    func toggleSquadVoiceMute() async {
        if voicePill.live == nil {
            guard voicePill.joined else {
                voicePill.muted.toggle()
                return
            }
            let user = (viewerId ?? profile?.id)?.uuidString ?? "viewer"
            let next = !voicePill.muted
            await voiceRoom.mute(userId: user, muted: next)
            voicePill.muted = next
            return
        }
        guard let room = squadVoice else { return }
        await room.toggleMute()
        voicePill.live = room.state
    }

    func toggleSquadVoiceSpeaker() {
        if voicePill.live == nil {
            let next = !voicePill.speakerOn
            if voicePill.joined {
                do {
                    try voiceAudio.setSpeaker(next)
                    voicePill.speakerOn = next
                } catch {}
            } else {
                voicePill.speakerOn = next
            }
            return
        }
        guard let room = squadVoice else { return }
        room.toggleSpeaker()
        voicePill.live = room.state
    }

    func openVoiceSheet() {
        voiceSheetOpen = true
    }

    func signOut() async {
        if voicePill.live != nil {
            await leaveSquadVoice()
            squadVoice = nil
            voiceSheetOpen = false
            voicePill.live = SquadVoiceState()
        } else if voicePill.joined {
            await toggleVoice()
        }
        voiceAudio.deactivate()
        // Unsent messages belong to this account; the next person doesn't get them.
        if let user = viewerId ?? profile?.id { outbox.clear(userId: user) }
        olderPaging = ChatOlderPaging()
        olderPagesLoaded = 0
        olderPagedThisSquad = false
        olderHoldAnchor = nil
        pendingOpen.clear()
        closeSideThread()
        closeSideThreadList()
        sideThreadList = SideThreadListState()
        FunctionPresence.shared.reset()
        gamesEditor = ProfileGamesEditor()
        typingStopped()
        typingChannelChanged(false)
        mockTyping?.stop()
        mockTyping = nil
        realtime?.stop()
        realtime = nil
        poll?.cancel()
        poll = nil
        do {
            if case .unregister(let token) = PushCoordinator.shared.signOutAction(),
               let session = try? requiredSession() {
                do {
                    try await squadService(session).unregisterPushToken(token)
                } catch {
                    PushCoordinator.shared.noteStoreFailure(PushStoreFailure.reason(error))
                }
            }
            try await auth.signOut()
            status = ""
        } catch {
            status = (error as? SessionStoreError)?.message ?? "Sign out failed. \(error)"
        }
        profile = nil
        squad = nil
        squadName = ""
        squadNameError = ""
        log = ChatLog()
        code = ""
        signInError = ""
        resentNote = ""
        resend = ResendClock(cooldown: resend.cooldown)
        profileLoad = .idle
        profileError = ""
        showProfileErrors = false
        gamesHome = nil
        playSessions = []
        playLoad = .idle
        playSquad = nil
        playErrors = [:]
        playNote = ""
        playSheetOpen = false
        if marks != nil { profileConfirmed = true }
        phase = .email
        settlePush(signedIn: false)
    }

    /// `-debug-expire-token` rewrites the stored access token's `exp` into the past so a launch exercises refresh.
    private func expireStoredTokenIfRequested() {
        #if DEBUG
        guard ProcessInfo.processInfo.arguments.contains("-debug-expire-token") else { return }
        guard var session = try? sessionStore.load() else { return }
        session.accessToken = AccessTokenClock.replacingExpiry(
            session.accessToken,
            exp: Date().addingTimeInterval(-120)
        )
        try? sessionStore.save(session)
        SquadLog.http.notice("auth -debug-expire-token marked the stored access token expired")
        #endif
    }

    private func requiredSession() throws -> AuthSession {
        guard let session = try auth.restore() else { throw BackendFailure.notSignedIn }
        return session
    }

    /// Sends still waiting on the server. A load or poll must not mark these failed.
    @ObservationIgnored private var inFlightSends: Set<UUID> = []

    private func deliver(_ message: RemoteMessage, session: AuthSession) async {
        inFlightSends.insert(message.id)
        defer { inFlightSends.remove(message.id) }
        let chat = chatService(session)
        var error: Error?
        var receipt: SendReceipt?
        do {
            receipt = try await chat.send(message)
        } catch let first {
            if RequestNoise.isCancellation(first) {
                do { receipt = try await chat.send(message) } catch let second { error = second }
            } else {
                error = first
            }
        }
        switch OutboundSend.result(receipt: receipt, error: error) {
        case .sent:
            log.markSent(id: message.id)
            if message.kind == .bump { SQHaptics.play(chat: ChatFeedback.haptic(for: .bumpSent)) }
            outbox.remove(id: message.id, squadId: message.squadId, userId: message.senderId)
            photoUploads[message.id] = nil
            recoverAfterSend()
        case .staySending:
            break
        case .failed:
            if message.kind == .photo, let error, let refusal = ChatPhotoRefusal.from(error) {
                switch refusal {
                case .unavailable:
                    photosUnavailable(message)
                    return
                case .uploadMissing:
                    // The server didn't find the files: Retry uploads them all again.
                    photoUploads[message.id]?.stored = []
                case .shape:
                    break
                }
            }
            if message.kind == .photo { photoUploads[message.id]?.phase = .failed }
            if message.kind == .bump, let error, let refusal = ChatBump.refusal(error) {
                // The server said no to this bump: nothing to retry. Take the card
                // back out and say why, rather than leave a card nobody else sees.
                log.remove(id: message.id)
                outbox.remove(id: message.id, squadId: message.squadId, userId: message.senderId)
                if refusal == .unavailable { chatCaps.bumps = false }
                if followSend == message.id { followSend = nil }
                SQHaptics.play(chat: ChatFeedback.haptic(for: .bumpRefused))
                showToast(refusal.text)
                return
            }
            log.markFailed(id: message.id)
            SQHaptics.play(chat: ChatFeedback.haptic(for: .sendFailed))
            if let error {
                report(error)
                sendFailureStatus = status
            }
        }
    }

    /// A delivered message clears "Reconnecting…" and the failed-send line it replaced.
    func recoverAfterSend() {
        status = SendRecovery.status(afterSuccess: status, sendFailure: sendFailureStatus)
        sendFailureStatus = nil
        connectionProven()
    }

    /// Any round-trip that worked: clears "Reconnecting…" wherever it is shown.
    func connectionProven() {
        quietly(\.reconnecting, false)
        if simulatesLink { quietly(\.link, SimulatedLink.afterProof(link)) }
        quietly(\.status, ConnectionRecovery.status(afterProof: status))
        quietly(\.presenceNote, ConnectionRecovery.resumeNote(afterProof: presenceNote))
    }

    /// Writes only a changed value. The poll fallback (every 3 s, and always on the
    /// mock backend) re-sets the same chat, spot and status values each time; an
    /// @Observable write tells every view that read the property to redraw even
    /// when the value is equal, so each poll used to redraw the whole thread.
    private func quietly<Value: Equatable>(_ path: ReferenceWritableKeyPath<LiveSessionModel, Value>, _ value: Value) {
        if self[keyPath: path] != value { self[keyPath: path] = value }
    }

    func becameActive() async {
        resumedAt = Date()
        liveSpotService = nil
        liveSpotToken = nil
        guard usesLiveSocket else {
            // Mock has no socket: a trip to the background still needs a history
            // catch-up, or messages that arrived while away stay missing.
            await reloadChat()
            return
        }
        poll?.cancel()
        poll = nil
        expireStoredTokenIfRequested()
        do {
            guard let session = try await auth.prepareSession(now: Date()) else { return }
            phase = .ready
            email = session.email
            viewerId = session.userId
            presenceNote = SessionFailurePolicy.reconnecting
            await refresh(session)
            if squad != nil { startLive(session) }
            if !reconnecting {
                presenceNote = "Back online"
                try? await Task.sleep(nanoseconds: 1_600_000_000)
                if presenceNote == "Back online" { presenceNote = "" }
            }
        } catch {
            handleSessionError(error)
        }
    }

    private func refresh(_ session: AuthSession) async {
        busy = true
        defer { busy = false }
        do {
            let profiles = profileService(session)
            let loaded = try await profiles.loadOrCreate(userId: session.userId, email: session.email)
            profile = loaded
            displayName = loaded.displayName
            defaultGame = loaded.defaultGame
            let squads = squadService(session)
            squad = try await squads.currentSquad(userId: session.userId)
            connectionProven()
            if let marks {
                // Someone already in a squad never sees the profile step.
                if squad != nil { marks.confirmProfile(session.userId) }
                profileConfirmed = squad != nil || marks.profileConfirmed(session.userId)
            }
            if !profileConfirmed && squad == nil { await loadOnboardingProfile() }
            await loadChat(session)
            // Spot calls and the check-in board are off the screen: Game on replaced them.
            await loadGameOns(session)
            await loadPlaySessions(session)
            if squad != nil, !avatarReady { await loadAvatar() }
            settlePush(signedIn: true)
            await usePendingInvite()
        } catch {
            handleSessionError(error)
        }
    }

    func settlePush(signedIn: Bool) {
        PushCoordinator.shared.settle(
            signedIn: signedIn,
            squadId: squad?.id,
            membershipKnown: signedIn
        )
        if let message = PushCoordinator.shared.focusMessage {
            requestOpen(messageId: message)
        }
        let landed = PushCoordinator.shared.coverSerial != lastPushCover
        lastPushCover = PushCoordinator.shared.coverSerial
        if let thread = PushCoordinator.shared.takeThreadOpen() {
            // A push goes straight to its thread; closing it returns to the chat, not the list.
            closeSideThreadList()
            openSideThread(thread.thread, reply: thread.reply)
        } else if landed, sideThread != nil || sideThreadsOpen {
            // A squad-chat tap (or "not in that squad") landed: the chat has to show.
            closeSideThread()
            closeSideThreadList()
        }
        guard signedIn else { return }
        PushCoordinator.shared.askIfReady(signedIn: true, hasSquad: squad != nil)
        registerForPushTokensIfAllowed()
    }

    /// Every signed-in launch and foreground. Permission was already decided; this only refreshes the token.
    func registerForPushTokensIfAllowed() {
        if let seen = PushCoordinator.shared.seenToken,
           PushCoordinator.shared.plan(seen) != .none {
            let token = seen
            Task { await syncPushToken(token) }
        }
        UNUserNotificationCenter.current().getNotificationSettings { settings in
            let state = PushAuthState(status: settings.authorizationStatus)
            DispatchQueue.main.async {
                PushCoordinator.shared.performRegistration(status: state) {
                    UIApplication.shared.registerForRemoteNotifications()
                }
            }
        }
    }

    func syncPushToken(_ token: String) async {
        guard let session = try? requiredSession() else {
            PushCoordinator.shared.noteSeen(token)
            PushCoordinator.shared.noteStoreFailure(PushStoreFailure.signedOut)
            return
        }
        await PushTokenSync.apply(token: token, service: squadService(session), coordinator: .shared)
    }

    func settleIncomingPush() async {
        guard let session = try? requiredSession() else {
            settlePush(signedIn: false)
            return
        }
        if busy { return }
        await refresh(session)
    }

    // MARK: Older history, unsent messages, pushed messages

    /// The top-of-thread row came into view: add one older page and keep the place.
    func loadOlder() async {
        _ = try? await fetchOlderPage(waitForRunning: false)
    }

    /// `-mock-older-delay <seconds>` (Debug only).
    private static func debugOlderDelay() -> TimeInterval? {
        #if DEBUG
        let arguments = ProcessInfo.processInfo.arguments
        guard let index = arguments.firstIndex(of: "-mock-older-delay"),
              arguments.index(after: index) < arguments.endIndex,
              let seconds = TimeInterval(arguments[arguments.index(after: index)]),
              seconds > 0 else { return nil }
        return seconds
        #else
        return nil
        #endif
    }

    #if DEBUG
    /// UI tests: older pages are held until released (`-mock-older-gate`, mock only).
    var debugOlderGate: Bool { mockChatService?.olderGated ?? false }

    /// UI tests: let one held older page through.
    func debugReleaseOlderPage() { mockChatService?.releaseOlder() }
    #endif

    /// Tests: the mock chat server, to slow or fail its reads.
    var mockChatService: MockChatService? {
        if let mock = mockChat as? MockChatService { return mock }
        if let pipe = mockChat as? MockClientChat { return pipe.server }
        return nil
    }

    /// Retry on the older-page error row.
    func retryOlder() async {
        // The mock server comes back on Retry, so the UI test can see both states.
        if let mock = mockChat as? MockChatService, mock.olderDown { mock.olderDown = false }
        await loadOlder()
    }

    /// One older page, merged by id. Returns false once the start of the chat is
    /// reached. Throws when the read fails (the row then offers Retry).
    private func fetchOlderPage(waitForRunning: Bool = true) async throws -> Bool {
        guard let squad, let session = try? requiredSession() else { return false }
        // The row asking twice while a page runs is one page, not two.
        if !waitForRunning, olderPaging.state == .loading { return true }
        // Opening a pushed message waits for a page the row started, rather than skip.
        var waits = 0
        while olderPaging.state == .loading, waits < 200 {
            try await Task.sleep(nanoseconds: 50_000_000)
            waits += 1
        }
        guard let cursor = ChatOlderPaging.cursor(log) else {
            olderPaging.finish(rowCount: 0)
            return false
        }
        guard olderPaging.begin() else { return olderPaging.state != .reachedStart }
        let requested = squad.id
        do {
            let rows = try await chatService(session).older(squadId: requested, before: cursor, limit: ChatOlderPaging.pageSize)
            guard HistoryMerge.accepts(requestSquad: requested, loadedSquad: loadedSquad) else { return false }
            // Hold the reader's place: record it right before the rows go in (only
            // when something new is going in, so the hold always sees the growth).
            let known = Set(log.entries.map(\.id))
            if rows.contains(where: { !known.contains($0.id) }) {
                let restore = scrollHold.prepareForPrepend(oldest: cursor.id, generation: olderPagesLoaded + 1)
                olderHoldAnchor = restore?.id ?? cursor.id
                olderRestore = restore
            } else {
                olderRestore = nil
            }
            log.ingest(rows.map { $0.entry() })
            if olderRestore != nil { olderRestoreSerial += 1 }
            olderPagedThisSquad = true
            olderPagesLoaded += 1
            olderPaging.finish(rowCount: rows.count)
            return olderPaging.state != .reachedStart
        } catch {
            if RequestNoise.isCancellation(error) {
                olderPaging.reset()
            } else {
                olderPaging.fail()
            }
            throw error
        }
    }

    /// Unsent messages from before a relaunch go back in the thread as failed, with
    /// their original ids. Any the server already has leave the outbox.
    private func restoreOutbox(squadId: UUID, userId: UUID) {
        let items = outbox.load(squadId: squadId, userId: userId)
        var restored = log
        let delivered = ChatOutboxResume.settle(items: items, log: &restored, inFlight: inFlightSends)
        log = restored
        for id in delivered { outbox.remove(id: id, squadId: squadId, userId: userId) }
    }

    /// A push asked to open `messageId`. It opens once the chat's first load has
    /// finished: now if it already has, otherwise from the end of that load.
    func requestOpen(messageId: UUID) {
        let ready = pendingOpen.chatReady
        chatOpenLog.info("target set \(messageId.uuidString, privacy: .public) chatReady=\(ready, privacy: .public)")
        if let id = pendingOpen.request(messageId) {
            openTask = Task { await openMessage(id, highlight: true) }
        }
    }

    /// The open started by `requestOpen` (tests await it).
    @ObservationIgnored private(set) var openTask: Task<Void, Never>?

    /// The chat's load finished: open a held target, if any.
    private func chatLoadFinished() async {
        let held = pendingOpen.target
        chatOpenLog.info("chat load done, held=\(held?.uuidString ?? "none", privacy: .public)")
        if let id = pendingOpen.chatLoaded() {
            await openMessage(id, highlight: true)
        }
    }

    /// Opens a message: scrolls to it when it's loaded, catches up when it's newer
    /// than the loaded chat (a warm tap usually beats the socket), pages back for
    /// it (up to `ChatReveal.maxPages`) when it's older, and says so when it can't.
    private func openMessage(_ id: UUID, highlight marks: Bool = false) async {
        guard let squad, let session = try? requiredSession() else {
            chatOpenLog.error("open \(id.uuidString, privacy: .public): no squad or session")
            return
        }
        let chat = chatService(session)
        let squadId = squad.id
        var pages = 0
        let located = RevealedRow()
        let outcome = await ChatReveal.run(
            loaded: { [self] in log.entries.contains { $0.id == id } },
            locate: { [self] in
                located.row = try await chat.message(squadId: squadId, id: id)
                let onServer = log.ordered.filter { $0.delivery == .sent }
                let place = ChatReveal.placement(
                    sentAt: located.row?.sentAt,
                    oldestLoaded: onServer.first?.sentAt,
                    newestLoaded: onServer.last?.sentAt
                )
                chatOpenLog.info("lookup \(id.uuidString, privacy: .public): \(String(describing: place), privacy: .public)")
                return place
            },
            catchUpNewer: { [self] in
                let newest = log.ordered.last { $0.delivery == .sent }?.sentAt ?? .distantPast
                let rows = try await chat.newer(squadId: squadId, after: newest)
                guard HistoryMerge.accepts(requestSquad: squadId, loadedSquad: loadedSquad) else { return }
                chatOpenLog.info("caught up \(rows.count, privacy: .public) newer for \(id.uuidString, privacy: .public)")
                log.ingest(rows.map { $0.entry() })
            },
            insert: { [self] in
                guard let row = located.row, HistoryMerge.accepts(requestSquad: squadId, loadedSquad: loadedSquad) else { return }
                log.ingest([row.entry()])
            },
            loadOlderPage: { [self] in
                pages += 1
                let more = try await fetchOlderPage()
                let count = log.entries.count
                chatOpenLog.info("page fetch \(pages, privacy: .public): \(count, privacy: .public) loaded, more=\(more, privacy: .public)")
                return more
            }
        )
        switch outcome {
        case .found:
            chatOpenLog.info("found \(id.uuidString, privacy: .public) after \(pages, privacy: .public) pages")
            scrollHold.endHold()
            followSend = id
            if marks { highlight(id) }
        case .notInChat, .tooFarBack, .failed:
            chatOpenLog.info("not found \(id.uuidString, privacy: .public): \(String(describing: outcome), privacy: .public)")
            // "Opened this chat." would contradict the line that says why it didn't.
            PushCoordinator.shared.dismissOpenedToast()
            if let text = ChatReveal.text(outcome) { showToast(text) }
        }
    }

    /// The row `ChatReveal.run` located, shared by its `locate` and `insert` steps.
    private final class RevealedRow {
        var row: RemoteMessage?
    }

    /// Tests: open a message directly, as if the chat were ready.
    func reveal(messageId: UUID) async {
        await openMessage(messageId)
    }

    /// You're at the bottom: your read cursor moves to the newest loaded message.
    /// Not before this squad's first load has settled the unread divider (see
    /// `ReadAdvance.cursor`), so a catch-up racing the load can't erase it.
    func catchUp(pinned: Bool) async {
        guard let squad, loadedSquad == squad.id, let session = try? requiredSession() else { return }
        guard let seenAt = ReadAdvance.cursor(
            pinned: pinned,
            unreadSettled: unreadMarker.settled,
            newestLoaded: log.ordered.last?.sentAt,
            current: log.lastReadAt
        ) else { return }
        do {
            try await chatService(session).markRead(
                squadId: squad.id,
                userId: session.userId,
                at: seenAt,
                messageId: log.ordered.last?.id
            )
            log.markRead(at: seenAt)
        } catch {
            return
        }
    }

    private func loadChat(_ session: AuthSession) async {
        guard let squad else { return }
        let requested = squad.id
        if loadedSquad != requested {
            log = ChatLog()
            reads = []
            board = ReactionBoard()
            unreadMarker.reset()
            replyingTo = nil
            chatCaps = .unknown
            unsendTarget = nil
            unsending = []
            typingBoard.reset()
            typingExpiry?.cancel()
            photoDrafts = []
            photoUploads = [:]
            photoLoads = [:]
            photoViewer = nil
            loadedSquad = requested
            olderPaging = ChatOlderPaging()
            olderPagesLoaded = 0
            olderPagedThisSquad = false
            olderHoldAnchor = nil
            scrollHold.reset()
            pendingOpen.chatReset()
        }
        chatLoad = .loading
        do {
            let chat = chatService(session)
            let photosColumn = await chat.photosAvailable()
            // Both halves, or Add photos stays hidden: 0035's column and 0034's bucket.
            let photosBucket = photosColumn ? await mediaService(session).available(squadId: requested) : false
            chatCaps = ChatCapabilities(
                replies: await chat.repliesAvailable(),
                bumps: await chat.bumpsAvailable(),
                photos: photosColumn && photosBucket,
                unsend: await chat.unsendAvailable()
            )
            if !chatCaps.photos { photoDrafts = [] }
            // The cursor is read first, so nothing marks the chat read between the
            // history landing and the unread divider settling.
            let cursor = try? await chat.ownReadAt(squadId: requested, userId: session.userId)
            let rows = try await chat.history(squadId: requested)
            guard HistoryMerge.accepts(requestSquad: requested, loadedSquad: loadedSquad) else { return }
            var merged = log
            try await ChatHistoryCatchUp.apply(log: &merged, history: rows) { after in
                try await chat.newer(squadId: requested, after: after)
            }
            log = merged
            settleUnsent(rows.filter { $0.deletedAt != nil }.map(\.id))
            if !olderPagedThisSquad {
                olderPaging.settleFirstRead(rowCount: rows.count, limit: SupabaseChatService.historyLimit)
            }
            restoreOutbox(squadId: requested, userId: session.userId)
            chatLoad = .loaded
            if let cursor { log.markRead(at: cursor) }
            unreadMarker.settle(log: log, viewerId: session.userId)
            guard HistoryMerge.accepts(requestSquad: requested, loadedSquad: loadedSquad) else { return }
            if let marks = try? await chat.reactions(squadId: squad.id) {
                board.replace(with: marks)
            }
            if let remoteReads = try? await chat.reads(squadId: squad.id) {
                reads = remoteReads
            }
            await chatLoadFinished()
        } catch {
            if !RequestNoise.isCancellation(error) {
                chatLoad = ChatHistoryState.failure(error)
            }
            handleSessionError(error)
        }
    }

    var usesLiveSocket: Bool { mockChat == nil }

    /// DEBUG `-SQ8NetworkFault`: the mock chat shows the connection banner and the
    /// network toggle. Always false in Release.
    var networkFaultArmed: Bool {
        #if DEBUG
        return NetworkFault.shared.armed
        #else
        return false
        #endif
    }

    /// Mock chat with the DEBUG switch armed: the link is simulated (SimulatedLink).
    private var simulatesLink: Bool { !usesLiveSocket && networkFaultArmed }

    private var networkFaultIsOffline: Bool {
        #if DEBUG
        return NetworkFault.shared.isOffline
        #else
        return false
        #endif
    }

    #if DEBUG
    var networkFaultOffline = NetworkFault.shared.isOffline

    func toggleNetworkFault() {
        networkFaultOffline.toggle()
        NetworkFault.shared.setOffline(networkFaultOffline)
        if simulatesLink { link = SimulatedLink.faultChanged(offline: networkFaultOffline, current: link) }
    }
    #endif
    var showsLiveGaps: Bool { mockSpots == nil }

    private var usesSocket: Bool { usesLiveSocket }

    private func startLive(_ session: AuthSession) {
        realtime?.stop()
        realtime = nil
        poll?.cancel()
        guard let squad else { return }
        guard usesSocket else {
            link = simulatesLink ? SimulatedLink.start(offline: networkFaultIsOffline) : .down
            beginPoll(session)
            startMockTyping()
            scheduleDebugRemoteUnsend()
            scheduleDebugRemoteBump()
            return
        }
        let client = RealtimeClient()
        // The squad's private typing channel rides the same socket (0037).
        client.typingEnabled = true
        client.onEvent = { [weak self] event in
            Task { await self?.handle(event, session: session) }
        }
        realtime = client
        client.start(config: config, accessToken: session.accessToken, squadId: squad.id)
    }

    private func handle(_ event: RealtimeClient.Event, session: AuthSession) async {
        switch event {
        case .phase(let next):
            let opened = next == .connected && link != .connected
            link = next
            if next == .connected { connectionProven() }
            if next.polls {
                beginPoll(session)
                await loadChat(session)
            } else {
                poll?.cancel()
                poll = nil
            }
            if opened { await loadChat(session) }
        case .message(let message):
            guard message.squadId == squad?.id else { return }
            let entry = message.entry()
            noteBumpArrivals([entry], known: Set(log.entries.map(\.id)), chatWasLoaded: chatLoad == .loaded)
            log.ingest([entry])
            // An UPDATE that unsent it (0036) arrives here too; it never pushes.
            if message.deletedAt != nil {
                settleUnsent([message.id])
            } else {
                typingSettled(by: [entry])
            }
        case .typing(let user, let typing):
            typingReceived(userId: user, typing: typing)
        case .typingChannel(let available):
            typingChannelChanged(available)
        case .messageRemoved(let id):
            log.remove(id: id)
        case .roster:
            squad = try? await squadService(session).currentSquad(userId: session.userId)
        case .reaction(let mark, let removed):
            if removed { board.remove(mark) } else { board.add(mark) }
        case .spots:
            await loadGameOns(session)
        case .sessions:
            await loadPlaySessions(session)
        case .checkIns:
            await loadWhosIn()
        case .checkInRemoved(let user):
            await checkInRemoved(userId: user)
        case .read(let read):
            var book = ReceiptBook(reads: reads)
            book.apply(read)
            reads = book.reads
        }
    }

    private func scheduleExpiryRead(_ session: AuthSession) {
        expiryRead?.cancel()
        expiryRead = nil
        guard let spot, spot.status == .open, spot.closedAt == nil, spot.lockedAt == nil else { return }
        guard let delay = SpotExpiryRead.delay(joinUntil: spot.joinUntil, now: Date()) else { return }
        let nanos = UInt64(delay * 1_000_000_000)
        expiryRead = Task { [weak self] in
            try? await Task.sleep(nanoseconds: nanos)
            guard !Task.isCancelled else { return }
            await self?.loadSpot(session)
        }
    }

    private func beginPoll(_ session: AuthSession) {
        poll?.cancel()
        poll = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 3_000_000_000)
                await self?.pollOnce(session)
            }
        }
    }

    /// One poll now, as the 3 s timer would. Tests drive it instead of waiting.
    func pollNow() async {
        guard let session = try? requiredSession() else { return }
        await pollOnce(session)
    }

    private func pollOnce(_ session: AuthSession) async {
        guard let squad, HistoryMerge.accepts(requestSquad: squad.id, loadedSquad: loadedSquad) else { return }
        let requested = squad.id
        do {
            let rows = try await chatService(session).history(squadId: requested)
            guard HistoryMerge.accepts(requestSquad: requested, loadedSquad: loadedSquad) else { return }
            var merged = log
            try await ChatHistoryCatchUp.apply(log: &merged, history: rows) { after in
                try await self.chatService(session).newer(squadId: requested, after: after)
            }
            let entries = rows.map { $0.entry() }
            #if DEBUG
            let changed = merged != log
            #endif
            noteBumpArrivals(entries, known: Set(log.entries.map(\.id)), chatWasLoaded: chatLoad == .loaded)
            let newlyUnsent = rows.filter { row in
                row.deletedAt != nil && log.entries.contains { $0.id == row.id && !$0.isUnsent }
            }.map(\.id)
            quietly(\.log, merged)
            if !newlyUnsent.isEmpty { settleUnsent(newlyUnsent) }
            if !typingBoard.seen.isEmpty {
                let recent = Date().addingTimeInterval(-TypingBoard.expiry)
                typingSettled(by: entries.filter { $0.sentAt > recent && !$0.isUnsent }, afterSignalOnly: true)
            }
            quietly(\.chatLoad, .loaded)
            if let marks = try? await chatService(session).reactions(squadId: requested) {
                var next = board
                next.replace(with: marks)
                quietly(\.board, next)
            }
            if let remoteReads = try? await chatService(session).reads(squadId: requested) {
                quietly(\.reads, remoteReads)
            }
            connectionProven()
            await loadGameOns(session)
            await loadPlaySessions(session)
            polls += 1
            #if DEBUG
            pollTrace.debug("poll \(self.polls, privacy: .public) rows=\(rows.count, privacy: .public) thread=\(changed ? "changed" : "same", privacy: .public)")
            #endif
            // Without the socket, check-ins only refresh while someone is looking at them.
            if whosInOpen { await loadWhosIn() }
        } catch {
            if RequestNoise.isCancellation(error) { return }
            report(error)
            if let failure = error as? BackendFailure, case .notSetUp(.messages) = failure { poll?.cancel() }
        }
    }

    private func run(_ work: () async throws -> Void) async {
        busy = true
        defer {
            busy = false
            settlePush(signedIn: (try? requiredSession()) != nil)
        }
        do {
            try await work()
        } catch {
            report(error)
        }
    }

    private func profileService(_ session: AuthSession) -> ProfileService {
        mockProfiles ?? SupabaseProfileService(config: config, accessToken: session.accessToken, refresher: tokenRefresher)
    }

    private func squadService(_ session: AuthSession) -> SquadService {
        mockSquads ?? SupabaseSquadService(config: config, accessToken: session.accessToken, refresher: tokenRefresher)
    }

    private func checkInService(_ session: AuthSession) -> CheckInServing {
        mockCheckIns ?? SupabaseCheckInService(
            config: config,
            accessToken: session.accessToken,
            refresher: tokenRefresher,
            knownDetails: checkInCaps.table ? checkInCaps.details : nil
        )
    }

    private func chatService(_ session: AuthSession) -> ChatService {
        mockChat ?? SupabaseChatService(
            config: config,
            accessToken: session.accessToken,
            refresher: tokenRefresher,
            knownReplies: chatCaps.replies ? true : nil,
            knownBumps: chatCaps.bumps ? true : nil,
            knownPhotos: chatCaps.photos ? true : nil,
            knownUnsend: chatCaps.unsend ? true : nil
        )
    }

    /// One live photo service per access token, so its signed URLs are reused.
    private func mediaService(_ session: AuthSession) -> ChatMediaServing {
        if let mockClientMedia { return mockClientMedia }
        if let mockMedia { return mockMedia }
        if let liveMedia, liveMedia.token == session.accessToken { return liveMedia.service }
        let made = SupabaseChatMediaService(
            config: config,
            accessToken: session.accessToken,
            refresher: tokenRefresher,
            cache: mediaCache
        )
        liveMedia = (session.accessToken, made)
        return made
    }

    private var tokenRefresher: TokenRefreshing? { auth as? TokenRefreshing }

    private func sideThreadService(_ session: AuthSession) -> SideThreadServing {
        mockSideThreads ?? SupabaseSideThreadService(
            config: config,
            accessToken: session.accessToken,
            refresher: tokenRefresher
        )
    }

    // MARK: Side threads (opened from a reply's push)

    /// Opens a side thread over the chat and loads it, with `reply` scrolled to.
    func openSideThread(_ thread: UUID, reply: UUID?) {
        sideThreadLoad?.cancel()
        sideThread = SideThreadPanel(threadId: thread, focus: reply)
        PushCoordinator.shared.viewingThread = thread
        sideThreadLoad = Task { [weak self] in await self?.loadSideThread() }
    }

    func closeSideThread() {
        let wasOpen = sideThread != nil
        sideThreadLoad?.cancel()
        sideThreadLoad = nil
        sideThread = nil
        PushCoordinator.shared.viewingThread = nil
        // Back on the list: it picks up what was just said.
        if wasOpen && sideThreadsOpen { reloadSideThreads() }
    }

    // MARK: Side-thread list and new thread

    func openSideThreadList() {
        guard squad != nil else { return }
        sideThreadsOpen = true
        sideThreadDraft = nil
        reloadSideThreads(showLoading: sideThreadList.load != .ready)
    }

    func closeSideThreadList() {
        sideThreadsGeneration += 1
        sideThreadsLoad?.cancel()
        sideThreadsLoad = nil
        sideThreadsOpen = false
        sideThreadDraft = nil
    }

    private func reloadSideThreads(showLoading: Bool = false) {
        sideThreadsLoad?.cancel()
        let generation = sideThreadsGeneration
        sideThreadsLoad = Task { [weak self] in await self?.loadSideThreads(showLoading: showLoading, generation: generation) }
    }

    /// The signed-in person's side threads for this squad, newest activity first. RLS
    /// is the filter: a thread you aren't in never comes back.
    func loadSideThreads(showLoading: Bool = true, generation: Int? = nil) async {
        let generation = generation ?? sideThreadsGeneration
        // A read the list (or sign-out) has given up on writes nothing.
        let current = { !Task.isCancelled && generation == self.sideThreadsGeneration }
        guard current() else { return }
        guard let squad, let session = try? requiredSession() else {
            sideThreadList.load = .failed
            return
        }
        let squadId = squad.id
        // A refresh keeps the rows on screen; only the first read shows "Loading".
        if showLoading || sideThreadList.load == .idle { sideThreadList.load = .loading }
        let service = sideThreadService(session)
        do {
            let threads = try await service.threads(squadId: squadId)
            let ids = threads.map(\.id)
            let memberships = try await service.memberships(threadIds: ids)
            let last = try await service.lastMessages(threadIds: ids)
            guard current(), self.squad?.id == squadId else { return }
            sideThreadList.rows = SideThreadList.rows(threads: threads, memberships: memberships, last: last, squadId: squadId)
            sideThreadList.load = .ready
        } catch {
            if RequestNoise.isCancellation(error) || !current() { return }
            sideThreadLog.info("side thread list failed: \(String(describing: error), privacy: .public)")
            // A failed refresh over rows already shown keeps them rather than blanking the list.
            if sideThreadList.rows.isEmpty || showLoading { sideThreadList.load = .failed }
        }
    }

    func openThreadFromList(_ id: UUID) {
        openSideThread(id, reply: nil)
    }

    /// People you can put in a side thread: the squad except you, by name.
    var sideThreadCandidates: [SquadMemberRecord] {
        let me = profile?.id ?? viewerId
        return (squad?.members ?? []).filter { $0.id != me }.sorted {
            $0.displayName.localizedCaseInsensitiveCompare($1.displayName) == .orderedAscending
        }
    }

    func beginNewSideThread() {
        sideThreadDraft = SideThreadDraft()
    }

    func cancelNewSideThread() {
        sideThreadDraft = nil
    }

    func toggleSideThreadMember(_ id: UUID) {
        sideThreadDraft?.toggle(id)
    }

    /// Opens the DM you already have with that person, or makes the thread and opens it.
    func createSideThread() async {
        guard let draft = sideThreadDraft, let squad, let session = try? requiredSession() else { return }
        let me = session.userId
        if draft.isDirect, let other = draft.selected.first,
           let existing = SideThreadList.directThread(in: sideThreadList.rows, between: me, and: other) {
            sideThreadDraft = nil
            openSideThread(existing.id, reply: nil)
            return
        }
        guard let thread = draft.newThread(squadId: squad.id, creator: me, names: memberNames) else { return }
        sideThreadDraft?.creating = true
        sideThreadDraft?.error = ""
        do {
            try await sideThreadService(session).create(thread)
            sideThreadDraft = nil
            openSideThread(thread.id, reply: nil)
        } catch {
            if RequestNoise.isCancellation(error) {
                sideThreadDraft?.creating = false
                return
            }
            sideThreadLog.info("side thread create failed: \(String(describing: error), privacy: .public)")
            sideThreadDraft?.creating = false
            sideThreadDraft?.error = SideThreadCopy.createFailed
        }
    }

    /// Thread, members, the newest page, and the tapped reply if it's older than that page.
    func loadSideThread() async {
        guard let panel = sideThread else { return }
        let id = panel.threadId
        guard let session = try? requiredSession() else {
            sideThread?.load = .failed
            return
        }
        let service = sideThreadService(session)
        sideThread?.load = .loading
        do {
            // A thread from another squad (or one this person can't see) is "not available".
            guard let info = try await service.thread(id: id), info.squadId == squad?.id else {
                guard sideThread?.threadId == id else { return }
                sideThread?.load = .notFound
                return
            }
            let members = try await service.members(threadId: id)
            let rows = try await service.messages(threadId: id, limit: SideThreadPanel.pageSize)
            var tapped: SideThreadMessage?
            if let focus = panel.focus, !rows.contains(where: { $0.id == focus }) {
                tapped = try await service.message(threadId: id, id: focus)
            }
            guard sideThread?.threadId == id else { return }
            sideThread?.info = info
            sideThread?.memberIds = members
            sideThread?.merge(rows)
            if let tapped { sideThread?.merge([tapped]) }
            // Read first, then write: `sideThread?.note = … sideThread?.…` starts the write
            // access before the right side runs, which traps under exclusivity checking.
            let replyMissing = panel.focus != nil && sideThread?.focusLoaded == false
            sideThread?.note = replyMissing ? SideThreadCopy.replyMissing : ""
            sideThread?.load = .ready
        } catch {
            if RequestNoise.isCancellation(error) { return }
            guard sideThread?.threadId == id else { return }
            sideThreadLog.info("side thread load failed: \(String(describing: error), privacy: .public)")
            sideThread?.load = .failed
        }
    }

    /// While a side thread is open: pick up replies that arrived since.
    func refreshSideThread() async {
        guard let panel = sideThread, panel.load == .ready, let session = try? requiredSession() else { return }
        guard let rows = try? await sideThreadService(session).messages(threadId: panel.threadId, limit: SideThreadPanel.pageSize) else { return }
        guard sideThread?.threadId == panel.threadId else { return }
        sideThread?.merge(rows)
    }

    func sendSideThreadReply() async {
        guard let panel = sideThread, let session = try? requiredSession(),
              let row = panel.outgoing(id: UUID(), senderId: session.userId, now: Date()) else { return }
        sideThread?.sending = true
        sideThread?.sendError = ""
        do {
            try await sideThreadService(session).send(row)
            guard sideThread?.threadId == panel.threadId else { return }
            sideThread?.merge([row])
            sideThread?.draft = ""
            sideThread?.focus = row.id
            sideThread?.note = ""
        } catch {
            guard sideThread?.threadId == panel.threadId else { return }
            if !RequestNoise.isCancellation(error) { sideThread?.sendError = SideThreadCopy.sendFailed }
        }
        if sideThread?.threadId == panel.threadId { sideThread?.sending = false }
    }

    #if DEBUG
    /// Tests: what the mock side-thread server was sent.
    var mockSideThreadSends: [SideThreadMessage] { mockSideThreads?.sent ?? [] }
    var mockSideThreadCreates: [NewSideThread] { mockSideThreads?.created ?? [] }
    var mockSideThreadServer: MockSideThreadService? { mockSideThreads }
    #endif

    private func handleSessionError(_ error: Error) {
        if RequestNoise.isCancellation(error) { return }
        guard let failure = error as? BackendFailure else {
            if let storeError = error as? SessionStoreError {
                status = storeError.message
            } else {
                status = error.localizedDescription
            }
            return
        }
        switch SessionFailurePolicy.surface(failure) {
        case .signIn(let message):
            realtime?.stop()
            realtime = nil
            poll?.cancel()
            poll = nil
            squad = nil
            spot = nil
            spotLoad = .idle
            profile = nil
            phase = .email
            reconnecting = false
            status = message
        case .reconnecting:
            reconnecting = true
            status = SessionFailurePolicy.reconnecting
            if phase != .ready, let session = try? auth.restore() {
                phase = .ready
                email = session.email
                viewerId = session.userId
            }
        case .message:
            if let failure = error as? BackendFailure {
                note(failure)
            } else {
                status = error.localizedDescription
            }
        }
    }

    private func report(_ error: Error) {
        if RequestNoise.isCancellation(error) { return }
        if let failure = error as? BackendFailure {
            switch SessionFailurePolicy.surface(failure) {
            case .signIn, .reconnecting:
                handleSessionError(error)
            case .message:
                note(failure)
            }
        } else if let problem = error as? InviteProblem {
            status = problem.message
        } else {
            status = error.localizedDescription
        }
    }

    private func note(_ failure: BackendFailure) {
        if RequestNoise.isCancellation(failure) { return }
        switch failure {
        case .notConfigured:
            status = config.configurationError
                ?? "Supabase is not configured. Copy Config.example.xcconfig to Config.xcconfig and paste the anon key."
        case .notSignedIn, .sessionEnded:
            status = SessionFailurePolicy.ended
        case .reconnecting:
            status = SessionFailurePolicy.reconnecting
        case .notSetUp(let feature):
            let line = "\(feature.rawValue) are not set up yet."
            status = line
            if !notes.contains(line) { notes.append(line) }
        case .rejected(let message):
            status = message
        }
    }
}

struct LiveSessionView: View {
    @State private var model: LiveSessionModel
    @State private var pinnedToBottom = true
    /// The thread's rows, rebuilt only when what they're made of changes.
    @State private var rowMemo = ChatRowMemo()
    @State private var wentToBackground = false
    @State private var confirmSignOut = false
    @State private var confirmEndSpot = false
    @State private var showMembers = false
    /// Large-text presence roster, floated over the chat instead of pushing it down.
    @State private var rosterOpen = false
    @State private var confirmLeave = false
    /// Something the Members panel hands off once it has closed (a sheet can't
    /// open over another sheet): sign out, or the voice room.
    @State private var afterPanel: PanelFollowUp?
    /// A play session whose Cancel was tapped in the chat, waiting on the confirm.
    @State private var playCancelTarget: PlaySession?
    /// The message whose time and delivery line is showing (tap a bubble to reveal, tap again to hide).
    @State private var revealedTimestamp: UUID?
    @ScaledMetric(relativeTo: .body) private var composerLine: CGFloat = 22
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.accessibilityReduceMotion) private var systemReduceMotion
    @FocusState private var composerFocused: Bool
    /// The photo picker's selection, handed to the model and cleared at once.
    @State private var pickedPhotos: [PhotosPickerItem] = []
    /// The search and photos sheet, when open, on the tab it opened on.
    @State private var chatTools: ChatToolsTab?
    /// The message a tapped search result asked for, opened once the sheet is gone.
    @State private var jumpAfterTools: UUID?

    init(config: BackendConfig = .fromBundle(), backend: BackendMode = .live, scenario: LaunchScenario = .seated) {
        _model = State(initialValue: LiveSessionModel(config: config, backend: backend, scenario: scenario))
    }

    var body: some View {
        NavigationStack {
            ZStack {
                SQColor.surface0
                    .ignoresSafeArea()
                Group {
                    if showsOnboarding {
                        OnboardingView(model: model, step: model.onboardingStep)
                    } else {
                        ready
                    }
                }
                .padding(.horizontal, showsOnboarding ? SQSpace.l : SQSpace.m)
                .padding(.vertical, showsOnboarding ? 0 : SQSpace.s)
                .safeAreaInset(edge: .top, spacing: 0) {
                    if pushToastText != nil {
                        pushToast
                            .padding(.top, SQSpace.s)
                            .padding(.bottom, SQSpace.xs)
                    }
                }
                // A side-thread reply's push opens that thread over the chat. It's a
                // layer here, not a sheet, so it never races the sheets a tap closes.
                // The list stays mounted under a thread opened from it, so Back uncovers
                // the list where it was instead of sliding a new one in. A tap on Close
                // right after Back used to land mid-slide and miss.
                if model.sideThreadsOpen {
                    SideThreadListView(model: model)
                        .transition(systemReduceMotion ? AnyTransition.opacity : AnyTransition.move(edge: .bottom))
                        .zIndex(2)
                        .accessibilityHidden(model.sideThread != nil)
                }
                if model.sideThread != nil {
                    SideThreadView(model: model)
                        .transition(systemReduceMotion ? AnyTransition.opacity : AnyTransition.move(edge: .bottom))
                        .zIndex(3)
                }
            }
            .animation(systemReduceMotion ? nil : Animation.easeOut(duration: 0.25), value: model.sideThread?.threadId)
            .animation(systemReduceMotion ? nil : Animation.easeOut(duration: 0.25), value: model.sideThreadsOpen)
            .navigationTitle(squadTitle ?? "SquadSync")
            .navigationBarTitleDisplayMode(.inline)
            .toolbarBackground(.visible, for: .navigationBar)
            // Chat-first: once signed in, the squad header replaces the navigation bar.
            // Onboarding draws its own step title, so the bar stays hidden there too.
            .toolbar(.hidden, for: .navigationBar)
        }
        .preferredColorScheme(.dark)
        .sheet(isPresented: $confirmSignOut) {
            signOutSheet
                .adoptingLaunchDynamicType()
        }
        .sheet(isPresented: Binding(get: { model.gameOnSheetOpen }, set: { model.gameOnSheetOpen = $0 })) {
            GameOnSheet(model: model)
                .adoptingLaunchDynamicType()
        }
        .sheet(isPresented: $showMembers, onDismiss: runAfterPanel) {
            membershipSheet
                .adoptingLaunchDynamicType()
        }
        .sheet(isPresented: Binding(get: { model.voiceSheetOpen }, set: { model.voiceSheetOpen = $0 })) {
            SquadVoiceSheet(model: model)
                .adoptingLaunchDynamicType()
        }
        .sheet(isPresented: Binding(get: { model.playSheetOpen }, set: { model.playSheetOpen = $0 })) {
            PlaySessionsSheet(model: model)
                .adoptingLaunchDynamicType()
        }
        .sheet(item: $chatTools, onDismiss: openToolsJump) { tab in
            ChatToolsSheet(
                initial: tab,
                entries: model.log.ordered,
                name: { model.senderName($0) },
                load: { path in try await model.photoData(path) },
                onJump: { jumpAfterTools = $0 }
            )
            .adoptingLaunchDynamicType()
        }
        .fullScreenCover(item: Binding(get: { model.photoViewer }, set: { model.photoViewer = $0 })) { target in
            ChatPhotoViewer(
                target: target,
                load: { path in try await model.photoData(path) },
                onClose: { model.closePhotoViewer() },
                onToast: { model.showToast($0) }
            )
            .overlay(alignment: .bottom) {
                if !model.chatToast.isEmpty {
                    Text(model.chatToast)
                        .font(SQType.label)
                        .foregroundStyle(.white)
                        .padding(SQSpace.m)
                        .background(.black.opacity(0.7), in: Capsule())
                        .padding(.bottom, SQSpace.xl)
                        .accessibilityIdentifier("photo-viewer-toast")
                }
            }
            .adoptingLaunchDynamicType()
        }
        .alert(
            playCancelTarget.map { "Cancel \($0.game)?" } ?? "",
            isPresented: Binding(get: { playCancelTarget != nil }, set: { if !$0 { playCancelTarget = nil } }),
            presenting: playCancelTarget
        ) { target in
            Button("Cancel session", role: .destructive) {
                Task { await model.cancelPlaySession(target.id) }
            }
            Button("Keep it", role: .cancel) {}
        } message: { _ in
            Text("Everyone in the group will see it's cancelled.")
        }
        .alert(
            ChatUnsend.confirmTitle,
            isPresented: Binding(get: { model.unsendTarget != nil }, set: { if !$0 { model.cancelUnsend() } }),
            presenting: model.unsendTarget
        ) { id in
            Button(ChatUnsend.confirmButton, role: .destructive) {
                Task { await model.confirmUnsend(id) }
            }
            Button(ChatUnsend.keepButton, role: .cancel) { model.cancelUnsend() }
        } message: { _ in
            Text(ChatUnsend.confirmMessage)
        }
        .sheet(item: Binding(get: { model.safariLink }, set: { model.safariLink = $0 })) { target in
            ChatSafariView(url: target.url)
                .ignoresSafeArea()
        }
        .task { await model.restore() }
        .onOpenURL { url in
            Task { await model.openInviteLink(url) }
        }
        .onReceive(NotificationCenter.default.publisher(for: .sq8PushToken)) { note in
            guard let token = note.object as? String else { return }
            Task { await model.syncPushToken(token) }
        }
        .onReceive(NotificationCenter.default.publisher(for: .sq8PushRoute)) { _ in
            Task { await model.settleIncomingPush() }
        }
        .onChange(of: PushCoordinator.shared.coverSerial) { _, _ in
            for cover in PushCover.allCases { close(cover) }
            // Not a PushCover case (that list is the push routing's): closed here instead.
            model.playSheetOpen = false
            playCancelTarget = nil
        }
        .task(id: pushToastText) {
            guard let message = pushToastText else { return }
            UIAccessibility.post(notification: .announcement, argument: message)
            try? await Task.sleep(nanoseconds: UInt64(PushToast.lifetime * 1_000_000_000))
            guard !Task.isCancelled else { return }
            guard pushToastText == message else { return }
            PushCoordinator.shared.dismissToast()
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .background {
                wentToBackground = true
                // Leaving the app ends "typing…" for everyone else at once.
                model.typingStopped()
            }
            guard phase == .active else { return }
            let wasInBackground = wentToBackground
            wentToBackground = false
            guard RealtimeResume.reconnects(
                wentToBackground: wasInBackground,
                link: model.link,
                signedInWithSquad: model.phase == .ready && model.squad != nil
            ) else { return }
            // becameActive refreshes the session, reloads (the backfill), and restarts
            // the socket with the fresh token; catchUp then reads anything newer.
            Task {
                await model.becameActive()
                await model.catchUp(pinned: pinnedToBottom)
            }
        }
    }

    /// A push tap landed: nothing stays over the chat. The voice room keeps running.
    private func close(_ cover: PushCover) {
        switch cover {
        case .signOutConfirm: confirmSignOut = false
        case .endSpotConfirm: confirmEndSpot = false
        case .leaveConfirm: confirmLeave = false
        case .members: showMembers = false
        case .callSpotSheet: model.spotSheetOpen = false
        case .voiceSheet: model.voiceSheetOpen = false
        case .whosInSheet: model.whosInOpen = false
        case .largeTextRoster: rosterOpen = false
        case .gameOnSheet: model.gameOnSheetOpen = false
        }
    }

    private enum PanelFollowUp {
        case signOut
        case voice
    }

    /// The search sheet closed on a result: scroll the chat to that message and outline it.
    private func openToolsJump() {
        guard let id = jumpAfterTools else { return }
        jumpAfterTools = nil
        model.requestOpen(messageId: id)
    }

    /// The Members panel closed: open what it asked for.
    private func runAfterPanel() {
        guard let next = afterPanel else { return }
        afterPanel = nil
        switch next {
        case .signOut: confirmSignOut = true
        case .voice: Task { await model.toggleVoice() }
        }
    }

    /// Invite from the chat (a card or the small-group prompt): the panel opens on
    /// the link, made right away.
    private func inviteFromChat() {
        showMembers = true
        if model.inviteCode.isEmpty { Task { await model.shareInvite() } }
    }

    /// Swiping the sheet away only clears `confirmSignOut`. It does not sign out.
    private var signOutSheet: some View {
        VStack(alignment: .leading, spacing: SQSpace.l) {
            Text("Sign out?")
                .font(.title2.weight(.semibold))
            Text("You can sign in again with the same email.")
                .foregroundStyle(SQColor.muted)
            Button("Sign out", role: .destructive) {
                confirmSignOut = false
                Task { await model.signOut() }
            }
            .buttonStyle(.borderedProminent)
            Button("Cancel", role: .cancel) { confirmSignOut = false }
        }
        .padding(SQSpace.xl)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .presentationDetents([.medium])
        .presentationDragIndicator(.visible)
    }

    /// Email, code, and profile take the whole screen. The squad step sits under
    /// the home header (for the account menu); offline always shows the reconnect panel.
    private var showsOnboarding: Bool {
        switch model.onboardingStep {
        case .email, .code: true
        case .profile: !model.reconnecting
        case .squad, .home: false
        }
    }

    private var pushToastText: String? {
        PushToast.text(
            notice: PushCoordinator.shared.notice,
            openedChat: PushCoordinator.shared.openedChat,
            openedSquad: PushCoordinator.shared.openedSquad
        )
    }

    private var pushToast: some View {
        Group {
            if let message = pushToastText,
               let identifier = PushToast.identifier(
                notice: PushCoordinator.shared.notice,
                openedChat: PushCoordinator.shared.openedChat,
                openedSquad: PushCoordinator.shared.openedSquad
               ) {
                Button {
                    PushCoordinator.shared.dismissToast()
                } label: {
                    Text(message)
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(SQColor.ink)
                        .multilineTextAlignment(.leading)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, SQSpace.m)
                        .padding(.vertical, SQSpace.s)
                        .background(SQColor.card, in: RoundedRectangle(cornerRadius: 12))
                        .overlay {
                            RoundedRectangle(cornerRadius: 12).stroke(SQColor.line, lineWidth: 1)
                        }
                }
                .buttonStyle(.plain)
                .padding(.horizontal, SQSpace.s)
                .contentShape(Rectangle())
                .accessibilityIdentifier(identifier)
                .accessibilityLabel(message)
                .accessibilityAddTraits(.isStaticText)
            }
        }
    }

    private var squadTitle: String? {
        guard model.phase == .ready, let squad = model.squad else { return nil }
        return SquadTitle.line(name: squad.name, memberCount: squad.members.count)
    }

    /// Chat-first home: header, pinned spot bar, then the chat fills the rest.
    /// Profile, members, rename, invite, and leave live in the squad panel.
    private var ready: some View {
        VStack(alignment: .leading, spacing: rowGap) {
            homeHeader
            if model.showsVoiceBar {
                VoiceRoomBar(
                    title: model.voicePill.title,
                    names: model.voiceBarNames,
                    muted: model.squadVoiceState.muted,
                    speakerOn: model.squadVoiceState.speakerOn,
                    onOpen: { model.openVoiceSheet() },
                    onMute: { Task { await model.toggleSquadVoiceMute() } },
                    onSpeaker: { model.toggleSquadVoiceSpeaker() },
                    onLeave: { Task { await model.leaveSquadVoice() } }
                )
            }
            readyBody
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }

    /// Accessibility sizes trim the gaps between header, status, bar, and chat.
    private var rowGap: CGFloat {
        typeSize.isAccessibilitySize ? SQSpace.xs : SQSpace.s
    }

    private var readyBody: some View {
        VStack(alignment: .leading, spacing: rowGap) {
            if model.squad != nil, !model.status.isEmpty {
                Text(model.status)
                    .font(SQType.caption)
                    .foregroundStyle(SQColor.subtle)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, SQSpace.xs)
                    .accessibilityIdentifier("home-status")
            }
            if showsPinnedGameOn {
                GameOnPinnedArea(model: model, onInvite: inviteFromChat)
            }
            if model.squad != nil {
                chatList
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                    .layoutPriority(1)
            } else {
                OnboardingSquadStep(model: model)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }

    /// Game on sits over the chat once in a group. At accessibility sizes it
    /// steps aside while the keyboard is up, so the composer keeps its room.
    private var showsPinnedGameOn: Bool {
        guard model.squad != nil else { return false }
        return !(typeSize.isAccessibilitySize && composerFocused)
    }

    private var homeHeader: some View {
        GroupHomeHeader(
            squad: model.squad,
            linkNote: model.squad == nil ? nil : liveNotice,
            onMembers: { showMembers = true }
        )
    }

    private var showsRoster: Bool {
        rosterOpen && typeSize.isAccessibilitySize && !composerFocused && model.squad != nil
    }

    /// Floats over the top of the message list. It is offered the list's height and
    /// picks the longest roster that fits, so its last row is always fully visible.
    private var presenceRoster: some View {
        TimelineView(.periodic(from: .now, by: 1)) { context in
            let now = SpotClock.now(timeline: context.date, resumedAt: model.resumedAt)
            SquadPresenceRoster(
                entries: model.presenceEntries(now: now),
                voice: model.voicePill,
                onOpenWhosIn: {
                    rosterOpen = false
                    model.openWhosIn()
                },
                onVoice: { Task { await model.toggleVoice() } }
            )
        }
        .frame(maxHeight: .infinity, alignment: .top)
    }

    private var notes: some View {
        VStack(alignment: .leading, spacing: SQSpace.xs) {
            ForEach(model.notes, id: \.self) { note in
                Text(note).font(.caption).foregroundStyle(SQColor.muted)
            }
        }
    }

    private var historyFailedWithoutMessages: Bool {
        if case .failed = model.chatLoad.display(hasMessages: !model.log.entries.isEmpty) { return true }
        return false
    }

    private var liveNotice: String? {
        guard model.usesLiveSocket || model.networkFaultArmed else { return nil }
        return ConnectionRecovery.header(resumeNote: model.presenceNote, link: model.link, reconnecting: model.reconnecting)
    }

    /// The thread's rows, inside the list's stack (lazy or not, see chatList).
    @ViewBuilder
    private var chatRows: some View {
        if let display = model.chatLoad.display(hasMessages: !model.log.entries.isEmpty) {
            ChatHistoryRow(display: display) {
                Task { await model.retryChatLoad() }
            }
        }
        if model.chatLoad == .loaded, !model.log.entries.isEmpty {
            // Shows the paging state only. Whether to load is decided
            // from scroll geometry (olderCheck), not this row appearing.
            ChatOlderRow(state: model.olderPaging.state) {
                Task { await model.retryOlder() }
            }
        }
        let tracked = scrollTrackedIds
        let failed = failedEndRow
        ForEach(chatRowItems) { item in
            let _ = ChatScrollTrace.counted(.rowBody)
            switch item.row {
            case .day(_, let label):
                ChatDaySeparator(label: label)
            case .unread(let count):
                ChatUnreadDivider(count: count)
            case .message(let bubble):
                Group {
                    if let card = bubble.bump {
                        bumpRow(bubble, card: card)
                    } else {
                        messageRow(bubble)
                    }
                }
                    .id(bubble.entry.id)
                    // Only tracked rows get a geometry observer, in the
                    // row's background, so tracking never changes the
                    // row's own identity (see ChatRowGeometry).
                    .modifier(ChatRowGeometry(
                        id: bubble.entry.id,
                        tracksPosition: tracked.contains(bubble.entry.id),
                        tracksFit: failed == bubble.entry.id,
                        controller: model.scrollHold
                    ))
            case .spot(let call):
                if let outcome = SpotThread.outcome(call, viewerId: spotViewer, now: Date()) {
                    SpotHistoryCard(call: call, outcome: outcome)
                }
            case .session(let session):
                PlaySessionCard(
                    session: session,
                    members: model.squad?.members ?? [],
                    viewerId: model.chatViewerId,
                    busy: model.playBusy.contains(session.id),
                    error: model.playErrors[session.id],
                    onRespond: { response in Task { await model.respondToPlaySession(session.id, response) } },
                    onCancel: { playCancelTarget = session }
                )
                .id(PlaySessionAnchor.id(session.id))
            case .gameOn(let call):
                GameOnLineRow(call: call, names: model.memberNames, viewerId: model.chatViewerId)
            }
        }
        if model.chatLoad == .loaded {
            HomePromptRows(model: model, onInvite: inviteFromChat)
        }
    }

    private var chatList: some View {
        let _ = ChatScrollTrace.counted(.listBody)
        #if DEBUG
        let _ = HangProbe.mark(.listBody)
        #endif
        return ScrollViewReader { proxy in
            VStack(spacing: 0) {
                ScrollView {
                    // At accessibility sizes the thread is a plain VStack, not a lazy one
                    // (ChatListStack; app/docs/known-issues.md, AX5 reactions hang).
                    Group {
                        if ChatListStack.isLazy(accessibilitySize: typeSize.isAccessibilitySize) {
                            LazyVStack(alignment: .leading, spacing: 2) { chatRows }
                        } else {
                            VStack(alignment: .leading, spacing: 2) { chatRows }
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .coordinateSpace(name: ChatRowGeometry.contentSpace)
                    .background {
                        // iOS 17 only: newer systems read scroll geometry directly
                        // (ChatPinModifier), so no per-frame preference there.
                        if #available(iOS 18.0, *) {
                            EmptyView()
                        } else {
                            ChatContentFrame()
                        }
                    }
                    .background(ChatScrollBridge(controller: model.scrollHold))
                    // The end of the thread: the scroll-to-bottom anchor, and "End of
                    // messages" for VoiceOver. A real line of (clear) text, as in
                    // d6921b9, never a 1 pt synthesized element: 6f41b07/6617367's
                    // `Color.clear.frame(height: 1).accessibilityElement()` here hung
                    // the main thread under the LazyVStack whenever XCUI snapshotted
                    // the tree (thread-groups bisect: that switch alone, 8/8). Its type
                    // size is capped so it doesn't grow to ~51 pt at AX5, and with the
                    // keyboard up at AX sizes it's the smallest size and no minimum
                    // height, so "Not delivered" and Retry keep their room.
                    Text("End of messages")
                        .font(.caption)
                        .foregroundStyle(.clear)
                        .dynamicTypeSize(...(endRowCompact ? DynamicTypeSize.xSmall : .large))
                        .frame(maxWidth: .infinity, minHeight: endRowCompact ? 0 : SQSpace.l)
                        .id(ChatAnchor.end)
                        .accessibilityIdentifier(ChatAnchor.end)
                }
                .contentMargins(.bottom, listBottomMargin, for: .scrollContent)
                .coordinateSpace(name: ChatRowGeometry.listSpace)
                // At accessibility sizes the list is a sliver above the keyboard, too short
                // to drag down into it, so any scroll puts the keyboard away (and Game on
                // comes back). Elsewhere it follows your finger, like Messages.
                .scrollDismissesKeyboard(typeSize.isAccessibilitySize ? .immediately : .interactively)
                .modifier(ChatPinModifier(pinned: $pinnedToBottom))
                .accessibilityIdentifier("message-list")
                .overlay(alignment: .top) {
                    // Floats over the message list only: the pinned spot bar above and
                    // the composer below stay uncovered, and the list keeps its height.
                    if showsRoster {
                        presenceRoster
                    }
                }
                .overlay(alignment: .bottomTrailing) {
                    if ChatJump.shows(pinned: pinnedToBottom, hasMessages: !model.log.entries.isEmpty), !showsRoster {
                        ChatJumpButton(newCount: unreadForViewer, bumper: unreadBumperName) {
                            pinnedToBottom = true
                            scrollChatToBottom(proxy)
                            if ChatCatchUp.requests(becamePinned: false, tappedNewMessages: true) {
                                Task { await model.catchUp(pinned: true) }
                            }
                        }
                        .padding(SQSpace.s)
                    }
                }
                #if DEBUG
                .overlay(alignment: .bottomLeading) {
                    if model.debugOlderGate {
                        ChatOlderDebugProbe(state: model.olderPaging.state, pages: model.olderPagesLoaded) {
                            model.debugReleaseOlderPage()
                        }
                    }
                }
                .overlay(alignment: .topLeading) {
                    if model.debugRemoteUnsendManual {
                        ChatDebugTrigger(identifier: "debug-remote-unsend", label: "Alex unsends now") {
                            Task { await model.debugRemoteUnsendNow() }
                        }
                    }
                }
                #endif
                composerBar(proxy)
            }
            .onAppear {
                if let id = model.followSend {
                    model.scrollHold.jumped(toBottom: false)
                    proxy.scrollTo(id, anchor: .center)
                    return
                }
                guard model.log.ordered.last != nil else { return }
                Task { @MainActor in
                    // A pushed message may have been opened in the meantime.
                    if let id = model.followSend, id != model.log.ordered.last?.id {
                        model.scrollHold.jumped(toBottom: false)
                        proxy.scrollTo(id, anchor: .center)
                        return
                    }
                    scrollChatToBottom(proxy)
                    await model.catchUp(pinned: pinnedToBottom)
                }
            }
            // At AX5 the history error can land below the fold; bring its Retry into view.
            .onChange(of: historyFailedWithoutMessages, initial: true) { _, failed in
                guard failed else { return }
                Task { @MainActor in
                    withMotion(.current(systemReduceMotion: systemReduceMotion), .scroll) {
                        proxy.scrollTo(ChatHistoryRow.anchor, anchor: .bottom)
                    }
                }
            }
            .onChange(of: model.followSend) { _, id in
                guard let id else { return }
                model.scrollHold.endHold()
                // Your own send is the newest row and pins; an opened message unpins.
                model.scrollHold.jumped(toBottom: id == model.log.ordered.last?.id)
                proxy.scrollTo(id, anchor: .center)
            }
            .onChange(of: pinnedToBottom) { wasPinned, isPinned in
                if ChatCatchUp.requests(becamePinned: isPinned && !wasPinned, tappedNewMessages: false) {
                    Task { await model.catchUp(pinned: true) }
                }
            }
            // Paging is decided from the scroll view's geometry: on every offset and
            // content-size change (the controller calls back), and whenever the paging
            // state changes. While a page's rows aren't laid out yet the check waits
            // for the content-size change instead of reading stale geometry.
            .onAppear {
                model.scrollHold.onGeometry = { metrics in olderCheck(metrics) }
                // A drag means the person has taken over: an opened message no
                // longer holds the list (so new messages can be followed again).
                model.scrollHold.onUserDrag = {
                    if let id = model.followSend, id != model.log.ordered.last?.id { model.followSend = nil }
                }
            }
            .onChange(of: model.olderPaging.state) { _, _ in
                if let metrics = model.scrollHold.metrics { olderCheck(metrics) }
            }
            // An older page went in: put the topmost row the reader could fully see
            // back where it was. The framework lays that row out exactly, so the
            // lazy stack's estimated heights for the new rows don't move it.
            .onChange(of: model.olderRestoreSerial) { _, _ in
                guard let restore = model.olderRestore else { return }
                var transaction = Transaction()
                transaction.disablesAnimations = true
                withTransaction(transaction) {
                    proxy.scrollTo(restore.id, anchor: UnitPoint(x: 0.5, y: restore.unitY))
                }
            }
            // A bump card was tapped and its original is loaded: bring it into view.
            .onChange(of: model.highlightSerial) { _, _ in
                guard let id = model.highlightedMessage else { return }
                model.scrollHold.endHold()
                // A push for the newest message (the usual one) stays pinned to the bottom.
                model.scrollHold.jumped(toBottom: id == model.log.ordered.last?.id)
                proxy.scrollTo(id, anchor: .center)
            }
            // The viewer scheduled a play session: bring its card into view.
            .onChange(of: model.playScheduledSerial) { _, _ in
                guard let id = model.playScheduledId else { return }
                model.scrollHold.endHold()
                model.scrollHold.jumped(toBottom: false)
                proxy.scrollTo(PlaySessionAnchor.id(id), anchor: .center)
            }
            // A pinned list follows the end: a new row, or the last one sending,
            // failing (its "Not delivered" and Retry stay above the composer), sent.
            .onChange(of: chatEndSignature) { _, _ in
                model.scrollHold.watchFailedRow(failedEndRow)
                model.scrollHold.endChanged()
            }
            // A row expanding in place where the person tapped stays put.
            .onChange(of: model.selectedMessage) { _, id in
                if id != nil { model.scrollHold.expanded() }
            }
            .onChange(of: model.reacting) { _, on in
                if on { model.scrollHold.expanded() }
            }
            .onChange(of: revealedTimestamp) { _, id in
                if id != nil { model.scrollHold.expanded() }
            }
            .onChange(of: model.log.ordered.last?.id) { _, id in
                guard let id else { return }
                // A pushed message is being opened: it wins over following the newest,
                // even when the history and the open land in the same update.
                if let target = model.followSend, target != id, model.log.entries.contains(where: { $0.id == target }) {
                    model.scrollHold.jumped(toBottom: false)
                    proxy.scrollTo(target, anchor: .center)
                    return
                }
                let own = model.followSend == id
                if ChatFollow.scrolls(pinned: pinnedToBottom, ownSend: own) {
                    scrollChatToBottom(proxy)
                    if own { model.followSend = nil }
                    Task { await model.catchUp(pinned: true) }
                }
            }
        }
    }

    /// The composer is a sibling under the list, so the scroll view's frame ends above it.
    /// Its identifier is its own element and is not an ancestor of Message or Send.
    private func composerBar(_ proxy: ScrollViewProxy) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("Composer")
                .font(.system(size: 1))
                .foregroundStyle(.clear)
                .frame(maxWidth: .infinity, alignment: .leading)
                .frame(height: 1)
                .accessibilityIdentifier("composer")
            VStack(alignment: .leading, spacing: SQSpace.xs) {
                // Who else is typing (never you). Nothing at all when the private
                // typing channel isn't there (0037 not applied): it degrades silently.
                if let line = TypingCopy.line(model.typingNames()) {
                    ChatTypingIndicator(
                        line: line,
                        spoken: TypingCopy.spoken(model.typingNames()) ?? line,
                        reduceMotion: !MotionPolicy.current(systemReduceMotion: systemReduceMotion).movesContent
                    )
                }
                if !model.chatToast.isEmpty {
                    Text(model.chatToast)
                        .font(SQType.caption)
                        .foregroundStyle(SQColor.subtle)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("chat-toast")
                }
                if let quote = model.replyQuote {
                    ChatReplyBanner(quote: quote) { model.cancelReply() }
                }
                if model.showsMentionPicker {
                    ChatMentionPicker(people: model.mentionCandidates) { person in
                        model.insertMention(person)
                    }
                }
                #if DEBUG
                if model.networkFaultArmed {
                    networkFaultToggle
                }
                #endif
                composer
            }
            .padding(.top, typeSize.isAccessibilitySize ? SQSpace.s : SQSpace.m)
            .padding(.bottom, typeSize.isAccessibilitySize ? SQSpace.xs : SQSpace.s)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(SQColor.surface0)
    }

    #if DEBUG
    /// DEBUG `-SQ8NetworkFault` only: turns the network off and back on.
    private var networkFaultToggle: some View {
        Button {
            model.toggleNetworkFault()
        } label: {
            Text(model.networkFaultOffline ? "Debug: network off. Tap to turn on." : "Debug: network on. Tap to turn off.")
                .font(SQType.caption)
                .foregroundStyle(model.networkFaultOffline ? SQColor.danger : SQColor.subtle)
                .fixedSize(horizontal: false, vertical: true)
                .frame(minHeight: 44, alignment: .leading)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Debug network")
        .accessibilityValue(model.networkFaultOffline ? "Off" : "On")
        .accessibilityIdentifier("debug-network-fault")
    }
    #endif

    /// Room under the last message. At accessibility sizes with the keyboard up
    /// the list is only a few rows tall, so it keeps just a sliver.
    private var listBottomMargin: CGFloat {
        typeSize.isAccessibilitySize && composerFocused ? SQSpace.xs : SQSpace.l
    }

    /// AX sizes with the keyboard up: the list is only a few rows tall, so the
    /// end row takes as little height as a line of text can.
    private var endRowCompact: Bool {
        typeSize.isAccessibilitySize && composerFocused
    }

    /// Rows whose position the scroll controller needs: the oldest loaded message
    /// (the paging trigger and the next hold's anchor) and the current hold's anchor.
    ///
    /// Only while older pages can still come (idle or loading): then the first
    /// `trackedWindow` messages, which covers what's on screen whenever a page is
    /// asked for (it's asked for once the oldest is laid out near the screen), so
    /// the hold can anchor on a row the reader sees. Rows report only while laid
    /// out, and only on layout changes. A whole chat (Start of chat) tracks
    /// nothing, so a settled list does no reporting work.
    private var scrollTrackedIds: Set<UUID> {
        var ids = Set<UUID>()
        if let anchor = model.olderHoldAnchor { ids.insert(anchor) }
        // Before the first read is in, there's no paging to track for.
        guard model.chatLoad == .loaded else { return ids }
        switch model.olderPaging.state {
        case .idle, .loading:
            for entry in model.log.ordered.prefix(Self.trackedWindow) { ids.insert(entry.id) }
        case .failed, .reachedStart:
            break
        }
        return ids
    }

    private static let trackedWindow = 40

    /// The thread's end: the last row and its send state. A change means a new
    /// row at the end, or the last one sending, failing, or sent.
    private var chatEndSignature: String? {
        model.log.ordered.last.map { "\($0.id)|\($0.delivery)" }
    }

    /// The thread's last row when it's a message that failed to send (only your
    /// own can): its frame is measured so Retry stays inside the list.
    private var failedEndRow: UUID? {
        guard let last = model.log.ordered.last, last.delivery == .failed else { return nil }
        return last.id
    }

    private func olderCheck(_ metrics: ChatScrollMetrics) {
        let hold = model.scrollHold
        guard !hold.requestInFlight else { return }
        let oldestY = ChatOlderPaging.cursor(model.log).flatMap { hold.screenY(of: $0.id) }
        guard ChatOlderTrigger.isDue(
            metrics: metrics,
            oldestRowY: oldestY,
            userHasScrolled: hold.userHasScrolled,
            settlingPrepend: hold.isSettlingPrepend,
            paging: model.olderPaging,
            hasMessages: model.chatLoad == .loaded && !model.log.entries.isEmpty
        ) else { return }
        hold.requestInFlight = true
        Task {
            await model.loadOlder()
            hold.requestInFlight = false
        }
    }

    private func scrollChatToBottom(_ proxy: ScrollViewProxy) {
        model.scrollHold.jumped(toBottom: true)
        proxy.scrollTo(ChatAnchor.end, anchor: .bottom)
    }

    private var spotViewer: UUID? { model.viewerId ?? model.profile?.id }

    private var unreadForViewer: Int {
        model.log.unreadCount(viewerId: model.chatViewerId ?? UUID())
    }

    private var unreadBumperName: String? {
        model.log.unreadBumper(viewerId: model.chatViewerId ?? UUID()).map { model.senderName($0) }
    }

    /// Thread rows with day separators, the unread divider, and message groups.
    /// Built once per change of the thread's inputs (ChatRowMemo), not per render.
    private var chatRowItems: [ChatRowItem] {
        #if DEBUG
        let builds = rowMemo.builds
        defer { if rowMemo.builds != builds { ChatScrollTrace.count(.memoBuild) } }
        #endif
        return rowMemo.rows(
            items: threadItems,
            context: ChatThread.Context(
                viewerId: model.chatViewerId,
                names: model.memberNames,
                reads: model.reads,
                unreadAnchor: model.unreadMarker.anchor,
                clock: .current,
                now: Date()
            )
        )
    }

    /// Messages with finished calls from the server between them. The current call
    /// stays out: it sits in the top slot, pinned or as history, until the next read.
    private var threadItems: [SpotThreadItem] {
        let history = SpotThread.history(
            past: model.spotHistory,
            excluding: model.spot?.id,
            viewerId: spotViewer,
            now: Date()
        )
        let base = SpotThread.items(entries: model.log.ordered, history: history)
        // Play session cards go where they were scheduled. While older messages are
        // still unread, cards from before the oldest loaded one wait for that page.
        let earliest = model.olderPaging.state == .reachedStart ? nil : model.log.ordered.first?.sentAt
        let withSessions = PlaySessionThread.items(base, sessions: model.playSessions, earliest: earliest)
        return GameOnThread.items(withSessions, calls: model.gameOns, earliest: earliest)
    }

    /// Top of the thread. An active call keeps its full card here (with the pinned bar
    /// above the chat); once it ends, cancels, or expires the same slot turns into a
    /// compact history card. Loading and failed reads say so.
    @ViewBuilder
    private func spotSlot(now: Date) -> some View {
        if SpotThread.canCallNow(model.spot, now: now) {
            callSpotForm
        }
        if let spot = model.spot {
            switch SpotThread.phase(spot, viewerId: spotViewer, now: now) {
            case .active:
                spotCard(spot)
            case .history(let outcome):
                SpotHistoryCard(call: spot, outcome: outcome)
                if !model.spotNote.isEmpty {
                    Text(model.spotNote)
                        .font(.caption)
                        .foregroundStyle(SQColor.muted)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.horizontal, SQSpace.m)
                        .accessibilityIdentifier("spot-note")
                }
            }
        } else if model.spotLoad.showsLoadingRow {
            SpotStatusRow(text: "Loading the spot call…", loading: true, identifier: "spot-loading")
        } else if let failure = model.spotLoad.failure {
            SpotStatusRow(text: failure, identifier: "spot-load-failed") {
                Task { await model.retrySpotLoad() }
            }
        }
    }

    private var callSpotForm: some View {
        VStack(alignment: .leading, spacing: SQSpace.s) {
            TextField("Game", text: Binding(get: { model.spotGame }, set: { model.spotGame = $0 }))
                .textFieldStyle(.roundedBorder)
            Button("Call spots") { Task { await model.callSpots() } }
                .disabled(model.spotGate.busy)
                .accessibilityIdentifier("call-spots")
            Text(model.spotServer.seatTarget
                ? "The server stores a seat target of 8."
                : "Seats are capped at 8. This server does not store a smaller target.")
                .font(.caption)
                .foregroundStyle(SQColor.muted)
            if model.spot == nil, !model.spotNote.isEmpty {
                Text(model.spotNote)
                    .font(.caption)
                    .foregroundStyle(SQColor.muted)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("spot-note")
            }
        }
        .padding(SQSpace.s)
        .background(SQColor.card, in: RoundedRectangle(cornerRadius: 12))
    }

    private func spotCard(_ spot: SpotCall) -> some View {
        TimelineView(.periodic(from: .now, by: 1)) { context in
            let now = SpotClock.now(timeline: context.date, resumedAt: model.resumedAt)
            let expired = SpotCallRules.showsExpired(spot, now: now)
            let viewer = model.viewerId ?? model.profile?.id
            VStack(alignment: .leading, spacing: SQSpace.s) {
                Text("Calling spots: \(spot.game), \(spot.filled) of \(spot.seatTotal) seats")
                    .font(.headline)
                    .lineLimit(3)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityAddTraits(.isHeader)
                    .accessibilityIdentifier("spot-title")
                Text(statusLine(spot, expired: expired, now: now))
                    .accessibilityLabel(statusLine(spot, expired: expired, now: now))
                    .font(.subheadline.monospacedDigit())
                    .foregroundStyle(SQColor.warning)
                    .accessibilityIdentifier("spot-countdown")
                ForEach(spot.rsvps.filter(\.isIn)) { seat in
                    seatChips(seat, in: spot)
                }
                Text("Check-in starters can join after the timer. 0013 does not know who is in a game.")
                    .font(.caption2)
                    .foregroundStyle(SQColor.muted)
                    .fixedSize(horizontal: false, vertical: true)
                if model.showsLiveGaps && !model.spotServer.gatedLock {
                    Text("Lock doesn't wait for everyone to join yet.")
                        .font(.caption2)
                        .foregroundStyle(SQColor.muted)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("spot-gap-lock")
                }
                if model.showsLiveGaps && !model.spotServer.expiry {
                    Text("This phone decides when the window ends. The server doesn't mark the call expired yet.")
                        .font(.caption2)
                        .foregroundStyle(SQColor.muted)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("spot-gap-expiry")
                }
                if !model.spotNote.isEmpty {
                    Text(model.spotNote)
                        .font(.caption)
                        .foregroundStyle(SQColor.muted)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("spot-note")
                }
                if spot.status == .open && !expired {
                    Button("Join") { Task { await model.joinSpot() } }
                        .disabled(model.spotGate.busy || viewer == nil || !SpotCallRules.canJoin(spot, userId: viewer!, now: now))
                        .accessibilityIdentifier("spot-join")
                        .accessibilityLabel("Join the spot call")
                    if let waiting = SpotLockRule.waitingLine(spot) {
                        Text(waiting)
                            .font(.caption)
                            .foregroundStyle(SQColor.muted)
                            .fixedSize(horizontal: false, vertical: true)
                            .accessibilityIdentifier("spot-lock-waiting")
                    }
                    if let viewer, SpotCallRules.canLock(spot, actorId: viewer, ownerId: model.squad?.ownerId ?? viewer, now: now) {
                        Button("Lock") {
                            model.scrollHold.expanded()
                            Task { await model.lockSpot() }
                        }
                            .disabled(model.spotGate.busy)
                            .accessibilityIdentifier("spot-lock")
                            .accessibilityLabel("Lock the spot call")
                    }
                }
                if let viewer, SpotCallRules.canCancel(spot, actorId: viewer, now: now) {
                    Button("Cancel") { Task { await model.cancelSpot() } }
                        .disabled(model.spotGate.busy)
                        .accessibilityIdentifier("spot-cancel")
                        .accessibilityLabel("Cancel the spot call")
                }
                if expired, let viewer, SpotCallRules.canJoin(spot, userId: viewer, now: now) {
                    Button("Join") { Task { await model.joinSpot() } }
                        .disabled(model.spotGate.busy)
                        .accessibilityIdentifier("spot-join")
                        .accessibilityLabel("Join the spot call")
                }
                if spot.status == .locked {
                    if let viewer, SpotCallRules.canEnd(spot, actorId: viewer, ownerId: model.squad?.ownerId ?? viewer) {
                        Button { confirmEndSpot = true } label: {
                            Text("End spot")
                                .lineLimit(2)
                                .fixedSize(horizontal: false, vertical: true)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .disabled(model.spotGate.busy)
                        .accessibilityIdentifier("spot-end")
                        .accessibilityLabel("End the spot call")
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(SQSpace.m)
            .background(SQColor.card, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .stroke(SQColor.line, lineWidth: 1)
            )
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("spot-card")
            .sheet(isPresented: $confirmEndSpot) {
                endSpotConfirm
            }
        }
    }

    private var endSpotConfirm: some View {
        VStack(alignment: .leading, spacing: SQSpace.l) {
            Text("End this spot?")
                .font(.title2.weight(.semibold))
                .accessibilityAddTraits(.isHeader)
            Text("People can call a new spot after this one ends.")
                .foregroundStyle(SQColor.muted)
                .fixedSize(horizontal: false, vertical: true)
            Button("End spot", role: .destructive) {
                confirmEndSpot = false
                Task { await model.endSpot() }
            }
            .buttonStyle(.borderedProminent)
            .accessibilityIdentifier("spot-end-confirm")
            Button("Cancel", role: .cancel) { confirmEndSpot = false }
                .accessibilityIdentifier("spot-end-cancel")
        }
        .padding(SQSpace.xl)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .presentationDetents([.medium])
        .presentationDragIndicator(.visible)
        .adoptingLaunchDynamicType()
    }

    private func statusLine(_ spot: SpotCall, expired: Bool, now: Date) -> String {
        if spot.status == .cancelled { return "Cancelled" }
        if spot.status == .ended { return "Ended" }
        if spot.status == .locked { return "Locked" }
        if spot.status == .expired || expired { return "Expired" }
        if spot.filled >= SpotCallRules.cap { return "Full · \(SpotCallRules.countdown(joinUntil: spot.joinUntil, now: now))" }
        return "\(SpotCallRules.countdown(joinUntil: spot.joinUntil, now: now)) left"
    }

    private func seatChips(_ seat: SpotRsvp, in spot: SpotCall) -> some View {
        let parts = seatParts(seat, in: spot)
        return ChipFlow(spacing: SQSpace.xs) {
            ForEach(Array(parts.enumerated()), id: \.offset) { _, part in
                Text(part)
                    .font(.caption)
                    .lineLimit(1)
                    .padding(.horizontal, SQSpace.s)
                    .padding(.vertical, SQSpace.xs)
                    .background(SQColor.theirs, in: Capsule())
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(parts.joined(separator: ", "))
        .accessibilityIdentifier("spot-seat-\(seat.name)")
    }

    private func seatParts(_ seat: SpotRsvp, in spot: SpotCall) -> [String] {
        var parts = [seat.name]
        if seat.starter { parts.append("starter") }
        parts.append(SpotCallRules.hasJoined(seat, in: spot) ? "In" : "Hasn't joined")
        return parts
    }

    /// Pinned spot bar. One row when it fits: game, countdown, and seats beside the
    /// action. At large text it drops the game (the card and VoiceOver still name it)
    /// and caps its text at AX1, so it stays one thin row and the chat keeps the screen.
    private func activeCallBar(_ spot: SpotCall, now: Date) -> some View {
        let viewer = model.viewerId ?? model.profile?.id
        let action = viewer.flatMap {
            SpotCallRules.barAction(spot, viewerId: $0, ownerId: model.squad?.ownerId ?? $0, now: now)
        }
        let countdown = SpotCallRules.countdown(joinUntil: spot.joinUntil, now: now)
        let seats = "\(spot.filled)/\(spot.seatTotal)"
        return ViewThatFits(in: .horizontal) {
            HStack(alignment: .center, spacing: SQSpace.s) {
                VStack(alignment: .leading, spacing: 0) {
                    Text(spot.game)
                        .font(SQType.section)
                        .lineLimit(1)
                    HStack(spacing: SQSpace.s) {
                        barCountdown(countdown)
                        barSeats(seats)
                    }
                }
                .fixedSize()
                Spacer(minLength: SQSpace.s)
                if let action { barButton(action).fixedSize() }
            }
            HStack(alignment: .center, spacing: SQSpace.s) {
                barCountdown(countdown)
                barSeats(seats)
                Spacer(minLength: SQSpace.s)
                if let action { barButton(action).fixedSize() }
            }
            VStack(alignment: .leading, spacing: SQSpace.xs) {
                HStack(spacing: SQSpace.s) {
                    barCountdown(countdown)
                    barSeats(seats)
                }
                if let action { barButton(action) }
            }
        }
        // The bar is a thin pinned strip: its text stops growing at AX1 so the
        // countdown, seats, and action stay on one row at AX5 and the chat keeps
        // its room. The card in the chat shows the same call at full size, and
        // the bar's VoiceOver label still reads the whole call.
        .dynamicTypeSize(...DynamicTypeSize.accessibility1)
        .padding(.horizontal, SQSpace.m)
        .padding(.vertical, typeSize.isAccessibilitySize ? SQSpace.xs : SQSpace.s)
        .frame(maxWidth: .infinity, alignment: .leading)
        .sqSurface(.card, radius: SQRadius.m)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("\(spot.game), \(spot.filled) of \(spot.seatTotal), \(countdown) left")
        .accessibilityIdentifier("active-call-bar")
    }

    private func barCountdown(_ text: String) -> some View {
        Text(text)
            .sqTimerStyle(compact: true)
            .accessibilityIdentifier("active-call-countdown")
    }

    private func barSeats(_ text: String) -> some View {
        Text(text)
            .font(SQType.timerSmall)
            .foregroundStyle(SQColor.subtle)
            .lineLimit(1)
    }

    private func barButton(_ action: SpotBarAction) -> some View {
        Button(action.title) { Task { await runBar(action) } }
            .disabled(model.spotGate.busy)
            .accessibilityIdentifier(action.identifier)
            .accessibilityLabel(barLabel(action))
    }

    private func barLabel(_ action: SpotBarAction) -> String {
        switch action {
        case .join: return "Join the spot call"
        case .leave: return "Leave the spot call"
        case .lock: return "Lock the spot call"
        case .cancel: return "Cancel the spot call"
        }
    }

    private func runBar(_ action: SpotBarAction) async {
        switch action {
        case .join: await model.joinSpot()
        case .leave: await model.leaveSpot()
        case .lock: await model.lockSpot()
        case .cancel: await model.cancelSpot()
        }
    }

    private var composer: some View {
        VStack(alignment: .leading, spacing: SQSpace.xs) {
            if !model.photoDrafts.isEmpty || model.photoPreparing {
                ChatPhotoTray(photos: model.photoDrafts, preparing: model.photoPreparing) { model.removePhotoDraft($0) }
            }
            // Bottom-aligned so + / photo / Send stay beside the last line as the
            // field grows. The field grows to ChatComposerGrowth.maxLines and then
            // scrolls inside itself; at accessibility sizes it stays at two lines.
            HStack(alignment: .bottom) {
                composerPlus
                // Only when the server has photos (0035's column and 0034's bucket).
                if model.chatCaps.photos {
                    composerAttach
                }
                TextField(
                    model.photoDrafts.isEmpty ? "Message" : ChatPhotoCopy.captionPlaceholder,
                    text: Binding(get: { model.draft }, set: { model.draft = $0; model.draftEdited() }),
                    axis: .vertical
                )
                    .lineLimit(1...ChatComposerGrowth.maxLines(accessibilitySize: typeSize.isAccessibilitySize))
                    .textFieldStyle(.roundedBorder)
                    .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
                    .frame(minHeight: ChatComposerGrowth.minimumRowHeight)
                    // A vertical-axis field is found by its placeholder ("Message",
                    // or "Add a caption" with photos in the tray) only while it is
                    // empty; once it holds text the placeholder is gone from the
                    // accessibility tree. Keep the same name as the identifier and
                    // label so UI tests and VoiceOver find it either way.
                    .accessibilityIdentifier(model.photoDrafts.isEmpty ? "Message" : ChatPhotoCopy.captionPlaceholder)
                    .accessibilityLabel(model.photoDrafts.isEmpty ? "Message" : ChatPhotoCopy.captionPlaceholder)
                    .focused($composerFocused)
                Button("Send") {
                    SQHaptics.play(.tap)
                    if model.photoDrafts.isEmpty {
                        Task { await model.send() }
                    } else {
                        Task { await model.sendPhotos() }
                    }
                }
                .disabled(!ChatComposer.canSend(draft: model.draft, photos: model.photoDrafts.count, preparing: model.photoPreparing))
                // The composer is chrome, like the + and photo buttons beside it
                // (capped at xxxLarge): at AX5 a full-size Send and field made the
                // composer ~3 lines of huge text and left the chat under 40% of the
                // screen. VoiceOver still reads "Send" and the field.
                .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
                .frame(minHeight: ChatComposerGrowth.minimumRowHeight)
                .accessibilityIdentifier("send-message")
            }
            .frame(maxHeight: ChatComposerGrowth.heightCap(lineHeight: composerLine, accessibilitySize: typeSize.isAccessibilitySize))
            // A max-height frame is flexible, so the stack hands it all of its cap:
            // at AX5 that's ~200 pt of empty composer around a ~45 pt row, which left
            // the chat under 40% of the screen (testHeaderIsOneRowAtLargeText). The
            // row takes only the height it needs (still capped) at every size, so an
            // empty composer is one compact line and a long draft grows it, up to the cap.
            .fixedSize(horizontal: false, vertical: true)
        }
    }

    /// Add photos: the system photo picker (screenshots are in the library),
    /// up to four per message. DEBUG `-mock-photo-picks` skips the picker.
    @ViewBuilder
    private var composerAttach: some View {
        let room = max(0, ChatPhotoPath.maxPhotos - model.photoDrafts.count)
        #if DEBUG
        if model.debugPhotoPicks != nil {
            Button {
                SQHaptics.play(.tap)
                Task { await model.addDebugPhotos() }
            } label: { attachLabel }
            .disabled(room == 0 || model.photoPreparing)
            .accessibilityLabel(ChatPhotoCopy.addLabel)
            .accessibilityIdentifier("chat-attach")
        } else {
            attachPicker(room: room)
        }
        #else
        attachPicker(room: room)
        #endif
    }

    private func attachPicker(room: Int) -> some View {
        PhotosPicker(
            selection: $pickedPhotos,
            maxSelectionCount: max(1, room),
            selectionBehavior: .ordered,
            matching: .images,
            photoLibrary: .shared()
        ) { attachLabel }
        .disabled(room == 0 || model.photoPreparing)
        .accessibilityLabel(ChatPhotoCopy.addLabel)
        .accessibilityIdentifier("chat-attach")
        .onChange(of: pickedPhotos) { _, items in
            guard !items.isEmpty else { return }
            pickedPhotos = []
            Task {
                var images: [Data] = []
                for item in items {
                    if let data = try? await item.loadTransferable(type: Data.self) { images.append(data) }
                }
                if images.count < items.count { model.showToast(ChatPhotoCopy.unreadable) }
                await model.addPickedPhotos(images)
            }
        }
    }

    private var attachLabel: some View {
        Image(systemName: "photo.on.rectangle.angled")
            .font(.title3.weight(.semibold))
            .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
            .foregroundStyle(SQColor.signal)
            .frame(minWidth: 44, minHeight: 44)
            .contentShape(Rectangle())
    }

    /// The + menu: Game on (`/spots` does the same), schedule a session, side threads,
    /// search messages, shared photos.
    private var composerPlus: some View {
        Menu {
            Button {
                SQHaptics.play(.tap)
                model.openGameOn()
            } label: {
                Label(GameOnCopy.button, systemImage: "gamecontroller.fill")
            }
            .accessibilityIdentifier("composer-game-on")
            Button {
                SQHaptics.play(.tap)
                model.openPlaySessions(schedule: true)
            } label: {
                Label(PlaySessionCopy.schedule, systemImage: "calendar")
            }
            .accessibilityIdentifier("composer-schedule-session")
            Button {
                SQHaptics.play(.tap)
                model.openSideThreadList()
            } label: {
                Label(SideThreadCopy.listTitle, systemImage: "bubble.left.and.bubble.right")
            }
            .accessibilityIdentifier("composer-side-threads")
            Button {
                SQHaptics.play(.tap)
                chatTools = .search
            } label: {
                Label(ChatSearchCopy.menuSearch, systemImage: "magnifyingglass")
            }
            .accessibilityIdentifier("composer-search")
            Button {
                SQHaptics.play(.tap)
                chatTools = .photos
            } label: {
                Label(ChatSearchCopy.menuPhotos, systemImage: "photo.on.rectangle")
            }
            .accessibilityIdentifier("composer-shared-photos")
        } label: {
            Image(systemName: "plus.circle.fill")
                .font(.title2.weight(.semibold))
                .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
                .foregroundStyle(SQColor.signal)
                .frame(minWidth: 44, minHeight: 44)
                .contentShape(Rectangle())
        }
        .accessibilityLabel("More")
        .accessibilityHint("Game on, schedule a session, side threads, search, or shared photos")
        .accessibilityIdentifier("composer-plus")
    }

    private var membershipSheet: some View {
        let ownerId = model.profile?.id ?? model.viewerId
        let isOwner = model.squad?.ownerId == ownerId
        return ScrollView {
            VStack(alignment: .leading, spacing: SQSpace.m) {
                VStack(alignment: .leading, spacing: SQSpace.xs) {
                    Text("Members")
                        .font(.title2.weight(.semibold))
                        .foregroundStyle(SQColor.ink)
                        .accessibilityAddTraits(.isHeader)
                    Text(model.squad.map { SquadTitle.line(name: $0.name, memberCount: $0.members.count) } ?? "You're not in a group yet.")
                        .font(SQType.detail)
                        .foregroundStyle(SQColor.subtle)
                        .accessibilityIdentifier("squad-count")
                }
                if !model.status.isEmpty {
                    Text(model.status)
                        .font(.footnote)
                        .foregroundStyle(model.membershipIsError ? SQColor.danger : SQColor.muted)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("membership-status")
                }
                // First, so voice and side threads are on the first screen even at
                // the largest text size; the rest of the panel is set-up.
                if model.squad != nil {
                    SQCardSurface {
                        VStack(alignment: .leading, spacing: SQSpace.s) {
                            panelHeading("Voice and side threads")
                            VoiceRoomPillButton(voice: model.voicePill) {
                                afterPanel = .voice
                                showMembers = false
                            }
                            .frame(minHeight: 44)
                            Button {
                                showMembers = false
                                model.openSideThreadList()
                            } label: {
                                Text("Open side threads")
                                    .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                            }
                            .accessibilityHint("Your side groups and direct messages")
                            .accessibilityIdentifier("panel-side-threads")
                        }
                    }
                }
                SQCardSurface {
                    VStack(alignment: .leading, spacing: SQSpace.s) {
                        panelHeading("Join with a code")
                        joinControls
                    }
                }
                if let squad = model.squad {
                    SQCardSurface {
                        VStack(alignment: .leading, spacing: SQSpace.s) {
                            panelHeading("In the group")
                            if squad.members.isEmpty {
                                Text("No members yet.")
                                    .accessibilityIdentifier("members-empty")
                            }
                            ForEach(squad.members) { member in
                                memberRow(member, isOwner: isOwner)
                                    .padding(.vertical, SQSpace.xs)
                            }
                            if model.leaveAvailable {
                                Divider()
                                leaveControls(squad: squad, isOwner: isOwner)
                            }
                            if let line = LeaveAvailabilityCopy.line(isOwner: isOwner, leaveShown: model.leaveAvailable) {
                                Text(line)
                                    .font(.footnote)
                                    .foregroundStyle(SQColor.muted)
                                    .fixedSize(horizontal: false, vertical: true)
                                    .accessibilityIdentifier("leave-unavailable")
                            }
                        }
                    }
                }
                if model.squad != nil {
                    SQCardSurface {
                        VStack(alignment: .leading, spacing: SQSpace.s) {
                            panelHeading("Invite")
                            InviteShareSection(model: model)
                        }
                    }
                }
                if isOwner {
                    SQCardSurface {
                        VStack(alignment: .leading, spacing: SQSpace.s) {
                            panelHeading("Rename")
                            renameControls
                        }
                    }
                }
                profileSection
                SQCardSurface {
                    VStack(alignment: .leading, spacing: SQSpace.s) {
                        panelHeading("Account")
                        Text(model.email)
                            .font(.footnote)
                            .foregroundStyle(SQColor.muted)
                            .accessibilityIdentifier("panel-email")
                        Button(role: .destructive) {
                            afterPanel = .signOut
                            showMembers = false
                        } label: {
                            Text("Sign out")
                                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                        }
                        .accessibilityLabel("Sign out")
                        .accessibilityIdentifier("account")
                    }
                }
                if !model.notes.isEmpty {
                    notes
                        .padding(.horizontal, SQSpace.xs)
                        .accessibilityIdentifier("panel-notes")
                }
            }
            .padding(SQSpace.l)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .scrollDismissesKeyboard(.interactively)
        .background(SQColor.surface0)
        .presentationBackground(SQColor.surface0)
        .presentationDetents([.large])
        .presentationDragIndicator(.visible)
        .adoptingLaunchDynamicType()
        .onAppear {
            model.renameDraft = model.squad?.name ?? ""
            Task {
                await model.probeLeave()
                if isOwner {
                    await model.probeRename()
                }
            }
        }
    }

    private func memberRow(_ member: SquadMemberRecord, isOwner: Bool) -> some View {
        HStack(alignment: .center, spacing: SQSpace.s) {
            MemberAvatar(url: model.photoURL(for: member.id), name: member.displayName, size: 32)
            memberDetail(member, isOwner: isOwner)
        }
    }

    @ViewBuilder
    private func memberDetail(_ member: SquadMemberRecord, isOwner: Bool) -> some View {
        let title = member.isOwner ? "\(member.displayName) · Owner" : member.displayName
        let nameLabel = member.isOwner ? "\(member.displayName), owner" : member.displayName
        if isOwner && !member.isOwner {
            ViewThatFits(in: .horizontal) {
                memberLine(title: title, label: nameLabel, member: member, stacked: false)
                memberLine(title: title, label: nameLabel, member: member, stacked: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        } else {
            Text(title)
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityLabel(nameLabel)
        }
    }

    private func memberLine(title: String, label: String, member: SquadMemberRecord, stacked: Bool) -> some View {
        let name = Text(title)
            .lineLimit(2)
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityLabel(label)
        let remove = removeButton(member)
        return Group {
            if stacked {
                VStack(alignment: .leading, spacing: SQSpace.xs) {
                    name
                    remove.frame(maxWidth: .infinity, alignment: .leading)
                }
            } else {
                HStack(alignment: .firstTextBaseline) {
                    name.layoutPriority(1)
                    Spacer(minLength: SQSpace.s)
                    remove.fixedSize(horizontal: true, vertical: false)
                }
            }
        }
    }

    private func removeButton(_ member: SquadMemberRecord) -> some View {
        Button {
            Task { await model.removeMember(member) }
        } label: {
            Text("Remove \(member.displayName)")
                .lineLimit(1)
                .minimumScaleFactor(0.65)
        }
        .disabled(model.busy)
        .accessibilityIdentifier("remove-\(member.displayName)")
        .accessibilityLabel("Remove \(member.displayName)")
    }

    private func leaveControls(squad: SquadRecord, isOwner: Bool) -> some View {
        let me = model.profile?.id ?? model.viewerId
        let others = squad.members.filter { !$0.isOwner }
        return VStack(alignment: .leading, spacing: SQSpace.s) {
            if me != nil {
                Button("Leave") { confirmLeave = true }
                    .disabled(model.busy)
                    .accessibilityIdentifier("leave-squad")
                    .accessibilityLabel(isOwner && squad.members.count > 1 ? "Leave and transfer ownership" : "Leave the group")
                if confirmLeave {
                    if isOwner && squad.members.count > 1 {
                        if MembershipPrompt.shows(selected: model.transferTo) {
                            Text(MembershipPrompt.transfer)
                                .font(.footnote)
                                .foregroundStyle(SQColor.muted)
                                .accessibilityIdentifier("transfer-prompt")
                        }
                        ForEach(others) { member in
                            Button(model.transferTo == member.id ? "Next owner \(member.displayName)" : "Transfer to \(member.displayName)") {
                                model.transferTo = member.id
                                model.status = MembershipPrompt.status(afterSelecting: model.status)
                                if model.status.isEmpty { model.membershipIsError = false }
                            }
                            .disabled(model.busy)
                            .accessibilityIdentifier("transfer-\(member.displayName)")
                            .accessibilityLabel(model.transferTo == member.id ? "Next owner \(member.displayName), selected" : "Transfer to \(member.displayName)")
                        }
                    }
                    Text("Leave the group?")
                        .font(.headline)
                        .accessibilityAddTraits(.isHeader)
                        .accessibilityIdentifier("confirm-leave-title")
                    Text("You can join again with a code.")
                        .font(.footnote)
                        .foregroundStyle(SQColor.muted)
                    Button(model.busy ? "Leaving…" : "Leave group") {
                        Task {
                            await model.leaveSquad()
                            if model.squad == nil {
                                confirmLeave = false
                                showMembers = false
                            }
                        }
                    }
                    .disabled(model.busy)
                    .accessibilityIdentifier("confirm-leave")
                    .accessibilityLabel("Confirm leaving the group")
                    Button("Stay") { confirmLeave = false }
                        .disabled(model.busy)
                        .accessibilityIdentifier("cancel-leave")
                }
            }
        }
    }

    /// Profile moved off the home screen into the squad panel.
    @ViewBuilder
    private var profileSection: some View {
        if model.profile != nil {
            SQCardSurface {
                VStack(alignment: .leading, spacing: SQSpace.s) {
                    Text("Your profile")
                        .font(SQType.section)
                        .accessibilityAddTraits(.isHeader)
                        .accessibilityIdentifier("profile-heading")
                    if model.avatarReady {
                        ProfilePhotoRow(model: model)
                    }
                    TextField("Display name", text: Binding(get: { model.displayName }, set: { model.displayName = $0 }))
                        .textFieldStyle(.roundedBorder)
                        .accessibilityIdentifier("profile-name")
                    TextField("Default game", text: Binding(get: { model.defaultGame }, set: { model.defaultGame = $0 }))
                        .textFieldStyle(.roundedBorder)
                        .accessibilityIdentifier("profile-game")
                    profileGamesEditor
                    if !model.gamesEditor.error.isEmpty {
                        Text(model.gamesEditor.error)
                            .font(SQType.label)
                            .foregroundStyle(SQColor.danger)
                            .fixedSize(horizontal: false, vertical: true)
                            .accessibilityIdentifier("profile-games-error")
                    }
                    Button("Save profile") { Task { await model.saveProfile() } }
                        .disabled(model.busy || model.gamesEditor.saving)
                        .accessibilityIdentifier("save-profile")
                    if !model.gamesEditor.message.isEmpty {
                        Text(model.gamesEditor.message)
                            .font(SQType.label)
                            .foregroundStyle(SQColor.muted)
                            .fixedSize(horizontal: false, vertical: true)
                            .accessibilityIdentifier("profile-saved")
                    }
                }
            }
            .task { await model.loadProfileGames() }
        }
    }

    /// Games you play, the default first. Editing waits for the list to load.
    @ViewBuilder
    private var profileGamesEditor: some View {
        let editor = model.gamesEditor
        Text("Games you play")
            .font(SQType.label)
            .foregroundStyle(SQColor.muted)
            .accessibilityAddTraits(.isHeader)
            .accessibilityIdentifier("profile-games-heading")
        switch editor.load {
        case .idle, .loading:
            HStack(spacing: SQSpace.s) {
                ProgressView()
                Text(ProfileGamesEditor.loadingText)
                    .font(SQType.label)
                    .foregroundStyle(SQColor.muted)
            }
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("profile-games-loading")
        case .failed(let message):
            VStack(alignment: .leading, spacing: SQSpace.xs) {
                Text(message)
                    .font(SQType.label)
                    .foregroundStyle(SQColor.danger)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("profile-games-load-error")
                Button("Try again") { Task { await model.loadProfileGames() } }
                    .accessibilityIdentifier("profile-games-retry")
            }
        case .loaded:
            if editor.showsEmpty {
                Text(ProfileGamesEditor.emptyText)
                    .font(SQType.label)
                    .foregroundStyle(SQColor.muted)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("profile-games-empty")
            }
            ForEach(ProfileGamesEditor.ordered(editor.games, defaultGame: model.defaultGame), id: \.self) { game in
                profileGameRow(game)
            }
            HStack(spacing: SQSpace.s) {
                TextField("Add a game", text: Binding(get: { model.gamesEditor.entry }, set: { model.gamesEditor.entry = $0 }))
                    .textFieldStyle(.roundedBorder)
                    .submitLabel(.done)
                    .onSubmit { model.addProfileGame() }
                    .accessibilityIdentifier("profile-add-game")
                Button("Add") { model.addProfileGame() }
                    .disabled(!editor.canEdit)
                    .accessibilityLabel("Add game")
                    .accessibilityIdentifier("profile-add-game-button")
            }
            if !editor.suggestions.isEmpty, editor.games.count < 4 {
                WrapLayout(spacing: SQSpace.s) {
                    ForEach(editor.suggestions, id: \.self) { game in
                        Button(game) { model.addSuggestedProfileGame(game) }
                            .font(SQType.label)
                            .buttonStyle(.bordered)
                            .disabled(!editor.canEdit)
                            .accessibilityLabel("Add \(game)")
                            .accessibilityIdentifier("profile-suggest-\(game)")
                    }
                }
            }
            if let note = editor.home?.note {
                Text(note)
                    .font(SQType.label)
                    .foregroundStyle(SQColor.muted)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("profile-games-note")
            }
        }
    }

    private func profileGameRow(_ game: String) -> some View {
        let isDefault = ProfileGamesEditor.isDefault(game, defaultGame: model.defaultGame)
        let buttons = HStack(spacing: SQSpace.s) {
            if !isDefault {
                Button("Make default") { model.makeDefaultGame(game) }
                    .font(SQType.label)
                    .disabled(!model.gamesEditor.canEdit)
                    .accessibilityLabel("Make \(game) the default game")
                    .accessibilityIdentifier("profile-default-\(game)")
            }
            Button {
                model.removeProfileGame(game)
            } label: {
                Image(systemName: "xmark")
                    .font(SQType.label)
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .foregroundStyle(SQColor.muted)
            .disabled(!model.gamesEditor.canEdit)
            .accessibilityLabel("Remove \(game)")
            .accessibilityIdentifier("profile-remove-\(game)")
        }
        let name = Text(isDefault ? "\(game) · default" : game)
            .font(SQType.body)
            .foregroundStyle(SQColor.ink)
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityLabel(ProfileGamesEditor.rowLabel(game, defaultGame: model.defaultGame))
        return ViewThatFits(in: .horizontal) {
            HStack(alignment: .center, spacing: SQSpace.s) {
                name.frame(maxWidth: .infinity, alignment: .leading)
                buttons
            }
            VStack(alignment: .leading, spacing: SQSpace.xs) {
                name
                buttons
            }
        }
        .padding(.leading, SQSpace.m)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(SQColor.surface2, in: RoundedRectangle(cornerRadius: SQRadius.m, style: .continuous))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("profile-games-row-\(game)")
    }

    private func panelHeading(_ title: String) -> some View {
        Text(title)
            .font(SQType.section)
            .foregroundStyle(SQColor.ink)
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityAddTraits(.isHeader)
    }

    private var renameControls: some View {
        VStack(alignment: .leading, spacing: SQSpace.s) {
            if RenameAccess.showsControl(isOwner: true, available: model.renameAvailable) {
                TextField("Group name", text: Binding(get: { model.renameDraft }, set: { model.renameDraft = $0 }))
                    .textFieldStyle(.roundedBorder)
                    .accessibilityIdentifier("rename-field")
                Button("Rename") { Task { await model.renameSquad() } }
                    .disabled(model.busy)
                    .accessibilityIdentifier("rename-squad")
                    .accessibilityLabel("Rename the group")
            }
            if RenameAccess.showsUnavailable(isOwner: true, available: model.renameAvailable) {
                Text(RenameAccess.unavailable)
                    .font(.footnote)
                    .foregroundStyle(SQColor.muted)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("rename-unavailable")
            }
        }
    }

    private var joinControls: some View {
        VStack(alignment: .leading, spacing: SQSpace.s) {
            TextField("Invite code", text: Binding(get: { model.joinCode }, set: { model.joinCode = $0 }))
                .textFieldStyle(.roundedBorder)
                .textInputAutocapitalization(.characters)
                .accessibilityIdentifier("join-code")
            Button("Join") { Task { await model.joinSquad() } }
                .disabled(model.busy)
                .accessibilityIdentifier("join-squad")
        }
    }

    private var viewerForChat: UUID? { model.chatViewerId }

    /// One message: group header, reply quote, bubble, reaction chips, then the
    /// delivery caption or seen line. Yours sit on the trailing side in the accent
    /// color; everyone else's on the leading side with their name and avatar once
    /// per run. Long-press for reactions, Reply, Copy, and Retry; double-tap or
    /// React (or + under the chips) opens the emoji row.
    private func messageRow(_ bubble: ChatBubble) -> some View {
        #if DEBUG
        HangProbe.mark(.rowBuild)
        #endif
        let entry = bubble.entry
        // An unsent message's reactions are gone with it.
        let chipsForRow = entry.isUnsent ? [] : ChatReactions.chips(marks: model.board.marks, messageId: entry.id, viewerId: viewerForChat)
        let actions = ChatAction.available(for: entry, repliesAvailable: model.chatCaps.replies, bumpsAvailable: model.chatCaps.bumps, unsendAvailable: model.chatCaps.unsend, mine: bubble.mine)
        let links = entry.isUnsent ? [] : ChatLinkDetector.cards(in: linkText(entry))
        let highlighted = model.highlightedMessage == entry.id
        let trailing = bubble.side == .trailing
        let edge: HorizontalAlignment = trailing ? .trailing : .leading
        let frameEdge: Alignment = trailing ? .trailing : .leading
        return HStack(alignment: .top, spacing: SQSpace.s) {
            if trailing {
                Spacer(minLength: ChatRowMetrics.gutter)
            } else {
                ChatSenderAvatar(initial: bubble.initial, visible: bubble.showsAvatar)
            }
            VStack(alignment: edge, spacing: 2) {
                if bubble.startsGroup {
                    ChatGroupHeader(name: bubble.senderName, time: bubble.time, mine: bubble.mine)
                }
                if let reply = bubble.reply {
                    ChatReplyQuoteView(quote: reply) {
                        Task { await model.openReplied(reply.id) }
                    }
                }
                // The bubble shape itself is the accessibility element (a button), so
                // its frame is the bubble, not the full-width row around it. A SwiftUI
                // Button here reported the row's frame on device and simulator.
                bubbleBody(bubble)
                    // The original a bump card jumped to, for a few seconds.
                    .overlay {
                        if highlighted {
                            RoundedRectangle(cornerRadius: 18, style: .continuous)
                                .stroke(SQColor.accent, lineWidth: 3)
                        }
                    }
                    .contentShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
                    .contentShape(.contextMenuPreview, RoundedRectangle(cornerRadius: 18, style: .continuous))
                    // On the bubble, not the row: the long-press lifts just the bubble, and no
                    // row-wide menu host wraps the bubble's accessibility element.
                    // An unsent placeholder has no menu at all.
                    .contextMenu { if !entry.isUnsent { messageMenu(entry.id, actions: actions) } }
                    .onTapGesture {
                        if !entry.isUnsent { model.selectedMessage = entry.id }
                        toggleTimestamp(entry)
                    }
                    .accessibilityElement(children: .ignore)
                    .accessibilityAddTraits(entry.isUnsent ? [] : .isButton)
                    .accessibilityLabel(ChatSpeech.bubble(bubble))
                    .accessibilityValue(highlighted ? ChatBumpJump.highlightedValue : (entry.isUnsent ? ChatUnsend.placeholderIdentifier : photoValue(entry)))
                    // A photo opens full screen; VoiceOver's double-tap does the same.
                    .accessibilityHint(entry.kind == .photo ? "Opens the photo" : "")
                    // Not spoken; lets UI tests read sender grouping without measuring gaps.
                    .accessibilityIdentifier(ChatSeed.bubbleIdentifier(for: entry.id, startsGroup: bubble.startsGroup))
                    .accessibilityAction {
                        if entry.isUnsent { return }
                        if entry.kind == .photo { model.openPhoto(entry.id, index: 0) } else {
                            model.selectedMessage = entry.id
                            toggleTimestamp(entry)
                        }
                    }
                    .accessibilityActions {
                        ForEach(actions, id: \.title) { action in
                            Button(action.title) { run(action, on: entry.id) }
                        }
                    }
                    // Swipe right to reply (ChatSwipeReply), after the accessibility modifiers
                    // so the bubble's element frame is the bubble alone, not the pull arrow.
                    // The drag is a UIKit pan on the list's scroll view that fails unless it's
                    // a clear rightward swipe starting on this bubble, so scrolling is never
                    // competed with. Same reply state as the long-press Reply.
                    .modifier(ChatSwipeReplyBubble(
                        controller: model.swipeReply,
                        id: entry.id,
                        enabled: actions.contains(.reply)
                    ) {
                        run(.reply, on: entry.id)
                    })
                // Each link is its own accessible button with the link trait, because
                // VoiceOver can't reach links inside the bubble's single element.
                if !links.isEmpty {
                    VStack(alignment: edge, spacing: SQSpace.xs) {
                        ForEach(links) { link in
                            ChatLinkCard(link: link, mine: bubble.mine) { model.openLink(link.url) }
                        }
                    }
                    .padding(.top, 2)
                }
                // Tap a text bubble to show when it was sent (and how it went, on yours).
                // A sibling under the bubble, so the bubble's own frame stays the bubble.
                if revealedTimestamp == entry.id, ChatBubbleTimestamp.isRevealable(kind: entry.kind, unsent: entry.isUnsent) {
                    ChatBubbleTimestampLine(
                        id: entry.id,
                        text: ChatBubbleTimestamp.label(sentAt: entry.sentAt, delivery: entry.delivery, mine: bubble.mine, now: Date(), clock: .current)
                    )
                    .transition(MotionPolicy.current(systemReduceMotion: systemReduceMotion).appearTransition)
                }
                if !chipsForRow.isEmpty {
                    ChipFlow(spacing: SQSpace.xs, alignment: edge) {
                        ForEach(chipsForRow) { chip in
                            ChatReactionChipButton(chip: chip) {
                                Task { await model.tap(chip.tapback, on: entry.id) }
                            }
                        }
                        if actions.contains(.react) {
                            ChatAddReactionButton {
                                model.selectedMessage = entry.id
                                model.reacting = true
                            }
                        }
                    }
                    .accessibilityElement(children: .contain)
                    .accessibilityIdentifier(ChatSeed.reactionsIdentifier(for: entry.id))
                    .padding(.top, 2)
                }
                // One line: upload progress while a photo goes up, then the delivery
                // caption. It was two views (a progress line removed while "Sending…"
                // turned into "Sent"), and the accessibility tree could catch "Sent"
                // with the progress line not yet gone. One element can't disagree.
                if let status = ChatStatusLine.make(kind: entry.kind, delivery: entry.delivery, upload: model.photoUploads[entry.id], caption: bubble.caption) {
                    Text(status.text)
                        .font(SQType.micro)
                        .foregroundStyle(entry.delivery == .failed ? SQColor.danger : SQColor.subtle)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityValue(status.value)
                        .accessibilityIdentifier(status.identifier)
                }
                if let seen = bubble.seen {
                    Text(seen)
                        .font(SQType.micro)
                        .foregroundStyle(SQColor.subtle)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("seen-by")
                }
                if model.selectedMessage == entry.id, actions.contains(.react), !model.reacting {
                    Button { model.reacting = true } label: {
                        Text("React")
                            .frame(minWidth: 44, minHeight: 44, alignment: frameEdge)
                            .contentShape(Rectangle())
                    }
                    .accessibilityIdentifier("react")
                }
                if model.reacting, model.selectedMessage == entry.id {
                    reactionChoices(entry.id, alignment: edge)
                }
                if entry.delivery == .failed {
                    // The frame sits on the label, not the Button, so the hit target and
                    // the accessibility frame are both at least 44 pt tall.
                    Button { Task { await model.retry(entry.id) } } label: {
                        Text("Retry")
                            .font(SQType.label)
                            .frame(minWidth: 44, minHeight: 44, alignment: frameEdge)
                            .contentShape(Rectangle())
                    }
                    .accessibilityIdentifier("retry-send")
                    .accessibilityLabel("Retry sending")
                }
            }
            .frame(maxWidth: .infinity, alignment: frameEdge)
            if !trailing {
                Spacer(minLength: ChatRowMetrics.gutter)
            }
        }
        .padding(.top, bubble.startsGroup ? SQSpace.s : 0)
        .padding(.bottom, bubble.endsGroup ? SQSpace.xs : 0)
        .frame(maxWidth: .infinity, minHeight: 44, alignment: frameEdge)
        // The row's taps live on a background layer beside the bubble, not on the row
        // itself. A tap gesture on the row made SwiftUI give its full-row frame to the
        // single accessible element inside (the bubble), so chat.bubble.* reported the
        // row's frame. Only a row with several accessible children (the latest, with
        // Sent and Seen by) escaped. Seen on the iOS 26.2 simulator: with the gestures
        // here every bubble reports its own frame. A tap or double tap beside a short
        // bubble still picks the message or opens the emoji row, as before.
        .background {
            Color.clear
                .contentShape(Rectangle())
                .onTapGesture(count: 2) {
                    guard actions.contains(.react) else { return }
                    model.selectedMessage = entry.id
                    model.reacting = true
                }
                .onTapGesture {
                    model.selectedMessage = entry.id
                    toggleTimestamp(entry)
                }
                .accessibilityHidden(true)
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(ChatSeed.rowIdentifier(for: entry.id))
    }

    /// Tap a text bubble: its time line shows; tap it again and it hides; tap another and it moves.
    private func toggleTimestamp(_ entry: ChatEntry) {
        guard ChatBubbleTimestamp.isRevealable(kind: entry.kind, unsent: entry.isUnsent) else { return }
        withMotion(.current(systemReduceMotion: systemReduceMotion), .appear) {
            revealedTimestamp = ChatBubbleTimestamp.toggled(current: revealedTimestamp, tapped: entry.id)
        }
    }

    @ViewBuilder
    private func messageMenu(_ id: UUID, actions: [ChatAction]) -> some View {
        if actions.contains(.react) {
            Section {
                ForEach(Tapback.allCases) { reaction in
                    Button(reaction.spoken) { Task { await model.tap(reaction, on: id) } }
                }
            }
        }
        Section {
            if actions.contains(.reply) {
                Button { run(.reply, on: id) } label: { Label("Reply", systemImage: "arrowshape.turn.up.left") }
            }
            if actions.contains(.bump) {
                Button { run(.bump, on: id) } label: { Label("Bump", systemImage: "arrow.up.circle") }
            }
            Button { run(.copy, on: id) } label: { Label("Copy", systemImage: "doc.on.doc") }
            if actions.contains(.retry) {
                Button { run(.retry, on: id) } label: { Label("Retry sending", systemImage: "arrow.clockwise") }
            }
        }
        if actions.contains(.unsend) {
            Section {
                Button(role: .destructive) { run(.unsend, on: id) } label: {
                    Label(ChatUnsend.action, systemImage: "arrow.uturn.backward")
                }
            }
        }
    }

    /// The text links are found in: a photo's caption, or a text message's body.
    private func linkText(_ entry: ChatEntry) -> String {
        switch entry.kind {
        case .photo: ChatPhotoCopy.caption(body: entry.body) ?? ""
        case .bump: ""
        default: entry.body
        }
    }

    /// A text message's bubble, or a photo message's photos with the caption under them.
    @ViewBuilder
    private func bubbleBody(_ bubble: ChatBubble) -> some View {
        let entry = bubble.entry
        if entry.isUnsent {
            ChatUnsentBubble(text: bubble.placeholder)
        } else if entry.kind == .photo, !entry.attachments.isEmpty {
            VStack(alignment: .leading, spacing: 0) {
                ChatPhotoGrid(
                    attachments: entry.attachments,
                    upload: entry.delivery == .sending ? model.photoUploads[entry.id] : nil,
                    failed: entry.delivery == .failed,
                    load: { path in try await model.photoData(path) },
                    report: { path, state in model.photoLoad(path, state) },
                    onOpen: { index in model.openPhoto(entry.id, index: index) }
                )
                if let caption = ChatPhotoCopy.caption(body: entry.body) {
                    ChatLinkedText(runs: ChatMentions.runs(in: caption, members: model.mentionPeople), ink: bubbleInk(bubble), mentionInk: mentionInk(bubble))
                        .environment(\.openURL, OpenURLAction { url in model.openLink(url); return .handled })
                        .font(SQType.body)
                        .tint(bubbleInk(bubble))
                        .multilineTextAlignment(.leading)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.horizontal, SQSpace.m)
                        .padding(.vertical, SQSpace.s)
                        .frame(maxWidth: ChatPhotoGrid.width, alignment: .leading)
                }
            }
            .frame(minHeight: 44)
            .background(bubbleFill(bubble), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        } else {
            ChatLinkedText(runs: ChatMentions.runs(in: entry.body, members: model.mentionPeople), ink: bubbleInk(bubble), mentionInk: mentionInk(bubble))
                .environment(\.openURL, OpenURLAction { url in model.openLink(url); return .handled })
                .font(SQType.body)
                .tint(bubbleInk(bubble))
                .multilineTextAlignment(.leading)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, SQSpace.m)
                .padding(.vertical, SQSpace.s)
                .frame(minHeight: 44)
                .background(bubbleFill(bubble), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        }
    }

    /// A photo bubble's accessibility value: how its photos are loading.
    private func photoValue(_ entry: ChatEntry) -> String {
        guard entry.kind == .photo else { return "" }
        return ChatPhotoLoad.summary(entry.attachments.map { model.photoLoads[$0.path] })
    }

    private func bubbleFill(_ bubble: ChatBubble) -> Color {
        guard bubble.mine else { return SQColor.theirs }
        return bubble.entry.delivery == .failed ? SQColor.mine.opacity(0.55) : SQColor.mine
    }

    private func bubbleInk(_ bubble: ChatBubble) -> Color {
        if bubble.mine { return .white }
        return bubble.entry.delivery == .failed ? SQColor.muted : SQColor.ink
    }

    /// Mentions stay bold on both bubble fills: white on yours, accent on theirs.
    private func mentionInk(_ bubble: ChatBubble) -> Color {
        bubble.mine ? .white : SQColor.accent
    }

    private func run(_ action: ChatAction, on id: UUID) {
        switch action {
        case .react:
            model.selectedMessage = id
            model.reacting = true
        case .reply:
            model.startReply(id)
            composerFocused = true
        case .bump:
            Task { await model.bump(id) }
        case .copy:
            model.copy(id)
        case .retry:
            Task { await model.retry(id) }
        case .unsend:
            model.askUnsend(id)
        }
    }

    private func bumpActions(_ bubble: ChatBubble) -> [ChatAction] {
        ChatAction.available(for: bubble.entry, repliesAvailable: model.chatCaps.replies, bumpsAvailable: model.chatCaps.bumps, unsendAvailable: model.chatCaps.unsend, mine: bubble.mine)
    }

    /// A bump: "Name bumped a message" over a quote of the original, centred in
    /// the thread like an event rather than on either side. Tap jumps to the
    /// original (paging back for it); VoiceOver reads it as one button. Yours
    /// shows Sending…, Not delivered and Retry like a message.
    private func bumpRow(_ bubble: ChatBubble, card: ChatBumpCard) -> some View {
        let entry = bubble.entry
        let shape = RoundedRectangle(cornerRadius: SQRadius.l, style: .continuous)
        // Someone else's bump that just landed, or the card a push just opened:
        // outlined in the accent for a few seconds so it reads as "look here".
        let fresh = model.freshBumps.contains(entry.id)
        let highlighted = model.highlightedMessage == entry.id
        let outlined = fresh || highlighted
        return VStack(alignment: .center, spacing: 2) {
            Button {
                Task { await model.openBumped(card.originalId) }
            } label: {
                VStack(alignment: .leading, spacing: SQSpace.xs) {
                    HStack(alignment: .firstTextBaseline, spacing: SQSpace.xs) {
                        Image(systemName: "arrow.up.circle.fill")
                            .foregroundStyle(SQColor.accent)
                        Text(card.title)
                            .font(SQType.label)
                            .foregroundStyle(SQColor.ink)
                            .fixedSize(horizontal: false, vertical: true)
                        Spacer(minLength: SQSpace.xs)
                        Text(bubble.time)
                            .font(SQType.micro)
                            .foregroundStyle(SQColor.subtle)
                    }
                    Text(card.quote)
                        .font(SQType.body)
                        .foregroundStyle(SQColor.muted)
                        .lineLimit(4)
                        .multilineTextAlignment(.leading)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.leading, SQSpace.s)
                        .overlay(alignment: .leading) {
                            Capsule().fill(SQColor.accent).frame(width: 3)
                        }
                }
                .padding(SQSpace.m)
                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                .background(outlined ? SQColor.accent.opacity(0.14) : SQColor.surface2, in: shape)
                .background(SQColor.surface2, in: shape)
                .overlay { shape.stroke(outlined ? SQColor.accent : SQColor.hairline, lineWidth: outlined ? 3 : 1) }
                .opacity(entry.delivery == .failed ? 0.6 : 1)
                .contentShape(shape)
                .animation(MotionPolicy.current(systemReduceMotion: systemReduceMotion).movesContent ? .easeOut(duration: 0.25) : nil, value: outlined)
            }
            .buttonStyle(.plain)
            .accessibilityElement(children: .ignore)
            .accessibilityAddTraits(.isButton)
            .accessibilityLabel(ChatSpeech.bubble(bubble))
            .accessibilityValue(ChatBumpArrival.value(highlighted: highlighted, fresh: fresh))
            .accessibilityHint(card.hint)
            .accessibilityIdentifier(ChatBumpJump.cardIdentifier)
            // Your own bump can be unsent too (long-press, or a VoiceOver action).
            .contextMenu {
                if bumpActions(bubble).contains(.unsend) { messageMenu(entry.id, actions: [.unsend]) }
            }
            .accessibilityActions {
                ForEach(bumpActions(bubble), id: \.title) { action in
                    Button(action.title) { run(action, on: entry.id) }
                }
            }
            if let caption = bubble.caption {
                Text(caption)
                    .font(SQType.micro)
                    .foregroundStyle(entry.delivery == .failed ? SQColor.danger : SQColor.subtle)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .trailing)
                    .accessibilityIdentifier("delivery-caption")
            }
            if entry.delivery == .failed {
                Button { Task { await model.retry(entry.id) } } label: {
                    Text("Retry")
                        .font(SQType.label)
                        .frame(minWidth: 44, minHeight: 44, alignment: .trailing)
                        .contentShape(Rectangle())
                }
                .frame(maxWidth: .infinity, alignment: .trailing)
                .accessibilityIdentifier("retry-send")
                .accessibilityLabel("Retry sending")
            }
        }
        .padding(.horizontal, SQSpace.l)
        .padding(.vertical, SQSpace.xs)
        .frame(maxWidth: .infinity, minHeight: 44, alignment: .center)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(ChatSeed.rowIdentifier(for: entry.id))
    }

    /// The emoji row: one 44 pt button per reaction, on the bubble's side, wrapping
    /// at large text. Your current one is selected; picking it again takes it back.
    /// Picking closes the row.
    private func reactionChoices(_ id: UUID, alignment: HorizontalAlignment) -> some View {
        let options = ChatReactions.options(marks: model.board.marks, messageId: id, viewerId: viewerForChat)
        return ChipFlow(spacing: SQSpace.xs, alignment: alignment) {
            ForEach(options) { option in
                Button {
                    model.reacting = false
                    Task { await model.tap(option.tapback, on: id) }
                } label: {
                    Text(option.emoji)
                        .font(SQType.body)
                        .fixedSize()
                        .frame(minWidth: 44, minHeight: 44)
                        .background(option.selected ? SQColor.surface3 : SQColor.surface2, in: Circle())
                        .overlay {
                            Circle().stroke(option.selected ? SQColor.accent : SQColor.hairline, lineWidth: option.selected ? 1.5 : 1)
                        }
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(option.tapback.spoken)
                .accessibilityHint(option.hint)
                .accessibilityAddTraits(option.selected ? .isSelected : [])
                .accessibilityIdentifier("tapback-\(option.tapback.rawValue)")
            }
        }
        .padding(SQSpace.xs)
        .background(SQColor.surface1, in: RoundedRectangle(cornerRadius: SQRadius.l, style: .continuous))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("reaction-picker")
    }

}

private struct ChipFlow: Layout {
    var spacing: CGFloat = 4
    /// Which side ragged rows hug. Trailing for reactions under your own bubble.
    var alignment: HorizontalAlignment = .leading

    /// Each chip's ideal size, measured once per update (see ChipFlowGeometry).
    func makeCache(subviews: Subviews) -> ChipFlowGeometry {
        ChipFlowGeometry(count: subviews.count, spacing: spacing) { subviews[$0].sizeThatFits(.unspecified) }
    }

    func updateCache(_ cache: inout ChipFlowGeometry, subviews: Subviews) {
        cache = makeCache(subviews: subviews)
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ChipFlowGeometry) -> CGSize {
        #if DEBUG
        HangProbe.mark(.chipFlowSize)
        #endif
        return cache.size(width: proposal.width)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ChipFlowGeometry) {
        #if DEBUG
        HangProbe.mark(.chipFlowPlace)
        #endif
        var y = bounds.minY
        for row in cache.rows(width: bounds.width) {
            let width = cache.rowWidth(row)
            var x = alignment == .trailing ? max(bounds.minX, bounds.maxX - width) : bounds.minX
            for index in row {
                let size = cache.sizes[index]
                subviews[index].place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(width: size.width, height: size.height))
                x += size.width + spacing
            }
            y += cache.rowHeight(row) + spacing
        }
    }
}

private enum ChatAnchor {
    static let end = "message-list-end"
    static let spot = "message-list-spot"
}

/// Feeds a message row's geometry to the scroll controller with
/// `onGeometryChange`, which calls back per row after layout (and once when it
/// appears), only when the value changes. It replaced a PreferenceKey: with an
/// `onPreferenceChange` on the list, SwiftUI recomputed that preference over the
/// whole lazy stack on every update, walking every row (copying it and reading
/// its id) and merging the reports.
///
/// The observer sits in the row's background, behind an `if`, and the row itself
/// is always the same view. 1c7fe9f put the `if` around the row (`content` vs
/// `content.onGeometryChange…`): when an older page went in, the tracked window
/// (the first 40 messages) moved up the thread, every visible row stopped being
/// tracked, and SwiftUI swapped each one for a new view, mid-insert. The lazy
/// stack lost their measured heights and the hold's neighbours, and every visible
/// row left the tree. A row's failed send flipped it the same way. Now tracking
/// on or off only adds or removes the clear background.
///
/// Tracked rows report:
/// - `tracksPosition`: the frame in the message stack's own space (doesn't move
///   while the list scrolls), for paging and the prepend hold (the controller
///   stamps the layout generation on receipt);
/// - `tracksFit`: the frame in the list's visible space, for the failed-send fit.
/// The callbacks write no SwiftUI state.
private struct ChatRowGeometry: ViewModifier {
    static let contentSpace = "chat-content"
    static let listSpace = "chat"

    let id: UUID
    let tracksPosition: Bool
    let tracksFit: Bool
    let controller: ChatScrollController

    func body(content: Content) -> some View {
        content.background {
            if tracksPosition || tracksFit {
                ChatRowGeometryProbe(id: id, tracksPosition: tracksPosition, tracksFit: tracksFit, controller: controller)
            }
        }
    }
}

/// Clear, the row's size (it's the row's background), and hidden from VoiceOver.
private struct ChatRowGeometryProbe: View {
    let id: UUID
    let tracksPosition: Bool
    let tracksFit: Bool
    let controller: ChatScrollController

    var body: some View {
        let id = self.id
        let tracksPosition = self.tracksPosition
        let tracksFit = self.tracksFit
        let controller = self.controller
        Color.clear
            .onGeometryChange(for: ChatRowSample.self) { proxy in
                let inContent = proxy.frame(in: .named(ChatRowGeometry.contentSpace))
                let inList = proxy.frame(in: .named(ChatRowGeometry.listSpace))
                return ChatRowSample(
                    content: tracksPosition ? ChatRowFrame(minY: inContent.minY, height: inContent.height) : nil,
                    list: tracksFit ? ChatRowFrame(minY: inList.minY, height: inList.height) : nil
                )
            } action: { sample in
                #if DEBUG
                HangProbe.mark(.rowGeometry)
                #endif
                if let frame = sample.content {
                    controller.rowMoved(id, frame: frame)
                }
                if let frame = sample.list {
                    controller.failedRowMoved(id, frame: frame)
                }
            }
            .onDisappear {
                controller.rowGone(id)
            }
            .accessibilityHidden(true)
    }
}

private struct ChatRowSample: Equatable, Sendable {
    var content: ChatRowFrame?
    var list: ChatRowFrame?
}

/// The spot slot's clock: once a second while `ticks`, else a single entry (the
/// view renders once and only re-renders when its inputs change).
private struct ChatSlotSchedule: TimelineSchedule {
    let ticks: Bool

    func entries(from startDate: Date, mode: TimelineScheduleMode) -> AnyIterator<Date> {
        var next: Date? = startDate
        let ticks = self.ticks
        return AnyIterator {
            guard let current = next else { return nil }
            next = ticks ? current.addingTimeInterval(1) : nil
            return current
        }
    }
}

private struct ChatFrameKey: PreferenceKey {
    static var defaultValue: CGRect = .zero
    static func reduce(value: inout CGRect, nextValue: () -> CGRect) {
        let next = nextValue()
        if next != .zero { value = next }
    }
}

private struct ChatViewportKey: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = max(value, nextValue())
    }
}

private struct ChatContentFrame: View {
    var body: some View {
        GeometryReader { geo in
            Color.clear.preference(key: ChatFrameKey.self, value: geo.frame(in: .named(ChatRowGeometry.listSpace)))
        }
    }
}

private struct ChatPinModifier: ViewModifier {
    @Binding var pinned: Bool
    /// iOS 17 only. Plain references, not state: written on every scroll frame,
    /// and a state write there would render this modifier again each frame.
    @State private var last = ChatPinLast()

    func body(content: Content) -> some View {
        if #available(iOS 18.0, *) {
            content.onScrollGeometryChange(for: ScrollSample.self, of: { geo in
                ScrollSample(
                    offset: geo.contentOffset.y,
                    content: geo.contentSize.height,
                    viewport: geo.containerSize.height
                )
            }, action: { old, sample in
                update(ChatFollow.pinned(previous: pinned, oldOffset: old.offset, sample: sample))
            })
        } else {
            content
                .background {
                    GeometryReader { geo in
                        Color.clear.preference(key: ChatViewportKey.self, value: geo.size.height)
                    }
                }
                .onPreferenceChange(ChatViewportKey.self) { last.viewport = $0 }
                .onPreferenceChange(ChatFrameKey.self) { frame in
                    let sample = ScrollSample(offset: -frame.minY, content: frame.height, viewport: last.viewport)
                    let next = ChatFollow.pinned(previous: pinned, oldOffset: last.offset, sample: sample)
                    last.offset = sample.offset
                    update(next)
                }
        }
    }

    /// Writes only a change, so a scroll that doesn't flip it renders nothing.
    private func update(_ next: Bool) {
        if next != pinned { pinned = next }
    }
}

private final class ChatPinLast {
    var offset: CGFloat = 0
    var viewport: CGFloat = 0
}

/// The call sheet, opened from the + menu or a bare `/spots`. Its own view so its
/// focus and detent state live with it. Says what it is doing while it calls, and
/// keeps the sheet open with the reason when the call fails.
private struct SpotCallSheet: View {
    let model: LiveSessionModel
    @FocusState private var spotGameFocused: Bool
    @State private var spotSheetDetent: PresentationDetent = .medium
    // Read here, inside the launch Dynamic Type override applied at the call site.
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: SQSpace.m) {
                Text("Call spots")
                    .font(.title2.weight(.semibold))
                    .foregroundStyle(SQColor.ink)
                    .accessibilityAddTraits(.isHeader)
                Text("The group gets 5 minutes to join. Starters already in a game can join late. Seats cap at 8.")
                    .font(SQType.detail)
                    .foregroundStyle(SQColor.subtle)
                    .fixedSize(horizontal: false, vertical: true)
                TextField("Game", text: Binding(get: { model.spotGame }, set: { model.spotGame = $0 }))
                    .textFieldStyle(.roundedBorder)
                    .focused($spotGameFocused)
                    .submitLabel(.go)
                    .onSubmit {
                        Task { await model.callSpotsFromSheet() }
                    }
                    .accessibilityLabel("Game")
                    .accessibilityIdentifier("spot-sheet-game")
                switch model.spotSheet {
                case .calling:
                    HStack(spacing: SQSpace.s) {
                        ProgressView()
                            .accessibilityHidden(true)
                        Text("Calling spots…")
                            .font(SQType.caption)
                            .foregroundStyle(SQColor.subtle)
                    }
                    .accessibilityElement(children: .combine)
                    .accessibilityIdentifier("spot-sheet-calling")
                case .failed(let reason):
                    Text(reason)
                        .font(SQType.caption)
                        .foregroundStyle(SQColor.danger)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("spot-sheet-error")
                case .editing:
                    EmptyView()
                }
            }
            .padding(SQSpace.xl)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        // The actions ride in the bottom safe-area inset, so they sit above the
        // whole keyboard, including the QuickType bar, at every text size.
        .safeAreaInset(edge: .bottom, spacing: 0) {
            VStack(spacing: SQSpace.s) {
                Button {
                    SQHaptics.play(.success)
                    Task { await model.callSpotsFromSheet() }
                } label: {
                    Text("Call spots")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .disabled(model.spotGate.busy)
                .accessibilityIdentifier("spot-sheet-call")
                Button("Not now", role: .cancel) { model.spotSheetOpen = false }
                    .accessibilityIdentifier("spot-sheet-cancel")
            }
            .padding(.horizontal, SQSpace.xl)
            .padding(.top, SQSpace.s)
            .padding(.bottom, SQSpace.m)
            .frame(maxWidth: .infinity)
            .background(SQColor.surface0)
        }
        // Typing gets the whole screen, so the field and the actions both stay in view.
        .onChange(of: spotGameFocused) { _, focused in
            if focused { spotSheetDetent = .large }
        }
        // At accessibility text sizes the medium detent pushes the field below the fold,
        // so those sizes open (and stay) large.
        .onAppear { spotSheetDetent = Self.openingDetent(for: dynamicTypeSize) }
        .onChange(of: dynamicTypeSize) { _, size in
            if size.isAccessibilitySize { spotSheetDetent = .large }
        }
        .presentationDetents([.medium, .large], selection: $spotSheetDetent)
        .presentationDragIndicator(.visible)
        .presentationBackground(SQColor.surface0)
    }

    static func openingDetent(for size: DynamicTypeSize) -> PresentationDetent {
        size.isAccessibilitySize ? .large : .medium
    }
}

#if DEBUG
/// UI tests only (mock backend with `-mock-older-gate`): invisible. One element
/// reports the paging state ("loading pages=0"), the other lets one held older
/// page through when tapped.
private struct ChatOlderDebugProbe: View {
    let state: ChatOlderPaging.State
    let pages: Int
    let release: () -> Void

    private var value: String {
        let name: String
        switch state {
        case .idle: name = "idle"
        case .loading: name = "loading"
        case .failed: name = "failed"
        case .reachedStart: name = "reachedStart"
        }
        return "\(name) pages=\(pages)"
    }

    var body: some View {
        HStack(spacing: 0) {
            // Not Color.clear: a fully clear view can be left out of the
            // accessibility tree. Nearly clear still draws, so it stays in.
            Rectangle()
                .fill(Color.white.opacity(0.001))
                .frame(width: 44, height: 44)
                .accessibilityElement()
                .accessibilityIdentifier("debug-older-paging")
                .accessibilityValue(value)
            Button(action: release) {
                Rectangle()
                    .fill(Color.white.opacity(0.001))
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .accessibilityIdentifier("debug-older-release")
            .accessibilityLabel("Release older page")
        }
    }
}
#endif

#if DEBUG
/// A nearly invisible 44 pt button for UI tests to fire a scripted mock event
/// (like `debug-older-release`) when they choose, instead of on a timer.
private struct ChatDebugTrigger: View {
    let identifier: String
    let label: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Rectangle()
                .fill(Color.white.opacity(0.001))
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .accessibilityIdentifier(identifier)
        .accessibilityLabel(label)
    }
}
#endif

