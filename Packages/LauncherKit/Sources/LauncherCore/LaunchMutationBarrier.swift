// SPDX-License-Identifier: GPL-3.0-only
// MacGacha — https://github.com/deruta74/MacGacha — see LICENSE and NOTICE (additional term under GPL section 7(b)).
import Foundation

/// Presence, not successful decoding, establishes outstanding launch ownership.
/// Call under game session exclusion or exclusive runtime component pins.
public enum LaunchMutationBarrier {
    public static func requireNoJournal(paths: AppPaths, game: String) throws {
        do {
            let fs = try ContainedFileSystem(root: paths.root)
            let path = try SafeRelativePath("Games/\(SafeIdentifier(game).rawValue)/launch-session.json")
            guard try fs.itemType(at: path, allowingLeafSymlink: true) == nil else {
                throw LauncherError.busy("Launch recovery is required")
            }
        } catch { throw LauncherError.busy("Launch recovery is required") }
    }
    public static func requireNoMove(paths: AppPaths, game: String) throws {
        let fs = try ContainedFileSystem(root: paths.root)
        let path = try SafeRelativePath("Games/\(SafeIdentifier(game).rawValue)/move-journal.json")
        guard try fs.itemType(at: path, allowingLeafSymlink: true) == nil else {
            throw LauncherError.busy("Move recovery is required")
        }
    }
    public static func requireNoSandbox(paths: AppPaths, game: String) throws {
        let fs = try ContainedFileSystem(root: paths.root)
        let path = try SafeRelativePath("Games/\(SafeIdentifier(game).rawValue)/sandbox-journal.json")
        guard try fs.itemType(at: path, allowingLeafSymlink: true) == nil else {
            throw LauncherError.busy("Sandbox recovery is required")
        }
    }
    public static func requireNoJournals(paths: AppPaths) throws {
        do {
            let fs = try ContainedFileSystem(root: paths.root)
            guard try fs.itemType(at: SafeRelativePath("Games")) != nil else { return }
            for entry in try fs.contentsOfDirectory(at: SafeRelativePath("Games")) {
                guard try fs.itemType(at: entry, allowingLeafSymlink: true) == .directory else {
                    // Ordinary operation lock files are not game directories.
                    if try fs.itemType(at: entry, allowingLeafSymlink: true) == .regularFile { continue }
                    throw LauncherError.busy("Launch recovery is required")
                }
                try requireNoJournal(paths: paths, game: entry.components.last!)
                try requireNoSandbox(paths: paths, game: entry.components.last!)
            }
        } catch { throw LauncherError.busy("Launch recovery is required") }
    }

    /// The install roots of every outstanding launch journal except `game`'s,
    /// so a folder a launch hides files in can't be claimed by another edition.
    /// A private server launch may use a folder no game record names. Any
    /// unreadable or unexpected journal fails closed.
    public static func activeLaunchLocations(paths: AppPaths, excluding game: String? = nil) throws -> [URL] {
        try activeLaunchLocations(gamesDirectory: paths.games, excluding: game)
    }

    public static func activeLaunchLocations(gamesDirectory: URL, excluding game: String? = nil) throws -> [URL] {
        struct Located: Decodable { let installRoot: URL }
        return try scanJournals(gamesDirectory: gamesDirectory, excluding: game, named: "launch-session.json",
            maxBytes: 1 << 20, failure: "Launch recovery is required") { _, data in
            let located = try JSONDecoder().decode(Located.self, from: data)
            guard located.installRoot.isFileURL, located.installRoot.path.hasPrefix("/"),
                !located.installRoot.path.utf8.contains(0) else { throw LauncherError.busy("Launch recovery is required") }
            return [located.installRoot.standardizedFileURL]
        }
    }

    /// Walks every other edition's journal named `name` under the games
    /// directory and collects the folders `locations` reads from it. A journal
    /// or game directory deleted mid-scan was finished cleanly and is skipped.
    /// Cancellation propagates as `LauncherError.cancelled`; every other
    /// unreadable, linked or corrupt entry fails closed with `busy(failure)`.
    /// Synchronous filesystem I/O: BlockingIO only.
    public static func scanJournals(gamesDirectory: URL, excluding game: String?, named name: String, maxBytes: Int,
        failure: String, _ locations: (_ game: String, _ data: Data) throws -> [URL]) throws -> [URL] {
        do {
            let games = gamesDirectory.standardizedFileURL
            let fs = try ContainedFileSystem(root: games.deletingLastPathComponent())
            let directory = try SafeRelativePath(games.lastPathComponent)
            guard let rootType = try fs.itemType(at: directory, allowingLeafSymlink: true) else { return [] }
            guard rootType == .directory else { throw LauncherError.busy(failure) }
            var result: [URL] = []
            for entry in try fs.contentsOfDirectory(at: directory) {
                try Task.checkCancellation()
                let entryName = entry.components.last!
                switch try fs.itemType(at: entry, allowingLeafSymlink: true) {
                case .directory: break
                // Ordinary operation lock files are not game directories.
                case .regularFile: continue
                // Removed since the listing.
                case nil: continue
                default: throw LauncherError.busy(failure)
                }
                if entryName == game { continue }
                let journal = try SafeRelativePath("\(directory)/\(entryName)/\(name)")
                guard let type = try fs.itemType(at: journal, allowingLeafSymlink: true) else { continue }
                guard type == .regularFile else { throw LauncherError.busy(failure) }
                let data: Data
                do { data = try fs.readFile(at: journal, maxBytes: maxBytes) }
                catch {
                    try Task.checkCancellation()
                    // Deleted between the type check and the read: recovery finished.
                    if try fs.itemType(at: journal, allowingLeafSymlink: true) == nil { continue }
                    throw error
                }
                result += try locations(entryName, data)
            }
            return result
        } catch is CancellationError {
            throw LauncherError.cancelled
        } catch LauncherError.cancelled {
            throw LauncherError.cancelled
        } catch {
            if Task.isCancelled { throw LauncherError.cancelled }
            throw LauncherError.busy(failure)
        }
    }
}
