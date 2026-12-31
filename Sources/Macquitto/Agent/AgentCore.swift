import Foundation

actor AgentCore {
    private var config: AppConfig
    /// Where config changes made from Home Assistant are saved. Nil means the default path.
    private let configPath: URL?
    /// Called after the Claude poll interval was changed from Home Assistant, with the new value in seconds.
    private let onClaudePollIntervalChange: (@Sendable (Int) async -> Void)?
    private var claudeUsageSensor: ClaudeUsageSensor?
    /// Replaceable so tests can run without the Keychain or the claude CLI.
    private let readPassword: @Sendable () throws -> String?
    private let claudeFetch: ClaudeUsageSensor.Fetch?
    private var mqttManager: MQTTManager?
    private var sensorManager: SensorManager?
    private var actionManager: ActionManager?
    private var isRunning = false
    private var mqttConnectTask: Task<Void, Never>?

    init(
        config: AppConfig,
        configPath: URL? = nil,
        onClaudePollIntervalChange: (@Sendable (Int) async -> Void)? = nil,
        readPassword: @escaping @Sendable () throws -> String? = { try KeychainHelper.readPassword() },
        claudeFetch: ClaudeUsageSensor.Fetch? = nil
    ) {
        self.config = config
        self.configPath = configPath
        self.onClaudePollIntervalChange = onClaudePollIntervalChange
        self.readPassword = readPassword
        self.claudeFetch = claudeFetch
    }

    func start() async {
        guard !isRunning else {
            Log.warning("Agent is already running", category: .general)
            return
        }

        Log.info("Starting agent for device: \(config.device.id) (\(config.device.name))", category: .general)

        // Set log level from config
        if let level = LogLevel(rawValue: config.general.logLevel) {
            Log.level = level
        }

        // Read MQTT password from Keychain
        let password: String?
        do {
            password = try readPassword()
        } catch {
            Log.error("Failed to read MQTT password from Keychain: \(error)", category: .config)
            password = nil
        }

        // Initialize MQTT manager
        let mqtt = MQTTManager(
            config: config.mqtt,
            deviceId: config.device.id,
            password: password
        )
        self.mqttManager = mqtt

        // Initialize sensor manager
        let sensors = SensorManager(
            mqttManager: mqtt,
            deviceId: config.device.id,
            baseTopic: config.mqtt.baseTopic,
            discoveryPrefix: config.mqtt.discoveryPrefix,
            deviceName: config.device.name
        )
        self.sensorManager = sensors

        // Register sensors
        let audioSensor = AudioSensor(config: config.sensors.audio)
        await sensors.register(audioSensor)

        let screenLockSensor = ScreenLockSensor(config: config.sensors.screenLock)
        await sensors.register(screenLockSensor)

        let brightnessSensor = BrightnessSensor(config: config.sensors.brightness)
        await sensors.register(brightnessSensor)

        let focusSensor = FocusSensor(config: config.sensors.focus)
        await sensors.register(focusSensor)

        let batterySensor = BatterySensor(config: config.sensors.battery)
        await sensors.register(batterySensor)

        await sensors.register(SystemStatsSensor(config: config.sensors.systemStats))

        let claudeSensor = ClaudeUsageSensor(config: config.sensors.claudeUsage, fetch: claudeFetch)
        await sensors.register(claudeSensor)
        self.claudeUsageSensor = claudeSensor
        if claudeSensor.isEnabled {
            // State of the poll interval number entity; published once MQTT connects.
            try? await sensors.publish(claudeSensor.pollIntervalState, for: claudeSensor)
        }

        // Install event-driven listeners for instant change detection
        audioSensor.onStateChange = { [weak sensors, weak audioSensor] in
            guard let sensors = sensors, let audioSensor = audioSensor else { return }
            Task { await sensors.publishSensorState(audioSensor) }
        }
        audioSensor.installListeners()

        screenLockSensor.onStateChange = { [weak sensors, weak screenLockSensor] in
            guard let sensors = sensors, let screenLockSensor = screenLockSensor else { return }
            Task { await sensors.publishSensorState(screenLockSensor) }
        }
        screenLockSensor.installListeners()

        // Start sensor polling — sensors run regardless of MQTT state
        await sensors.startPolling()

        // Initialize action manager
        let actions = ActionManager(
            mqttManager: mqtt,
            deviceId: config.device.id,
            baseTopic: config.mqtt.baseTopic
        )
        self.actionManager = actions

        // Register actions (local only, no MQTT needed)
        await actions.register(SetVolumeAction())
        await actions.register(SetMuteAction())
        await actions.register(ScreenLockAction())
        await actions.register(SetBrightnessAction())
        if claudeSensor.isEnabled {
            await actions.register(ClaudeUpdateAction { [weak self] in
                await self?.updateClaudeUsageNow()
            })
            await actions.register(ClaudePollIntervalAction { [weak self] seconds in
                await self?.setClaudePollInterval(seconds: seconds)
            })
        }

        // Set up reconnect callback so discovery/subscriptions are restored after reconnect
        await mqtt.setOnReconnect { [weak self] in
            await self?.onMQTTConnected()
        }

        isRunning = true
        Log.info("Agent started (sensors polling)", category: .general)

        // Attempt MQTT connection in the background — failure is non-fatal
        mqttConnectTask = Task { [weak self] in
            await self?.connectMQTT()
        }
    }

    func stop() async {
        Log.info("Stopping agent...", category: .general)

        mqttConnectTask?.cancel()
        mqttConnectTask = nil

        if let sensors = sensorManager {
            await sensors.stopPolling()
        }

        if let mqtt = mqttManager {
            let currentState = await mqtt.state
            if currentState == .connected {
                await mqtt.disconnect()
            } else {
                await mqtt.forceShutdown()
            }
        }

        sensorManager = nil
        claudeUsageSensor = nil
        actionManager = nil
        mqttManager = nil
        isRunning = false
        Log.info("Agent stopped", category: .general)
    }

    var mqttState: MQTTManagerState {
        get async {
            if let mqtt = mqttManager {
                return await mqtt.state
            }
            return .disconnected
        }
    }

    // MARK: - Claude Usage

    /// Last published Claude usage values, keyed like the MQTT state topics.
    var claudeUsageValues: [String: String] {
        get async {
            await sensorManager?.retainedValues(for: ClaudeUsageSensor.sensorId) ?? [:]
        }
    }

    func updateClaudeUsageNow() async {
        guard let sensors = sensorManager else { return }
        Log.info("Claude usage update requested", category: .sensor)
        await sensors.pollNow(sensorId: ClaudeUsageSensor.sensorId)
    }

    /// Change the poll interval while running and save it to the config file.
    func setClaudePollInterval(seconds: Int) async {
        guard let sensors = sensorManager, let sensor = claudeUsageSensor, sensor.isEnabled else { return }
        let seconds = ClaudeUsageConfig.clampPollInterval(seconds)

        sensor.pollInterval = TimeInterval(seconds)
        config.sensors.claudeUsage.pollInterval = seconds
        await sensors.reschedule(sensorId: sensor.id)
        Log.info("Claude poll interval set to \(seconds)s", category: .sensor)

        do {
            // Publishes the new state, which is what confirms the change in Home Assistant.
            try await sensors.publish(sensor.pollIntervalState, for: sensor)
        } catch {
            Log.warning("Failed to publish Claude poll interval: \(error)", category: .sensor)
        }

        do {
            try AppConfig.update(at: configPath) { $0.sensors.claudeUsage.pollInterval = seconds }
        } catch {
            Log.error("Failed to save Claude poll interval to config: \(error)", category: .config)
        }

        await onClaudePollIntervalChange?(seconds)
    }

    // MARK: - MQTT Connection

    /// Attempt to connect MQTT and set up discovery/subscriptions.
    /// On failure, MQTTManager's reconnect logic will keep retrying.
    private func connectMQTT() async {
        guard let mqtt = mqttManager else { return }

        do {
            try await mqtt.connect()
            await onMQTTConnected()
        } catch {
            Log.warning("MQTT connection failed, will retry: \(error)", category: .mqtt)
            // connect() failed before establishing a connection, so the close listener
            // won't fire. We need to trigger reconnect manually.
            await mqtt.scheduleReconnect()
        }
    }

    /// Called when MQTT connection is established (initial or reconnect).
    /// Publishes discovery configs, availability, and subscribes to actions.
    func onMQTTConnected() async {
        guard let mqtt = mqttManager else { return }

        do {
            try await mqtt.publishAvailability(online: true)
        } catch {
            Log.warning("Failed to publish availability: \(error)", category: .mqtt)
        }

        if let sensors = sensorManager {
            await sensors.publishDiscoveryConfigs()
            await sensors.republishRetainedStates()
        }

        if let actions = actionManager {
            await actions.subscribeAll()
        }

        Log.info("MQTT connected — discovery and subscriptions active", category: .general)
    }
}
