// SPDX-License-Identifier: GPL-3.0-only
// MacGacha — https://github.com/deruta74/MacGacha — see LICENSE and NOTICE (additional term under GPL section 7(b)).
import Foundation
import LauncherCore
import RuntimeManager

/// Fork launch modes, for bug reports only. Never compared as a changed setting
/// and never restored by a retry.
public struct LaunchModes: Codable, Equatable, Sendable {
    /// Nil when the attempt never got far enough to know.
    public var mods: Bool?
    /// Encoded only when on, so official journals never mention it.
    public var privateServer: Bool

    public init(mods: Bool? = nil, privateServer: Bool = false) { self.mods = mods; self.privateServer = privateServer }

    private enum CodingKeys: String, CodingKey { case mods, privateServer }
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        mods = try container.decodeIfPresent(Bool.self, forKey: .mods)
        privateServer = try container.decodeIfPresent(Bool.self, forKey: .privateServer) ?? false
    }
    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encodeIfPresent(mods, forKey: .mods)
        if privateServer { try container.encode(true, forKey: .privateServer) }
    }
}

/// Local launch evidence, never inferred from log text or exported in diagnostics.
public struct LaunchConfiguration: Codable, Equatable, Sendable {
    public let gameBuild: String
    public let gameBuildID: String?
    public let bundleID: String
    public let runtimeProfileID: String
    public let runtimeDigest: Digest
    public let componentIDs: [String]
    public let compatibilityComponentIDs: [ComponentKind: String]
    public let recipeVersion: Int
    public let settings: LaunchSettings
    public let gameModeEnabled: Bool?
    public let environment: LaunchEnvironment?
    public internal(set) var modes: LaunchModes?

    public init(gameBuild: String, gameBuildID: String? = nil, bundleID: String, runtimeProfileID: String, runtimeDigest: Digest,
        componentIDs: [String], compatibilityComponentIDs: [ComponentKind: String], recipeVersion: Int, settings: LaunchSettings, gameModeEnabled: Bool? = nil, environment: LaunchEnvironment? = nil,
        modes: LaunchModes? = nil) {
        self.gameBuild = gameBuild; self.gameBuildID = gameBuildID; self.bundleID = bundleID; self.runtimeProfileID = runtimeProfileID
        self.runtimeDigest = runtimeDigest; self.componentIDs = componentIDs.sorted()
        self.compatibilityComponentIDs = compatibilityComponentIDs; self.recipeVersion = recipeVersion; self.settings = settings; self.gameModeEnabled = gameModeEnabled
        self.environment = environment; self.modes = modes
    }
    init(gameBuild: String, gameBuildID: String? = nil, selection: LaunchRuntimeSelection, recipeVersion: Int, settings: LaunchSettings, requiredComponents: [ComponentKind]? = nil, gameModeEnabled: Bool? = nil, environment: LaunchEnvironment? = nil) {
        self.init(gameBuild: gameBuild, gameBuildID: gameBuildID, bundleID: selection.bundle.id.rawValue, runtimeProfileID: selection.runtimeProfileID,
            runtimeDigest: selection.bundle.digest, componentIDs: selection.componentIDs,
            compatibilityComponentIDs: selection.compatibilityComponentIDs.filter { requiredComponents?.contains($0.key) ?? true }, recipeVersion: recipeVersion, settings: settings, gameModeEnabled: gameModeEnabled, environment: environment)
    }
    func validate(game: String) throws {
        guard GameDefinition.find(game) != nil, !gameBuild.isEmpty, gameBuild.utf8.count <= 128,
            !gameBuild.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }),
            gameBuildID.map({ !$0.isEmpty && $0.utf8.count <= 128 && !$0.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) }) ?? true,
            recipeVersion > 0, runtimeDigest.algorithm == .sha256, componentIDs.count <= 64,
            !componentIDs.isEmpty, Set(componentIDs).count == componentIDs.count,
            compatibilityComponentIDs.count <= 8 else { throw LauncherError.journalCorrupt("Invalid launch history") }
        for id in [bundleID, runtimeProfileID] + componentIDs + Array(compatibilityComponentIDs.values) { _ = try SafeIdentifier(id) }
        try environment?.validate()
        try settings.validate(for: game)
    }
}

