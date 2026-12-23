// SPDX-License-Identifier: GPL-3.0-only
// MacGacha — https://github.com/deruta74/MacGacha — see LICENSE and NOTICE (additional term under GPL section 7(b)).
import Darwin
import Foundation
import LauncherCore

/// Write-ahead state for the one patch DLL placed in a private server prefix's system32.
public struct PrivateServerPatchRecord: Codable, Equatable, Sendable {
    public enum State: String, Codable, Sendable { case planned, staged, placed }
    public enum HideState: String, Codable, Sendable { case planned, hidden }

    /// A stock DLL renamed in place to `hiddenName` while the patch is installed.
    public struct OriginalEntry: Codable, Equatable, Sendable {
        public let hiddenName: String
        public let identity: FileSystemIdentity
        package let stamp: ContainedFileSystem.ClaimStamp
        public let sha256: Digest
        public var state: HideState
    }

    public let prefix: URL
    public let sessionID: UUID
    public let fileName: String
    public let dllStem: String
    public let size: Int64
    public let sha256: Digest
    public let stageName: String
    /// A replaced prefix or system32 is never mistaken for the one we changed.
    package let prefixIdentity: FileSystemIdentity
    package let system32Identity: FileSystemIdentity
    public var removalArea: FileSystemIdentity?
    public var placedIdentity: FileSystemIdentity?
    public var original: OriginalEntry?
    public var state: State

    package static let system32Path = "drive_c/windows/system32"
    package static let marker = ".macgacha-ps-"
    package static func stageName(_ name: String, sessionID: UUID) -> String { name + marker + "stage-" + sessionID.uuidString }
    package static func hiddenName(_ name: String, sessionID: UUID) -> String { name + marker + "orig-" + sessionID.uuidString }
    package static func removalAreaName(sessionID: UUID) -> String { marker + "rm-" + sessionID.uuidString }

    /// Structural validation only; never touches disk. Restore calls this before
    /// trusting any persisted ownership claim.
    public func validate(prefix expectedPrefix: URL, sessionID expectedSession: UUID) throws {
        func fail(_ reason: String) -> LauncherError { .journalCorrupt("Private server patch record: " + reason) }
        guard sessionID == expectedSession else { throw fail("belongs to another session") }
        guard NativeProxyRecord.isCanonicalDirectory(prefix),
            prefix.path == expectedPrefix.standardizedFileURL.path else { throw fail("prefix mismatch") }
        guard let name = PrivateServerPatchName.parse(fileName: fileName), name.stem == dllStem,
            stageName == Self.stageName(fileName, sessionID: sessionID),
            size >= 0, size <= PrivateServerPatchFiles.maximumDLLBytes, sha256.algorithm == .sha256 else {
            throw fail("invalid patch entry")
        }
        guard (state == .planned) == (placedIdentity == nil) else { throw fail("inconsistent staging state") }
        if let original {
            guard original.hiddenName == Self.hiddenName(fileName, sessionID: sessionID),
                original.sha256.algorithm == .sha256, original.stamp.size >= 0, original.stamp.links == 1,
                original.stamp.kind == UInt32(S_IFREG), original.stamp.inode == original.identity.inode else {
                throw fail("invalid original entry")
            }
            guard state == .planned || original.state == .hidden else { throw fail("staged before the original was hidden") }
            guard placedIdentity != original.identity else { throw fail("patch claims the original inode") }
        }
        // Nothing is mutated before the removal area is recorded.
        guard removalArea != nil || (state == .planned && original?.state != .hidden) else {
            throw fail("mutation without a removal area")
        }
    }
}

