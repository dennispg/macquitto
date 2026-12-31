import XCTest
@testable import Macquitto

final class ConfigMigrationTests: XCTestCase {
    private var dir: URL!
    private var configPath: URL { dir.appendingPathComponent("config.yaml") }
    private var backupPath: URL { configPath.appendingPathExtension("backup") }

    /// A config.yaml as Macquitto 1.0.0 wrote it: no `claude_usage` section,
    /// and none of the values are the defaults.
    private let v1Config = """
        device:
          id: test-device-id
          name: Study Mac
        mqtt:
          host: broker.example.test
          port: 1884
          tls: false
          username: mqtt_user
          discovery_prefix: homeassistant
          base_topic: macquitto
          keepalive: 45
        sensors:
          audio:
            enabled: false
            poll_interval: 3
          screen_lock:
            enabled: true
            poll_interval: 7
          brightness:
            enabled: true
            poll_interval: 11
          focus:
            enabled: false
            poll_interval: 13
          battery:
            enabled: true
            poll_interval: 90
        general:
          show_menu_bar_icon: false
          log_level: debug

        """

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("macquitto-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: dir)
    }

    private func write(_ yaml: String) throws {
        try yaml.write(to: configPath, atomically: true, encoding: .utf8)
    }

    private func assertIsV1Config(_ config: AppConfig, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(config.device.id, "test-device-id", file: file, line: line)
        XCTAssertEqual(config.device.name, "Study Mac", file: file, line: line)
        XCTAssertEqual(config.mqtt.host, "broker.example.test", file: file, line: line)
        XCTAssertEqual(config.mqtt.port, 1884, file: file, line: line)
        XCTAssertEqual(config.mqtt.username, "mqtt_user", file: file, line: line)
        XCTAssertEqual(config.mqtt.keepalive, 45, file: file, line: line)
        XCTAssertFalse(config.sensors.audio.enabled, file: file, line: line)
        XCTAssertEqual(config.sensors.audio.pollInterval, 3, file: file, line: line)
        XCTAssertEqual(config.sensors.screenLock.pollInterval, 7, file: file, line: line)
        XCTAssertEqual(config.sensors.brightness.pollInterval, 11, file: file, line: line)
        XCTAssertFalse(config.sensors.focus.enabled, file: file, line: line)
        XCTAssertEqual(config.sensors.battery.pollInterval, 90, file: file, line: line)
        XCTAssertFalse(config.general.showMenuBarIcon, file: file, line: line)
        XCTAssertEqual(config.general.logLevel, "debug", file: file, line: line)
    }

    // MARK: - Old config files

    func testOldConfigLoadsWithoutBeingReset() throws {
        try write(v1Config)

        let result = try AppConfig.loadWithFallback(from: configPath)

        XCTAssertNil(result.error, "an old config must not be treated as malformed")
        assertIsV1Config(result.config)
        XCTAssertEqual(result.config.sensors.claudeUsage, .default)
        XCTAssertFalse(result.config.sensors.systemStats.enabled, "new sensors are off for existing users")
        XCTAssertEqual(result.config.sensors.systemStats.pollInterval, 30)

        XCTAssertFalse(FileManager.default.fileExists(atPath: backupPath.path), "the file must not be moved aside")
        XCTAssertEqual(try String(contentsOf: configPath, encoding: .utf8), v1Config, "the file must be left as it was")
    }

    func testClaudeUsageIsOffByDefaultAndPollsEveryFiveMinutes() {
        let config = ClaudeUsageConfig.default
        XCTAssertFalse(config.enabled)
        XCTAssertEqual(config.pollInterval, 300)
        XCTAssertNil(config.claudePath)
        XCTAssertFalse(AppConfig.default.sensors.claudeUsage.enabled)
    }

