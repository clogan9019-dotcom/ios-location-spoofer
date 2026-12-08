# RemoteServices — the self-sufficient route

This module is the attempt to remove the "plug into a Mac once" step. It is the
only other way to reach locationd's simulation service on a stock device, and it
is **scaffolding, not a working feature**. This page exists so nobody has to
guess how far it got.

## Why this route exists

Location simulation needs `locationd`'s own simulation service. There are
exactly two ways to drive it:

1. **Lockdownd + Developer Disk Image** — `com.apple.dt.simulatelocation`, which
   is what `SimulateLocationManager` already speaks. Works today, but the image
   has to be mounted once by Xcode on iOS 17+ because it is personalised per
   device.
2. **Developer services over RemoteXPC** — the device's own `remotepairingd`
   exposes `com.apple.instruments.dtservicehub`, which hosts
   `DVTLocationSimulationService`. No Mac, no DDI. This is what LocSim and
   StikDebug do, and it needs a pairing record plus a local tunnel.

This module is (2).

## Shape of the connection

```
 LocationSpoofer app
        │  RSDLocationClient
        ▼
   RSDConnection  ── 4-byte BE length + payload ──▶  remotepairingd
        │                                            │
        │                        RPPairing handshake │
        │                        RemoteXPC upgrade   ▼
        │                              com.apple.instruments.dtservicehub
        │                                            │
        │                                   DTX  ────┤
        │                                            ▼
        └────────────────────────────────  DVTLocationSimulationService
```

The TCP leg to `10.7.0.1` is provided by the packet tunnel in
`LocalDevTunnel/`, which is a separate app-extension target.

## What is implemented

| Piece | File | State |
|---|---|---|
| Framed transport, Unix + TCP, poll-based deadlines, 16 MiB frame ceiling | `RSDConnection.m` | **Done.** Ordinary POSIX sockets and a length prefix. Compiles into the app target. |
| Plist control messages over that framing | `RSDConnection.m` | **Done.** `sendMessage:` / `receiveMessageWithTimeout:error:`. |
| Endpoint and pairing-record discovery | `RSDLocationClient.m` | **Done.** Probes the known `remotepairingd` paths and lockdown record directories, logs what it finds, reports a precise status. |
| Honest status contract | `RSDLocationClient.m` | **Done.** Never returns a "ready" state, because setting a location does not work. |
| Tunnel configuration (`10.7.0.1`, single-host route, MTU) | `LocalDevTunnel/TunnelProvider.m` | **Done, but not in any target.** |
| Extension entitlements and `NSExtension` plist | `LocalDevTunnel/` | **Done, but the target does not exist yet.** |

`RSDLocationClient` is compiled into the app and is inert. Nothing calls it from
the UI, so it cannot report anything misleading; it exists so the next person
starts from a real transport instead of a blank file.

## What is not implemented, in the order it would have to be built

1. **RPPairing handshake.** SRP-6a key exchange, then AES-GCM over the framed
   channel. The pairing record supplies the identifier and the private key. This
   is the largest single piece and it must be byte-exact or nothing after it
   works.
2. **The RemoteXPC handshake** (`MessageType: Handshake`,
   `SupportedConnectionTypes`, then the TLS upgrade). The framing for it already
   exists here; the message exchange does not.
3. **Launching `com.apple.instruments.dtservicehub`** through the
   service-discovery messages, and reading back the port/stream it opens.
4. **A DTX codec.** DTX has a fixed-size header with magic, message type, flags,
   identifier, conversation index, channel code and payload/aux counts, followed
   by auxiliary plists and the payload. The exact field order has to be taken
   from a captured session rather than written from memory. This module
   deliberately does not guess: a wrong header here produces a stream that looks
   plausible and never works, which is worse than an honest gap.
5. **`DVTLocationSimulationService` invocation** — the selector and argument
   encoding for setting and clearing a location.
6. **A userland TCP stack** for the packet tunnel, so a `connect()` to
   `10.7.0.1:<port>` from the app becomes a byte stream to `remotepairingd`.
   `TunnelProvider.m` currently fails the tunnel with an explicit error instead
   of blackholing packets.

## Wiring the extension target

Not done here, on purpose: it cannot be verified without Xcode, and a
half-wired target breaks the whole build rather than one feature.

1. File ▸ New ▸ Target ▸ Network Extension, type *Packet Tunnel*.
   Product name `LocalDevTunnel`, bundle id
   `com.personal.locationspoofer.LocalDevTunnel`.
2. Delete Xcode's generated provider sources and add `TunnelProvider.h/.m` from
   this folder instead.
3. Set the target's Info.plist to `LocalDevTunnel-Info.plist` and its
   entitlements to `LocalDevTunnel.entitlements`.
4. Add the App Group `group.com.personal.locationspoofer` to **both** the app and
   the extension target.
5. Add the extension to the app's *Embed App Extensions* / *Embed Foundation
   Extensions* phase.
6. In the app, start it with
   `NETunnelProviderManager` + `NETunnelProviderProtocol`
   (`providerBundleIdentifier` set to the extension's bundle id, `serverAddress`
   `10.7.0.1`).

Signing notes:

* `com.apple.developer.networking.networkextension` is **not** available to a
  free Apple ID. This route needs a paid account (development provisioning) or
  TrollStore.
* The extension must not request `platform-application` or `no-sandbox`; a
  NetworkExtension is a normal sandboxed process. Do not copy the app's
  TrollStore entitlements into it.
* Keep the extension's deployment target identical to the app's.

## Testing it, once built

1. `xcrun devicectl list devices` on a Mac to confirm the device is visible and
   its developer mode is on; that is also where a pairing record comes from.
2. Install the app and extension, start the tunnel, then call
   `+[RSDLocationClient statusWithExplanation:]` and read the log: it prints
   every endpoint it probed and whether the transport connected.
3. `RSDStatusEndpointReached` means the RSD socket is reachable and the remaining
   work is the protocol layers above it. `RSDStatusNoEndpoint` means the socket
   paths in `RSDLocationClient.m` do not match this iOS build — that list is the
   first thing to correct, and the log will say which paths existed.
