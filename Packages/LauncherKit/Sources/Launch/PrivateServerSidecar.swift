// SPDX-License-Identifier: GPL-3.0-only
// MacGacha — https://github.com/deruta74/MacGacha — see LICENSE and NOTICE (additional term under GPL section 7(b)).
import Darwin
import Foundation
import LauncherCore
import Synchronization

public struct PrivateServerCommand: Equatable, Sendable {
    public let executable: URL
    public let arguments: [String]
    public let workingDirectory: URL
    public let environment: [String: String]

    public init(executable: URL, arguments: [String], workingDirectory: URL, environment: [String: String]) {
        self.executable = executable; self.arguments = arguments
        self.workingDirectory = workingDirectory; self.environment = environment
    }
}

public protocol PrivateServerReadinessProbing: Sendable {
    func isReady(at url: URL) async -> Bool
}

/// Asks the server directly: system proxies are bypassed and redirects refused,
/// so only the configured address can answer.
public struct URLSessionPrivateServerProbe: PrivateServerReadinessProbing {
    private let session: URLSession

    public init() {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.connectionProxyDictionary = [:]
        configuration.timeoutIntervalForRequest = 2
        configuration.timeoutIntervalForResource = 2
        session = URLSession(configuration: configuration)
    }

    public func isReady(at url: URL) async -> Bool {
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        guard let (_, response) = try? await session.data(for: request, delegate: NoRedirects()) else { return false }
        return (response as? HTTPURLResponse)?.statusCode == 200
    }

    private final class NoRedirects: NSObject, URLSessionTaskDelegate, Sendable {
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
            newRequest request: URLRequest) async -> URLRequest? { nil }
    }
}

/// Finds how to run a user-supplied March7thHoney folder. Synchronous filesystem
/// I/O: async callers must use BlockingIO.run.
public struct PrivateServerSidecarResolver: Sendable {
    /// Set to the session ID in the server's environment. Every descendant
    /// inherits it, so shutdown and recovery find helpers whose leader exited.
    public static let sessionEnvironmentKey = "MACGACHA_PRIVATE_SERVER_SESSION"
    public static let defaultDotnetSearchPaths = [
        "/usr/local/share/dotnet/dotnet", "/opt/homebrew/bin/dotnet", "/usr/bin/dotnet",
    ].map { URL(fileURLWithPath: $0) }
    private static let searchPath = "/usr/local/share/dotnet:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
    private static let binaries = ["March7thHoney", "Program", "bin/Release/net10.0/osx-arm64/publish/March7thHoney"]
    private static let script = "Start.command"
    private static let project = "Program/Program.csproj"

    public let dotnetSearchPaths: [URL]
    public init(dotnetSearchPaths: [URL] = PrivateServerSidecarResolver.defaultDotnetSearchPaths) {
        self.dotnetSearchPaths = dotnetSearchPaths
    }

    public func resolve(directory: URL,
        baseEnvironment: [String: String] = ProcessInfo.processInfo.environment) throws -> PrivateServerCommand {
        guard directory.isFileURL, directory.path.hasPrefix("/"), !directory.path.utf8.contains(0) else {
            throw LauncherError.io("The private server folder must be an absolute path")
        }
        let fs = try ContainedFileSystem(root: directory).pinRoot()
        let environment = Self.environment(from: baseEnvironment)
        func command(_ executable: URL, _ arguments: [String]) -> PrivateServerCommand {
            PrivateServerCommand(executable: executable, arguments: arguments, workingDirectory: directory, environment: environment)
        }
        for binary in Self.binaries {
            let path = try SafeRelativePath(binary)
            guard try Self.isRegularFile(path, in: fs), try Self.isExecutable(path, in: fs) else { continue }
            return command(path.resolved(against: directory), [])
        }
        if try Self.isRegularFile(SafeRelativePath(Self.script), in: fs) {
            return command(URL(fileURLWithPath: "/bin/bash"), [Self.script])
        }
        if try Self.isRegularFile(SafeRelativePath(Self.project), in: fs) {
            guard let dotnet = dotnet(path: baseEnvironment["PATH"]) else {
                throw LauncherError.io("The private server needs the .NET SDK (dotnet), which was not found")
            }
            return command(dotnet, ["run", "--project", Self.project])
        }
        throw LauncherError.io("No runnable private server was found in the selected folder")
    }

