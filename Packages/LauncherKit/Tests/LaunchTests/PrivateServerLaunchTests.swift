// SPDX-License-Identifier: GPL-3.0-only
// MacGacha — https://github.com/deruta74/MacGacha — see LICENSE and NOTICE (additional term under GPL section 7(b)).
import Darwin
import Foundation
import Synchronization
import Testing
import LauncherCore
import GameLibrary
import DownloadEngine
import Sophon
@testable import RuntimeManager
import TestSupport
@testable import Launch

private let serverIdentity = ProcessIdentity(pid: 4242, startTime: 9)
private let gameIdentity = ProcessIdentity(pid: 12345, startTime: 100)
private let stockDLL = Data("wine builtin umpdc placeholder".utf8)
private let patchDLL = Data("private server patch bytes".utf8)
private let psRouting = SessionProxyRouting.starRailPrivateServer(targetHost: "127.0.0.1", targetPort: 21000)

private struct SentSignal: Equatable, Sendable { let pid: Int32; let signal: Int32 }

/// The fake native server and every boundary it can be observed at. No real
/// process is ever spawned or signalled.
private final class PSSpawner: ProcessSpawner, Sendable {
    struct Call: Sendable { let executable: URL; let environment: [String: String]; let directory: URL }
    private struct State {
        var server: [Call] = []
        var game: [Call] = []
        var order: [String] = []
        var exited = false
        var signals: [SentSignal] = []
        var gameFailure: LauncherError?
        var atGameSpawn: (@Sendable () throws -> Void)?
        var onSignal: (@Sendable () -> Void)?
        var statusReads = 0
    }
    private let state = Mutex(State())
    let serverFolder: URL
    init(serverFolder: URL) { self.serverFolder = serverFolder }

    var serverCalls: [Call] { state.withLock { $0.server } }
    var gameCalls: [Call] { state.withLock { $0.game } }
    var order: [String] { state.withLock { $0.order } }
    var signals: [SentSignal] { state.withLock { $0.signals } }
    func failGame() { state.withLock { $0.gameFailure = .processSpawnFailed(errno: 1) } }
    func atGameSpawn(_ action: @escaping @Sendable () throws -> Void) { state.withLock { $0.atGameSpawn = action } }
    func onSignal(_ action: @escaping @Sendable () -> Void) { state.withLock { $0.onSignal = action } }
    /// Every status read of the server leader, including liveness checks.
    var statusReads: Int { state.withLock { $0.statusReads } }
    func exitServer() { state.withLock { $0.exited = true } }

    func spawn(_ executable: URL, arguments: [String], environment: [String: String],
        currentDirectory: URL, output: ProcessOutput) throws -> ProcessIdentity {
        let call = Call(executable: executable, environment: environment, directory: currentDirectory)
        if currentDirectory.path == serverFolder.path {
            state.withLock { $0.server.append(call); $0.order.append("server"); $0.exited = false }
            return serverIdentity
        }
        let (failure, action) = state.withLock { state in
            state.game.append(call); state.order.append("game")
            return (state.gameFailure, state.atGameSpawn)
        }
        try action?()
        if let failure { throw failure }
        return gameIdentity
    }

    var status: @Sendable (ProcessIdentity) throws -> SessionChildStatus {
        { [self] _ in state.withLock { $0.statusReads += 1; return $0.exited ? .exited(0) : .running } }
    }
    var signal: @Sendable (Int32, Int32) -> Int32 {
        { [self] pid, number in
            let action = state.withLock { state in
                state.signals.append(SentSignal(pid: pid, signal: number))
                if number == SIGINT { state.exited = true }
                return state.onSignal
            }
            action?()
            return 0
        }
    }
}

private final class PSProbe: PrivateServerReadinessProbing, Sendable {
    private let count = Mutex(0)
    private let ready: @Sendable (Int) -> Bool
    /// By default the port is free before the spawn and the server answers after it.
    init(_ ready: @escaping @Sendable (Int) -> Bool = { $0 > 1 }) { self.ready = ready }
    var calls: Int { count.withLock { $0 } }
    func isReady(at url: URL) async -> Bool {
        ready(count.withLock { $0 += 1; return $0 })
    }
}

/// Records the journal's server state at every probe, read off the cooperative pool.
private final class JournalProbe: PrivateServerReadinessProbing, Sendable {
    let paths: AppPaths
    private let state = Mutex<[PrivateServerSessionRecord]>([])
    init(paths: AppPaths) { self.paths = paths }
    var seen: [PrivateServerSessionRecord] { state.withLock { $0 } }
    func isReady(at url: URL) async -> Bool {
        let paths = paths
        let record = try? await BlockingIO.run { try LaunchJournal(paths: paths).read(game: "starrail")?.privateServer }
        let count = state.withLock { state in
            if let record { state.append(record) }
            return state.count
        }
        // The port is free before the spawn (no journal yet) and answers on the first readiness poll.
        return count >= 2 || (record?.serverProcess != nil)
    }
}

private final class PSPreparation: LaunchPreparing, LaunchPrivateServerOverridePreparing, Sendable {
    struct Call: Equatable, Sendable { let prefix: String; let stem: String? }
    private let state = Mutex([Call]())
    private let transfers = Mutex([GameDataTransferRequest?]())
    var calls: [Call] { state.withLock { $0 } }
    /// The save data transfer each preparation was asked for.
    var gameData: [GameDataTransferRequest?] { transfers.withLock { $0 } }
    func ensure(prefix: URL, wineBinary: URL, request: PreparationRequest) async throws -> PreparationOutcome {
        transfers.withLock { $0.append(request.gameData) }
        return PreparationOutcome()
    }
    func reconcilePrivateServerOverrides(prefix: URL, wineBinary: URL, dllStem: String?) async throws -> NativeProxyOverrideOutcome {
        state.withLock { $0.append(Call(prefix: prefix.lastPathComponent, stem: dllStem)) }
        return NativeProxyOverrideOutcome(action: dllStem == nil ? .unchanged : .applied, residualKeys: [])
    }
}

private final class PSPrefixProvider: LaunchPrefixProviding, Sendable {
    let root: URL
    private let state = Mutex([String]())
    init(root: URL) { self.root = root }
    var games: [String] { state.withLock { $0 } }
    func url(_ game: String) -> URL { root.appendingPathComponent("\(game)-bundle-a") }
    func prefixURL(game: String, bundle: InstalledRuntimeBundle) async throws -> URL {
        state.withLock { $0.append(game) }
        return url(game)
    }
    func createPrefix(game: String, bundle: InstalledRuntimeBundle) async throws -> URL {
        state.withLock { $0.append(game) }
        try FileManager.default.createDirectory(at: url(game).appendingPathComponent("drive_c/windows/system32"),
            withIntermediateDirectories: true)
        return url(game)
    }
}

private final class PSRoutes: Sendable {
    private let state = Mutex([SessionProxyRouting?]())
    var values: [SessionProxyRouting?] { state.withLock { $0 } }
    func append(_ routing: SessionProxyRouting?) { state.withLock { $0.append(routing) } }
}

/// Marked processes the descendant scan reports (each leaves on a signal to its
/// PID), and injected inspection failures.
private final class PSFlags: Sendable {
    let marked = Mutex<[ProcessIdentity]>([])
    let scanFailure = Mutex(false)
    let bootFailure = Mutex(false)
    /// Every scope the descendant scan was given.
    let scopes = Mutex<[ProcessInspectionScope]>([])
    /// An unreadable process runs from each of these folders: a scan whose scope
    /// names one cannot rule it out.
    let unreadableRoots = Mutex<[String]>([])
    func fail(_ kind: String, _ value: Bool) {
        if kind == "boot" { bootFailure.withLock { $0 = value } } else { scanFailure.withLock { $0 = value } }
    }
}

