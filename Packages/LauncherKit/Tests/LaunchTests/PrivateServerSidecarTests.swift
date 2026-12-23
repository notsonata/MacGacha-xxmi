// SPDX-License-Identifier: GPL-3.0-only
// MacGacha — https://github.com/deruta74/MacGacha — see LICENSE and NOTICE (additional term under GPL section 7(b)).
import Darwin
import Foundation
import Synchronization
import Testing
import LauncherCore
import TestSupport
@testable import Launch

/// A sleep completes immediately and moves time to its deadline: no wall-clock pacing.
private final class SidecarClock: Clock, Sendable {
    typealias Instant = ContinuousClock.Instant
    private let epoch = ContinuousClock().now
    private let offset = Mutex(Duration.zero)
    var elapsed: Duration { offset.withLock { $0 } }
    var now: Instant { epoch.advanced(by: elapsed) }
    var minimumResolution: Duration { .nanoseconds(1) }
    func sleep(until deadline: Instant, tolerance: Duration?) async throws {
        try Task.checkCancellation()
        offset.withLock { $0 = max($0, epoch.duration(to: deadline)) }
    }
}

/// A fake child: it exits when told to by a signal or a scripted poll count.
private final class FakeServer: Sendable {
    struct Sent: Equatable, Sendable { let pid: Int32; let signal: Int32 }
    private struct State {
        var sent: [Sent] = []
        var exitCode: Int32?
        var pollsAfterSignal: Int?
        var statusPolls = 0
    }
    private let state = Mutex(State())
    /// Signal that makes the child exit, and how many more polls it stays running.
    private let exitsOn: Int32
    private let delay: Int
    init(exitsOn: Int32 = SIGINT, delay: Int = 0) { self.exitsOn = exitsOn; self.delay = delay }
    var sent: [Sent] { state.withLock { $0.sent } }
    var statusPolls: Int { state.withLock { $0.statusPolls } }
    func exit(_ code: Int32) { state.withLock { $0.exitCode = code } }

    var status: @Sendable (ProcessIdentity) throws -> SessionChildStatus {
        { [self] _ in
            state.withLock { state in
                state.statusPolls += 1
                if let code = state.exitCode { return .exited(code) }
                guard let remaining = state.pollsAfterSignal else { return .running }
                if remaining == 0 { return .exited(0) }
                state.pollsAfterSignal = remaining - 1
                return .running
            }
        }
    }

    /// The leader's PID and start time still match until it has exited; other
    /// PIDs are answered by `others`.
    func isAlive(leader: Int32, or others: FakeDescendants? = nil) -> @Sendable (ProcessIdentity) -> Bool {
        { [self] identity in
            if identity.pid == leader { return state.withLock { $0.exitCode == nil } }
            return others?.isAlive(identity) ?? false
        }
    }

    var signal: @Sendable (Int32, Int32) -> Int32 {
        { [self] pid, number in
            state.withLock { state in
                state.sent.append(Sent(pid: pid, signal: number))
                if number == exitsOn { state.pollsAfterSignal = delay }
                return 0
            }
        }
    }
}

private final class FakeSidecarSpawner: ProcessSpawner, Sendable {
    struct Call: Sendable { let executable: URL; let arguments: [String]; let environment: [String: String]; let directory: URL }
    let identity = ProcessIdentity(pid: 4242, startTime: 9)
    private let state = Mutex([Call]())
    var calls: [Call] { state.withLock { $0 } }
    func spawn(_ executable: URL, arguments: [String], environment: [String: String],
        currentDirectory: URL, output: ProcessOutput) throws -> ProcessIdentity {
        state.withLock { $0.append(Call(executable: executable, arguments: arguments, environment: environment, directory: currentDirectory)) }
        return identity
    }
}

private final class FakeProbe: PrivateServerReadinessProbing, Sendable {
    private let state = Mutex([URL]())
    private let script: @Sendable (Int) async -> Bool
    init(_ script: @escaping @Sendable (Int) async -> Bool) { self.script = script }
    var urls: [URL] { state.withLock { $0 } }
    func isReady(at url: URL) async -> Bool {
        let count = state.withLock { $0.append(url); return $0.count }
        return await script(count)
    }
}