    /// Only regular files reached through real directories qualify; links are skipped.
    private static func isRegularFile(_ path: SafeRelativePath, in fs: ContainedFileSystem) throws -> Bool {
        do { return try fs.itemType(at: path, allowingLeafSymlink: true) == .regularFile }
        catch LauncherError.unsafePath(_) { return false }
    }

    private static func isExecutable(_ path: SafeRelativePath, in fs: ContainedFileSystem) throws -> Bool {
        let file = try fs.openForReading(at: path)
        defer { try? file.close() }
        var info = stat()
        return fstat(file.fileDescriptor, &info) == 0 && info.st_mode & S_IXUSR != 0
    }

    /// System installs may be links (Homebrew), so these follow them.
    private func dotnet(path: String?) -> URL? {
        let fromPath = (path ?? "").split(separator: ":").filter { $0.hasPrefix("/") }
            .map { URL(fileURLWithPath: String($0)).appendingPathComponent("dotnet") }
        return (dotnetSearchPaths + fromPath).first { candidate in
            var info = stat()
            return candidate.isFileURL && candidate.path.hasPrefix("/") && stat(candidate.path, &info) == 0
                && info.st_mode & S_IFMT == S_IFREG && access(candidate.path, X_OK) == 0
        }
    }

    private static func environment(from base: [String: String]) -> [String: String] {
        let passed: Set<String> = ["HOME", "USER", "LOGNAME", "TMPDIR", "LANG"]
        var result = base.filter { passed.contains($0.key) || $0.key.hasPrefix("LC_") }
        // Homebrew .NET installs are only found through this.
        if let root = base["DOTNET_ROOT"], !root.isEmpty { result["DOTNET_ROOT"] = root }
        result["PATH"] = searchPath
        result["DOTNET_CLI_TELEMETRY_OPTOUT"] = "1"
        return result
    }
}

/// Whether a server's leader is known gone, shared by every cleanup attempt
/// for that server. A status read may reap the child, so once set its PID is
/// never asked about or signalled again.
public final class PrivateServerLeaderState: Sendable {
    private let exited: Mutex<Bool>
    public init(exited: Bool = false) { self.exited = Mutex(exited) }
    public var isExited: Bool { exited.withLock { $0 } }
    public func markExited() { exited.withLock { $0 = true } }
}

public struct ManagedPrivateServer: Equatable, Sendable {
    public let identity: ProcessIdentity
    public let processGroupID: Int32
    public let command: PrivateServerCommand
    public let leaderState: PrivateServerLeaderState

    public init(identity: ProcessIdentity, processGroupID: Int32, command: PrivateServerCommand,
        leaderState: PrivateServerLeaderState = PrivateServerLeaderState()) {
        self.identity = identity; self.processGroupID = processGroupID; self.command = command
        self.leaderState = leaderState
    }

    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.identity == rhs.identity && lhs.processGroupID == rhs.processGroupID && lhs.command == rhs.command
    }
}

public enum PrivateServerStopOutcome: Equatable, Sendable {
    /// The leader is confirmed gone and a clean scan found no marked descendant.
    case stopped
    /// Something may still be running, or could not be inspected. Keep ownership.
    case uncertain(reason: String)
}

/// Runs the local server next to a game session.
public struct PrivateServerSidecar: Sendable {
    package typealias Status = @Sendable (ProcessIdentity) throws -> SessionChildStatus
    package typealias Signal = @Sendable (Int32, Int32) -> Int32
    package typealias Descendants = @Sendable () throws -> [ProcessIdentity]
    package typealias IsAlive = @Sendable (ProcessIdentity) -> Bool
    private static let reapPeriod = Duration.seconds(2)
    public let resolver: PrivateServerSidecarResolver
    public init(resolver: PrivateServerSidecarResolver = PrivateServerSidecarResolver()) { self.resolver = resolver }