public struct SuccessfulLaunch: Codable, Equatable, Sendable {
    public let sessionID: UUID
    public let endedAt: Date
    public let configuration: LaunchConfiguration
}

public struct LaunchComparison: Equatable, Sendable {
    public enum Change: String, Sendable { case backend, runtime, game, settings, mods }
    public let changes: [Change]
    /// History records no injection state. A recovery retry never injects, so a
    /// modded attempt always differs from the retry in its mods.
    public init(previous: LaunchConfiguration, current: LaunchConfiguration, moddedAttempt: Bool = false) {
        var changes: [Change] = []
        if previous.settings.backend != current.settings.backend { changes.append(.backend) }
        if previous.bundleID != current.bundleID || previous.runtimeProfileID != current.runtimeProfileID || previous.runtimeDigest != current.runtimeDigest ||
            previous.componentIDs != current.componentIDs || previous.compatibilityComponentIDs != current.compatibilityComponentIDs { changes.append(.runtime) }
        if previous.gameBuild != current.gameBuild || previous.gameBuildID != current.gameBuildID { changes.append(.game) }
        var prior = previous.settings; prior.backend = current.settings.backend
        // Retry keeps the active profile, so it cannot undo a profile-only change.
        prior.profileSlot = current.settings.profileSlot
        if prior != current.settings || (previous.gameModeEnabled != nil && current.gameModeEnabled != nil && previous.gameModeEnabled != current.gameModeEnabled) { changes.append(.settings) }
        if moddedAttempt { changes.append(.mods) }
        self.changes = changes
    }
}

/// Payload-free classification. An arbitrary I/O message is never evidence of a cause.
public enum LaunchFailureReason: String, Sendable, Equatable {
    case unknown, process, busy, rosetta, location, runtime, gameFiles, network
    public static func classify(_ error: any Error) -> Self {
        if let error = error as? LaunchConfigurationError {
            switch error { case .runtimeUnavailable, .previousUnavailable: return .runtime; case .gameFilesMissing: return .gameFiles }
        }
        guard let error = error as? LauncherError else { return .unknown }
        switch error {
        case .processSpawnFailed, .processFailed: return .process
        case .busy: return .busy
        case .rosettaMissing, .rosettaInstallerUnavailable: return .rosetta
        case .installVolumeUnavailable: return .location
        default: return .unknown
        }
    }
}

public enum LaunchConfigurationError: Error, Sendable { case runtimeUnavailable, previousUnavailable, gameFilesMissing }

public struct LaunchDiagnosis: Sendable, Equatable {
    public let reason: LaunchFailureReason
    public let previous: SuccessfulLaunch?
    public let attempted: LaunchConfiguration?
    /// A single-use, in-memory capability, revalidated under the ordinary launch locks.
    public let retryID: UUID?
    /// The failed attempt requested mod injection (prepared, or failed while
    /// checking or preparing it).
    public let moddedAttempt: Bool
    /// Known fork modes of an attempt that failed before it had a configuration.
    public internal(set) var modes: LaunchModes?
    public var comparison: LaunchComparison? {
        guard let previous, let attempted else { return nil }
        return LaunchComparison(previous: previous.configuration, current: attempted, moddedAttempt: moddedAttempt)
    }
    public init(reason: LaunchFailureReason, previous: SuccessfulLaunch?, attempted: LaunchConfiguration?, retryID: UUID? = nil, moddedAttempt: Bool = false) {
        self.reason = reason; self.previous = previous; self.attempted = attempted; self.retryID = retryID; self.moddedAttempt = moddedAttempt
    }
}

extension LaunchSession {
    /// Shared with automatic-runtime cleanup: a window or elapsed wall time alone
    /// never establishes that this configuration successfully ran the game.
    func qualifiesSuccessfulLaunch(normal: Bool) -> Bool {
        guard normal, reachedRunning == true, reachedReady == true,
            let seconds = confirmedRunningSeconds else { return false }
        return seconds.isFinite && (120...31_536_000).contains(seconds)
    }
}