private final class ServerFolder {
    let temp: FixtureDirectory
    let url: URL
    let dotnet: URL

    init(files: [String: Int] = [:]) throws {
        temp = try FixtureDirectory()
        let root = temp.url.resolvingSymlinksInPath()
        url = root.appendingPathComponent("server")
        dotnet = root.appendingPathComponent("sdk/dotnet")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        for (name, mode) in files { try add(url.appendingPathComponent(name), mode: mode) }
    }

    func add(_ file: URL, mode: Int) throws {
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("x".utf8).write(to: file)
        try FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: file.path)
    }

    var resolver: PrivateServerSidecarResolver { PrivateServerSidecarResolver(dotnetSearchPaths: [dotnet]) }
    func resolve(_ environment: [String: String] = [:]) throws -> PrivateServerCommand {
        try resolver.resolve(directory: url, baseEnvironment: environment)
    }
}

private let publishBinary = "bin/Release/net10.0/osx-arm64/publish/March7thHoney"

private let sessionID = UUID()

private func start(_ folder: ServerFolder, server: FakeServer, spawner: FakeSidecarSpawner, probe: FakeProbe,
    clock: SidecarClock, timeout: Duration = .seconds(60),
    descendants: @escaping @Sendable () throws -> [ProcessIdentity] = { [] },
    onSpawn: @escaping @Sendable (ManagedPrivateServer) async throws -> Void = { _ in }) async throws -> ManagedPrivateServer {
    try await PrivateServerSidecar(resolver: folder.resolver).start(directory: folder.url,
        endpoint: PrivateServerEndpoint(parsing: PrivateServerSupport.defaultDispatchURL), sessionID: sessionID,
        spawner: spawner, output: .discard, probe: probe, clock: clock, timeout: timeout, baseEnvironment: [:],
        status: server.status, signal: server.signal, descendants: descendants,
        isAlive: server.isAlive(leader: 4242), onSpawn: onSpawn)
}

/// Marked helpers that outlive their leader. Each leaves after `polls` scans
/// once it has received `exitsOn`.
private final class FakeDescendants: Sendable {
    private struct State { var alive: [Int32: Int?] = [:]; var failing = false; var scans = 0 }
    private let state: Mutex<State>
    private let exitsOn: Int32
    init(_ pids: [Int32], exitsOn: Int32 = SIGKILL) {
        state = Mutex(State(alive: Dictionary(uniqueKeysWithValues: pids.map { ($0, nil) })))
        self.exitsOn = exitsOn
    }
    var scans: Int { state.withLock { $0.scans } }
    func fail() { state.withLock { $0.failing = true } }
    func recover() { state.withLock { $0.failing = false } }
    var scan: @Sendable () throws -> [ProcessIdentity] {
        { [self] in
            try state.withLock { state in
                state.scans += 1
                if state.failing { throw LauncherError.io("injected scan failure") }
                for (pid, remaining) in state.alive {
                    guard let remaining else { continue }
                    if remaining == 0 { state.alive[pid] = nil } else { state.alive[pid] = remaining - 1 }
                }
                return state.alive.keys.sorted().map { ProcessIdentity(pid: $0, startTime: 1) }
            }
        }
    }
    /// PID and start time still name a marked helper.
    var isAlive: @Sendable (ProcessIdentity) -> Bool {
        { [self] identity in state.withLock { $0.alive.keys.contains(identity.pid) && identity.startTime == 1 } }
    }
    /// Wraps a server's signal so that PID-directed signals reach these helpers.
    func signal(_ server: FakeServer) -> @Sendable (Int32, Int32) -> Int32 {
        { [self] pid, number in
            let result = server.signal(pid, number)
            state.withLock { state in
                if number == exitsOn, pid > 0, state.alive.keys.contains(pid), state.alive[pid]! == nil { state.alive[pid] = 0 }
            }
            return result
        }
    }
}

