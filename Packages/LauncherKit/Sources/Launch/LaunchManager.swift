// SPDX-License-Identifier: GPL-3.0-only
// MacGacha — https://github.com/deruta74/MacGacha — see LICENSE and NOTICE (additional term under GPL section 7(b)).
import Darwin
import Foundation
import LauncherCore
import GameLibrary
import RuntimeManager

public struct LaunchStartupResult: Sendable {
    public let sessions: [String: LaunchSession]
    /// Journal discovery/read or ownership failed; absence is not established.
    public let unresolved: Set<String>
    public init(sessions: [String: LaunchSession] = [:], unresolved: Set<String> = []) {
        self.sessions = sessions; self.unresolved = unresolved
    }
}

/// Registry half of ZZZ native loading. `LaunchPreparation` provides it; a
/// preparation without it cannot own overrides, so Mods OFF has nothing to
/// reconcile and native Mods ON fails closed.
public protocol LaunchNativeProxyOverridePreparing: Sendable {
    @discardableResult func reconcileNativeProxyOverrides(prefix: URL, wineBinary: URL, enabled: Bool) async throws -> NativeProxyOverrideOutcome
}
extension LaunchPreparation: LaunchNativeProxyOverridePreparing {}

/// Registry half of the private server patch DLL. A preparation without it
/// cannot own the override, so a launch with a patch fails closed.
public protocol LaunchPrivateServerOverridePreparing: Sendable {
    @discardableResult func reconcilePrivateServerOverrides(prefix: URL, wineBinary: URL, dllStem: String?) async throws -> NativeProxyOverrideOutcome
}
extension LaunchPreparation: LaunchPrivateServerOverridePreparing {}

