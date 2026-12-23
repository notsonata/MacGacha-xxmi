// SPDX-License-Identifier: GPL-3.0-only
// MacGacha — https://github.com/deruta74/MacGacha — see LICENSE and NOTICE (additional term under GPL section 7(b)).
import Foundation
import Synchronization
import Testing
import LauncherCore
import TestSupport
@testable import RuntimeManager

private let appKey = "HKCU\\Software\\Wine\\AppDefaults\\StarRail.exe"
private let overridesKey = appKey + "\\DllOverrides"
private let ours = "native,builtin"

@Suite(.timeLimit(.minutes(1))) struct PrivateServerOverridesTests {
    @Test func freshApplyRecordsOwnershipBeforeAddAndIsIdempotent() async throws {
        try await BlockingIO.run {
            let temp = try TempDir(), fixture = try await PrivateServerFixture(root: temp.url)
            let first = try await fixture.reconcile("UMPDC.dll")
            #expect(first == NativeProxyOverrideOutcome(action: .applied, residualKeys: []))
            #expect(fixture.registry.value(overridesKey, "umpdc") == ours)
            #expect(fixture.registry.ownedAtAdd == ["umpdc"])
            #expect(fixture.registry.mutations == ["add umpdc", "wineserver -w"])
            #expect(try fixture.record() == PrivateServerOverrideOwnership(dllStem: "umpdc", createdAppKey: true, createdOverridesKey: true))

            let before = try fixture.markerData()
            fixture.registry.reset()
            let second = try await fixture.reconcile("umpdc")
            #expect(second.action == .unchanged)
            #expect(fixture.registry.mutations == ["wineserver -w"])
            #expect(try fixture.markerData() == before)
        }
    }

    @Test func missingOwnedValueIsRestored() async throws {
        try await BlockingIO.run {
            let temp = try TempDir(), fixture = try await PrivateServerFixture(root: temp.url)
            try await fixture.reconcile("winhttp")
            fixture.registry.removeValue(overridesKey, "winhttp")
            let outcome = try await fixture.reconcile("winhttp")
            #expect(outcome.action == .applied && fixture.registry.value(overridesKey, "winhttp") == ours)
        }
    }

    @Test func switchingStemRemovesTheOldValueDurablyBeforeClaimingTheNewOne() async throws {
        try await BlockingIO.run {
            let temp = try TempDir(), fixture = try await PrivateServerFixture(root: temp.url)
            try await fixture.reconcile("umpdc")
            fixture.registry.reset()
            let outcome = try await fixture.reconcile("version.dll")
            #expect(outcome.action == .applied)
            #expect(fixture.registry.mutations == ["delete umpdc", "wineserver -w", "add version", "wineserver -w"])
            #expect(fixture.registry.ownedAtAdd == ["version"])
            #expect(fixture.registry.value(overridesKey, "umpdc") == nil)
            #expect(fixture.registry.value(overridesKey, "version") == ours)
            #expect(try fixture.record() == PrivateServerOverrideOwnership(dllStem: "version", createdAppKey: true, createdOverridesKey: true))
        }
    }

    @Test(arguments: ["new-stem-unowned", "old-value-changed"]) func switchingStemFailsClosed(conflict: String) async throws {
        try await BlockingIO.run {
            let temp = try TempDir(), fixture = try await PrivateServerFixture(root: temp.url)
            try await fixture.reconcile("umpdc")
            if conflict == "new-stem-unowned" { fixture.registry.seed(overridesKey, "version", ours) }
            else { fixture.registry.seed(overridesKey, "umpdc", "builtin") }
            let before = try fixture.markerData()
            fixture.registry.reset()
            await #expect(throws: LauncherError.self) { try await fixture.reconcile("version") }
            #expect(fixture.registry.mutations.isEmpty)
            #expect(try fixture.markerData() == before)
        }
    }

    @Test func removalDeletesTheValueAndTheKeysItCreated() async throws {
        try await BlockingIO.run {
            let temp = try TempDir(), fixture = try await PrivateServerFixture(root: temp.url)
            try await fixture.reconcile("umpdc")
            fixture.registry.reset()
            let outcome = try await fixture.reconcile(nil)
            #expect(outcome == NativeProxyOverrideOutcome(action: .removed, residualKeys: []))
            #expect(fixture.registry.mutations == ["delete umpdc", "delete-key DllOverrides", "delete-key StarRail.exe", "wineserver -w"])
            #expect(!fixture.registry.hasKey(overridesKey) && !fixture.registry.hasKey(appKey))
            #expect(try !String(decoding: fixture.markerData(), as: UTF8.self).contains("privateServerOverrides"))
            #expect(try await fixture.reconcile(nil).action == .unchanged)
        }
    }

    @Test func removalKeepsForeignValuesAndPreexistingKeys() async throws {
        try await BlockingIO.run {
            let temp = try TempDir(), fixture = try await PrivateServerFixture(root: temp.url)
            fixture.registry.seed(overridesKey, "dxgi", "builtin")
            try await fixture.reconcile("umpdc")
            #expect(try fixture.record() == PrivateServerOverrideOwnership(dllStem: "umpdc", createdAppKey: false, createdOverridesKey: false))
            let outcome = try await fixture.reconcile(nil)
            #expect(outcome == NativeProxyOverrideOutcome(action: .removed, residualKeys: []))
            #expect(fixture.registry.value(overridesKey, "dxgi") == "builtin")
            #expect(fixture.registry.value(overridesKey, "umpdc") == nil)
        }
    }

    @Test func createdKeysWithForeignContentAreReportedAsResidue() async throws {
        try await BlockingIO.run {
            let temp = try TempDir(), fixture = try await PrivateServerFixture(root: temp.url)
            try await fixture.reconcile("umpdc")
            fixture.registry.seed(overridesKey, "dxgi", "native")
            let outcome = try await fixture.reconcile(nil)
            #expect(outcome == NativeProxyOverrideOutcome(action: .removed, residualKeys: [overridesKey, appKey]))
            #expect(fixture.registry.value(overridesKey, "dxgi") == "native")
        }
    }

    @Test(arguments: [ours, "builtin"]) func unownedExistingValueIsNeverAdopted(text: String) async throws {
        try await BlockingIO.run {
            let temp = try TempDir(), fixture = try await PrivateServerFixture(root: temp.url)
            fixture.registry.seed(overridesKey, "UmpDc", text)
            let before = try fixture.markerData()
            await #expect(throws: LauncherError.self) { try await fixture.reconcile("umpdc") }
            #expect(fixture.registry.mutations.isEmpty)
            #expect(try fixture.markerData() == before)
            #expect(fixture.registry.value(overridesKey, "umpdc") == text)
        }
    }

    @Test(arguments: [Optional("umpdc"), nil]) func externallyChangedOwnedValueIsAConflict(stem: String?) async throws {
        try await BlockingIO.run {
            let temp = try TempDir(), fixture = try await PrivateServerFixture(root: temp.url)
            try await fixture.reconcile("umpdc")
            fixture.registry.seed(overridesKey, "umpdc", "builtin")
            let before = try fixture.markerData()
            fixture.registry.reset()
            await #expect(throws: LauncherError.self) { try await fixture.reconcile(stem) }
            #expect(fixture.registry.mutations.isEmpty)
            #expect(try fixture.markerData() == before)
            #expect(fixture.registry.value(overridesKey, "umpdc") == "builtin")
        }
    }

    @Test(arguments: ["starrail", "starrail-cn", "zzz"]) func onlyTheIsolatedPrefixIsAccepted(game: String) async throws {
        try await BlockingIO.run {
            let temp = try TempDir(), fixture = try await PrivateServerFixture(root: temp.url, game: game)
            let before = try fixture.markerData()
            await #expect(throws: LauncherError.self) { try await fixture.reconcile("umpdc") }
            #expect(fixture.registry.calls == 0)
            #expect(try fixture.markerData() == before)
            // With nothing owned, removal is inert even on a live game prefix.
            #expect(try await fixture.reconcile(nil) == NativeProxyOverrideOutcome(action: .unchanged, residualKeys: []))
            #expect(fixture.registry.calls == 0)
        }
    }

    @Test(arguments: ["ps-starrail", "starrail"]) func markerGameAndDirectoryMustBothBeIsolated(directory: String) async throws {
        try await BlockingIO.run {
            let temp = try TempDir(), fixture = try await PrivateServerFixture(root: temp.url, game: directory)
            try fixture.setMarker { $0["game"] = directory == "starrail" ? "ps-starrail" : "starrail" }
            await #expect(throws: LauncherError.self) { try await fixture.reconcile("umpdc") }
            #expect(fixture.registry.calls == 0)
        }
    }

    @Test func unownedRemovalIsInert() async throws {
        try await BlockingIO.run {
            let temp = try TempDir(), fixture = try await PrivateServerFixture(root: temp.url)
            fixture.registry.seed(overridesKey, "umpdc", ours)
            let before = try fixture.markerData()
            #expect(try await fixture.reconcile(nil).action == .unchanged)
            #expect(fixture.registry.calls == 0)
            #expect(try fixture.markerData() == before)
        }
    }

    @Test func interruptedAddKeepsOwnershipAndRetryRecovers() async throws {
        try await BlockingIO.run {
            let temp = try TempDir(), fixture = try await PrivateServerFixture(root: temp.url)
            fixture.registry.failOnce("add umpdc")
            await #expect(throws: LauncherError.self) { try await fixture.reconcile("umpdc") }
            #expect(try fixture.record()?.dllStem == "umpdc")
            #expect(try await fixture.reconcile("umpdc").action == .applied)
            #expect(try await fixture.reconcile(nil).action == .removed)
            #expect(try fixture.record() == nil)
        }
    }

    @Test(arguments: ["", ".dll", ".hidden", "..", "a..b", "a/b", "a\\b", " umpdc", "umpdc\n", "ump dc", "*umpdc",
                      "umpdc.dll.dll", "ü", "\u{212A}ernel", String(repeating: "a", count: 65)])
    func unsafeStemsAreRejectedBeforeAnyWork(stem: String) async throws {
        try await BlockingIO.run {
            let temp = try TempDir(), fixture = try await PrivateServerFixture(root: temp.url)
            #expect(throws: LauncherError.self) { try PrivateServerOverrideOwnership.normalizedStem(from: stem) }
            await #expect(throws: LauncherError.self) { try await fixture.reconcile(stem) }
            #expect(fixture.registry.calls == 0)
        }
    }

    @Test func stemsAreNormalizedToLowercaseWithoutTheExtension() throws {
        for (input, expected) in [("umpdc", "umpdc"), ("Version.DLL", "version"), ("win_http-1.2.dll", "win_http-1.2"),
                                  (String(repeating: "A", count: 64) + ".dll", String(repeating: "a", count: 64))] {
            #expect(try PrivateServerOverrideOwnership.normalizedStem(from: input) == expected)
        }
        #expect(throws: LauncherError.self) {
            try PrivateServerOverrideOwnership(dllStem: "Umpdc", createdAppKey: false, createdOverridesKey: false).validate()
        }
        #expect(throws: LauncherError.self) {
            try PrivateServerOverrideOwnership(dllStem: "umpdc", createdAppKey: true, createdOverridesKey: false).validate()
        }
    }

    @Test func markersWithoutOwnershipRoundTripWithoutTheKey() async throws {
        try await BlockingIO.run {
            let temp = try TempDir(), fixture = try await PrivateServerFixture(root: temp.url)
            let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .iso8601
            let encoder = JSONEncoder(); encoder.dateEncodingStrategy = .iso8601
            encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
            let original = try fixture.markerData()
            let marker = try decoder.decode(PrefixMarker.self, from: original)
            #expect(marker.privateServerOverrides == nil)
            #expect(try encoder.encode(marker) == original)
        }
    }

    @Test func wineUpgradeKeepsOwnershipSoCleanupStillWorks() async throws {
        try await BlockingIO.run {
            let temp = try TempDir(), fixture = try await PrivateServerFixture(root: temp.url)
            try await fixture.reconcile("umpdc")
            try fixture.fs.writeAtomically(Data("wine v2".utf8), to: SafeRelativePath("Runtimes/bundle/bin/wine"))
            _ = try await fixture.createPrefix()
            #expect(try fixture.record()?.dllStem == "umpdc")
            #expect(try await fixture.reconcile(nil).action == .removed)
        }
    }

    @Test(arguments: ["wrong-type", "unsafe-stem", "unsupported-schema"])
    func malformedOwnershipNeverResetsThePrefix(mutation: String) async throws {
        try await BlockingIO.run {
            let temp = try TempDir(), fixture = try await PrivateServerFixture(root: temp.url)
            try await fixture.reconcile("umpdc")
            try fixture.setMarker { marker in
                switch mutation {
                case "wrong-type": marker["privateServerOverrides"] = "malformed"
                case "unsupported-schema": marker["schemaVersion"] = 999
                default: marker["privateServerOverrides"] = ["dllStem": "../x", "createdAppKey": false, "createdOverridesKey": false]
                }
            }
            let before = try fixture.markerData()
            fixture.registry.reset()
            await #expect(throws: LauncherError.self) { _ = try await fixture.createPrefix() }
            // A wrong type surfaces as the decoder's own error, so only the refusal matters here.
            await #expect(throws: (any Error).self) { try await fixture.reconcile(nil) }
            #expect(fixture.registry.calls == 0)
            #expect(try fixture.markerData() == before)
        }
    }
}

