# AGENTS.md: using and changing hostwatch

hostwatch records why this Mac drops its connection. This file is the contract for agents that drive the CLI or edit the code.

## Driving the CLI

Build once: `swift build -c release` (binary at `.build/release/hostwatch`) or use the copy in `bin/hostwatch`.

Every subcommand takes `--json` and prints exactly one JSON document to stdout (`tail --json` prints one JSON object per
line). Human messages go to stderr. In JSON mode errors are also JSON on stdout:

```json
{"error":{"code":"already_running","message":"recorder is already running (pid 123)"},"ok":false}
```

### Exit codes

| Code | Meaning |
| --- | --- |
| 0 | success (for `status`: the recorder is running) |
| 1 | other failure |
| 3 | `start`: a recorder is already running |
| 4 | `stop` and `status`: no recorder is running |
| 5 | `summary`, `tail`, `export`: no log data in range |
| 64 | usage error (bad flag, bad duration) |

### Commands

| Command | Notes |
| --- | --- |
| `start [--interval 15] [--fail-threshold 2] [--max-file-mb 4] [--max-total-mb 40]` | Detaches a recorder (new session, output to `daemon.out`), waits until it reports running, prints the status document. Refuses a double start. |
| `stop` | SIGTERM, waits up to 10 s, SIGKILL as a last resort. Prints `{"stopped":true,"pid":N,"forced":false,"waited_seconds":N}`. |
| `status --json` | See below. Exit 4 when stopped, with the document still printed. |
| `summary [--since 24h] --json` | Outage report. `--since` takes `90s`, `30m`, `24h`, `2d`, `1w`. |
| `tail [-n 20] [--follow] [--json]` | Newest events. `--json` prints the raw JSONL records. |
| `snapshot [--no-save] --json` | One sample from every collector plus network context, now. Saved under `<logs>/snapshots/`. Takes up to about 30 s. |
| `collectors list --json` | `{"collectors":[{"id","summary","mode","available","note"}]}` |
| `export --since 24h --out FILE.tar.gz [--no-redact]` | Bundle with `events.jsonl`, `summary.json`, `MANIFEST.json`. Redacts addresses and home paths by default. |
| `run` | The foreground recorder. Used internally by `start`. Do not call it from automation unless you want a foreground process. |

### status document

```json
{
  "schema": 1,
  "running": true,
  "stale": false,
  "pid": 4242,
  "started_at": "2026-01-01T07:00:00.000-05:00",
  "uptime_seconds": 600,
  "interval": 15,
  "version": "0.1.0",
  "log_dir": "/path/to/logs",
  "state_file": "/path/to/state.json",
  "collectors": ["path", "wifi", "probes", "power", "system", "processes", "context"],
  "last_tick_at": "2026-01-01T07:09:50.000-05:00",
  "last_tick_age_seconds": 10,
  "last_probe_round": {"at": "...", "classification": "ok", "ok_count": 6, "fail_count": 0, "probes": [{"name": "gateway_ping", "ok": true, "ms": 3.2}]},
  "outage": {"active": false, "causes": []},
  "today_drops": 0,
  "last_drop_at": null,
  "last_drop_duration_seconds": null,
  "now": "2026-01-01T07:10:00.000-05:00"
}
```

`running` is decided by an exclusive file lock, not by trusting a PID, so it is correct even after a crash. `stale: true`
means the state file claims running but the lock is free (the recorder died without a clean stop).
When an outage is active, `outage` carries `since`, `kind`, `causes` and `duration_seconds`.

Dates are ISO-8601 with fractional seconds and a local UTC offset. Keys are snake_case. Additive changes keep `schema` at 1;
a breaking change bumps it.

### Files

| Path | What |
| --- | --- |
| `~/Library/Logs/hostwatch/events.jsonl` | active log (rotated files are `events-<ms>.jsonl`) |
| `~/Library/Application Support/hostwatch/state.json` | recorder state, shared by CLI and app |
| `~/Library/Application Support/hostwatch/hostwatch.lock` | exclusive recorder lock |
| `~/Library/Application Support/hostwatch/hostwatch.pid`, `daemon.out` | PID and the daemon's stdout/stderr |

`HOSTWATCH_HOME=/some/dir` (or `--home`) moves everything under `/some/dir/logs` and `/some/dir/state`. Use it for experiments
and tests so the real logs stay untouched.

## Rules for working on the code

- **No privileged or persistent changes.** No sudo, no `pmset` writes, no `caffeinate`, no launchd agents, no login items. The
  README documents an optional LaunchAgent; the tool never installs it.
- **Never trigger a macOS permission prompt.** If something needs a permission (Location for Wi-Fi names), degrade and record
  that it is unavailable.
- **Privacy.** No real log output, SSIDs, BSSIDs, IP addresses, hostnames or home paths in code, tests, fixtures or docs. Use
  synthetic data (documentation address ranges such as 192.0.2.0/24, made-up names).
- **Tests use fakes.** Anything that would touch Wi-Fi, `pmset`, `ps`, DNS or the internet goes behind a protocol with a fake
  (`CommandRunner`, `Probe`, `WifiSource`, `PathSource`, `PowerEventSource`, `SystemInfo`). Real adapters live in
  `Sources/HostwatchCore/System/` and are tested against loopback or stubs only.
- **CI is hosted macOS only.** Never register a machine as a self-hosted runner for this public repo.
- **One heavy job at a time** when testing locally. Run `script/ci.sh` stages one by one.
- Strict concurrency is on and warnings are errors in CI.

## Layout

```
Sources/HostwatchCore/
  Model/        Event, JSONValue, timestamps, paths
  Storage/      JSONL reader and rotating writer
  Collectors/   Collector protocol and the v1 collectors, with fakes
  System/       real OS adapters (command runner, sockets, CoreWLAN, NWPathMonitor, NSWorkspace)
  Analysis/     OutageDetector, Summary, export and redaction
  Recorder/     Recorder loop, state file, lock, start/stop control
Sources/hostwatch/      CLI (swift-argument-parser)
Sources/HostwatchBar/   menu bar app (SwiftUI MenuBarExtra)
Tests/                  Swift Testing and XCTest suites, golden fixtures
script/                 ci.sh, coverage.sh, bundle-app.sh, verify-app.sh
```

## Checks before you push

```sh
make ci          # lint, strict build, tests with coverage gate, sanitizers, app bundle
```

Dev Board workflow: open an issue first, add it to the board, branch with `gh issue develop`, and put `Closes #N` in the PR.
Do not merge your own PR; the owner reviews.
