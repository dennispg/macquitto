import Foundation
@testable import Macquitto

struct PollFailed: Error {}

/// A stand-in for the claude CLI whose next answer the test controls.
final class FakeCLI: @unchecked Sendable {
    private let lock = NSLock()
    private var next: Result<ClaudeUsage, Error> = .failure(PollFailed())
    private var count = 0

    var calls: Int {
        lock.lock()
        defer { lock.unlock() }
        return count
    }

    func answer(_ result: Result<ClaudeUsage, Error>) {
        lock.lock()
        next = result
        lock.unlock()
    }

    func fetch() throws -> ClaudeUsage {
        lock.lock()
        defer { lock.unlock() }
        count += 1
        return try next.get()
    }
}

func usage(all: Double, fable: Double?) -> ClaudeUsage {
    let reset = Date(timeIntervalSince1970: 1_800_000_000)
    return ClaudeUsage(
        weekAll: .init(percent: all, resetsAt: reset),
        weekFable: fable.map { .init(percent: $0, resetsAt: reset) }
    )
}

func waitUntil(timeout: TimeInterval = 5, _ condition: @escaping () async -> Bool) async -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
        if await condition() { return true }
        try? await Task.sleep(nanoseconds: 20_000_000)
    }
    return await condition()
}
