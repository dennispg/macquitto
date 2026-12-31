import Foundation

/// Asks the `claude` CLI for the account's usage.
///
/// The CLI owns the login. This type only starts it and reads its answer; it never
/// reads, stores or passes on Claude credentials.
enum ClaudeUsageFetcher {
    static let arguments = ["-p", "--input-format", "stream-json", "--output-format", "stream-json", "--verbose"]

    /// Control requests written to the CLI's stdin, one per line.
    static let requests = """
        {"type":"control_request","request_id":"1","request":{"subtype":"initialize"}}
        {"type":"control_request","request_id":"\(ClaudeUsageParser.usageRequestId)","request":{"subtype":"get_usage","skip_behaviors":true}}

        """

    static let defaultTimeout: TimeInterval = 30

    // MARK: - Finding the binary

    /// Places to look for `claude`, in order. A menu bar app is not started from a
    /// shell, so its PATH is the bare system one and cannot be relied on.
    static func candidatePaths(
        home: String = NSHomeDirectory(),
        environmentPath: String? = ProcessInfo.processInfo.environment["PATH"]
    ) -> [String] {
        var paths = [
            "\(home)/.local/bin/claude",
            "\(home)/.claude/local/claude",
            "/opt/homebrew/bin/claude",
            "/usr/local/bin/claude",
            "\(home)/.npm-global/bin/claude",
            "\(home)/.bun/bin/claude",
            "\(home)/.volta/bin/claude",
        ]
        for dir in (environmentPath ?? "").split(separator: ":") where !dir.isEmpty {
            paths.append("\(dir)/claude")
        }
        var seen = Set<String>()
        return paths.filter { seen.insert($0).inserted }
    }

    /// Resolves the binary to run. A configured path is used on its own: if it is
    /// wrong, that is reported rather than silently running a different binary.
    static func locateBinary(
        configuredPath: String?,
        home: String = NSHomeDirectory(),
        environmentPath: String? = ProcessInfo.processInfo.environment["PATH"],
        fileManager: FileManager = .default
    ) throws -> URL {
        let configured = configuredPath?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let candidates: [String]
        if configured.isEmpty {
            candidates = candidatePaths(home: home, environmentPath: environmentPath)
        } else if configured.hasPrefix("~") {
            candidates = [home + configured.dropFirst()]
        } else {
            candidates = [configured]
        }

        for path in candidates {
            var isDirectory: ObjCBool = false
            if fileManager.fileExists(atPath: path, isDirectory: &isDirectory), !isDirectory.boolValue,
               fileManager.isExecutableFile(atPath: path) {
                return URL(fileURLWithPath: path)
            }
        }
        throw ClaudeUsageError.binaryNotFound(searched: candidates)
    }

    /// Environment for the CLI: ours, with a PATH that lets a script-based install
    /// find its interpreter (`#!/usr/bin/env node`) when we were not started from a shell.
    static func environment(
        for executable: URL,
        base: [String: String] = ProcessInfo.processInfo.environment
    ) -> [String: String] {
        var dirs = [executable.deletingLastPathComponent().path]
        dirs += (base["PATH"] ?? "").split(separator: ":").map(String.init)
        dirs += ["/opt/homebrew/bin", "/usr/local/bin", "/usr/bin", "/bin", "/usr/sbin", "/sbin"]

        var seen = Set<String>()
        var environment = base
        environment["PATH"] = dirs.filter { !$0.isEmpty && seen.insert($0).inserted }.joined(separator: ":")
        return environment
    }

    // MARK: - Fetching

    static func fetch(configuredPath: String?, timeout: TimeInterval = defaultTimeout) async throws -> ClaudeUsage {
        let executable = try locateBinary(configuredPath: configuredPath)
        return try await fetch(executable: executable, timeout: timeout)
    }