// MARK: - Fixtures

/// In-memory stand-in for the parts of Wine's reg.exe this code uses. Names are case-insensitive.
private final class PrivateServerRegistry: Sendable {
    private struct State: Sendable {
        var keys: [String: [String: (name: String, data: String)]] = [:]
        var mutations: [String] = []
        var ownedAtAdd: [String] = []
        var failOnce: Set<String> = []
        var calls = 0
    }
    private let state = Mutex(State())
    let marker: URL
    init(marker: URL) { self.marker = marker }

    var mutations: [String] { state.withLock { $0.mutations } }
    var ownedAtAdd: [String] { state.withLock { $0.ownedAtAdd } }
    var calls: Int { state.withLock { $0.calls } }
    func reset() { state.withLock { $0.mutations = []; $0.ownedAtAdd = []; $0.calls = 0 } }
    func failOnce(_ label: String) { state.withLock { _ = $0.failOnce.insert(label) } }
    func hasKey(_ key: String) -> Bool { state.withLock { $0.keys[key.lowercased()] != nil } }
    func value(_ key: String, _ name: String) -> String? { state.withLock { $0.keys[key.lowercased()]?[name.lowercased()]?.data } }
    func removeValue(_ key: String, _ name: String) { state.withLock { _ = $0.keys[key.lowercased()]?.removeValue(forKey: name.lowercased()) } }
    func seed(_ key: String, _ name: String, _ data: String) {
        state.withLock { s in
            Self.create(key, in: &s.keys)
            s.keys[key.lowercased()]?[name.lowercased()] = (name, data)
        }
    }

