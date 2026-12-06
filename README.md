# SmartConnectMac

A native macOS menu bar companion for the stock, unmodified **Motorola Smart Connect** Android app, written in Swift 6.2 with SwiftUI, AppKit, Network, CoreBluetooth, UserNotifications, and WebRTC + Metal.

> **Unofficial project.** Not affiliated with, endorsed by or sponsored by Motorola or Lenovo. See the [disclaimer](#disclaimer).

## Features

- **QR Pairing & TLS Control Channel**
  - Listens on TCP port `52020` over TLS WebSocket and pairs using `motorolardpconnection` QR payloads (`wsData.serviceId = 19`).
  - Persists device TLS identities and paired phone keys in the macOS Keychain.
- **Local Discovery & Wake**
  - Bonjour/mDNS (`_readyformdns._tcp` + `/readyfor/mdns`) discovery and invite wake.
  - Bluetooth Low Energy (BLE `0x5246`) wake support when Smart Connect is backgrounded on the phone.
- **Screen Mirroring, Virtual Phone, Mobile Desktop & App Streaming**
  - Hardware-accelerated WebRTC + Metal (`RTCMTLNSVideoView`) video rendering with locked window aspect ratio matching the streamed orientation.
  - Stream modes: **Virtual Phone** (`pkg: "mobile"`), **Mobile Desktop** (`pkg: "desktop"`), **Mirror Physical Screen** (`pkg: "mirror"`), and individual **Phone Apps** (Service 17 app list + fex icon cache).
  - Mouse, scroll wheel, keyboard, modifier keys, Android navigation controls (Back, Home, Recents), and physical phone screen blanking (`Blank Phone`).
- **Native macOS Dock Integration**
  - Keeps `SmartConnectMac` itself cleanly in the menu bar while spawning per-session Dock proxy apps named **`Phone - <AppName>`** (e.g. `Phone - Telegram`, `Phone - Virtual Phone`, `Phone - Desktop`) with phone-badged icons for Dock and `Cmd+Tab` switching.
  - Supports **Pin to Dock** (`~/Applications/SmartConnect Apps/Phone - <AppName>.app` via `smartconnectmac://launch?...`) directly from the Phone Apps list or stream window toolbar.
- **Two-Way Clipboard Sync (Service 9)**
  - Syncs clipboard text between Mac and phone with loop prevention and filtering for concealed/transient pasteboard entries.
- **Notification Mirroring & Quick Reply (Services 5 & 37)**
  - Mirrors phone notifications to macOS banners labeled `Phone - <AppName>` with cached app icon attachments and inline quick-reply / action triggers back to the phone.
- **Settings Window**
  - Dedicated Settings window (`⌘,`) with **About** and **Test** (**Test Notification**) tabs.

## Requirements

- macOS 15.0+ (Apple Silicon / `arm64`)
- Swift 6.2+ (Xcode or Apple Command Line Tools)
- Motorola phone with stock **Motorola Smart Connect** installed on the same local Wi-Fi network

## Build & Run

Build the `.app` bundle (compiles `SmartConnectMac` and `SmartConnectDockProxy`, generates `AppIcon.icns`, embeds `WebRTC.framework`, signs ad-hoc, and registers with LaunchServices):

```bash
./Scripts/make-app.sh
open build/SmartConnectMac.app
```

> **Note on ad-hoc signing:** Because `Scripts/make-app.sh` ad-hoc signs the bundle on each build, macOS may prompt for Keychain access (`Always Allow`), Local Network, Bluetooth, and Notifications on first launch.

### Pairing a Phone

1. Open **SmartConnectMac** from the macOS menu bar and click **Pair QR**.
2. Open **Smart Connect** on your Motorola phone and scan the QR code.
3. Accept any macOS permission prompts (Local Network, Bluetooth, Notifications).

## Testing

Run the Swift Testing unit suite:

```bash
swift test
```

If using Xcode Command Line Tools without a full `Xcode.app` install, pass the `TestingMacros` plugin path explicitly:

```bash
swift test -Xswiftc -plugin-path -Xswiftc /Library/Developer/CommandLineTools/usr/lib/swift/host/plugins/testing
```

## Architecture

```text
SmartConnectMac/
├── Package.swift
├── Scripts/
│   ├── generate-app-icon.swift   # Renders multi-resolution AppIcon.icns
│   └── make-app.sh               # Builds & bundles SmartConnectMac.app + Dock proxy helper
├── Sources/
│   ├── SmartConnectKit/          # Protocol, security, discovery, transport & feature actors
│   │   ├── Core/
│   │   │   ├── Discovery/        # mDNS (_readyformdns._tcp) & BLE wake (0x5246)
│   │   │   ├── Pairing/          # Keychain paired-device store & QR payload builder
│   │   │   ├── Protocol/         # Envelope multiplexer, discovery frames, manager messages
│   │   │   ├── Security/         # DER helpers, Keychain TLS identity, nonce IDs
│   │   │   └── Transport/        # Network.framework TLS WebSocket server on TCP 52020
│   │   └── Features/
│   │       ├── Clipboard/        # Service 9 two-way clipboard sync
│   │       ├── Mirroring/        # WebRTC/Metal view, Service 15/16/17, fex icons, icon renderer
│   │       └── Notifications/    # Services 5 & 37 mirroring, quick reply & icon attachments
│   ├── SmartConnectMac/          # MenuBarExtra SwiftUI app, AppModel, Dock pinner & windows
│   └── SmartConnectDockProxy/    # Lightweight per-session Dock app proxy ("Phone - <AppName>")
└── Tests/
    └── SmartConnectKitTests/     # Wire protocol, crypto vector, ZIP/fex & icon unit tests
```

## Scope & Acknowledgements

- Wire protocol compatibility is based on [smartconnect-linux](https://github.com/rudrahnpatel/smartconnect-linux).
- WebRTC transport uses [stasel/WebRTC](https://github.com/stasel/WebRTC).
- Virtual Webcam and Cross Control are currently out of scope.

## Disclaimer

SmartConnectMac is an independent, unofficial project. It is not affiliated with, endorsed by, or sponsored by Motorola or Lenovo. Motorola, Smart Connect, Ready For, Apple, macOS, and related names or trademarks belong to their respective owners and are mentioned solely to describe compatibility.

This project exists for interoperability between macOS and the stock Motorola Smart Connect Android app based on open protocol documentation. This repository contains no Motorola or Lenovo source code or binaries. The software is provided as-is at your own risk, and future updates to the phone app may affect or break compatibility.
