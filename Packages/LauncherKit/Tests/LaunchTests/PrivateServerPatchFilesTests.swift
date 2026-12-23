// SPDX-License-Identifier: GPL-3.0-only
// MacGacha — https://github.com/deruta74/MacGacha — see LICENSE and NOTICE (additional term under GPL section 7(b)).
import Darwin
import Foundation
import Synchronization
import Testing
import LauncherCore
@testable import Launch

private let stockDLL = Data("wine builtin umpdc placeholder".utf8)
private let patchDLL = Data("private server patch bytes".utf8)

private struct SimulatedCrash: Error {}

/// A JSON round-trip journal: only successful writes become durable.
private final class PatchJournal {
    var durable: PrivateServerPatchRecord?
    var writes = 0
    var failAtWrite: Int?
    func persist(_ record: PrivateServerPatchRecord?) throws {
        defer { writes += 1 }
        if failAtWrite == writes { throw LauncherError.io("Injected journal failure") }
        durable = try record.map { try JSONDecoder().decode(PrivateServerPatchRecord.self, from: JSONEncoder().encode($0)) }
    }
}

private final class PatchFixture {
    let temp: FixtureDirectory
    let root: URL
    let prefix: URL
    let system32: URL
    let source: URL
    let sessionID = UUID()
    let journal = PatchJournal()
    var record: PrivateServerPatchRecord?

    init(stock: Bool) throws {
        temp = try FixtureDirectory()
        root = temp.url.resolvingSymlinksInPath()
        prefix = root.appendingPathComponent("prefixes/ps-starrail")
        system32 = prefix.appendingPathComponent("drive_c/windows/system32")
        source = root.appendingPathComponent("download/umpdc.dll")
        let fm = FileManager.default
        try fm.createDirectory(at: system32, withIntermediateDirectories: true)
        try fm.createDirectory(at: source.deletingLastPathComponent(), withIntermediateDirectories: true)
        try patchDLL.write(to: source)
        if stock { try stockDLL.write(to: system32.appendingPathComponent("umpdc.dll")) }
        try Data("unrelated".utf8).write(to: system32.appendingPathComponent("kernel32.dll"))
    }

    func url(_ name: String) -> URL { system32.appendingPathComponent(name) }
    var target: URL { url("umpdc.dll") }
    var hidden: URL { url(PrivateServerPatchRecord.hiddenName("umpdc.dll", sessionID: sessionID)) }

    func place(_ files: PrivateServerPatchFiles = PrivateServerPatchFiles()) throws {
        try files.place(sourceDLL: source, prefix: prefix, sessionID: sessionID, record: &record, persist: journal.persist)
    }

    func restore(_ files: PrivateServerPatchFiles = PrivateServerPatchFiles()) -> PrivateServerPatchRestoreOutcome {
        files.restore(prefix: prefix, sessionID: sessionID, record: &record, persist: journal.persist)
    }

    /// Names, kinds, bytes and inodes of system32; never follows links.
    func snapshot() throws -> [String: String] {
        var result: [String: String] = [:]
        func walk(_ url: URL, _ prefix: String) throws {
            for name in try FileManager.default.contentsOfDirectory(atPath: url.path) {
                let child = url.appendingPathComponent(name), key = prefix + name
                var info = stat()
                guard lstat(child.path, &info) == 0 else { throw LauncherError.io("lstat") }
                switch info.st_mode & S_IFMT {
                case S_IFLNK: result[key] = "link:" + (try FileManager.default.destinationOfSymbolicLink(atPath: child.path))
                case S_IFDIR: result[key] = "dir"; try walk(child, key + "/")
                default: result[key] = "file:\(info.st_ino):\(info.st_nlink):" + (try Data(contentsOf: child)).base64EncodedString()
                }
            }
        }
        try walk(system32, "")
        return result
    }
}

/// Models death at the first time a step is reached and records that it was.
private final class CrashPoint: Sendable {
    private let step: PrivateServerPatchStep
    private let seen = Mutex(false)
    init(_ step: PrivateServerPatchStep) { self.step = step }
    var reached: Bool { seen.withLock { $0 } }
    var files: PrivateServerPatchFiles {
        PrivateServerPatchFiles(hook: { [self] current in
            guard current == step, seen.withLock({ let was = $0; $0 = true; return !was }) else { return }
            throw SimulatedCrash()
        })
    }
}

private func inPlaceOverwrite(_ url: URL, _ data: Data) throws {
    let handle = try FileHandle(forWritingTo: url)
    defer { try? handle.close() }
    try handle.truncate(atOffset: 0)
    try handle.write(contentsOf: data)
}