private final class PSFixture: Sendable {
    let base: ManagerFixture
    let serverFolder: URL
    let patchSource: URL
    let customGame: URL
    let spawner: PSSpawner
    let prefixes: PSPrefixProvider
    let preparation = PSPreparation()
    let routes = PSRoutes()

    static func make() async throws -> PSFixture {
        try await PSFixture(base: ManagerFixture.make(logsEnabled: false))
    }
    private init(base: ManagerFixture) async throws {
        self.base = base
        serverFolder = base.temp.url.appendingPathComponent("server")
        patchSource = base.temp.url.appendingPathComponent("download/umpdc.dll")
        customGame = base.temp.url.appendingPathComponent("custom-game")
        spawner = PSSpawner(serverFolder: serverFolder)
        prefixes = PSPrefixProvider(root: base.paths.prefixes)
        let fm = FileManager.default
        try fm.createDirectory(at: serverFolder, withIntermediateDirectories: true)
        let binary = serverFolder.appendingPathComponent("March7thHoney")
        try Data("server".utf8).write(to: binary)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: binary.path)
        try fm.createDirectory(at: patchSource.deletingLastPathComponent(), withIntermediateDirectories: true)
        try patchDLL.write(to: patchSource)
        let hidden = customGame.appendingPathComponent(base.hiddenPath.description)
        try fm.createDirectory(at: hidden.deletingLastPathComponent(), withIntermediateDirectories: true)
        try base.original.write(to: hidden)
        try Data("custom".utf8).write(to: customGame.appendingPathComponent("StarRail.exe"))
    }

    var psPrefix: URL { prefixes.url("ps-starrail") }
    var system32: URL { psPrefix.appendingPathComponent("drive_c/windows/system32") }
    var placedDLL: URL { system32.appendingPathComponent("umpdc.dll") }
    var officialHidden: URL { base.installRoot.appendingPathComponent(base.hiddenPath.description) }

    func installStockDLL() throws {
        try FileManager.default.createDirectory(at: system32, withIntermediateDirectories: true)
        try stockDLL.write(to: placedDLL)
    }

    func enable(server: Bool = false, patch: Bool = false, custom: Bool = false) async throws {
        let settings = PrivateServerSettings(enabled: true, riskAcknowledged: true,
            serverDirectoryPath: server ? serverFolder.path : nil, patchDLLPath: patch ? patchSource.path : nil,
            customGameDirectoryPath: custom ? customGame.path : nil)
        let paths = base.paths
        try await BlockingIO.run {
            let store = PrivateServerSettingsStore(paths: paths)
            try store.recordRiskAcknowledgment(for: "starrail")
            try store.save(settings, for: "starrail")
        }
    }

    let flags = PSFlags()

    func manager(probe: any PrivateServerReadinessProbing = PSProbe(), preparation override: (any LaunchPreparing)? = nil,
        dotnetSearchPaths: [URL]? = nil) -> LaunchManager {
        let clock = base.clock
        let flags = flags, spawner = spawner
        spawner.onSignal { [weak spawner] in
            guard let last = spawner?.signals.last, last.pid > 0 else { return }
            flags.marked.withLock { $0.removeAll { $0.pid == last.pid } }
        }
        return LaunchManager(paths: base.paths, runtimes: base.runtime, prefixes: prefixes,
            preparation: override ?? preparation, spawner: spawner, inspector: base.inspector, runner: base.runner,
            clock: clock, proxyFactory: { [proxy = base.proxy] _, log in proxy.start(log: log); return proxy },
            journalFileOps: base.journalOps,
            sessionProvenance: {
                if flags.bootFailure.withLock({ $0 }) { throw LauncherError.io("injected boot provenance failure") }
                return (ManagerFixture.bootSessionUUID, ManagerFixture.sessionStartTime)
            },
            playTimeInstant: {
                let value = clock.now.offset.components
                return (ManagerFixture.bootSessionUUID, Double(value.seconds) + Double(value.attoseconds) / 1e18)
            },
            routedProxyFactory: { [proxy = base.proxy, routes] _, routing, log in
                routes.append(routing); proxy.start(log: log); return proxy
            },
            privateServerProbe: probe, privateServerStatus: spawner.status, privateServerSignal: spawner.signal,
            // The fake server is alive (PID and start time) until it exits; other
            // processes answer through the inspector.
            privateServerIsAlive: { [inspector = base.inspector] identity in
                identity == serverIdentity ? (try? spawner.status(identity)) == .running : inspector.isAlive(identity)
            },
            privateServerDotnetSearchPaths: dotnetSearchPaths,
            privateServerDescendants: { _, scope in
                flags.scopes.withLock { $0.append(scope) }
                if flags.scanFailure.withLock({ $0 }) { throw LauncherError.io("injected scan failure") }
                let unreadable = flags.unreadableRoots.withLock { $0 }
                if scope.executableRoots.contains(where: { unreadable.contains($0.standardizedFileURL.path) }) {
                    throw ProcessInspectionError.incompleteScan
                }
                return flags.marked.withLock { $0 }
            })
    }

    /// A journal left by an earlier launcher run whose game is gone.
    func writeRecoveredSession(sameBoot: Bool = true, server: PrivateServerSessionRecord) async throws {
        try installStockDLL()
        let base = base, prefix = psPrefix.standardizedFileURL, source = patchSource
        try await BlockingIO.run {
            let sessionID = UUID()
            var record: PrivateServerPatchRecord?
            try PrivateServerPatchFiles().place(sourceDLL: source, prefix: prefix, sessionID: sessionID, record: &record) { _ in }
            var privateServer = server
            privateServer.patchFile = record
            var snapshot = LaunchSession(sessionID: sessionID, game: "starrail", installRoot: base.installRoot,
                installIdentity: try ContainedFileSystem(root: base.installRoot).rootIdentity(), prefix: prefix,
                bundleID: base.bundle.id.rawValue, runtimeDigest: base.bundle.digest, wineBinary: base.bundle.wineBinary,
                wineserver: base.bundle.wineBinary.deletingLastPathComponent().appendingPathComponent("wineserver"),
                componentIDs: base.runtime.selected.componentIDs, recipeVersion: 1, settings: .defaults(for: "starrail"),
                bootSessionUUID: sameBoot ? ManagerFixture.bootSessionUUID : UUID().uuidString,
                sessionStartTime: ManagerFixture.sessionStartTime, privateServer: privateServer)
            let journal = LaunchJournal(paths: base.paths)
            try journal.write(snapshot)
            try HiddenFiles().hide([base.hiddenPath], session: &snapshot, journal: journal)
            snapshot.state = .running; snapshot.processes = [gameIdentity]
            try journal.write(snapshot)
        }
        base.inspector.update { $0.processes = [] }
    }

    /// Ends the game. `stops` counts server stops so far: each one polls once on the clock.
    func end(sleeps: Int = 1, stops: Int? = nil) async {
        await base.clock.waitForSleep(sleeps, duration: .seconds(3))
        base.inspector.update { $0.processes = []; $0.alive = [] }
        base.clock.advance(by: .seconds(3))
        if let stops { await finishStop(stops) }
    }
    func finishStop(_ count: Int) async {
        await base.clock.waitForSleep(count, duration: .milliseconds(100))
        base.clock.advance(by: .milliseconds(100))
    }
    func showGame() {
        base.inspector.update { [gameProcess = base.gameProcess] in $0.processes = [gameProcess]; $0.alive = [gameProcess.identity] }
    }
}

private func failures(_ events: ManagerEvents) async -> [LaunchFailure] {
    await events.values.compactMap { if case .failed(let value) = $0 { value } else { nil } }
}

private func contents(_ url: URL) -> Data? { try? Data(contentsOf: url) }