    static func fetch(executable: URL, timeout: TimeInterval = defaultTimeout) async throws -> ClaudeUsage {
        let cancellation = CancellationFlag()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                DispatchQueue.global(qos: .utility).async {
                    continuation.resume(with: Result {
                        try run(executable: executable, timeout: timeout, cancellation: cancellation)
                    })
                }
            }
        } onCancel: {
            cancellation.cancel()
        }
    }

    /// Runs the CLI to completion on the calling thread. However this returns,
    /// the process has been ended and its working folder removed.
    private static func run(executable: URL, timeout: TimeInterval, cancellation: CancellationFlag) throws -> ClaudeUsage {
        // A new, empty folder: the CLI picks up project settings, CLAUDE.md files
        // and MCP servers from its working directory, and none of that is wanted here.
        let fileManager = FileManager.default
        let workDir = fileManager.temporaryDirectory
            .appendingPathComponent("macquitto-claude-\(UUID().uuidString)", isDirectory: true)
        try fileManager.createDirectory(at: workDir, withIntermediateDirectories: false)
        defer { try? fileManager.removeItem(at: workDir) }

        let stdin = Pipe()
        let stdout = Pipe()
        let process = Process()
        process.executableURL = executable
        process.arguments = arguments
        process.currentDirectoryURL = workDir
        process.environment = environment(for: executable)
        process.standardInput = stdin
        process.standardOutput = stdout
        process.standardError = FileHandle.nullDevice

        do {
            try process.run()
        } catch {
            throw ClaudeUsageError.launchFailed(error.localizedDescription)
        }
        defer { end(process, stdin: stdin.fileHandleForWriting) }

        // The CLI may already be gone; without this, writing to it would raise
        // SIGPIPE and take the whole app down.
        let input = stdin.fileHandleForWriting
        _ = fcntl(input.fileDescriptor, F_SETNOSIGPIPE, 1)
        do {
            try input.write(contentsOf: Data(requests.utf8))
        } catch {
            throw ClaudeUsageError.noReply
        }
        // stdin stays open: the CLI treats end of input as end of session and
        // would exit before answering.

        let output = stdout.fileHandleForReading.fileDescriptor
        let deadline = Date().addingTimeInterval(timeout)
        var buffer = Data()
        var chunk = [UInt8](repeating: 0, count: 64 * 1024)

        while true {
            if cancellation.isCancelled { throw CancellationError() }
            let remaining = deadline.timeIntervalSinceNow
            if remaining <= 0 { throw ClaudeUsageError.timedOut(seconds: timeout) }

            // Wait in short slices so that cancellation and the deadline are noticed
            // even if nothing is written and the pipe never closes.
            var descriptor = pollfd(fd: output, events: Int16(POLLIN), revents: 0)
            let ready = poll(&descriptor, 1, Int32(min(remaining, 0.25) * 1000) + 1)
            if ready == 0 { continue }
            if ready < 0 {
                if errno == EINTR { continue }
                throw ClaudeUsageError.noReply
            }

            let count = read(output, &chunk, chunk.count)
            if count < 0 {
                if errno == EINTR || errno == EAGAIN { continue }
                throw ClaudeUsageError.noReply
            }
            if count == 0 { throw ClaudeUsageError.noReply }
            buffer.append(contentsOf: chunk[0..<count])

            while let newline = buffer.firstIndex(of: 0x0A) {
                let line = Data(buffer[buffer.startIndex..<newline])
                buffer.removeSubrange(buffer.startIndex...newline)
                if let usage = try ClaudeUsageParser.parseLine(line) {
                    return usage
                }
            }
        }
    }

    /// Ends the process: close stdin so it can exit on its own, then insist.
    private static func end(_ process: Process, stdin: FileHandle) {
        try? stdin.close()
        if waitForExit(process, seconds: 2) { return }

        process.terminate()
        if waitForExit(process, seconds: 2) { return }

        kill(process.processIdentifier, SIGKILL)
        _ = waitForExit(process, seconds: 2)
    }

    private static func waitForExit(_ process: Process, seconds: TimeInterval) -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while process.isRunning {
            if Date() >= deadline { return false }
            usleep(50_000)
        }
        return true
    }
}

private final class CancellationFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false

    var isCancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return cancelled
    }

    func cancel() {
        lock.lock()
        cancelled = true
        lock.unlock()
    }
}
