# xpeng-settings

A single-page settings form for the car Pi, and the retirement of nginx on it.

## Why

The archive viewer used to run on the Pi. It wedged a 430 MB Zero W once, because
serving video from a CIFS mount is not a job for that board. The viewer now lives
on the Frigate host as the `xpeng-viewer` container (`http://192.0.2.20:8090`),
reading the same NAS archive over NFS.

What is left for the Pi is the thing only the Pi can do: **change its own
settings**. Hence this page, on port 8081, stdlib Python, no nginx.

## What it can change

Only a whitelist, each value validated against its own type before it is written:

| Key | Kind |
|---|---|
| `XPENG_EMERGENCY_SYNC` / `XPENG_NORMAL_SYNC` | `always` / `home` / `off` |
| `XPENG_RETENTION_DAYS` | integer 0..3650 (0 = keep forever) |
| `XPENG_DELETE_AFTER_UPLOAD` | `1` / `0` — allow the scheduled drive cleanup to delete |
| `XPENG_VIEWS` | "front only" or "all views" (shown with what each costs) |
| `XPENG_DRIVE_RETENTION_DAYS` | integer 0..3650 — days a clip stays **on the car's drive** after being archived (default 14) |
| `XPENG_CLEANUP_TIME` | `HH:MM` local time — daily drive-cleanup time (default `04:00`); saving rewrites the systemd timer immediately |
| `XPENG_CLEANUP_QUIET_SECONDS` | integer 0..86400 — the drive is only taken if the car has been quiet this long (default 300) |
| `XPENG_CLEANUP_WAIT_SECONDS` | integer 0..86400 — at the scheduled time, wait at most this long for a quiet window (default 300) |
| `XPENG_MIN_AGE`, `XPENG_EMERGENCY_INTERVAL`, `XPENG_NORMAL_INTERVAL` | integers |
| `XPENG_EXTRA_DIRS` | letters/digits/space/underscore/dot/dash |

Everything else in the config file - comments, unrelated keys - is preserved
verbatim. The write is a temp file plus rename, so a crash cannot leave a
half-written config.

## Security

HTTP Basic auth, credentials in `/etc/xpeng-settings.env` (mode 600, generated on
install). The comparison is constant-time. It listens on the LAN, which was the
explicit choice for this installation; on a shared network put it behind
Tailscale instead by setting `XPENG_SETTINGS_BIND` to the tailnet address.

There is no shell anywhere: no `eval`, no `system()`, and the text field is
restricted to `[A-Za-z0-9_.- ]`. A value like `$(reboot)` is rejected, which the
test suite demonstrates.

## Install

```bash
sudo bash install.sh      # on the Pi
```

## Pages

Pages: `/`, `/clips`, `/settings`, `/wifi`, `/obd`, `/obd-stats`, `/mqtt`, `/services`, `/perf`.

