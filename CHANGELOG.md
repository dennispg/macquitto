# Changelog

All notable changes to Macquitto will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [1.1.0] - 2026-12-31

### Added

- **Claude Usage sensor** (off by default) — weekly usage for all models and for Fable, when each limit resets, and the time of the last successful update. Usage is read by running the `claude` CLI; Macquitto never reads or stores your Claude login.
- **System Stats sensor** (off by default) — CPU usage and load, memory usage, startup disk usage and free space, network download and upload rate. ([#1](https://github.com/dennispg/macquitto/issues/1))
- Home Assistant controls for Claude Usage: a **Claude Update Now** button and a **Claude Poll Interval** number (minutes) that is saved to `config.yaml`.
- `sensors.system_stats` config section with `enabled` and `poll_interval` (default 30s).
- `sensors.claude_usage` config section with `enabled`, `poll_interval` (default 300s, minimum 120s) and an optional `claude_path`.
- Both new sensors in the Sensors settings tab and the menu bar dropdown.
- Tests (`swift test`), run in CI.

### Changed

- Config sections added after 1.0.0 are optional when loading, so an existing `config.yaml` is no longer at risk of being replaced with defaults when a new section is introduced.
- Sensors can publish retained state, which is published again on every MQTT reconnect. Claude Usage uses this so its values are available right after Home Assistant restarts.

### Fixed

- Saving from the Settings window now writes to the file given with `--config` instead of always writing to the default path.

## [1.0.0] - 2026-02-12

Initial release of Macquitto — a native macOS menu bar agent that exposes system sensors and actions to Home Assistant via MQTT.

### Sensors

- **Audio** — volume level, mute state, output device, input device
- **Display Brightness** — built-in display brightness percentage
- **Screen Lock** — locked/unlocked state detection
- **Focus Mode** — active focus mode detection (Do Not Disturb, custom modes)
- **Battery** — charge level and charging state

### Actions

- Set volume (0–100)
- Toggle mute
- Set display brightness (0–100)
- Lock screen

### Features

- Native macOS menu bar app with live sensor readings
- MQTT discovery for automatic Home Assistant entity registration
- Per-sensor enable/disable and configurable poll intervals
- Settings UI with General, MQTT, and Sensors tabs
- TLS/SSL support with client certificate authentication
- Secure password storage in macOS Keychain
- Connection status indicator with auto-reconnect and LWT
- Start at Login via macOS ServiceManagement
- Headless mode (`--headless`) for running without UI
- CLI options: `--config`, `--set-password`, `--show-config`, `--version`
- YAML configuration at `~/.config/macquitto/config.yaml`

### Requirements

- macOS 14 (Sonoma) or later
