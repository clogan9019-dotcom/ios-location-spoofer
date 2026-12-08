# LocationSpoofer

Makes CoreLocation report a position you choose, on your own iPhone, without a
jailbreak and without a Mac attached every time.

Two layers, and they do different jobs:

| Layer | What it is for | Needs |
|---|---|---|
| Darksword kernel exploit | Leaves the app sandbox, which is what lets the app reach `lockdownd` at all | Supported iOS build (below) |
| `com.apple.dt.simulatelocation` | The actual spoof: locationd is fed a simulated fix, and every app that asks CoreLocation gets it | A Developer Disk Image mounted once from Xcode |

> **Read this before anything else.** The spoof does **not** come from writing a
> preference or patching memory. CoreLocation gets its fixes from `locationd`,
> and `locationd` only serves a simulated one when its own simulation service has
> been driven. That service is exposed to local clients as the lockdownd service
> `com.apple.dt.simulatelocation` — the same one Xcode, `idevicesetlocation` and
> go-ios use. A packet tunnel cannot do this: `locationd` does not read IP
> traffic to produce a fix.

## What changed and why

Earlier revisions of this app tried three other things. All three were removed,
because none of them can change a `CLLocation`:

* **Writing `SimulatedLatitude` / `SimulationEnabled` into
  `/private/var/mobile/Library/Preferences/com.apple.locationd.plist`.** No such
  preferences exist. `locationd` never reads them, and overwriting that file
  destroys the device's real location settings.
* **Scanning `locationd`'s memory for coordinate-shaped `double` pairs and
  overwriting them.** The live fix is not stored as a bare `(lat, lon)` pair, the
  filter matched unrelated small doubles across the whole address space, and the
  next provider update replaced anything that was hit.
* **SIGKILLing `locationd` to force a reload.** This discarded whatever had been
  patched, and degraded real location tracking for every other app on the device.

If you are coming from an older build, that is why "Spoof" appeared to work in
the log and nothing changed on the map. The app now says plainly when it is not
spoofing, and why.

## Preconditions

Both must hold. The app checks them and tells you which one is missing.

1. **Developer Mode is on.** Settings ▸ Privacy & Security ▸ Developer Mode.
2. **A Developer Disk Image is mounted.** On iOS 17 and later only a
   device-personalised image works, so it must be mounted once by Xcode over USB:

   1. Connect the iPhone to a Mac and open Xcode.
   2. Window ▸ Devices and Simulators, select the iPhone.
   3. Wait for "Preparing device for development" to finish.
   4. Keep the cable in, open this app, and press the Spoof toggle.

   The image stays mounted until the iPhone restarts. After that first time you
   can spoof with no Mac connected.

## Install

Two build configurations, two artefacts. Pick by how you can sign.

### Sideload — stock device, any Apple ID

Requests no private entitlements, so an ordinary free or paid Apple ID profile
can sign it. This is the configuration you want.

* Artifact: `LocationSpoofer-sideload.ipa` (unsigned) from CI, or build the
  `Sideload` scheme yourself.
* Install with Sideloadly, AltStore, or Xcode-on-device.
* The app escapes its own sandbox with the exploit; it does not need
  `platform-application` or `no-sandbox` to be granted at launch.

### TrollStore — private entitlements

Keeps `platform-application`, `no-sandbox`, `persona-mgmt`, `proc_info-allow`
and the TCC/storage exemptions. Those can never come from a provisioning
profile, which is why this build only loads under TrollStore (or a jailbreak).

* Artifact: `LocationSpoofer-trollstore.ipa` from CI (ad-hoc + `ldid -S` with the
  private entitlements).
* Scheme: `TrollStore`, configuration: `TrollStore`.

Nothing about the spoof itself differs between the two. The TrollStore build just
starts from a less restricted process.

## Build from source

```bash
git clone https://github.com/clogan9019-dotcom/ios-location-spoofer.git
cd ios-location-spoofer
open LocationSpoofer.xcodeproj
```

* Shared schemes: **Sideload** (uses the `Release` configuration) and
  **TrollStore** (uses the `TrollStore` configuration).
