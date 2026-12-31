import XCTest
@testable import Macquitto

/// Runs the fetcher against stand-in `claude` scripts. The real CLI is never started.
final class ClaudeUsageFetcherTests: XCTestCase {
    private var dir: URL!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("macquitto-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: dir)
    }

    /// Writes an executable shell script named `claude`. `$HERE` is the test folder.
    private func fakeClaude(_ body: String) throws -> URL {
        let url = dir.appendingPathComponent("claude")
        try "#!/bin/sh\nHERE='\(dir.path)'\n\(body)\n".write(to: url, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
        return url
    }

    private func recorded(_ name: String) throws -> String {
        try String(contentsOf: dir.appendingPathComponent(name), encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func isAlive(pid: String) -> Bool {
        guard let pid = pid_t(pid) else { return false }
        return kill(pid, 0) == 0
    }

    private let reply = #"{"type":"control_response","response":{"subtype":"success","request_id":"2","response":{"rate_limits":{"seven_day":{"utilization":12,"resets_at":"2027-01-04T08:00:00+00:00"},"model_scoped":[{"display_name":"Fable 5","utilization":21,"resets_at":"2027-01-04T08:00:00+00:00"}]}}}}"#

    // MARK: - Running

    func testSendsBothRequestsFromAnEmptyFolderAndEndsTheProcess() async throws {
        // Answers only after both requests have arrived, then waits for stdin to
        // close, as the real CLI does.
        let claude = try fakeClaude("""
            echo $$ > "$HERE/pid"
            pwd > "$HERE/cwd"
            ls -A | wc -l > "$HERE/file-count"
            echo "$@" > "$HERE/args"
            read first; echo "$first" > "$HERE/first"
            read second; echo "$second" > "$HERE/second"
            echo '{"type":"system","subtype":"init"}'
            echo '{"type":"control_response","response":{"subtype":"success","request_id":"1","response":{}}}'
            echo '\(reply)'
            cat > /dev/null
            """)

        let usage = try await ClaudeUsageFetcher.fetch(executable: claude, timeout: 10)

        XCTAssertEqual(usage.weekAll.percent, 12)
        XCTAssertEqual(usage.weekFable?.percent, 21)

        XCTAssertEqual(try recorded("args"), "-p --input-format stream-json --output-format stream-json --verbose")
        XCTAssertEqual(
            try recorded("first"),
            #"{"type":"control_request","request_id":"1","request":{"subtype":"initialize"}}"#
        )
        XCTAssertEqual(
            try recorded("second"),
            #"{"type":"control_request","request_id":"2","request":{"subtype":"get_usage","skip_behaviors":true}}"#
        )

        let cwd = try recorded("cwd")
        XCTAssertTrue(cwd.contains("macquitto-claude-"), cwd)
        XCTAssertEqual(try recorded("file-count"), "0", "the working folder must be empty")
        XCTAssertFalse(FileManager.default.fileExists(atPath: cwd), "the working folder must be removed")
        XCTAssertFalse(isAlive(pid: try recorded("pid")), "the process must be ended")
    }

    func testTimesOutAndEndsAProcessThatNeverAnswers() async throws {
        let claude = try fakeClaude("""
            echo $$ > "$HERE/pid"
            exec sleep 60
            """)

        let started = Date()
        do {
            _ = try await ClaudeUsageFetcher.fetch(executable: claude, timeout: 1)
            XCTFail("expected a timeout")
        } catch {
            XCTAssertEqual(error as? ClaudeUsageError, .timedOut(seconds: 1))
        }

        XCTAssertLessThan(Date().timeIntervalSince(started), 10)
        XCTAssertFalse(isAlive(pid: try recorded("pid")), "the process must be ended")
    }

    func testEndsAProcessThatIgnoresTermination() async throws {
        let claude = try fakeClaude("""
            trap '' TERM
            echo $$ > "$HERE/pid"
            while true; do sleep 1; done
            """)

        do {
            _ = try await ClaudeUsageFetcher.fetch(executable: claude, timeout: 1)
            XCTFail("expected a timeout")
        } catch {
            XCTAssertEqual(error as? ClaudeUsageError, .timedOut(seconds: 1))
        }

        XCTAssertFalse(isAlive(pid: try recorded("pid")), "the process must be killed")
    }

    func testProcessThatExitsWithoutAnsweringIsAFailure() async throws {
        let claude = try fakeClaude("echo '{\"type\":\"system\"}'; exit 1")

        do {
            _ = try await ClaudeUsageFetcher.fetch(executable: claude, timeout: 10)
            XCTFail("expected a failure")
        } catch {
            XCTAssertEqual(error as? ClaudeUsageError, .noReply)
        }
    }

    func testCancellingStopsTheFetchAndEndsTheProcess() async throws {
        let claude = try fakeClaude("""
            echo $$ > "$HERE/pid"
            exec sleep 60
            """)

        let task = Task { try await ClaudeUsageFetcher.fetch(executable: claude, timeout: 30) }
        try await Task.sleep(nanoseconds: 500_000_000)
        task.cancel()

        let started = Date()
        do {
            _ = try await task.value
            XCTFail("expected cancellation")
        } catch {
            XCTAssertTrue(error is CancellationError, "\(error)")
        }
        XCTAssertLessThan(Date().timeIntervalSince(started), 10)
        XCTAssertFalse(isAlive(pid: try recorded("pid")), "the process must be ended")
    }

    // MARK: - The real CLI

    /// Opt-in: `MACQUITTO_LIVE_CLAUDE=1 swift test --filter testLiveCLI`.
    /// Needs a logged-in `claude`; prints the usage it reads.
    func testLiveCLI() async throws {
        guard ProcessInfo.processInfo.environment["MACQUITTO_LIVE_CLAUDE"] == "1" else {
            throw XCTSkip("set MACQUITTO_LIVE_CLAUDE=1 to run against the real claude CLI")
        }

        // Located the way the menu bar app would, without the shell's PATH.
        let executable = try ClaudeUsageFetcher.locateBinary(
            configuredPath: nil, environmentPath: "/usr/bin:/bin:/usr/sbin:/sbin"
        )
        let started = Date()
        let usage = try await ClaudeUsageFetcher.fetch(executable: executable)
        let values = ClaudeUsageSensor.stateValues(for: usage, updatedAt: Date())

        print("claude at \(executable.path) answered in \(String(format: "%.1f", Date().timeIntervalSince(started)))s")
        for key in values.keys.sorted() {
            print("  \(key) = \(values[key] ?? "")")
        }
        XCTAssertTrue((0...100).contains(usage.weekAll.percent))
        XCTAssertNotNil(usage.weekAll.resetsAt)
        XCTAssertNotNil(usage.weekFable, "no Fable limit in model_scoped")
    }

    // MARK: - Finding the binary

    func testLooksInCommonLocationsBeforeThePath() {
        let paths = ClaudeUsageFetcher.candidatePaths(home: "/Users/someone", environmentPath: "/usr/bin:/bin:/usr/local/bin")

        XCTAssertEqual(paths.first, "/Users/someone/.local/bin/claude")
        XCTAssertTrue(paths.contains("/opt/homebrew/bin/claude"))
        XCTAssertTrue(paths.contains("/usr/bin/claude"))
        XCTAssertEqual(paths.filter { $0 == "/usr/local/bin/claude" }.count, 1, "no duplicates")
    }

    func testFindsTheBinaryWithoutAShellPath() throws {
        let home = dir.appendingPathComponent("home")
        let bin = home.appendingPathComponent(".local/bin")
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        let claude = bin.appendingPathComponent("claude")
        try "#!/bin/sh\n".write(to: claude, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: claude.path)

        // The PATH a menu bar app gets: no user folders in it.
        let found = try ClaudeUsageFetcher.locateBinary(
            configuredPath: nil, home: home.path, environmentPath: "/usr/bin:/bin:/usr/sbin:/sbin"
        )
        XCTAssertEqual(found.path, claude.path)

        let viaTilde = try ClaudeUsageFetcher.locateBinary(
            configuredPath: "~/.local/bin/claude", home: home.path, environmentPath: ""
        )
        XCTAssertEqual(viaTilde.path, claude.path)
    }

    func testConfiguredPathIsUsedOnItsOwn() throws {
        let claude = try fakeClaude("exit 0")
        XCTAssertEqual(try ClaudeUsageFetcher.locateBinary(configuredPath: claude.path).path, claude.path)

        // A wrong setting is an error, not a reason to run some other binary.
        let missing = dir.appendingPathComponent("nope/claude").path
        XCTAssertThrowsError(try ClaudeUsageFetcher.locateBinary(configuredPath: missing)) { error in
            XCTAssertEqual(error as? ClaudeUsageError, .binaryNotFound(searched: [missing]))
        }

        // A file that is not executable does not count.
        let notExecutable = dir.appendingPathComponent("plain")
        try "".write(to: notExecutable, atomically: true, encoding: .utf8)
        XCTAssertThrowsError(try ClaudeUsageFetcher.locateBinary(configuredPath: notExecutable.path))
    }

    func testEnvironmentPathIncludesTheBinaryFolder() {
        let environment = ClaudeUsageFetcher.environment(
            for: URL(fileURLWithPath: "/Users/someone/.npm-global/bin/claude"),
            base: ["PATH": "/usr/bin:/bin", "HOME": "/Users/someone"]
        )

        let path = environment["PATH"]?.split(separator: ":").map(String.init) ?? []
        XCTAssertEqual(path.first, "/Users/someone/.npm-global/bin")
        XCTAssertTrue(path.contains("/opt/homebrew/bin"))
        XCTAssertEqual(path.filter { $0 == "/usr/bin" }.count, 1)
        XCTAssertEqual(environment["HOME"], "/Users/someone")
    }
}
