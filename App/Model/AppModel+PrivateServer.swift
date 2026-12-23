// SPDX-License-Identifier: GPL-3.0-only
// MacGacha — https://github.com/deruta74/MacGacha — see LICENSE and NOTICE (additional term under GPL section 7(b)).
import Foundation
import Launch
import LauncherCore

/// Input the user can correct, so it gets its own explanation.
private enum PrivateServerInputError: Error {
    case dispatchURL, patchDLL

    var message: String {
        switch self {
        case .dispatchURL: String(localized: "Enter an http or https address with only a host and an optional port, for example http://127.0.0.1:21000.")
        case .patchDLL: String(localized: "Choose a .dll file whose name uses only letters, numbers, periods, hyphens and underscores.")
        }
    }
}

/// One user-editable private server setting, tracked separately so a failed
/// save of one is never cleared by a successful save of another.
enum PrivateServerSettingField: Hashable, Sendable {
    case enabled, dispatchURL, serverDirectory, patchDLL, customGameDirectory
}

/// The settings file couldn't be read before a change was applied.
private struct PrivateServerSettingsLoadFailure: Error {
    let underlying: any Error
}

/// Play refuses to guess which mode the launch would use. Its message is shown
/// as the launch failure, unlike a generic I/O error.
struct PrivateServerPlayBlocked: Error, Equatable {
    let message: String
}

@MainActor extension AppModel {
    nonisolated static func supportsPrivateServer(gameID: String) -> Bool {
        PrivateServerSupport.supports(gameID: gameID)
    }

    func privateServerSettings(for gameID: String) -> PrivateServerSettings {
        privateServerSettings[gameID] ?? PrivateServerSettings()
    }
    func privateServerEnabled(for gameID: String) -> Bool { privateServerSettings(for: gameID).enabled }
    func privateServerNeedsRiskAcknowledgment(for gameID: String) -> Bool {
        !privateServerSettings(for: gameID).riskAcknowledged
    }
    func privateServerError(for gameID: String) -> String? { privateServerErrors[gameID] }
    func isPrivateServerBusy(for gameID: String) -> Bool { privateServerBusy.contains(gameID) }
    func isPrivateServerSettingsCorrupt(for gameID: String) -> Bool { privateServerSettingsCorrupt.contains(gameID) }

    func refreshPrivateServerSettings(gameID: String) async {
        guard Self.supportsPrivateServer(gameID: gameID), privateServerTasks[gameID] == nil else { return }
        let store = privateServerStore, revision = privateServerRevisions[gameID]
        let result: Result<PrivateServerSettings, any Error>
        do { result = .success(try await BlockingIO.run { try store.load(game: gameID) }) }
        catch { result = .failure(error) }
        // A change made during the read is newer than what was read.
        guard privateServerRevisions[gameID] == revision else { return }
        switch result {
        case .success(let settings):
            privateServerSettings[gameID] = settings
            privateServerSettingsCorrupt.remove(gameID)
            if privateServerFailedFields[gameID]?.isEmpty ?? true { privateServerErrors[gameID] = nil }
        case .failure(let error):
            if case LauncherError.cancelled = launcherError(error) { return }
            privateServerSettingsCorrupt.insert(gameID)
            privateServerErrors[gameID] = launcherError(error).userMessage
        }
    }

    /// Replaces damaged settings with disabled defaults and clears the risk
    /// acknowledgment, so the next enable asks again.
    func resetPrivateServerSettings(gameID: String) {
        guard Self.supportsPrivateServer(gameID: gameID) else { return }
        let previous = privateServerTasks[gameID], store = privateServerStore, revision = UUID()
        privateServerRevisions[gameID] = revision
        privateServerBusy.insert(gameID)
        privateServerTasks[gameID] = Task { [weak self] in
            await previous?.value
            do {
                let settings = try await BlockingIO.run {
                    try store.reset(for: gameID)
                    return try store.load(game: gameID)
                }
                self?.privateServerSettings[gameID] = settings
                self?.privateServerSettingsCorrupt.remove(gameID)
                self?.privateServerFailedFields[gameID] = nil
                self?.privateServerErrors[gameID] = nil
            } catch {
                self?.privateServerErrors[gameID] = launcherError(error).userMessage
            }
            guard let self, self.privateServerRevisions[gameID] == revision else { return }
            self.privateServerBusy.remove(gameID)
            self.privateServerTasks[gameID] = nil
        }
    }

    func setPrivateServerEnabled(_ enabled: Bool, acknowledgingRisk: Bool, gameID: String) {
        let store = privateServerStore
        savePrivateServerSettings(gameID: gameID, field: .enabled) { settings in
            // Only this confirmation writes the separate acceptance record; the
            // store refuses to enable without it.
            if acknowledgingRisk {
                try store.recordRiskAcknowledgment(for: gameID)
                settings.riskAcknowledged = true
            }
            settings.enabled = enabled
        }
    }

    func setPrivateServerDispatchURL(_ rawURL: String, gameID: String) {
        savePrivateServerSettings(gameID: gameID, field: .dispatchURL) { settings in
            guard let endpoint = try? PrivateServerEndpoint(parsing: rawURL) else {
                throw PrivateServerInputError.dispatchURL
            }
            settings.dispatchURL = endpoint.normalizedURLString
        }
    }

    func setPrivateServerServerDirectory(_ url: URL?, gameID: String) {
        savePrivateServerSettings(gameID: gameID, field: .serverDirectory) { settings in
            settings.serverDirectoryPath = try Self.privateServerPath(url)
        }
    }