    /// Returns once the server answers. `onSpawn` runs right after the spawn,
    /// before readiness polling, so the caller can make ownership durable. Any
    /// failure, including cancellation or `onSpawn` throwing, stops the spawned
    /// server before throwing.
    package func start(directory: URL, endpoint: PrivateServerEndpoint, sessionID: UUID, spawner: any ProcessSpawner,
        output: ProcessOutput, probe: any PrivateServerReadinessProbing, clock: any Clock<Duration>,
        timeout: Duration = .seconds(60), pollInterval: Duration = .milliseconds(250),
        gracePeriod: Duration = .seconds(5),
        baseEnvironment: [String: String] = ProcessInfo.processInfo.environment,
        status: @escaping Status, signal: @escaping Signal = { kill($0, $1) },
        descendants: @escaping Descendants = { [] },
        descendantsForServer: (@Sendable (ManagedPrivateServer) -> Descendants)? = nil,
        isAlive: @escaping IsAlive = { SystemProcessInspector().isAlive($0) },
        onSpawn: @escaping @Sendable (ManagedPrivateServer) async throws -> Void = { _ in }) async throws -> ManagedPrivateServer {
        let resolver = resolver
        let resolved: PrivateServerCommand
        do { resolved = try await BlockingIO.run { try resolver.resolve(directory: directory, baseEnvironment: baseEnvironment) } }
        catch is CancellationError { throw LauncherError.cancelled }
        return try await start(command: resolved, endpoint: endpoint, sessionID: sessionID, spawner: spawner, output: output,
            probe: probe, clock: clock, timeout: timeout, pollInterval: pollInterval, gracePeriod: gracePeriod,
            status: status, signal: signal, descendants: descendants, descendantsForServer: descendantsForServer,
            isAlive: isAlive, onSpawn: onSpawn)
    }

    /// Spawns exactly `resolved`, a command the caller already resolved (and
    /// may have journaled), so the command recorded and the one run never differ.
    package func start(command resolved: PrivateServerCommand, endpoint: PrivateServerEndpoint, sessionID: UUID,
        spawner: any ProcessSpawner, output: ProcessOutput, probe: any PrivateServerReadinessProbing,
        clock: any Clock<Duration>, timeout: Duration = .seconds(60), pollInterval: Duration = .milliseconds(250),
        gracePeriod: Duration = .seconds(5),
        status: @escaping Status, signal: @escaping Signal = { kill($0, $1) },
        descendants: @escaping Descendants = { [] },
        descendantsForServer: (@Sendable (ManagedPrivateServer) -> Descendants)? = nil,
        isAlive: @escaping IsAlive = { SystemProcessInspector().isAlive($0) },
        onSpawn: @escaping @Sendable (ManagedPrivateServer) async throws -> Void = { _ in }) async throws -> ManagedPrivateServer {
        let command: PrivateServerCommand
        let identity: ProcessIdentity
        do {
            var environment = resolved.environment
            environment[PrivateServerSidecarResolver.sessionEnvironmentKey] = sessionID.uuidString
            let marked = PrivateServerCommand(executable: resolved.executable, arguments: resolved.arguments,
                workingDirectory: resolved.workingDirectory, environment: environment)
            identity = try await BlockingIO.run {
                try spawner.spawn(marked.executable, arguments: marked.arguments, environment: marked.environment,
                    currentDirectory: marked.workingDirectory, output: output)
            }
            command = marked
        } catch is CancellationError {
            throw LauncherError.cancelled
        }
        // The spawner gives every child its own process group, led by the child.
        let server = ManagedPrivateServer(identity: identity, processGroupID: identity.pid, command: command)
        do {
            try await onSpawn(server)
            try await waitUntilReady(server, url: endpoint.readinessURL, probe: probe, clock: clock,
                timeout: timeout, pollInterval: pollInterval, status: status)
            return server
        } catch {
            // Always the verified path: a group is never signalled once its leader
            // is gone, since its number may already belong to someone else.
            // The scan is scoped to the child just spawned, not to the empty
            // identity known before the spawn. A leader already seen exiting was
            // reaped by that status read, so its PID is never asked about again,
            // here or by any later cleanup sharing `leaderState`.
            let exited = error as? LeaderExited
            _ = await stop(identity: identity, processGroupID: server.processGroupID, clock: clock,
                gracePeriod: gracePeriod, status: status, signal: signal,
                descendants: descendantsForServer?(server) ?? descendants, isAlive: isAlive,
                leaderState: server.leaderState)
            if Task.isCancelled || error is CancellationError { throw LauncherError.cancelled }
            throw exited?.error ?? error
        }
    }

