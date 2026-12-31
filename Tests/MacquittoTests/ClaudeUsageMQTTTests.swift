import MQTTNIO
import NIO
import XCTest
@testable import Macquitto

/// Runs the whole agent against a real MQTT broker, with a second client playing
/// Home Assistant. Opt-in, because it needs a broker that allows anonymous clients:
///
///     docker run --rm -p 127.0.0.1:18831:1883 eclipse-mosquitto:2 mosquitto -c /mosquitto-no-auth.conf
///     MACQUITTO_TEST_BROKER=127.0.0.1:18831 swift test --filter ClaudeUsageMQTTTests
///
/// The Keychain and the claude CLI are both replaced, so neither is touched.
final class ClaudeUsageMQTTTests: XCTestCase {
    /// Plays Home Assistant: subscribes, remembers what arrives, sends commands.
    private final class HomeAssistant: @unchecked Sendable {
        struct Message {
            let payload: String
            let retained: Bool
        }

        private let client: MQTTClient
        private let lock = NSLock()
        private var received: [String: [Message]] = [:]

        init(host: String, port: Int) {
            client = MQTTClient(
                host: host,
                port: port,
                identifier: "macquitto-test-ha-\(UUID().uuidString.prefix(8))",
                eventLoopGroupProvider: .shared(MultiThreadedEventLoopGroup.singleton)
            )
        }

        func connect(subscribingTo filters: [String]) async throws {
            _ = try await client.connect()
            client.addPublishListener(named: "test") { [weak self] result in
                guard let self, case .success(let info) = result else { return }
                let message = Message(payload: String(buffer: info.payload), retained: info.retain)
                self.lock.lock()
                self.received[info.topicName, default: []].append(message)
                self.lock.unlock()
            }
            _ = try await client.subscribe(to: filters.map { MQTTSubscribeInfo(topicFilter: $0, qos: .atLeastOnce) })
        }

        func messages(_ topic: String) -> [Message] {
            lock.lock()
            defer { lock.unlock() }
            return received[topic] ?? []
        }

        func latest(_ topic: String) -> String? { messages(topic).last?.payload }

        func send(_ payload: String, to topic: String) async throws {
            try await client.publish(to: topic, payload: ByteBuffer(string: payload), qos: .atLeastOnce)
        }

        func disconnect() async {
            try? await client.disconnect()
            try? await client.shutdown()
        }
    }

    private final class Recorder: @unchecked Sendable {
        private let lock = NSLock()
        private var values: [Int] = []

        func record(_ value: Int) {
            lock.lock()
            values.append(value)
            lock.unlock()
        }

        var all: [Int] {
            lock.lock()
            defer { lock.unlock() }
            return values
        }
    }