    private static func create(_ key: String, in keys: inout [String: [String: (name: String, data: String)]]) {
        let parts = key.lowercased().split(separator: "\\")
        for count in 1...parts.count {
            let ancestor = parts[0..<count].joined(separator: "\\")
            if keys[ancestor] == nil { keys[ancestor] = [:] }
        }
    }

    private static func result(_ code: Int32, _ output: String = "") -> ProcessResult {
        ProcessResult(exitCode: code, stdout: Data(output.utf8), stderr: Data())
    }
    private static let missing = result(1, "reg: Unable to find the specified registry key\r\n")

    func handle(_ call: FakeProcessRunner.Invocation) -> ProcessResult {
        let args = call.arguments
        let claimed = (try? Data(contentsOf: marker))
            .flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
            .flatMap { ($0["privateServerOverrides"] as? [String: Any])?["dllStem"] as? String }
        return state.withLock { s in
            s.calls += 1
            if call.executable.lastPathComponent == "wineserver" { s.mutations.append("wineserver -w"); return Self.result(0) }
            guard args.count >= 3, args[0] == "reg" else { return Self.result(2) }
            let key = args[2], norm = key.lowercased(), leaf = String(key.split(separator: "\\").last ?? "")
            let value = args.firstIndex(of: "/v").map { args[$0 + 1] }
            switch args[1] {
            case "query":
                guard let values = s.keys[norm] else { return Self.missing }
                // Wine prints the header only for keys with values, then bare child paths.
                var output = "\r\n"
                if args.contains("/ve") { return Self.result(0, output + "\(key)\r\n    (Default)    REG_SZ    (value not set)\r\n") }
                if !values.isEmpty {
                    output += "\(key)\r\n"
                    for entry in values.values.sorted(by: { $0.name < $1.name }) { output += "    \(entry.name)    REG_SZ    \(entry.data)\r\n" }
                    output += "\r\n"
                }
                for child in s.keys.keys.sorted() where child.hasPrefix(norm + "\\") && !child.dropFirst(norm.count + 1).contains("\\") {
                    output += "\(key)\\\(child.dropFirst(norm.count + 1))\r\n"
                }
                return Self.result(0, output)
            case "add":
                guard let value, let data = args.firstIndex(of: "/d").map({ args[$0 + 1] }) else { return Self.result(2) }
                if let claimed { s.ownedAtAdd.append(claimed) }
                if s.failOnce.remove("add \(value)") != nil { return Self.result(7) }
                s.mutations.append("add \(value)")
                Self.create(key, in: &s.keys)
                s.keys[norm]?[value.lowercased()] = (value, data)
                return Self.result(0)
            case "delete":
                if let value {
                    s.mutations.append("delete \(value)")
                    return s.keys[norm]?.removeValue(forKey: value.lowercased()) == nil ? Self.missing : Self.result(0)
                }
                s.mutations.append("delete-key \(leaf)")
                return s.keys.removeValue(forKey: norm) == nil ? Self.missing : Self.result(0)
            default:
                return Self.result(2)
            }
        }
    }
}