/// Additive launch-journal state for one private server session.
public struct PrivateServerSessionRecord: Codable, Equatable, Sendable {
    public let dispatchURL: String
    public var serverProcess: ProcessIdentity?
    public var serverProcessGroupID: Int32?
    /// Durable before the server is spawned and until it is ready, so a crash at
    /// any point leaves a record that recovery must resolve by scanning for the
    /// session's environment marker. nil is never encoded.
    public var serverLaunchPending: Bool?
    public var patchFile: PrivateServerPatchRecord?
    public var customInstallRoot: URL?
    /// The user's server folder, recorded before the spawn so recovery can treat
    /// an unreadable process running from it as possibly ours. nil is never encoded.
    public var serverDirectory: URL?
    /// The folder of the resolved server executable when it lies outside the
    /// server folder and outside shared system command folders (a .NET SDK, for
    /// example). Recorded before the spawn, so recovery after a launcher restart
    /// still treats an unreadable process running from it as possibly ours.
    /// nil is never encoded.
    public var serverExecutableRoot: URL?

    public init(dispatchURL: String, serverProcess: ProcessIdentity? = nil, serverProcessGroupID: Int32? = nil,
        serverLaunchPending: Bool? = nil, patchFile: PrivateServerPatchRecord? = nil, customInstallRoot: URL? = nil,
        serverDirectory: URL? = nil, serverExecutableRoot: URL? = nil) {
        self.dispatchURL = dispatchURL; self.serverProcess = serverProcess
        self.serverProcessGroupID = serverProcessGroupID; self.serverLaunchPending = serverLaunchPending
        self.patchFile = patchFile
        self.customInstallRoot = customInstallRoot
        self.serverDirectory = serverDirectory
        self.serverExecutableRoot = serverExecutableRoot
    }

    /// A server may still be running: the journal must stay until it is stopped.
    public var ownsServer: Bool { serverProcess != nil || serverLaunchPending == true }

    public func validate(prefix: URL, sessionID: UUID) throws {
        func fail(_ reason: String) -> LauncherError { .journalCorrupt("Private server record: " + reason) }
        do { _ = try PrivateServerEndpoint(parsing: dispatchURL) }
        catch { throw fail("invalid dispatch address") }
        if let serverProcess, serverProcess.pid <= 1 { throw fail("invalid server process") }
        // A recorded group is signalled with kill(-pgid): it must be the spawned
        // leader's own group, never 0, 1 or an unrelated number.
        if let serverProcessGroupID {
            guard serverProcessGroupID > 1, serverProcessGroupID == serverProcess?.pid else { throw fail("invalid server process group") }
        }
        if let customInstallRoot {
            guard customInstallRoot.isFileURL, customInstallRoot.path.hasPrefix("/"),
                !customInstallRoot.path.utf8.contains(0) else { throw fail("invalid custom install folder") }
        }
        if let serverDirectory {
            guard serverDirectory.isFileURL, serverDirectory.path.hasPrefix("/"),
                !serverDirectory.path.utf8.contains(0) else { throw fail("invalid server folder") }
        }
        if let serverExecutableRoot {
            guard serverExecutableRoot.isFileURL, serverExecutableRoot.path.hasPrefix("/"),
                !serverExecutableRoot.path.utf8.contains(0) else { throw fail("invalid server executable folder") }
        }
        try patchFile?.validate(prefix: prefix, sessionID: sessionID)
    }
}

public enum PrivateServerPatchRestoreOutcome: Equatable, Sendable {
    /// Every owned entry is resolved and `persist(nil)` succeeded.
    case clean
    /// Something at an owned or expected name is not ours. It and any hidden
    /// original are retained; the record stays owned for a later retry.
    case conflict(retained: [String])
    /// An I/O, journal or validation failure. The record stays owned; retry later.
    case pending(reason: String)
}

public enum PrivateServerPatchError: Error, Equatable, Sendable {
    /// Read-only preflight refused; nothing was changed.
    case preflight(String)
    /// A record is already owned; restore it first.
    case busy
}

