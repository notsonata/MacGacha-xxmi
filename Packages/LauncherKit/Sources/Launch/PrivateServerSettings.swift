// SPDX-License-Identifier: GPL-3.0-only
// MacGacha — https://github.com/deruta74/MacGacha — see LICENSE and NOTICE (additional term under GPL section 7(b)).
import Darwin
import Foundation
import LauncherCore
import RuntimeManager

/// Experimental private server support, limited to Global Honkai: Star Rail.
public enum PrivateServerSupport {
    public static let supportedGameIDs: Set<String> = ["starrail"]
    public static func supports(gameID: String) -> Bool { supportedGameIDs.contains(gameID) }
    /// Private server sessions use a separate prefix so the official one is never touched.
    public static func prefixGameID(for gameID: String) -> String { "ps-\(gameID)" }
    public static let defaultDispatchURL = "http://127.0.0.1:21000"
    /// Publisher domains a dispatch address may never name, exactly or as a subdomain.
    public static let officialDomains = ["starrails.com", "bhsr.com", "hoyoverse.com", "mihoyo.com", "hoyolab.com", "miyoushe.com"]
    static func isOfficial(host: String) -> Bool {
        // Strip every trailing dot: "starrails.com.." must not slip past the suffix match.
        var host = host.lowercased()
        while host.hasSuffix(".") { host.removeLast() }
        return officialDomains.contains { host == $0 || host.hasSuffix("." + $0) }
    }
}

/// A validated dispatch server address: scheme, host and port only.
public struct PrivateServerEndpoint: Equatable, Sendable {
    public let scheme: String
    public let host: String
    public let port: UInt16
    public let normalizedURLString: String
    public var readinessURL: URL { readiness }
    private let readiness: URL

    public init(parsing raw: String) throws {
        // Messages never repeat the input: it could carry credentials.
        let invalid = LauncherError.io("Invalid private server address")
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        // Visible ASCII only, so nothing is percent-decoded or normalized behind the check.
        guard !text.isEmpty, text.unicodeScalars.allSatisfy({ $0.value > 0x20 && $0.value < 0x7f }),
            !text.contains("%"), !text.contains("\\"), let parts = URLComponents(string: text),
            let scheme = parts.scheme?.lowercased(), scheme == "http" || scheme == "https",
            parts.user == nil, parts.password == nil, parts.query == nil, parts.fragment == nil,
            parts.path.isEmpty || parts.path == "/", var host = parts.host?.lowercased(),
            let separator = text.range(of: "://") else { throw invalid }
        if host.hasPrefix("["), host.hasSuffix("]") { host = String(host.dropFirst().dropLast()) }
        let isIPv6 = host.contains(":")
        if isIPv6 {
            var address = in6_addr()
            guard inet_pton(AF_INET6, host, &address) == 1 else { throw invalid }
        } else {
            guard !host.isEmpty, host.utf8.allSatisfy({ (97...122).contains($0) || (48...57).contains($0)
                || $0 == 46 || $0 == 45 || $0 == 95 }) else { throw invalid }
            // One trailing dot names the DNS root; any other empty label
            // ("starrails.com..", "a..b", ".example.com") is refused.
            if host.hasSuffix(".") { host.removeLast() }
            guard !host.isEmpty, !host.split(separator: ".", omittingEmptySubsequences: false).contains(where: \.isEmpty)
            else { throw invalid }
            // The session proxy redirects these domains to the dispatch address,
            // so naming one would point a private session at the official service.
            guard !PrivateServerSupport.isOfficial(host: host) else {
                throw LauncherError.io("The private server address cannot be an official publisher domain")
            }
        }
        // Read the port from the text: an overflowing value must not become the default.
        var authority = Substring(text[separator.upperBound...].prefix { $0 != "/" })
        if let bracket = authority.lastIndex(of: "]") { authority = authority[authority.index(after: bracket)...] }
        var port: UInt16 = scheme == "https" ? 443 : 80
        if let colon = authority.lastIndex(of: ":") {
            let digits = authority[authority.index(after: colon)...]
            if !digits.isEmpty {
                guard digits.utf8.allSatisfy({ (48...57).contains($0) }), let explicit = UInt16(digits), explicit != 0 else { throw invalid }
                port = explicit
            }
        }
        let normalized = "\(scheme)://\(isIPv6 ? "[\(host)]" : host):\(port)"
        guard let readiness = URL(string: normalized + "/query_dispatch") else { throw invalid }
        self.scheme = scheme; self.host = host; self.port = port
        normalizedURLString = normalized
        self.readiness = readiness
    }
}