private struct PrivateServerFixture: Sendable {
    let paths: AppPaths, fs: ContainedFileSystem, wine: URL, prefix: URL, game: String
    let registry: PrivateServerRegistry
    let markerPath: SafeRelativePath

    init(root: URL, game: String = "ps-starrail") async throws {
        self.game = game
        paths = AppPaths(root: root); fs = try ContainedFileSystem(root: root)
        wine = root.appendingPathComponent("Runtimes/bundle/bin/wine")
        try fs.writeAtomically(Data("wine".utf8), to: SafeRelativePath("Runtimes/bundle/bin/wine"))
        try fs.writeAtomically(Data("wineserver".utf8), to: SafeRelativePath("Runtimes/bundle/bin/wineserver"))
        prefix = try await PrefixManager(paths: paths, runner: FakeProcessRunner(), inspector: IdlePrefixInspector())
            .createPrefix(game: game, backend: .d3dmetal, wineBinary: wine)
        markerPath = try SafeRelativePath("Prefixes/\(game)-d3dmetal/.macgacha-prefix.json")
        registry = PrivateServerRegistry(marker: prefix.appendingPathComponent(".macgacha-prefix.json"))
    }

    @discardableResult func reconcile(_ stem: String?) async throws -> NativeProxyOverrideOutcome {
        let registry = registry
        let runner = FakeProcessRunner { registry.handle($0) }
        return try await LaunchPreparation(paths: paths, runner: runner, fileOps: SystemFileOps(), inspector: IdlePrefixInspector())
            .reconcilePrivateServerOverrides(prefix: prefix, wineBinary: wine, dllStem: stem)
    }
    func createPrefix() async throws -> URL {
        try await PrefixManager(paths: paths, runner: FakeProcessRunner(), inspector: IdlePrefixInspector())
            .createPrefix(game: game, backend: .d3dmetal, wineBinary: wine)
    }
    func markerData() throws -> Data { try fs.readFile(at: markerPath, maxBytes: 16_384) }
    func record() throws -> PrivateServerOverrideOwnership? {
        let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(PrefixMarker.self, from: markerData()).privateServerOverrides
    }
    func setMarker(_ mutate: (inout [String: Any]) -> Void) throws {
        var json = try #require(try JSONSerialization.jsonObject(with: markerData()) as? [String: Any])
        mutate(&json)
        try fs.writeAtomically(JSONSerialization.data(withJSONObject: json, options: [.sortedKeys]), to: markerPath)
    }
}