/// Explicit process-death seams for tests; no production environment switches.
package enum PrivateServerPatchStep: String, Sendable, CaseIterable {
    case afterPlanPersist, afterAreaCreate, afterAreaPersist, beforeHideRename, afterHideRename, afterHidePersist
    case beforeStageCreate, afterStageCreate, afterStagePersist, beforePublish, afterPublish, afterPlacePersist
    case afterQuarantine, afterFileRemove, beforeOriginalRestore, afterOriginalRestore, afterAreaRemove, beforeClear
    package static let placeSteps: [Self] = [.afterPlanPersist, .afterAreaCreate, .afterAreaPersist, .beforeHideRename,
        .afterHideRename, .afterHidePersist, .beforeStageCreate, .afterStageCreate, .afterStagePersist,
        .beforePublish, .afterPublish, .afterPlacePersist]
    package static let restoreSteps: [Self] = [.afterQuarantine, .afterFileRemove, .beforeOriginalRestore,
        .afterOriginalRestore, .afterAreaRemove, .beforeClear]
}

/// Write-ahead transaction for the private server patch DLL, following the
/// `NativeProxyFiles` contract. Synchronous I/O: run through BlockingIO.run while
/// holding session/prefix ownership, with no Wine process using the prefix.
///
/// * `place` requires `record == nil`. Preflight is read-only. `persist` is called
///   with the plan before the first mutation and again after recorded mutations.
///   A later throw leaves `record` non-nil: keep it durable and call `restore`.
/// * `persist` must durably write (or, for `nil`, clear) the record before returning.
/// * `restore` is idempotent and location-driven, so it is correct with either the
///   newest or the previous persisted record. `.clean` means `record` was cleared.
public struct PrivateServerPatchFiles: Sendable {
    public typealias Persist = (PrivateServerPatchRecord?) throws -> Void
    static let maximumDLLBytes: Int64 = 64 << 20

    private let fileOps: any FileOps
    private let hook: @Sendable (PrivateServerPatchStep) throws -> Void

    public init() { self.init(fileOps: SystemFileOps()) }
    /// `hook` throwing at a step models process death at that boundary.
    package init(fileOps: any FileOps = SystemFileOps(), hook: @escaping @Sendable (PrivateServerPatchStep) throws -> Void = { _ in }) {
        self.fileOps = fileOps; self.hook = hook
    }

    // MARK: Place

    public func place(sourceDLL: URL, prefix: URL, sessionID: UUID,
        record: inout PrivateServerPatchRecord?, persist: Persist) throws {
        guard record == nil else { throw PrivateServerPatchError.busy }
        let plan = try preflight(sourceDLL: sourceDLL, prefix: prefix, sessionID: sessionID)
        var current = plan.record
        func commit(_ step: PrivateServerPatchStep) throws {
            record = current
            try persist(current)
            try hook(step)
        }
        try commit(.afterPlanPersist)
        let system32 = plan.system32

        // The private removal area comes first, so every later mutation has a
        // recorded place where owned entries are claimed before unlinking.
        let areaName = PrivateServerPatchRecord.removalAreaName(sessionID: sessionID)
        try system32.withRootDirectoryDescriptor { fd in
            guard mkdirat(fd, areaName, 0o700) == 0 else {
                throw LauncherError.fileSystemFailure("Cannot create the patch removal area", code: errno)
            }
            try system32.fileOps.synchronize(fd, durable: false)
        }
        guard let area = try system32.pinDirectoryIfPresent(at: path(areaName)), try Self.isPrivate(area) else {
            throw LauncherError.io("The patch removal area changed after creation")
        }
        current.removalArea = try area.rootIdentity()
        try hook(.afterAreaCreate)
        try commit(.afterAreaPersist)

        if let original = current.original {
            try hook(.beforeHideRename)
            try system32.withClaimedFile(at: path(current.fileName), maximumBytes: Self.maximumDLLBytes) { claim in
                guard Self.matches(claim.stamp, claim.sha256, original) else {
                    throw LauncherError.io("The stock DLL changed before hiding")
                }
                guard try claim.move(to: path(original.hiddenName), in: system32) else {
                    throw LauncherError.io("The hidden stock DLL could not be verified")
                }
            }
            try hook(.afterHideRename)
            current.original?.state = .hidden
            try commit(.afterHidePersist)
        }