/// The DLL basename rules shared by settings and the system32 patch journal.
package enum PrivateServerPatchName {
    package static func parse(fileName: String) -> (fileName: String, stem: String)? {
        guard fileName.utf8.count > 4, fileName.suffix(4).lowercased() == ".dll" else { return nil }
        // The registry override uses the same rules, so a name accepted here is
        // always accepted there (for example, foo.dll.dll is refused by both).
        guard let stem = try? PrivateServerOverrideOwnership.normalizedStem(from: fileName) else { return nil }
        return (fileName, stem)
    }
}

public struct PrivateServerSettings: Codable, Equatable, Sendable {
    public var enabled: Bool
    public var riskAcknowledged: Bool
    public var dispatchURL: String
    public var serverDirectoryPath: String?
    public var patchDLLPath: String?
    public var customGameDirectoryPath: String?

    public init(enabled: Bool = false, riskAcknowledged: Bool = false, dispatchURL: String = PrivateServerSupport.defaultDispatchURL,
        serverDirectoryPath: String? = nil, patchDLLPath: String? = nil, customGameDirectoryPath: String? = nil) {
        self.enabled = enabled; self.riskAcknowledged = riskAcknowledged; self.dispatchURL = dispatchURL
        self.serverDirectoryPath = serverDirectoryPath; self.patchDLLPath = patchDLLPath
        self.customGameDirectoryPath = customGameDirectoryPath
    }

    private enum CodingKeys: String, CodingKey {
        case enabled, riskAcknowledged, dispatchURL, serverDirectoryPath, patchDLLPath, customGameDirectoryPath
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? false
        riskAcknowledged = try c.decodeIfPresent(Bool.self, forKey: .riskAcknowledged) ?? false
        dispatchURL = try c.decodeIfPresent(String.self, forKey: .dispatchURL) ?? PrivateServerSupport.defaultDispatchURL
        serverDirectoryPath = try c.decodeIfPresent(String.self, forKey: .serverDirectoryPath)
        patchDLLPath = try c.decodeIfPresent(String.self, forKey: .patchDLLPath)
        customGameDirectoryPath = try c.decodeIfPresent(String.self, forKey: .customGameDirectoryPath)
    }

    public var serverDirectoryURL: URL? { Self.fileURL(serverDirectoryPath, isDirectory: true) }
    public var patchDLLURL: URL? { Self.fileURL(patchDLLPath, isDirectory: false) }
    public var customGameDirectoryURL: URL? { Self.fileURL(customGameDirectoryPath, isDirectory: true) }

    public func validatedEndpoint() throws -> PrivateServerEndpoint { try PrivateServerEndpoint(parsing: dispatchURL) }

    public func validatedPatchDLLName() throws -> (fileName: String, stem: String)? {
        guard let patchDLLPath else { return nil }
        guard Self.isAbsolute(patchDLLPath), !patchDLLPath.hasSuffix("/"),
            let last = patchDLLPath.split(separator: "/").last,
            let name = PrivateServerPatchName.parse(fileName: String(last)) else {
            throw LauncherError.io("The private server patch must be a .dll file with a simple name")
        }
        return name
    }

    public func validate() throws {
        _ = try validatedEndpoint()
        for path in [serverDirectoryPath, patchDLLPath, customGameDirectoryPath].compactMap({ $0 }) where !Self.isAbsolute(path) {
            throw LauncherError.io("Private server paths must be absolute")
        }
        _ = try validatedPatchDLLName()
    }

    private static func isAbsolute(_ path: String) -> Bool { path.hasPrefix("/") && !path.utf8.contains(0) }

    /// A relative path would silently resolve against the working directory.
    private static func fileURL(_ path: String?, isDirectory: Bool) -> URL? {
        guard let path, isAbsolute(path) else { return nil }
        return URL(fileURLWithPath: path, isDirectory: isDirectory)
    }
}

/// Synchronous filesystem I/O: async callers must use BlockingIO.run.
public struct PrivateServerSettingsStore: Sendable {
    private static let maximumBytes = 65_536
    public let paths: AppPaths
    public init(paths: AppPaths) { self.paths = paths }

