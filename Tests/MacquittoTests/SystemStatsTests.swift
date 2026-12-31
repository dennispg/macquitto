import XCTest
@testable import Macquitto

final class SystemStatsTests: XCTestCase {
    private typealias Ticks = SystemStatsSampler.CPUTicks

    // MARK: - CPU

    func testCPUUsageIsTheShareOfTimeNotIdle() {
        let before = Ticks(user: 1000, system: 500, idle: 8000, nice: 0)
        let after = Ticks(user: 1200, system: 600, idle: 8700, nice: 0)
        // 200 user + 100 system busy, 700 idle.
        XCTAssertEqual(SystemStatsSampler.cpuUsage(from: before, to: after) ?? -1, 30, accuracy: 0.0001)
    }

    func testCPUUsageAtTheExtremes() {
        let start = Ticks(user: 10, system: 10, idle: 10, nice: 10)
        XCTAssertEqual(SystemStatsSampler.cpuUsage(from: start, to: Ticks(user: 10, system: 10, idle: 110, nice: 10)), 0)
        XCTAssertEqual(SystemStatsSampler.cpuUsage(from: start, to: Ticks(user: 60, system: 30, idle: 10, nice: 40)), 100)
        XCTAssertNil(SystemStatsSampler.cpuUsage(from: start, to: start), "no time passed")
    }

    func testCPUUsageSurvivesCounterWrap() {
        let before = Ticks(user: UInt32.max - 49, system: 0, idle: UInt32.max - 49, nice: 0)
        let after = Ticks(user: 50, system: 0, idle: 250, nice: 0)
        // user advanced 100, idle advanced 300.
        XCTAssertEqual(SystemStatsSampler.cpuUsage(from: before, to: after) ?? -1, 25, accuracy: 0.0001)
    }

    // MARK: - Memory and disk

    func testUsedMemoryIsAppPlusWiredPlusCompressed() {
        XCTAssertEqual(
            SystemStatsSampler.usedMemoryPages(internalPages: 1000, purgeable: 200, wired: 300, compressed: 50),
            1150
        )
        XCTAssertEqual(
            SystemStatsSampler.usedMemoryPages(internalPages: 100, purgeable: 200, wired: 300, compressed: 50),
            350,
            "more purgeable than internal must not underflow"
        )
    }

    func testPercentages() {
        XCTAssertEqual(SystemStatsSampler.percent(used: 4, total: 16), 25)
        XCTAssertEqual(SystemStatsSampler.percent(used: 20, total: 16), 100)
        XCTAssertNil(SystemStatsSampler.percent(used: 4, total: 0))
        XCTAssertNil(SystemStatsSampler.percent(used: nil, total: 16))

        var stats = SystemStats()
        stats.diskTotalBytes = 500_000_000_000
        stats.diskFreeBytes = 125_000_000_000
        XCTAssertEqual(stats.diskUsage, 75)
        stats.diskFreeBytes = 600_000_000_000
        XCTAssertNil(stats.diskUsage, "free above total is not a reading")
    }

    // MARK: - Network

    func testRateIsBytesPerSecond() {
        XCTAssertEqual(SystemStatsSampler.rate(from: 1_000, to: 61_000, seconds: 30), 2_000)
        XCTAssertEqual(SystemStatsSampler.rate(from: 5, to: 5, seconds: 30), 0)
    }

    func testRateIsUnknownWhenTheCounterGoesBackwardsOrNoTimePassed() {
        XCTAssertNil(SystemStatsSampler.rate(from: 61_000, to: 1_000, seconds: 30), "interface was reset")
        XCTAssertNil(SystemStatsSampler.rate(from: 1_000, to: 61_000, seconds: 0))
    }

    // MARK: - State values