    func setPrivateServerPatchDLL(_ url: URL?, gameID: String) {
        savePrivateServerSettings(gameID: gameID, field: .patchDLL) { settings in
            settings.patchDLLPath = try Self.privateServerPath(url)
            do { _ = try settings.validatedPatchDLLName() }
            catch { throw PrivateServerInputError.patchDLL }
        }
    }

    func setPrivateServerCustomGameDirectory(_ url: URL?, gameID: String) {
        savePrivateServerSettings(gameID: gameID, field: .customGameDirectory) { settings in
            settings.customGameDirectoryPath = try Self.privateServerPath(url)
        }
    }

    /// Returns the saved settings once every queued change is saved: Play hands
    /// exactly this snapshot to the launch. nil for games without private
    /// server mode. Throws while a failed save or unreadable settings leave the
    /// mode the launch would use uncertain.
    @discardableResult
    func flushPrivateServerSettings(for gameID: String) async throws -> PrivateServerSettings? {
        let unreadable = PrivateServerPlayBlocked(message: String(localized: "The private server settings can't be read. Reset them in Mods before playing."))
        let store = privateServerStore
        while true {
            // Each save removes its own entry, unless a newer one has replaced it.
            while let task = privateServerTasks[gameID] { await task.value }
            guard Self.supportsPrivateServer(gameID: gameID) else { return nil }
            // Unreadable settings are not sticky: the read below decides whether
            // the file can be read now.
            if !(privateServerFailedFields[gameID]?.isEmpty ?? true) {
                throw PrivateServerPlayBlocked(message: String(localized: "A private server setting wasn't saved. Change it again in Mods before playing."))
            }
            let revision = privateServerRevisions[gameID]
            if let hook = beforePrivateServerFlushLoad {
                beforePrivateServerFlushLoad = nil
                await hook()
            }
            let snapshot: PrivateServerSettings
            do { snapshot = try await BlockingIO.run { try store.load(game: gameID) } }
            catch {
                if case LauncherError.cancelled = launcherError(error) { throw LauncherError.cancelled }
                // An edit or reset queued during the read supersedes its failure:
                // drain it and read again.
                if privateServerTasks[gameID] != nil || privateServerRevisions[gameID] != revision { continue }
                privateServerSettingsCorrupt.insert(gameID)
                privateServerErrors[gameID] = launcherError(error).userMessage
                throw unreadable
            }
            // An edit queued during the read may have changed what is on disk, or
            // failed: drain and check it before trusting this snapshot.
            if privateServerTasks[gameID] == nil, privateServerRevisions[gameID] == revision,
                privateServerFailedFields[gameID]?.isEmpty ?? true {
                privateServerSettingsCorrupt.remove(gameID)
                privateServerSettings[gameID] = snapshot
                return snapshot
            }
        }
    }

    nonisolated private static func isCancellation(_ error: any Error) -> Bool {
        if case LauncherError.cancelled = launcherError(error) { return true }
        return false
    }

    nonisolated private static func privateServerPath(_ url: URL?) throws -> String? {
        guard let url else { return nil }
        guard url.isFileURL else { throw LauncherError.unsafePath("Private server paths must be files") }
        return url.standardizedFileURL.path
    }

    /// Saves run in request order. Each one edits what is on disk, so a rejected
    /// change leaves the saved settings alone. The next launch reads them, so a
    /// running game doesn't block editing.
    private func savePrivateServerSettings(gameID: String, field: PrivateServerSettingField,
        _ change: @escaping @Sendable (inout PrivateServerSettings) throws -> Void) {
        guard Self.supportsPrivateServer(gameID: gameID) else { return }
        let previous = privateServerTasks[gameID], store = privateServerStore, revision = UUID()
        privateServerRevisions[gameID] = revision
        privateServerBusy.insert(gameID)
        privateServerErrors[gameID] = nil
        privateServerTasks[gameID] = Task { [weak self] in
            await previous?.value
            do {
                let saved = try await BlockingIO.run {
                    var settings: PrivateServerSettings
                    do { settings = try store.load(game: gameID) }
                    catch { throw PrivateServerSettingsLoadFailure(underlying: error) }
                    try change(&settings)
                    try store.save(settings, for: gameID)
                    return settings
                }
                self?.privateServerSettings[gameID] = saved
                // Only this field: another field's failed save still stands.
                self?.privateServerFailedFields[gameID]?.remove(field)
                self?.privateServerSettingsCorrupt.remove(gameID)
            } catch {
                let loadFailure = error as? PrivateServerSettingsLoadFailure
                let message = (error as? PrivateServerInputError)?.message
                    ?? launcherError(loadFailure?.underlying ?? error).userMessage
                self?.privateServerErrors[gameID] = message
                // Unreadable settings offer Reset right away, without a refresh.
                if let loadFailure, !Self.isCancellation(loadFailure.underlying) {
                    self?.privateServerSettingsCorrupt.insert(gameID)
                }
                // Rejected input leaves the saved settings intact and valid. Any
                // other failure leaves what the next launch would read uncertain.
                if !(error is PrivateServerInputError) { self?.privateServerFailedFields[gameID, default: []].insert(field) }
            }
            guard let self, self.privateServerRevisions[gameID] == revision else { return }
            self.privateServerBusy.remove(gameID)
            self.privateServerTasks[gameID] = nil
        }
    }
}