@Suite(.timeLimit(.minutes(1))) struct PrivateServerLaunchTests {
    @Test func enabledLaunchIsIsolatedRoutedAndNeverBecomesOfficialHistory() async throws {
        let ps = try await PSFixture.make()
        try await ps.enable()
        let manager = ps.manager(), events = ManagerEvents()
        let consumer = await ps.base.consume(manager, events: events)
        await events.waitForRunning(); await manager.markReady(game: "starrail"); await events.waitForReady()
        await ps.base.clock.waitForSleep(1, duration: .seconds(3)); ps.base.clock.advance(by: .seconds(120))
        await ps.base.clock.waitForSleep(2, duration: .seconds(3))
        let journal = try #require(try await ps.base.journal())
        // The session would qualify as an official baseline if it were official.
        #expect(journal.reachedReady == true && (journal.confirmedRunningSeconds ?? 0) >= 120)
        #expect(journal.prefix.lastPathComponent == "ps-starrail-bundle-a")
        #expect(journal.privateServer == PrivateServerSessionRecord(dispatchURL: "http://127.0.0.1:21000"))
        #expect(journal.configuration?.modes == LaunchModes(mods: false, privateServer: true))
        #expect(ps.prefixes.games == ["ps-starrail", "ps-starrail"])
        #expect(ps.spawner.gameCalls.first?.environment["WINEPREFIX"] == ps.psPrefix.path)
        #expect(ps.routes.values == [psRouting])
        #expect(ps.preparation.calls == [.init(prefix: "ps-starrail-bundle-a", stem: nil)])
        #expect(ps.spawner.serverCalls.isEmpty)
        await ps.end(sleeps: 2); await consumer.value
        #expect(try await ps.base.journal() == nil)
        #expect(try await manager.successfulLaunches().isEmpty)
        // The player can still report a freeze in it, as a private server session.
        let recent = try #require(try await manager.launchHistory().recent["starrail"])
        #expect(recent.sessionID == journal.sessionID && recent.configuration.modes?.privateServer == true)
        try await ps.base.assertOriginalRestored()
    }

    /// Upstream copies save data between an edition's Wine prefixes. A private
    /// server prefix takes no part in it, whichever Wine profile is selected.
    @Test(arguments: [false, true], [LaunchProfileChoice.current, .shortcut(.second)])
    func privateServerPrefixNeverReceivesOfficialGameData(privateServer: Bool, profile: LaunchProfileChoice) async throws {
        let ps = try await PSFixture.make()
        if privateServer { try await ps.enable() }
        let manager = ps.manager(), events = ManagerEvents()
        let stream = await manager.launch(game: ps.base.game, installRoot: ps.base.installRoot, gameBuild: "4.6.0", profile: profile)
        let consumer = Task { for await event in stream { await events.append(event) } }
        await events.waitForRunning()
        let prefix = try #require(try await ps.base.journal()?.prefix.lastPathComponent)
        let official = profile == .current ? "starrail" : "starrail-profile2"
        #expect(prefix == (privateServer ? "ps-starrail-bundle-a" : "\(official)-bundle-a"))
        #expect(ps.preparation.gameData.count == 1)
        #expect(ps.preparation.gameData.map { $0?.gameID } == [privateServer ? nil : official])
        await ps.end(); await consumer.value
        #expect(try await ps.base.journal() == nil)
    }

    @Test func unacknowledgedRiskFailsClosedBeforeAnyWork() async throws {
        let ps = try await PSFixture.make()
        // The store refuses to write this; only a hand-edited file can hold it.
        let paths = ps.base.paths
        try await BlockingIO.run {
            let fs = try ContainedFileSystem(root: paths.root)
            try fs.createDirectoryDurably(at: SafeRelativePath("PrivateServers/starrail"))
            try fs.writeAtomically(Data(#"{"enabled":true}"#.utf8), to: SafeRelativePath("PrivateServers/starrail/settings.json"))
        }
        let events = ManagerEvents(), consumer = await ps.base.consume(ps.manager(), events: events)
        await consumer.value
        #expect(await failures(events).map(\.stage) == [.preflight])
        #expect(ps.prefixes.games.isEmpty && ps.spawner.gameCalls.isEmpty && ps.routes.values.isEmpty)
        #expect(try await ps.base.journal() == nil)
        // Play hands over the settings it read: the failure is a private server
        // one even though the launch never got as far as a configuration.
        let manager = ps.manager(), handed = ManagerEvents()
        for await event in await manager.launch(game: ps.base.game, installRoot: ps.base.installRoot, gameBuild: "4.6.0",
            privateServerSettings: PrivateServerSettings(enabled: true)) { await handed.append(event) }
        let failure = try #require(await failures(handed).first)
        #expect(failure.stage == .preflight && failure.diagnosis?.attempted == nil)
        #expect(failure.diagnosis?.modes?.privateServer == true)
    }

    @Test func serverStartsBeforeTheGameStaysUnsupervisedAndStopsWithSIGINT() async throws {
        let ps = try await PSFixture.make()
        try await ps.enable(server: true)
        let paths = ps.base.paths, journalAtSpawn = Mutex<LaunchSession?>(nil)
        ps.spawner.atGameSpawn {
            let value = try LaunchJournal(paths: paths).read(game: "starrail")
            journalAtSpawn.withLock { $0 = value }
        }
        let probe = PSProbe { $0 > 2 }, manager = ps.manager(probe: probe), events = ManagerEvents()
        let consumer = await ps.base.consume(manager, events: events)
        await ps.base.clock.waitForSleep(1, duration: .milliseconds(250))
        #expect(ps.spawner.order == ["server"])
        ps.base.clock.advance(by: .milliseconds(250))
        await events.waitForRunning()
        #expect(ps.spawner.order == ["server", "game"] && probe.calls == 3)
        #expect(ps.spawner.serverCalls.first?.executable.path == ps.serverFolder.appendingPathComponent("March7thHoney").path)
        let spawned = try #require(journalAtSpawn.withLock { $0 })
        #expect(spawned.privateServer?.serverProcess == serverIdentity)
        #expect(spawned.privateServer?.serverProcessGroupID == serverIdentity.pid)
        await ps.base.clock.waitForSleep(1, duration: .seconds(3))
        let running = try #require(try await ps.base.journal())
        #expect(!running.processes.contains(serverIdentity))
        #expect(running.processGroupIDs?.contains(serverIdentity.pid) == false)
        #expect(ps.spawner.signals.isEmpty)
        await ps.end(stops: 1); await consumer.value
        #expect(ps.spawner.signals == [.init(pid: -serverIdentity.pid, signal: SIGINT)])
        #expect(try await ps.base.journal() == nil)
    }

    @Test func failedGameSpawnStopsTheServer() async throws {
        let ps = try await PSFixture.make()
        try await ps.enable(server: true, patch: true)
        try ps.installStockDLL()
        ps.spawner.failGame()
        let events = ManagerEvents(), consumer = await ps.base.consume(ps.manager(), events: events)
        await ps.finishStop(1); await consumer.value
        #expect(await failures(events).map(\.stage) == [.spawn])
        #expect(ps.spawner.signals == [.init(pid: -serverIdentity.pid, signal: SIGINT)])
        #expect(contents(ps.placedDLL) == stockDLL)
        #expect(try await ps.base.journal() == nil)
        try await ps.base.assertOriginalRestored()
    }

    @Test func busyDispatchPortFailsWithoutSpawning() async throws {
        let ps = try await PSFixture.make()
        try await ps.enable(server: true)
        let events = ManagerEvents(), consumer = await ps.base.consume(ps.manager(probe: PSProbe { _ in true }), events: events)
        await consumer.value
        let failure = try #require(await failures(events).first)
        #expect(failure.diagnosis?.reason == .busy)
        #expect(ps.spawner.order.isEmpty && ps.spawner.signals.isEmpty)
        #expect(try await ps.base.journal() == nil)
        try await ps.base.assertOriginalRestored()
    }

    @Test func patchIsJournaledPlacedForTheGameAndRemovedAfterIt() async throws {
        let ps = try await PSFixture.make()
        try await ps.enable(patch: true)
        try ps.installStockDLL()
        let paths = ps.base.paths, placed = ps.placedDLL
        let seen = Mutex<(PrivateServerPatchRecord?, Data?)>((nil, nil))
        ps.spawner.atGameSpawn {
            let record = try LaunchJournal(paths: paths).read(game: "starrail")?.privateServer?.patchFile
            let bytes = contents(placed)
            seen.withLock { $0 = (record, bytes) }
        }
        let events = ManagerEvents(), consumer = await ps.base.consume(ps.manager(), events: events)
        await events.waitForRunning()
        let (record, bytes) = seen.withLock { $0 }
        #expect(record?.state == .placed && record?.dllStem == "umpdc" && bytes == patchDLL)
        #expect(ps.preparation.calls == [.init(prefix: "ps-starrail-bundle-a", stem: "umpdc")])
        #expect(!FileManager.default.fileExists(atPath: ps.base.prefix.appendingPathComponent("drive_c/windows/system32/umpdc.dll").path))
        await ps.base.clock.waitForSleep(1, duration: .seconds(3))
        // Later journal writes keep the patch ownership.
        #expect(try await ps.base.journal()?.privateServer?.patchFile == record)
        await ps.end(); await consumer.value
        #expect(contents(ps.placedDLL) == stockDLL)
        #expect(try FileManager.default.contentsOfDirectory(atPath: ps.system32.path) == ["umpdc.dll"])
        #expect(try await ps.base.journal() == nil)
    }

    @Test func tamperedPatchRetainsTheJournalUntilItCanBeRestored() async throws {
        let ps = try await PSFixture.make()
        try await ps.enable(patch: true)
        try ps.installStockDLL()
        let manager = ps.manager(), events = ManagerEvents(), consumer = await ps.base.consume(manager, events: events)
        await events.waitForRunning()
        try Data("changed by something else".utf8).write(to: ps.placedDLL)
        await ps.end(); await consumer.value
        await manager.waitForSupervision(game: "starrail")
        let pending = try #require(try await ps.base.journal())
        #expect(pending.state == .recoveryPending && pending.privateServer?.patchFile != nil && !pending.hides.isEmpty)
        try await ps.base.assertHidden()
        #expect(await events.values.contains { if case .restored(.pending) = $0 { true } else { false } })
        await #expect(throws: LauncherError.self) { try await manager.recoverIfNeeded(game: "starrail") }
        #expect(try await ps.base.journal()?.privateServer?.patchFile != nil)

        try FileManager.default.removeItem(at: ps.placedDLL)
        try await manager.recoverIfNeeded(game: "starrail")
        #expect(try await ps.base.journal() == nil)
        #expect(contents(ps.placedDLL) == stockDLL)
        try await ps.base.assertOriginalRestored()
    }

    @Test func patchFailsClosedWithoutOverridePreparation() async throws {
        let ps = try await PSFixture.make()
        try await ps.enable(patch: true)
        let events = ManagerEvents()
        let consumer = await ps.base.consume(ps.manager(preparation: ps.base.preparation), events: events)
        await consumer.value
        #expect(await failures(events).map(\.stage) == [.prepare])
        #expect(ps.spawner.gameCalls.isEmpty)
        #expect(try await ps.base.journal() == nil)
    }

    @Test func customGameFolderLaunchesWithoutTouchingTheOfficialInstall() async throws {
        let ps = try await PSFixture.make()
        try await ps.enable(custom: true)
        // A pinned official build does not describe the custom folder.
        let paths = ps.base.paths, installRoot = ps.base.installRoot
        let record = try await BlockingIO.run {
            GameRecord(installPath: installRoot, ownership: .created, executable: Recipes.recipe(for: "starrail")!.executable,
                installed: InstalledBuild(tag: "4.6.0", buildID: "official", categories: [], voices: []),
                installIdentity: try ContainedFileSystem(root: installRoot).rootIdentity())
        }
        try await GameRecordStore(directory: paths.games).save(record, for: "starrail")
        let manager = ps.manager(), events = ManagerEvents()
        let stream = await manager.launch(game: ps.base.game, installRoot: installRoot, gameBuild: "4.6.0", gameBuildID: "official")
        let consumer = Task { for await event in stream { await events.append(event) } }
        await events.waitForRunning()
        let journal = try #require(try await ps.base.journal())
        #expect(journal.installRoot.path == ps.customGame.path)
        #expect(journal.privateServer?.customInstallRoot?.path == ps.customGame.path)
        #expect(ps.spawner.gameCalls.first?.directory.path == ps.customGame.path)
        let customHidden = ps.customGame.appendingPathComponent(ps.base.hiddenPath.description)
        #expect(!FileManager.default.fileExists(atPath: customHidden.path))
        #expect(contents(ps.officialHidden) == ps.base.original)
        await ps.end(); await consumer.value
        #expect(contents(customHidden) == ps.base.original)
        #expect(contents(ps.officialHidden) == ps.base.original)
        #expect(try await ps.base.journal() == nil)
    }

    @Test func recoveryRetrySkipsPrivateServerMode() async throws {
        let ps = try await PSFixture.make()
        let manager = ps.manager(), events = ManagerEvents(), consumer = await ps.base.consume(manager, events: events)
        await events.waitForRunning(); await manager.markReady(game: "starrail"); await events.waitForReady()
        await ps.base.clock.waitForSleep(1, duration: .seconds(3)); ps.base.clock.advance(by: .seconds(120))
        await ps.base.clock.waitForSleep(2, duration: .seconds(3))
        await ps.end(sleeps: 2); await consumer.value
        let baseline = try #require(try await manager.successfulLaunches()["starrail"])

        try await ps.enable(server: true, patch: true, custom: true)
        let token = try #require(await manager.diagnose(game: "starrail", gameBuild: "4.6.0", reason: .runtime).retryID)
        ps.showGame()
        let retried = ManagerEvents()
        let stream = try await manager.retryLastSuccessful(game: ps.base.game, installRoot: ps.base.installRoot,
            gameBuild: "4.6.0", retryID: token)
        let retry = Task { for await event in stream { await retried.append(event) } }
        await retried.waitForRunning()
        let journal = try #require(try await ps.base.journal())
        #expect(journal.privateServer == nil && journal.installRoot == ps.base.installRoot)
        #expect(journal.prefix.lastPathComponent == "starrail-bundle-a")
        #expect(ps.prefixes.games == Array(repeating: "starrail", count: 4))
        #expect(ps.routes.values == [nil, nil])
        #expect(ps.spawner.serverCalls.isEmpty && ps.preparation.calls.isEmpty)
        #expect(baseline.sessionID != journal.sessionID)
        await ps.end(sleeps: 3); await retry.value
        #expect(try await ps.base.journal() == nil)
    }

    @Test(arguments: [true, false])
    func recoveredSessionSignalsOnlyASurvivingServerFromThisBoot(sameBoot: Bool) async throws {
        let ps = try await PSFixture.make()
        let base = ps.base
        try await ps.writeRecoveredSession(sameBoot: sameBoot, server: PrivateServerSessionRecord(
            dispatchURL: "http://127.0.0.1:21000", serverProcess: serverIdentity, serverProcessGroupID: serverIdentity.pid))
        // The game is gone; the server of the previous launcher run survives.
        base.inspector.update { $0.processes = []; $0.alive = [serverIdentity] }
        let manager = ps.manager()
        ps.spawner.onSignal { [inspector = base.inspector] in inspector.update { $0.alive = [] } }
        let startup = Task { await manager.reattachStartup() }
        if sameBoot { await ps.finishStop(1) }
        let result = await startup.value
        #expect(result.unresolved.isEmpty && result.sessions.isEmpty)
        #expect(ps.spawner.signals == (sameBoot ? [.init(pid: -serverIdentity.pid, signal: SIGINT)] : []))
        #expect(contents(ps.placedDLL) == stockDLL)
        #expect(try await base.journal() == nil)
        try await base.assertOriginalRestored()
    }

    @Test func crashBeforeTheServerIdentityWasRecordedIsRecoveredByItsMarker() async throws {
        let ps = try await PSFixture.make()
        let survivor = ProcessIdentity(pid: 5000, startTime: 3)
        try await ps.writeRecoveredSession(server: PrivateServerSessionRecord(dispatchURL: "http://127.0.0.1:21000",
            serverLaunchPending: true))
        ps.flags.marked.withLock { $0 = [survivor] }
        // Each target is confirmed live (PID and start time) right before its signal.
        ps.base.inspector.update { $0.alive = [survivor] }
        let manager = ps.manager()
        let startup = Task { await manager.reattachStartup() }
        await ps.finishStop(1)
        let result = await startup.value
        #expect(result.unresolved.isEmpty)
        // No group was recorded, so only the verified marked process is signalled.
        #expect(ps.spawner.signals == [.init(pid: survivor.pid, signal: SIGINT)])
        #expect(ps.flags.marked.withLock { $0 }.isEmpty)
        // Recovery scans with the session's boot, so a recorded group would count.
        #expect(ps.flags.scopes.withLock { $0 }.allSatisfy { $0.bootSessionUUID == ManagerFixture.bootSessionUUID })
        #expect(try await ps.base.journal() == nil)
        try await ps.base.assertOriginalRestored()
    }

    @Test(arguments: ["boot", "scan"])
    func uncertainServerStateKeepsRecoveryOwnership(failure: String) async throws {
        let ps = try await PSFixture.make()
        let base = ps.base
        try await ps.writeRecoveredSession(server: PrivateServerSessionRecord(dispatchURL: "http://127.0.0.1:21000",
            serverProcess: serverIdentity, serverProcessGroupID: serverIdentity.pid))
        base.inspector.update { $0.processes = []; $0.alive = [serverIdentity] }
        ps.flags.fail(failure, true)
        let manager = ps.manager()
        _ = await manager.reattachStartup()
        // A failed read is never taken for a reboot or an empty scan.
        let pending = try #require(try await base.journal())
        #expect(pending.state == .recoveryPending)
        #expect(pending.privateServer?.serverProcess == serverIdentity && pending.privateServer?.patchFile != nil)
        #expect(ps.spawner.signals.isEmpty)
        try await base.assertHidden()

        ps.flags.fail(failure, false)
        ps.spawner.onSignal { [inspector = base.inspector] in inspector.update { $0.alive = [] } }
        let retry = Task { try await manager.recoverIfNeeded(game: "starrail") }
        await ps.finishStop(1)
        try await retry.value
        #expect(ps.spawner.signals == [.init(pid: -serverIdentity.pid, signal: SIGINT)])
        #expect(try await base.journal() == nil)
        try await base.assertOriginalRestored()
    }

    @Test func journalIsKeptWhileAServerOrPatchMayRemain() async throws {
        let ps = try await PSFixture.make()
        try await ps.writeRecoveredSession(server: PrivateServerSessionRecord(dispatchURL: "http://127.0.0.1:21000",
            serverProcess: serverIdentity, serverProcessGroupID: serverIdentity.pid))
        let paths = ps.base.paths
        try await BlockingIO.run {
            let journal = LaunchJournal(paths: paths)
            var session = try #require(try journal.read(game: "starrail"))
            session.hides = []; session.state = .done
            try journal.write(session)
            #expect(throws: LauncherError.busy("Launch recovery is not resolved")) { try journal.delete(game: "starrail") }
            session.privateServer?.patchFile = nil
            try journal.write(session)
            #expect(throws: LauncherError.busy("Launch recovery is not resolved")) { try journal.delete(game: "starrail") }
            session.privateServer?.serverProcess = nil; session.privateServer?.serverProcessGroupID = nil
            session.privateServer?.serverLaunchPending = true
            try journal.write(session)
            #expect(throws: LauncherError.busy("Launch recovery is not resolved")) { try journal.delete(game: "starrail") }
            session.privateServer?.serverLaunchPending = nil
            try journal.write(session)
            try journal.delete(game: "starrail")
            #expect(try journal.read(game: "starrail") == nil)
        }
    }

    @Test func serverIdentityIsDurableBeforeTheFirstReadinessPoll() async throws {
        let ps = try await PSFixture.make()
        try await ps.enable(server: true)
        let probe = JournalProbe(paths: ps.base.paths)
        let manager = ps.manager(probe: probe), events = ManagerEvents()
        let consumer = await ps.base.consume(manager, events: events)
        await events.waitForRunning()
        let seen = probe.seen
        // Poll 1 checks the port before the spawn; poll 2 is the first readiness poll.
        #expect(seen.count == 2)
        #expect(seen.first?.serverProcess == nil)
        #expect(seen.last?.serverProcess == serverIdentity && seen.last?.serverLaunchPending == true)
        #expect(ps.spawner.serverCalls.first?.environment[PrivateServerSidecarResolver.sessionEnvironmentKey]
            == (try await ps.base.journal())?.sessionID.uuidString)
        await ps.base.clock.waitForSleep(1, duration: .seconds(3))
        let running = try #require(try await ps.base.journal())
        #expect(running.privateServer?.serverProcess == serverIdentity && running.privateServer?.serverLaunchPending == nil)
        await ps.end(stops: 1); await consumer.value
        #expect(try await ps.base.journal() == nil)
    }

    @Test func handEditedRiskAcknowledgmentFailsClosedBeforeAnyWork() async throws {
        let ps = try await PSFixture.make()
        let paths = ps.base.paths
        try await BlockingIO.run {
            let fs = try ContainedFileSystem(root: paths.root)
            try fs.createDirectoryDurably(at: SafeRelativePath("PrivateServers/starrail"))
            try fs.writeAtomically(Data(#"{"enabled":true,"riskAcknowledged":true,"dispatchURL":"http://127.0.0.1:21000"}"#.utf8),
                to: SafeRelativePath("PrivateServers/starrail/settings.json"))
        }
        let events = ManagerEvents(), consumer = await ps.base.consume(ps.manager(), events: events)
        await consumer.value
        #expect(await failures(events).map(\.stage) == [.preflight])
        #expect(ps.prefixes.games.isEmpty && ps.spawner.gameCalls.isEmpty && ps.spawner.serverCalls.isEmpty)
        #expect(ps.routes.values.isEmpty)
        #expect(try await ps.base.journal() == nil)
        try await ps.base.assertOriginalRestored()
    }

    @Test(arguments: [false, true])
    func customGameFolderInsideAnotherEditionIsRefused(subdirectory: Bool) async throws {
        let ps = try await PSFixture.make()
        let other = ps.base.temp.url.appendingPathComponent("StarRailCN")
        try FileManager.default.createDirectory(at: other.appendingPathComponent("Game"), withIntermediateDirectories: true)
        let record = try await BlockingIO.run {
            GameRecord(installPath: other, ownership: .created, executable: Recipes.recipe(for: "starrail-cn")!.executable,
                installed: InstalledBuild(tag: "4.6.0", buildID: "cn", categories: [], voices: []),
                installIdentity: try ContainedFileSystem(root: other).rootIdentity())
        }
        try await GameRecordStore(directory: ps.base.paths.games).save(record, for: "starrail-cn")
        let settings = PrivateServerSettings(enabled: true,
            customGameDirectoryPath: (subdirectory ? other.appendingPathComponent("Game") : other).path)
        let paths = ps.base.paths
        try await BlockingIO.run {
            let store = PrivateServerSettingsStore(paths: paths)
            try store.recordRiskAcknowledgment(for: "starrail")
            try store.save(settings, for: "starrail")
        }
        let events = ManagerEvents(), consumer = await ps.base.consume(ps.manager(), events: events)
        await consumer.value
        #expect(await failures(events).map(\.stage) == [.preflight])
        #expect(ps.prefixes.games.isEmpty && ps.spawner.gameCalls.isEmpty)
        #expect(try await ps.base.journal() == nil)
        try await ps.base.assertOriginalRestored()
    }

    @Test func officialLaunchIsUnchanged() async throws {
        let ps = try await PSFixture.make()
        let events = ManagerEvents(), consumer = await ps.base.consume(ps.manager(), events: events)
        await events.waitForRunning()
        let paths = ps.base.paths
        let bytes = try await BlockingIO.run {
            try ContainedFileSystem(root: paths.root)
                .readFile(at: SafeRelativePath("Games/starrail/launch-session.json"), maxBytes: 1 << 20)
        }
        #expect(!String(decoding: bytes, as: UTF8.self).contains("privateServer"))
        #expect(try await ps.base.journal()?.privateServer == nil)
        #expect(ps.prefixes.games == ["starrail", "starrail"])
        #expect(ps.routes.values == [nil])
        #expect(ps.preparation.calls.isEmpty && ps.spawner.serverCalls.isEmpty)
        await ps.end(); await consumer.value
        #expect(ps.spawner.signals.isEmpty)
    }

    @Test func journalRejectsPrivateServerStateForAnotherGame() async throws {
        let f = try await ManagerFixture.make(logsEnabled: false)
        var session = try await f.saveSnapshot(state: .running, processes: [])
        session.privateServer = PrivateServerSessionRecord(dispatchURL: "http://127.0.0.1:21000")
        // The official prefix can never carry private server state.
        #expect(throws: LauncherError.journalCorrupt("Invalid private server prefix")) { try session.validate() }
        let isolated = f.paths.prefixes.appendingPathComponent("ps-starrail-bundle-a")
        let valid = LaunchSession(sessionID: session.sessionID, game: "starrail", installRoot: session.installRoot,
            installIdentity: session.installIdentity, prefix: isolated, bundleID: session.bundleID,
            runtimeDigest: session.runtimeDigest, wineBinary: session.wineBinary, wineserver: session.wineserver,
            componentIDs: session.componentIDs, recipeVersion: session.recipeVersion, settings: session.settings,
            privateServer: session.privateServer)
        try valid.validate()
        let other = LaunchSession(sessionID: session.sessionID, game: "zzz", installRoot: session.installRoot,
            installIdentity: session.installIdentity, prefix: isolated, bundleID: session.bundleID,
            runtimeDigest: session.runtimeDigest, wineBinary: session.wineBinary, wineserver: session.wineserver,
            componentIDs: session.componentIDs, recipeVersion: session.recipeVersion, settings: session.settings,
            privateServer: session.privateServer)
        #expect(throws: LauncherError.journalCorrupt("Invalid private server game identity")) { try other.validate() }
    }

    @Test func serverEnvironmentPassesThroughDotnetRoot() async throws {
        let ps = try await PSFixture.make()
        let folder = ps.serverFolder
        let (set, empty) = try await BlockingIO.run {
            let resolver = PrivateServerSidecarResolver()
            return (try resolver.resolve(directory: folder, baseEnvironment: ["DOTNET_ROOT": "/opt/dotnet"]),
                try resolver.resolve(directory: folder, baseEnvironment: ["DOTNET_ROOT": ""]))
        }
        #expect(set.environment["DOTNET_ROOT"] == "/opt/dotnet")
        #expect(empty.environment["DOTNET_ROOT"] == nil)
    }

    @Test func serverScansCarryTheBootFolderGroupAndIdentity() async throws {
        let ps = try await PSFixture.make()
        try await ps.enable(server: true)
        let manager = ps.manager(), events = ManagerEvents()
        let consumer = await ps.base.consume(manager, events: events)
        await events.waitForRunning()
        await ps.base.clock.waitForSleep(1, duration: .seconds(3))
        let folder = ps.serverFolder.standardizedFileURL
        #expect(try await ps.base.journal()?.privateServer?.serverDirectory == folder)
        await ps.end(stops: 1); await consumer.value
        let scopes = ps.flags.scopes.withLock { $0 }
        // The shutdown scan: without the boot, the inspector would ignore the
        // group and an unreadable member could be taken for a foreign process.
        let stop = try #require(scopes.last)
        #expect(stop.bootSessionUUID == ManagerFixture.bootSessionUUID)
        #expect(stop.processGroupIDs == [serverIdentity.pid])
        #expect(stop.identities == [serverIdentity])
        #expect(stop.executableRoots.map(\.path).contains(folder.path))
        #expect(scopes.allSatisfy { $0.bootSessionUUID == ManagerFixture.bootSessionUUID
            && $0.executableRoots.map(\.path).contains(folder.path) })
        #expect(try await ps.base.journal() == nil)
    }

    @Test(arguments: [false, true])
    func customGameFolderIsNeverAVerifiedBuild(custom: Bool) async throws {
        let ps = try await PSFixture.make()
        try await ps.enable(custom: custom)
        ps.spawner.failGame()
        // 4.6.0 is a verified Star Rail build for the official installation.
        let events = ManagerEvents(), consumer = await ps.base.consume(ps.manager(), events: events, build: "4.6.0")
        await consumer.value
        let failure = try #require(await failures(events).first)
        #expect(failure.stage == .spawn)
        #expect(failure.unverifiedBuild == custom)
        #expect(try await ps.base.journal() == nil)
    }

    @Test(arguments: [false, true])
    func activeCustomGameFolderCannotBeClaimedByAnotherEdition(subdirectory: Bool) async throws {
        let ps = try await PSFixture.make()
        try await ps.enable(custom: true)
        let manager = ps.manager(), events = ManagerEvents()
        let consumer = await ps.base.consume(manager, events: events)
        await events.waitForRunning()
        #expect(try await ps.base.journal()?.installRoot.path == ps.customGame.path)
        let paths = ps.base.paths
        let target = subdirectory ? ps.customGame.appendingPathComponent("Nested") : ps.customGame
        if subdirectory { try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true) }
        let cn = GameDefinition.all.first { $0.id == "starrail-cn" }!
        let store = GameRecordStore(directory: paths.games), cdn = MockCDN()
        let library = GameLibrary(paths: paths, api: DeliveryAPI(http: cdn),
            runner: OperationRunner(store: store, fetcher: ChunkFetcher(http: cdn, retry: RetryPolicy(), sleeper: ContinuousSleeper()),
                disk: UnlimitedDisk(), log: nil),
            store: store, disk: UnlimitedDisk(), log: nil)
        func attempt() async -> (any Error)? {
            let stream = subdirectory
                ? await library.install(cn, voices: [], at: target, approved: true)
                : await library.adopt(cn, folder: target, voices: [])
            do {
                for try await _ in stream {}
                return nil
            } catch { return error }
        }
        // No record names the custom folder; the live journal does.
        let refused = await attempt()
        #expect(refused as? LauncherError == .unsafePath("install location"), "\(String(describing: refused))")
        #expect(try await store.load("starrail-cn") == nil)
        await ps.end(); await consumer.value
        #expect(try await ps.base.journal() == nil)
        // Once the session ended, the folder is no longer reserved by it.
        #expect(await attempt() as? LauncherError != .unsafePath("install location"))
    }
    @Test func recoveryScansTheRecordedServerExecutableFolder() async throws {
        let ps = try await PSFixture.make()
        let base = ps.base
        // A .NET SDK outside the server folder, recorded before the spawn.
        let sdk = base.temp.url.appendingPathComponent("dotnet-sdk", isDirectory: true).standardizedFileURL
        try FileManager.default.createDirectory(at: sdk, withIntermediateDirectories: true)
        try await ps.writeRecoveredSession(server: PrivateServerSessionRecord(dispatchURL: "http://127.0.0.1:21000",
            serverProcess: serverIdentity, serverProcessGroupID: serverIdentity.pid,
            serverDirectory: ps.serverFolder.standardizedFileURL, serverExecutableRoot: sdk))
        #expect(try await base.journal()?.privateServer?.serverExecutableRoot == sdk)
        // A launcher restart: nothing is owned, and the leader has already exited.
        base.inspector.update { $0.processes = []; $0.alive = [] }
        ps.flags.unreadableRoots.withLock { $0 = [sdk.path] }
        let manager = ps.manager()
        _ = await manager.reattachStartup()
        let scope = try #require(ps.flags.scopes.withLock { $0 }.last)
        #expect(scope.executableRoots.map(\.path).contains(sdk.path))
        #expect(scope.executableRoots.map(\.path).contains(ps.serverFolder.standardizedFileURL.path))
        // An unreadable process from the SDK folder may be the server's helper.
        let pending = try #require(try await base.journal())
        #expect(pending.state == .recoveryPending)
        #expect(pending.privateServer?.serverProcess == serverIdentity)
        #expect(ps.spawner.signals.isEmpty)
        try await base.assertHidden()

        ps.flags.unreadableRoots.withLock { $0 = [] }
        try await manager.recoverIfNeeded(game: "starrail")
        // The exited leader's group is never signalled.
        #expect(ps.spawner.signals.isEmpty)
        #expect(try await base.journal() == nil)
        try await base.assertOriginalRestored()
    }

    @Test(arguments: [false, true])
    func customGameFolderInsideAnUnfinishedMoveIsRefused(subdirectory: Bool) async throws {
        let ps = try await PSFixture.make()
        let cn = GameDefinition.all.first { $0.id == "starrail-cn" }!
        let source = ps.base.temp.url.appendingPathComponent("StarRailCN-old", isDirectory: true)
        let destination = ps.base.temp.url.appendingPathComponent("Moving/\(cn.defaultInstallDirectoryName)", isDirectory: true)
        let target = subdirectory ? destination.appendingPathComponent("Game", isDirectory: true) : destination
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        // An interrupted move of another edition: only its journal names the destination.
        try writeMoveJournal(ps.base.paths, game: "starrail-cn", source: source, destination: destination)
        let locations = try LaunchMutationBarrier.activeMoveLocations(paths: ps.base.paths, excluding: "starrail")
        #expect(locations.map(\.path).contains(destination.standardizedFileURL.path))
        #expect(try LaunchMutationBarrier.activeMoveLocations(paths: ps.base.paths, excluding: "starrail-cn").isEmpty)

        let settings = PrivateServerSettings(enabled: true, customGameDirectoryPath: target.path)
        let paths = ps.base.paths
        try await BlockingIO.run {
            let store = PrivateServerSettingsStore(paths: paths)
            try store.recordRiskAcknowledgment(for: "starrail")
            try store.save(settings, for: "starrail")
        }
        let events = ManagerEvents(), consumer = await ps.base.consume(ps.manager(), events: events)
        await consumer.value
        #expect(await failures(events).map(\.stage) == [.preflight])
        #expect(ps.prefixes.games.isEmpty && ps.spawner.gameCalls.isEmpty)
        #expect(try await ps.base.journal() == nil)
        try await ps.base.assertOriginalRestored()
    }

    @Test func corruptMoveJournalOfAnotherEditionFailsClosed() async throws {
        let ps = try await PSFixture.make()
        let journal = ps.base.paths.games.appendingPathComponent("starrail-cn/move-journal.json")
        try FileManager.default.createDirectory(at: journal.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("not json".utf8).write(to: journal)
        #expect(throws: LauncherError.busy("Move recovery is required")) {
            try LaunchMutationBarrier.activeMoveLocations(paths: ps.base.paths, excluding: "starrail")
        }
        try FileManager.default.removeItem(at: journal)
        try FileManager.default.createSymbolicLink(at: journal, withDestinationURL: ps.base.temp.url)
        #expect(throws: LauncherError.busy("Move recovery is required")) {
            try LaunchMutationBarrier.activeMoveLocations(paths: ps.base.paths, excluding: "starrail")
        }
    }

    @Test func customGameFolderLaunchesWhileAnotherEditionDownloads() async throws {
        let ps = try await PSFixture.make()
        try await ps.enable(custom: true)
        // Another edition's download holds the shared game operation lease
        // (downloads during play); the custom folder launch must not need it.
        try FileManager.default.createDirectory(at: ps.base.paths.games, withIntermediateDirectories: true)
        let lease = try GameOperationLease.acquire(fs: ContainedFileSystem(root: ps.base.paths.games))
        let manager = ps.manager(), events = ManagerEvents()
        let consumer = await ps.base.consume(manager, events: events)
        await events.waitForRunning()
        #expect(try await ps.base.journal()?.installRoot.path == ps.customGame.path)
        await ps.end(); await consumer.value
        // Nothing failed before the game ran (the old lease refused it at the
        // lock stage); this fake game only ends before its window appears.
        let failed = await failures(events)
        #expect(failed.allSatisfy { $0.stage == .watch }, "\(failed.map { "\($0.stage) \($0.message)" })")
        #expect(try await ps.base.journal() == nil)
        withExtendedLifetime(lease) {}
    }

    @Test func aPartialMoveJournalFailsClosed() async throws {
        let ps = try await PSFixture.make()
        let cn = GameDefinition.all.first { $0.id == "starrail-cn" }!
        let destination = ps.base.temp.url.appendingPathComponent("Moving/\(cn.defaultInstallDirectoryName)", isDirectory: true)
        // Only the two fields an older scanner read: GameMover recovery refuses it.
        struct Original: Encodable { let installPath: URL }
        struct Partial: Encodable { let original: Original; let destination: URL }
        let journal = ps.base.paths.games.appendingPathComponent("starrail-cn/move-journal.json")
        try FileManager.default.createDirectory(at: journal.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(Partial(original: Original(installPath: ps.base.temp.url.appendingPathComponent("old")),
            destination: destination)).write(to: journal)
        #expect(throws: LauncherError.busy("Move recovery is required")) {
            try LaunchMutationBarrier.activeMoveLocations(paths: ps.base.paths, excluding: "starrail")
        }
        // A destination that is not the edition's canonical folder is refused too.
        try writeMoveJournal(ps.base.paths, game: "starrail-cn", source: ps.base.temp.url.appendingPathComponent("old"),
            destination: ps.base.temp.url.appendingPathComponent("Moving/Elsewhere", isDirectory: true))
        #expect(throws: LauncherError.busy("Move recovery is required")) {
            try LaunchMutationBarrier.activeMoveLocations(paths: ps.base.paths, excluding: "starrail")
        }
    }

    @Test func cancellationOfAJournalScanIsNotReportedAsBusy() async throws {
        let ps = try await PSFixture.make()
        let cn = GameDefinition.all.first { $0.id == "starrail-cn" }!
        let destination = ps.base.temp.url.appendingPathComponent("Moving/\(cn.defaultInstallDirectoryName)", isDirectory: true)
        try writeMoveJournal(ps.base.paths, game: "starrail-cn", source: ps.base.temp.url.appendingPathComponent("old"),
            destination: destination)
        let paths = ps.base.paths
        for scan in [{ try LaunchMutationBarrier.activeLaunchLocations(paths: paths, excluding: "starrail") },
                     { try LaunchMutationBarrier.activeMoveLocations(paths: paths, excluding: "starrail") }]
            as [@Sendable () throws -> [URL]] {
            let error = await Task { () -> (any Error)? in
                withUnsafeCurrentTask { $0?.cancel() }
                do { _ = try scan(); return nil } catch { return error }
            }.value
            #expect(error as? LauncherError == .cancelled, "\(String(describing: error))")
        }
    }

    @Test(arguments: [true, false])
    func theOfficialFolderChosenAsTheCustomOneKeepsTheRecordCheck(sameFolder: Bool) async throws {
        let ps = try await PSFixture.make()
        let base = ps.base, paths = base.paths
        let folder = sameFolder ? base.installRoot : ps.customGame
        let identity = try await BlockingIO.run { try ContainedFileSystem(root: base.installRoot).rootIdentity() }
        // The record describes another build than the launch asks for.
        let record = GameRecord(installPath: base.installRoot.standardizedFileURL, ownership: .created,
            executable: try SafeRelativePath("StarRail.exe"),
            installed: InstalledBuild(tag: "4.5.0", buildID: "old", categories: [], voices: []), installIdentity: identity)
        try await GameRecordStore(directory: paths.games).save(record, for: "starrail")
        try await BlockingIO.run {
            let store = PrivateServerSettingsStore(paths: paths)
            try store.recordRiskAcknowledgment(for: "starrail")
            try store.save(PrivateServerSettings(enabled: true, customGameDirectoryPath: folder.path), for: "starrail")
        }
        ps.spawner.failGame()
        let manager = ps.manager(), events = ManagerEvents()
        let stream = await manager.launch(game: base.game, installRoot: base.installRoot, gameBuild: "4.6.0", gameBuildID: "new")
        await Task { for await event in stream { await events.append(event) } }.value
        let failure = try #require(await failures(events).first)
        if sameFolder {
            #expect(failure.stage == .lock && failure.diagnosis?.reason == .busy, "\(failure.stage) \(failure.message)")
            #expect(ps.spawner.gameCalls.isEmpty)
        } else {
            // A separate folder has no record of its own: it reaches the spawn.
            #expect(failure.stage == .spawn)
        }
        #expect(try await base.journal() == nil)
    }

    @Test func aLinkedDotnetIsJournaledByItsTargetFolderAndSpawnedOnce() async throws {
        let ps = try await PSFixture.make()
        let fm = FileManager.default
        // A project-only server folder run through a linked dotnet, as Homebrew installs it.
        try fm.removeItem(at: ps.serverFolder.appendingPathComponent("March7thHoney"))
        try fm.createDirectory(at: ps.serverFolder.appendingPathComponent("Program"), withIntermediateDirectories: true)
        try Data("<Project/>".utf8).write(to: ps.serverFolder.appendingPathComponent("Program/Program.csproj"))
        let libexec = ps.base.temp.url.appendingPathComponent("Cellar/dotnet/10.0.0/libexec", isDirectory: true)
        try fm.createDirectory(at: libexec, withIntermediateDirectories: true)
        let real = libexec.appendingPathComponent("dotnet")
        try Data("dotnet".utf8).write(to: real)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: real.path)
        let bin = ps.base.temp.url.appendingPathComponent("brew-bin", isDirectory: true)
        try fm.createDirectory(at: bin, withIntermediateDirectories: true)
        let link = bin.appendingPathComponent("dotnet")
        try fm.createSymbolicLink(at: link, withDestinationURL: real)
        try await ps.enable(server: true)
        let manager = ps.manager(dotnetSearchPaths: [link]), events = ManagerEvents()
        let consumer = await ps.base.consume(manager, events: events)
        await events.waitForRunning()
        let recorded = try #require(try await ps.base.journal()?.privateServer?.serverExecutableRoot)
        #expect(recorded.resolvingSymlinksInPath().path == libexec.resolvingSymlinksInPath().path)
        #expect(ps.spawner.serverCalls.count == 1)
        #expect(ps.spawner.serverCalls.first?.executable.path == link.path)
        await ps.base.clock.waitForSleep(1, duration: .seconds(3))
        await ps.end(stops: 1); await consumer.value
        #expect(try await ps.base.journal() == nil)
    }

    @Test func aLeaderReapedDuringReadinessIsNeverAskedAboutAgainByRestore() async throws {
        let ps = try await PSFixture.make()
        try await ps.enable(server: true)
        let spawner = ps.spawner
        // Poll 1 checks the port before the spawn; at poll 2 the server exits.
        let probe = PSProbe { count in
            if count == 2 { spawner.exitServer() }
            return false
        }
        let manager = ps.manager(probe: probe), events = ManagerEvents()
        let consumer = await ps.base.consume(manager, events: events)
        await ps.base.clock.waitForSleep(1, duration: .milliseconds(250))
        ps.base.clock.advance(by: .milliseconds(250))
        await consumer.value
        #expect(!(await failures(events)).isEmpty)
        // Running before poll 2, then the exit that reaped the child; neither the
        // startup cleanup nor the later restore asks about that PID again.
        #expect(spawner.statusReads == 2)
        #expect(spawner.signals.isEmpty)
        #expect(spawner.gameCalls.isEmpty)
        #expect(try await ps.base.journal() == nil)
        try await ps.base.assertOriginalRestored()
    }

    @Test func aFailedOwnershipClearKeepsRecoveryPendingAndRetries() async throws {
        let ps = try await PSFixture.make()
        let base = ps.base
        try await ps.writeRecoveredSession(server: PrivateServerSessionRecord(dispatchURL: "http://127.0.0.1:21000",
            serverProcess: serverIdentity, serverProcessGroupID: serverIdentity.pid))
        base.inspector.update { $0.processes = []; $0.alive = [serverIdentity] }
        let manager = ps.manager()
        // The server stops on SIGINT, but the journal write that drops its
        // identity fails once.
        ps.spawner.onSignal { [inspector = base.inspector, ops = base.journalOps] in
            inspector.update { $0.alive = [] }
            ops.arm()
        }
        let startup = Task { _ = await manager.reattachStartup() }
        await ps.finishStop(1)
        await startup.value
        let pending = try #require(try await base.journal())
        #expect(pending.state == .recoveryPending)
        #expect(pending.privateServer?.serverProcess == serverIdentity)
        try await base.assertHidden()

        ps.spawner.onSignal {}
        try await manager.recoverIfNeeded(game: "starrail")
        // The second attempt finds the leader gone and never signals it again.
        #expect(ps.spawner.signals == [.init(pid: -serverIdentity.pid, signal: SIGINT)])
        #expect(try await base.journal() == nil)
        try await base.assertOriginalRestored()
    }
}

