import Foundation

/// Weekly Claude usage, as reported by the `claude` CLI.
struct ClaudeUsage: Equatable {
    struct Limit: Equatable {
        /// Percent of the limit used, 0–100.
        var percent: Double
        var resetsAt: Date?
    }

    /// The weekly limit across all models (`seven_day`).
    var weekAll: Limit
    /// The weekly Fable limit (`model_scoped`), when the CLI reports one.
    var weekFable: Limit?
}

enum ClaudeUsageError: Error, Equatable, CustomStringConvertible {
    case binaryNotFound(searched: [String])
    case launchFailed(String)
    case timedOut(seconds: TimeInterval)
    case noReply
    case requestFailed(String)
    case malformedReply(String)
    case missingWeeklyLimit

    var description: String {
        switch self {
        case .binaryNotFound(let searched):
            return "claude binary not found (looked in: \(searched.joined(separator: ", ")))"
        case .launchFailed(let reason):
            return "could not start claude: \(reason)"
        case .timedOut(let seconds):
            return "claude did not answer within \(Int(seconds))s"
        case .noReply:
            return "claude exited before answering the usage request"
        case .requestFailed(let reason):
            return "claude rejected the usage request: \(reason)"
        case .malformedReply(let reason):
            return "could not read the usage reply: \(reason)"
        case .missingWeeklyLimit:
            return "usage reply has no weekly (seven_day) limit"
        }
    }
}

/// Reads the CLI's stream-json output. Pure, so it can be tested without the CLI.
enum ClaudeUsageParser {
    /// `request_id` of the `get_usage` control request.
    static let usageRequestId = "2"
    /// Models are matched on the first word of their display name, lowercased,
    /// so "Fable" and "Fable 5" are the same model.
    static let fableModel = "fable"

    /// Reads one line of output.
    /// - Returns: the usage if this line is the reply to `get_usage`, or nil for any other line.
    /// - Throws: if this line is that reply but it reports an error or cannot be read.
    static func parseLine(_ line: Data) throws -> ClaudeUsage? {
        let decoder = JSONDecoder()
        guard let header = try? decoder.decode(Header.self, from: line),
              header.type == "control_response",
              header.response?.requestId == usageRequestId
        else {
            return nil
        }

        guard header.response?.subtype == "success" else {
            let reason = (try? decoder.decode(ErrorReply.self, from: line))?.response?.error
            throw ClaudeUsageError.requestFailed(reason ?? header.response?.subtype ?? "unknown error")
        }

        let reply: Reply
        do {
            reply = try decoder.decode(Reply.self, from: line)
        } catch {
            throw ClaudeUsageError.malformedReply(String(describing: error))
        }
        guard let rateLimits = reply.response?.response?.rateLimits else {
            throw ClaudeUsageError.malformedReply("no rate_limits")
        }
        return try usage(from: rateLimits)
    }

    static func usage(from rateLimits: RateLimits) throws -> ClaudeUsage {
        guard let week = rateLimits.sevenDay, let percent = week.utilization else {
            throw ClaudeUsageError.missingWeeklyLimit
        }

        var usage = ClaudeUsage(
            weekAll: .init(percent: percent, resetsAt: week.resetsAt.flatMap(parseDate)),
            weekFable: nil
        )

        let fable = rateLimits.modelScoped?.first { modelKey($0.displayName) == fableModel }
        if let fable, let percent = fable.utilization {
            usage.weekFable = .init(percent: percent, resetsAt: fable.resetsAt.flatMap(parseDate))
        }
        return usage
    }

    /// First word of a model's display name, lowercased: "Fable 5" → "fable".
    static func modelKey(_ displayName: String?) -> String {
        let firstWord = (displayName ?? "").split(whereSeparator: { $0.isWhitespace }).first
        return firstWord.map { $0.lowercased() } ?? ""
    }

    static func parseDate(_ string: String) -> Date? {
        let plain = ISO8601DateFormatter()
        plain.formatOptions = [.withInternetDateTime]
        if let date = plain.date(from: string) { return date }

        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return fractional.date(from: string)
    }

    // MARK: - Wire format

    struct RateLimits: Decodable {
        let sevenDay: Window?
        let modelScoped: [ModelScoped]?

        enum CodingKeys: String, CodingKey {
            case sevenDay = "seven_day"
            case modelScoped = "model_scoped"
        }
    }

    struct Window: Decodable {
        let utilization: Double?
        let resetsAt: String?

        enum CodingKeys: String, CodingKey {
            case utilization
            case resetsAt = "resets_at"
        }
    }

    struct ModelScoped: Decodable {
        let displayName: String?
        let utilization: Double?
        let resetsAt: String?

        enum CodingKeys: String, CodingKey {
            case displayName = "display_name"
            case utilization
            case resetsAt = "resets_at"
        }
    }

    /// Just enough of a line to tell whether it is the reply we are waiting for.
    private struct Header: Decodable {
        let type: String?
        let response: Body?

        struct Body: Decodable {
            let subtype: String?
            let requestId: String?

            enum CodingKeys: String, CodingKey {
                case subtype
                case requestId = "request_id"
            }
        }
    }

    private struct ErrorReply: Decodable {
        let response: Body?

        struct Body: Decodable {
            let error: String?
        }
    }

    private struct Reply: Decodable {
        let response: Body?

        struct Body: Decodable {
            let response: Payload?
        }

        struct Payload: Decodable {
            let rateLimits: RateLimits?

            enum CodingKeys: String, CodingKey {
                case rateLimits = "rate_limits"
            }
        }
    }
}
