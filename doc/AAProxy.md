# Android Auto integration — aa-proxy-rs on the A5E

Status: **design / feasibility, nothing implemented yet** (2026-12-19).

Goal: run the XPENG dashcam archiver and [aa-proxy-rs](https://github.com/aa-proxy/aa-proxy-rs)
on the same Radxa Cubie A5E. The archiver must keep presenting the drive to the car,
while the board also acts as a wireless Android Auto bridge to the head unit.

This file records what was verified before any code was written. It is deliberately
separate from the XpengUSB hardware record (`doc/A5E.md`), which stays valid.

## The hard constraint: one UDC

The A5E has exactly one USB device controller:

```
$ ls /sys/class/udc
4100000.udc-controller
$ cat /sys/class/udc/4100000.udc-controller/state
configured
```

The vendor kernel (5.15.147-20-aw2501) has the pieces FunctionFS needs:

```
CONFIG_USB_GADGET=y
CONFIG_USB_LIBCOMPOSITE=m
CONFIG_USB_CONFIGFS=m
CONFIG_USB_CONFIGFS_MASS_STORAGE=y
CONFIG_USB_CONFIGFS_F_FS=y
CONFIG_USB_F_FS=m
```

So the A5E can host FunctionFS, but it cannot bind two independent gadgets at once.
Whatever presents the car with a drive and whatever talks Android Auto has to share
that one UDC, either as one composite gadget or by taking turns.

The USB 3.0 Type-A host port is multiplexed with the M.2 slot. This board boots from
the NVMe in that slot, so there is no spare USB host port for a second Wi-Fi radio.
The two GbE ports are not connected in the car. The onboard AIC8800 Wi-Fi/BT radio is
therefore shared by XpengUSB and aa-proxy-rs as well; see [Wi-Fi and Bluetooth](#wifi-and-bluetooth).

The car has both a USB-A and a USB-C data port in the centre console (`doc/XpengPort.md`
§13). Only one of them can be driven by the A5E's single OTG port. The other port does
not give the board a second gadget controller.

## What XPENGUSB currently owns

`run/enable_gadget.sh` creates one configfs gadget named `teslausb` with one
`mass_storage.0` function:

- LUN 0 = `/backingfiles/cam_disk.bin` (the dashcam drive; the car records here)
- LUN 1 = `/backingfiles/music_disk.bin` (optional)
- `xpeng-gadget.service` binds it to `4100000.udc-controller` at boot
- `xpeng-cam.service` loop-mounts the cam image read-only at `/mnt/cam` while it is
  also being written by the car through the gadget. This is the normal XpengUSB
  design and the archiver depends on it.

The archiver's two lanes read `/mnt/cam`; they never write the drive. Deletion is a
separate scheduled job that stops the gadget before mounting read-write.

## What aa-proxy-rs currently owns

Inspected at upstream `main` commit `403770ae` (2026-12-19). The relevant code is
[`src/usb_functionfs.rs`](https://github.com/aa-proxy/aa-proxy-rs/blob/main/src/usb_functionfs.rs).

- It owns the whole UDC. At the top of every connection-loop iteration it calls
  `usb.init()`, which tears down its active gadget and calls
  `usb_gadget::remove_all()`. This would delete the `teslausb` gadget.
- After the Bluetooth/Wi-Fi handshake it builds the gadget:
  - optional legacy **MTP stage** (`18d1:4ee1` by default), implemented by its own
    FunctionFS MTP responder, waiting for the head unit's `ACCESSORY_START`
    control request;
  - then the **AOA accessory stage** (`18d1:2d00`), FunctionFS custom function with
    the two bulk endpoints used for Android Auto.
- A mass-storage LUN can be added to the **accessory stage only**, via the config
  option `usb_stick` ([commit `e96fd0c2`](https://github.com/aa-proxy/aa-proxy-rs/commit/e96fd0c2)).
  There is no mass-storage LUN in the MTP stage.
- The gadget is torn down/rebuilt between sessions. There is no mode that attaches to
  an already-created gadget or opens an existing FunctionFS function.
- It refuses `usb_stick` when the path is a mount source, to avoid two writers. A
  loop-mounted image is not fully traced back by that check, but relying on the gap
  is not a design.
- The default Cargo features include `io-uring`; the real USB-gadget path refuses to
  run with that feature. The project's Buildroot builds use
  `--no-default-features --features wasm-scripting,openssl-backend` (without
  `wasm-scripting` on armv6). The A5E build should do the same, at least while testing.

It does not support the A5E/A527 yet (not in the supported-hardware list), but the
radio is an AIC8800, which is the chipset the project's docs prefer. That is
promising, not proof.

The A5E has `hci0` on UART and `wlan0` via `aic8800_fdrv`; Bluetooth and Wi-Fi are
both present and usable, but they are currently managed by the vendor image
(NetworkManager profiles `thehome24` and `car-xpeng`, plus the OBD BLE bridge).

## Wi-Fi and Bluetooth

aa-proxy-rs normally brings up an AP on the Wi-Fi interface (`hostapd`, default SSID
`aa-proxy`, address `10.0.0.1`) and uses Bluetooth for the phone handshake. XpengUSB
currently uses the same `wlan0` as a station for the home network / phone hotspot,
and the same AIC8800 Bluetooth for the OBD BLE bridge.

Consequences:

- During an Android Auto session the board normally has no upstream internet unless
  the radio supports AP+STA concurrency. Tests are needed. The archiver's normal lane
  is home-only anyway, and the emergency lane could run after the AA session ends;
  whether that delay is acceptable is a product decision.
- If AP+STA works on AIC8800, a virtual STA interface can keep the archive path alive
  while the AP serves the phone. If it does not, XpengUSB's network-state logic must
  learn about the AP/STA switch and not mistake the AA AP for the home network.
- `xpeng-network-state.sh` keys `home` off the Wi-Fi SSID. It will need to pick the
  right interface/SSID if there are two, and Tailscale must survive the change.
- Bluetooth coexistence (AA handshake + OBD BLE) is untested on this board. OBD is
  currently an always-on BLE connection.

## Options

### A. One gadget, mass storage always present (preferred long term)

One gadget manager owns the UDC and creates a composite gadget:

- `mass_storage.0` with the cam (and music) LUNs
- `ffs.aa` for the AOA accessory function (or whatever FunctionFS name the manager
  and aa-proxy-rs agree on)

aa-proxy-rs is changed to open that existing FunctionFS function and to stop calling
`usb_gadget::remove_all()` / building the gadget itself. The manager keeps the
storage function in every configuration and stage.

Open issue: the AOA handshake. If the car accepts an accessory function that is
present from boot, this works with a fixed gadget identity. If it needs the
MTP → `ACCESSORY_START` → re-enumerate sequence, the manager has to switch
configurations/identities while preserving the mass-storage function. The gadget
may briefly disappear from the car's point of view during that switch; whether the
recorder tolerates it is a car test, not a guess.

### B. Take turns, with mass storage in the AA gadget (smaller first prototype)

Keep `xpeng-gadget` for normal operation. When AA is wanted, stop it and let
aa-proxy-rs own the UDC with `usb_stick=/backingfiles/cam_disk.bin`; restore
`xpeng-gadget` when the session ends. Current upstream gaps:

- mass storage is only in the accessory stage, not the MTP stage;
- the gadget is removed while waiting for a phone, so the drive disappears between
  sessions;
- the serialised gadget rebuild takes the drive away from the car (recording stops
  until it is back).

This is useful only as a bench experiment to learn whether the car records while a
composite accessory + mass-storage gadget is active. It is not the final design
unless the car turns out to be happy with gaps.

### C. Second UDC or second board

No second UDC on the A5E. A second board would give one gadget per car port but is
not "both on the same A5E". Not preferred.

## First experiments (in this order)

1. **Build aa-proxy-rs for the A5E** with the USB-gadget features
   (`--no-default-features --features openssl-backend` at minimum) and boot it with
   no gadget change, to establish that the binary, FunctionFS, Bluetooth and Wi-Fi
   work on this vendor kernel. Use a bench host/DHU or a phone. Keep the car's
   working gadget intact.
2. **Car AOA compatibility:** does the XPENG head unit start Android Auto from the
   accessory stage directly, or does it need the MTP stage and `ACCESSORY_START`?
   aa-proxy-rs' logs show this (`Initializing USB Manager (FunctionFS)`, AOA
   requests, `ACCESSORY_START`).
3. **Composite gadget check:** put a mass-storage LUN and the AA FunctionFS function
   in one gadget; confirm the car sees the drive and the head unit sees Android Auto.
   Measure whether the recorder keeps writing during the session.
4. **Archiver compatibility:** confirm `/mnt/cam` still sees the cam image while the
   composite gadget writes to it, and that the archiver's read-only loop mount is
   safe with the AA-owned gadget. Decide whether `usb_stick`/the new manager needs an
   explicit "read-only local mount is allowed" policy.
5. **Wi-Fi/BT concurrency:** AP + STA on AIC8800, home-archive path while AA runs,
   OBD BLE alongside the AA Bluetooth handshake.

Each experiment should be reversible from the board's existing working services.
The car has never seen an AOA gadget; do the first AA tests with the car parked and
confirm the drive returns before driving.

## Implementation sketch (not yet written)

Likely changes, whichever option wins:

- a gadget manager (`run/enable_gadget.sh` or a new `run/xpeng-gadget-aa.sh`) that
  can add/remove a FunctionFS function without dropping the mass-storage LUNs;
- a small policy/arbiter for `xpeng-gadget` vs aa-proxy-rs, so only one process
  touches `usb_gadget` at a time;
- aa-proxy-rs patches (probably a fork) for an external FunctionFS mode and/or a
  persistent composite gadget, plus the mass-storage LUN in the MTP stage if that
  stage is required;
- config and service units for aa-proxy-rs, with an explicit disable switch so the
  car can always fall back to the plain dashcam gadget;
- `xpeng-network-state.sh` and the lane gates taught about the AA AP / extra STA
  interface if a second interface is used.

Until then, keep `XpengUSB` as the car's known-good repository. This repository is
the integration fork: `main` carries the integration notes and code, and the
XpengUSB baseline is available here as `xpengusb/main`.

## Sources

- aa-proxy-rs: <https://github.com/aa-proxy/aa-proxy-rs>
  - gadget lifecycle: `src/usb_functionfs.rs`
  - config (`usb_stick`, `legacy`, `udc`, waits): `src/config.rs`
  - build features and the io-uring limitation: `Cargo.toml`, `src/usb_functionfs.rs`
  - supported hardware: <https://aa-proxy.github.io/docs/supported-hardware>
- aa-proxy Buildroot flags: <https://github.com/aa-proxy/buildroot>
- XpengUSB board notes: `doc/A5E.md`, `doc/XpengPort.md`
- AOA protocol: <https://source.android.com/docs/core/interaction/accessories/aoa>
