import XCTest
@testable import Macquitto

final class ClaudeUsageParserTests: XCTestCase {
    /// Shape of a real `get_usage` reply, cut down to a few of its many keys.
    private func reply(rateLimits: String) -> Data {
        Data("""
        {"type":"control_response","response":{"subtype":"success","request_id":"2","response":\
        {"subscription_type":"max","rate_limits_available":true,"rate_limits":\(rateLimits)}}}
        """.utf8)
    }

    private let fullRateLimits = """
        {"five_hour":null,
         "seven_day":{"utilization":12,"resets_at":"2027-01-04T08:00:00+00:00","utilization_precise":11.3,"limit_dollars":null},
         "seven_day_opus":null,
         "extra_usage":{"is_enabled":false,"utilization":null},
         "limits":[{"kind":"weekly_all","percent":12}],
         "model_scoped":[{"display_name":"Fable","utilization":21,"utilization_precise":20.7,"resets_at":"2027-01-05T09:30:00+00:00"}]}
        """

    private func date(_ string: String) -> Date {
        ISO8601DateFormatter().date(from: string)!
    }

    // MARK: - Reply

    func testParsesWeeklyAndFableLimits() throws {
        let usage = try XCTUnwrap(ClaudeUsageParser.parseLine(reply(rateLimits: fullRateLimits)))

        XCTAssertEqual(usage.weekAll.percent, 12)
        XCTAssertEqual(usage.weekAll.resetsAt, date("2027-01-04T08:00:00Z"))
        XCTAssertEqual(usage.weekFable?.percent, 21)
        XCTAssertEqual(usage.weekFable?.resetsAt, date("2027-01-05T09:30:00Z"))
    }

    func testIgnoresLinesThatAreNotTheUsageReply() throws {
        let lines = [
            #"{"type":"system","subtype":"init","session_id":"abc"}"#,
            #"{"type":"control_response","response":{"subtype":"success","request_id":"1","response":{"commands":[]}}}"#,
            #"{"type":"control_request","request_id":"2","request":{"subtype":"can_use_tool"}}"#,
            "not json at all",
            "",
        ]
        for line in lines {
            XCTAssertNil(try ClaudeUsageParser.parseLine(Data(line.utf8)), line)
        }
    }