    func testOldConfigGainsTheSectionOnSaveAndRoundTrips() throws {
        try write(v1Config)
        var config = try AppConfig.loadWithFallback(from: configPath).config
        config.sensors.claudeUsage = ClaudeUsageConfig(enabled: true, pollInterval: 600, claudePath: "/opt/tools/claude")
        config.sensors.systemStats = SensorConfig(enabled: true, pollInterval: 15)
        try config.save(to: configPath)

        let saved = try String(contentsOf: configPath, encoding: .utf8)
        XCTAssertTrue(saved.contains("claude_usage:"), saved)

        let result = try AppConfig.loadWithFallback(from: configPath)
        XCTAssertNil(result.error)
        assertIsV1Config(result.config)
        XCTAssertEqual(
            result.config.sensors.claudeUsage,
            ClaudeUsageConfig(enabled: true, pollInterval: 600, claudePath: "/opt/tools/claude")
        )
        XCTAssertTrue(saved.contains("system_stats:"), saved)
        XCTAssertTrue(result.config.sensors.systemStats.enabled)
        XCTAssertEqual(result.config.sensors.systemStats.pollInterval, 15)
    }

    // MARK: - The new section

    private func configWithClaudeSection(_ section: String) -> String {
        v1Config.replacingOccurrences(of: "general:", with: "  claude_usage:\(section)\ngeneral:")
    }

    func testPartialSectionUsesDefaultsForTheRest() throws {
        try write(configWithClaudeSection("\n    enabled: true"))

        let result = try AppConfig.loadWithFallback(from: configPath)

        XCTAssertNil(result.error)
        assertIsV1Config(result.config)
        XCTAssertEqual(result.config.sensors.claudeUsage, ClaudeUsageConfig(enabled: true, pollInterval: 300))
    }

    func testPollIntervalIsNeverBelowTwoMinutes() throws {
        try write(configWithClaudeSection("\n    enabled: true\n    poll_interval: 5"))

        let config = try AppConfig.loadWithFallback(from: configPath).config

        XCTAssertEqual(config.sensors.claudeUsage.pollInterval, 120)
        XCTAssertEqual(ClaudeUsageConfig(pollInterval: 1).pollInterval, 120)
        XCTAssertEqual(ClaudeUsageConfig.clampPollInterval(10_000_000), 86_400)
    }

    func testBrokenSectionDoesNotResetTheRestOfTheConfig() throws {
        for section in [" nonsense", "\n    enabled: maybe\n    poll_interval: often", " [1, 2]"] {
            try write(configWithClaudeSection(section))

            let result = try AppConfig.loadWithFallback(from: configPath)

            XCTAssertNil(result.error, section)
            assertIsV1Config(result.config)
            XCTAssertEqual(result.config.sensors.claudeUsage, .default, section)
            XCTAssertFalse(FileManager.default.fileExists(atPath: backupPath.path), section)
        }
    }

    func testGenuinelyMalformedConfigStillFallsBack() throws {
        try write("device: [this is not\n  a config")

        let result = try AppConfig.loadWithFallback(from: configPath)

        XCTAssertNotNil(result.error)
        XCTAssertTrue(FileManager.default.fileExists(atPath: backupPath.path))
    }

    // MARK: - Saving a change made from Home Assistant

    func testUpdateChangesOneFieldOfAnOldConfig() throws {
        try write(v1Config)

        try AppConfig.update(at: configPath) { $0.sensors.claudeUsage.pollInterval = 900 }

        let config = try AppConfig.read(from: configPath)
        assertIsV1Config(config)
        XCTAssertEqual(config.sensors.claudeUsage, ClaudeUsageConfig(enabled: false, pollInterval: 900))
    }

    func testUpdateLeavesAnUnreadableFileAlone() throws {
        let broken = "device: [this is not\n  a config"
        try write(broken)

        XCTAssertThrowsError(try AppConfig.update(at: configPath) { $0.sensors.claudeUsage.pollInterval = 900 })

        XCTAssertEqual(try String(contentsOf: configPath, encoding: .utf8), broken)
        XCTAssertFalse(FileManager.default.fileExists(atPath: backupPath.path))
    }
}