    /// The readiness poll saw the leader exit; `error` is what the caller sees.
    private struct LeaderExited: Error { let error: LauncherError }

    private func waitUntilReady<C: Clock<Duration>>(_ server: ManagedPrivateServer, url: URL,
        probe: any PrivateServerReadinessProbing, clock: C, timeout: Duration, pollInterval: Duration,
        status: @escaping Status) async throws {
        let deadline = clock.now.advanced(by: timeout)
        func requireRunning() async throws {
            guard case .exited(let code) = try await BlockingIO.run({ try status(server.identity) }) else { return }
            server.leaderState.markExited()
            throw LeaderExited(error: .processFailed(executable: server.command.executable.lastPathComponent,
                exitCode: code ?? -1, stderrTail: ""))
        }
        while true {
            try Task.checkCancellation()
            try await requireRunning()
            let ready = await probe.isReady(at: url)
            try Task.checkCancellation()
            if ready {
                // Another server on the port must not hide our own early exit.
                try await requireRunning()
                return
            }
            guard clock.now < deadline else { throw LauncherError.io("The private server did not become ready in time") }
            try await clock.sleep(for: pollInterval)
        }
    }

    /// SIGINT first: .NET 10 on macOS saves its SQLite database on SIGINT and
    /// ignores SIGTERM. Finishes even when the caller is cancelled. Every kernel
    /// query and signal runs on BlockingIO.
    ///
    /// Each phase inspects and signals in one BlockingIO call: the group
    /// (`-processGroupID`) is signalled only right after its leader is confirmed
    /// alive, and each marked descendant only right after its PID and start
    /// time are confirmed (`isAlive`), so no state captured before a sleep or an
    /// earlier hop ever selects a target. Marked descendants are signalled by
    /// PID when the group cannot be, and always at escalation. `.stopped`
    /// requires both a gone leader and a clean, empty descendant scan; a status
    /// or scan failure, a refused signal or a survivor is `.uncertain`.
    ///
    /// Once the leader is seen gone (an `.exited` status, a PID or start time
    /// that no longer matches, `leaderKnownExited` from the caller, or a shared
    /// `leaderState` an earlier attempt marked), it stays gone for every later
    /// phase and attempt: its status is never read again, and neither its group
    /// nor its PID is signalled, since both may belong to someone else. The
    /// leader is checked before the descendant scan, so a failed scan never
    /// loses an exit it already observed.
    package func stop(identity: ProcessIdentity?, processGroupID: Int32?, clock: any Clock<Duration>,
        gracePeriod: Duration = .seconds(5), pollInterval: Duration = .milliseconds(100),
        status: @escaping Status, signal: @escaping Signal = { kill($0, $1) },
        descendants: @escaping Descendants = { [] },
        isAlive: @escaping IsAlive = { SystemProcessInspector().isAlive($0) },
        leaderKnownExited: Bool = false, leaderState: PrivateServerLeaderState? = nil) async -> PrivateServerStopOutcome {
        // kill(0) and kill(-1) would reach far beyond this server.
        let group = processGroupID.flatMap { $0 > 1 ? $0 : nil }
        let leader = leaderState ?? PrivateServerLeaderState()
        if leaderKnownExited || identity == nil { leader.markExited() }
        // An unstructured task does not inherit the caller's cancellation.
        return await Task {
            func phase(_ number: Int32, escalating: Bool) async -> Phase {
                await Self.inspectAndSignal(number, identity: identity, group: group, escalating: escalating,
                    leader: leader, status: status, signal: signal, descendants: descendants, isAlive: isAlive)
            }
            func wait(_ period: Duration) async -> Wait {
                await Self.wait(identity, clock: clock, period: period, pollInterval: pollInterval,
                    leader: leader, status: status, descendants: descendants, isAlive: isAlive)
            }
            switch await phase(SIGINT, escalating: false) {
            case .alreadyClear: return .stopped
            case .uncertain(let reason): return .uncertain(reason: reason)
            case .signalled: break
            }
            switch await wait(gracePeriod) {
            case .clear: return .stopped
            case .failed: return .uncertain(reason: Self.inspectionFailure)
            case .running: break
            }
            switch await phase(SIGKILL, escalating: true) {
            case .alreadyClear: return .stopped
            case .uncertain(let reason): return .uncertain(reason: reason)
            case .signalled: break
            }
            switch await wait(Self.reapPeriod) {
            case .clear: return .stopped
            case .failed: return .uncertain(reason: Self.inspectionFailure)
            case .running: return .uncertain(reason: "The private server did not stop")
            }
        }.value
    }