@Suite(.timeLimit(.minutes(1))) struct PrivateServerSidecarTests {
    @Test(arguments: [
        (["March7thHoney", "Program", publishBinary, "Start.command"], "March7thHoney"),
        (["Program", publishBinary, "Start.command"], "Program"),
        ([publishBinary, "Start.command", "Program/Program.csproj"], publishBinary),
    ])
    func compiledBinariesWinInOrder(files: [String], expected: String) throws {
        let folder = try ServerFolder(files: Dictionary(uniqueKeysWithValues: files.map { ($0, 0o755) }))
        let command = try folder.resolve()
        #expect(command.executable.path == folder.url.appendingPathComponent(expected).path)
        #expect(command.arguments.isEmpty && command.workingDirectory == folder.url)
    }

    @Test func startCommandRunsThroughBashBeforeTheProject() throws {
        let folder = try ServerFolder(files: ["March7thHoney": 0o644, "Start.command": 0o644, "Program/Program.csproj": 0o644])
        let command = try folder.resolve()
        #expect(command.executable.path == "/bin/bash")
        #expect(command.arguments == ["Start.command"] && command.workingDirectory == folder.url)
    }

    @Test func projectNeedsDotnet() throws {
        let folder = try ServerFolder(files: ["Program/Program.csproj": 0o644])
        #expect(throws: LauncherError.io("The private server needs the .NET SDK (dotnet), which was not found")) {
            try folder.resolve()
        }
        let onPath = folder.temp.url.resolvingSymlinksInPath().appendingPathComponent("tools/dotnet")
        try folder.add(onPath, mode: 0o755)
        #expect(try folder.resolve(["PATH": "relative:" + onPath.deletingLastPathComponent().path]).executable.path == onPath.path)
        try folder.add(folder.dotnet, mode: 0o755)
        let command = try folder.resolve(["PATH": onPath.deletingLastPathComponent().path])
        #expect(command.executable.path == folder.dotnet.path)
        #expect(command.arguments == ["run", "--project", "Program/Program.csproj"])
        #expect(command.workingDirectory == folder.url)
    }

    @Test func environmentIsControlled() throws {
        let folder = try ServerFolder(files: ["Start.command": 0o644])
        let command = try folder.resolve(["HOME": "/Users/x", "USER": "x", "LOGNAME": "x", "TMPDIR": "/tmp/x", "LANG": "en_US.UTF-8",
            "LC_ALL": "C", "PATH": "/evil", "HTTP_PROXY": "http://proxy", "DYLD_INSERT_LIBRARIES": "/evil"])
        #expect(command.environment == ["HOME": "/Users/x", "USER": "x", "LOGNAME": "x", "TMPDIR": "/tmp/x", "LANG": "en_US.UTF-8",
            "LC_ALL": "C", "DOTNET_CLI_TELEMETRY_OPTOUT": "1",
            "PATH": "/usr/local/share/dotnet:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"])
    }

    @Test func linksAndUnrelatedFoldersAreNotRunnable() throws {
        let folder = try ServerFolder(files: ["Program": 0o644])
        let outside = folder.temp.url.resolvingSymlinksInPath().appendingPathComponent("outside")
        try folder.add(outside, mode: 0o755)
        try FileManager.default.createSymbolicLink(at: folder.url.appendingPathComponent("March7thHoney"), withDestinationURL: outside)
        try FileManager.default.createSymbolicLink(at: folder.url.appendingPathComponent("Start.command"), withDestinationURL: outside)
        #expect(throws: LauncherError.io("No runnable private server was found in the selected folder")) { try folder.resolve() }
    }

    @Test func readinessSucceedsOnTheThirdPoll() async throws {
        let folder = try ServerFolder(files: ["March7thHoney": 0o755])
        let server = FakeServer(), spawner = FakeSidecarSpawner(), clock = SidecarClock()
        let probe = FakeProbe { $0 == 3 }
        let managed = try await start(folder, server: server, spawner: spawner, probe: probe, clock: clock)
        #expect(managed.identity == spawner.identity && managed.processGroupID == spawner.identity.pid)
        #expect(probe.urls.count == 3)
        #expect(probe.urls.first?.absoluteString == "http://127.0.0.1:21000/query_dispatch")
        #expect(clock.elapsed == .milliseconds(500))
        #expect(server.sent.isEmpty)
        #expect(spawner.calls.count == 1)
        #expect(spawner.calls.first?.executable == managed.command.executable)
        #expect(spawner.calls.first?.directory == folder.url)
    }

    @Test func earlyExitAbortsWithoutWaitingForTheTimeout() async throws {
        let folder = try ServerFolder(files: ["March7thHoney": 0o755])
        let server = FakeServer(), spawner = FakeSidecarSpawner(), clock = SidecarClock()
        let probe = FakeProbe { _ in server.exit(3); return false }
        await #expect(throws: LauncherError.processFailed(executable: "March7thHoney", exitCode: 3, stderrTail: "")) {
            try await start(folder, server: server, spawner: spawner, probe: probe, clock: clock)
        }
        #expect(probe.urls.count == 1 && clock.elapsed == .milliseconds(250))
        // The leader is gone and nothing marked remains: its group number may
        // already be reused, so nothing is signalled.
        #expect(server.sent.isEmpty)
    }

    @Test func anotherServerAnsweringDoesNotHideAnExit() async throws {
        let folder = try ServerFolder(files: ["March7thHoney": 0o755])
        let server = FakeServer()
        let probe = FakeProbe { _ in server.exit(1); return true }
        await #expect(throws: LauncherError.self) {
            try await start(folder, server: server, spawner: FakeSidecarSpawner(), probe: probe, clock: SidecarClock())
        }
    }

    @Test func timeoutStopsTheServerWithSIGINT() async throws {
        let folder = try ServerFolder(files: ["March7thHoney": 0o755])
        let server = FakeServer(), clock = SidecarClock()
        let probe = FakeProbe { _ in false }
        await #expect(throws: LauncherError.io("The private server did not become ready in time")) {
            try await start(folder, server: server, spawner: FakeSidecarSpawner(), probe: probe, clock: clock, timeout: .seconds(1))
        }
        #expect(probe.urls.count == 5)
        #expect(server.sent == [.init(pid: -4242, signal: SIGINT)])
    }

    @Test func cancellationStopsTheServerCleanly() async throws {
        let folder = try ServerFolder(files: ["March7thHoney": 0o755])
        // Stays alive for two polls after SIGINT: cleanup must survive the cancellation.
        let server = FakeServer(delay: 2), clock = SidecarClock()
        let entered = TestEvent()
        let probe = FakeProbe { _ in
            entered.signal()
            try? await TestEvent().wait() // Held until the caller is cancelled.
            return false
        }
        let task = Task {
            try await start(folder, server: server, spawner: FakeSidecarSpawner(), probe: probe, clock: clock)
        }
        try await entered.wait()
        task.cancel()
        await #expect(throws: LauncherError.cancelled) { try await task.value }
        #expect(server.sent == [.init(pid: -4242, signal: SIGINT)])
        #expect(clock.elapsed == .milliseconds(300))
    }

    @Test func stopSendsSIGINTFirstAndSkipsSIGKILLWithinGrace() async {
        let server = FakeServer(delay: 3), clock = SidecarClock()
        let outcome = await PrivateServerSidecar().stop(identity: .init(pid: 77, startTime: 1), processGroupID: 77, clock: clock,
            status: server.status, signal: server.signal, isAlive: server.isAlive(leader: 77))
        #expect(outcome == .stopped)
        #expect(server.sent == [.init(pid: -77, signal: SIGINT)])
        #expect(clock.elapsed == .milliseconds(400))
    }

    @Test func stopEscalatesToSIGKILLAfterGrace() async {
        let server = FakeServer(exitsOn: SIGKILL), clock = SidecarClock()
        let outcome = await PrivateServerSidecar().stop(identity: .init(pid: 77, startTime: 1), processGroupID: 77, clock: clock,
            status: server.status, signal: server.signal, isAlive: server.isAlive(leader: 77))
        #expect(outcome == .stopped)
        #expect(server.sent == [.init(pid: -77, signal: SIGINT), .init(pid: -77, signal: SIGKILL)])
        #expect(clock.elapsed == .seconds(5) + .milliseconds(100))
    }

    @Test func stopIsBoundedForAnUnkillableProcess() async {
        let server = FakeServer(exitsOn: 0), clock = SidecarClock()
        let outcome = await PrivateServerSidecar().stop(identity: .init(pid: 77, startTime: 1), processGroupID: 77, clock: clock,
            status: server.status, signal: server.signal, isAlive: server.isAlive(leader: 77))
        #expect(outcome == .uncertain(reason: "The private server did not stop"))
        #expect(server.sent.map(\.signal) == [SIGINT, SIGKILL])
        #expect(clock.elapsed == .seconds(7))
    }

    @Test func stopDoesNotSignalAnExitedProcessOrAnUnsafeGroup() async {
        let server = FakeServer()
        server.exit(0)
        let outcome = await PrivateServerSidecar().stop(identity: .init(pid: 77, startTime: 1), processGroupID: 77,
            clock: SidecarClock(), status: server.status, signal: server.signal)
        #expect(outcome == .stopped && server.sent.isEmpty && server.statusPolls == 1)
        // An unsafe group is never signalled; the leader is then signalled by PID.
        let running = FakeServer()
        for group in [Int32(-1), 0, 1] {
            _ = await PrivateServerSidecar().stop(identity: .init(pid: 77, startTime: 1), processGroupID: group, clock: SidecarClock(),
                status: running.status, signal: running.signal, isAlive: running.isAlive(leader: 77))
        }
        #expect(running.sent.allSatisfy { $0.pid == 77 })
    }

    @Test func serverEnvironmentCarriesTheSessionMarker() async throws {
        let folder = try ServerFolder(files: ["March7thHoney": 0o755])
        let spawner = FakeSidecarSpawner()
        let managed = try await start(folder, server: FakeServer(), spawner: spawner, probe: FakeProbe { _ in true }, clock: SidecarClock())
        #expect(spawner.calls.first?.environment[PrivateServerSidecarResolver.sessionEnvironmentKey] == sessionID.uuidString)
        #expect(managed.command.environment[PrivateServerSidecarResolver.sessionEnvironmentKey] == sessionID.uuidString)
    }

    @Test func onSpawnRunsBeforeTheFirstReadinessPoll() async throws {
        let folder = try ServerFolder(files: ["March7thHoney": 0o755])
        let probe = FakeProbe { $0 == 2 }
        let pollsAtSpawn = Mutex<[Int]>([])
        let managed = try await start(folder, server: FakeServer(), spawner: FakeSidecarSpawner(), probe: probe,
            clock: SidecarClock(), onSpawn: { server in
            #expect(server.identity == ProcessIdentity(pid: 4242, startTime: 9))
            pollsAtSpawn.withLock { $0.append(probe.urls.count) }
        })
        #expect(pollsAtSpawn.withLock { $0 } == [0])
        #expect(managed.processGroupID == 4242)
    }

    @Test func onSpawnFailureStopsTheSpawnedServer() async throws {
        let folder = try ServerFolder(files: ["March7thHoney": 0o755])
        let server = FakeServer(), probe = FakeProbe { _ in true }
        await #expect(throws: LauncherError.io("journal unavailable")) {
            try await start(folder, server: server, spawner: FakeSidecarSpawner(), probe: probe, clock: SidecarClock(), onSpawn: { _ in
                throw LauncherError.io("journal unavailable")
            })
        }
        #expect(probe.urls.isEmpty)
        #expect(server.sent == [.init(pid: -4242, signal: SIGINT)])
    }

    @Test func readinessFailureDrainsADescendantThatOutlivesItsLeader() async throws {
        let folder = try ServerFolder(files: ["March7thHoney": 0o755])
        let server = FakeServer(), descendants = FakeDescendants([5000]), clock = SidecarClock()
        await #expect(throws: LauncherError.io("The private server did not become ready in time")) {
            try await PrivateServerSidecar(resolver: folder.resolver).start(directory: folder.url,
                endpoint: PrivateServerEndpoint(parsing: PrivateServerSupport.defaultDispatchURL), sessionID: sessionID,
                spawner: FakeSidecarSpawner(), output: .discard, probe: FakeProbe { _ in false }, clock: clock,
                timeout: .seconds(1), baseEnvironment: [:], status: server.status, signal: descendants.signal(server),
                descendants: descendants.scan, isAlive: server.isAlive(leader: 4242, or: descendants))
        }
        // The group SIGINT reaches only the leader here; the helper needs SIGKILL by PID.
        #expect(server.sent == [.init(pid: -4242, signal: SIGINT), .init(pid: 5000, signal: SIGKILL)])
        #expect(try descendants.scan().isEmpty)
    }

    @Test func shutdownWaitsForADescendantAfterTheLeaderExits() async {
        let server = FakeServer(), descendants = FakeDescendants([5000]), clock = SidecarClock()
        let outcome = await PrivateServerSidecar().stop(identity: .init(pid: 77, startTime: 1), processGroupID: 77, clock: clock,
            status: server.status, signal: descendants.signal(server), descendants: descendants.scan,
            isAlive: server.isAlive(leader: 77, or: descendants))
        #expect(outcome == .stopped)
        // The leader is gone at escalation, so its group is not signalled again.
        #expect(server.sent == [.init(pid: -77, signal: SIGINT), .init(pid: 5000, signal: SIGKILL)])
        #expect(clock.elapsed == .seconds(5) + .milliseconds(100))
    }

    @Test func aDescendantThatSurvivesSIGKILLIsUncertain() async {
        let server = FakeServer(), descendants = FakeDescendants([5000], exitsOn: 0)
        let outcome = await PrivateServerSidecar().stop(identity: .init(pid: 77, startTime: 1), processGroupID: 77,
            clock: SidecarClock(), status: server.status, signal: descendants.signal(server), descendants: descendants.scan,
            isAlive: server.isAlive(leader: 77, or: descendants))
        #expect(outcome == .uncertain(reason: "The private server did not stop"))
    }

    @Test func aFailedScanOrStatusIsUncertainAndSignalsNothing() async {
        let server = FakeServer(), descendants = FakeDescendants([])
        descendants.fail()
        let outcome = await PrivateServerSidecar().stop(identity: .init(pid: 77, startTime: 1), processGroupID: 77,
            clock: SidecarClock(), status: server.status, signal: server.signal, descendants: descendants.scan)
        #expect(outcome == .uncertain(reason: "Private server state could not be inspected"))
        #expect(server.sent.isEmpty)
        let unreadable = await PrivateServerSidecar().stop(identity: .init(pid: 77, startTime: 1), processGroupID: 77,
            clock: SidecarClock(), status: { _ in throw LauncherError.io("unreadable") }, signal: server.signal)
        #expect(unreadable == .uncertain(reason: "Private server state could not be inspected"))
        #expect(server.sent.isEmpty)
    }

    @Test func aRefusedSignalIsUncertain() async {
        let server = FakeServer()
        let outcome = await PrivateServerSidecar().stop(identity: .init(pid: 77, startTime: 1), processGroupID: 77,
            clock: SidecarClock(), status: server.status, signal: { _, _ in errno = EPERM; return -1 },
            isAlive: server.isAlive(leader: 77))
        #expect(outcome == .uncertain(reason: "The private server could not be signalled"))
        let gone = await PrivateServerSidecar().stop(identity: .init(pid: 77, startTime: 1), processGroupID: 77,
            clock: SidecarClock(), status: FakeServer(exitsOn: 0, delay: 0).status, signal: { _, _ in errno = ESRCH; return -1 },
            isAlive: { _ in true })
        // ESRCH only means it was already gone; the poll still has to confirm it.
        #expect(gone == .uncertain(reason: "The private server did not stop"))
    }

    @Test func aPendingLaunchWithoutAnIdentityStopsMarkedProcessesByPID() async {
        let server = FakeServer(), descendants = FakeDescendants([5000, 5001], exitsOn: SIGINT)
        let outcome = await PrivateServerSidecar().stop(identity: nil, processGroupID: nil, clock: SidecarClock(),
            status: server.status, signal: descendants.signal(server), descendants: descendants.scan,
            isAlive: descendants.isAlive)
        #expect(outcome == .stopped)
        #expect(server.sent == [.init(pid: 5000, signal: SIGINT), .init(pid: 5001, signal: SIGINT)])
    }

    @Test func aDescendantNoLongerAliveAtSignalTimeIsNeverSignalled() async {
        // 5000 stays in every scan but its PID and start time no longer match a
        // live process when the signal would go out; 5001 is live and leaves.
        let server = FakeServer(), descendants = FakeDescendants([5000, 5001], exitsOn: SIGINT)
        let checked = Mutex<[ProcessIdentity]>([])
        let outcome = await PrivateServerSidecar().stop(identity: nil, processGroupID: nil, clock: SidecarClock(),
            status: server.status, signal: descendants.signal(server), descendants: descendants.scan,
            isAlive: { identity in
                checked.withLock { $0.append(identity) }
                return identity.pid == 5001 && descendants.isAlive(identity)
            })
        #expect(server.sent == [.init(pid: 5001, signal: SIGINT)])
        #expect(!server.sent.contains { $0.pid == 5000 })
        #expect(checked.withLock { $0 }.contains(ProcessIdentity(pid: 5000, startTime: 1)))
        // It is never confirmed gone either, so ownership is kept.
        #expect(outcome == .uncertain(reason: "The private server did not stop"))
    }

    @Test func aLeaderThatExitsBeforeEscalationDoesNotGetAGroupSIGKILL() async {
        // The leader answers running for every grace poll and exits just before
        // the escalation check: a state captured during the grace wait would
        // still say it was alive.
        let server = FakeServer(exitsOn: SIGINT, delay: 50), descendants = FakeDescendants([5000])
        let clock = SidecarClock()
        let outcome = await PrivateServerSidecar().stop(identity: .init(pid: 77, startTime: 1), processGroupID: 77, clock: clock,
            status: server.status, signal: descendants.signal(server), descendants: descendants.scan,
            isAlive: server.isAlive(leader: 77, or: descendants))
        #expect(outcome == .stopped)
        #expect(server.sent == [.init(pid: -77, signal: SIGINT), .init(pid: 5000, signal: SIGKILL)])
        #expect(!server.sent.contains(.init(pid: -77, signal: SIGKILL)) && !server.sent.contains(.init(pid: 77, signal: SIGKILL)))
    }

    @Test func aFailureAfterTheSpawnScansForTheSpawnedServer() async throws {
        let folder = try ServerFolder(files: ["March7thHoney": 0o755])
        let server = FakeServer(), scanned = Mutex<[ProcessIdentity?]>([])
        await #expect(throws: LauncherError.io("The private server did not become ready in time")) {
            try await PrivateServerSidecar(resolver: folder.resolver).start(directory: folder.url,
                endpoint: PrivateServerEndpoint(parsing: PrivateServerSupport.defaultDispatchURL), sessionID: sessionID,
                spawner: FakeSidecarSpawner(), output: .discard, probe: FakeProbe { _ in false }, clock: SidecarClock(),
                timeout: .seconds(1), baseEnvironment: [:], status: server.status, signal: server.signal,
                descendants: { scanned.withLock { $0.append(nil) }; return [] },
                descendantsForServer: { managed in { scanned.withLock { $0.append(managed.identity) }; return [] } })
        }
        let seen = scanned.withLock { $0 }
        #expect(!seen.isEmpty && seen.allSatisfy { $0 == ProcessIdentity(pid: 4242, startTime: 9) })
    }
    @Test func aLeaderSeenExitingDuringReadinessIsNeverAskedAboutOrSignalledAgain() async throws {
        let folder = try ServerFolder(files: ["March7thHoney": 0o755])
        let server = FakeServer(), descendants = FakeDescendants([5000], exitsOn: SIGINT)
        let probe = FakeProbe { _ in server.exit(3); return false }
        await #expect(throws: LauncherError.processFailed(executable: "March7thHoney", exitCode: 3, stderrTail: "")) {
            try await PrivateServerSidecar(resolver: folder.resolver).start(directory: folder.url,
                endpoint: PrivateServerEndpoint(parsing: PrivateServerSupport.defaultDispatchURL), sessionID: sessionID,
                spawner: FakeSidecarSpawner(), output: .discard, probe: probe, clock: SidecarClock(),
                baseEnvironment: [:], status: server.status, signal: descendants.signal(server),
                descendants: descendants.scan, isAlive: server.isAlive(leader: 4242, or: descendants))
        }
        // Two readiness reads: running, then the exit that reaped the child.
        // Cleanup never reads its status again, never signals its group or PID,
        // and still stops the marked helper by PID.
        #expect(server.statusPolls == 2)
        #expect(server.sent == [.init(pid: 5000, signal: SIGINT)])
        #expect(try descendants.scan().isEmpty)
    }

    @Test func aRunningStatusForAReusedLeaderPIDNeverSignalsTheGroup() async {
        // The status seam still says running, but the PID and start time no
        // longer name the leader: the number may now belong to someone else.
        let server = FakeServer(), descendants = FakeDescendants([5000])
        let checked = Mutex<[ProcessIdentity]>([])
        let leader = ProcessIdentity(pid: 77, startTime: 1)
        let outcome = await PrivateServerSidecar().stop(identity: leader, processGroupID: 77, clock: SidecarClock(),
            status: server.status, signal: descendants.signal(server), descendants: descendants.scan,
            isAlive: { identity in
                checked.withLock { $0.append(identity) }
                return identity != leader && descendants.isAlive(identity)
            })
        #expect(checked.withLock { $0 }.contains(leader))
        #expect(!server.sent.contains { $0.pid == -77 || $0.pid == 77 })
        // The leader read once, then known gone; the helper is stopped by PID.
        #expect(server.statusPolls == 1)
        #expect(server.sent == [.init(pid: 5000, signal: SIGINT), .init(pid: 5000, signal: SIGKILL)])
        #expect(outcome == .stopped)
    }
    @Test func aLeaderExitSeenBeforeAFailedScanIsKeptForTheNextAttempt() async {
        let server = FakeServer(), descendants = FakeDescendants([5000], exitsOn: SIGINT)
        server.exit(1)
        descendants.fail()
        let leader = ProcessIdentity(pid: 77, startTime: 1), state = PrivateServerLeaderState()
        let first = await PrivateServerSidecar().stop(identity: leader, processGroupID: 77, clock: SidecarClock(),
            status: server.status, signal: descendants.signal(server), descendants: descendants.scan,
            isAlive: server.isAlive(leader: 77, or: descendants), leaderState: state)
        // The scan failed, so nothing is signalled, but the exit already read is kept.
        #expect(first == .uncertain(reason: "Private server state could not be inspected"))
        #expect(server.sent.isEmpty)
        #expect(state.isExited)
        #expect(server.statusPolls == 1)

        descendants.recover()
        let second = await PrivateServerSidecar().stop(identity: leader, processGroupID: 77, clock: SidecarClock(),
            status: server.status, signal: descendants.signal(server), descendants: descendants.scan,
            isAlive: server.isAlive(leader: 77, or: descendants), leaderState: state)
        #expect(second == .stopped)
        // Never asked about again, and neither its group nor its PID is signalled.
        #expect(server.statusPolls == 1)
        #expect(server.sent == [.init(pid: 5000, signal: SIGINT)])
    }

    @Test func aResolvedCommandIsSpawnedExactlyAsGiven() async throws {
        let folder = try ServerFolder(files: ["March7thHoney": 0o755])
        let command = PrivateServerCommand(executable: URL(fileURLWithPath: "/elsewhere/dotnet"), arguments: ["run"],
            workingDirectory: folder.url, environment: ["PATH": "/usr/bin"])
        let server = FakeServer(), spawner = FakeSidecarSpawner()
        let managed = try await PrivateServerSidecar(resolver: folder.resolver).start(command: command,
            endpoint: PrivateServerEndpoint(parsing: PrivateServerSupport.defaultDispatchURL), sessionID: sessionID,
            spawner: spawner, output: .discard, probe: FakeProbe { _ in true }, clock: SidecarClock(),
            status: server.status, signal: server.signal, isAlive: server.isAlive(leader: 4242))
        let call = try #require(spawner.calls.first)
        #expect(spawner.calls.count == 1)
        #expect(call.executable == command.executable && call.arguments == ["run"] && call.directory == folder.url)
        #expect(call.environment == ["PATH": "/usr/bin",
            PrivateServerSidecarResolver.sessionEnvironmentKey: sessionID.uuidString])
        #expect(managed.command.executable == command.executable)
    }
}