        try hook(.beforeStageCreate)
        guard let owned = try system32.createOwnedFile(at: path(current.stageName)) else {
            throw LauncherError.io("The patch stage name is already in use")
        }
        try hook(.afterStageCreate)
        // The identity is durable before any byte is written, so an unrecorded
        // stage is always empty.
        current.placedIdentity = Self.identity(inode: owned.identity.inode, in: current.system32Identity)
        current.state = .staged
        try commit(.afterStagePersist)
        // A hard-linked source is shared with an unknown name: refuse it.
        try plan.source.withClaimedFile(at: path(current.fileName), maximumBytes: Self.maximumDLLBytes) { source in
            guard source.stamp.size == current.size, source.sha256 == current.sha256 else {
                throw LauncherError.io("The patch DLL changed while it was being installed")
            }
            try source.copyBytes(to: owned)
        }
        try owned.fullSync()
        try hook(.beforePublish)
        try owned.withClaim { staged in
            guard staged.stamp.size == current.size, staged.sha256 == current.sha256 else {
                throw LauncherError.io("The staged patch does not match its source")
            }
            guard try staged.move(to: path(current.fileName), in: system32) else {
                throw LauncherError.io("The placed patch could not be verified")
            }
        }
        try hook(.afterPublish)
        current.state = .placed
        try commit(.afterPlacePersist)
    }

    // MARK: Restore

    public func restore(prefix: URL, sessionID: UUID, record: inout PrivateServerPatchRecord?,
        persist: Persist) -> PrivateServerPatchRestoreOutcome {
        guard let current = record else { return .clean }
        do { try current.validate(prefix: prefix, sessionID: sessionID) }
        catch { return .pending(reason: "\(error)") }
        let system32: ContainedFileSystem
        do {
            let prefixFS = try ContainedFileSystem(root: current.prefix, fileOps: fileOps,
                expectedRootIdentity: current.prefixIdentity).pinRoot()
            guard let pinned = try prefixFS.pinDirectoryIfPresent(at: path(PrivateServerPatchRecord.system32Path)),
                try pinned.rootIdentity() == current.system32Identity else { return .conflict(retained: ["system32"]) }
            system32 = pinned
        } catch LauncherError.io(let message) where message == "install folder was replaced" {
            return .conflict(retained: ["prefix"])
        } catch {
            return .pending(reason: "\(error)")
        }

        do {
            var conflicts: [String] = []
            let area = try openArea(current, in: system32)
            if case .unavailable(let item) = area { conflicts.append(item) }
            // Persisted states never replace reconciling the actual owned names.
            if case .conflict(let item) = try removeStage(current, area: area, in: system32) { conflicts.append(item) }
            var vacated = true
            if case .conflict(let item) = try removePlaced(current, area: area, in: system32) {
                conflicts.append(item); vacated = false
            }
            try hook(.afterFileRemove)
            if let original = current.original {
                // An original returns only to a name we have vacated ourselves.
                if !vacated {
                    conflicts.append(original.hiddenName)
                } else if case .conflict(let item) = try restoreOriginal(original, name: current.fileName, in: system32) {
                    conflicts.append(item)
                } else {
                    try hook(.afterOriginalRestore)
                }
            }
            guard conflicts.isEmpty else { return .conflict(retained: conflicts) }
            // Clean only once nothing remains in the private area.
            if case .owned(let areaFS, let areaName) = area {
                let listing = try areaFS.contentsOfRootDirectoryReportingInvalid()
                let leftover = listing.paths.map { areaName + "/" + $0.description } + listing.invalid.map { areaName + "/" + $0 }
                guard leftover.isEmpty else { return .conflict(retained: leftover) }
                // rmdir refuses a directory that gained an entry in the meantime.
                try system32.removeEmptyDirectory(at: path(areaName))
                guard try system32.entryStamp(at: path(areaName)) == nil else { return .conflict(retained: [areaName]) }
                try hook(.afterAreaRemove)
            }
            try hook(.beforeClear)
            try persist(nil)
            record = nil
            return .clean
        } catch {
            return .pending(reason: "The private server patch could not be fully removed: \(error)")
        }
    }

    // MARK: Preflight (read-only)

