import Foundation

/// The one way Bton starts a process: an argv array, never a shell, and a timeout.
public struct ProcessRunner: Sendable {
    public enum Failure: Error, LocalizedError, Equatable {
        case timedOut

        public var errorDescription: String? { "The command did not finish in time and was stopped." }
    }

    public init() {}

    /// A non-zero exit is returned, not thrown: what it means is the caller's call. `environment`
    /// is added to this process's own. `started` gets the child's process group as it starts;
    /// `output` gets each chunk of stdout and stderr as it is read, so a run that is stopped
    /// still shows how far it got.
    /// This process's environment without the identity of whatever session started Bton. Launched
    /// from an agent's shell, Bton would hand that session's id and pid to every worktree and agent it
    /// starts, and their claims would be filed under it: the real agent then finds its own tree held
    /// by "another live agent".
    static var inheritedEnvironment: [String: String] {
        ProcessInfo.processInfo.environment.filter { name, _ in
            !(name == "CLAUDECODE" || name == "CLAUDE_PID" || name == "CODEX_SESSION_ID" || name.hasPrefix("REPO_SYNC_")
              || ["SESSION_ID", "SESSION_ATTENDED", "CHILD_SESSION", "ENTRYPOINT", "MESSAGING_SOCKET", "MESSAGING_TOKEN"]
                  .contains { name == "CLAUDE_CODE_\($0)" })
        }
    }

    public func run(_ executable: String, _ arguments: [String], in directory: URL? = nil,
                    environment: [String: String] = [:], timeout: Duration, input: Data? = nil,
                    started: (@Sendable (Int32) -> Void)? = nil,
                    output: (@Sendable (Data) -> Void)? = nil) async throws -> ProcessOutput {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.currentDirectoryURL = directory
        process.environment = Self.inheritedEnvironment.merging(environment) { $1 }
        // `input` is written whole and closed after the child starts: a body posted through
        // stdin needs no file, which an agent's sandbox may not let Bton write.
        let stdin = input.map { _ in Pipe() }
        process.standardInput = stdin ?? FileHandle.nullDevice
        let stdout = Pipe(), stderr = Pipe()
        process.standardOutput = stdout
        process.standardError = stderr
        let (exits, exited) = AsyncStream<Void>.makeStream()
        process.terminationHandler = { _ in exited.finish() }
        try process.run()
        started?(process.processIdentifier)
        if let stdin, let input {
            DispatchQueue.global().async {
                try? stdin.fileHandleForWriting.write(contentsOf: input)
                try? stdin.fileHandleForWriting.close()
            }
        }

        // Foundation starts the child as the leader of its own process group, so signalling the
        // group also reaches grandchildren (a test runner's workers) that would keep the pipes
        // open, even after the child itself has exited: the group id lives while any member does.
        let group = -process.processIdentifier
        let signal: @Sendable (Int32) -> Void = { kill(group, $0) }
        // The watchdog runs until the pipes close, not only until the child exits, so a
        // grandchild holding them is stopped at the deadline too. It answers whether it fired.
        let watchdog = Task { () -> Bool in
            do { try await Task.sleep(for: timeout) } catch { return false }
            signal(SIGTERM)
            if (try? await Task.sleep(for: .seconds(2))) != nil { signal(SIGKILL) }
            return true
        }
        return try await withTaskCancellationHandler {
            // Both pipes drain while the child runs: a child that fills one 64 KB pipe buffer
            // while nobody reads it never exits.
            async let out = Self.drain(stdout.fileHandleForReading, output)
            async let err = Self.drain(stderr.fileHandleForReading, output)
            let (outData, errData) = await (out, err)
            for await _ in exits {}
            watchdog.cancel()
            // A child that handles SIGTERM and exits 0 still ran past its deadline.
            if await watchdog.value { throw Failure.timedOut }
            try Task.checkCancellation()
            return ProcessOutput(status: process.terminationStatus, stdout: outData,
                                 stderr: String(decoding: errData, as: UTF8.self))
        } onCancel: {
            signal(SIGKILL)
        }
    }

    /// Reads on a dispatch thread, not the cooperative pool, since reading blocks until EOF.
    private static func drain(_ handle: FileHandle, _ output: (@Sendable (Data) -> Void)?) async -> Data {
        await withCheckedContinuation { continuation in
            DispatchQueue.global().async {
                guard let output else { return continuation.resume(returning: (try? handle.readToEnd()) ?? Data()) }
                var data = Data()
                // `availableData` returns what a pipe holds now and is empty only at EOF.
                while case let chunk = handle.availableData, !chunk.isEmpty {
                    output(chunk)
                    data.append(chunk)
                }
                continuation.resume(returning: data)
            }
        }
    }
}

public struct ProcessOutput: Sendable {
    public let status: Int32
    public let stdout: Data
    public let stderr: String
}

/// A menu bar app gets a minimal PATH, so agents are also looked for where installers put them.
public enum Executables {
    public static let searchPath: String = {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let inherited = (ProcessInfo.processInfo.environment["PATH"] ?? "").split(separator: ":").map(String.init)
        let extra = ["\(home)/.local/bin", "\(home)/.bun/bin", "/opt/homebrew/bin", "/usr/local/bin", "/usr/bin", "/bin"]
        // Bton's own tools first (`GraphSearch`): an agent's `graphify-src` is its Bton's version.
        let own = GraphSearch.binDirectory().path
        return ([own] + (inherited + extra.filter { !inherited.contains($0) }).filter { $0 != own }).joined(separator: ":")
    }()

    /// The PATH for `program`, its own directory first: nvm's `codex` runs `#!/usr/bin/env node`,
    /// and its node sits beside the link, not beside what the link points to.
    public static func searchPath(for program: String) -> String {
        guard program.contains("/") else { return searchPath }
        let directory = URL(fileURLWithPath: program).deletingLastPathComponent().path
        return ([directory] + searchPath.split(separator: ":").map(String.init).filter { $0 != directory }).joined(separator: ":")
    }

    /// `bton` is the CLI inside this app's bundle first: the app and its CLI are one release, so
    /// a stale `bton` on PATH never runs a flow's command. Every other name is PATH only.
    public static func resolve(_ name: String) -> String? { resolve(name, bundled: { Helpers.serverPath }) }

    public static func resolve(_ name: String, bundled: () -> String?) -> String? {
        if name.contains("/") { return FileManager.default.isExecutableFile(atPath: name) ? name : nil }
        if name == "bton", let cli = bundled() { return cli }
        return searchPath.split(separator: ":").map { "\($0)/\(name)" }
            .first(where: FileManager.default.isExecutableFile)
    }
}

extension FileHandle {
    /// `O_APPEND`, so Bton's notes and the agent's stderr, written through separate handles,
    /// never overwrite each other.
    static func appending(to url: URL) throws -> FileHandle {
        let descriptor = open(url.path, O_WRONLY | O_CREAT | O_APPEND, 0o600)
        guard descriptor >= 0 else { throw CocoaError(.fileWriteUnknown, userInfo: [NSFilePathErrorKey: url.path]) }
        return FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
    }
}
