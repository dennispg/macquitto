import Foundation

/// CPU, memory, startup disk and network statistics.
final class SystemStatsSensor: Sensor {
    static let defaultConfig = SensorConfig(enabled: false, pollInterval: 30)

    let id = "system_stats"
    let isEnabled: Bool
    let pollInterval: TimeInterval

    private let sampler = SystemStatsSampler()

    init(config: SensorConfig) {
        self.isEnabled = config.enabled
        self.pollInterval = TimeInterval(max(1, config.pollInterval))
    }

    // MARK: - Polling

    func poll() async throws -> [String: String] {
        if !sampler.hasBaseline {
            // CPU use and network rates are measured between two readings. Take
            // the first one now so this poll already has something to report.
            _ = sampler.sample()
            try await Task.sleep(nanoseconds: 1_000_000_000)
        }
        return Self.stateValues(for: sampler.sample())
    }

    static func stateValues(for stats: SystemStats) -> [String: String] {
        var values: [String: String] = [:]
        values["cpu_usage"] = stats.cpuUsage.map { format($0) }
        values["cpu_load"] = stats.loadAverage.map { format($0, decimals: 2) }
        values["memory_usage"] = stats.memoryUsage.map { format($0) }
        values["memory_used"] = stats.memoryUsedBytes.map { format(gigabytes($0), decimals: 2) }
        values["disk_usage"] = stats.diskUsage.map { format($0) }
        values["disk_free"] = stats.diskFreeBytes.map { format(gigabytes($0)) }
        values["network_download"] = stats.networkDownloadRate.map { format($0 / 1000) }
        values["network_upload"] = stats.networkUploadRate.map { format($0 / 1000) }
        return values
    }

    /// Decimal gigabytes, as Finder and Disk Utility show them.
    static func gigabytes(_ bytes: UInt64) -> Double {
        Double(bytes) / 1_000_000_000
    }

    static func format(_ value: Double, decimals: Int = 1) -> String {
        String(format: "%.\(decimals)f", locale: Locale(identifier: "en_US_POSIX"), value)
    }

    // MARK: - Discovery

    func discoveryConfigs(deviceId: String, baseTopic: String, discoveryPrefix: String, deviceName: String) -> [MQTTDiscoveryConfig] {
        let device = MQTTDiscoveryConfig.deviceObject(deviceId: deviceId, deviceName: deviceName)
        let availability = "\(baseTopic)/\(deviceId)/availability"

        func sensor(_ key: String, name: String, unit: String?, icon: String, deviceClass: String? = nil) -> MQTTDiscoveryConfig {
            var payload: [String: Any] = [
                "name": name,
                "unique_id": "\(deviceId)_\(key)",
                "state_topic": "\(baseTopic)/\(deviceId)/sensor/\(key)/state",
                "state_class": "measurement",
                "icon": icon,
                "availability_topic": availability,
                "device": device,
            ]
            if let unit {
                payload["unit_of_measurement"] = unit
            }
            if let deviceClass {
                payload["device_class"] = deviceClass
            }
            return MQTTDiscoveryConfig(topic: "\(discoveryPrefix)/sensor/\(deviceId)_\(key)/config", payload: payload)
        }

        return [
            sensor("cpu_usage", name: "CPU Usage", unit: "%", icon: "mdi:cpu-64-bit"),
            sensor("cpu_load", name: "CPU Load (1m)", unit: nil, icon: "mdi:chip"),
            sensor("memory_usage", name: "Memory Usage", unit: "%", icon: "mdi:memory"),
            sensor("memory_used", name: "Memory Used", unit: "GB", icon: "mdi:memory", deviceClass: "data_size"),
            sensor("disk_usage", name: "Disk Usage", unit: "%", icon: "mdi:harddisk"),
            sensor("disk_free", name: "Disk Free", unit: "GB", icon: "mdi:harddisk", deviceClass: "data_size"),
            sensor("network_download", name: "Network Download", unit: "kB/s", icon: "mdi:download-network", deviceClass: "data_rate"),
            sensor("network_upload", name: "Network Upload", unit: "kB/s", icon: "mdi:upload-network", deviceClass: "data_rate"),
        ]
    }
}