    func testErrorReplyThrowsWithReason() {
        let line = Data(#"{"type":"control_response","response":{"subtype":"error","request_id":"2","error":"Not logged in"}}"#.utf8)
        XCTAssertThrowsError(try ClaudeUsageParser.parseLine(line)) { error in
            XCTAssertEqual(error as? ClaudeUsageError, .requestFailed("Not logged in"))
        }
    }

    func testReplyWithoutRateLimitsThrows() {
        let line = Data(#"{"type":"control_response","response":{"subtype":"success","request_id":"2","response":{"rate_limits_available":false}}}"#.utf8)
        XCTAssertThrowsError(try ClaudeUsageParser.parseLine(line)) { error in
            XCTAssertEqual(error as? ClaudeUsageError, .malformedReply("no rate_limits"))
        }
    }

    func testMissingWeeklyLimitThrows() {
        let line = reply(rateLimits: #"{"seven_day":null,"model_scoped":[{"display_name":"Fable","utilization":21}]}"#)
        XCTAssertThrowsError(try ClaudeUsageParser.parseLine(line)) { error in
            XCTAssertEqual(error as? ClaudeUsageError, .missingWeeklyLimit)
        }
    }

    func testWrongTypeInReplyThrowsInsteadOfBeingIgnored() {
        let line = reply(rateLimits: #"{"seven_day":{"utilization":"lots"}}"#)
        XCTAssertThrowsError(try ClaudeUsageParser.parseLine(line)) { error in
            guard case .malformedReply = error as? ClaudeUsageError else {
                return XCTFail("expected malformedReply, got \(error)")
            }
        }
    }

    // MARK: - Fable

    func testMissingFableLeavesFableEmpty() throws {
        for rateLimits in [
            #"{"seven_day":{"utilization":5,"resets_at":null}}"#,
            #"{"seven_day":{"utilization":5,"resets_at":null},"model_scoped":[]}"#,
            #"{"seven_day":{"utilization":5,"resets_at":null},"model_scoped":[{"display_name":"Opus","utilization":40}]}"#,
        ] {
            let usage = try XCTUnwrap(ClaudeUsageParser.parseLine(reply(rateLimits: rateLimits)))
            XCTAssertEqual(usage.weekAll, .init(percent: 5, resetsAt: nil))
            XCTAssertNil(usage.weekFable, rateLimits)
        }
    }

    func testMatchesModelByFirstWordOfName() throws {
        let matching = ["Fable", "Fable 5", "fable 5.2", "  FABLE  "]
        for name in matching {
            let line = reply(rateLimits: """
                {"seven_day":{"utilization":1},"model_scoped":[\
                {"display_name":"Opus 5","utilization":70},{"display_name":"\(name)","utilization":33}]}
                """)
            let usage = try XCTUnwrap(ClaudeUsageParser.parseLine(line))
            XCTAssertEqual(usage.weekFable?.percent, 33, name)
        }

        let notMatching = ["Fabled", "Claude Fable", "Opus", ""]
        for name in notMatching {
            let line = reply(rateLimits: """
                {"seven_day":{"utilization":1},"model_scoped":[{"display_name":"\(name)","utilization":33}]}
                """)
            let usage = try XCTUnwrap(ClaudeUsageParser.parseLine(line))
            XCTAssertNil(usage.weekFable, name)
        }
    }

    func testModelKey() {
        XCTAssertEqual(ClaudeUsageParser.modelKey("Fable 5"), "fable")
        XCTAssertEqual(ClaudeUsageParser.modelKey("Fable"), "fable")
        XCTAssertEqual(ClaudeUsageParser.modelKey(nil), "")
    }

    // MARK: - Dates

    func testParsesDatesWithAndWithoutFractionalSeconds() {
        XCTAssertEqual(ClaudeUsageParser.parseDate("2027-01-04T08:00:00+00:00"), date("2027-01-04T08:00:00Z"))
        XCTAssertEqual(ClaudeUsageParser.parseDate("2027-01-04T03:00:00-05:00"), date("2027-01-04T08:00:00Z"))
        XCTAssertEqual(
            ClaudeUsageParser.parseDate("2026-12-31T22:56:30.613249+00:00")?.timeIntervalSince1970 ?? 0,
            date("2026-12-31T22:56:30Z").timeIntervalSince1970 + 0.613,
            accuracy: 0.001
        )
        XCTAssertNil(ClaudeUsageParser.parseDate("next monday"))
    }

    // MARK: - State values

    func testStateValues() {
        let usage = ClaudeUsage(
            weekAll: .init(percent: 12, resetsAt: date("2027-01-04T08:00:00Z")),
            weekFable: .init(percent: 20.7, resetsAt: date("2027-01-05T09:30:00Z"))
        )
        let values = ClaudeUsageSensor.stateValues(for: usage, updatedAt: date("2026-12-31T23:00:00Z"))

        XCTAssertEqual(values, [
            "claude_week_all": "12",
            "claude_week_all_reset": "2027-01-04T08:00:00Z",
            "claude_week_fable": "20.7",
            "claude_week_fable_reset": "2027-01-05T09:30:00Z",
            "claude_updated": "2026-12-31T23:00:00Z",
        ])
    }

    func testStateValuesLeaveOutWhatIsMissing() {
        let usage = ClaudeUsage(weekAll: .init(percent: 0, resetsAt: nil), weekFable: nil)
        let values = ClaudeUsageSensor.stateValues(for: usage, updatedAt: date("2026-12-31T23:00:00Z"))

        XCTAssertEqual(values, [
            "claude_week_all": "0",
            "claude_updated": "2026-12-31T23:00:00Z",
        ])
    }

    func testPollIntervalPayloadIsMinutes() {
        XCTAssertEqual(ClaudePollIntervalAction.seconds(fromPayload: "5"), 300)
        XCTAssertEqual(ClaudePollIntervalAction.seconds(fromPayload: " 10.0\n"), 600)
        XCTAssertEqual(ClaudePollIntervalAction.seconds(fromPayload: "1"), 120, "never below the 120s floor")
        XCTAssertEqual(ClaudePollIntervalAction.seconds(fromPayload: "999999999999"), 86_400)
        XCTAssertNil(ClaudePollIntervalAction.seconds(fromPayload: "soon"))
        XCTAssertNil(ClaudePollIntervalAction.seconds(fromPayload: "-3"))
        XCTAssertNil(ClaudePollIntervalAction.seconds(fromPayload: "nan"))
    }
}
