// SPDX-License-Identifier: GPL-3.0-only
// MacGacha — https://github.com/deruta74/MacGacha — see LICENSE and NOTICE (additional term under GPL section 7(b)).
import Foundation
import GameLibrary
import Launch
import LauncherCore
import RuntimeManager
import Synchronization
import Testing
@testable import MacGacha

@Suite(.timeLimit(.minutes(1))) @MainActor
struct AppModelPrivateServerTests {
    @Test func onlyGlobalStarRailSupportsPrivateServer() throws {
        #expect(AppModel.supportsPrivateServer(gameID: "starrail"))
        for id in ["zzz", "genshin", "starrail-cn", "hi3", "petit-planet", "ps-starrail", ""] {
            #expect(!AppModel.supportsPrivateServer(gameID: id), "\(id)")
        }
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let model = makeModel(root: root)
        model.setPrivateServerEnabled(true, acknowledgingRisk: true, gameID: "zzz")
        #expect(model.privateServerTasks.isEmpty)
        #expect(!model.isPrivateServerBusy(for: "zzz"))
    }

    @Test func refreshLoadsDefaultsThenPersistedSettings() async throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let model = makeModel(root: root)
        await model.refreshPrivateServerSettings(gameID: "starrail")
        #expect(model.privateServerSettings(for: "starrail") == PrivateServerSettings())
        #expect(model.privateServerNeedsRiskAcknowledgment(for: "starrail"))
        #expect(model.privateServerError(for: "starrail") == nil)