/// A complete move journal, as GameMover writes it before copying.
private func writeMoveJournal(_ paths: AppPaths, game: String, source: URL, destination: URL) throws {
    struct Moving: Encodable {
        let original: GameRecord; let destination: URL
        let parentIdentity: FileSystemIdentity; let sourceParentIdentity: FileSystemIdentity
        let sameVolume: Bool; let phase: String
    }
    let identity = FileSystemIdentity(volumeUUID: nil, device: 1, inode: 1)
    let record = GameRecord(installPath: source, ownership: .created, executable: try SafeRelativePath("StarRail.exe"),
        installed: InstalledBuild(tag: "1.0.0", buildID: "b1", categories: [], voices: []), installIdentity: identity)
    let journal = paths.games.appendingPathComponent("\(game)/move-journal.json")
    try FileManager.default.createDirectory(at: journal.deletingLastPathComponent(), withIntermediateDirectories: true)
    try JSONEncoder().encode(Moving(original: record, destination: destination, parentIdentity: identity,
        sourceParentIdentity: identity, sameVolume: true, phase: "planned")).write(to: journal)
}

private struct UnlimitedDisk: DiskSpaceProbe {
    func availableBytes(at url: URL) throws -> Int64 { .max }
    func allocationUnit(at url: URL) throws -> Int64 { 4096 }
}