/// Owns supervision independently of any UI observer. Cancelling or discarding the
/// event stream detaches that observer; it never cancels the game or its restore.
public actor LaunchManager {
    package typealias ProxyFactory = @Sendable ([String], @escaping @Sendable (String) -> Void) async throws -> any LaunchSessionProxy
    package typealias RoutedProxyFactory = @Sendable ([String], SessionProxyRouting?,
        @escaping @Sendable (String) -> Void) async throws -> any LaunchSessionProxy
    private let recipeOverrides: [String: LaunchRecipe]
    private let paths: AppPaths
    private let eventLog: EventLog
    private let sessionLogWriter: BestEffortLogWriter<SessionLogWork>
    private let runtimes: any LaunchRuntimeProviding
    private let prefixes: any LaunchPrefixProviding
    private let preparation: any LaunchPreparing
    private let spawner: any ProcessSpawner
    private let fpsInjectorStatus: @Sendable (ProcessIdentity) throws -> SessionChildStatus
    private let inspector: any ProcessInspector
    private let runner: any ProcessRunner
    private let clock: any Clock<Duration>
    private let now: @Sendable () -> Date
    private let playTimeInstant: @Sendable () throws -> (bootSessionUUID: String, seconds: Double)
    private let gameMode: (any GameModeProviding)?
    private let displayProbe: any DisplayProbe
    private let keepsFileIdentity: @Sendable (URL) throws -> Bool
    private let operatingSystemVersion: OperatingSystemVersion
    private let environment: LaunchEnvironment?
    private let proxyFactory: RoutedProxyFactory
    private let privateServerPatchFiles: PrivateServerPatchFiles
    private let privateServerProbe: any PrivateServerReadinessProbing
    // nil reads the status of the server child this instance spawned.
    private let privateServerStatus: (@Sendable (ProcessIdentity) throws -> SessionChildStatus)?
    private let privateServerSignal: @Sendable (Int32, Int32) -> Int32
    // nil confirms a server PID and start time through the process inspector.
    private let privateServerIsAlive: (@Sendable (ProcessIdentity) -> Bool)?
    private let privateServerStartupTimeout: Duration
    private let privateServerPollInterval: Duration
    private let privateServerGracePeriod: Duration
    private let privateServerDotnetSearchPaths: [URL]?
    // nil scans the process table for the session's environment marker.
    private let privateServerDescendants: (@Sendable (UUID, ProcessInspectionScope) throws -> [ProcessIdentity])?
    private let injectionPreparation: (any LaunchInjectionPreparing)?
    private let nativeProxyFiles: NativeProxyFiles
    private let nativeLogHarvester: NativeProxyLogHarvester
    private let inspectHostsFile: @Sendable (GameFamily) async -> HostsFileRedirects?
    private let baseEnvironment: [String: String]
    private let journalFileOps: any FileOps
    private let hideHooks: LaunchFileHooks
    private let beforeJournalRead: @Sendable () throws -> Void
    private let beforeRecoveryRead: @Sendable () async throws -> Void
    private let sessionProvenance: @Sendable () throws -> (bootSessionUUID: String, sessionStartTime: UInt64)
    private var contexts: [String: Context] = [:]
    private var unresolvedStartup: Set<String> = []
    private var reservedGame: String?
    private var recovering = false
    private var guardRecoveries: Set<String> = []
    private var freezeWrites: [String: Task<Void, any Error>] = [:]
    private var retries: [UUID: (game: String, baseline: SuccessfulLaunch)] = [:]
    private var supervision: [String: Task<Void, Never>] = [:]
    // A user-requested live mod update. Verified end waits for it, so harvest
    // and reclamation never race a publication into the same snapshot.
    private var liveApplies: [String: Task<Void, any Error>] = [:]

    private final class Context {
        var session: LaunchSession
        // Uncertainty is a recovery state, not evidence that startup completed.
        var watchPhase: LaunchSession.State
        let lock: SessionLock
        let pin: RuntimePin
        // Local diagnostic evidence stays out of journals and logs.
        let hostsFileRedirects: HostsFileRedirects?
        var log: SessionLog?
        var lifecycleLog: SessionLifecycleLog?
        var recoveredLogEvidenceReady = false
        var proxy: (any LaunchSessionProxy)?
        // Set only for a server this instance spawned; reattachment uses the journal.
        var ownedPrivateServer: ManagedPrivateServer?
        // Process lifetime is independent of file recovery and journal durability.
        // Reattached UI observers must stop their window timers at verified end.
        var hasEnded = false
        var ready = false
        var runningTimer: (@Sendable () -> Duration)?
        var lastConfirmedElapsed: Duration = .zero
        var qualificationTask: Task<Void, Never>?
        var runningAnnounced = false
        var observedGameInProcess = false
        var lifeObservationRevision: UInt64 = 0
        var endOutcome = "while MacGacha was closed"
        var restoreEntryCount = 0
        // Set once the native diagnostics were attempted; retries must not repeat it.
        var nativeDiagnosticsHarvested = false
        var ownedWrapper: ProcessIdentity?
        var fpsInjector: ResolvedFpsInjector?
        var fpsAttempted = false
        var fpsChild: OwnedSessionChild?
        var fpsWorker: Task<Void, Never>?
        var unverifiedBuild = false
        var deferredFailure: LaunchFailure?
        // Keep the verified restore across unlink/fsync failure. The journal can
        // already be absent, so it cannot reconstruct this finalization retry.
        var finalization: (session: LaunchSession, outcome: RestoreOutcome)?
        var worker: Task<Void, Never>?
        var continuation: AsyncStream<LaunchEvent>.Continuation?
        init(session: LaunchSession, lock: SessionLock, pin: RuntimePin, log: SessionLog? = nil, hostsFileRedirects: HostsFileRedirects? = nil) {
            self.session = session; self.lock = lock; self.pin = pin; self.log = log
            self.hostsFileRedirects = hostsFileRedirects
            self.lifecycleLog = log.map(SessionLifecycleLog.init)
            self.watchPhase = session.state == .running ? .running : .spawning
            self.ready = session.reachedReady == true
        }
    }

    public init(paths: AppPaths, runtimes: any LaunchRuntimeProviding, prefixes: any LaunchPrefixProviding,
        preparation: any LaunchPreparing, spawner: any ProcessSpawner, inspector: any ProcessInspector,
        runner: any ProcessRunner, clock: any Clock<Duration>, log: EventLog? = nil,
        displayProbe: any DisplayProbe = SystemDisplayProbe(), gameMode: (any GameModeProviding)? = nil,
        injectionPreparation: (any LaunchInjectionPreparing)? = nil,
        now: @escaping @Sendable () -> Date = Date.init,
        operatingSystemVersion: OperatingSystemVersion = ProcessInfo.processInfo.operatingSystemVersion,
        environment: LaunchEnvironment? = nil) {
        self.environment = environment
        self.now = now
        self.operatingSystemVersion = operatingSystemVersion
        self.playTimeInstant = Self.currentPlayTimeInstant
        self.gameMode = gameMode ?? GameModeHelper(paths: paths)
        self.eventLog = log ?? EventLog(directory: paths.logs)
        self.sessionLogWriter = Self.makeSessionLogWriter(beforeWrite: {})
        self.paths = paths; self.runtimes = runtimes; self.prefixes = prefixes; self.preparation = preparation
        self.spawner = spawner; self.inspector = inspector; self.runner = runner; self.clock = clock; self.displayProbe = displayProbe
        self.fpsInjectorStatus = OwnedSessionChild.systemStatus
        self.baseEnvironment = ProcessInfo.processInfo.environment; self.journalFileOps = SystemFileOps()
        self.recipeOverrides = [:]
        self.hideHooks = .none; self.beforeJournalRead = {}; self.beforeRecoveryRead = {}
        self.sessionProvenance = Self.currentSessionProvenance
        self.proxyFactory = { hosts, routing, log in try await SessionProxy.start(blockedHosts: hosts, routing: routing, log: log) }
        self.privateServerPatchFiles = PrivateServerPatchFiles()
        self.privateServerProbe = URLSessionPrivateServerProbe()
        self.privateServerStatus = nil
        self.privateServerSignal = { kill($0, $1) }
        self.privateServerIsAlive = nil
        self.privateServerStartupTimeout = .seconds(60)
        self.privateServerPollInterval = .milliseconds(250)
        self.privateServerGracePeriod = .seconds(5)
        self.privateServerDotnetSearchPaths = nil
        self.privateServerDescendants = nil
        self.injectionPreparation = injectionPreparation
        self.nativeProxyFiles = NativeProxyFiles()
        self.nativeLogHarvester = NativeProxyLogHarvester()
        self.inspectHostsFile = { await HostsFileInspector().inspect(prioritizing: $0) }
        self.keepsFileIdentity = VolumeCapabilities.keepsFileIdentityAcrossRenames
    }

    package init(paths: AppPaths, runtimes: any LaunchRuntimeProviding, prefixes: any LaunchPrefixProviding,
        preparation: any LaunchPreparing, spawner: any ProcessSpawner, inspector: any ProcessInspector,
        runner: any ProcessRunner, clock: any Clock<Duration>, log: EventLog? = nil, displayProbe: any DisplayProbe = FixedDisplayProbe(), gameMode: (any GameModeProviding)? = nil,
        proxyFactory: @escaping ProxyFactory,
        baseEnvironment: [String: String] = [:], journalFileOps: any FileOps = SystemFileOps(),
        hideHooks: LaunchFileHooks = .none, beforeJournalRead: @escaping @Sendable () throws -> Void = {},
        beforeRecoveryRead: @escaping @Sendable () async throws -> Void = {},
        recipeOverrides: [String: LaunchRecipe] = [:],
        sessionProvenance: @escaping @Sendable () throws -> (bootSessionUUID: String, sessionStartTime: UInt64) = LaunchManager.currentSessionProvenance,
        playTimeInstant: @escaping @Sendable () throws -> (bootSessionUUID: String, seconds: Double) = LaunchManager.currentPlayTimeInstant,
        beforeSessionLogWrite: @escaping @Sendable () throws -> Void = {},
        fpsInjectorStatus: @escaping @Sendable (ProcessIdentity) throws -> SessionChildStatus = OwnedSessionChild.systemStatus,
        injectionPreparation: (any LaunchInjectionPreparing)? = nil,
        nativeProxyFiles: NativeProxyFiles = NativeProxyFiles(),
        nativeLogHarvester: NativeProxyLogHarvester = NativeProxyLogHarvester(),
        inspectHostsFile: @escaping @Sendable (GameFamily) async -> HostsFileRedirects? = { _ in nil },
        keepsFileIdentity: @escaping @Sendable (URL) throws -> Bool = { _ in true },
        now: @escaping @Sendable () -> Date = Date.init,
        operatingSystemVersion: OperatingSystemVersion = ProcessInfo.processInfo.operatingSystemVersion,
        routedProxyFactory: RoutedProxyFactory? = nil,
        privateServerPatchFiles: PrivateServerPatchFiles = PrivateServerPatchFiles(),
        privateServerProbe: any PrivateServerReadinessProbing = URLSessionPrivateServerProbe(),
        privateServerStatus: (@Sendable (ProcessIdentity) throws -> SessionChildStatus)? = nil,
        privateServerSignal: @escaping @Sendable (Int32, Int32) -> Int32 = { kill($0, $1) },
        privateServerIsAlive: (@Sendable (ProcessIdentity) -> Bool)? = nil,
        privateServerStartupTimeout: Duration = .seconds(60),
        privateServerPollInterval: Duration = .milliseconds(250),
        privateServerGracePeriod: Duration = .seconds(5),
        privateServerDotnetSearchPaths: [URL]? = nil,
        privateServerDescendants: (@Sendable (UUID, ProcessInspectionScope) throws -> [ProcessIdentity])? = nil,
        environment: LaunchEnvironment? = nil) {
        self.environment = environment
        self.keepsFileIdentity = keepsFileIdentity
        self.now = now
        self.operatingSystemVersion = operatingSystemVersion
        self.playTimeInstant = playTimeInstant
        self.gameMode = gameMode
        self.eventLog = log ?? EventLog(directory: paths.logs)
        self.sessionLogWriter = Self.makeSessionLogWriter(beforeWrite: beforeSessionLogWrite)
        self.paths = paths; self.runtimes = runtimes; self.prefixes = prefixes; self.preparation = preparation
        self.spawner = spawner; self.inspector = inspector; self.runner = runner; self.clock = clock; self.displayProbe = displayProbe
        self.fpsInjectorStatus = fpsInjectorStatus
        self.inspectHostsFile = inspectHostsFile
        self.proxyFactory = routedProxyFactory ?? { hosts, _, log in try await proxyFactory(hosts, log) }
        self.privateServerPatchFiles = privateServerPatchFiles; self.privateServerProbe = privateServerProbe
        self.privateServerStatus = privateServerStatus; self.privateServerSignal = privateServerSignal
        self.privateServerIsAlive = privateServerIsAlive
        self.privateServerStartupTimeout = privateServerStartupTimeout
        self.privateServerPollInterval = privateServerPollInterval
        self.privateServerGracePeriod = privateServerGracePeriod
        self.privateServerDotnetSearchPaths = privateServerDotnetSearchPaths
        self.privateServerDescendants = privateServerDescendants
        self.baseEnvironment = baseEnvironment; self.journalFileOps = journalFileOps
        self.recipeOverrides = recipeOverrides
        self.hideHooks = hideHooks; self.beforeJournalRead = beforeJournalRead; self.beforeRecoveryRead = beforeRecoveryRead
        self.sessionProvenance = sessionProvenance
        self.injectionPreparation = injectionPreparation
        self.nativeProxyFiles = nativeProxyFiles
        self.nativeLogHarvester = nativeLogHarvester
    }

    private enum SessionLogWork: Sendable {
        case line(SessionLifecycleLog, String), cap(SessionLifecycleLog), finish(SessionLifecycleLog)
        func write() {
            switch self {
            case .line(let log, let line): log.append(line: line)
            case .cap(let log): log.cap()
            case .finish(let log): log.finish()
            }
        }
    }
    private nonisolated static func makeSessionLogWriter(beforeWrite: @escaping @Sendable () throws -> Void) -> BestEffortLogWriter<SessionLogWork> {
        BestEffortLogWriter(maxPendingBytes: 128 << 10) { work in try beforeWrite(); work.write() }
    }
    /// Explicit test barrier; supervision only ever posts to these writers.
    package func flushLogs() async {
        await sessionLogWriter.drain()
        await eventLog.flush()
    }

    package nonisolated static func currentSessionProvenance() throws -> (bootSessionUUID: String, sessionStartTime: UInt64) {
        // Called on BlockingIO before the first durable snapshot and spawn.
        (try SystemProcessInspector.bootSessionUUID(), UInt64(Date().timeIntervalSince1970 * 1_000_000))
    }

    /// Boot-scoped monotonic seconds include sleep and survive launcher restarts.
    /// Read with boot identity on BlockingIO, never on a cooperative worker.
    package nonisolated static func currentPlayTimeInstant() throws -> (bootSessionUUID: String, seconds: Double) {
        let boot = try SystemProcessInspector.bootSessionUUID()
        var instant = timespec()
        guard clock_gettime(CLOCK_MONOTONIC_RAW, &instant) == 0 else {
            throw LauncherError.io("Monotonic play time clock unavailable")
        }
        return (boot, Double(instant.tv_sec) + Double(instant.tv_nsec) / 1e9)
    }

    /// `privateServerSettings` is the snapshot the app committed for this
    /// launch; nil reads the saved settings. The risk acknowledgment is always
    /// read from its own record.
    public func launch(game: GameDefinition, installRoot: URL, gameBuild: String, gameBuildID: String? = nil,
        profile: LaunchProfileChoice = .current, privateServerSettings: PrivateServerSettings? = nil) -> AsyncStream<LaunchEvent> {
        launch(game: game, installRoot: installRoot, gameBuild: gameBuild, gameBuildID: gameBuildID, previous: nil, profile: profile,
            privateServerSettings: privateServerSettings)
    }

    public func retryLastSuccessful(game: GameDefinition, installRoot: URL, gameBuild: String, gameBuildID: String? = nil, retryID: UUID) throws -> AsyncStream<LaunchEvent> {
        guard let retry = retries.removeValue(forKey: retryID), retry.game == game.id,
            retry.baseline.configuration.gameBuild == gameBuild, retry.baseline.configuration.gameBuildID == gameBuildID else { throw LaunchConfigurationError.previousUnavailable }
        return launch(game: game, installRoot: installRoot, gameBuild: gameBuild, gameBuildID: gameBuildID, previous: retry.baseline, profile: .current)
    }

    public func successfulLaunches() async throws -> [String: SuccessfulLaunch] {
        let paths = paths
        return try await BlockingIO.run { try LaunchHistoryStore(paths: paths).load() }
    }

    public func launchHistory() async throws -> LaunchHistorySnapshot {
        let paths = paths
        var history = try await BlockingIO.run { try LaunchHistoryStore(paths: paths).snapshot() }
        // Never present an unfinalized marker as live without the exact owner.
        for (game, recent) in history.recent where recent.endedAt == nil {
            if contexts[game]?.session.sessionID != recent.sessionID { history.recent[game] = nil }
        }
        for (game, context) in contexts where !context.hasEnded {
            let session = context.session
            guard session.reachedRunning == true, let configuration = session.configuration else {
                history.recent[game] = nil
                continue
            }
            let last = history.recent[game]
            history.recent[game] = RecentLaunch(sessionID: session.sessionID, configuration: configuration,
                endedAt: nil, freezeStage: last?.sessionID == session.sessionID ? last?.freezeStage : nil)
        }
        return history
    }

    public func markFreeze(game: String, sessionID: UUID, stage: FreezeStage) async throws {
        guard GameDefinition.find(game) != nil else { throw LauncherError.busy("Unknown launch edition") }
        let context = contexts[game]
        if let context {
            guard context.session.sessionID == sessionID, context.session.reachedRunning == true else {
                throw LauncherError.busy("Launch session changed")
            }
        } else if reservedGame == game || unresolvedStartup.contains(game) {
            throw LauncherError.busy("Launch session unavailable")
        }
        let paths = paths, owner = context?.lock, live = context?.session.configuration
        let earlier = freezeWrites[game]
        let write = Task {
            _ = await earlier?.result
            try await BlockingIO.run {
                let lock = try owner ?? SessionLock.acquire(paths: paths, game: game)
                defer { withExtendedLifetime(lock) {} }
                if owner == nil, try LaunchJournal(paths: paths).read(game: game) != nil {
                    throw LauncherError.busy("Launch recovery is required")
                }
                try LaunchHistoryStore(paths: paths).markFreeze(game: game, sessionID: sessionID, stage: stage, live: live)
                // After the report: verified end writes its proof first and checks for a report second.
                try RuntimeAutomaticUpdateStore(paths: paths).revokeQualification(sessionID: sessionID)
            }
        }
        freezeWrites[game] = write
        defer { if freezeWrites[game] == write { freezeWrites[game] = nil } }
        try await write.value
        retries = retries.filter { $0.value.game != game || $0.value.baseline.sessionID != sessionID }
    }

    /// Also serves failures before the app reaches the core launch boundary.
    /// A modded attempt counts as a change: the retry always launches without mods.
    public func diagnose(game: String, gameBuild: String, gameBuildID: String? = nil, reason: LaunchFailureReason, attempted: LaunchConfiguration? = nil,
        allowRetry: Bool = true, moddedAttempt: Bool = false) async -> LaunchDiagnosis {
        let previous = try? await successfulLaunches()[game]
        let diagnosis = LaunchDiagnosis(reason: reason, previous: previous, attempted: attempted, moddedAttempt: moddedAttempt)
        var retryID: UUID?
        if allowRetry, let previous, previous.configuration.gameBuild == gameBuild, previous.configuration.gameBuildID == gameBuildID,
            previous.configuration.recipeVersion == (recipeOverrides[game] ?? Recipes.recipe(for: game))?.recipeVersion,
            (diagnosis.comparison.map { !$0.changes.isEmpty } ?? (reason == .runtime)),
            ![.busy, .rosetta, .location, .gameFiles, .network].contains(reason),
            (try? await runtimes.selection(for: previous.configuration)) != nil {
            let id = UUID(); retryID = id
            retries = retries.filter { $0.value.game != game }
            retries[id] = (game, previous)
        }
        return LaunchDiagnosis(reason: reason, previous: previous, attempted: attempted, retryID: retryID, moddedAttempt: moddedAttempt)
    }

    private func launch(game: GameDefinition, installRoot: URL, gameBuild: String, gameBuildID: String?, previous: SuccessfulLaunch?,
        profile: LaunchProfileChoice, privateServerSettings: PrivateServerSettings? = nil) -> AsyncStream<LaunchEvent> {
        let pair = AsyncStream<LaunchEvent>.makeStream()
        // Reserve synchronously, before an actor reentrancy point or any I/O.
        if let busy = reservedGame ?? contexts.keys.sorted().first ?? supervision.keys.sorted().first ?? unresolvedStartup.sorted().first {
            event("Launch failed", game: game.id, level: .error, metadata: Self.failureMetadata(LauncherError.busy("Launch slot unavailable"), stage: .lock))
            pair.continuation.yield(.stage(.lock))
            pair.continuation.yield(.failed(LaunchFailure(stage: .lock, message: String(localized: "\(Self.name(busy)) is running"), logURL: nil,
                unverifiedBuild: (recipeOverrides[game.id] ?? Recipes.recipe(for: game.id))?.isVerified(build: gameBuild) != true,
                diagnosis: LaunchDiagnosis(reason: .busy, previous: nil, attempted: nil), lockBlocker: .runningGame(busy))))
            pair.continuation.finish(); return pair.stream
        }
        if recovering || !guardRecoveries.isEmpty {
            event("Launch failed", game: game.id, level: .error, metadata: Self.failureMetadata(LauncherError.busy("Launch slot unavailable"), stage: .lock))
            pair.continuation.yield(.failed(LaunchFailure(stage: .lock, message: String(localized: "Launch recovery is in progress"), logURL: nil, unverifiedBuild: false,
                diagnosis: LaunchDiagnosis(reason: .busy, previous: nil, attempted: nil), lockBlocker: .recoveryInProgress)))
            pair.continuation.finish(); return pair.stream
        }
        retries = retries.filter { $0.value.game != game.id }
        reservedGame = game.id
        // This owner task is deliberately unrelated to stream termination.
        supervision[game.id] = Task { await self.start(game: game, installRoot: installRoot, gameBuild: gameBuild, gameBuildID: gameBuildID, previous: previous,
            profile: profile, privateServerSettings: privateServerSettings, events: pair.continuation) }
        return pair.stream
    }

    package func waitForSupervision(game: String) async { await supervision[game]?.value }
    package func waitForFpsInjector(game: String) async { await contexts[game]?.fpsWorker?.value }

    public func liveSession(for game: String) -> LaunchSession? { contexts[game]?.session }

    /// Atomic process/recovery observation for clients without an event stream.
    /// An absent context alone is not completion: startup may have been unable to
    /// read or acquire a journal. Confirm its absence before releasing UI ownership.
    public func sessionObservation(for game: String) async throws -> (session: LaunchSession, hasEnded: Bool)? {
        if let context = contexts[game] { return (context.session, context.hasEnded) }
        let snapshot = try await read(game: game)
        if let context = contexts[game] { return (context.session, context.hasEnded) }
        guard snapshot == nil else { throw LauncherError.busy("Launch recovery is required") }
        unresolvedStartup.remove(game)
        return nil
    }

    /// Completed recoveries remain available across restarts until acknowledged.
    public func pendingRecoveryNotices() async throws -> [RecoveryNotice] {
        let paths = paths
        return try await BlockingIO.run { try RecoveryNoticeStore(paths: paths).load() }
    }

    public func acknowledgeRecoveryNotice(id: UUID) async throws {
        let paths = paths
        try await BlockingIO.run { try RecoveryNoticeStore(paths: paths).acknowledge(id: id) }
    }

    public func markReady(game: String) {
        guard let context = contexts[game], context.session.state == .running, !context.hasEnded, !context.ready else { return }
        context.ready = true
        context.session.reachedReady = true
        context.continuation?.yield(.ready)
        note(context, "game window ready")
    }

    private func start(game: GameDefinition, installRoot: URL, gameBuild: String, gameBuildID: String?, previous baseline: SuccessfulLaunch?,
        profile requestedProfile: LaunchProfileChoice, privateServerSettings: PrivateServerSettings?, events: AsyncStream<LaunchEvent>.Continuation) async {
        let previous = baseline?.configuration
        defer { finishedSupervision(game: game.id) }
        // A report briefly holds the session lock. Wait for it instead of failing as busy.
        _ = await freezeWrites[game.id]?.result
        var stage = LaunchStage.preflight
        var attempted: LaunchConfiguration?
        // Set before each injection step, cleared when the provider reports Mods
        // off or cannot read the preference (InjectionStateUnreadable), so only a
        // failure after Mods On was confirmed counts as modded.
        var moddedAttempt = false
        var hostsFileRedirects: HostsFileRedirects?
        var privateServer: PrivateServerPlan?
        let recipe = recipeOverrides[game.id] ?? Recipes.recipe(for: game.id)
        var unverified = recipe?.isVerified(build: gameBuild) != true
        do {
            events.yield(.stage(stage))
            guard let recipe else { throw LauncherError.io("Unknown launch game") }
            let paths = paths, journalFileOps = journalFileOps
            let input = try await BlockingIO.run { () throws -> (LaunchSettings, GlobalLaunchSettings, Bool)? in
                let saved = try LaunchSettingsStore(paths: paths).load(game.id)
                var settings = previous?.settings ?? saved
                let selected = try saved.requireProfile()
                // Another launcher may have changed the selection during the download.
                switch requestedProfile {
                case .afterUpdate(let expected) where expected != selected: return nil
                case .shortcut(let slot): settings.profileSlot = slot.rawValue
                case .current, .afterUpdate: settings.profileSlot = selected.rawValue
                }
                var global = try GlobalLaunchSettingsStore(paths: paths).load()
                if let mode = previous?.gameModeEnabled { global.gameModeEnabled = mode }
                let refused = GenshinFps.applies(to: game.id) && settings.unlockFPS && !global.genshinFpsRiskAcknowledged
                // Hand-edited or imported settings cannot bypass the one-time warning.
                if refused { settings.unlockFPS = false }
                return (settings, global, refused)
            }
            guard let (settings, globalSettings, riskRefused) = input else {
                events.finish()
                return
            }
            let profile = try settings.requireProfile()
            event("Launch started", game: game.id, metadata: ["backend": settings.backend.rawValue])
            privateServer = try await privateServerPlan(game: game, retry: previous != nil, committed: privateServerSettings)
            // A custom game folder replaces the official one for the whole session.
            let officialInstallRoot = installRoot
            let installRoot = privateServer?.customInstallRoot ?? officialInstallRoot
            // The official build describes the managed installation only: an
            // unmanaged custom folder is never treated as a verified build.
            let customFolder = privateServer?.customInstallRoot.map {
                $0.standardizedFileURL != officialInstallRoot.standardizedFileURL } ?? false
            if customFolder { unverified = true }
            if let matches = await inspectHostsFile(game.family), matches.totalCount > 0 {
                hostsFileRedirects = matches
                eventLog.post(.warning, "launch", "Hosts file redirects detected", metadata: ["count": String(matches.totalCount)])
                events.yield(.note(.hostsFileRedirects(matches)))
            }
            if riskRefused {
                events.yield(.note(.fpsUnlockUnavailable))
                event("FPS unlock unavailable", game: game.id, metadata: ["reason": "riskNotAcknowledged"])
            }
            let logsEnabled = globalSettings.sessionLogsEnabled
            let identity = try await BlockingIO.run {
                let fs = try ContainedFileSystem(root: installRoot).pinRoot()
                guard try fs.itemType(at: recipe.executable) == .regularFile else { throw LaunchConfigurationError.gameFilesMissing }
                return try fs.rootIdentity()
            }
            if let previous {
                guard previous.gameBuild == gameBuild, previous.gameBuildID == gameBuildID, previous.recipeVersion == recipe.recipeVersion else { throw LaunchConfigurationError.previousUnavailable }
            }
            // A one-time recovery retry restores the last working configuration
            // only: it never prepares, places or injects mods.
            let injectionAllowed = previous == nil
            if !injectionAllowed, injectionPreparation != nil, LaunchInjection.mayInject(game) {
                event("Injection skipped for recovery retry", game: game.id)
            }
            let selection = try await previous.mapSelection(using: runtimes, settings: settings)
            let bundle = selection.bundle
            // Catalog revisions can ship new bundle IDs for a compiled profile, so verify by profile.
            unverified = customFolder || !recipe.isVerified(build: gameBuild, settings: settings, runtimeBundleID: selection.runtimeProfileID)
            event("Launch runtime selected", game: game.id, metadata: ["runtimeBundle": bundle.id.rawValue,
                "buildVerification": unverified ? "unverified" : "verified"])
            // Private server sessions never touch an official prefix, whichever
            // Wine profile is selected.
            let namespace = privateServer == nil ? profile.prefixNamespace(for: game.id) : PrivateServerSupport.prefixGameID(for: game.id)
            let prefix = try await prefixes.prefixURL(game: namespace, bundle: bundle)
            let supportsSurround = SurroundAudio.isSupported(on: operatingSystemVersion)
            if settings.surroundSound && !supportsSurround && SurroundAudio.applies(game: game.id, backend: settings.backend, bundleID: selection.runtimeProfileID) {
                events.yield(.note(.surroundUnavailable))
                event("Surround audio skipped; using normal Wine audio", game: game.id, metadata: ["reason": "unsupportedMacOS"])
            }
            let requiredComponents = LaunchResolver.requiredComponents(recipe: recipe, settings: settings, runtimeBundleID: selection.runtimeProfileID,
                operatingSystemVersion: operatingSystemVersion)
            attempted = LaunchConfiguration(gameBuild: gameBuild, gameBuildID: gameBuildID, selection: selection, recipeVersion: recipe.recipeVersion, settings: settings, requiredComponents: requiredComponents, environment: environment)
            attempted?.modes = LaunchModes(privateServer: privateServer != nil)
            // Read-only, still before any journal or prefix work; after the attempted
            // configuration so a failure here can be compared with the last good one.
            if injectionAllowed, let injectionPreparation {
                moddedAttempt = true
                try await injectionPreparation.validateEligibility(game: game, settings: settings)
                moddedAttempt = false
            }
            guard !selection.componentIDs.isEmpty else { throw LauncherError.io("The runtime bundle has no pinnable components") }
            let compatibilityIDs = try requiredComponents.map { kind in
                guard let id = selection.compatibilityComponentIDs[kind] else { throw LauncherError.io("Required compatibility component has no pin identity") }
                return id
            }
            let ids = Array(Set(selection.componentIDs + compatibilityIDs)).sorted()
            let surroundRequested = requiredComponents.contains(.surroundAudio)
            let surroundModule = surroundRequested ? selection.componentRoots[.surroundAudio].map { SurroundAudio.modulePath.resolved(against: $0) } : nil
            guard !surroundRequested || surroundModule != nil else { throw LauncherError.io("Missing surround component root") }
            var helper: GameModeRuntime?
            if globalSettings.gameModeEnabled || surroundRequested, let gameMode {
                do {
                    let candidate = try await gameMode.prepare(bundle: bundle, game: game, componentIDs: ids,
                        options: GameModeOptions(gameModeEnabled: globalSettings.gameModeEnabled, surroundModule: surroundModule, runtimeProfileID: selection.runtimeProfileID))
                    if supportsSurround || candidate.surroundModule == nil { helper = candidate }
                }
                catch {
                    event("Game Mode unavailable; using normal Wine", game: game.id, metadata: ["reason": "helperPreparationFailed"])
                }
            } else {
                event("Game Mode skipped; using normal Wine", game: game.id,
                    metadata: ["reason": globalSettings.gameModeEnabled ? "helperUnavailable" : "disabled"])
            }
            var previewChoice = try LaunchResolver.resolve(recipe: recipe, settings: settings, installRoot: installRoot, prefix: prefix,
                wineBinary: bundle.wineBinary, proxyPort: 0, componentRoots: selection.componentRoots, baseEnvironment: baseEnvironment,
                runtimeBundleID: selection.runtimeProfileID, displays: displayProbe.connectedDisplays(), gameModeRuntime: helper, gameModeEnabled: globalSettings.gameModeEnabled,
                genshinFpsRiskAcknowledged: globalSettings.genshinFpsRiskAcknowledged, operatingSystemVersion: operatingSystemVersion)
            stage = .lock; events.yield(.stage(stage))
            let (lock, pin) = try await BlockingIO.run {
                let lock = try SessionLock.acquire(paths: paths, game: game.id)
                // A late freeze report can withdraw a baseline after diagnosis.
                if let baseline, try LaunchHistoryStore(paths: paths).load()[game.id] != baseline {
                    throw LaunchConfigurationError.previousUnavailable
                }
                let pin = try RuntimePin.pin(paths: paths, componentIDs: ids)
                return (lock, pin)
            }
            // Another edition may have been installed into the custom folder since
            // preflight: recheck under session exclusion. The binding check is
            // repeated under the location claim lock with the first journal write.
            if let custom = privateServer?.customInstallRoot { try await requireSeparateCustomGameFolder(custom, game: game.id) }
            // The app's record was captured before preflight awaits. Recheck under
            // session exclusion so another process cannot update/move the game in
            // that interval and make the saved configuration evidence inaccurate.
            if let gameBuildID {
                // A custom folder has no record of its own to compare against;
                // the official folder chosen as the custom one still does.
                guard let record = try await GameRecordStore(directory: paths.games).load(game.id),
                    customFolder || (record.installed?.tag == gameBuild
                        && record.installed?.buildID == gameBuildID
                        && record.installPath.standardizedFileURL == installRoot.standardizedFileURL
                        && record.installIdentity == identity),
                    record.pending == nil, !record.uninstalling else {
                    throw LauncherError.busy("Game installation changed before launch")
                }
            }
            let validated = try await previous.mapSelection(using: runtimes, settings: settings)
            guard validated.bundle == bundle, validated.runtimeProfileID == selection.runtimeProfileID,
                Set(validated.componentIDs) == Set(selection.componentIDs),
                requiredComponents.allSatisfy({ validated.componentRoots[$0] == selection.componentRoots[$0]
                    && validated.compatibilityComponentIDs[$0] == selection.compatibilityComponentIDs[$0] }) else {
                throw LauncherError.io("The selected runtime changed before it could be pinned")
            }
            if let candidate = helper, let gameMode {
                do {
                    try await gameMode.validate(candidate, bundle: bundle)
                    event(globalSettings.gameModeEnabled ? "Game Mode helper selected" : "Surround audio helper selected", game: game.id)
                } catch {
                    helper = nil
                    previewChoice = try LaunchResolver.resolve(recipe: recipe, settings: settings, installRoot: installRoot, prefix: prefix,
                        wineBinary: bundle.wineBinary, proxyPort: 0, componentRoots: selection.componentRoots, baseEnvironment: baseEnvironment,
                        runtimeBundleID: selection.runtimeProfileID, genshinFpsRiskAcknowledged: globalSettings.genshinFpsRiskAcknowledged,
                        operatingSystemVersion: operatingSystemVersion)
                    event("Game Mode unavailable; using normal Wine", game: game.id, metadata: ["reason": "helperValidationFailed"])
                }
            }
            let surroundActive = surroundRequested && helper?.surroundModule == surroundModule && helper?.gameID == game.id
            if surroundRequested && !surroundActive {
                events.yield(.note(.surroundUnavailable))
                event("Surround audio skipped; using normal Wine audio", game: game.id, metadata: ["reason": "helperUnavailable"])
            }
            if !globalSettings.gameModeEnabled && !surroundActive { helper = nil }
            let preview = previewChoice
            guard try await read(game: game.id) == nil else { throw LauncherError.busy("Launch recovery is required") }
            let provenance = sessionProvenance
            let (bootSessionUUID, sessionStartTime) = try await BlockingIO.run { try provenance() }
            var session = LaunchSession(sessionID: UUID(), game: game.id, installRoot: installRoot, installIdentity: identity,
                prefix: prefix, bundleID: bundle.id.rawValue, runtimeDigest: bundle.digest, wineBinary: helper?.wineBinary ?? bundle.wineBinary,
                wineserver: helper?.wineserver ?? bundle.wineBinary.deletingLastPathComponent().appendingPathComponent("wineserver"), componentIDs: ids,
                recipeVersion: recipe.recipeVersion, settings: settings, gameExecutable: recipe.executable,
                bootSessionUUID: bootSessionUUID, sessionStartTime: sessionStartTime)
            attempted = LaunchConfiguration(gameBuild: gameBuild, gameBuildID: gameBuildID, selection: selection,
                recipeVersion: recipe.recipeVersion, settings: settings, requiredComponents: requiredComponents,
                gameModeEnabled: globalSettings.gameModeEnabled && helper != nil, environment: environment)
            attempted?.modes = LaunchModes(privateServer: privateServer != nil)
            session.configuration = attempted
            session.historyRetry = previous != nil
            session.privateServer = privateServer.map {
                PrivateServerSessionRecord(dispatchURL: $0.endpoint.normalizedURLString, customInstallRoot: $0.customInstallRoot)
            }
            let context = Context(session: session, lock: lock, pin: pin, hostsFileRedirects: hostsFileRedirects)
            context.endOutcome = "startup failure"
            context.continuation = events; context.unverifiedBuild = unverified; contexts[game.id] = context
            stage = .snapshot; events.yield(.stage(stage))
            if let custom = privateServer?.customInstallRoot {
                // A custom folder has no record, so no install, adopt or move of
                // another edition can see it until the journal names it. The leaf
                // claim lock makes the final check and that journal one step;
                // it is never held across the session, so another edition's
                // download keeps running.
                let claim = try await BlockingIO.run { try LaunchMutationBarrier.acquireLocationClaimLock(paths: paths) }
                defer { claim.release() }
                try await requireSeparateCustomGameFolder(custom, game: game.id)
                try await persist(context.session)
                claim.release()
            } else {
                try await persist(context.session)
            }
            if logsEnabled {
                let clock = clock
                context.log = try await BlockingIO.run {
                    var loggedSettings = settings
                    loggedSettings.display = nil // Saved display names and UUIDs are private.
                    return try SessionLog.create(paths: paths, game: game.id, header: ["recipe": game.id,
                        "recipeVersion": String(recipe.recipeVersion), "gameBuild": gameBuild, "backend": settings.backend.rawValue,
                        "runtimeBundle": bundle.id.rawValue, "runtimeProfile": selection.runtimeProfileID,
                        "runtimeDigest": bundle.digest.hex, "componentIDs": ids.joined(separator: ","),
                        "settings": String(describing: loggedSettings)], now: Date(), timeZone: .current, maxBytes: 64 << 20,
                        ticker: ClockSessionLogTicker(clock: clock), launchSettings: settings)
                }
                context.lifecycleLog = context.log.map(SessionLifecycleLog.init)
            }
            note(context, "stage snapshot")
            context.session.sessionLogURL = context.log?.url
            try await persist(context.session)
            stage = .prepare; events.yield(.stage(stage)); note(context, "stage prepare")
            let initialized = try await prefixes.createPrefix(game: namespace, bundle: bundle)
            guard initialized.standardizedFileURL == prefix.standardizedFileURL else { throw LauncherError.io("Prefix changed during preparation") }
            var request = preview.preparation
            // Official accounts and settings never enter a private server prefix.
            if privateServer != nil { request.gameData = nil }
            let prepared = try await preparation.ensure(prefix: prefix, wineBinary: bundle.wineBinary, request: request)
            if let frameRate = prepared.starRailFrameRate, frameRate == .missing || frameRate == .unreadable {
                events.yield(.note(.starRailSettingsMissing))
                let reason = frameRate == .missing ? "missing" : "unreadable"
                note(context, "Star Rail frame-rate setting " + reason)
                event("Star Rail frame-rate setting is unavailable", game: game.id, metadata: ["reason": reason])
            }
            if prepared.wpfSoftwareRenderingFailed {
                event("Could not configure WPF software rendering", game: game.id, level: .warning)
            }
            // The provider runs only after the prefix's idle preflight, so no
            // Wine helper can be armed while MacGacha is still preparing it.
            moddedAttempt = injectionAllowed && injectionPreparation != nil
            let injection = injectionAllowed ? try await prepareInjection(game: game, settings: settings, bundle: bundle,
                prefix: prefix, context: context) : nil
            moddedAttempt = injection != nil
            context.session.configuration?.modes = LaunchModes(mods: moddedAttempt, privateServer: privateServer != nil)
            attempted = context.session.configuration
            // Still idle: no helper has started. Mods OFF (and a recovery retry)
            // also reconciles so that overrides this app owns are removed;
            // unowned OFF makes no Wine call.
            try await reconcileNativeProxyOverrides(game: game, bundle: bundle, prefix: prefix,
                native: injection?.loading == .nativeProxy, context: context)
            if let privateServer {
                try await reconcilePrivateServerOverrides(bundle: bundle, prefix: prefix, stem: privateServer.patchStem, context: context)
            }
            let original = context.session, log = context.log, hideHooks = hideHooks, keepsFileIdentity = keepsFileIdentity, beforeJournalRead = beforeJournalRead
            let (hiddenSnapshot, hideResult) = try await BlockingIO.run {
                var snapshot = original
                try LaunchCopies.copyIfPresent(preview.copyIfPresent, installRoot: installRoot,
                    system32: prefix.appendingPathComponent("drive_c/windows/system32"), log: log)
                for copy in preview.componentCopies {
                    try LaunchCopies.copyRequired([(copy.source, copy.toSystem32)], componentRoot: copy.root,
                        system32: prefix.appendingPathComponent("drive_c/windows/system32"), log: log)
                }
                let result = Result { try HiddenFiles(hooks: hideHooks, keepsFileIdentity: keepsFileIdentity).hide(preview.hidden, session: &snapshot,
                    journal: LaunchJournal(paths: paths, fileOps: journalFileOps, sessionOwned: true, beforeRead: beforeJournalRead)) }
                return (snapshot, result)
            }
            // inout progress survives errors, including a rename followed by a
            // failed done write. The on-disk journal remains authoritative.
            context.session = hiddenSnapshot
            note(context, "files hidden: \(hiddenSnapshot.hides.filter { $0.status == .done }.count)")
            try hideResult.get()
            stage = .proxy; events.yield(.stage(stage)); note(context, "stage proxy")
            let sessionLogWriter = sessionLogWriter, lifecycleLog = context.lifecycleLog
            let logger: @Sendable (String) -> Void = {
                if logsEnabled, let lifecycleLog { sessionLogWriter.post(.line(lifecycleLog, $0), bytes: $0.utf8.count) }
            }
            let routing = privateServer.map {
                SessionProxyRouting.starRailPrivateServer(targetHost: $0.endpoint.host, targetPort: $0.endpoint.port,
                    targetUseTLS: $0.endpoint.scheme == "https")
            }
            context.proxy = try await proxyFactory(preview.blockedHosts, routing, logger)
            context.session.proxyPort = context.proxy?.port
            let displays = displayProbe.connectedDisplays()
            let resolved = try LaunchResolver.resolve(recipe: recipe, settings: settings, installRoot: installRoot, prefix: prefix,
                wineBinary: bundle.wineBinary, proxyPort: context.proxy!.port, componentRoots: selection.componentRoots, baseEnvironment: baseEnvironment, runtimeBundleID: selection.runtimeProfileID, displays: displays, gameModeRuntime: helper, gameModeEnabled: globalSettings.gameModeEnabled,
                genshinFpsRiskAcknowledged: globalSettings.genshinFpsRiskAcknowledged, operatingSystemVersion: operatingSystemVersion)
            context.fpsInjector = resolved.fpsInjector // Fresh launches only; reattachment never resolves a command.
            // The initial settings dump precedes preparation; record the actual spawn decision here.
            note(context, "settings: backendFrameLimitApplied=\(resolved.frameLimit.backendLimit != nil)")
            if case .game(let limit, let refreshHz) = resolved.frameLimit {
                events.yield(.note(.frameLimitLeftToGame(limit: limit, refreshHz: refreshHz)))
                eventLog.post(.info, "launch", "Frame limit left to game", metadata: [
                    "limit": String(limit), "refreshHz": String(refreshHz)
                ])
            }
            if !displays.isEmpty {
                let selection = resolved.displayFallback ? "fallback" : (settings.display == nil ? "main" : "chosen")
                note(context, "display=\(selection)")
                event("Display selected", game: game.id, metadata: ["display": selection])
            }
            let processLaunch: ResolvedLaunch
            let expectedGamePath = WinePath.windowsPath(for: recipe.executable.resolved(against: installRoot))
            if let injection, injection.loading == .nativeProxy {
                // The game loads the placed payload itself; its command is unchanged.
                processLaunch = try injection.nativeLaunch(resolved, expectedGamePath: expectedGamePath)
            } else if let injection {
                processLaunch = try injection.wrap(resolved, expectedGamePath: expectedGamePath)
            } else {
                processLaunch = resolved
            }
            if let privateServer, let directory = privateServer.serverDirectory {
                try await startPrivateServer(context, directory: directory, endpoint: privateServer.endpoint)
            }
            stage = .spawn; events.yield(.stage(stage)); note(context, "stage spawn")
            if let injection, injection.loading == .nativeProxy {
                // After every component copy and hide, before anything is spawned.
                try await placeNativeProxy(context, configuration: injection.configuration)
            }
            if let patchDLL = privateServer?.patchDLL {
                try await placePrivateServerPatch(context, source: patchDLL)
            }
            context.session.state = .spawning; try await persist(context.session)
            let spawner = spawner, output = context.log?.processOutput ?? .discard
            let process = try await BlockingIO.run {
                try spawner.spawn(processLaunch.executable, arguments: processLaunch.arguments, environment: processLaunch.environment,
                    currentDirectory: processLaunch.currentDirectory, output: output)
            }
            context.ownedWrapper = process
            context.session.processes = [process]
            context.session.processGroupIDs = [process.pid]
            try await persist(context.session)
            stage = .watch; events.yield(.stage(stage)); note(context, "stage watch")
            await watch(game: game.id, executable: recipe.executable.components.last!)
            return
        } catch let thrown {
            // An unreadable Mods preference fails the launch like any other error but
            // is unknown evidence: never diagnose it as a modded attempt.
            let unreadable = thrown as? InjectionStateUnreadable
            let error = unreadable?.underlying ?? thrown
            if unreadable != nil { moddedAttempt = false }
            if moddedAttempt { attempted?.modes?.mods = true }
            event("Launch failed", game: game.id, level: .error, metadata: Self.failureMetadata(error, stage: stage))
            var diagnosis = await diagnose(game: game.id, gameBuild: gameBuild, gameBuildID: gameBuildID, reason: .classify(error), attempted: attempted,
                allowRetry: previous == nil && privateServer == nil, moddedAttempt: moddedAttempt)
            // Private server settings can be refused before a configuration exists.
            if attempted == nil, previous == nil, let settings = privateServerSettings { diagnosis.modes = LaunchModes(privateServer: settings.enabled) }
            if let context = contexts[game.id] {
                // hide() may have durably recorded more entries before throwing.
                if var persisted = try? await read(game: game.id), persisted.sessionID == context.session.sessionID {
                    // The in-memory native record is never older than the journal's.
                    persisted.nativeProxy = context.session.nativeProxy
                    persisted.privateServer = context.session.privateServer
                    context.session = persisted
                }
                if let owned = context.ownedWrapper {
                    if !context.session.processes.contains(owned) { context.session.processes.append(owned) }
                    context.session.processGroupIDs = (context.session.processGroupIDs ?? []).union([owned.pid])
                }
                noteFailure(error, stage: stage, context: context)
                if context.ownedWrapper != nil, let executable = Self.executable(context.session) {
                    // A successful spawn is irreversible: retain ownership and
                    // defer its failure report until verified end and restore.
                    context.deferredFailure = Self.failure(error, stage: stage, log: context.lifecycleLog?.url,
                        unverified: unverified, diagnosis: diagnosis, hostsFileRedirects: hostsFileRedirects,
                        sessionID: context.session.sessionID)
                    await pending(context, reason: "Process state could not be confirmed")
                    await watch(game: game.id, executable: executable)
                } else {
                    context.hasEnded = true
                    await stopProxy(context)
                    // A failed read is not evidence that the snapshot is absent.
                    var confirmedMissing = false
                    if stage == .snapshot {
                        do { confirmedMissing = try await read(game: game.id) == nil } catch {}
                    }
                    if confirmedMissing {
                        // No journal was ever written, so no server was started either.
                        await stopPrivateServer(context)
                        contexts[game.id] = nil; reservedGame = nil
                    } else { _ = await restore(context) }
                    await report(error, stage: stage, context: context, unverified: unverified, diagnosis: diagnosis)
                }
            } else {
                events.yield(.failed(Self.failure(error, stage: stage, log: nil, unverified: unverified,
                    diagnosis: diagnosis, hostsFileRedirects: hostsFileRedirects))); events.finish()
                reservedGame = nil
            }
        }
    }

    private func prepareInjection(game: GameDefinition, settings: LaunchSettings, bundle: InstalledRuntimeBundle,
        prefix: URL, context: Context) async throws -> LaunchInjection.Prepared? {
        guard let injectionPreparation else { return nil }
        let backend = LaunchInjection.backendD3D11URL(for: bundle)
        guard let configuration = try await injectionPreparation.prepare(game: game,
            runtimeBundleID: bundle.id.rawValue, backendD3D11: backend, settings: settings) else { return nil }
        do {
            // An enabled configuration is all-or-nothing: never quietly launch an
            // unsupported edition, backend or runtime without the requested mods.
            guard LaunchInjection.supports(game: game, bundle: bundle, settings: settings) else {
                throw LauncherError.io("XXMI injection supports Global Honkai: Star Rail and Zenless Zone Zero on the verified D3DMetal runtime with Direct3D 11")
            }
            let paths = paths
            let prepared = try await BlockingIO.run {
                try LaunchInjection.validate(configuration, paths: paths, prefix: prefix, bundle: bundle, game: game)
            }
            // New ZZZ sessions load natively on Direct3D 11 only. A hook-runner
            // ZZZ snapshot is refused rather than started through another route;
            // older ZZZ hook journals remain recoverable.
            if game.family == .zzz {
                guard prepared.loading == .nativeProxy else {
                    throw LauncherError.io("Zenless Zone Zero mods require a native loading snapshot")
                }
                guard !settings.directX12 else {
                    throw LauncherError.io("Zenless Zone Zero mods require DirectX 12 to be turned off")
                }
            } else if prepared.loading == .nativeProxy {
                throw LauncherError.io("Native mod loading is established only for Zenless Zone Zero")
            }
            // The snapshot must be durable before any Wine helper can start.
            context.session.injection = prepared.configuration
            try await persist(context.session)
            note(context, "injection snapshot prepared")
            event("Injection prepared", game: game.id, metadata: ["runtimeBundle": bundle.id.rawValue])
            return prepared
        } catch {
            // Nothing has run from this snapshot. A failed journal write may
            // still have recorded it; a later finish treats the missing
            // directory as already finished.
            await injectionPreparation.discard(configuration: configuration)
            throw error
        }
    }

    private func reconcileNativeProxyOverrides(game: GameDefinition, bundle: InstalledRuntimeBundle, prefix: URL,
        native: Bool, context: Context) async throws {
        guard game.family == .zzz, game.region == .global else { return }
        guard let reconciler = preparation as? any LaunchNativeProxyOverridePreparing else {
            if native { throw LauncherError.io("Native mod loading is unavailable") }
            return
        }
        let outcome = try await reconciler.reconcileNativeProxyOverrides(prefix: prefix, wineBinary: bundle.wineBinary, enabled: native)
        guard outcome.action != .unchanged || !outcome.residualKeys.isEmpty else { return }
        let action = switch outcome.action { case .unchanged: "unchanged"; case .applied: "applied"; case .removed: "removed" }
        note(context, "native proxy overrides \(action) residual=\(outcome.residualKeys.count)")
        event("Native proxy overrides reconciled", game: game.id,
            metadata: ["action": action, "residualKeys": String(outcome.residualKeys.count)])
    }

    /// Write-ahead placement through the journal. The in-memory session keeps
    /// the transaction's newest record even when a journal write fails after a
    /// disk mutation, so restore always sees every file it may own.
    private func placeNativeProxy(_ context: Context, configuration: LaunchInjectionConfiguration) async throws {
        let paths = paths, journalFileOps = journalFileOps, beforeJournalRead = beforeJournalRead, files = nativeProxyFiles
        let original = context.session
        let (placed, result) = try await BlockingIO.run {
            var snapshot = original
            var record: NativeProxyRecord?
            let journal = LaunchJournal(paths: paths, fileOps: journalFileOps, sessionOwned: true, beforeRead: beforeJournalRead)
            let result = Result {
                try files.place(sessionDirectory: configuration.sessionDirectory.standardizedFileURL,
                    prefix: original.prefix.standardizedFileURL, sessionID: original.sessionID, record: &record) { next in
                    var candidate = snapshot
                    candidate.nativeProxy = next
                    try Self.writeNativeOwnership(candidate, journal: journal)
                    snapshot = candidate
                }
            }
            snapshot.nativeProxy = record
            return (snapshot, result)
        }
        context.session = placed
        note(context, placed.nativeProxy == nil ? "native proxy not placed" : "native proxy placed")
        try result.get()
        event("Native proxy placed", game: placed.game)
    }

    /// The only writer of native ownership: a native transaction step. Every
    /// other journal write keeps whatever native record is already durable.
    private nonisolated static func writeNativeOwnership(_ session: LaunchSession, journal: LaunchJournal) throws {
        guard let prior = try journal.read(game: session.game), prior.sessionID == session.sessionID else {
            throw LauncherError.io("The launch journal is missing or belongs to another session")
        }
        guard prior.hides.allSatisfy({ durable in session.hides.contains { $0.path == durable.path } }) else {
            throw LauncherError.io("Refusing to replace newer launch recovery ownership")
        }
        try journal.write(session)
    }

    /// The validated settings one private server launch runs from.
    private struct PrivateServerPlan: Sendable {
        let endpoint: PrivateServerEndpoint
        let serverDirectory: URL?
        let patchDLL: URL?
        let patchStem: String?
        let customInstallRoot: URL?
    }

    /// nil for every launch without private server mode. A recovery retry never
    /// uses it: it restores the last official configuration.
    private func privateServerPlan(game: GameDefinition, retry: Bool, committed: PrivateServerSettings?) async throws -> PrivateServerPlan? {
        guard PrivateServerSupport.supports(gameID: game.id) else { return nil }
        let store = PrivateServerSettingsStore(paths: paths), id = game.id
        if retry {
            if (try? await BlockingIO.run { try store.load(game: id) })?.enabled == true {
                event("Private server skipped for recovery retry", game: id)
            }
            return nil
        }
        // The app's committed snapshot is what the user saw saved; re-reading the
        // file here could pick up a later edit queued while Play prepared.
        let settings: PrivateServerSettings
        if let committed { settings = committed }
        else { settings = try await BlockingIO.run { try store.load(game: id) } }
        guard settings.enabled else { return nil }
        try settings.validate()
        // Only the separate acceptance record counts; a hand-edited settings
        // file cannot accept the risk. Any read failure fails closed.
        guard try await BlockingIO.run({ try store.isRiskAcknowledged(for: id) }) else {
            throw LauncherError.io("Private server mode requires acknowledging the risk first")
        }
        let custom = settings.customGameDirectoryURL?.standardizedFileURL
        if let custom { try await requireSeparateCustomGameFolder(custom, game: id) }
        return PrivateServerPlan(endpoint: try settings.validatedEndpoint(), serverDirectory: settings.serverDirectoryURL,
            patchDLL: settings.patchDLLURL, patchStem: try settings.validatedPatchDLLName()?.stem,
            customInstallRoot: custom)
    }

    /// A custom folder is hidden into and restored like an installation, so it
    /// must never overlap another edition's installation, a folder another
    /// edition's outstanding launch or unfinished move uses, or launcher data.
    private func requireSeparateCustomGameFolder(_ folder: URL, game: String) async throws {
        // Records and journals are read in one step on the store's I/O queue.
        do {
            try await GameRecordStore(directory: paths.games).checkLocation(folder, excluding: game,
                reserved: [paths.root, paths.runtimes])
        } catch LauncherError.unsafePath(_) {
            throw LauncherError.io("The private server game folder overlaps another installation or MacGacha's data")
        }
    }

    /// Patch files are only ever touched inside a private server prefix that is
    /// a real directory directly under the launcher's prefix root.
    private func requirePrivateServerPrefix(_ session: LaunchSession) async throws {
        let prefixes = paths.prefixes.standardizedFileURL, prefix = session.prefix.standardizedFileURL
        let name = prefix.lastPathComponent
        guard prefix.deletingLastPathComponent().path == prefixes.path,
            name.hasPrefix(PrivateServerSupport.prefixGameID(for: session.game) + "-") else {
            throw LauncherError.unsafePath("private server prefix")
        }
        try await BlockingIO.run {
            guard try ContainedFileSystem(root: prefixes).itemType(at: SafeRelativePath(name)) == .directory else {
                throw LauncherError.unsafePath("private server prefix")
            }
        }
    }

    /// Runs while the prefix is idle. Without a patch it removes an override a
    /// previous session owned.
    private func reconcilePrivateServerOverrides(bundle: InstalledRuntimeBundle, prefix: URL, stem: String?,
        context: Context) async throws {
        guard let reconciler = preparation as? any LaunchPrivateServerOverridePreparing else {
            if stem != nil { throw LauncherError.io("Private server DLL override preparation is unavailable") }
            return
        }
        let outcome = try await reconciler.reconcilePrivateServerOverrides(prefix: prefix, wineBinary: bundle.wineBinary, dllStem: stem)
        guard outcome.action != .unchanged || !outcome.residualKeys.isEmpty else { return }
        let action = switch outcome.action { case .unchanged: "unchanged"; case .applied: "applied"; case .removed: "removed" }
        note(context, "private server overrides \(action) residual=\(outcome.residualKeys.count)")
        event("Private server overrides reconciled", game: context.session.game,
            metadata: ["action": action, "residualKeys": String(outcome.residualKeys.count)])
    }

    /// The server stays out of the session's processes and groups: the watcher
    /// would otherwise never see the game session end.
    private func startPrivateServer(_ context: Context, directory: URL, endpoint: PrivateServerEndpoint) async throws {
        guard !(await privateServerProbe.isReady(at: endpoint.readinessURL)) else {
            throw LauncherError.busy("A server is already listening at the configured private server address")
        }
        let resolver = privateServerDotnetSearchPaths.map { PrivateServerSidecarResolver(dotnetSearchPaths: $0) }
            ?? PrivateServerSidecarResolver()
        // Durable intent first: a crash after the spawn and before the identity
        // is recorded still leaves recovery something to scan for, including an
        // unreadable process running from the resolved executable's own folder.
        // The command is resolved exactly once: the folder journaled here is the
        // folder of the executable that is spawned.
        let serverDirectory = directory.standardizedFileURL, environment = baseEnvironment
        let (command, executableRoot) = try await BlockingIO.run {
            let command = try resolver.resolve(directory: directory, baseEnvironment: environment)
            return (command, Self.privateServerExecutableRoot(command.executable, directory: serverDirectory))
        }
        context.session.privateServer?.serverDirectory = serverDirectory
        context.session.privateServer?.serverExecutableRoot = executableRoot
        context.session.privateServer?.serverLaunchPending = true
        try await persist(context.session)
        let game = context.session.game, sessionID = context.session.sessionID, boot = context.session.bootSessionUUID
        let inspector = inspector
        let roots = [serverDirectory] + (executableRoot.map { [$0] } ?? [])
        _ = try await PrivateServerSidecar(resolver: resolver).start(command: command, endpoint: endpoint,
            sessionID: sessionID, spawner: spawner, output: context.log?.processOutput ?? .discard,
            probe: privateServerProbe, clock: clock, timeout: privateServerStartupTimeout,
            pollInterval: privateServerPollInterval, gracePeriod: privateServerGracePeriod,
            status: privateServerStatus ?? OwnedSessionChild.systemStatus, signal: privateServerSignal,
            descendants: privateServerDescendantScan(sessionID: sessionID, identity: nil, group: nil,
                bootSessionUUID: boot, executableRoots: roots),
            // A failure after the spawn stops the child just spawned, so its scan
            // must cover that identity and group.
            descendantsForServer: { [self] managed in
                self.privateServerDescendantScan(sessionID: sessionID, identity: managed.identity,
                    group: managed.processGroupID, bootSessionUUID: boot,
                    executableRoots: Self.privateServerExecutableRoots(directory: serverDirectory,
                        recorded: executableRoot))
            },
            isAlive: privateServerIsAlive ?? { inspector.isAlive($0) },
            onSpawn: { [self] managed in try await self.recordPrivateServerSpawn(managed, game: game, sessionID: sessionID) })
        context.session.privateServer?.serverLaunchPending = nil
        try await persist(context.session)
        note(context, "private server ready")
        event("Private server started", game: context.session.game)
    }

    /// Runs before the first readiness poll. A throw makes the sidecar stop the
    /// child it just spawned.
    private func recordPrivateServerSpawn(_ server: ManagedPrivateServer, game: String, sessionID: UUID) async throws {
        guard let context = contexts[game], context.session.sessionID == sessionID else {
            throw LauncherError.io("The launch session changed while the private server started")
        }
        context.ownedPrivateServer = server
        context.session.privateServer?.serverProcess = server.identity
        context.session.privateServer?.serverProcessGroupID = server.processGroupID
        context.session.privateServer?.serverLaunchPending = true
        try await persist(context.session)
    }

    /// Every process carrying this session's environment marker. The scope makes
    /// an unreadable process of the server's group or identity, or one running
    /// from the server folder, an uncertain scan. The group only counts with the
    /// boot it was recorded in.
    private nonisolated func privateServerDescendantScan(sessionID: UUID, identity: ProcessIdentity?,
        group: Int32?, bootSessionUUID: String?, executableRoots: [URL]) -> PrivateServerSidecar.Descendants {
        let scope = ProcessInspectionScope(executableRoots: executableRoots, processGroupIDs: group.map { [$0] } ?? [],
            identities: identity.map { [$0] } ?? [], bootSessionUUID: bootSessionUUID)
        if let privateServerDescendants { return { try privateServerDescendants(sessionID, scope) } }
        let inspector = inspector
        return {
            try inspector.processes(environmentContains: PrivateServerSidecarResolver.sessionEnvironmentKey,
                value: sessionID.uuidString, scope: scope).map(\.identity)
        }
    }

    /// The folder of a resolved executable (a .NET SDK), unless it lies inside
    /// the server folder or is a shared system command folder that would make
    /// every unreadable process there uncertain. Links are followed first: a
    /// Homebrew `/opt/homebrew/bin/dotnet` runs from its Cellar folder, which is
    /// what the kernel reports. Synchronous filesystem I/O: use BlockingIO.run.
    nonisolated static func privateServerExecutableRoot(_ executable: URL, directory: URL?) -> URL? {
        let shared: Set<String> = ["/bin", "/usr/bin", "/sbin", "/usr/sbin", "/usr/local/bin", "/opt/homebrew/bin"]
        let folder = executable.resolvingSymlinksInPath().standardizedFileURL.deletingLastPathComponent()
        guard !shared.contains(folder.path) else { return nil }
        if let directory = directory?.standardizedFileURL,
            folder.path == directory.path || folder.path.hasPrefix(directory.path + "/") { return nil }
        return folder
    }

    /// The server folder and the executable folder recorded in the journal
    /// before the spawn (also after a launcher restart). The spawned command is
    /// the one that folder was computed from.
    private nonisolated static func privateServerExecutableRoots(directory: URL?, recorded: URL?) -> [URL] {
        var roots = directory.map { [$0.standardizedFileURL] } ?? []
        if let recorded = recorded?.standardizedFileURL, !roots.contains(recorded) { roots.append(recorded) }
        return roots
    }

    /// SIGINT, grace, then SIGKILL, until the leader and every marked descendant
    /// are gone. A server left by an earlier launcher run is signalled only in
    /// the boot that started it. Ownership is cleared only on `.stopped`.
    @discardableResult
    private func stopPrivateServer(_ context: Context) async -> PrivateServerStopOutcome {
        guard let record = context.session.privateServer, record.ownsServer || context.ownedPrivateServer != nil else {
            return .stopped
        }
        let identity: ProcessIdentity?, group: Int32?
        let status: PrivateServerSidecar.Status
        if let owned = context.ownedPrivateServer {
            identity = owned.identity; group = owned.processGroupID
            status = privateServerStatus ?? OwnedSessionChild.systemStatus
        } else {
            guard let boot = context.session.bootSessionUUID else {
                return .uncertain(reason: "The private server's boot is unknown")
            }
            let provenance = sessionProvenance
            let current: String
            do { current = try await BlockingIO.run { try provenance().bootSessionUUID } }
            catch { return .uncertain(reason: "Boot provenance unavailable") }
            identity = record.serverProcess; group = record.serverProcessGroupID
            if current != boot {
                // A reboot ended every process of that boot.
                return await clearPrivateServerOwnership(context)
            }
            let inspector = inspector
            status = { inspector.isAlive($0) ? .running : .exited(nil) }
        }
        let roots = Self.privateServerExecutableRoots(directory: record.serverDirectory,
            recorded: record.serverExecutableRoot)
        let inspector = inspector
        // Shared with the startup cleanup: a leader the readiness poll reaped is
        // never asked about or signalled again.
        var outcome = await PrivateServerSidecar().stop(identity: identity, processGroupID: group, clock: clock,
            gracePeriod: privateServerGracePeriod, status: status, signal: privateServerSignal,
            descendants: privateServerDescendantScan(sessionID: context.session.sessionID, identity: identity, group: group,
                bootSessionUUID: context.session.bootSessionUUID, executableRoots: roots),
            isAlive: privateServerIsAlive ?? { inspector.isAlive($0) },
            leaderState: context.ownedPrivateServer?.leaderState)
        if case .stopped = outcome { outcome = await clearPrivateServerOwnership(context) }
        switch outcome {
        case .stopped: break
        case .uncertain(let reason):
            note(context, "private server stop uncertain: \(reason)")
            event("Private server stop uncertain", game: context.session.game, level: .warning)
        }
        return outcome
    }

    /// Durable first: in-memory ownership (and its shared leader state) is
    /// dropped only once the journal no longer names the server, so a failed
    /// write leaves recovery pending with everything a retry needs.
    private func clearPrivateServerOwnership(_ context: Context) async -> PrivateServerStopOutcome {
        guard context.session.privateServer?.ownsServer == true else {
            context.ownedPrivateServer = nil
            return .stopped
        }
        var snapshot = context.session
        snapshot.privateServer?.serverProcess = nil
        snapshot.privateServer?.serverProcessGroupID = nil
        snapshot.privateServer?.serverLaunchPending = nil
        do { try await persist(snapshot) }
        catch {
            event("Private server ownership not cleared", game: context.session.game, level: .warning)
            return .uncertain(reason: "Could not persist private server shutdown")
        }
        context.session.privateServer?.serverProcess = nil
        context.session.privateServer?.serverProcessGroupID = nil
        context.session.privateServer?.serverLaunchPending = nil
        context.ownedPrivateServer = nil
        return .stopped
    }

    /// Write-ahead placement through the journal, like `placeNativeProxy`.
    private func placePrivateServerPatch(_ context: Context, source: URL) async throws {
        try await requirePrivateServerPrefix(context.session)
        let paths = paths, journalFileOps = journalFileOps, beforeJournalRead = beforeJournalRead, files = privateServerPatchFiles
        let original = context.session
        let (placed, result) = try await BlockingIO.run {
            var snapshot = original
            var record: PrivateServerPatchRecord?
            let journal = LaunchJournal(paths: paths, fileOps: journalFileOps, sessionOwned: true, beforeRead: beforeJournalRead)
            let result = Result {
                try files.place(sourceDLL: source, prefix: original.prefix.standardizedFileURL,
                    sessionID: original.sessionID, record: &record) { next in
                    var candidate = snapshot
                    candidate.privateServer?.patchFile = next
                    try Self.writePrivateServerOwnership(candidate, journal: journal)
                    snapshot = candidate
                }
            }
            snapshot.privateServer?.patchFile = record
            return (snapshot, result)
        }
        context.session = placed
        let owned = placed.privateServer?.patchFile != nil
        note(context, owned ? "private server patch placed" : "private server patch not placed")
        try result.get()
        event("Private server patch placed", game: placed.game)
    }

    /// The only writer of patch ownership: a patch transaction step. It applies
    /// the same session and hide checks as a native step.
    private nonisolated static func writePrivateServerOwnership(_ session: LaunchSession, journal: LaunchJournal) throws {
        try writeNativeOwnership(session, journal: journal)
    }

    private func watch(game: String, executable: String) async {
        guard let context = contexts[game] else { return }
        let watcher = SessionWatcher(runtimesRoot: paths.runtimes, inspector: inspector, runner: runner, clock: clock)
        let reaper = context.ownedWrapper.map { OwnedWrapperReaper(identity: $0) }
        let supervisionClock = clock
        let reaperClock = AnyLaunchClock(supervisionClock)
        defer { reaper?.continueReaping(clock: reaperClock) }
        while true {
            do {
                try await prepareRecoveredLog(context)
                if context.session.state == .running { await startQualificationMonitor(context) }
                var watching = context.session
                watching.state = context.watchPhase
                try await watcher.watch(session: watching, executable: executable, ownedWrapper: context.ownedWrapper, ownedReaper: reaper,
                    childrenEnded: { try await self.fpsChildHasEnded(game: game) }) { processes in
                    try await self.observed(game: game, processes: processes)
                }
                context.hasEnded = true
                await checkpointPlayTimeEnd(context)
                context.fpsWorker?.cancel()
                context.endOutcome = context.ready ? "normal" : "before ready"
                context.session.state = .ending; try await persist(context.session)
                context.continuation?.yield(.ended(normal: context.ready))
                if !context.ready { noteFailure(LauncherError.io("The game ended before a window appeared"), stage: .watch, context: context) }
                await stopProxy(context)
                // restore() stops the private server and keeps it owned if uncertain.
                _ = await restore(context)
                if let failure = context.deferredFailure {
                    context.continuation?.yield(.stage(.report)); context.continuation?.yield(.failed(failure)); context.continuation?.finish()
                } else if !context.ready {
                    let cause = await endCause(context)
                    await report(LauncherError.io("The game ended before a window appeared"), stage: .watch, context: context,
                        unverified: context.unverifiedBuild, cause: cause)
                } else { context.continuation?.yield(.stage(.report)); context.continuation?.finish() }
                return
            } catch SessionWatchError.startup {
                context.hasEnded = true
                context.fpsWorker?.cancel()
                context.endOutcome = "startup failure"
                noteFailure(LauncherError.io("The game did not start"), stage: .watch, context: context)
                context.continuation?.yield(.ended(normal: false)); await stopProxy(context)
                _ = await restore(context)
                if let failure = context.deferredFailure {
                    context.continuation?.yield(.stage(.report)); context.continuation?.yield(.failed(failure)); context.continuation?.finish()
                } else {
                    let cause = await endCause(context)
                    await report(LauncherError.io("The game did not start"), stage: .watch, context: context,
                        unverified: context.unverifiedBuild, cause: cause)
                }
                return
            } catch {
                // A failed write or incomplete scan cannot authorize restoration or
                // disconnect a potentially live game from its session proxy.
                note(context, "watch retry: process state unknown")
                await pending(context, reason: "Process state could not be confirmed")
                // Ownership is independent of observer cancellation. Even if an
                // internal task is cancelled, retry pacing must not busy-loop.
                let clock = clock
                _ = try? await Task.detached { try await clock.sleep(for: .seconds(1)) }.value
            }
        }
    }

    private func observed(game: String, processes: [ProcessIdentity]) async throws {
        guard let context = contexts[game] else { return }
        context.watchPhase = .running
        context.session.startupPending = false
        context.session.state = .running
        if processes.isEmpty {
            context.runningTimer = nil; context.lastConfirmedElapsed = .zero
        } else if let timer = context.runningTimer {
            context.session.reachedRunning = true
            let elapsed = timer()
            let interval = (elapsed - context.lastConfirmedElapsed).components
            let seconds = max(0, Double(interval.seconds) + Double(interval.attoseconds) / 1e18)
            context.session.confirmedRunningSeconds = min(31_536_000, (context.session.confirmedRunningSeconds ?? 0) + seconds)
            context.lastConfirmedElapsed = elapsed
        } else {
            context.session.reachedRunning = true
            let timerClock = clock
            let timer = AnyLaunchClock(timerClock)
            context.runningTimer = { timer.now }
        }
        if !processes.isEmpty { await checkpointPlayTimeLife(context) }
        context.session.processes = Array(Set(context.session.processes + processes)).sorted { $0.pid < $1.pid }
        try await persist(context.session)
        if !processes.isEmpty {
            enableRecoveredLog(context)
            await startQualificationMonitor(context)
        }
        if !context.runningAnnounced, let process = processes.sorted(by: { $0.pid < $1.pid }).first {
            context.runningAnnounced = true
            note(context, "game process detected: pid \(process.pid)")
            event("Game running", game: game, metadata: ["pid": String(process.pid), "playID": PlayTimeStore.playID(for: context.session.sessionID)])
            context.continuation?.yield(.running)
        }
        if !processes.isEmpty { try await startFpsInjector(context) }
    }

    private func checkpointPlayTimeLife(_ context: Context) async {
        context.observedGameInProcess = true
        guard context.session.verifiedEndedAt == nil else { return }
        context.lifeObservationRevision &+= 1
        let revision = context.lifeObservationRevision, date = now(), readInstant = playTimeInstant
        let instant = try? await BlockingIO.run { try readInstant() }
        guard contexts[context.session.game] === context, !context.hasEnded,
            context.session.verifiedEndedAt == nil, context.lifeObservationRevision == revision else { return }
        let monotonic = instant.flatMap { value in
            value.bootSessionUUID == context.session.bootSessionUUID && value.seconds.isFinite && value.seconds >= 0 ? value.seconds : nil
        }
        if let monotonic, let previous = context.session.lastLifeMonotonicSeconds, monotonic < previous { return }
        if context.session.runningSince == nil {
            context.session.runningSince = date
            context.session.runningMonotonicSeconds = monotonic
        }
        context.session.lastLifeAt = date
        context.session.lastLifeMonotonicSeconds = monotonic
    }

    private func checkpointPlayTimeEnd(_ context: Context) async {
        guard context.session.verifiedEndedAt == nil else { return }
        let session = context.session, readInstant = playTimeInstant
        let observed = context.observedGameInProcess
        let end = now()
        let seconds: Double?
        if observed {
            let instant = try? await BlockingIO.run { try readInstant() }
            if let start = session.runningMonotonicSeconds, let instant,
                instant.bootSessionUUID == session.bootSessionUUID,
                instant.seconds.isFinite, instant.seconds >= start {
                seconds = instant.seconds - start
            } else { seconds = nil }
        } else {
            var evidence = max(session.supervisedPlaySeconds ?? 0, session.confirmedRunningSeconds ?? 0)
            if let start = session.runningMonotonicSeconds, let last = session.lastLifeMonotonicSeconds, last >= start {
                evidence = max(evidence, last - start)
            } else if let start = session.runningSince, let last = session.lastLifeAt, last <= end {
                evidence = max(evidence, last.timeIntervalSince(start))
            }
            if let start = session.runningSince, let modified = session.sessionLogEvidenceAt, modified <= end {
                evidence = max(evidence, modified.timeIntervalSince(start))
            }
            seconds = min(evidence, PlayTimeStore.recoveryWindowSeconds)
        }
        context.session.verifiedEndedAt = end
        context.session.playTimeEndRecovered = !observed
        context.session.supervisedPlaySeconds = seconds
    }

    private func prepareRecoveredLog(_ context: Context) async throws {
        guard context.lifecycleLog == nil, !context.recoveredLogEvidenceReady,
            let url = context.session.sessionLogURL else { return }
        var snapshot = context.session
        if snapshot.sessionLogEvidenceCaptured != true {
            let paths = paths, game = snapshot.game, discoveredAt = now()
            let modified = try? await BlockingIO.run {
                try SessionLog.lastModificationDate(paths: paths, game: game, url: url)
            }
            snapshot.sessionLogEvidenceAt = modified.flatMap { $0 <= discoveredAt ? $0 : nil }
            snapshot.sessionLogEvidenceCaptured = true
            // Retain the first read through failed or uncertain publication.
            // Readiness remains false until the checkpoint is durably saved.
            context.session.sessionLogEvidenceAt = snapshot.sessionLogEvidenceAt
            context.session.sessionLogEvidenceCaptured = true
        }
        // Re-publish even an existing marker to resolve uncertain writes before
        // any cap, ticker or lifecycle append can change the evidence inode.
        try await persist(snapshot)
        context.session = snapshot
        context.recoveredLogEvidenceReady = true
        enableRecoveredLog(context)
    }

    private func enableRecoveredLog(_ context: Context) {
        guard context.recoveredLogEvidenceReady, context.lifecycleLog == nil, let url = context.session.sessionLogURL,
            url.deletingLastPathComponent().standardizedFileURL == paths.logs.standardizedFileURL,
            LaunchLogFiles.parseName(url.lastPathComponent)?.game == context.session.game else { return }
        let log = SessionLifecycleLog(recovering: url, ticker: ClockSessionLogTicker(clock: clock))
        context.lifecycleLog = log
        sessionLogWriter.post(.cap(log), bytes: 0)
    }

    private func startQualificationMonitor(_ context: Context) async {
        guard context.qualificationTask == nil, !context.hasEnded,
            (context.session.confirmedRunningSeconds ?? 0) < 120 else { return }
        let session = context.session
        let sampleClock = clock
        context.qualificationTask = Task { [weak self] in
            while !Task.isCancelled {
                do { try await sampleClock.sleep(for: .seconds(5)) } catch { return }
                guard let self else { return }
                guard await self.sampleQualification(game: session.game, sessionID: session.sessionID) else { return }
            }
        }
    }

    private func sampleQualification(game: String, sessionID: UUID) async -> Bool {
        guard let context = contexts[game], context.session.sessionID == sessionID, !context.hasEnded,
            context.session.state == .running, (context.session.confirmedRunningSeconds ?? 0) < 120,
            let executable = Self.executable(context.session) else { return false }
        let session = context.session, inspector = inspector, root = paths.runtimes
        let name = executable.replacingOccurrences(of: "\\", with: "/").split(separator: "/").last.map { $0.lowercased() } ?? ""
        do {
            let games = try await BlockingIO.run {
                try inspector.processes(environmentContains: "WINEPREFIX", value: session.prefix.path,
                    scope: session.inspectionScope(runtimesRoot: root)).filter { SessionWatcher.isGame($0, name: name) }.map(\.identity)
            }
            guard contexts[game] === context, !context.hasEnded, !Task.isCancelled else { return false }
            guard !games.isEmpty else { context.runningTimer = nil; context.lastConfirmedElapsed = .zero; return false }
            try await observed(game: game, processes: games)
            return true
        } catch {
            context.runningTimer = nil; context.lastConfirmedElapsed = .zero
            return false
        }
    }


    private func startFpsInjector(_ context: Context) async throws {
        guard let command = context.fpsInjector, !context.fpsAttempted, !context.hasEnded else { return }
        context.fpsAttempted = true
        let spawner = spawner, output = context.log?.processOutput ?? .discard
        let identity: ProcessIdentity
        do {
            identity = try await BlockingIO.run {
                let fs = try ContainedFileSystem(root: command.currentDirectory).pinRoot()
                for path in [GenshinFps.injectorPath, GenshinFps.stubPath] {
                    guard try fs.itemType(at: path) == .regularFile else { throw LauncherError.io("FPS helper files unavailable") }
                }
                return try spawner.spawn(command.executable, arguments: command.arguments, environment: command.environment,
                    currentDirectory: command.currentDirectory, output: output)
            }
        } catch { fpsUnavailable(context, reason: "startupFailed"); return }
        let child = OwnedSessionChild(identity: identity, read: fpsInjectorStatus)
        context.fpsChild = child
        context.session.processes = Array(Set(context.session.processes + [identity])).sorted { $0.pid < $1.pid }
        context.session.processGroupIDs = (context.session.processGroupIDs ?? []).union([identity.pid])
        // The child is irrevocably ours even if this journal write fails.
        // Retain its reaper and let the normal watch/recovery retry own durability.
        do { try await persist(context.session) }
        catch { context.fpsWorker = Task { await self.watchFpsInjector(context, child: child) }; throw error }
        context.fpsWorker = Task { await self.watchFpsInjector(context, child: child) }
        event("FPS injector started", game: context.session.game)
    }

    private func fpsChildHasEnded(game: String) async throws -> Bool {
        guard let child = contexts[game]?.fpsChild else { return true }
        if case .exited = try await child.poll() { return true }
        return false
    }

    private func watchFpsInjector(_ context: Context, child: OwnedSessionChild) async {
        var reportedUncertainty = false
        while !Task.isCancelled && !context.hasEnded {
            do {
                if case .exited(let code) = try await child.poll() {
                    if code != 0 {
                        let inspector = inspector, session = context.session
                        let scope = session.inspectionScope(runtimesRoot: paths.runtimes)
                        let name = Self.executable(session)?.lowercased() ?? ""
                        let liveGame = try await BlockingIO.run {
                            try inspector.processes(environmentContains: "WINEPREFIX", value: session.prefix.path, scope: scope)
                                .contains { SessionWatcher.isGame($0, name: name) }
                        }
                        if liveGame, !context.hasEnded, contexts[session.game] === context {
                            fpsUnavailable(context, reason: code == nil ? "exitStatusUnavailable" : "injectorExit", code: code)
                        }
                    }
                    return
                }
            } catch {
                guard !Task.isCancelled && !context.hasEnded else { return }
                if !reportedUncertainty {
                    event("FPS injector observation deferred", game: context.session.game, metadata: ["reason": "inspectionUnavailable"])
                    reportedUncertainty = true
                }
            }
            do { try await clock.sleep(for: .seconds(1)) } catch { return }
        }
    }

    private func fpsUnavailable(_ context: Context, reason: String, code: Int32? = nil) {
        guard !context.hasEnded else { return }
        context.continuation?.yield(.note(.fpsUnlockUnavailable))
        var fields = ["reason": reason]
        if let code { fields["exitCode"] = String(code) }
        event("FPS unlock unavailable", game: context.session.game, level: .warning, metadata: fields)
        note(context, "FPS unlock unavailable: " + reason + (code.map { " exitCode=\($0)" } ?? ""))
    }

    private func restore(_ context: Context) async -> RestoreOutcome {
        // Covers a session that ended while MacGacha was closed. A server that
        // cannot be confirmed stopped keeps the journal and recovery ownership.
        if context.hasEnded, case .uncertain(let reason) = await stopPrivateServer(context) {
            await pending(context, reason: reason)
            return .pending(reason: reason)
        }
        if context.finalization == nil, context.session.privateServer?.patchFile != nil {
            do { try await requirePrivateServerPrefix(context.session) }
            catch {
                let reason = "Private server files in the game prefix could not be restored yet"
                await pending(context, reason: reason)
                return .pending(reason: reason)
            }
        }
        do { try await verifiedEnd(context) }
        catch {
            await pending(context, reason: "Launch recovery could not finish")
            return .pending(reason: "Launch recovery could not finish")
        }
        context.restoreEntryCount = max(context.restoreEntryCount, context.session.hides.count)
        note(context, "stage restore")
        context.continuation?.yield(.stage(.restore))
        let paths = paths, journalFileOps = journalFileOps, beforeJournalRead = beforeJournalRead, hideHooks = hideHooks, keepsFileIdentity = keepsFileIdentity
        let files = nativeProxyFiles, patchFiles = privateServerPatchFiles
        if context.finalization == nil {
            let original = context.session
            // After verified end and before the native files are removed.
            await harvestNativeDiagnostics(context)
            do {
                let (session, result) = try await BlockingIO.run { () -> (LaunchSession, Result<RestoreOutcome, any Error>) in
                    var snapshot = original
                    let journal = LaunchJournal(paths: paths, fileOps: journalFileOps, sessionOwned: true, beforeRead: beforeJournalRead)
                    // Native files first: until they are resolved, the journal,
                    // hidden game files and snapshot retention all stay owned.
                    if original.nativeProxy != nil {
                        var record = original.nativeProxy
                        let native = files.restore(prefix: original.prefix, sessionID: original.sessionID, record: &record) { next in
                            var candidate = snapshot
                            candidate.nativeProxy = next
                            try Self.writeNativeOwnership(candidate, journal: journal)
                            snapshot = candidate
                        }
                        snapshot.nativeProxy = record
                        if native != .clean {
                            let reason = if case .conflict = native {
                                "Mod files in the game prefix changed; launch recovery was retained"
                            } else { "Mod files in the game prefix could not be restored yet" }
                            snapshot.state = .recoveryPending
                            // Best effort: the durable record is already sufficient to retry.
                            try? Self.writeNativeOwnership(snapshot, journal: journal)
                            return (snapshot, .success(.pending(reason: reason)))
                        }
                    }
                    if original.privateServer?.patchFile != nil {
                        var record = original.privateServer?.patchFile
                        let patch = patchFiles.restore(prefix: original.prefix, sessionID: original.sessionID, record: &record) { next in
                            var candidate = snapshot
                            candidate.privateServer?.patchFile = next
                            try Self.writePrivateServerOwnership(candidate, journal: journal)
                            snapshot = candidate
                        }
                        snapshot.privateServer?.patchFile = record
                        if patch != .clean {
                            let reason = if case .conflict = patch {
                                "Private server files in the game prefix changed; launch recovery was retained"
                            } else { "Private server files in the game prefix could not be restored yet" }
                            snapshot.state = .recoveryPending
                            // Best effort: the durable record is already sufficient to retry.
                            try? Self.writePrivateServerOwnership(snapshot, journal: journal)
                            return (snapshot, .success(.pending(reason: reason)))
                        }
                    }
                    let outcome = Result { try HiddenFiles(hooks: hideHooks, keepsFileIdentity: keepsFileIdentity).restore(session: &snapshot, journal: journal, retainResolvedJournal: true) }
                    return (snapshot, outcome)
                }
                context.session = session
                let outcome = try result.get()
                if Self.resolved(outcome, session: session) {
                    context.finalization = (session, outcome)
                } else {
                    if session.nativeProxy != nil { note(context, "native proxy retained for recovery") }
                    if session.privateServer?.patchFile != nil { note(context, "private server patch retained for recovery") }
                    restored(context, outcome: outcome)
                    context.continuation?.yield(.restored(outcome))
                    // Recovery can produce more lifecycle lines on a later retry.
                    if let log = context.lifecycleLog { sessionLogWriter.post(.cap(log), bytes: 0) }
                    return outcome
                }
            } catch {
                let outcome = RestoreOutcome.pending(reason: "Launch recovery could not finish")
                restored(context, outcome: outcome)
                await pending(context, reason: "Launch recovery could not finish")
                return outcome
            }
        }
        guard let (session, outcome) = context.finalization else { preconditionFailure("Missing restore finalization") }
        do {
            try await recordPlayTime(session)
            try await BlockingIO.run {
                if case .conflict(let movedTo) = outcome {
                    try RecoveryNoticeStore(paths: paths).record(RecoveryNotice(id: session.sessionID, game: session.game,
                        movedTo: movedTo, recoveryRoot: session.recoveryLocation?.root))
                }
                // Publish notification first. Deletion always syncs the parent,
                // including a retry after unlink succeeded but its fsync failed.
                hideHooks.reach(.beforeJournalDelete)
                try LaunchJournal(paths: paths, fileOps: journalFileOps, sessionOwned: true, beforeRead: beforeJournalRead).delete(game: session.game)
                hideHooks.reach(.afterJournalDelete)
            }
        } catch {
            // Do not persist pending over a resolved journal, or discard our
            // completed snapshot when the journal has already been unlinked.
            context.session.state = .recoveryPending
            let outcome = RestoreOutcome.pending(reason: "Launch recovery could not finish")
            restored(context, outcome: outcome)
            context.continuation?.yield(.restored(outcome))
            return outcome
        }
        context.session = session
        context.finalization = nil
        restored(context, outcome: outcome)
        context.continuation?.yield(.restored(outcome))
        if let log = context.lifecycleLog { sessionLogWriter.post(.finish(log), bytes: 0) }
        if Self.resolved(outcome, session: session) {
            contexts[session.game] = nil
            if reservedGame == session.game && supervision[session.game] == nil { reservedGame = nil }
        }
        return outcome
    }

    /// Copies the loader's fixed runtime logs into the launcher log directory
    /// before `NativeProxyFiles.restore` removes them. Best effort: nothing here
    /// throws, and no outcome changes whether the native files are restored.
    private func harvestNativeDiagnostics(_ context: Context) async {
        guard !context.nativeDiagnosticsHarvested, let record = context.session.nativeProxy else { return }
        let game = context.session.game
        guard let lifecycleLog = context.lifecycleLog, lifecycleLog.url.pathExtension == "log",
            lifecycleLog.url.deletingLastPathComponent().standardizedFileURL == paths.logs.standardizedFileURL else {
            // Session logs are off (or unrecoverable): there is no trusted destination.
            context.nativeDiagnosticsHarvested = true
            event("Native diagnostics not exported", game: game, metadata: ["reason": "noSessionLog"])
            return
        }
        let stem = lifecycleLog.url.deletingPathExtension().lastPathComponent
        let session = context.session, logs = paths.logs, harvester = nativeLogHarvester
        guard let items = try? await BlockingIO.run({
            harvester.harvest(record: record, prefix: session.prefix.standardizedFileURL, sessionID: session.sessionID,
                stem: stem, logs: logs)
        }) else { return }
        context.nativeDiagnosticsHarvested = true
        for item in items {
            let label = "native diagnostics: \(item.name)"
            switch item.status {
            case .exported(let bytes):
                note(context, "\(label) exported as \(item.destination ?? "?") bytes=\(bytes)")
                event("Native diagnostics exported", game: game, metadata: ["file": item.name, "bytes": String(bytes)])
            case .missing:
                note(context, "\(label) not present")
            case .tooLarge(let bytes):
                note(context, "\(label) not exported: larger than \(NativeProxyLogHarvester.maximumBytes) bytes (\(bytes))")
                event("Native diagnostics not exported", game: game, level: .warning, metadata: ["file": item.name, "reason": "tooLarge"])
            case .unsafe:
                note(context, "\(label) not exported: not a regular single-link file")
                event("Native diagnostics not exported", game: game, level: .warning, metadata: ["file": item.name, "reason": "unsafe"])
            case .failed:
                note(context, "\(label) not exported: copy failed")
                event("Native diagnostics not exported", game: game, level: .warning, metadata: ["file": item.name, "reason": "ioError"])
            }
        }
    }

    private func event(_ message: String, game: String, level: EventLog.Level = .info, metadata: [String: String] = [:]) {
        var metadata = metadata
        metadata["game"] = Recipes.recipe(for: game) == nil ? "unknown" : game
        eventLog.post(level, "launch", message, metadata: metadata)
    }

    private func verifiedEnd(_ context: Context) async throws {
        guard context.hasEnded else { return }
        if let qualification = context.qualificationTask {
            qualification.cancel(); await qualification.value; context.qualificationTask = nil
        }
        // No new update can start once the session has ended; wait for one
        // already publishing into this snapshot before harvesting it.
        if context.session.endLogged != true, let apply = liveApplies[context.session.game] {
            _ = await apply.result
        }
        // Checkpoint play time before the mod finish: a finish that keeps failing
        // during recovery must not push the recorded end time later.
        if context.session.verifiedEndedAt == nil {
            await checkpointPlayTimeEnd(context)
            try await persist(context.session)
        }
        // Harvest before the end is durable: a failed finish leaves endLogged
        // unset so the next supervision or recovery attempt retries it.
        if context.session.endLogged != true, let injection = context.session.injection {
            try await injectionPreparation?.finish(configuration: injection)
        }
        let normal = ["normal", "while MacGacha was closed"].contains(context.endOutcome) && context.deferredFailure == nil
        // An experimental private server session is never official evidence: it
        // neither authorizes runtime cleanup nor replaces the launch baseline.
        // It stays the last launch, so its freeze can be reported.
        let official = context.session.privateServer == nil
        var frozen = true
        do {
            let paths = paths, session = context.session, log = eventLog
            frozen = try await BlockingIO.run { try LaunchHistoryStore(paths: paths, log: log).recordAndCheckFreeze(session, normal: normal && official) }
        } catch { event("Launch history recording unavailable", game: context.session.game, level: .warning) }
        if official, !frozen, context.session.qualifiesSuccessfulLaunch(normal: normal) {
            let paths = paths, session = context.session
            do {
                try await BlockingIO.run {
                    try RuntimeAutomaticUpdateStore(paths: paths).recordVerifiedSession(bundleID: session.bundleID,
                        componentIDs: session.componentIDs, confirmedRunningSeconds: session.confirmedRunningSeconds ?? 0, sessionID: session.sessionID)
                    // The user may have reported a freeze since the check above.
                    if try LaunchHistoryStore(paths: paths).isFrozen(game: session.game, sessionID: session.sessionID) {
                        try RuntimeAutomaticUpdateStore(paths: paths).revokeQualification(sessionID: session.sessionID)
                    }
                }
            } catch {
                // Cleanup proof is optional. Failure keeps the previous runtime,
                // never the user's game files or launch recovery ownership.
                event("Automatic cleanup proof unavailable", game: session.game, level: .warning)
            }
        }
        // This checkpoint remains in the journal until accounting and file recovery
        // both finish. A crash cannot replace the interval with a later detection.
        do { try await recordPlayTime(context.session) }
        catch { event("Play time recording deferred", game: context.session.game, level: .warning) }
        if context.session.endLogged == true {
            enableRecoveredLog(context)
            return
        }
        var snapshot = context.session
        snapshot.endLogged = true
        snapshot.startupPending = false
        // Durable before enqueue: a crash may lose a best-effort line, but must
        // never produce another end notification on the next recovery attempt.
        try await persist(snapshot)
        context.session.endLogged = true
        enableRecoveredLog(context)
        let outcome = context.endOutcome
        note(context, outcome == "while MacGacha was closed"
            ? "Session ended while MacGacha was closed" : "session ended: \(outcome)")
        let seconds = PlayTimeStore.creditedSeconds(runningSince: context.session.runningSince,
            endedAt: context.session.verifiedEndedAt ?? now(), recovered: context.session.playTimeEndRecovered ?? true,
            supervisedSeconds: context.session.supervisedPlaySeconds) ?? 0
        event("Session ended", game: context.session.game, metadata: ["outcome": outcome,
            "playID": PlayTimeStore.playID(for: context.session.sessionID), "playSeconds": String(seconds)])
    }

    private func recordPlayTime(_ session: LaunchSession) async throws {
        guard let end = session.verifiedEndedAt, session.runningSince != nil else { return }
        let paths = paths
        try await BlockingIO.run {
            try PlayTimeStore(paths: paths).record(sessionID: session.sessionID, game: session.game,
                runningSince: session.runningSince, endedAt: end, recovered: session.playTimeEndRecovered ?? true,
                supervisedSeconds: session.supervisedPlaySeconds)
        }
    }

    private func restored(_ context: Context, outcome: RestoreOutcome) {
        let name: String, conflicts: Int
        switch outcome {
        case .clean: name = "clean"; conflicts = 0
        case .pending: name = "pending"; conflicts = 0
        case .conflict(let movedTo): name = "conflict"; conflicts = movedTo.count
        }
        let remaining = context.session.hides.count
        let resolved = max(0, context.restoreEntryCount - remaining)
        note(context, "restore outcome: \(name) resolved=\(resolved) pending=\(remaining) conflicts=\(conflicts)")
        event("Restore outcome", game: context.session.game, metadata: ["outcome": name,
            "resolved": String(resolved), "pending": String(remaining), "conflicts": String(conflicts)])
    }

    private func note(_ context: Context, _ line: String) {
        guard let log = context.lifecycleLog else { return }
        sessionLogWriter.post(.line(log, line), bytes: line.utf8.count)
    }
    private func pending(_ context: Context, reason: String) async {
        // Never replace durable hide ownership with an older caller snapshot.
        // If reading fails, retain the journal byte-for-byte and only update our
        // in-memory status; the next supervision/guard attempt reads it again.
        do {
            if var persisted = try await read(game: context.session.game), persisted.sessionID == context.session.sessionID {
                // Spawned children stay ours even when their first journal write failed.
                for owned in [context.ownedWrapper, context.fpsChild?.identity].compactMap({ $0 }) {
                    if !persisted.processes.contains(owned) { persisted.processes.append(owned) }
                    persisted.processGroupIDs = (persisted.processGroupIDs ?? []).union([owned.pid])
                }
                // Durable hide ownership wins, but a failed first checkpoint must
                // not discard the running/end observations already made here.
                if persisted.sessionLogEvidenceCaptured != true, context.session.sessionLogEvidenceCaptured == true {
                    persisted.sessionLogEvidenceCaptured = true
                    persisted.sessionLogEvidenceAt = context.session.sessionLogEvidenceAt
                }
                persisted.runningSince = persisted.runningSince ?? context.session.runningSince
                persisted.runningMonotonicSeconds = persisted.runningMonotonicSeconds ?? context.session.runningMonotonicSeconds
                if let last = context.session.lastLifeAt {
                    persisted.lastLifeAt = last
                    persisted.lastLifeMonotonicSeconds = context.session.lastLifeMonotonicSeconds
                }
                if persisted.verifiedEndedAt == nil {
                    persisted.verifiedEndedAt = context.session.verifiedEndedAt
                    persisted.playTimeEndRecovered = context.session.playTimeEndRecovered
                    persisted.supervisedPlaySeconds = context.session.supervisedPlaySeconds
                }
                persisted.state = .recoveryPending
                persisted.startupPending = !context.hasEnded && context.watchPhase == .spawning
                // persist keeps the durable native record; memory keeps the newest.
                persisted.nativeProxy = context.session.nativeProxy
                persisted.privateServer = context.session.privateServer
                try await persist(persisted)
                context.session = persisted
            }
        } catch {}
        context.session.state = .recoveryPending
        context.continuation?.yield(.restored(.pending(reason: reason)))
    }
    private func stopProxy(_ context: Context) async { await context.proxy?.stop(); context.proxy = nil }
    private func persist(_ session: LaunchSession) async throws {
        let paths = paths, journalFileOps = journalFileOps, beforeJournalRead = beforeJournalRead
        try await BlockingIO.run {
            let journal = LaunchJournal(paths: paths, fileOps: journalFileOps, sessionOwned: true, beforeRead: beforeJournalRead)
            var session = session
            if let prior = try journal.read(game: session.game), prior.sessionID == session.sessionID {
                guard prior.hides.allSatisfy({ durable in session.hides.contains { $0.path == durable.path } }) else {
                    throw LauncherError.io("Refusing to replace newer launch recovery ownership")
                }
                // Native ownership changes only through its transaction steps. A
                // stale or racing snapshot can neither resurrect nor drop it.
                session.nativeProxy = prior.nativeProxy
                // The patch record follows the same rule; the server identity may change.
                if let durable = prior.privateServer {
                    var record = session.privateServer ?? durable
                    record.patchFile = durable.patchFile
                    session.privateServer = record
                } else { session.privateServer?.patchFile = nil }
            }
            try journal.write(session)
        }
    }
    private func read(game: String) async throws -> LaunchSession? {
        try await beforeRecoveryRead()
        let paths = paths, journalFileOps = journalFileOps, beforeJournalRead = beforeJournalRead
        return try await BlockingIO.run { try LaunchJournal(paths: paths, fileOps: journalFileOps, beforeRead: beforeJournalRead).read(game: game) }
    }
    private func report(_ error: any Error, stage: LaunchStage, context: Context, unverified: Bool, cause: LaunchFailureCause? = nil, diagnosis: LaunchDiagnosis? = nil) async {
        let diagnosis = if let diagnosis { diagnosis } else {
            await diagnose(game: context.session.game, gameBuild: context.session.configuration?.gameBuild ?? "unknown",
                gameBuildID: context.session.configuration?.gameBuildID, reason: cause?.diagnosisReason ?? .classify(error), attempted: context.session.configuration,
                allowRetry: context.session.historyRetry != true && context.session.privateServer == nil,
                moddedAttempt: context.session.injection != nil)
        }
        if stage == .watch {
            var metadata = Self.failureMetadata(error, stage: stage)
            metadata["cause"] = cause?.rawValue
            event("Launch failed", game: context.session.game, level: .error, metadata: metadata)
        }
        context.continuation?.yield(.stage(.report))
        context.continuation?.yield(.failed(Self.failure(error, stage: stage, log: context.lifecycleLog?.url,
            unverified: unverified, cause: cause, diagnosis: diagnosis, hostsFileRedirects: context.hostsFileRedirects,
            sessionID: context.session.sessionID)))
        context.continuation?.finish(); context.continuation = nil
    }
    /// Preflight redirects can explain a startup network failure once the driver log confirms it.
    private func endCause(_ context: Context) async -> LaunchFailureCause? {
        let session = context.session
        let found = (try? await BlockingIO.run {
            AntiCheatDriverError.occurred(installRoot: session.installRoot, identity: session.installIdentity, since: session.createdAt)
        }) ?? false
        guard found else { return nil }
        note(context, "anti-cheat driver failed at startup")
        guard let game = GameDefinition.find(session.game),
              context.hostsFileRedirects?.hasMatch(for: game.family) == true else { return .antiCheatOffline }
        return .hostsFileRedirect
    }
    private static func failureMetadata(_ error: any Error, stage: LaunchStage) -> [String: String] {
        let failure = error as? LauncherError ?? (error is CancellationError ? .cancelled : .io(""))
        var fields = ["stage": stage.rawValue, "case": failure.logCase]
        fields["reason"] = failure.logReason
        return fields
    }
    private func noteFailure(_ error: any Error, stage: LaunchStage, context: Context) {
        let fields = Self.failureMetadata(error, stage: stage)
        note(context, "failed \(stage.rawValue) case=\(fields["case", default: "io"])" + (fields["reason"].map { " reason=\($0)" } ?? ""))
    }
    private static func failure(_ error: any Error, stage: LaunchStage, log: URL?, unverified: Bool, cause: LaunchFailureCause? = nil, diagnosis: LaunchDiagnosis? = nil,
        hostsFileRedirects: HostsFileRedirects? = nil, sessionID: UUID? = nil) -> LaunchFailure {
        LaunchFailure(stage: stage, message: String(localized: "Launch failed during \(stage.rawValue)."), logURL: log,
            unverifiedBuild: unverified, cause: cause, diagnosis: diagnosis, hostsFileRedirects: hostsFileRedirects, sessionID: sessionID)
    }
    private static func name(_ game: String) -> String {
        guard let definition = GameDefinition.find(game) else { return "A game" }
        return switch definition.family {
        case .honkaiImpact:
            definition.region == .global
                ? String(localized: "Honkai Impact 3rd", comment: "Official name of the Honkai Impact 3rd Global edition")
                : definition.gameApplicationName
        case .petitPlanet:
            definition.gameApplicationName
        case .genshin, .starrail, .zzz:
            definition.defaultInstallDirectoryName
        }
    }

    /// Startup recovery reads only durable snapshots. No proxy is recreated:
    /// surviving games keep the old, unavailable proxy endpoint (Option A).
    public func reattachAll() async -> [String: LaunchSession] {
        await reattachAll(recoveryGame: nil)
    }

    public func reattachStartup() async -> LaunchStartupResult {
        let sessions = await reattachAll()
        await sweepInjectionSessions()
        return LaunchStartupResult(sessions: sessions, unresolved: unresolvedStartup)
    }

    /// Reclaims injection snapshots left by crashes or earlier builds. Each game
    /// is swept only while this instance has no claim on it and its session lock
    /// is acquired, which excludes other MacGacha instances preparing, running or
    /// finishing a session. Every journal and live snapshot is retained.
    private func sweepInjectionSessions() async {
        guard let injectionPreparation, !recovering, guardRecoveries.isEmpty else { return }
        // Holding the recovery reservation across awaits keeps launch and
        // guarded recovery out while a sweep is in flight.
        recovering = true
        defer { recovering = false }
        let games = Recipes.games.filter { GameDefinition.find($0).map(LaunchInjection.mayInject) ?? false }
        for game in games {
            guard contexts[game] == nil, supervision[game] == nil, reservedGame != game,
                !unresolvedStartup.contains(game), !guardRecoveries.contains(game) else { continue }
            let paths = paths, journalFileOps = journalFileOps, beforeJournalRead = beforeJournalRead
            let owned: (lock: SessionLock, retained: [URL])?
            do {
                owned = try await BlockingIO.run { () throws -> (lock: SessionLock, retained: [URL])? in
                    let lock = try SessionLock.acquire(paths: paths, game: game)
                    let journal = LaunchJournal(paths: paths, fileOps: journalFileOps, beforeRead: beforeJournalRead)
                    var retained: [URL] = []
                    for other in games {
                        guard let session = try journal.read(game: other) else { continue }
                        // An unreattached journal for this game needs recovery
                        // first; never sweep beside it.
                        if other == game { return nil }
                        if let injection = session.injection { retained.append(injection.sessionDirectory) }
                    }
                    return (lock, retained)
                }
            } catch { continue }
            guard let owned else { continue }
            let live = contexts.values.compactMap { $0.session.injection?.sessionDirectory }
            var seen: Set<String> = []
            let retained = (owned.retained + live).filter { seen.insert($0.standardizedFileURL.path).inserted }
            await injectionPreparation.sweepSessions(gameID: game, retaining: retained)
            withExtendedLifetime(owned.lock) {}
        }
    }

    /// Explicit, user-requested publication of the current enabled mods into
    /// the running session's snapshot. There is no automatic watcher: the
    /// player asks for this and then reloads mods in game. The journal is
    /// authoritative for which snapshot is active.
    public func applyLiveInjectionUpdate(game: String) async throws {
        guard let injectionPreparation else { throw LauncherError.io("Live mod updates are unavailable") }
        guard liveApplies[game] == nil else { throw LauncherError.busy("A mod update is already being applied") }
        let context = try liveApplyContext(game: game)
        let task = Task<Void, any Error> {
            let persisted = try await self.read(game: game)
            // Reentrancy: the session may have ended or been replaced while
            // the journal was read.
            guard try self.liveApplyContext(game: game) === context, let persisted,
                persisted.sessionID == context.session.sessionID, persisted.state == .running,
                persisted.endLogged != true, let injection = persisted.injection,
                injection == context.session.injection else {
                throw LauncherError.busy("The game is not running with mods")
            }
            try await injectionPreparation.applyLive(configuration: injection)
        }
        liveApplies[game] = task
        defer { liveApplies[game] = nil }
        do {
            try await task.value
            note(context, "live mod update applied")
            event("Live mod update applied", game: game)
        } catch {
            event("Live mod update failed", game: game, level: .error,
                metadata: Self.failureMetadata(error, stage: .watch))
            throw error
        }
    }

    private func liveApplyContext(game: String) throws -> Context {
        guard !recovering, !guardRecoveries.contains(game), let context = contexts[game],
            supervision[game] != nil, !context.hasEnded, context.watchPhase == .running,
            context.session.state == .running, context.session.endLogged != true,
            context.finalization == nil, context.session.injection != nil else {
            throw LauncherError.busy("The game is not running with mods")
        }
        return context
    }

    private func reattachAll(recoveryGame: String?) async -> [String: LaunchSession] {
        guard !recovering else { return contexts.mapValues(\.session) }
        recovering = true
        defer { recovering = false }
        for game in Recipes.games where contexts[game] == nil && (!guardRecoveries.contains(game) || recoveryGame == game) {
            do {
                guard try await read(game: game) != nil else { unresolvedStartup.remove(game); continue }
                let paths = paths, journalFileOps = journalFileOps, beforeJournalRead = beforeJournalRead
                let owned = try await BlockingIO.run { () throws -> (LaunchSession, SessionLock, RuntimePin)? in
                    let lock = try SessionLock.acquire(paths: paths, game: game)
                    // Discovery precedes exclusion. Another launcher may have
                    // finalized or replaced that journal while we awaited it.
                    let journal = LaunchJournal(paths: paths, fileOps: journalFileOps, beforeRead: beforeJournalRead)
                    guard let current = try journal.read(game: game) else { return nil }
                    let pin = try RuntimePin.pin(paths: paths, componentIDs: current.componentIDs)
                    return (current, lock, pin)
                }
                guard let (snapshot, lock, pin) = owned else { unresolvedStartup.remove(game); continue }
                let context = Context(session: snapshot, lock: lock, pin: pin)
                contexts[game] = context
                unresolvedStartup.remove(game)
                // Capture once before capping every recovered log, including
                // helper-only and uncertain process states.
                do {
                    try await prepareRecoveredLog(context)
                    // Spawning without identities may precede a delayed Wine
                    // wrapper. Only startup's complete absence grace can end it.
                    let present = try await presence(snapshot)
                    if present.gameRunning {
                        await checkpointPlayTimeLife(context)
                        try await persist(context.session)
                        enableRecoveredLog(context)
                    }
                    let starting = snapshot.state == .spawning || snapshot.startupPending == true || present.alive
                    if starting {
                        guard let executable = Self.executable(snapshot) else {
                            await pending(context, reason: "The snapshot's executable could not be confirmed"); continue
                        }
                        let task = Task {
                            await self.watch(game: game, executable: executable)
                            self.finishedSupervision(game: game)
                        }
                        context.worker = task; supervision[game] = task
                    } else { context.hasEnded = true; _ = await restore(context) }
                } catch {
                    await pending(context, reason: "Process state could not be confirmed")
                    if let executable = Self.executable(snapshot) {
                        let task = Task {
                            await self.watch(game: game, executable: executable)
                            self.finishedSupervision(game: game)
                        }
                        context.worker = task; supervision[game] = task
                    }
                }
            } catch { unresolvedStartup.insert(game) }
        }
        return contexts.mapValues(\.session)
    }

    private func finishedSupervision(game: String) {
        supervision[game] = nil
        if contexts[game] == nil, reservedGame == game { reservedGame = nil }
    }

    private func alive(_ session: LaunchSession) async throws -> Bool {
        try await presence(session).alive
    }

    private func presence(_ session: LaunchSession) async throws -> (alive: Bool, gameRunning: Bool) {
        let inspector = inspector, scope = session.inspectionScope(runtimesRoot: paths.runtimes)
        let name = Self.executable(session).map(Self.executableLeaf)
        return try await BlockingIO.run {
            let processes = try inspector.processes(environmentContains: "WINEPREFIX", value: session.prefix.path, scope: scope)
            // A helper or reused recovery watcher does not prove a live game.
            // Only positive executable observations authorize an unbounded end.
            let gameRunning = name.map { name in processes.contains { SessionWatcher.isGame($0, name: name) } } ?? false
            let present = session.processes.contains(where: { inspector.isAlive($0) }) || !processes.isEmpty
            return (present, gameRunning)
        }
    }

    private static func resolved(_ outcome: RestoreOutcome, session: LaunchSession) -> Bool {
        guard session.hides.isEmpty, session.nativeProxy == nil, session.privateServer?.patchFile == nil else { return false }
        switch outcome {
        case .clean: return true
        case .conflict: return session.state == .recoveryConflict
        case .pending: return false
        }
    }

    private static func executable(_ session: LaunchSession) -> String? {
        if let path = session.gameExecutable { return path.components.last }
        // Compatibility with journals written before the additive field: only
        // the exact, still-known recipe revision may supply a fallback.
        guard let recipe = Recipes.recipe(for: session.game), recipe.recipeVersion == session.recipeVersion else { return nil }
        return recipe.executable.components.last
    }
    private static func executableLeaf(_ path: String) -> String {
        path.replacingOccurrences(of: "\\", with: "/").split(separator: "/").last.map(String.init)?.lowercased() ?? ""
    }

    /// Recovery has one owner per game. Retain the guard reservation across all
    /// awaits; a reattach may transfer ownership to a watcher, which wins.
    public func recoverIfNeeded(game: String) async throws {
        guard !recovering else { throw LauncherError.busy("Launch recovery is in progress") }
        guard guardRecoveries.insert(game).inserted else { throw LauncherError.busy("Launch recovery is in progress") }
        defer { guardRecoveries.remove(game) }
        try requireGuardOwnership(game: game)
        if contexts[game] == nil {
            let snapshot = try await read(game: game)
            try requireGuardOwnership(game: game)
            if snapshot != nil {
                _ = await reattachAll(recoveryGame: game)
                try requireGuardOwnership(game: game)
            }
        }
        guard let context = contexts[game] else {
            let snapshot = try await read(game: game)
            try requireGuardOwnership(game: game)
            guard contexts[game] == nil, snapshot == nil else { throw LauncherError.busy("Launch recovery is required") }
            unresolvedStartup.remove(game)
            return
        }
        guard context.session.state == .recoveryPending || context.session.state == .recoveryConflict else {
            throw LauncherError.busy("\(Self.name(game)) is running")
        }
        if context.finalization == nil {
            let stillAlive: Bool
            do { stillAlive = try await alive(context.session) }
            catch { throw LauncherError.busy("The session's process state cannot be confirmed") }
            try requireGuardOwnership(game: game, context: context)
            guard !stillAlive else { throw LauncherError.busy("\(Self.name(game)) is running") }
            context.hasEnded = true
        }
        let outcome = await restore(context)
        try requireGuardOwnership(game: game)
        guard contexts[game] == nil, Self.resolved(outcome, session: context.session) else { throw LauncherError.busy("Launch recovery is required") }
    }

    private func requireGuardOwnership(game: String, context: Context? = nil) throws {
        guard supervision[game] == nil else { throw LauncherError.busy("Launch supervision is in progress") }
        guard !(reservedGame == game && contexts[game] == nil) else { throw LauncherError.busy("Launch preparation is in progress") }
        if let context, contexts[game] !== context { throw LauncherError.busy("Launch recovery ownership changed") }
    }

}

public struct LaunchManagerOperationGuard: GameOperationGuard {
    private let manager: LaunchManager
    public init(manager: LaunchManager) { self.manager = manager }
    public func willOperate(on game: String) async throws { try await manager.recoverIfNeeded(game: game) }
}