    func testRetainedStateAndControlFromHomeAssistant() async throws {
        guard let broker = ProcessInfo.processInfo.environment["MACQUITTO_TEST_BROKER"] else {
            throw XCTSkip("set MACQUITTO_TEST_BROKER=host:port to run against an MQTT broker")
        }
        let parts = broker.split(separator: ":")
        let host = String(parts[0])
        let port = parts.count > 1 ? Int(parts[1]) ?? 1883 : 1883

        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("macquitto-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let configPath = dir.appendingPathComponent("config.yaml")

        // A new device ID each run, so nothing retained by an earlier run is seen.
        let deviceId = "test-\(UUID().uuidString.prefix(8).lowercased())"
        let off = SensorConfig(enabled: false, pollInterval: 60)
        var config = AppConfig.default
        config.device = DeviceConfig(id: deviceId, name: "Test Mac")
        config.mqtt.host = host
        config.mqtt.port = port
        config.sensors = SensorsConfig(
            audio: off, screenLock: off, brightness: off, focus: off, battery: off,
            claudeUsage: ClaudeUsageConfig(enabled: true, pollInterval: 300),
            systemStats: off
        )
        try config.save(to: configPath)

        let cli = FakeCLI()
        cli.answer(.success(usage(all: 12, fable: 21)))
        let intervalChanges = Recorder()
        let agent = AgentCore(
            config: config,
            configPath: configPath,
            onClaudePollIntervalChange: { intervalChanges.record($0) },
            readPassword: { nil },
            claudeFetch: cli.fetch
        )

        func state(_ key: String) -> String { "macquitto/\(deviceId)/sensor/\(key)/state" }
        func command(_ key: String) -> String { "macquitto/\(deviceId)/command/\(key)/set" }

        await agent.start()
        let connected = await waitUntil(timeout: 15) { await agent.mqttState == .connected }
        XCTAssertTrue(connected, "agent did not connect to \(broker)")
        let published = await waitUntil { await agent.claudeUsageValues["claude_updated"] != nil }
        XCTAssertTrue(published)

        // Give the agent time to finish publishing, so everything below can only
        // reach Home Assistant if the broker retained it.
        try await Task.sleep(nanoseconds: 1_000_000_000)

        // --- Home Assistant starts after the values were published, as it does
        //     after a restart. It must still get every state, from the broker.
        let homeAssistant = HomeAssistant(host: host, port: port)
        try await homeAssistant.connect(subscribingTo: ["macquitto/\(deviceId)/#", "homeassistant/#"])
        defer { Task { await homeAssistant.disconnect() } }

        let stateKeys = [
            "claude_week_all", "claude_week_fable", "claude_week_all_reset",
            "claude_week_fable_reset", "claude_updated", "claude_poll_interval",
        ]
        let gotRetained = await waitUntil { stateKeys.allSatisfy { homeAssistant.latest(state($0)) != nil } }
        XCTAssertTrue(gotRetained, "missing retained state: \(stateKeys.filter { homeAssistant.latest(state($0)) == nil })")
        for key in stateKeys {
            XCTAssertEqual(homeAssistant.messages(state(key)).first?.retained, true, "\(key) was not retained")
        }
        XCTAssertEqual(homeAssistant.latest(state("claude_week_all")), "12")
        XCTAssertEqual(homeAssistant.latest(state("claude_week_fable")), "21")
        XCTAssertEqual(homeAssistant.latest(state("claude_poll_interval")), "5")
        XCTAssertEqual(homeAssistant.latest("macquitto/\(deviceId)/availability"), "online")
        XCTAssertNotNil(homeAssistant.latest("homeassistant/button/\(deviceId)_claude_update/config"))
        XCTAssertNotNil(homeAssistant.latest("homeassistant/number/\(deviceId)_claude_poll_interval/config"))
        XCTAssertNotNil(homeAssistant.latest("homeassistant/sensor/\(deviceId)_claude_week_fable/config"))

        // --- "Update now" fetches straight away.
        let callsBefore = cli.calls
        cli.answer(.success(usage(all: 30, fable: 45)))
        try await homeAssistant.send("PRESS", to: command("claude_update"))
        let refreshed = await waitUntil { homeAssistant.latest(state("claude_week_all")) == "30" }
        XCTAssertTrue(refreshed, "Update now did not publish new values")
        XCTAssertEqual(homeAssistant.latest(state("claude_week_fable")), "45")
        XCTAssertEqual(cli.calls, callsBefore + 1)

        // --- A failed poll publishes nothing: values and claude_updated stay.
        let updatedBefore = homeAssistant.messages(state("claude_updated")).count
        cli.answer(.failure(PollFailed()))
        try await homeAssistant.send("PRESS", to: command("claude_update"))
        let polledAgain = await waitUntil { cli.calls == callsBefore + 2 }
        XCTAssertTrue(polledAgain)
        try await Task.sleep(nanoseconds: 500_000_000)
        XCTAssertEqual(homeAssistant.messages(state("claude_updated")).count, updatedBefore)
        XCTAssertEqual(homeAssistant.latest(state("claude_week_all")), "30")

        // --- The poll interval number: confirmed back, saved to the config file,
        //     and it does not cause an extra poll.
        try await homeAssistant.send("10", to: command("claude_poll_interval"))
        let intervalConfirmed = await waitUntil { homeAssistant.latest(state("claude_poll_interval")) == "10" }
        XCTAssertTrue(intervalConfirmed)
        let saved = await waitUntil { (try? AppConfig.read(from: configPath).sensors.claudeUsage.pollInterval) == 600 }
        XCTAssertTrue(saved, "poll interval was not saved to the config file")
        XCTAssertEqual(intervalChanges.all, [600])
        XCTAssertEqual(try AppConfig.read(from: configPath).device.id, deviceId, "the rest of the config must survive")

        // Below the floor is raised to 2 minutes, never accepted as is.
        try await homeAssistant.send("1", to: command("claude_poll_interval"))
        let floored = await waitUntil { homeAssistant.latest(state("claude_poll_interval")) == "2" }
        XCTAssertTrue(floored)
        XCTAssertEqual(try AppConfig.read(from: configPath).sensors.claudeUsage.pollInterval, 120)
        XCTAssertEqual(cli.calls, callsBefore + 2, "changing the interval must not poll")

        await agent.stop()
    }
}
