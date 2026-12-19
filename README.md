# XpengUSB

> **Experimental XpengAA fork:** the aim is to run Android Auto (`aa-proxy-rs`) and
> the dashcam archiver on the same Radxa Cubie A5E. There is no working integration
> yet. Read [`doc/AAProxy.md`](doc/AAProxy.md) for the gadget constraint, options and
> first experiments. The car's known-good repository remains
> [stevelea/XpengUSB](https://github.com/stevelea/XpengUSB); its current `main` is
> available here as `xpengusb/main`.

An ARM board that presents itself to an **XPENG** as a USB drive, copies the car's
dashcam clips to a NAS, and keeps the car's drive clear — with the car's own dashcam
still working normally.

**Reference board: Radxa Cubie A5E** (Allwinner A527, 8× Cortex-A55, vendor Debian 11,
root on NVMe). It is the board in the car; [`doc/A5E.md`](doc/A5E.md) is its hardware
and bring-up record.

**Also works on:** Raspberry Pi Zero W/2W and Orange Pi Zero 2W — same archiver, same
clip layout. The Pi Zero W path is proven in a real car, but its **SD card proved
unreliable** under constant dashcam writes and cabin heat, which is why the car board
moved to the A5E and an NVMe boot disk.

**Fork of [TeslaUSB](https://github.com/marcone/teslausb)** (MIT, © 2018 cimryan). The USB
gadget, the archiving loop and the install machinery are TeslaUSB's; the XPENG clip layout,
the two-lane design and everything described below are this fork.

---

## Status: what has actually been run on hardware

Verified in real cars on **2026-11-08** (Pi Zero W) and from **2026-12-04** (Cubie A5E,
still the car board):

| | |
|---|---|
| The XPENG accepts the board as its dashcam drive | ✅ both boards |
| Records normal (`DVR_…`) and emergency (`EMER_…`) clips to it | ✅ |
| Does **not** reformat the drive; our folders survive | ✅ |
| Clips archive to the NAS over SMB, size-verified | ✅ |
| Verified from a **read-only loop mount while the car had the drive open** — no unmount | ✅ |
| Clips browsable in the dashcam viewer, emergency/normal labelled correctly | ✅ |
| Live view in Frigate (3 cameras) — optional | ✅ |
| Settings page on the board (port 8081) | ✅ nine pages on the A5E: status, **local clips**, settings, Wi-Fi, OBD, **OBD stats**, MQTT, services/restart, perf |
| Local clip viewer on the board (play/download from the drive image) | ✅ A5E `/clips`; HTTP Range playback, no transcode |
| OBD stats page (SoC, SoH, cell voltages, module temps) | ✅ A5E `/obd-stats` |
| MQTT broker config page + LAN/tailnet address failover | ✅ A5E `/mqtt` |
| Restart components / reboot host from the web UI | ✅ A5E `/services` |
| Delete-from-drive / retention logic | ✅ scheduled cleanup verified on A5E (50 unit assertions) |
| Unattended archiving | ✅ `xpeng-loop.service`, running continuously |
| Drive image larger than 64 GiB | ✅ 160 GiB on the A5E |
| Two volumes on one USB port (dashcam + music) | ✅ recorder uses LUN 0, head unit plays LUN 1 |
| OBD-II → MQTT bridge reading the car over BLE | ✅ ~300 entities, Home Assistant discovery |
| Off-site access (Tailscale) | ✅ SSH and the web UI over the tailnet |
| Wi-Fi returns to home by itself | ✅ `xpeng-wifi-home.timer` (A5E) |
| Performance page with history (top processes, load/memory/temp) | ✅ A5E |
| XGuard (parking guard) footage | ❌ never seen on a stick; may live in internal storage |

Details, measurements and the failures behind them: [`doc/XpengPort.md`](doc/XpengPort.md).

---

## What it does

```
car ──USB──▶ board (Cubie A5E) ──▶ XP_DCIM/ + XP_EMER_DCIM/ on the emulated drive
                                │
                                ├─ emergency lane ─▶ NAS (on any network)
                                └─ normal lane    ─▶ NAS (at home, on Wi-Fi)
                                        │
                                        └─ verify by size ─▶ delete from drive after N days
```

Two lanes, because the data is not the same kind:

- **Emergency** — small, rare, precious. Syncs on any network, including over Tailscale.
- **Normal** — large, continuous (≈7.8 GB/day at both views). Syncs at home only.

Nothing is ever deleted from the drive until a **size-verified** copy exists in the archive,
and only once it is older than a retention window. Deletion is a separate daily task
(`xpeng-drive-cleanup.timer`, default **04:00**, configurable on the settings page): it only
takes the drive when the car has been quiet for a window, stops the gadget, mounts the image
read-write, removes the index-verified clips past the window, then unmounts and restarts the
gadget.

## Clip layout

XPENG writes one of each per minute of driving:

```
XP_DCIM/DVR_<timestamp>_front.mp4            single front camera
XP_DCIM/DVR_<timestamp>_front_and_360.mp4    4-camera quad view
XP_EMER_DCIM/EMER_[E_…_E]<timestamp>_front.mp4     emergency (button or automatic)
```

Emergency clips are **never deleted by the car** — a card full of them stops recording. That
is the main reason this project exists.

## Hardware

| | **Cubie A5E — current** | Pi Zero W — legacy |
|---|---|---|
| SoC | Allwinner A527, 8× Cortex-A55, 2 GB | BCM2835, single core, 512 MB |
| OS | vendor Debian 11, kernel 5.15.147-aw2501, U-Boot in SPI | Raspberry Pi OS Bookworm Lite |
| Boot disk | **NVMe** (root on `nvme0n1p3`, 238 G) | SD card — **proved unreliable** |
| Drive images | 160 GiB cam + 32 GiB music, sparse files on NVMe | 64 GiB, `/piusb.bin` on SD |
| USB | Type-C OTG, `dr_mode=peripheral`, in the car's **end** USB-A port | micro-USB OTG, middle port |
| Wi-Fi | Wi-Fi 6, 2.4 + 5 GHz | 2.4 GHz only |
| Thermal | 69–95 °C under load, throttles to 408 MHz — see `doc/A5E.md` § Cooling | runs cool |

The Pi Zero W, Orange Pi Zero 2W and A5E all do the two-LUN gadget. The A5E is the one in
the car because it has NVMe (no SD wear), real 5 GHz Wi-Fi and enough CPU for the archiver
plus the OBD bridge plus Tailscale.

## Install

**Radxa Cubie A5E (current path).** The vendor image needs Radxa's bootloader in SPI and a
vendor kernel for OTG; the full sequence is in [`doc/A5E.md`](doc/A5E.md). Once the board
boots the vendor system from NVMe:

```bash
# on the board, as root, from a checkout (the reference image keeps one in /opt/xpeng-src)
bash setup/armbian/install-xpeng.sh   # drive image, gadget, units, loop service
```

It also calls `tools/xpeng-install-units.sh`, which writes the gadget/cam/tz/loop units and
the Wi-Fi switch timer.

**Raspberry Pi Zero W/2W (legacy, still supported).**

1. Flash Raspberry Pi OS Bookworm Lite, create the first-boot user and enable SSH.
2. Prepare the boot partition (hostname, Wi-Fi, gadget overlay, console):

   ```bash
   XPENG_PI_PASSWORD=… XPENG_WIFI_SSID=… XPENG_WIFI_PASSWORD=… \
     bash tools/xpeng-prepare-boot.sh /Volumes/bootfs
   ```
3. Boot the Pi, then install:

   ```bash
   REPO=stevelea BRANCH=main XPENG_MODE=true bash setup/pi/setup-teslausb
   ```
4. Prove the gadget before involving the car: `sudo bash tools/xpeng-gadget-test.sh`.

The Pi path works, but the **SD card did not survive** months of continuous dashcam
writes and cabin heat; treat it as a development/bench path, not a long-term car install.

## Settings

All optional; the defaults are inert. Full list in
[`doc/XpengPort.md`](doc/XpengPort.md); the ones that matter:

| Setting | Default | Meaning |
|---|---|---|
| `XPENG_MODE` | `false` | master switch; Tesla path untouched when off |
| `XPENG_EMERGENCY_SYNC` | `always` | `always` / `home` / `off` |
| `XPENG_NORMAL_SYNC` | `home` | `home` / `always` / `off` |
| `XPENG_DRIVE_RETENTION_DAYS` | `14` | days a clip stays **on the drive** after it is archived; `0` = delete immediately after verify |
| `XPENG_DELETE_AFTER_UPLOAD` | `1` | allow the scheduled cleanup to delete from the drive at all |
| `XPENG_CLEANUP_TIME` | `04:00` | daily drive-cleanup time, `HH:MM` local |
| `XPENG_CLEANUP_QUIET_SECONDS` | `300` | only take the drive if the car has been quiet this long |
| `XPENG_CLEANUP_WAIT_SECONDS` | `300` | at the scheduled time, wait this long for a quiet window before skipping |
| `XPENG_VIEWS` | `front front_and_360` | archive all views, or `front` only (half the volume) |
| `XPENG_RETENTION_DAYS` | `0` | keep the **NAS archive** for N days; `0` = forever |
| `XPENG_EXTRA_DIRS` | *(empty)* | extra clip folders treated as emergency (e.g. a future XGuard folder) |

**Wi-Fi.** On the A5E both networks are NetworkManager profiles: the home SSID at priority
100 and the car/phone hotspot at a lower priority. NetworkManager does **not** preempt a
live connection, so `xpeng-wifi-home.timer` re-checks every 2 minutes and switches back to
the home SSID when it is visible — without it the board would sit on the hotspot at home and
the normal lane would never sync.

On the Pi path, Wi-Fi is baked into the card instead:

```bash
XPENG_WIFI_SSID="my-home-wifi" XPENG_WIFI_PASSWORD="…" \
XPENG_WIFI_ALT_SSID="car-hotspot" XPENG_WIFI_ALT_PASSWORD="…" \
  bash tools/xpeng-prepare-boot.sh /Volumes/bootfs
```

Deletion is gated twice: the clip must be in the archive index (written only after a
size-verified copy), **and** older than the window. A clip that never copied cannot be
deleted by any setting.

## Optional: Frigate live view

If you run [Frigate](https://frigate.video), the newest archived clips can appear as
cameras — no detection, no recording, no extra disk. Three streams (`xpeng_360`,
`xpeng_front`, `xpeng_emergency`) are fed by a small player that remuxes the newest clips
into MPEG-TS for go2rtc. Clips are HEVC, so browsers need an H.264 transcode; VAAPI keeps
that at ~3 % of a core, software encoding costs ~43 %. See
[`doc/XpengPort.md`](doc/XpengPort.md) §7.8.

**Entirely optional** — nothing in the archiver depends on it.

## Optional: settings page and viewers

- `tools/xpeng-settings/` — a dependency-free web UI on port 8081 (stdlib Python, Basic
  auth). Pages: Status, **Clips** (the lite local dashcam viewer), Settings, Wi-Fi, OBD
  adapter, **OBD stats**, **MQTT** config, **Services** (restart units / reboot host) and
  Perf. See [`tools/xpeng-settings/README.md`](tools/xpeng-settings/README.md).
- **Local clips viewer** (`/clips`): browses the clips on the board's own drive image
  (`/mnt/cam`), grouped by recording minute and day, with front/360 links, play and
  download. It serves the MP4 as-is with HTTP Range support; there is no thumbnailing,
  map, trip detection or transcoding (the board has no ffmpeg). Clips are HEVC, so playback
  needs a browser with HEVC decode (Safari, or Safari on macOS); otherwise download the
  clip. This is deliberately small — the full viewer with trips, maps, thumbnails, speed
  and LCC analysis lives separately and points at the NAS archive.
- `tools/obd-mqtt/` — the OBD-II → MQTT bridge. `MQTT_HOST`/`MQTT_ALT_HOST` accept
  comma-separated broker addresses; the agent fails over between them (e.g. tailnet
  address away, LAN address at home), reconnects without exiting, and writes the latest
  decoded values to `OBD_STATS_FILE` for the `/obd-stats` page.
- A full archive web viewer is still *not* included on the board. Any viewer that indexes
  `XP_DCIM` and `XP_EMER_DCIM` works; the reference deployment points an existing XPENG
  viewer at the NAS archive.

## Differences from TeslaUSB

| | TeslaUSB | this fork |
|---|---|---|
| Clip layout | `TeslaCam/` | `XP_DCIM/`, `XP_EMER_DCIM/` |
| Lanes | one archive run | emergency and normal, separate policies and cadences |
| Deletion | after upload | scheduled daily cleanup, only verified clips past the retention window, only while the car is quiet |
| Retention | snapshots/reflinks | none — dropped deliberately |
| Web UI | `teslausb-www` (Tesla events) | optional settings page + lite local clip viewer |

With `XPENG_MODE` unset the Tesla code path is unchanged.

## Documentation

- [`doc/A5E.md`](doc/A5E.md) — **the current board**: vendor-kernel requirement, SPI boot
  chain, dual-LUN drive layout, bullseye/Python 3.9 notes, cooling, Wi-Fi return.
- [`doc/XpengPort.md`](doc/XpengPort.md) — the design record: measured clip layout, the
  Tailscale subnet-route trap, FAT/wall-clock handling, Frigate integration, retention.
- [`doc/P0-gadget-bringup.md`](doc/P0-gadget-bringup.md) — the Pi bring-up checklist and
  results, including the `dr_mode=host` trap.
- [`doc/`](doc) — upstream TeslaUSB documentation, still valid for the install machinery.
- [`AGENTS.md`](AGENTS.md) — project map (layout, commands, gotchas).

## Roadmap

1. **Thermals on the A5E** — it runs 69–95 °C and throttles to 408 MHz most of the time;
   a heatsink/vented case is the next physical change (`doc/A5E.md` § Cooling).
2. Confirm the Wi-Fi switch in both directions over a few more drives (home → hotspot on
   departure currently relies on NetworkManager noticing the home SSID is gone).
3. **GPS/LTE (planned, not built)** — the M.2 slot is used by the NVMe and M.2/USB 3.0 are
   mutually exclusive on this board, so this will be USB-based; the car port's power budget,
   antenna routing and the "home" network gate all need work first.
4. Decide the deletion trigger: an idle window with the drive attached, or a "car is home,
   drain it" action.
5. Test whether XGuard footage ever reaches the stick.

## Credit and license

This is a fork of **[TeslaUSB](https://github.com/marcone/teslausb)** — without it, none of the
hard parts (the USB gadget, the install system, the archive backends) would exist. Upstream
documentation is kept under `doc/`.

**MIT License**, © 2018 cimryan — see [LICENSE](LICENSE). Modifications for XPENG
© 2026 the contributors to this fork.