        let saved = PrivateServerSettings(enabled: true, riskAcknowledged: true, dispatchURL: "http://10.0.0.2:21000",
            serverDirectoryPath: "/tmp/server", patchDLLPath: "/tmp/patch.dll", customGameDirectoryPath: "/tmp/game")
        let store = PrivateServerSettingsStore(paths: AppPaths(root: root))
        try store.recordRiskAcknowledgment(for: "starrail")
        try store.save(saved, for: "starrail")
        await model.refreshPrivateServerSettings(gameID: "starrail")
        #expect(model.privateServerSettings(for: "starrail") == saved)
        #expect(model.privateServerEnabled(for: "starrail"))
        #expect(!model.privateServerNeedsRiskAcknowledgment(for: "starrail"))
    }

    @Test func unreadableSettingsReportAnError() async throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let directory = root.appendingPathComponent("PrivateServers/starrail", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try Data("not json".utf8).write(to: directory.appendingPathComponent("settings.json"))
        let model = makeModel(root: root)
        await model.refreshPrivateServerSettings(gameID: "starrail")
        #expect(model.privateServerError(for: "starrail") != nil)
        #expect(!model.privateServerEnabled(for: "starrail"))
    }

    @Test func enablingNeedsTheRiskAcknowledgmentAndKeepsIt() async throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let model = makeModel(root: root)

        model.setPrivateServerEnabled(true, acknowledgingRisk: false, gameID: "starrail")
        #expect(model.isPrivateServerBusy(for: "starrail"))
        // A refused save blocks Play until a later save succeeds.
        await #expect(throws: PrivateServerPlayBlocked.self) { try await model.flushPrivateServerSettings(for: "starrail") }
        #expect(!model.isPrivateServerBusy(for: "starrail"))
        #expect(!model.privateServerEnabled(for: "starrail"))
        #expect(model.privateServerError(for: "starrail") != nil)
        #expect(try persisted(root) == PrivateServerSettings())

        model.setPrivateServerEnabled(true, acknowledgingRisk: true, gameID: "starrail")
        try await model.flushPrivateServerSettings(for: "starrail")
        #expect(model.privateServerError(for: "starrail") == nil)
        #expect(try persisted(root).enabled)
        #expect(try persisted(root).riskAcknowledged)
        // The acknowledgment is its own record, not a field of settings.json.
        #expect(FileManager.default.fileExists(atPath: root.appendingPathComponent("PrivateServers/starrail/risk-acceptance.json").path))

        model.setPrivateServerEnabled(false, acknowledgingRisk: false, gameID: "starrail")
        try await model.flushPrivateServerSettings(for: "starrail")
        #expect(try !persisted(root).enabled)
        #expect(try persisted(root).riskAcknowledged)
        #expect(!model.privateServerNeedsRiskAcknowledgment(for: "starrail"))

        model.setPrivateServerEnabled(true, acknowledgingRisk: false, gameID: "starrail")
        try await model.flushPrivateServerSettings(for: "starrail")
        #expect(model.privateServerEnabled(for: "starrail"))
        #expect(try persisted(root).enabled)
    }

    @Test func dispatchURLIsNormalizedAndInvalidInputKeepsTheSavedOne() async throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let model = makeModel(root: root)

        model.setPrivateServerDispatchURL("  HTTP://Example.TEST:8080/ ", gameID: "starrail")
        try await model.flushPrivateServerSettings(for: "starrail")
        #expect(model.privateServerSettings(for: "starrail").dispatchURL == "http://example.test:8080")
        #expect(model.privateServerError(for: "starrail") == nil)

        for invalid in ["", "ftp://example.test", "http://user:secret@example.test", "http://example.test/path",
            "http://example.test:70000"] {
            model.setPrivateServerDispatchURL(invalid, gameID: "starrail")
            try await model.flushPrivateServerSettings(for: "starrail")
            let error = model.privateServerError(for: "starrail")
            #expect(error != nil, "\(invalid)")
            #expect(error?.contains("secret") != true)
            #expect(model.privateServerSettings(for: "starrail").dispatchURL == "http://example.test:8080")
            #expect(try persisted(root).dispatchURL == "http://example.test:8080")
        }
    }

    @Test func pathsAreSetAndClearedAndUnsafePatchNamesAreRejected() async throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let model = makeModel(root: root)
        let server = URL(fileURLWithPath: "/tmp/ps server", isDirectory: true)
        let patch = URL(fileURLWithPath: "/tmp/patches/client_patch-1.dll")
        let game = URL(fileURLWithPath: "/tmp/ps game", isDirectory: true)

        model.setPrivateServerServerDirectory(server, gameID: "starrail")
        model.setPrivateServerPatchDLL(patch, gameID: "starrail")
        model.setPrivateServerCustomGameDirectory(game, gameID: "starrail")
        try await model.flushPrivateServerSettings(for: "starrail")
        var saved = try persisted(root)
        #expect(saved.serverDirectoryPath == "/tmp/ps server")
        #expect(saved.patchDLLPath == "/tmp/patches/client_patch-1.dll")
        #expect(saved.customGameDirectoryPath == "/tmp/ps game")
        #expect(model.privateServerSettings(for: "starrail") == saved)

        for name in ["patch.exe", "has space.dll", ".hidden.dll", "two..dots.dll"] {
            model.setPrivateServerPatchDLL(URL(fileURLWithPath: "/tmp/patches/\(name)"), gameID: "starrail")
            try await model.flushPrivateServerSettings(for: "starrail")
            #expect(model.privateServerError(for: "starrail") != nil, "\(name)")
            #expect(try persisted(root) == saved)
        }

        model.setPrivateServerServerDirectory(nil, gameID: "starrail")
        model.setPrivateServerPatchDLL(nil, gameID: "starrail")
        model.setPrivateServerCustomGameDirectory(nil, gameID: "starrail")
        try await model.flushPrivateServerSettings(for: "starrail")
        saved = try persisted(root)
        #expect(saved.serverDirectoryPath == nil)
        #expect(saved.patchDLLPath == nil)
        #expect(saved.customGameDirectoryPath == nil)
        #expect(model.privateServerError(for: "starrail") == nil)
    }

    @Test func flushWaitsForAnInFlightSave() async throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let model = makeModel(root: root)
        let gate = SaveGate()
        model.privateServerTasks["starrail"] = Task { await gate.wait() } // The save queues behind this.
        model.setPrivateServerEnabled(true, acknowledgingRisk: true, gameID: "starrail")
        var flushed = false
        let flush = Task { try await model.flushPrivateServerSettings(for: "starrail"); flushed = true }
        for _ in 0..<100 { await Task.yield() }
        #expect(!flushed)
        #expect(model.isPrivateServerBusy(for: "starrail"))
        #expect(try persisted(root) == PrivateServerSettings())

        await gate.open()
        try await flush.value
        #expect(flushed)
        #expect(!model.isPrivateServerBusy(for: "starrail"))
        #expect(model.privateServerTasks["starrail"] == nil)
        #expect(try persisted(root).enabled)
    }

    @Test func playWaitsForAPendingToggle() async throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let paths = AppPaths(root: root)
        let launches = SettingsReadingLaunchServices(store: PrivateServerSettingsStore(paths: paths))
        let records = PreviewGameServices(states: ["starrail": GameState(status: .installed(tag: "1"))])
        let model = AppModel(paths: paths, manifest: try RuntimeManifest(components: []), services: PreviewRuntimeServices(),
            defaults: nil, gameServices: records, launchServices: launches, notificationIsFrontmost: { true })
        await model.reattachOnStart()
        model.setGameRecord("starrail", try await model.gameServices.record("starrail"))
        let gate = SaveGate()
        model.privateServerTasks["starrail"] = Task { await gate.wait() }
        model.setPrivateServerEnabled(true, acknowledgingRisk: true, gameID: "starrail")

        model.play("starrail")
        let launch = try #require(model.launchTasks["starrail"])
        for _ in 0..<1_000 { await Task.yield() }
        #expect(launches.enabledAtLaunch.isEmpty)

        await gate.open()
        await launch.value
        #expect(launches.enabledAtLaunch == [true])
    }

    @Test func failedToggleSaveBlocksPlayInsteadOfLaunchingTheOldMode() async throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let (model, launches) = try await playableModel(root: root)
        // The acceptance record cannot be written over a directory.
        let acceptance = root.appendingPathComponent("PrivateServers/starrail/risk-acceptance.json", isDirectory: true)
        try FileManager.default.createDirectory(at: acceptance, withIntermediateDirectories: true)
        model.setPrivateServerEnabled(true, acknowledgingRisk: true, gameID: "starrail")
        await #expect(throws: PrivateServerPlayBlocked.self) { try await model.flushPrivateServerSettings(for: "starrail") }
        #expect(!model.privateServerEnabled(for: "starrail"))
        #expect(model.privateServerError(for: "starrail") != nil)

        model.play("starrail")
        try await #require(model.launchTasks["starrail"]).value
        #expect(launches.enabledAtLaunch.isEmpty)
        guard case .failed(let failure) = model.launchState(for: "starrail") else {
            Issue.record("Play should report the unsaved setting"); return
        }
        #expect(failure.message == String(localized: "A private server setting wasn't saved. Change it again in Mods before playing."))

        try FileManager.default.removeItem(at: acceptance)
        model.setPrivateServerEnabled(true, acknowledgingRisk: true, gameID: "starrail")
        try await model.flushPrivateServerSettings(for: "starrail")
        #expect(model.privateServerError(for: "starrail") == nil)
        model.play("starrail")
        try await #require(model.launchTasks["starrail"]).value
        #expect(launches.enabledAtLaunch == [true])
    }

    @Test func corruptSettingsBlockPlayUntilReset() async throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let directory = root.appendingPathComponent("PrivateServers/starrail", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try Data("not json".utf8).write(to: directory.appendingPathComponent("settings.json"))
        try Data("damaged".utf8).write(to: directory.appendingPathComponent("risk-acceptance.json"))
        let (model, launches) = try await playableModel(root: root)
        await model.refreshPrivateServerSettings(gameID: "starrail")
        #expect(model.isPrivateServerSettingsCorrupt(for: "starrail"))
        await #expect(throws: PrivateServerPlayBlocked.self) { try await model.flushPrivateServerSettings(for: "starrail") }
        model.play("starrail")
        try await #require(model.launchTasks["starrail"]).value
        #expect(launches.enabledAtLaunch.isEmpty)

        model.resetPrivateServerSettings(gameID: "starrail")
        try await model.flushPrivateServerSettings(for: "starrail")
        #expect(!model.isPrivateServerSettingsCorrupt(for: "starrail"))
        #expect(model.privateServerError(for: "starrail") == nil)
        #expect(model.privateServerSettings(for: "starrail") == PrivateServerSettings())
        #expect(model.privateServerNeedsRiskAcknowledgment(for: "starrail"))
        #expect(try persisted(root) == PrivateServerSettings())
        model.play("starrail")
        try await #require(model.launchTasks["starrail"]).value
        #expect(launches.enabledAtLaunch == [false])
    }

    @Test func handEditedAcknowledgmentIsNotTrusted() async throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let directory = root.appendingPathComponent("PrivateServers/starrail", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try Data(#"{"enabled":false,"riskAcknowledged":true}"#.utf8).write(to: directory.appendingPathComponent("settings.json"))
        let model = makeModel(root: root)
        await model.refreshPrivateServerSettings(gameID: "starrail")
        #expect(model.privateServerNeedsRiskAcknowledgment(for: "starrail"))
        model.setPrivateServerEnabled(true, acknowledgingRisk: false, gameID: "starrail")
        await #expect(throws: PrivateServerPlayBlocked.self) { try await model.flushPrivateServerSettings(for: "starrail") }
        #expect(try !persisted(root).enabled)
    }

    @Test func aSuccessfulEditOfAnotherFieldKeepsAFailedToggleBlockingPlay() async throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let (model, launches) = try await playableModel(root: root)
        model.setPrivateServerEnabled(true, acknowledgingRisk: true, gameID: "starrail")
        try #require(try await model.flushPrivateServerSettings(for: "starrail")?.enabled == true)

        // The disable can't be saved: settings.json is briefly not a file.
        let settings = root.appendingPathComponent("PrivateServers/starrail/settings.json")
        let aside = root.appendingPathComponent("settings.json.aside")
        try FileManager.default.moveItem(at: settings, to: aside)
        try FileManager.default.createDirectory(at: settings, withIntermediateDirectories: false)
        model.setPrivateServerEnabled(false, acknowledgingRisk: false, gameID: "starrail")
        await #expect(throws: PrivateServerPlayBlocked.self) { try await model.flushPrivateServerSettings(for: "starrail") }
        try FileManager.default.removeItem(at: settings)
        try FileManager.default.moveItem(at: aside, to: settings)
        #expect(try persisted(root).enabled)

        // An unrelated, successful edit must not clear the failed toggle.
        model.setPrivateServerDispatchURL("http://127.0.0.1:22000", gameID: "starrail")
        await #expect(throws: PrivateServerPlayBlocked.self) { try await model.flushPrivateServerSettings(for: "starrail") }
        #expect(try persisted(root).dispatchURL == "http://127.0.0.1:22000")
        #expect(model.privateServerFailedFields["starrail"] == [.enabled])
        model.play("starrail")
        try await #require(model.launchTasks["starrail"]).value
        #expect(launches.committed.isEmpty)
        guard case .failed(let failure) = model.launchState(for: "starrail") else {
            Issue.record("Play should report the unsaved toggle"); return
        }
        #expect(model.launchIssueContext("starrail")?.privateServerBlocked == true)
        #expect(failure.message == String(localized: "A private server setting wasn't saved. Change it again in Mods before playing."))

        // Saving the toggle itself clears it.
        model.setPrivateServerEnabled(false, acknowledgingRisk: false, gameID: "starrail")
        #expect(try await model.flushPrivateServerSettings(for: "starrail")?.enabled == false)
        #expect(model.privateServerFailedFields["starrail"]?.isEmpty ?? true)
        model.play("starrail")
        try await #require(model.launchTasks["starrail"]).value
        #expect(launches.enabledAtLaunch == [false])
    }

    /// Play after an update starts through the ordinary Play path.
    @Test func playAfterUpdateUsesPrivateServerMode() async throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let (model, launches) = try await playableModel(root: root)
        model.setPrivateServerEnabled(true, acknowledgingRisk: true, gameID: "starrail")
        let record = try #require(model.gameRecord("starrail")), build = try #require(record.installed)
        let request = UpdatePlayRequest(gameID: "starrail", profile: .primary, version: build.tag,
            path: record.installPath, identity: record.installIdentity, phase: .ready(build))
        model.updatePlay = request
        model.playUpdatedGame(request)
        await model.launchTasks["starrail"]?.value
        #expect(launches.enabledAtLaunch == [true])
        #expect(launches.profiles == [.afterUpdate(.primary)])
    }

    @Test func playHandsTheFlushedSnapshotToTheLaunchDespiteALaterEdit() async throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let gate = SaveGate(), entered = SaveGate()
        let (model, launches) = try await playableModel(root: root, gate: gate, entered: entered)
        model.setPrivateServerEnabled(true, acknowledgingRisk: true, gameID: "starrail")
        model.setPrivateServerDispatchURL("http://127.0.0.1:21000", gameID: "starrail")
        let flushed = try #require(try await model.flushPrivateServerSettings(for: "starrail"))

        model.play("starrail")
        let launch = try #require(model.launchTasks["starrail"])
        await entered.wait()
        // Queued and saved while the launch is still preparing.
        model.setPrivateServerEnabled(false, acknowledgingRisk: false, gameID: "starrail")
        model.setPrivateServerDispatchURL("http://127.0.0.1:23000", gameID: "starrail")
        try await model.flushPrivateServerSettings(for: "starrail")
        await gate.open()
        await launch.value

        #expect(launches.committed == [flushed])
        #expect(flushed.enabled && flushed.dispatchURL == "http://127.0.0.1:21000")
        // The file changed under the launch; the launch still used the snapshot.
        #expect(launches.onDisk.first?.enabled == false)
        #expect(launches.onDisk.first?.dispatchURL == "http://127.0.0.1:23000")
    }

    @Test func flushRereadsWhenAnEditIsQueuedDuringItsRead() async throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let model = makeModel(root: root)
        model.setPrivateServerDispatchURL("http://127.0.0.1:21000", gameID: "starrail")
        var hookRan = false
        model.beforePrivateServerFlushLoad = {
            hookRan = true
            model.setPrivateServerDispatchURL("http://127.0.0.1:24000", gameID: "starrail")
        }
        let flushed = try #require(try await model.flushPrivateServerSettings(for: "starrail"))
        #expect(hookRan)
        #expect(flushed.dispatchURL == "http://127.0.0.1:24000")
        #expect(model.privateServerSettings(for: "starrail").dispatchURL == "http://127.0.0.1:24000")
        #expect(model.privateServerTasks["starrail"] == nil)
    }

    @Test func flushThrowsWhenAToggleQueuedDuringItsReadFails() async throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let (model, launches) = try await playableModel(root: root)
        try await model.flushPrivateServerSettings(for: "starrail")
        let acceptance = root.appendingPathComponent("PrivateServers/starrail/risk-acceptance.json", isDirectory: true)
        var hookRan = false
        model.beforePrivateServerFlushLoad = {
            hookRan = true
            // The acceptance record cannot be written over a directory. The
            // toggle fails, then the directory goes, so the flush's own read
            // succeeds and only its revision recheck can catch the failure.
            try? FileManager.default.createDirectory(at: acceptance, withIntermediateDirectories: true)
            model.setPrivateServerEnabled(true, acknowledgingRisk: true, gameID: "starrail")
            await model.privateServerTasks["starrail"]?.value
            try? FileManager.default.removeItem(at: acceptance)
        }
        model.play("starrail")
        try await #require(model.launchTasks["starrail"]).value
        #expect(hookRan)
        #expect(launches.committed.isEmpty)
        #expect(model.privateServerFailedFields["starrail"] == [.enabled])
        guard case .failed(let failure) = model.launchState(for: "starrail") else {
            Issue.record("Play should report the toggle that failed during its read"); return
        }
        #expect(failure.message == String(localized: "A private server setting wasn't saved. Change it again in Mods before playing."))
    }

    @Test func aResetQueuedDuringAFailingFlushReadSupersedesTheFailure() async throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let directory = root.appendingPathComponent("PrivateServers/starrail", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try Data("not json".utf8).write(to: directory.appendingPathComponent("settings.json"))
        let (model, launches) = try await playableModel(root: root)
        var hookRan = false
        model.beforePrivateServerFlushLoad = {
            hookRan = true
            // Queued, not awaited: whichever way the read races the reset, the
            // stale failure must not block Play.
            model.resetPrivateServerSettings(gameID: "starrail")
        }
        model.play("starrail")
        try await #require(model.launchTasks["starrail"]).value
        #expect(hookRan)
        #expect(launches.committed == [PrivateServerSettings()])
        #expect(!model.isPrivateServerSettingsCorrupt(for: "starrail"))
    }

    @Test func aTransientReadFailureClearsOnTheNextFlush() async throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let directory = root.appendingPathComponent("PrivateServers/starrail", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let file = directory.appendingPathComponent("settings.json")
        try Data("not json".utf8).write(to: file)
        let model = makeModel(root: root)
        await #expect(throws: PrivateServerPlayBlocked.self) { try await model.flushPrivateServerSettings(for: "starrail") }
        #expect(model.isPrivateServerSettingsCorrupt(for: "starrail"))
        try FileManager.default.removeItem(at: file)
        let flushed = try #require(try await model.flushPrivateServerSettings(for: "starrail"))
        #expect(flushed == PrivateServerSettings())
        #expect(!model.isPrivateServerSettingsCorrupt(for: "starrail"))
    }

    @Test func aSaveOverUnreadableSettingsOffersResetImmediately() async throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let directory = root.appendingPathComponent("PrivateServers/starrail", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try Data("not json".utf8).write(to: directory.appendingPathComponent("settings.json"))
        let model = makeModel(root: root)
        #expect(!model.isPrivateServerSettingsCorrupt(for: "starrail"))
        model.setPrivateServerDispatchURL("http://127.0.0.1:22000", gameID: "starrail")
        await model.privateServerTasks["starrail"]?.value
        #expect(model.isPrivateServerSettingsCorrupt(for: "starrail"))
        #expect(model.privateServerFailedFields["starrail"] == [.dispatchURL])
        #expect(model.privateServerError(for: "starrail") != nil)
    }

    @Test func recoveryRetryIgnoresUnreadablePrivateServerSettings() async throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let directory = root.appendingPathComponent("PrivateServers/starrail", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try Data("not json".utf8).write(to: directory.appendingPathComponent("settings.json"))
        let (model, launches) = try await playableModel(root: root)
        await model.refreshPrivateServerSettings(gameID: "starrail")
        #expect(model.isPrivateServerSettingsCorrupt(for: "starrail"))
        try await expectRetryProceeds(model, launches)
    }

    @Test func recoveryRetryIgnoresAFailedToggleSave() async throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let (model, launches) = try await playableModel(root: root)
        let acceptance = root.appendingPathComponent("PrivateServers/starrail/risk-acceptance.json", isDirectory: true)
        try FileManager.default.createDirectory(at: acceptance, withIntermediateDirectories: true)
        model.setPrivateServerEnabled(true, acknowledgingRisk: true, gameID: "starrail")
        await #expect(throws: PrivateServerPlayBlocked.self) { try await model.flushPrivateServerSettings(for: "starrail") }
        try await expectRetryProceeds(model, launches)
    }

    /// Ordinary Play is blocked, while the one-time recovery retry, which never
    /// uses private server mode, still reaches the retry launch.
    private func expectRetryProceeds(_ model: AppModel, _ launches: SettingsReadingLaunchServices) async throws {
        model.play("starrail")
        try await #require(model.launchTasks["starrail"]).value
        #expect(launches.committed.isEmpty)
        guard case .failed = model.launchState(for: "starrail") else { Issue.record("Play should be blocked"); return }

        let retryID = UUID()
        let failure = LaunchFailure(stage: .preflight, message: "Earlier failure", logURL: nil, unverifiedBuild: false,
            diagnosis: LaunchDiagnosis(reason: .runtime, previous: nil, attempted: nil, retryID: retryID))
        await model.handleLaunch(.failed(failure), id: "starrail")
        #expect(model.canRetrySuccessfulLaunch("starrail"))
        model.retrySuccessfulLaunch("starrail")
        try await #require(model.launchTasks["starrail"]).value
        #expect(launches.retries == [retryID])
        #expect(launches.committed.isEmpty)
    }

    private func playableModel(root: URL, gate: SaveGate? = nil, entered: SaveGate? = nil) async throws -> (AppModel, SettingsReadingLaunchServices) {
        let paths = AppPaths(root: root)
        let launches = SettingsReadingLaunchServices(store: PrivateServerSettingsStore(paths: paths), gate: gate, entered: entered)
        let records = PreviewGameServices(states: ["starrail": GameState(status: .installed(tag: "1"))])
        let model = AppModel(paths: paths, manifest: try RuntimeManifest(components: []), services: PreviewRuntimeServices(),
            defaults: nil, gameServices: records, launchServices: launches, notificationIsFrontmost: { true })
        await model.reattachOnStart()
        model.setGameRecord("starrail", try await model.gameServices.record("starrail"))
        return (model, launches)
    }

    private func temporaryRoot() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("MacGacha-PrivateServer-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }

    private func makeModel(root: URL) -> AppModel {
        AppModel(paths: AppPaths(root: root), services: PreviewRuntimeServices(), defaults: nil,
            gameServices: PreviewGameServices())
    }

    private func persisted(_ root: URL) throws -> PrivateServerSettings {
        try PrivateServerSettingsStore(paths: AppPaths(root: root)).load(game: "starrail")
    }
}