- `/` - **status**: archiver state and the counts from
  `/var/lib/xpeng/status.json` (written by every lane run), card and NAS usage,
  whether the drive image is mounted read-only, the SSID and address, UDC state,
  uptime/load/memory/temperature. Read-only; no inputs.
  It also reports **Bluetooth** (hci0 state, whether the configured adapter is
  actually linked, the agent's state), **MQTT** (a real probe: connect to the
  broker with the agent's credentials, then read the retained
  `xpeng/obd/available` and `xpeng/archiver/available`) and **Tailscale**
  (`tailscale status --json`: backend state and the node's address).
- `/clips` - a lite local dashcam viewer: scans the clip folders under
  `XPENG_CLIP_ROOTS` (default `/mnt/cam`, the read-only mount of the car's drive
  image), groups front + 360 files by recording minute and day, lists newest first
  with lane (normal / emergency / xguard) and size, and plays or downloads a clip.
  The video endpoint supports HTTP Range (seek, Safari) and streams in chunks with
  Basic auth; clip ids are hashes looked up in the internal scan cache, so no path
  from the URL is ever opened. The page cache refreshes every
  `XPENG_CLIP_CACHE_SECONDS` (15 s) or via `?refresh=1`. No thumbnails, no map and
  no transcoding: the board has no ffmpeg, so clips are served as-is (HEVC plays
  in Safari and HEVC-capable browsers; otherwise download). This is deliberately
  much smaller than the full NAS viewer.
- `/settings` - the whitelisted `XPENG_*` keys (unchanged behaviour).
- `/wifi` - list the configured networks, scan for networks in range, and add one
  (SSID, PSK, priority, hidden). It drives whichever stack the board runs: with
  **NetworkManager** active (vendor Debian images) it lists via `nmcli` and adds
  with `nmcli connection add type wifi … wifi-sec.key-mgmt wpa-psk …`, without
  bringing the new link up, so the current one is not dropped; otherwise it appends
  a `network={}` block to `/etc/wpa_supplicant/wpa_supplicant-wlan0.conf` (mode 600)
  and applies it with `wpa_cli reconfigure` (a `reconfigure` can blip the link for a
  few seconds).
  SSIDs are rejected for control characters, quotes and backslashes, PSKs must be
  8-63 printable characters or 64 hex, and priorities are range-checked - the page
  never runs a shell and never writes a key it does not own.
- `/obd` - the Veepeak BLE adapter: agent service state, the configured
  `OBD_ADAPTER`, the controller address, the last log lines, a BLE scan
  (`bluetoothctl --timeout 8 scan le`), and per-device **Use** / **Pair**
  buttons. Use writes `OBD_ADAPTER` into `/etc/xpeng-obd.conf` and restarts
  `xpeng-obd`; Pair runs `bluetoothctl pair` + `trust` (ELM327 adapters often
  refuse pairing - bleak connects without it, so Use is usually enough).
  MAC addresses are validated before anything is written.
- `/mqtt` - the OBD agent's broker configuration: `MQTT_HOST` + `MQTT_ALT_HOST`
  (either may be comma-separated; the agent rotates through them), port, user,
  password (blank keeps the saved one), client id, topic/discovery prefixes,
  polling intervals, per-cell toggle and away-only mode. Saving rewrites only those
  keys in `/etc/xpeng-obd.conf` (mode 600, comments preserved) and restarts
  `xpeng-obd`. The page also probes the broker with the agent's credentials and
  shows the retained OBD/archiver availability.
- `/obd-stats` - SoC (BMS/VCU/preferred), SoH (BMS and from usable energy), pack
  voltage/current/power, cell min/max/delta/average, lowest/highest cell, module
  temperatures, pack temperatures, odometer, 12 V and capacity counters, plus a
  coloured grid of every reported cell voltage. Reads
  `/var/lib/xpeng/obd-stats.json`, written by the OBD agent after each cycle, so it
  works without MQTT. Stale/offline snapshots keep their last values and show why.
- `/services` - restart `xpeng-obd`, `xpeng-loop`, `xpeng-gadget`, `xpeng-settings`,
  `tailscaled`, `bluetooth`, `NetworkManager` or `wpa_supplicant@wlan0`, or reboot
  the host. Only the allow-listed unit names are accepted (no arbitrary command);
  restarts of this page and the reboot are scheduled with `systemd-run` so the
  HTTP reply is sent before the board goes away.
- `/perf` - performance: live load/memory/swap/temperature/uptime, the top five
  processes by CPU and by memory, and a rolling history the page keeps itself -
  one sample every 60 s, 1440 kept (24 h) in `/var/lib/xpeng/perf-history.json`,
  with min/avg/max and inline SVG sparklines for load, CPU %, memory % and
  temperature. No sysstat, no JavaScript, no external assets. Tune with
  `XPENG_PERF_INTERVAL`, `XPENG_PERF_MAX` and `XPENG_PERF_HISTORY`.