    private struct Plan {
        let record: PrivateServerPatchRecord
        let system32: ContainedFileSystem
        let source: ContainedFileSystem
    }

    private func preflight(sourceDLL: URL, prefix: URL, sessionID: UUID) throws -> Plan {
        func reject(_ reason: String) -> PrivateServerPatchError { .preflight(reason) }
        guard NativeProxyRecord.isCanonicalDirectory(prefix) else { throw reject("The prefix path must be absolute and standardized") }
        guard sourceDLL.isFileURL, sourceDLL.path.hasPrefix("/"),
            let name = PrivateServerPatchName.parse(fileName: sourceDLL.lastPathComponent) else {
            throw reject("The patch must be a .dll file with a simple name")
        }
        let source = try ContainedFileSystem(root: sourceDLL.deletingLastPathComponent(), fileOps: fileOps).pinRoot()
        guard let sourceStamp = try source.entryStamp(at: path(name.fileName)), sourceStamp.kind == UInt32(S_IFREG),
            sourceStamp.links == 1, sourceStamp.size <= Self.maximumDLLBytes else {
            throw reject("The patch must be a regular, single-link file of at most 64 MiB")
        }
        let (size, sha256) = try source.withClaimedFile(at: path(name.fileName),
            maximumBytes: Self.maximumDLLBytes) { ($0.stamp.size, $0.sha256) }

        let prefixFS = try ContainedFileSystem(root: prefix, fileOps: fileOps).pinRoot()
        let pinned: ContainedFileSystem?
        do { pinned = try prefixFS.pinDirectoryIfPresent(at: path(PrivateServerPatchRecord.system32Path)) }
        catch LauncherError.unsafePath(_) { throw reject("system32 or one of its parents is not a real directory") }
        guard let system32 = pinned else { throw reject("The prefix has no system32 directory") }
        let system32Identity = try system32.rootIdentity()

        // Any entry of an earlier transaction, or a name Wine would resolve to
        // ours under another casing, fails closed.
        let fold = { (value: String) in value.folding(options: .caseInsensitive, locale: Locale(identifier: "en_US_POSIX")) }
        let folded = fold(name.fileName)
        for entry in try system32.contentsOfRootDirectoryReportingInvalid().paths {
            let existing = entry.components.last!
            if fold(existing).contains(PrivateServerPatchRecord.marker) {
                throw reject("An unfinished private server patch transaction is present in system32")
            }
            if fold(existing) == folded, existing != name.fileName { throw reject("system32 contains a differently cased \(existing)") }
        }

        var original: PrivateServerPatchRecord.OriginalEntry?
        if let stamp = try system32.entryStamp(at: path(name.fileName)) {
            guard stamp.kind == UInt32(S_IFREG) else { throw reject("system32 \(name.fileName) is not a regular file") }
            guard stamp.links == 1, stamp.size <= Self.maximumDLLBytes else {
                throw reject("system32 \(name.fileName) is hard-linked or too large")
            }
            original = try system32.withClaimedFile(at: path(name.fileName), maximumBytes: Self.maximumDLLBytes) { claim in
                .init(hiddenName: PrivateServerPatchRecord.hiddenName(name.fileName, sessionID: sessionID),
                    identity: Self.identity(inode: claim.stamp.inode, in: system32Identity),
                    stamp: claim.stamp, sha256: claim.sha256, state: .planned)
            }
        }
        let record = PrivateServerPatchRecord(prefix: prefix, sessionID: sessionID, fileName: name.fileName,
            dllStem: name.stem, size: size, sha256: sha256,
            stageName: PrivateServerPatchRecord.stageName(name.fileName, sessionID: sessionID),
            prefixIdentity: try prefixFS.rootIdentity(), system32Identity: system32Identity,
            removalArea: nil, placedIdentity: nil, original: original, state: .planned)
        try record.validate(prefix: prefix, sessionID: sessionID)
        return Plan(record: record, system32: system32, source: source)
    }

    // MARK: Restore steps

    private enum Resolution { case resolved, conflict(String) }

