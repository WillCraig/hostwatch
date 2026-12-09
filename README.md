# hostwatch

Find out why a Mac keeps dropping its connection.

`hostwatch` is a small background recorder for macOS. Every 15 seconds it probes the network, and it also listens for
events (path changes, sleep and wake, Wi-Fi roams, key processes restarting). It writes everything as timestamped JSONL and can
turn the logs into an outage report that says what preceded each drop: sleep, a roam, an interface change, a process dying,
or a DNS-only failure.

It ships as:

- **`hostwatch`**: a command line tool built for people and for agents (stable `--json` output, meaningful exit codes).
- **HostwatchBar**: a menu bar app that shows at a glance whether the recorder is live and whether an outage is in progress.
- **HostwatchCore**: the Swift library both are built on. Collectors plug in through one `Collector` protocol.

Version 1 is deliberately scoped to diagnosing connection drops. Making it a general system-log gatherer is a later
exploration.

## Requirements

macOS 14 or later, Swift 5.9 or later (Xcode 16 recommended). No third-party dependency except
[swift-argument-parser](https://github.com/apple/swift-argument-parser).

hostwatch needs no special permissions. It never asks for any. Where macOS withholds something (for example the Wi-Fi network
name and BSSID, which need Location access) it logs that the data is unavailable and carries on.

## Build

```sh
swift build -c release          # CLI at .build/release/hostwatch
./script/bundle-app.sh          # builds build-app/HostwatchBar.app and bin/hostwatch
```

## Use

```sh
hostwatch start                 # start the background recorder (exit 3 if one is already running)
hostwatch status                # is it running? any outage right now?
hostwatch tail -n 20            # newest events; add --follow to stream
hostwatch summary --since 24h   # outage report
hostwatch snapshot              # one-off capture of full context right now
hostwatch collectors list       # what is being collected and what is unavailable here
hostwatch export --since 24h --out ~/Desktop/hostwatch.tar.gz   # shareable bundle, addresses redacted
hostwatch stop
```

Add `--json` to any command for machine-readable output. `start --interval 30` changes the probe interval.

Logs live in `~/Library/Logs/hostwatch/` (active file `events.jsonl`, rotated at 4 MB, 40 MB total cap by default).
Recorder state, the source of truth shared by the CLI and the menu bar app, is
`~/Library/Application Support/hostwatch/state.json`. Set `HOSTWATCH_HOME=/some/dir` to keep both under another folder.

Only one recorder can run at a time. The recorder holds an exclusive lock, so the CLI and the menu bar app can never start two.

## What it records

| Collector | Mode | What |
| --- | --- | --- |
| `path` | events | Network path changes via `NWPathMonitor`: status, interface types, expensive or constrained, primary interface |
| `wifi` | every interval | CoreWLAN: RSSI, noise, SNR, tx rate, channel and band, radio power, roams. BSSIDs are stored only as a short hash |
| `probes` | every interval | Gateway ping, TCP to 1.1.1.1, DNS lookup timing, HTTPS HEAD to two stable endpoints, TCP to the Cloudflare tunnel edge, each with latency and failure reason |
| `power` | events and every 5 min | Sleep, wake, screen and session events from `NSWorkspace`; read-only scrape of `pmset -g log` and `pmset -g assertions` |
| `system` | every interval | Thermal state, low power mode, battery or AC, uptime |
| `processes` | every interval | Whether cloudflared, T3 Code, Grok Bot, Cursor and tailscaled are alive, and PID changes |
| `context` | on outage or on demand | `ifconfig`, `scutil --dns`, default routes and recent network log lines, size-bounded and captured once per outage |

An outage is declared after two consecutive failing probe rounds (or immediately when the network path becomes unsatisfied).
Rounds are classified as `lan_down`, `wan_down`, `dns_only`, `tunnel_only`, `degraded` or `ok`.

### Log format

One JSON object per line. Every line has `v` (schema version), `ts` (local time with UTC offset), `kind` and usually `src`:

```json
{"class":"ok","fail_count":0,"kind":"probe_round","ok_count":6,"probes":[{"name":"gateway_ping","ok":true,"ms":3.1,"role":"gateway"}],"src":"probes","ts":"2026-01-01T07:00:15.020-05:00","v":1}
{"change":["status","primary"],"kind":"path","primary":"wired","status":"satisfied","src":"path","ts":"2026-01-01T07:03:41.882-05:00","v":1}
{"from":"1a2b3c4d","to":"5e6f7a8b","basis":"bssid","kind":"roam","src":"wifi","ts":"2026-01-01T07:03:40.101-05:00","v":1}
```

## Menu bar app

`build-app/HostwatchBar.app` is a menu bar app with no Dock icon.

| Icon | Meaning |
| --- | --- |
| green radio waves | recording, connection healthy |
| red warning triangle | recording, outage in progress |
| grey stop circle | not recording |

The menu shows the status line, the last drop and today's drop count, and has Start/Stop recording, Open logs folder, Copy
summary and Quit. Start and Stop use the same code as the CLI, so they are always in agreement.

The app is ad-hoc signed, not notarized. Open it once with right-click, Open if Gatekeeper complains.

## Optional: start at login

hostwatch never installs anything on its own. If you want it at login, save this as
`~/Library/LaunchAgents/com.example.hostwatch.plist` (change the path), then `launchctl load` it yourself:

```xml
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key><string>com.example.hostwatch</string>
  <key>ProgramArguments</key>
  <array>
    <string>/path/to/hostwatch</string>
    <string>run</string>
  </array>
  <key>RunAtLoad</key><true/>
  <key>KeepAlive</key><true/>
</dict>
</plist>
```

## Development

```sh
make test        # swift test (Swift Testing and XCTest)
make lint        # swift-format lint --strict
make coverage    # tests with coverage, llvm-cov report, line-coverage gate
make sanitize    # thread and address sanitizer runs
make app         # bundle and verify HostwatchBar.app
make ci          # everything CI runs
```

Tests never touch the real network, Wi-Fi or `pmset`. Every probe and collector sits behind a protocol with a fake
(`FakeProbe`, `FakeCommandRunner`, `FakeWifiSource`, `FakePathSource`, `FakeCollector`...). Real adapters are exercised
against loopback sockets and URL protocol stubs. Golden files under `Tests/HostwatchCoreTests/Fixtures` pin the summary and
status JSON; regenerate them with `UPDATE_GOLDEN=1 swift test` and review the diff.

CI runs on GitHub-hosted macOS runners only: lint, a macOS 15 and 26 build and test matrix (macOS 14 is the minimum supported OS, but GitHub no longer offers a macOS 14 runner) with a coverage gate, thread and address
sanitizers, an app-bundle verification job, and CodeQL. Pushing a `v*` tag builds a universal binary and a zipped app.

### Adding a collector

Implement `Collector` (`Sources/HostwatchCore/Collectors/Collector.swift`): an `id`, a `summary`, a `mode`, and any of
`start`, `sample`, `snapshot` and `stop`. Emit events through the `EventSink`, put the real OS access behind a small
protocol with a fake, and add it to `CollectorSets.live`.

## Privacy

Logs stay on your Mac. BSSIDs are hashed, SSIDs are never read. `hostwatch export` redacts IPv4 and IPv6 addresses, MAC
addresses, home-directory paths and `.local` hostnames by default (`--no-redact` turns that off). Review a bundle before
sharing it anyway.

## License

MIT. See [LICENSE](LICENSE).
