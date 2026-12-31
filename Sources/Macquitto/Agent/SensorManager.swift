import Foundation

actor SensorManager {
    private var sensors: [Sensor] = []
    private var pollingTasks: [String: Task<Void, Never>] = [:]
    private let mqttManager: MQTTManager
    private let deviceId: String
    private let baseTopic: String
    private let discoveryPrefix: String
    private let deviceName: String

    /// Consecutive failure count per sensor ID.
    private var failureCounts: [String: Int] = [:]
    /// Sensors marked unavailable after exceeding the failure threshold.
    private var unavailableSensors: Set<String> = []
    private static let failureThreshold = 3

    /// Last published values of sensors with `retainState`, by sensor ID.
    private var retainedValues: [String: [String: String]] = [:]
    /// When each sensor's last poll started, for rescheduling.
    private var lastPollStart: [String: Date] = [:]

    init(mqttManager: MQTTManager, deviceId: String, baseTopic: String, discoveryPrefix: String, deviceName: String) {
        self.mqttManager = mqttManager
        self.deviceId = deviceId
        self.baseTopic = baseTopic
        self.discoveryPrefix = discoveryPrefix
        self.deviceName = deviceName
    }

    func register(_ sensor: Sensor) {
        sensors.append(sensor)
        Log.info("Registered sensor: \(sensor.id) (enabled=\(sensor.isEnabled), interval=\(sensor.pollInterval)s)", category: .sensor)
    }

    func publishDiscoveryConfigs() async {
        for sensor in sensors where sensor.isEnabled {
            let configs = sensor.discoveryConfigs(
                deviceId: deviceId,
                baseTopic: baseTopic,
                discoveryPrefix: discoveryPrefix,
                deviceName: deviceName
            )
            for config in configs {
                do {
                    let json = try config.jsonPayload()
                    try await mqttManager.publish(topic: config.topic, payload: json, retain: true)
                    Log.debug("Published discovery config: \(config.topic)", category: .sensor)
                } catch {
                    Log.error("Failed to publish discovery config for \(config.topic): \(error)", category: .sensor)
                }
            }
        }
        Log.info("Published all discovery configs", category: .sensor)
    }

    func startPolling() async {
        for sensor in sensors where sensor.isEnabled {
            startPollingLoop(for: sensor)
        }
        Log.info("Started polling for \(sensors.filter { $0.isEnabled }.count) sensors", category: .sensor)
    }

    func stopPolling() {
        for (id, task) in pollingTasks {
            task.cancel()
            Log.debug("Stopped polling for \(id)", category: .sensor)
        }
        pollingTasks.removeAll()
    }

    /// Publish current state for a sensor immediately (used by event-driven listeners)
    func publishSensorState(_ sensor: Sensor) async {
        do {
            let values = try await sensor.poll()
            try await publish(values, for: sensor)
            recordSuccess(for: sensor.id)
        } catch {
            Log.error("Failed to publish state for sensor \(sensor.id): \(error)", category: .sensor)
        }
    }

    // MARK: - Retained State

    /// Publish values for a sensor. For a sensor with `retainState` they are also
    /// remembered, so they can be published again after a reconnect.
    func publish(_ values: [String: String], for sensor: Sensor) async throws {
        if sensor.retainState {
            retainedValues[sensor.id, default: [:]].merge(values) { _, new in new }
        }
        for (subSensor, value) in values {
            let topic = "\(baseTopic)/\(deviceId)/sensor/\(subSensor)/state"
            try await mqttManager.publish(topic: topic, payload: value, retain: sensor.retainState)
        }
    }

    /// Last published values of a sensor with `retainState`.
    func retainedValues(for sensorId: String) -> [String: String] {
        retainedValues[sensorId] ?? [:]
    }

    /// Publish remembered values again. Called on every MQTT connect: publishing
    /// while disconnected is dropped, and the first poll runs before the broker is up.
    func republishRetainedStates() async {
        for sensor in sensors where sensor.isEnabled && sensor.retainState {
            guard let values = retainedValues[sensor.id], !values.isEmpty else { continue }
            do {
                try await publish(values, for: sensor)
            } catch {
                Log.error("Failed to republish state for sensor \(sensor.id): \(error)", category: .sensor)
            }
        }
    }

    // MARK: - Rescheduling

    /// Poll a sensor now and restart its interval from this moment.
    /// A poll already in flight is cancelled and replaced.
    func pollNow(sensorId: String) {
        guard let sensor = sensors.first(where: { $0.id == sensorId && $0.isEnabled }) else { return }
        startPollingLoop(for: sensor)
    }

    /// Apply a changed `pollInterval` without polling early: the next poll is one
    /// new interval after the last one started.
    func reschedule(sensorId: String) {
        guard let sensor = sensors.first(where: { $0.id == sensorId && $0.isEnabled }),
              pollingTasks[sensorId] != nil
        else { return }
        let elapsed = lastPollStart[sensorId].map { Date().timeIntervalSince($0) } ?? sensor.pollInterval
        startPollingLoop(for: sensor, initialDelay: max(0, sensor.pollInterval - elapsed))
    }

    // MARK: - Failure Tracking

    private func recordSuccess(for sensorId: String) {
        if failureCounts[sensorId] != nil {
            failureCounts[sensorId] = 0
        }
        if unavailableSensors.remove(sensorId) != nil {
            Log.info("Sensor \(sensorId) is available again", category: .sensor)
        }
    }

    private func recordFailure(for sensorId: String) {
        let count = (failureCounts[sensorId] ?? 0) + 1
        failureCounts[sensorId] = count

        if count >= Self.failureThreshold && !unavailableSensors.contains(sensorId) {
            unavailableSensors.insert(sensorId)
            Log.error("Sensor \(sensorId) marked unavailable after \(count) consecutive failures", category: .sensor)
        }
    }

    // MARK: - Polling Loop

    private func startPollingLoop(for sensor: Sensor, initialDelay: TimeInterval = 0) {
        pollingTasks[sensor.id]?.cancel()

        let task = Task { [weak self] in
            if initialDelay > 0 {
                do {
                    try await Task.sleep(nanoseconds: UInt64(initialDelay * 1_000_000_000))
                } catch {
                    return
                }
            }

            while !Task.isCancelled {
                await self?.pollOnce(sensor)

                do {
                    try await Task.sleep(nanoseconds: UInt64(sensor.pollInterval * 1_000_000_000))
                } catch {
                    return
                }
            }
        }

        pollingTasks[sensor.id] = task
    }

    private func pollOnce(_ sensor: Sensor) async {
        lastPollStart[sensor.id] = Date()
        do {
            let values = try await sensor.poll()
            // Cancelled means stopped or replaced by a newer poll; not a result to publish.
            if Task.isCancelled { return }
            try await publish(values, for: sensor)
            recordSuccess(for: sensor.id)
        } catch {
            if Task.isCancelled { return }
            Log.warning("Poll failed for sensor \(sensor.id): \(error)", category: .sensor)
            recordFailure(for: sensor.id)
        }
    }
}