    /// Where owned entries are claimed before unlinking.
    private enum Area {
        case absent
        /// Present but foreign or not owner-only: retained untouched.
        case unavailable(String)
        case owned(ContainedFileSystem, name: String)
    }

    private typealias Ownership = (_ directory: ContainedFileSystem, _ name: SafeRelativePath) throws -> Bool

    private func openArea(_ record: PrivateServerPatchRecord, in system32: ContainedFileSystem) throws -> Area {
        let name = PrivateServerPatchRecord.removalAreaName(sessionID: record.sessionID)
        guard let stamp = try system32.entryStamp(at: path(name)) else { return .absent }
        guard stamp.kind == UInt32(S_IFDIR), let pinned = try system32.pinDirectoryIfPresent(at: path(name)),
            try Self.isPrivate(pinned) else { return .unavailable(name) }
        if let expected = record.removalArea {
            guard try pinned.rootIdentity() == expected else { return .unavailable(name) }
        } else {
            // Death between mkdir and the journal write. An empty owner-only
            // directory under this session's name holds nothing to lose.
            let listing = try pinned.contentsOfRootDirectoryReportingInvalid()
            guard listing.paths.isEmpty, listing.invalid.isEmpty else { return .unavailable(name) }
        }
        return .owned(pinned, name: name)
    }

    private func removeStage(_ record: PrivateServerPatchRecord, area: Area, in system32: ContainedFileSystem) throws -> Resolution {
        let identity = record.placedIdentity
        // A recorded stage may be a partial copy, so its inode identifies it.
        // An unrecorded one is ours only while empty (nothing was written yet).
        return try remove(record.stageName, key: "stage", area: area, in: system32, isOwned: { directory, name in
            guard let stamp = try directory.entryStamp(at: name), stamp.kind == UInt32(S_IFREG), stamp.links == 1 else { return false }
            if let identity { return stamp.inode == identity.inode }
            return stamp.size == 0
        })
    }

    /// The public name is removed only when it holds our inode with our bytes.
    private func removePlaced(_ record: PrivateServerPatchRecord, area: Area, in system32: ContainedFileSystem) throws -> Resolution {
        // Without a durable identity nothing was ever published.
        guard let identity = record.placedIdentity else { return .resolved }
        let original = record.original
        return try remove(record.fileName, key: "file", area: area, in: system32, isOwned: { directory, name in
            guard let stamp = try directory.entryStamp(at: name), stamp.kind == UInt32(S_IFREG), stamp.links == 1,
                stamp.inode == identity.inode, stamp.size == record.size else { return false }
            return try directory.withClaimedFile(at: name, maximumBytes: Self.maximumDLLBytes) { $0.sha256 == record.sha256 }
        }, keepPublic: { stamp in
            // Already restored (or never hidden); the original step verifies it.
            stamp.inode == original?.identity.inode
        })
    }

    /// Claim-then-unlink: the public entry is renamed exclusively into the private
    /// area only when owned, re-identified there, and only then unlinked.
    private func remove(_ name: String, key: String, area: Area, in system32: ContainedFileSystem,
        isOwned: Ownership, keepPublic: (ContainedFileSystem.ClaimStamp) -> Bool = { _ in false }) throws -> Resolution {
        // Settle any leftover of an interrupted removal first.
        if case .owned(let areaFS, let areaName) = area, case .conflict(let item) = try settle(key, publicName: name,
            area: areaFS, areaName: areaName, in: system32, isOwned: isOwned) {
            return .conflict(item)
        }
        let publicPath = try path(name)
        guard let stamp = try system32.entryStamp(at: publicPath) else { return .resolved }
        if keepPublic(stamp) { return .resolved }
        guard case .owned(let areaFS, let areaName) = area, try isOwned(system32, publicPath) else { return .conflict(name) }
        guard try system32.quarantineEntry(at: publicPath, to: path(key), in: areaFS, matching: stamp, didMove: { _ in }) else {
            return .conflict(name)
        }
        try hook(.afterQuarantine)
        return try settle(key, publicName: name, area: areaFS, areaName: areaName, in: system32, isOwned: isOwned)
    }