    func testStateValues() {
        let stats = SystemStats(
            cpuUsage: 12.345,
            loadAverage: 2.5,
            memoryUsedBytes: 12_000_000_000,
            memoryTotalBytes: 16_000_000_000,
            diskFreeBytes: 125_400_000_000,
            diskTotalBytes: 500_000_000_000,
            networkDownloadRate: 1_234_567,
            networkUploadRate: 0
        )

        XCTAssertEqual(SystemStatsSensor.stateValues(for: stats), [
            "cpu_usage": "12.3",
            "cpu_load": "2.50",
            "memory_usage": "75.0",
            "memory_used": "12.00",
            "disk_usage": "74.9",
            "disk_free": "125.4",
            "network_download": "1234.6",
            "network_upload": "0.0",
        ])
    }

    func testStateValuesLeaveOutWhatCouldNotBeRead() {
        XCTAssertEqual(SystemStatsSensor.stateValues(for: SystemStats()), [:])

        var stats = SystemStats()
        stats.loadAverage = 1
        XCTAssertEqual(SystemStatsSensor.stateValues(for: stats), ["cpu_load": "1.00"])
    }

    // MARK: - The real system

    func testReadsThisMac() throws {
        let memory = try XCTUnwrap(SystemStatsSampler.memory())
        XCTAssertGreaterThan(memory.used, 0)
        XCTAssertLessThanOrEqual(memory.used, memory.total)

        let disk = try XCTUnwrap(SystemStatsSampler.disk())
        XCTAssertGreaterThan(disk.total, 0)
        XCTAssertLessThanOrEqual(disk.free, disk.total)

        XCTAssertNotNil(SystemStatsSampler.cpuTicks())
        XCTAssertNotNil(SystemStatsSampler.loadAverage())
        XCTAssertNotNil(SystemStatsSampler.networkCounters())
    }

    func testFirstPollAlreadyReportsEverything() async throws {
        let sensor = SystemStatsSensor(config: SensorConfig(enabled: true, pollInterval: 30))

        let values = try await sensor.poll()

        let keys = [
            "cpu_usage", "cpu_load", "memory_usage", "memory_used",
            "disk_usage", "disk_free", "network_download", "network_upload",
        ]
        XCTAssertEqual(Set(values.keys), Set(keys))
        for key in ["cpu_usage", "memory_usage", "disk_usage"] {
            let percent = try XCTUnwrap(Double(values[key] ?? ""), key)
            XCTAssertTrue((0...100).contains(percent), "\(key) = \(percent)")
        }
        for key in ["network_download", "network_upload", "memory_used", "disk_free"] {
            XCTAssertGreaterThanOrEqual(try XCTUnwrap(Double(values[key] ?? ""), key), 0)
        }
    }

    // MARK: - Sensor

    func testOffByDefault() {
        XCTAssertFalse(AppConfig.default.sensors.systemStats.enabled)
        XCTAssertFalse(SystemStatsSensor(config: SystemStatsSensor.defaultConfig).isEnabled)
    }

    func testDiscoveryMatchesTheStateKeys() throws {
        let sensor = SystemStatsSensor(config: SensorConfig(enabled: true, pollInterval: 30))
        let configs = sensor.discoveryConfigs(
            deviceId: "dev", baseTopic: "macquitto", discoveryPrefix: "homeassistant", deviceName: "Test Mac"
        )
        let values = try XCTUnwrap(SystemStatsSensor.stateValues(for: SystemStats(
            cpuUsage: 1, loadAverage: 1, memoryUsedBytes: 1, memoryTotalBytes: 2,
            diskFreeBytes: 1, diskTotalBytes: 2, networkDownloadRate: 1, networkUploadRate: 1
        )))

        let discovered = Set(configs.compactMap { $0.payload["state_topic"] as? String })
        let published = Set(values.keys.map { "macquitto/dev/sensor/\($0)/state" })
        XCTAssertEqual(discovered, published)
        XCTAssertFalse(sensor.retainState)
        for config in configs {
            XCTAssertNoThrow(try config.jsonPayload())
        }
    }
}
