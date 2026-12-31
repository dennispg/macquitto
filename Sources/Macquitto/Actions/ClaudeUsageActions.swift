import Foundation

/// "Update now" button: polls Claude usage immediately.
final class ClaudeUpdateAction: Action {
    let id = "claude_update"
    let commandTopic = ClaudeUsageSensor.updateCommand

    private let handler: @Sendable () async -> Void

    init(handler: @escaping @Sendable () async -> Void) {
        self.handler = handler
    }

    func execute(payload: String) async throws {
        await handler()
    }
}

/// Poll interval number: the payload is in minutes.
final class ClaudePollIntervalAction: Action {
    let id = "claude_poll_interval"
    let commandTopic = ClaudeUsageSensor.pollIntervalCommand

    private let handler: @Sendable (Int) async -> Void

    /// - Parameter handler: receives the new interval in seconds.
    init(handler: @escaping @Sendable (Int) async -> Void) {
        self.handler = handler
    }

    func execute(payload: String) async throws {
        guard let seconds = Self.seconds(fromPayload: payload) else {
            Log.warning("Invalid Claude poll interval payload: \(payload)", category: .action)
            return
        }
        await handler(seconds)
    }

    /// Minutes (Home Assistant sends "5" or "5.0") to seconds, kept within the allowed range.
    static func seconds(fromPayload payload: String) -> Int? {
        guard let minutes = Double(payload.trimmingCharacters(in: .whitespacesAndNewlines)),
              minutes.isFinite, minutes > 0
        else {
            return nil
        }
        let seconds = min(minutes * 60, Double(ClaudeUsageConfig.maxPollInterval))
        return ClaudeUsageConfig.clampPollInterval(Int(seconds.rounded()))
    }
}