@Suite(.timeLimit(.minutes(1))) struct PrivateServerPatchFilesTests {
    @Test(arguments: [false, true]) func placesVerifiedPatchAndRestoresExactBaseline(stock: Bool) throws {
        let f = try PatchFixture(stock: stock)
        let baseline = try f.snapshot()
        try f.place()
        let record = try #require(f.record)
        #expect(record.state == .placed && record.fileName == "umpdc.dll" && record.dllStem == "umpdc")
        #expect(record.size == Int64(patchDLL.count))
        #expect(f.journal.durable == record)
        #expect(try Data(contentsOf: f.target) == patchDLL)
        if stock {
            #expect(record.original?.state == .hidden)
            #expect(try Data(contentsOf: f.hidden) == stockDLL)
        } else {
            #expect(record.original == nil)
        }
        try record.validate(prefix: f.prefix, sessionID: f.sessionID)

        #expect(f.restore() == .clean)
        #expect(f.record == nil && f.journal.durable == nil)
        #expect(try f.snapshot() == baseline) // Includes the original inode.
        #expect(try Data(contentsOf: f.source) == patchDLL)

        // Idempotent, also with the stale pre-clear record.
        #expect(f.restore() == .clean)
        f.record = record
        #expect(f.restore() == .clean)
        #expect(try f.snapshot() == baseline)
    }

    @Test(arguments: [false, true]) func secondPlaceIsBusy(stock: Bool) throws {
        let f = try PatchFixture(stock: stock)
        try f.place()
        let placed = try f.snapshot()
        #expect(throws: PrivateServerPatchError.busy) { try f.place() }
        #expect(try f.snapshot() == placed)
        #expect(f.restore() == .clean)
    }

    enum Tamper: String, CaseIterable { case rewrittenInPlace, replaced, removedAndRecreated }

    @Test(arguments: Tamper.allCases, [false, true])
    func tamperedPatchIsRetainedWithTheOriginal(_ tamper: Tamper, stock: Bool) throws {
        let f = try PatchFixture(stock: stock)
        try f.place()
        let foreign = Data("something else wrote this".utf8)
        switch tamper {
        case .rewrittenInPlace: try inPlaceOverwrite(f.target, foreign)
        case .replaced: try foreign.write(to: f.target, options: .atomic)
        case .removedAndRecreated:
            try FileManager.default.removeItem(at: f.target)
            try foreign.write(to: f.target)
        }
        let before = try f.snapshot()
        guard case .conflict(let retained) = f.restore() else { Issue.record("Expected a conflict"); return }
        #expect(retained.contains("umpdc.dll"))
        #expect(f.record != nil && f.journal.durable != nil)
        #expect(try f.snapshot() == before)
        #expect(try Data(contentsOf: f.target) == foreign)
        if stock {
            #expect(retained.contains(f.hidden.lastPathComponent))
            #expect(try Data(contentsOf: f.hidden) == stockDLL)
        }
    }

    @Test func changedHiddenOriginalIsNeverPutBack() throws {
        let f = try PatchFixture(stock: true)
        try f.place()
        try inPlaceOverwrite(f.hidden, Data("changed".utf8))
        #expect(f.restore() == .conflict(retained: [f.hidden.lastPathComponent]))
        #expect(!FileManager.default.fileExists(atPath: f.target.path))
        #expect(try Data(contentsOf: f.hidden) == Data("changed".utf8))
    }

    @Test(arguments: PrivateServerPatchStep.placeSteps, [false, true])
    func crashDuringPlaceRestoresFromTheDurableRecord(_ step: PrivateServerPatchStep, stock: Bool) throws {
        let hideSteps: [PrivateServerPatchStep] = [.beforeHideRename, .afterHideRename, .afterHidePersist]
        let applies = stock || !hideSteps.contains(step)
        let f = try PatchFixture(stock: stock)
        let baseline = try f.snapshot()
        let crash = CrashPoint(step)
        if applies {
            #expect(throws: SimulatedCrash.self) { try f.place(crash.files) }
        } else {
            try f.place(crash.files)
        }
        #expect(crash.reached == applies)
        // A restarted process only has what reached the journal.
        f.record = f.journal.durable
        #expect(f.record != nil)
        #expect(f.restore() == .clean)
        #expect(f.journal.durable == nil)
        #expect(try f.snapshot() == baseline)
    }

    @Test(arguments: PrivateServerPatchStep.placeSteps, [false, true])
    func crashDuringPlaceRestoresFromTheInMemoryRecord(_ step: PrivateServerPatchStep, stock: Bool) throws {
        let f = try PatchFixture(stock: stock)
        let baseline = try f.snapshot()
        do { try f.place(CrashPoint(step).files) } catch is SimulatedCrash {}
        #expect(f.restore() == .clean)
        #expect(try f.snapshot() == baseline)
    }

    @Test(arguments: PrivateServerPatchStep.restoreSteps, [false, true])
    func crashDuringRestoreIsFinishedByTheNextRestore(_ step: PrivateServerPatchStep, stock: Bool) throws {
        let originalSteps: [PrivateServerPatchStep] = [.beforeOriginalRestore, .afterOriginalRestore]
        let applies = stock || !originalSteps.contains(step)
        let f = try PatchFixture(stock: stock)
        let baseline = try f.snapshot()
        try f.place()
        let crash = CrashPoint(step)
        let outcome = f.restore(crash.files)
        #expect(crash.reached == applies)
        if applies {
            guard case .pending = outcome else { Issue.record("Expected pending, got \(outcome)"); return }
            #expect(f.record != nil && f.journal.durable != nil)
            f.record = f.journal.durable
            #expect(f.restore() == .clean)
        } else {
            #expect(outcome == .clean)
        }
        #expect(f.journal.durable == nil)
        #expect(try f.snapshot() == baseline)
    }

    @Test(arguments: 0..<4, [false, true])
    func journalFailureDuringPlaceIsRecoverable(write: Int, stock: Bool) throws {
        let f = try PatchFixture(stock: stock)
        let baseline = try f.snapshot()
        f.journal.failAtWrite = write
        #expect(throws: LauncherError.io("Injected journal failure")) { try f.place() }
        f.journal.failAtWrite = nil
        #expect(f.restore() == .clean)
        #expect(f.record == nil && f.journal.durable == nil)
        #expect(try f.snapshot() == baseline)
    }

    @Test func failedClearKeepsOwnership() throws {
        let f = try PatchFixture(stock: true)
        let baseline = try f.snapshot()
        try f.place()
        f.journal.failAtWrite = f.journal.writes
        guard case .pending = f.restore() else { Issue.record("Expected pending"); return }
        #expect(f.record != nil)
        f.journal.failAtWrite = nil
        #expect(f.restore() == .clean)
        #expect(try f.snapshot() == baseline)
    }

    @Test func partialStageIsRemovedByItsIdentity() throws {
        let f = try PatchFixture(stock: true)
        let baseline = try f.snapshot()
        #expect(throws: SimulatedCrash.self) { try f.place(CrashPoint(.beforePublish).files) }
        let stage = f.url(PrivateServerPatchRecord.stageName("umpdc.dll", sessionID: f.sessionID))
        try inPlaceOverwrite(stage, Data("part".utf8))
        #expect(f.restore() == .clean)
        #expect(try f.snapshot() == baseline)
    }

    @Test func unrecordedNonEmptyStageIsRetained() throws {
        let f = try PatchFixture(stock: true)
        #expect(throws: SimulatedCrash.self) { try f.place(CrashPoint(.afterStageCreate).files) }
        f.record = f.journal.durable
        let stage = f.url(PrivateServerPatchRecord.stageName("umpdc.dll", sessionID: f.sessionID))
        try inPlaceOverwrite(stage, Data("not ours".utf8))
        guard case .conflict(let retained) = f.restore() else { Issue.record("Expected a conflict"); return }
        #expect(retained.contains(stage.lastPathComponent))
        #expect(try Data(contentsOf: stage) == Data("not ours".utf8))
    }

    @Test func foreignEntryInTheRemovalAreaIsRetained() throws {
        let f = try PatchFixture(stock: true)
        try f.place()
        let area = f.url(PrivateServerPatchRecord.removalAreaName(sessionID: f.sessionID))
        try Data("foreign".utf8).write(to: area.appendingPathComponent("note"))
        #expect(f.restore() == .conflict(retained: [area.lastPathComponent + "/note"]))
        #expect(f.record != nil)
        #expect(try Data(contentsOf: f.target) == stockDLL)
        try FileManager.default.removeItem(at: area.appendingPathComponent("note"))
        #expect(f.restore() == .clean)
        #expect(!FileManager.default.fileExists(atPath: area.path))
    }

    @Test func replacedPrefixIsNeverTouched() throws {
        let f = try PatchFixture(stock: true)
        try f.place()
        try FileManager.default.moveItem(at: f.prefix, to: f.root.appendingPathComponent("retired"))
        try FileManager.default.createDirectory(at: f.system32, withIntermediateDirectories: true)
        try patchDLL.write(to: f.target)
        #expect(f.restore() == .conflict(retained: ["prefix"]))
        #expect(try Data(contentsOf: f.target) == patchDLL)
    }

    enum Refusal: String, CaseIterable {
        case stage, hidden, removalArea, otherSession, differentlyCased, symlinkedTarget, directoryTarget, hardLinkedTarget
        case symlinkedSystem32, missingSystem32, symlinkedSource, hardLinkedSource, missingSource, oversizedSource, badName
    }

    @Test(arguments: Refusal.allCases) func preflightRefusesWithZeroChanges(_ refusal: Refusal) throws {
        let f = try PatchFixture(stock: true)
        let fm = FileManager.default
        let other = f.root.appendingPathComponent("elsewhere")
        try fm.createDirectory(at: other, withIntermediateDirectories: true)
        var source = f.source
        switch refusal {
        case .stage: try Data().write(to: f.url(PrivateServerPatchRecord.stageName("umpdc.dll", sessionID: f.sessionID)))
        case .hidden: try Data().write(to: f.hidden)
        case .removalArea:
            try fm.createDirectory(at: f.url(PrivateServerPatchRecord.removalAreaName(sessionID: f.sessionID)),
                withIntermediateDirectories: false)
        case .otherSession: try Data().write(to: f.url(PrivateServerPatchRecord.hiddenName("umpdc.dll", sessionID: UUID())))
        case .differentlyCased: try fm.moveItem(at: f.target, to: f.url("UMPDC.dll"))
        case .symlinkedTarget:
            try fm.removeItem(at: f.target)
            try fm.createSymbolicLink(at: f.target, withDestinationURL: f.source)
        case .directoryTarget:
            try fm.removeItem(at: f.target)
            try fm.createDirectory(at: f.target, withIntermediateDirectories: false)
        case .hardLinkedTarget: try fm.linkItem(at: f.target, to: other.appendingPathComponent("copy.dll"))
        case .symlinkedSystem32:
            try fm.moveItem(at: f.system32, to: other.appendingPathComponent("system32"))
            try fm.createSymbolicLink(at: f.system32, withDestinationURL: other.appendingPathComponent("system32"))
        case .missingSystem32: try fm.moveItem(at: f.system32, to: other.appendingPathComponent("system32"))
        case .symlinkedSource:
            source = other.appendingPathComponent("umpdc.dll")
            try fm.createSymbolicLink(at: source, withDestinationURL: f.source)
        case .hardLinkedSource: try fm.linkItem(at: f.source, to: other.appendingPathComponent("alias.dll"))
        case .missingSource: try fm.removeItem(at: f.source)
        case .oversizedSource:
            let handle = try FileHandle(forWritingTo: f.source)
            try handle.truncate(atOffset: UInt64(PrivateServerPatchFiles.maximumDLLBytes) + 1)
            try handle.close()
        case .badName:
            source = other.appendingPathComponent("bad name.dll")
            try patchDLL.write(to: source)
        }
        let linked = refusal == .symlinkedSystem32 || refusal == .missingSystem32
        let before = linked ? [:] : try f.snapshot()
        #expect(throws: (any Error).self) {
            try PrivateServerPatchFiles().place(sourceDLL: source, prefix: f.prefix, sessionID: f.sessionID,
                record: &f.record, persist: f.journal.persist)
        }
        #expect(f.record == nil && f.journal.writes == 0)
        if !linked { #expect(try f.snapshot() == before) }
    }

    @Test func tamperedRecordIsNotTrusted() throws {
        let f = try PatchFixture(stock: true)
        try f.place()
        let placed = try f.snapshot()
        let record = try #require(f.record)
        #expect(throws: LauncherError.self) { try record.validate(prefix: f.prefix, sessionID: UUID()) }
        #expect(throws: LauncherError.self) { try record.validate(prefix: f.root, sessionID: f.sessionID) }
        var broken = record
        broken.removalArea = nil
        #expect(throws: LauncherError.self) { try broken.validate(prefix: f.prefix, sessionID: f.sessionID) }
        broken = record
        broken.placedIdentity = nil
        f.record = broken
        guard case .pending = f.restore() else { Issue.record("Expected pending"); return }
        #expect(try f.snapshot() == placed)
    }
}