private actor SaveGate {
    private var isOpen = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    func wait() async { if !isOpen { await withCheckedContinuation { waiters.append($0) } } }
    func open() { isOpen = true; waiters.forEach { $0.resume() }; waiters = [] }
}

/// Records the snapshot Play handed to the launch boundary, and what the file
/// said once the launch (optionally held at `gate`) read it.
private final class SettingsReadingLaunchServices: LaunchServices, Sendable {
    private struct Observed { var committed: [PrivateServerSettings?] = []; var onDisk: [PrivateServerSettings] = []; var retries: [UUID] = []; var profiles: [LaunchProfileChoice] = [] }
    private let store: PrivateServerSettingsStore
    private let observed = Mutex(Observed())
    private let gate: SaveGate?
    private let entered: SaveGate?
    var enabledAtLaunch: [Bool] { observed.withLock { $0.committed.map { $0?.enabled ?? false } } }
    var committed: [PrivateServerSettings?] { observed.withLock { $0.committed } }
    var onDisk: [PrivateServerSettings] { observed.withLock { $0.onDisk } }
    var retries: [UUID] { observed.withLock { $0.retries } }
    var profiles: [LaunchProfileChoice] { observed.withLock { $0.profiles } }
    init(store: PrivateServerSettingsStore, gate: SaveGate? = nil, entered: SaveGate? = nil) {
        self.store = store; self.gate = gate; self.entered = entered
    }
    func launch(game: GameDefinition, record: GameRecord, profile: LaunchProfileChoice) async throws -> AsyncStream<LaunchEvent> {
        Issue.record("Play must hand the committed private server settings to the launch")
        return AsyncStream { $0.finish() }
    }
    func launch(game: GameDefinition, record: GameRecord, profile: LaunchProfileChoice, privateServerSettings: PrivateServerSettings?) async throws -> AsyncStream<LaunchEvent> {
        observed.withLock { $0.committed.append(privateServerSettings); $0.profiles.append(profile) }
        await entered?.open()
        await gate?.wait()
        let disk = try store.load(game: game.id)
        observed.withLock { $0.onDisk.append(disk) }
        return AsyncStream { $0.finish() }
    }
    func retryLastSuccessful(game: GameDefinition, record: GameRecord, retryID: UUID) async throws -> AsyncStream<LaunchEvent> {
        observed.withLock { $0.retries.append(retryID) }
        return AsyncStream { $0.finish() }
    }
    func reattach() async throws -> [String: LaunchSession] { [:] }
    func observation(_ id: String) async throws -> LaunchObservation? { nil }
    func recover(_ id: String) async throws {}
    func session(_ id: String) async -> LaunchSession? { nil }
    func gameProcessIDs(_ id: String) async -> [Int32] { [] }
    func markReady(_ id: String) async {}
    func notices() async throws -> [RecoveryNotice] { [] }
    func acknowledge(_ id: UUID) async throws {}
}
