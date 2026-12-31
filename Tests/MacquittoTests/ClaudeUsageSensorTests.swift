import XCTest
@testable import Macquitto

final class ClaudeUsageSensorTests: XCTestCase {
    /// Not connected, so publishing goes nowhere; nothing here touches the network.
    private func makeManager() -> SensorManager {
        SensorManager(
            mqttManager: MQTTManager(config: .default, deviceId: "test", password: nil),
            deviceId: "test",
            baseTopic: "macquitto",
            discoveryPrefix: "homeassistant",
            deviceName: "Test Mac"
        )
    }

    // MARK: - Failed polls

    func testFailedPollKeepsLastValuesAndUpdatedTime() async {
        let cli = FakeCLI()
        let sensor = ClaudeUsageSensor(config: .init(enabled: true), fetch: cli.fetch)
        let manager = makeManager()
        await manager.register(sensor)

        cli.answer(.success(usage(all: 12, fable: 21)))
        await manager.publishSensorState(sensor)
        let first = await manager.retainedValues(for: sensor.id)
        XCTAssertEqual(first["claude_week_all"], "12")
        XCTAssertEqual(first["claude_week_fable"], "21")
        XCTAssertNotNil(first["claude_updated"])

        cli.answer(.failure(PollFailed()))
        await manager.publishSensorState(sensor)
        let afterFailure = await manager.retainedValues(for: sensor.id)

        XCTAssertEqual(cli.calls, 2)
        XCTAssertEqual(afterFailure, first, "a failed poll must change nothing, claude_updated included")
    }

    func testMissingFableKeepsLastFableValues() async {
        let cli = FakeCLI()
        let sensor = ClaudeUsageSensor(config: .init(enabled: true), fetch: cli.fetch)
        let manager = makeManager()
        await manager.register(sensor)

        cli.answer(.success(usage(all: 12, fable: 21)))
        await manager.publishSensorState(sensor)
        cli.answer(.success(usage(all: 14, fable: nil)))
        await manager.publishSensorState(sensor)

        let values = await manager.retainedValues(for: sensor.id)
        XCTAssertEqual(values["claude_week_all"], "14")
        XCTAssertEqual(values["claude_week_fable"], "21")
    }

    // MARK: - Scheduling

    func testPollsWhenStartedAndAgainOnUpdateNow() async {
        let cli = FakeCLI()
        cli.answer(.success(usage(all: 12, fable: 21)))
        let sensor = ClaudeUsageSensor(config: .init(enabled: true), fetch: cli.fetch)
        let manager = makeManager()
        await manager.register(sensor)

        await manager.startPolling()
        let polledOnStart = await waitUntil { cli.calls == 1 }
        XCTAssertTrue(polledOnStart)

        cli.answer(.success(usage(all: 30, fable: 40)))
        await manager.pollNow(sensorId: sensor.id)
        let updated = await waitUntil {
            await manager.retainedValues(for: sensor.id)["claude_week_all"] == "30"
        }
        XCTAssertTrue(updated, "Update now must fetch without waiting for the interval")
        XCTAssertEqual(cli.calls, 2)

        await manager.stopPolling()
    }

    func testChangingTheIntervalDoesNotPollEarly() async throws {
        let cli = FakeCLI()
        cli.answer(.success(usage(all: 12, fable: 21)))
        let sensor = ClaudeUsageSensor(config: .init(enabled: true), fetch: cli.fetch)
        let manager = makeManager()
        await manager.register(sensor)
        await manager.startPolling()
        let polledOnStart = await waitUntil { cli.calls == 1 }
        XCTAssertTrue(polledOnStart)

        sensor.pollInterval = 600
        await manager.reschedule(sensorId: sensor.id)
        try await Task.sleep(nanoseconds: 300_000_000)

        XCTAssertEqual(cli.calls, 1)
        await manager.stopPolling()
    }

    func testDisabledSensorIsNeverPolled() async throws {
        let cli = FakeCLI()
        let sensor = ClaudeUsageSensor(config: .default, fetch: cli.fetch)
        let manager = makeManager()
        await manager.register(sensor)

        await manager.startPolling()
        await manager.pollNow(sensorId: sensor.id)
        try await Task.sleep(nanoseconds: 200_000_000)

        XCTAssertFalse(sensor.isEnabled, "off by default")
        XCTAssertEqual(cli.calls, 0)
        await manager.stopPolling()
    }

    // MARK: - Interval

    func testPollIntervalStaysWithinLimits() {
        let sensor = ClaudeUsageSensor(config: .default, fetch: { throw PollFailed() })
        XCTAssertEqual(sensor.pollInterval, 300)
        XCTAssertEqual(sensor.pollIntervalState, ["claude_poll_interval": "5"])

        sensor.pollInterval = 10
        XCTAssertEqual(sensor.pollInterval, 120)

        sensor.pollInterval = 900
        XCTAssertEqual(sensor.pollIntervalState, ["claude_poll_interval": "15"])
    }

    // MARK: - Discovery

    func testDiscoveryCoversEveryEntity() throws {
        let sensor = ClaudeUsageSensor(config: .init(enabled: true), fetch: { throw PollFailed() })
        let configs = sensor.discoveryConfigs(
            deviceId: "dev", baseTopic: "macquitto", discoveryPrefix: "homeassistant", deviceName: "Test Mac"
        )
        let byTopic = Dictionary(uniqueKeysWithValues: configs.map { ($0.topic, $0.payload) })

        for key in ["claude_week_all", "claude_week_fable"] {
            let payload = try XCTUnwrap(byTopic["homeassistant/sensor/dev_\(key)/config"], key)
            XCTAssertEqual(payload["state_topic"] as? String, "macquitto/dev/sensor/\(key)/state")
            XCTAssertEqual(payload["unit_of_measurement"] as? String, "%")
        }
        for key in ["claude_week_all_reset", "claude_week_fable_reset", "claude_updated"] {
            let payload = try XCTUnwrap(byTopic["homeassistant/sensor/dev_\(key)/config"], key)
            XCTAssertEqual(payload["state_topic"] as? String, "macquitto/dev/sensor/\(key)/state")
            XCTAssertEqual(payload["device_class"] as? String, "timestamp")
        }

        let button = try XCTUnwrap(byTopic["homeassistant/button/dev_claude_update/config"])
        XCTAssertEqual(button["command_topic"] as? String, "macquitto/dev/command/claude_update/set")

        let number = try XCTUnwrap(byTopic["homeassistant/number/dev_claude_poll_interval/config"])
        XCTAssertEqual(number["command_topic"] as? String, "macquitto/dev/command/claude_poll_interval/set")
        XCTAssertEqual(number["state_topic"] as? String, "macquitto/dev/sensor/claude_poll_interval/state")
        XCTAssertEqual(number["min"] as? Int, 2)
        XCTAssertEqual(number["unit_of_measurement"] as? String, "min")

        XCTAssertEqual(configs.count, 7)
        XCTAssertTrue(sensor.retainState)
        for config in configs {
            XCTAssertNoThrow(try config.jsonPayload())
        }
    }

    /// The command topics in discovery must be the ones the actions listen on.
    func testActionsListenOnTheDiscoveredCommandTopics() {
        XCTAssertEqual(ClaudeUpdateAction {}.commandTopic, "claude_update")
        XCTAssertEqual(ClaudePollIntervalAction { _ in }.commandTopic, "claude_poll_interval")
    }
}
