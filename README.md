# MideaKit

[![build](https://github.com/hafacc/MideaKit/actions/workflows/build.yml/badge.svg)](https://github.com/hafacc/MideaKit/actions/workflows/build.yml)
[![docs](https://img.shields.io/badge/docs-DocC-informational.svg)](https://hafa.cc/MideaKit/)

Native Swift library for local control of Midea (and rebranded) WiFi air
conditioners over the LAN — no cloud after a one-time key fetch.
This is a Swift port of [msmart-ng](https://github.com/mill1000/midea-msmart).

Works on macOS 26 and iOS 26 or later. Pure Swift (Network, CryptoKit,
CommonCrypto) with no third-party dependencies.

Calls are `async`, and calls on one client are serialized in the order they're
made, so overlapping calls from different tasks are safe.

## Features

- **Discovery** of devices on the LAN (UDP broadcast, plus probes to given addresses for modules that ignore broadcasts).
- **Cloud key fetch** (Midea's SmartHome cloud, the MSmartHome app's backend) to
  obtain a device's token/key once, with the account the device is registered to.
- **Setup**: discover → fetch key → verify → credentials.
- **Local control**: power, mode, temperature, fan, eco/turbo/swing, display
  toggle; reads full state. Persistent connection with cheap polling.

## Install (Swift Package Manager)

```swift
.package(url: "https://github.com/hafacc/MideaKit", from: "0.3.0")
```

## Usage

```swift
import MideaKit

// One-time setup (touches the cloud once). Sign in with the MSmartHome account
// the AC is registered to; the cloud only hands out keys for that account's devices.
let credentials = try await Setup.run(account: "you@example.com", password: "pw").first!

// All local from here — store the credentials (Keychain) and reuse:
let client = MideaClient(credentials: credentials)
let state = try await client.refresh()
print(state.targetTemperature, state.mode)  // e.g. 22.0 cool

_ = try await client.apply { set in
    set.powerOn = true
    set.targetTemperature = 22
    set.mode = .cool
}
```

This form of `apply` reads the AC's state, changes the fields you set and sends it all
back. The AC can keep reporting its old state for a while after a change, so a second
`apply` soon after can undo the first. Put changes made close together in one `apply`.

For one-off work, `withSession` builds a client, runs your closure, and
disconnects afterwards — even if it throws:

```swift
let state = try await MideaClient.withSession(credentials: credentials) { client in
    try await client.apply { $0.targetTemperature = 20 }
}
```

The timeouts, in seconds, can be changed. By default, opening a connection waits up
to 6 seconds, and each read from the AC, including its handshake reply, up to 8. One
call can take several of these waits.

```swift
let client = MideaClient(
    credentials: credentials, connectTimeout: 3, readTimeout: 5)
```

An AC may take about a second to free a connection, so a new one waits until
`reconnectDelay` has passed since this process last closed one to the same AC. The
default of 1 second isn't measured: raise it for an AC that takes longer, or set it to 0
to never wait. `Setup.run` and `Setup.credentials` take it too.

Setup throws `CloudError.loginRejected` when the cloud rejects the email or
password, and `SetupError.notInAccount` when the AC isn't registered to that
account, so an app can tell the two apart. When no device can be set up, the
error lists each device with the reason it failed. Version-2 devices need no
cloud key, so a home with only those can call `Setup.run()` with no account.
To set up devices that ignore broadcasts, discover them with `unicastTargets`
and pass them in as `devices`.

### Manual setup

`Setup.run` is the high-level path. The same steps are exposed individually if you
want to drive setup yourself — discover, fetch the key from the cloud, then connect:

```swift
let cloud = SmartHomeCloud(account: "you@example.com", password: "pw")
let session = try await cloud.login()

let device = try await Discovery.discover().first!   // a DiscoveredDevice on the LAN

// Fetches the device's key and returns the pair the device accepts; throws
// CloudError.notDeviceOwner for a device that isn't registered to this account.
let credentials = try await Setup.credentials(for: device, session: session)
print(try await MideaClient(credentials: credentials).refresh().targetTemperature)
```

## iOS

Discovery sends UDP broadcasts, which on iOS require the **Local Network** privacy
permission: add an `NSLocalNetworkUsageDescription` string to your `Info.plist`,
and the first discovery triggers the system prompt. Sending to broadcast addresses
may also require the
[multicast networking entitlement](https://developer.apple.com/documentation/bundleresources/entitlements/com_apple_developer_networking_multicast).
Local control of an already-known device (via stored `DeviceCredentials`) is a
normal TCP connection and needs neither.

## Design notes

### Post-authentication warm-up

A freshly authenticated version-3 device drops or ignores queries sent in the
first moment after the handshake. After a brief (~200 ms) floor, `MideaClient`
sends one throwaway `getState` probe and proceeds the instant its reply lands.
The reply is read with the normal timeout and fully consumed, so a slow unit's
late answer can't linger in the buffer and desync every later request from its
response. `getState` is idempotent, so the probe is harmless; if the device
never answers, the read times out and the first real call surfaces the failure.
Version-2 devices have no handshake, so they skip the warm-up entirely.

### Concurrency

`MideaClient` is an actor, so it is safe to hold anywhere — a `@MainActor` view
model included — and its work runs on its own executor rather than the caller's.
It still owns one stateful connection, so calls on a client are serialized in
the order they're made: overlapping calls from a polling timer, a UI action, and
anywhere else are safe, and a call queued behind a slow one waits its turn, its
own timeout starting only when it runs. The cloud client, by contrast, is
stateless after `login()` and fully `Sendable`, so `Setup` provisions all
discovered devices concurrently.

### Retries

The AC accepts one connection at a time and may take about a second to free it after it
closes. A connection opened too soon can be refused, dropped during the handshake,
or go unanswered until it times out. So MideaKit leaves `reconnectDelay`, 1 second by
default, between its own connections to one AC, whichever client in the process opened
them. It can't see connections from other processes, such as a widget's, or other
devices.

When an open connection drops, `MideaClient` reconnects and sends again, once. A
resent `apply` carries the state already worked out, so a relative change isn't
applied twice. `toggleDisplay` is never sent twice; it reconnects only if the
connection is found closed before the toggle is sent.

When opening a connection fails, including that reconnect, MideaKit throws at once
and leaves trying again to your app, which knows how long it can wait. The delay above
doesn't replace that wait, since a refused connection doesn't start it. Wait 1 second and
try again, then 2 seconds. Don't try faster: quick attempts may keep the AC busy.

```swift
import MideaKit
import Network

func refreshWithRetries(_ client: MideaClient) async throws -> ACState {
    for seconds in [1, 2] {
        do {
            return try await client.refresh()
        } catch let error
            where error is NWError || error is TimeoutError
            || error as? ProtocolError == .connectionClosed
        {
            try await Task.sleep(for: .seconds(seconds))
        }
    }
    return try await client.refresh()
}
```

- Try again only after those errors. A rejected handshake (`HandshakeError.rejected`)
  or an invalid change (`SetStateError`) fails the same way every time.
- A call that throws may still have taken effect. Repeating an `apply` of absolute values
  is safe. Before repeating a relative one or `toggleDisplay`, wait and check with
  `refresh()`, since the first reading may be old.
- An app with little time in total should lower `connectTimeout` and `readTimeout`, to
  leave room for another try.
- If it still fails, the AC may have a new address. Run `Discovery.discover()`, find
  the device with the same `id`, and make a new client with its `ip`.

### Token endianness

The cloud stores a device's token/key under a *udpid* derived from its device id.
The official app computed that udpid using a particular byte order of the id when
it registered the device, and that order varies across firmware/app versions.
Nothing in the device's discovery reply or the cloud API reports which order was
used, so it can't be computed or detected locally — the only signal is the cloud
itself, and it may answer for both with different pairs. So `Setup.credentials`
fetches the pair under each order and keeps the one the device itself accepts.

### Device ids and JSON

Device ids arrive as raw bytes from UDP discovery (6 bytes, ≤ 2^48), never from
JSON, and the cloud JSON carries only strings — so the JSON number representation
never affects them.

### Cross-validation

`Tests/MideaKitTests/vectors.json` was generated from the canonical Python
reference ([msmart-ng](https://github.com/mill1000/midea-msmart)); the tests assert
MideaKit's framing, CRC, command encodings, and state parsing match it.