    /// Unlinks `key` from the pinned private area only if it is verified as ours.
    /// A foreign object is handed back exclusively, never deleted.
    private func settle(_ key: String, publicName: String, area: ContainedFileSystem, areaName: String,
        in system32: ContainedFileSystem, isOwned: Ownership) throws -> Resolution {
        let keyPath = try path(key)
        guard let stamp = try area.entryStamp(at: keyPath) else { return .resolved }
        if try isOwned(area, keyPath) {
            try area.withRootDirectoryDescriptor { fd in
                try area.fileOps.unlink(key, in: fd, isDirectory: false)
                try area.fileOps.synchronize(fd, durable: false)
            }
            return .resolved
        }
        let returned = (try? area.quarantineEntry(at: keyPath, to: path(publicName), in: system32, matching: stamp,
            didMove: { _ in })) ?? false
        return .conflict(returned ? publicName : areaName + "/" + key)
    }

    /// Returns the recorded original into its vacant name, verifying by rehash.
    private func restoreOriginal(_ original: PrivateServerPatchRecord.OriginalEntry, name: String,
        in system32: ContainedFileSystem) throws -> Resolution {
        let hidden = try path(original.hiddenName), target = try path(name)
        guard let hiddenStamp = try system32.entryStamp(at: hidden) else {
            // Restored before a crash, or never hidden: verify it in place.
            guard let stamp = try system32.entryStamp(at: target), stamp.kind == UInt32(S_IFREG), stamp.links == 1,
                try system32.withClaimedFile(at: target, maximumBytes: Self.maximumDLLBytes,
                    { Self.matches($0.stamp, $0.sha256, original) }) else { return .conflict(name) }
            try system32.synchronizeAncestors(of: target)
            return .resolved
        }
        guard hiddenStamp.kind == UInt32(S_IFREG), hiddenStamp.links == 1,
            try system32.entryStamp(at: target) == nil else { return .conflict(original.hiddenName) }
        return try system32.withClaimedFile(at: hidden, maximumBytes: Self.maximumDLLBytes) { claim in
            guard Self.matches(claim.stamp, claim.sha256, original) else { return .conflict(original.hiddenName) }
            try hook(.beforeOriginalRestore)
            guard try claim.move(to: target, in: system32) else { return .conflict(name) }
            return .resolved
        }
    }

    // MARK: Identity

    /// Device numbers can change across remounts, so compare the inode here. The
    /// volume is covered by the recorded system32 identity.
    private static func matches(_ stamp: ContainedFileSystem.ClaimStamp, _ sha256: Digest,
        _ original: PrivateServerPatchRecord.OriginalEntry) -> Bool {
        stamp.inode == original.identity.inode && stamp.kind == original.stamp.kind && stamp.size == original.stamp.size
            && stamp.mtimeSeconds == original.stamp.mtimeSeconds && stamp.mtimeNanos == original.stamp.mtimeNanos
            && stamp.links == 1 && sha256 == original.sha256
    }

    /// Every entry below system32 shares its volume.
    private static func identity(inode: UInt64, in directory: FileSystemIdentity) -> FileSystemIdentity {
        switch directory.volume {
        case .uuid(let uuid): FileSystemIdentity(volumeUUID: uuid, device: 0, inode: inode)
        case .device(let device): FileSystemIdentity(volumeUUID: nil, device: device, inode: inode)
        }
    }

    private static func isPrivate(_ fs: ContainedFileSystem) throws -> Bool {
        try fs.withRootDirectoryDescriptor { fd in
            var info = stat()
            guard fstat(fd, &info) == 0 else { throw LauncherError.io("Cannot inspect the patch removal area") }
            return info.st_mode & S_IFMT == S_IFDIR && info.st_uid == geteuid() && info.st_mode & 0o777 == 0o700
        }
    }

    private func path(_ raw: String) throws -> SafeRelativePath { try SafeRelativePath(raw) }
}