* For the Sideload scheme: set your Team under Signing & Capabilities. If
  `codesign` complains that `com.apple.developer.kernel.*` is not permitted,
  delete those two keys from
  `LocationSpoofer/LocationSpoofer-Sideload.entitlements` — the app still builds,
  but the A18+ exploit path allocates several GB of wired memory and may be
  killed without them.
* `LocationSpoofer/Secrets.swift` is git-ignored and required by the build. Copy
  `Secrets.swift.example` to `Secrets.swift` and leave the token empty to disable
  log upload.
* Build for a connected device, not the Simulator. Simulator has no kernel to
  exploit.

## Using it

1. **Exploit** tab → *Run Exploit*. Wait for "Kernel ready".
2. **Tools** tab → tap the map to pick a location.
3. Flip the **Spoof** toggle.
4. The card shows either `Spoofing <lat>, <lon>` with `Channel:
   com.apple.dt.simulatelocation`, or an orange **Not spoofing** card with the
   exact precondition that failed and what to do about it.

Flip the toggle off to stop; the app sends the stop command and closes the
session, so location returns to real GPS.

Note that the app's own blue dot on the map is CoreLocation, so it shows the
spoofed position once spoofing works — and your real position when it does not.

## Firmware and chip support

The kernel exploit carries offset tables for **iOS 17.0 – 26.0.x** on arm64.
Outside that range the app refuses to start the exploit and says so on the
Exploit tab; it does not exit silently.

`t1sz_boot` is derived at exploit time from the device's observed
virtual-address width, falling back to `0x11` on A14 and newer. The Settings tab
exists only for the case where auto-detection is wrong: A12/A13 boards sometimes
need `0x19`. **Do not set an override unless the log shows auto-detection
failing** — a wrong value mis-signs kernel pointers.

`iPhone17,x` (A18, iPhone 16 family) and `iPhone18,x` (A19, iPhone 17 family) both
take the A18+ wired-page primitive path.

## The self-sufficient route (not finished)

`LocationSpoofer/RemoteServices/` is the scaffold for avoiding the Xcode step
entirely, by driving the device's own `remotepairingd` →
`com.apple.instruments.dtservicehub` → `DVTLocationSimulationService` the way
LocSim and StikDebug do.

It is **not a working feature**. The transport, framing, discovery and status
reporting are built and compiled; the RPPairing handshake, the RemoteXPC
handshake, the DTX codec, the service invocation and the packet tunnel's userland
TCP stack are not. Nothing calls it from the UI. See
[`LocationSpoofer/RemoteServices/README.md`](LocationSpoofer/RemoteServices/README.md)
for exactly what is missing and in what order it has to be built.

## Logs

Every session appends to:

| Path | Access |
|---|---|
| `Documents/SpooferLogs/logs.txt` | Files app ▸ On My iPhone ▸ LocationSpoofer |
| `/private/var/mobile/Documents/LocationSpooferLogs/logs.txt` | jailbroken file managers, AFC |

The header of each session records the device model, iOS version and kernel
build. Settings ▸ *Send Logs to GitHub* uploads the current file to
`device-logs/logs.txt` in this repository (needs `Secrets.swift`).

Log lines worth grepping: `[simloc]` for the simulation channel, `[rsd]` for the
unfinished remote-services route, `sbx_escape` for the sandbox escape, and
`UNSUPPORTED` when the firmware is outside the offset range.

The committed `device-logs/logs.txt` is from an **older build** that still used
the removed plist/memory path; ignore its conclusions about why the spoof failed.

## Verification status

The source changes in this branch were reviewed by reading them. They were **not
compiled**: this work was done on Linux with no Xcode and no iOS SDK. The Xcode
project file was checked for structural validity (balanced objects, no duplicate
object ids, no dangling file references) and the plists and schemes were parsed,
but "it builds" is unverified until CI or a Mac runs it.

## Disclaimer

For personal research on your own device. Spoofing location in apps that
prohibit it may violate their terms of service. The kernel exploit is
firmware-specific; running it on an unsupported build can panic the device.