    /// `riskAcknowledged` always reflects the separate acceptance record, never
    /// the value inside `settings.json`, so hand-editing that file cannot accept the risk.
    public func load(game: String) throws -> PrivateServerSettings {
        guard PrivateServerSupport.supports(gameID: game) else { return PrivateServerSettings() }
        let fs = try ContainedFileSystem(root: paths.root)
        let path = try Self.settingsPath(game)
        guard !Task.isCancelled else { throw LauncherError.cancelled }
        var settings = PrivateServerSettings()
        if try fs.itemType(at: path) != nil {
            let data = try fs.readFile(at: path, maxBytes: Self.maximumBytes)
            do { settings = try JSONDecoder().decode(PrivateServerSettings.self, from: data) }
            catch { throw LauncherError.io("Invalid private server settings") }
            try settings.validate()
        }
        settings.riskAcknowledged = try isRiskAcknowledged(for: game)
        return settings
    }

    public func save(_ settings: PrivateServerSettings, for game: String) throws {
        guard PrivateServerSupport.supports(gameID: game) else {
            throw LauncherError.io("Private server mode is not supported for this game")
        }
        var settings = settings
        settings.riskAcknowledged = try isRiskAcknowledged(for: game)
        guard !settings.enabled || settings.riskAcknowledged else {
            throw LauncherError.io("Private server mode requires acknowledging the risk first")
        }
        try settings.validate()
        try write(settings, for: game)
    }

    /// Replaces settings that may be damaged with disabled defaults, without
    /// reading them, and clears the risk acknowledgment. A link at either name is
    /// refused rather than followed.
    public func reset(for game: String) throws {
        guard PrivateServerSupport.supports(gameID: game) else {
            throw LauncherError.io("Private server mode is not supported for this game")
        }
        try write(PrivateServerSettings(), for: game)
        try ContainedFileSystem(root: paths.root).removeFile(at: Self.acceptancePath(game))
    }

    /// Absent means not acknowledged. Anything other than a valid record for this
    /// game throws, so a damaged or linked file fails closed.
    public func isRiskAcknowledged(for game: String) throws -> Bool {
        guard PrivateServerSupport.supports(gameID: game) else { return false }
        let fs = try ContainedFileSystem(root: paths.root)
        let path = try Self.acceptancePath(game)
        guard !Task.isCancelled else { throw LauncherError.cancelled }
        guard let type = try fs.itemType(at: path) else { return false }
        guard type == .regularFile else { throw LauncherError.io("Invalid private server risk acknowledgment") }
        let data = try fs.readFile(at: path, maxBytes: Self.maximumBytes)
        guard let record = try? JSONDecoder().decode(RiskAcceptance.self, from: data), record.game == game, record.acknowledged else {
            throw LauncherError.io("Invalid private server risk acknowledgment")
        }
        return true
    }

    /// Only the app's confirmation calls this.
    public func recordRiskAcknowledgment(for game: String) throws {
        guard PrivateServerSupport.supports(gameID: game) else {
            throw LauncherError.io("Private server mode is not supported for this game")
        }
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(RiskAcceptance(game: game, acknowledged: true))
        let fs = try prepareDirectory(game)
        try fs.writeAtomically(data, to: Self.acceptancePath(game))
    }

    private struct RiskAcceptance: Codable {
        let game: String
        let acknowledged: Bool
    }

    private func write(_ settings: PrivateServerSettings, for game: String) throws {
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let data = try encoder.encode(settings)
        guard data.count <= Self.maximumBytes else { throw LauncherError.io("Private server settings are too large") }
        try prepareDirectory(game).writeAtomically(data, to: Self.settingsPath(game))
    }

    private func prepareDirectory(_ game: String) throws -> ContainedFileSystem {
        let fs = try ContainedFileSystem(root: paths.root)
        try fs.createRootDurably()
        try fs.createDirectoryDurably(at: SafeRelativePath("PrivateServers/\(game)"))
        return fs
    }

    private static func acceptancePath(_ game: String) throws -> SafeRelativePath {
        try SafeRelativePath("PrivateServers/\(game)/risk-acceptance.json")
    }

    private static func settingsPath(_ game: String) throws -> SafeRelativePath {
        try SafeRelativePath("PrivateServers/\(game)/settings.json")
    }
}
