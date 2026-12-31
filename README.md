<p align="center">
  <img src="Icons/app-icon.svg" width="128" height="128" alt="Macquitto">
</p>

<h1 align="center">Macquitto</h1>

<p align="center">
  A native macOS menu bar agent that exposes system sensors and actions to
  <a href="https://www.home-assistant.io">Home Assistant</a> via MQTT.
</p>

<p align="center">
  <img src="https://img.shields.io/badge/macOS-14%2B-blue" alt="macOS 14+">
  <img src="https://img.shields.io/badge/Swift-5.10-orange" alt="Swift 5.10">
  <img src="https://img.shields.io/github/license/dennispg/macquitto" alt="MIT License">
</p>

---

Macquitto runs quietly in your menu bar and publishes Mac system state to Home Assistant through MQTT discovery. Use it to build automations based on your Mac's volume, screen lock, battery level, focus mode, display brightness, and system load — or control them remotely.

## Sensors

| Sensor | Entities | Poll Interval |
|--------|----------|---------------|
| **Audio** | Volume level, mute state, output device name | 2s |
| **Screen Lock** | Locked / Unlocked | 5s |
| **Display Brightness** | Built-in display brightness % | 10s |
| **Focus Mode** | Do Not Disturb / Focus on or off | 10s |
| **Battery** | Battery level %, charging state | 60s |
| **System Stats** (off by default) | CPU usage % and load, memory usage % and GB used, startup disk usage % and GB free, network download and upload rate | 30s |
| **Claude Usage** (off by default) | Weekly usage % for all models and for Fable, when each resets, last update time | 300s |

