// SPDX-License-Identifier: GPL-3.0-only
// MacGacha — https://github.com/deruta74/MacGacha — see LICENSE and NOTICE (additional term under GPL section 7(b)).
import Foundation
import Testing
import LauncherCore
import RuntimeManager
@testable import Launch

@Suite(.timeLimit(.minutes(1))) struct PrivateServerSettingsTests {
    @Test func supportIsLimitedToStarRail() {
        #expect(PrivateServerSupport.supports(gameID: "starrail"))
        for game in ["starrail-cn", "genshin", "zzz", "hi3", ""] { #expect(!PrivateServerSupport.supports(gameID: game)) }
        #expect(PrivateServerSupport.prefixGameID(for: "starrail") == "ps-starrail")
    }

    @Test(arguments: [
        ("http://127.0.0.1:21000", "http://127.0.0.1:21000", "127.0.0.1", UInt16(21000)),
        ("  HTTP://LocalHost:8080/ \n", "http://localhost:8080", "localhost", 8080),
        ("http://example.test", "http://example.test:80", "example.test", 80),
        ("https://my_host.test/", "https://my_host.test:443", "my_host.test", 443),
        ("http://[::1]:21000", "http://[::1]:21000", "::1", 21000),
        ("http://127.0.0.1:65535", "http://127.0.0.1:65535", "127.0.0.1", 65535),
    ])
    func parsesAndNormalizesEndpoints(raw: String, normalized: String, host: String, port: UInt16) throws {
        let endpoint = try PrivateServerEndpoint(parsing: raw)
        #expect(endpoint.normalizedURLString == normalized)
        #expect(endpoint.host == host && endpoint.port == port)
        #expect(endpoint.readinessURL.absoluteString == normalized + "/query_dispatch")
        #expect(endpoint.scheme == String(normalized.prefix { $0 != ":" }))
    }

    @Test(arguments: [
        "", "   ", "127.0.0.1:21000", "ftp://127.0.0.1", "file:///etc/hosts", "http://", "http://:80", "http:127.0.0.1",
        "http://user@127.0.0.1", "http://user:pass@127.0.0.1", "http://@127.0.0.1", "http://127.0.0.1/path",
        "http://127.0.0.1//", "http://127.0.0.1?q=1", "http://127.0.0.1?", "http://127.0.0.1#f", "http://127.0.0.1:0",
        "http://127.0.0.1:65536", "http://127.0.0.1:99999999999999999999", "http://127.0.0.1:abc", "http://ho st",
        "http://ho\u{7}st", "http://%6cocalhost", "http://127.0.0.1\\@evil.test", "http://bücher.test", "http://[zz::1]",
    ])
    func rejectsUnsafeEndpoints(raw: String) {
        #expect(throws: LauncherError.self) { try PrivateServerEndpoint(parsing: raw) }
    }

    @Test(arguments: ["http://starrails.com", "https://globaldp-prod-os01.starrails.com:443", "http://BHSR.com.",
        "http://sdk.hoyoverse.com:21000", "http://mihoyo.com", "https://api.hoyolab.com", "http://a.b.miyoushe.com"])
    func rejectsOfficialPublisherDomains(raw: String) {
        #expect(throws: LauncherError.io("The private server address cannot be an official publisher domain")) {
            try PrivateServerEndpoint(parsing: raw)
        }
    }

    @Test(arguments: ["http://starrails.com..", "https://bhsr.com..:443", "http://a..b.com", "http://.starrails.com",
        "http://.", "http://example.test..", "http://..example.test"])
    func rejectsEmptyHostLabels(raw: String) {
        #expect(throws: LauncherError.self) { try PrivateServerEndpoint(parsing: raw) }
    }

    @Test func oneTrailingDotIsNormalizedAway() throws {
        let endpoint = try PrivateServerEndpoint(parsing: "http://ps.example.test.:21000")
        #expect(endpoint.host == "ps.example.test" && endpoint.normalizedURLString == "http://ps.example.test:21000")
    }

    @Test func publisherMatchingIgnoresEveryTrailingDot() {
        for host in ["starrails.com..", "SDK.MiHoYo.com...", "bhsr.com."] {
            #expect(PrivateServerSupport.isOfficial(host: host), "\(host)")
        }
        #expect(SessionProxy.normalize(host: "starrails.com..") == "starrails.com")
    }

    @Test func lookalikeDomainsAreNotOfficial() throws {
        for raw in ["http://notstarrails.com", "http://starrails.com.example.test", "http://mihoyo.example.test"] {
            _ = try PrivateServerEndpoint(parsing: raw)
        }
    }

    @Test func decodingSuppliesDefaultsForAbsentKeys() throws {
        let settings = try JSONDecoder().decode(PrivateServerSettings.self, from: Data(#"{"futureKey":1}"#.utf8))
        #expect(settings == PrivateServerSettings())
        #expect(!settings.enabled && !settings.riskAcknowledged)
        #expect(settings.dispatchURL == PrivateServerSupport.defaultDispatchURL)
        #expect(settings.serverDirectoryURL == nil && settings.patchDLLURL == nil && settings.customGameDirectoryURL == nil)
    }

    @Test func pathsBecomeURLsOnlyWhenAbsolute() {
        var settings = PrivateServerSettings(serverDirectoryPath: "/srv/server", patchDLLPath: "/srv/umpdc.dll",
            customGameDirectoryPath: "/games/sr")
        #expect(settings.serverDirectoryURL?.path == "/srv/server")
        #expect(settings.patchDLLURL?.path == "/srv/umpdc.dll")
        #expect(settings.customGameDirectoryURL?.path == "/games/sr")
        settings.serverDirectoryPath = "relative"
        #expect(settings.serverDirectoryURL == nil)
        #expect(throws: LauncherError.self) { try settings.validate() }
    }

    @Test(arguments: [("/a/umpdc.dll", "umpdc.dll", "umpdc"), ("/a/My_Patch-1.2.DLL", "My_Patch-1.2.DLL", "my_patch-1.2"),
        ("/a/\(String(repeating: "x", count: 64)).dll", "\(String(repeating: "x", count: 64)).dll", String(repeating: "x", count: 64))])
    func acceptsSimpleDLLNames(path: String, fileName: String, stem: String) throws {
        let name = try #require(try PrivateServerSettings(patchDLLPath: path).validatedPatchDLLName())
        #expect(name.fileName == fileName && name.stem == stem)
    }

    @Test(arguments: ["umpdc.dll", "/a/umpdc.exe", "/a/.dll", "/a/.hidden.dll", "/a/a..b.dll", "/a/sp ace.dll",
        "/a/b\\c.dll", "/a/ü.dll", "/a/umpdc.dll/", "/a/umpdc.dll\0", "/a/\(String(repeating: "x", count: 65)).dll",
        "/a/foo.dll.dll", "/a/FOO.DLL.dll"])
    func rejectsUnsafeDLLNames(path: String) {
        let settings = PrivateServerSettings(patchDLLPath: path)
        #expect(throws: LauncherError.self) { try settings.validatedPatchDLLName() }
        #expect(throws: LauncherError.self) { try settings.validate() }
    }

    @Test func patchNameRulesMatchTheRegistryOverride() throws {
        // One rule for settings, system32 placement and the registry value.
        #expect(PrivateServerPatchName.parse(fileName: "foo.dll.dll") == nil)
        #expect(throws: LauncherError.self) { try PrivateServerOverrideOwnership.normalizedStem(from: "foo.dll.dll") }
        #expect(PrivateServerPatchName.parse(fileName: "foo.dll")?.stem == "foo")
        #expect(try PrivateServerOverrideOwnership.normalizedStem(from: "foo.dll") == "foo")
    }

    @Test func noPatchPathMeansNoPatchName() throws {
        #expect(try PrivateServerSettings().validatedPatchDLLName() == nil)
        try PrivateServerSettings().validate()
    }

    @Test func storeRoundTripsAndDefaultsWhenAbsent() throws {
        let temp = try FixtureDirectory()
        let store = PrivateServerSettingsStore(paths: AppPaths(root: temp.url.appendingPathComponent("app")))
        #expect(try store.load(game: "starrail") == PrivateServerSettings())
        let settings = PrivateServerSettings(enabled: true, riskAcknowledged: true, dispatchURL: "http://localhost:9000",
            serverDirectoryPath: "/srv/server", patchDLLPath: "/srv/umpdc.dll", customGameDirectoryPath: "/games/sr")
        try store.recordRiskAcknowledgment(for: "starrail")
        #expect(try store.isRiskAcknowledged(for: "starrail"))
        try store.save(settings, for: "starrail")
        #expect(try store.load(game: "starrail") == settings)
        let file = store.paths.root.appendingPathComponent("PrivateServers/starrail/settings.json")
        #expect(FileManager.default.fileExists(atPath: file.path))
    }

    @Test func storeRefusesUnsupportedUnacknowledgedAndInvalidSettings() throws {
        let temp = try FixtureDirectory()
        let store = PrivateServerSettingsStore(paths: AppPaths(root: temp.url.appendingPathComponent("app")))
        #expect(throws: LauncherError.self) { try store.save(PrivateServerSettings(), for: "genshin") }
        #expect(try store.load(game: "genshin") == PrivateServerSettings())
        #expect(throws: LauncherError.io("Private server mode requires acknowledging the risk first")) {
            try store.save(PrivateServerSettings(enabled: true), for: "starrail")
        }
        #expect(throws: LauncherError.self) { try store.save(PrivateServerSettings(dispatchURL: "nope"), for: "starrail") }
        #expect(!FileManager.default.fileExists(atPath: store.paths.root.appendingPathComponent("PrivateServers").path))
    }

    @Test func handEditedAcknowledgmentInSettingsIsIgnored() throws {
        let temp = try FixtureDirectory()
        let store = PrivateServerSettingsStore(paths: AppPaths(root: temp.url))
        let folder = temp.url.appendingPathComponent("PrivateServers/starrail")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data(#"{"enabled":true,"riskAcknowledged":true}"#.utf8).write(to: folder.appendingPathComponent("settings.json"))
        #expect(try !store.isRiskAcknowledged(for: "starrail"))
        let loaded = try store.load(game: "starrail")
        #expect(loaded.enabled && !loaded.riskAcknowledged)
        // Passing the flag in does not record an acceptance either.
        #expect(throws: LauncherError.io("Private server mode requires acknowledging the risk first")) {
            try store.save(PrivateServerSettings(enabled: true, riskAcknowledged: true), for: "starrail")
        }
        #expect(!FileManager.default.fileExists(atPath: folder.appendingPathComponent("risk-acceptance.json").path))
    }

    @Test(arguments: ["not json", #"{"game":"zzz","acknowledged":true}"#, #"{"game":"starrail","acknowledged":false}"#,
        #"{"game":"starrail"}"#, "link"])
    func invalidAcknowledgmentFailsClosed(content: String) throws {
        let temp = try FixtureDirectory()
        let store = PrivateServerSettingsStore(paths: AppPaths(root: temp.url.appendingPathComponent("app")))
        let folder = store.paths.root.appendingPathComponent("PrivateServers/starrail")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appendingPathComponent("risk-acceptance.json")
        if content == "link" {
            let outside = temp.url.appendingPathComponent("outside.json")
            try Data(#"{"game":"starrail","acknowledged":true}"#.utf8).write(to: outside)
            try FileManager.default.createSymbolicLink(at: file, withDestinationURL: outside)
        } else {
            try Data(content.utf8).write(to: file)
        }
        #expect(throws: LauncherError.self) { try store.isRiskAcknowledged(for: "starrail") }
        #expect(throws: LauncherError.self) { try store.load(game: "starrail") }
        #expect(throws: LauncherError.self) { try store.save(PrivateServerSettings(enabled: true), for: "starrail") }
    }

    @Test func acknowledgmentIsOnlyRecordedForSupportedGames() throws {
        let temp = try FixtureDirectory()
        let store = PrivateServerSettingsStore(paths: AppPaths(root: temp.url.appendingPathComponent("app")))
        #expect(throws: LauncherError.self) { try store.recordRiskAcknowledgment(for: "zzz") }
        #expect(try !store.isRiskAcknowledged(for: "zzz"))
    }

    @Test func resetReplacesDamagedSettingsWithoutReadingThem() throws {
        let temp = try FixtureDirectory()
        let store = PrivateServerSettingsStore(paths: AppPaths(root: temp.url.appendingPathComponent("app")))
        let folder = store.paths.root.appendingPathComponent("PrivateServers/starrail")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data("not json".utf8).write(to: folder.appendingPathComponent("settings.json"))
        try Data("damaged".utf8).write(to: folder.appendingPathComponent("risk-acceptance.json"))
        #expect(throws: LauncherError.self) { try store.load(game: "starrail") }
        try store.reset(for: "starrail")
        #expect(try store.load(game: "starrail") == PrivateServerSettings())
        #expect(try !store.isRiskAcknowledged(for: "starrail"))
        #expect(throws: LauncherError.self) { try store.reset(for: "genshin") }

        // A link is replaced neither by writing through it nor by removing its target.
        let outside = temp.url.appendingPathComponent("outside.json")
        try Data("keep".utf8).write(to: outside)
        try FileManager.default.removeItem(at: folder.appendingPathComponent("settings.json"))
        try FileManager.default.createSymbolicLink(at: folder.appendingPathComponent("settings.json"), withDestinationURL: outside)
        #expect(throws: LauncherError.self) { try store.reset(for: "starrail") }
        #expect(try Data(contentsOf: outside) == Data("keep".utf8))
    }

    @Test(arguments: ["not json", #"{"dispatchURL":"ftp://x"}"#, #"{"patchDLLPath":"relative.dll"}"#, #"{"enabled":"yes"}"#,
        String(repeating: " ", count: 65_537)])
    func loadRejectsInvalidFiles(content: String) throws {
        let temp = try FixtureDirectory()
        let store = PrivateServerSettingsStore(paths: AppPaths(root: temp.url))
        let folder = temp.url.appendingPathComponent("PrivateServers/starrail")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data(content.utf8).write(to: folder.appendingPathComponent("settings.json"))
        #expect(throws: LauncherError.self) { try store.load(game: "starrail") }
    }

    @Test func storeNeverFollowsASymlinkedSettingsFile() throws {
        let temp = try FixtureDirectory()
        let store = PrivateServerSettingsStore(paths: AppPaths(root: temp.url.appendingPathComponent("app")))
        let folder = store.paths.root.appendingPathComponent("PrivateServers/starrail")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let outside = temp.url.appendingPathComponent("outside.json")
        try Data("{}".utf8).write(to: outside)
        try FileManager.default.createSymbolicLink(at: folder.appendingPathComponent("settings.json"), withDestinationURL: outside)
        #expect(throws: LauncherError.self) { try store.load(game: "starrail") }
        #expect(throws: LauncherError.self) { try store.save(PrivateServerSettings(), for: "starrail") }
        #expect(try Data(contentsOf: outside) == Data("{}".utf8))
    }

    @Test func sessionRecordRoundTripsAndRefusesDangerousProcessGroups() throws {
        let session = UUID()
        let prefix = URL(fileURLWithPath: "/prefixes/ps-starrail")
        var record = PrivateServerSessionRecord(dispatchURL: PrivateServerSupport.defaultDispatchURL,
            serverProcess: .init(pid: 42, startTime: 7), serverProcessGroupID: 42,
            customInstallRoot: URL(fileURLWithPath: "/games/sr"))
        try record.validate(prefix: prefix, sessionID: session)
        #expect(try JSONDecoder().decode(PrivateServerSessionRecord.self, from: JSONEncoder().encode(record)) == record)
        // The pending flag is additive: absent until a launch sets it.
        #expect(!String(decoding: try JSONEncoder().encode(record), as: UTF8.self).contains("serverLaunchPending"))
        var pending = PrivateServerSessionRecord(dispatchURL: PrivateServerSupport.defaultDispatchURL, serverLaunchPending: true)
        #expect(pending.ownsServer)
        #expect(try JSONDecoder().decode(PrivateServerSessionRecord.self, from: JSONEncoder().encode(pending)) == pending)
        pending.serverLaunchPending = nil
        #expect(!pending.ownsServer)
        for group in [Int32(-1), 0, 1, 43] {
            record.serverProcessGroupID = group
            #expect(throws: LauncherError.self) { try record.validate(prefix: prefix, sessionID: session) }
        }
        record.serverProcess = nil; record.serverProcessGroupID = 42
        #expect(throws: LauncherError.self) { try record.validate(prefix: prefix, sessionID: session) }
        let bad = PrivateServerSessionRecord(dispatchURL: "ftp://x")
        #expect(throws: LauncherError.self) { try bad.validate(prefix: prefix, sessionID: session) }
    }
}
