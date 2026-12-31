import SwiftUI

struct SensorSettingsView: View {
    @Bindable var appState: AppState
    @State private var hasChanges = false

    var body: some View {
        Form {
            Section("Sensors") {
                sensorRow(
                    name: "Audio",
                    detail: "Volume, Mute, Output/Input Device",
                    icon: "speaker.wave.2.fill",
                    enabled: $appState.config.sensors.audio.enabled,
                    pollInterval: $appState.config.sensors.audio.pollInterval,
                    currentValues: audioValues
                )

                sensorRow(
                    name: "Screen Lock",
                    detail: "Lock state detection",
                    icon: "lock.fill",
                    enabled: $appState.config.sensors.screenLock.enabled,
                    pollInterval: $appState.config.sensors.screenLock.pollInterval,
                    currentValues: appState.sensorValues["screen_lock"].map { [$0] } ?? []
                )

                sensorRow(
                    name: "Display Brightness",
                    detail: "Built-in display",
                    icon: "sun.max.fill",
                    enabled: $appState.config.sensors.brightness.enabled,
                    pollInterval: $appState.config.sensors.brightness.pollInterval,
                    currentValues: appState.sensorValues["brightness"].map { [$0] } ?? []
                )

                sensorRow(
                    name: "Focus Mode",
                    detail: "Do Not Disturb / Focus",
                    icon: "moon.fill",
                    enabled: $appState.config.sensors.focus.enabled,
                    pollInterval: $appState.config.sensors.focus.pollInterval,
                    currentValues: appState.sensorValues["focus"].map { [$0] } ?? []
                )

                sensorRow(
                    name: "Battery",
                    detail: "Level and charging state",
                    icon: "battery.100percent",
                    enabled: $appState.config.sensors.battery.enabled,
                    pollInterval: $appState.config.sensors.battery.pollInterval,
                    currentValues: batteryValues
                )

                sensorRow(
                    name: "System Stats",
                    detail: "CPU, memory, startup disk, network",
                    icon: "cpu",
                    enabled: $appState.config.sensors.systemStats.enabled,
                    pollInterval: $appState.config.sensors.systemStats.pollInterval,
                    currentValues: systemStatsValues
                )
            }

            Section {
                sensorRow(
                    name: "Claude Usage",
                    detail: "Weekly limits, all models and Fable",
                    icon: "gauge.with.dots.needle.33percent",
                    enabled: $appState.config.sensors.claudeUsage.enabled,
                    pollInterval: claudePollMinutes,
                    intervalRange: Self.claudeMinutesRange,
                    intervalUnit: "min",
                    currentValues: claudeValues
                )

                TextField(
                    "Claude CLI path",
                    text: claudePath,
                    prompt: Text("Found automatically")
                )
                .onChange(of: appState.config.sensors.claudeUsage.claudePath) { _, _ in hasChanges = true }

                if appState.config.sensors.claudeUsage.enabled {
                    LabeledContent(claudeUpdatedText) {
                        Button("Update Now") { appState.updateClaudeUsageNow() }
                    }
                }
            } header: {
                Text("Claude")
            } footer: {
                Text("Reads usage by running the claude CLI. Macquitto never reads or stores your Claude login.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section {
                HStack {
                    Spacer()
                    Button("Save & Restart") {
                        appState.saveConfig()
                        hasChanges = false
                        Task { await appState.restartAgent() }
                    }
                    .disabled(!hasChanges)
                    .keyboardShortcut(.defaultAction)
                }
            }
        }
        .formStyle(.grouped)
    }

    private var audioValues: [String] {
        var vals: [String] = []
        if let vol = appState.sensorValues["volume"] {
            vals.append("Vol: \(vol)")
        }
        if let mute = appState.sensorValues["mute"] {
            vals.append(mute)
        }
        if let output = appState.sensorValues["audio_output"] {
            vals.append(output)
        }
        return vals
    }

    private var batteryValues: [String] {
        var vals: [String] = []
        if let level = appState.sensorValues["battery_level"] {
            vals.append(level)
        }
        if let charging = appState.sensorValues["battery_charging"] {
            vals.append(charging)
        }
        return vals
    }

    private var systemStatsValues: [String] {
        var vals: [String] = []
        if let cpu = appState.sensorValues["cpu_usage"] {
            vals.append("CPU: \(cpu)")
        }
        if let memory = appState.sensorValues["memory_usage"] {
            vals.append("Mem: \(memory)")
        }
        return vals
    }

    // MARK: - Claude Usage

    private static let claudeMinutesRange =
        (ClaudeUsageConfig.minPollInterval / 60)...(ClaudeUsageConfig.maxPollInterval / 60)

    /// The config stores seconds; the row edits minutes, like the Home Assistant entity.
    private var claudePollMinutes: Binding<Int> {
        Binding(
            get: { appState.config.sensors.claudeUsage.pollInterval / 60 },
            set: { appState.config.sensors.claudeUsage.pollInterval = ClaudeUsageConfig.clampPollInterval($0 * 60) }
        )
    }

    private var claudePath: Binding<String> {
        Binding(
            get: { appState.config.sensors.claudeUsage.claudePath ?? "" },
            set: {
                let trimmed = $0.trimmingCharacters(in: .whitespaces)
                appState.config.sensors.claudeUsage.claudePath = trimmed.isEmpty ? nil : trimmed
            }
        )
    }

    private var claudeValues: [String] {
        var vals: [String] = []
        if let all = appState.sensorValues["claude_week_all"] {
            vals.append("Week: \(all)")
        }
        if let fable = appState.sensorValues["claude_week_fable"] {
            vals.append("Fable: \(fable)")
        }
        return vals
    }

    private var claudeUpdatedText: String {
        if let updated = appState.sensorValues["claude_updated"] {
            return "Last updated \(updated)"
        }
        return "Not updated yet"
    }

    // MARK: - Rows

    @ViewBuilder
    private func sensorRow(
        name: String,
        detail: String,
        icon: String,
        enabled: Binding<Bool>,
        pollInterval: Binding<Int>,
        intervalRange: ClosedRange<Int> = 1...300,
        intervalUnit: String = "s",
        currentValues: [String]
    ) -> some View {
        HStack(spacing: 12) {
            Toggle("", isOn: enabled)
                .toggleStyle(.switch)
                .labelsHidden()
                .fixedSize()
                .onChange(of: enabled.wrappedValue) { _, _ in hasChanges = true }

            Label {
                VStack(alignment: .leading, spacing: 2) {
                    Text(name)
                        .font(.body)
                    Text(detail)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            } icon: {
                Image(systemName: icon)
                    .foregroundStyle(enabled.wrappedValue ? .primary : .tertiary)
            }

            Spacer()

            // Live values
            if !currentValues.isEmpty && enabled.wrappedValue {
                Text(currentValues.joined(separator: " · "))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: 150, alignment: .trailing)
            }

            // Poll interval
            HStack(spacing: 4) {
                TextField("", value: pollInterval, format: .number)
                    .frame(width: 40)
                    .multilineTextAlignment(.trailing)
                Text(intervalUnit)
                    .foregroundStyle(.secondary)
                Stepper("", value: pollInterval, in: intervalRange)
                    .labelsHidden()
            }
            .onChange(of: pollInterval.wrappedValue) { _, _ in hasChanges = true }
        }
    }
}
