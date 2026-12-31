import Foundation

/// Weekly Claude usage, read from the `claude` CLI.
///
/// A failed poll throws, so nothing is published: Home Assistant keeps the last
/// values and `claude_updated` keeps the time of the last poll that worked.
final class ClaudeUsageSensor: Sensor {
    static let sensorId = "claude_usage"
    static let pollIntervalKey = "claude_poll_interval"
    static let updateCommand = "claude_update"
    static let pollIntervalCommand = "claude_poll_interval"

    typealias Fetch = () async throws -> ClaudeUsage

    let id = ClaudeUsageSensor.sensorId
    let isEnabled: Bool
    /// Usage only changes every few minutes, so Home Assistant must be able to
    /// read the last values back from the broker after it restarts.
    let retainState = true

    private let fetch: Fetch
    private let lock = NSLock()
    private var interval: TimeInterval

    /// Seconds between polls. Can change while running (from Home Assistant).
    var pollInterval: TimeInterval {
        get {
            lock.lock()
            defer { lock.unlock() }
            return interval
        }
        set {
            lock.lock()
            interval = TimeInterval(ClaudeUsageConfig.clampPollInterval(Int(newValue)))
            lock.unlock()
        }
    }

    init(config: ClaudeUsageConfig, fetch: Fetch? = nil) {
        self.isEnabled = config.enabled
        self.interval = TimeInterval(ClaudeUsageConfig.clampPollInterval(config.pollInterval))
        let claudePath = config.claudePath
        self.fetch = fetch ?? { try await ClaudeUsageFetcher.fetch(configuredPath: claudePath) }
    }

    // MARK: - Polling

    func poll() async throws -> [String: String] {
        let usage = try await fetch()
        if usage.weekFable == nil {
            Log.warning("Claude usage has no Fable limit; keeping the last Fable values", category: .sensor)
        }
        return Self.stateValues(for: usage, updatedAt: Date())
    }

    /// State of the poll interval number entity, in minutes.
    var pollIntervalState: [String: String] {
        [Self.pollIntervalKey: String(Int(pollInterval) / 60)]
    }

    static func stateValues(for usage: ClaudeUsage, updatedAt: Date) -> [String: String] {
        var values: [String: String] = [:]
        values["claude_week_all"] = formatPercent(usage.weekAll.percent)
        if let reset = usage.weekAll.resetsAt {
            values["claude_week_all_reset"] = formatTimestamp(reset)
        }
        if let fable = usage.weekFable {
            values["claude_week_fable"] = formatPercent(fable.percent)
            if let reset = fable.resetsAt {
                values["claude_week_fable_reset"] = formatTimestamp(reset)
            }
        }
        values["claude_updated"] = formatTimestamp(updatedAt)
        return values
    }

    static func formatPercent(_ percent: Double) -> String {
        let rounded = (percent * 10).rounded() / 10
        return rounded == rounded.rounded() ? String(Int(rounded)) : String(rounded)
    }

    /// ISO 8601 with a UTC offset, as Home Assistant's timestamp sensors require.
    static func formatTimestamp(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.string(from: date)
    }

    // MARK: - Discovery

    func discoveryConfigs(deviceId: String, baseTopic: String, discoveryPrefix: String, deviceName: String) -> [MQTTDiscoveryConfig] {
        let device = MQTTDiscoveryConfig.deviceObject(deviceId: deviceId, deviceName: deviceName)
        let availability = "\(baseTopic)/\(deviceId)/availability"

        func stateTopic(_ key: String) -> String { "\(baseTopic)/\(deviceId)/sensor/\(key)/state" }
        func commandTopic(_ key: String) -> String { "\(baseTopic)/\(deviceId)/command/\(key)/set" }

        func percent(_ key: String, name: String) -> MQTTDiscoveryConfig {
            MQTTDiscoveryConfig(
                topic: "\(discoveryPrefix)/sensor/\(deviceId)_\(key)/config",
                payload: [
                    "name": name,
                    "unique_id": "\(deviceId)_\(key)",
                    "state_topic": stateTopic(key),
                    "unit_of_measurement": "%",
                    "state_class": "measurement",
                    "icon": "mdi:gauge",
                    "availability_topic": availability,
                    "device": device,
                ]
            )
        }

        func timestamp(_ key: String, name: String, icon: String, diagnostic: Bool = false) -> MQTTDiscoveryConfig {
            var payload: [String: Any] = [
                "name": name,
                "unique_id": "\(deviceId)_\(key)",
                "state_topic": stateTopic(key),
                "device_class": "timestamp",
                "icon": icon,
                "availability_topic": availability,
                "device": device,
            ]
            if diagnostic {
                payload["entity_category"] = "diagnostic"
            }
            return MQTTDiscoveryConfig(topic: "\(discoveryPrefix)/sensor/\(deviceId)_\(key)/config", payload: payload)
        }

        return [
            percent("claude_week_all", name: "Claude Weekly Usage"),
            percent("claude_week_fable", name: "Claude Weekly Fable Usage"),
            timestamp("claude_week_all_reset", name: "Claude Weekly Reset", icon: "mdi:calendar-refresh"),
            timestamp("claude_week_fable_reset", name: "Claude Weekly Fable Reset", icon: "mdi:calendar-refresh"),
            timestamp("claude_updated", name: "Claude Usage Updated", icon: "mdi:clock-check-outline", diagnostic: true),
            MQTTDiscoveryConfig(
                topic: "\(discoveryPrefix)/button/\(deviceId)_\(Self.updateCommand)/config",
                payload: [
                    "name": "Claude Update Now",
                    "unique_id": "\(deviceId)_\(Self.updateCommand)",
                    "command_topic": commandTopic(Self.updateCommand),
                    "payload_press": "PRESS",
                    "icon": "mdi:refresh",
                    "availability_topic": availability,
                    "device": device,
                ]
            ),
            MQTTDiscoveryConfig(
                topic: "\(discoveryPrefix)/number/\(deviceId)_\(Self.pollIntervalKey)/config",
                payload: [
                    "name": "Claude Poll Interval",
                    "unique_id": "\(deviceId)_\(Self.pollIntervalKey)",
                    "state_topic": stateTopic(Self.pollIntervalKey),
                    "command_topic": commandTopic(Self.pollIntervalCommand),
                    "min": ClaudeUsageConfig.minPollInterval / 60,
                    "max": ClaudeUsageConfig.maxPollInterval / 60,
                    "step": 1,
                    "mode": "box",
                    "unit_of_measurement": "min",
                    "entity_category": "config",
                    "icon": "mdi:timer-cog-outline",
                    "availability_topic": availability,
                    "device": device,
                ]
            ),
        ]
    }
}