    private static let inspectionFailure = "Private server state could not be inspected"

    private enum Phase: Sendable { case alreadyClear, signalled, uncertain(String) }
    private enum Wait { case clear, failed, running }

    /// Reads the leader's status unless it is already known gone, and confirms
    /// its PID and start time (`isAlive`) right after a `.running` status. A
    /// status call may reap the child, so a leader seen gone is marked in the
    /// shared state at once and never asked about again. Returns whether the
    /// leader is alive.
    private static func leaderAlive(_ identity: ProcessIdentity?, leader: PrivateServerLeaderState, status: Status,
        isAlive: IsAlive) throws -> Bool {
        guard !leader.isExited, let identity else { return false }
        guard case .running = try status(identity), isAlive(identity) else { leader.markExited(); return false }
        return true
    }

    /// One BlockingIO call: leader, then scan, then confirm each target
    /// immediately before signalling it. Nothing is signalled when the scan or
    /// the leader's status cannot be read.
    private static func inspectAndSignal(_ number: Int32, identity: ProcessIdentity?, group: Int32?, escalating: Bool,
        leader leaderState: PrivateServerLeaderState, status: @escaping Status, signal: @escaping Signal,
        descendants: @escaping Descendants, isAlive: @escaping IsAlive) async -> Phase {
        let result = try? await BlockingIO.run { () -> Phase in
            let alive = try leaderAlive(identity, leader: leaderState, status: status, isAlive: isAlive)
            let found = try descendants().filter { $0.pid > 1 && $0 != identity }
            if !alive && found.isEmpty { return .alreadyClear }
            var refused = false
            func send(_ target: Int32) {
                if signal(target, number) != 0 && errno != ESRCH { refused = true }
            }
            if alive, let group { send(-group) }
            else if alive, let pid = identity?.pid, pid > 1 { send(pid) }
            // The group already reaches its members; a second SIGINT could cut a
            // graceful .NET shutdown short.
            if escalating || !(alive && group != nil) {
                for descendant in found where isAlive(descendant) { send(descendant.pid) }
            }
            return refused ? .uncertain("The private server could not be signalled") : .signalled
        }
        return result ?? .uncertain(inspectionFailure)
    }

    private struct State: Sendable {
        var leaderAlive: Bool
        var descendants: [ProcessIdentity]
        var isClear: Bool { !leaderAlive && descendants.isEmpty }
    }

    /// nil on any inspection failure: an unreadable state is not proof of exit.
    /// A leader exit seen before a failed scan is still recorded in `leader`.
    private static func inspect(_ identity: ProcessIdentity?, leader: PrivateServerLeaderState, status: @escaping Status,
        descendants: @escaping Descendants, isAlive: @escaping IsAlive) async -> State? {
        try? await BlockingIO.run { () -> State in
            let alive = try leaderAlive(identity, leader: leader, status: status, isAlive: isAlive)
            let found = try descendants().filter { $0.pid > 1 && $0 != identity }
            return State(leaderAlive: alive, descendants: found)
        }
    }

    private static func wait<C: Clock<Duration>>(_ identity: ProcessIdentity?, clock: C, period: Duration,
        pollInterval: Duration, leader: PrivateServerLeaderState, status: @escaping Status,
        descendants: @escaping Descendants, isAlive: @escaping IsAlive) async -> Wait {
        let deadline = clock.now.advanced(by: period)
        var polled = false
        while clock.now < deadline {
            let slept = (try? await clock.sleep(for: pollInterval)) != nil
            guard let state = await inspect(identity, leader: leader, status: status, descendants: descendants,
                isAlive: isAlive) else { return .failed }
            if state.isClear { return .clear }
            polled = true
            if !slept { break }
        }
        if polled { return .running }
        guard let state = await inspect(identity, leader: leader, status: status, descendants: descendants,
            isAlive: isAlive) else { return .failed }
        return state.isClear ? .clear : .running
    }
}