All sensors use [MQTT Discovery](https://www.home-assistant.io/integrations/mqtt/#mqtt-discovery) and appear automatically in Home Assistant.

### System Stats

Off by default; turn it on in Settings → Sensors or with `sensors.system_stats.enabled: true`.

| Entity | State topic key | Value |
|--------|-----------------|-------|
| CPU Usage | `cpu_usage` | % of all cores in use since the previous poll |
| CPU Load (1m) | `cpu_load` | 1-minute load average |
| Memory Usage | `memory_usage` | % of physical memory in use |
| Memory Used | `memory_used` | GB: app memory + wired + compressed, as in Activity Monitor |
| Disk Usage | `disk_usage` | % of the startup disk in use |
| Disk Free | `disk_free` | GB available on the startup disk, as Finder reports it (includes space macOS can free by purging) |
| Network Download | `network_download` | kB/s since the previous poll |
| Network Upload | `network_upload` | kB/s since the previous poll |

Network rates cover the Ethernet and Wi-Fi interfaces (`en*`). VPN tunnels and bridges are left out because they carry the same traffic a second time. Only the startup disk is reported.

### Claude Usage

Publishes how much of your weekly Claude limits you have used, so you can chart it or get a warning before you run out. It is off by default; turn it on in Settings → Sensors or with `sensors.claude_usage.enabled: true`.

| Entity | State topic key | Value |
|--------|-----------------|-------|
| Claude Weekly Usage | `claude_week_all` | % of the weekly limit, all models |
| Claude Weekly Fable Usage | `claude_week_fable` | % of the weekly Fable limit |
| Claude Weekly Reset | `claude_week_all_reset` | Timestamp |
| Claude Weekly Fable Reset | `claude_week_fable_reset` | Timestamp |
| Claude Usage Updated | `claude_updated` | Timestamp of the last successful poll |
| Claude Update Now | button | Polls immediately |
| Claude Poll Interval | number, minutes | 2–1440, saved to `config.yaml` |

How it works:

- **It asks the `claude` CLI.** Macquitto runs [Claude Code](https://claude.com/claude-code)'s `claude` command and reads the usage it reports. It never reads or stores your Claude login or tokens. You need `claude` installed and logged in.
- **Finding `claude`.** A menu bar app does not get your shell's `PATH`, so Macquitto looks in `~/.local/bin`, `~/.claude/local`, `/opt/homebrew/bin`, `/usr/local/bin`, `~/.npm-global/bin`, `~/.bun/bin` and `~/.volta/bin`, then in its own `PATH`. If yours is somewhere else, set `claude_path`.
- **Polling.** Every 300 seconds by default and never more often than every 120. The Update Now button polls at once and restarts the interval. Each poll runs `claude` in an empty temporary folder, gives it 30 seconds, and always ends the process.
- **Failures.** If a poll fails, the last values stay as they are and Claude Usage Updated does not change, so that timestamp tells you how fresh the numbers are.
- **Restarts.** These states are published as retained, so they are back immediately after Home Assistant restarts.

## Actions

| Action | MQTT Command | Payload |
|--------|-------------|---------|
| **Set Volume** | `macquitto/{device_id}/set_volume` | `0`–`100` |
| **Set Mute** | `macquitto/{device_id}/set_mute` | `true` / `false` |
| **Screen Lock** | `macquitto/{device_id}/screen_lock` | `lock` |
| **Set Brightness** | `macquitto/{device_id}/set_brightness` | `0`–`100` |
| **Claude Update Now** | `macquitto/{device_id}/command/claude_update/set` | any |
| **Claude Poll Interval** | `macquitto/{device_id}/command/claude_poll_interval/set` | minutes, `2`–`1440` |

## Installation

### Build from source

Requires Xcode 15+ or the Swift 5.10 toolchain.

```bash
git clone https://github.com/dennispg/macquitto.git
cd macquitto
./scripts/build-app.sh
```

The app bundle is created at `.build/release/Macquitto.app`. Copy it to `/Applications/` or run it directly:

```bash
open .build/release/Macquitto.app
```

### Headless mode

Run without the menu bar UI (useful for headless Macs or running as a background service):

```bash
swift build -c release
.build/release/Macquitto --headless
```

## Configuration

Config is stored at `~/.config/macquitto/config.yaml`. A default config is created on first launch.

```yaml
device:
  id: "your-hardware-uuid"
  name: "My Mac"
mqtt:
  host: "homeassistant.local"
  port: 1883
  tls: false
  username: "mqtt_user"
  discovery_prefix: "homeassistant"
  base_topic: "macquitto"
  keepalive: 60
sensors:
  audio:
    enabled: true
    poll_interval: 2
  screen_lock:
    enabled: true
    poll_interval: 5
  brightness:
    enabled: true
    poll_interval: 10
  focus:
    enabled: true
    poll_interval: 10
  battery:
    enabled: true
    poll_interval: 60
  system_stats:
    enabled: false
    poll_interval: 30
  claude_usage:
    enabled: false
    poll_interval: 300              # seconds, minimum 120
    # claude_path: /path/to/claude  # only if it is not found automatically
general:
  show_menu_bar_icon: true
  log_level: "info"
```

Sections added in newer versions are optional: a config file written by an older version keeps working and picks up the defaults.

### MQTT password

The MQTT password is stored in the macOS Keychain, not in the config file.

Set it from the command line:

```bash
.build/release/Macquitto --set-password
```

Or enter it in the Settings window under the MQTT tab.

### CLI options

```
--headless       Run without menu bar UI
--config <path>  Path to config file (default: ~/.config/macquitto/config.yaml)
--set-password   Set MQTT password in Keychain
--show-config    Print current config (password redacted)
--version        Print version
```

## How it works

Macquitto connects to your MQTT broker and publishes [Home Assistant MQTT Discovery](https://www.home-assistant.io/integrations/mqtt/#mqtt-discovery) messages for each sensor. Home Assistant automatically creates entities for the device. Sensor values are polled at configurable intervals and published to MQTT state topics.

Actions are handled by subscribing to MQTT command topics. When Home Assistant (or any MQTT client) publishes to a command topic, Macquitto executes the corresponding system action.

If the MQTT connection drops, sensors continue polling locally and the agent reconnects automatically. The menu bar icon shows connection status with a red dot when disconnected.

## Development

```bash
swift build
swift test
```

Two tests are skipped unless you ask for them:

```bash
# Read usage from the real claude CLI
MACQUITTO_LIVE_CLAUDE=1 swift test --filter testLiveCLI

# Run the agent against a real MQTT broker (one that allows anonymous clients)
docker run --rm -p 127.0.0.1:18831:1883 eclipse-mosquitto:2 mosquitto -c /mosquitto-no-auth.conf
MACQUITTO_TEST_BROKER=127.0.0.1:18831 swift test --filter ClaudeUsageMQTTTests
```

## License

[MIT](LICENSE)
