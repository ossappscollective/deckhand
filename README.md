<p align="center">
  <img src="docs/assets/icon.svg" width="112" alt="Deckhand">
</p>

<h1 align="center">Deckhand</h1>

<p align="center">
  <strong>Every simulator, emulator and test phone, on one deck.</strong><br>
  Start, mirror, inspect and control them from a native macOS app.
</p>

<p align="center">
  <a href="https://ossappscollective.github.io/deckhand/">Website</a> ·
  <a href="docs/guide.md">Guide</a> ·
  <a href="https://github.com/ossappscollective/deckhand/releases/latest">Download</a> ·
  <a href="CHANGELOG.md">Changelog</a>
</p>

<p align="center">
  <a href="https://github.com/ossappscollective/deckhand/actions/workflows/ci.yml"><img src="https://github.com/ossappscollective/deckhand/actions/workflows/ci.yml/badge.svg" alt="CI"></a>
  <img src="https://img.shields.io/badge/Swift-6-orange.svg" alt="Swift 6">
  <img src="https://img.shields.io/badge/platform-macOS%2026%2B-blue.svg" alt="Platform macOS 26+">
  <img src="https://img.shields.io/badge/license-MIT-brightgreen.svg" alt="License MIT">
  <a href="https://github.com/ossappscollective/deckhand/releases/latest"><img src="https://img.shields.io/github/downloads/ossappscollective/deckhand/total.svg" alt="Downloads"></a>
</p>

<p align="center">
  <img src="docs/assets/hero.png" width="860" alt="Deckhand with two iOS Simulators and two Android Emulators side by side in one window">
</p>

<p align="center">
  <a href="https://ossappscollective.github.io/deckhand/#split"><b>Watch the split view in action</b></a>
</p>

## What it is

Deckhand is a native SwiftUI app for people who build mobile apps. It lives in the menu bar for the quick things, and opens a device-hub window when you want the whole deck: the live screen of the device you pick, its tools, its logs and its network traffic, side by side. iOS Simulators, Android Emulators and physical devices sit in the same list and work the same way.

No Electron, no daemons, no telemetry. It drives `simctl`, `emulator`, `adb` and, where they exist, [scrcpy](https://github.com/Genymobile/scrcpy) and [Baguette](https://github.com/tddworks/baguette) underneath.

## Highlights

- **Split view.** ⌘-click up to four devices into one window, side by side, stacked or in a grid. Their logs share one list and so do their network requests, each line striped in the colour of its device, and a Focused / All switch applies Install App, Open URL, Location, dark mode and network speed to all of them at once.
- **Mirror and control.** The live screen of any simulator, emulator or phone, with touch, keyboard, clipboard sync, drag and drop installs, and an animated rotation. The mirror and the tools share the window like Xcode's Device Hub, and the window can stay on top of other apps.
- **Network inspector.** Capture the HTTP and HTTPS requests of a simulator, an Android device or an iPhone, in the spirit of Proxyman and HTTP Toolkit: search, filters, headers, bodies, timing, copy as cURL. Mock a response, serve a file from your Mac, delay, block or repeat a request. A small Android helper app (a VPN) points the device at the proxy by itself, and Deckhand puts the certificate where apps trust it.
- **Slow networks.** Wi-Fi, LTE, 3G, Edge, a very bad network or no connection, from the Network Link Conditioner presets or your own numbers.
- **Android devices as drives.** An emulator or an Android phone can be mounted on the Mac as a drive, or added to Finder's sidebar as a location (from its Drive tool, its menu in the sidebar or the menu bar icon), with its photos, downloads and documents there to open, copy and save, over adb (no MTP needed). Deckhand ejects the drives before it quits, and a drive that is in use says so.
- **Share with the Mac.** On an Android device, an emulator or an iOS simulator, Deckhand is in the share sheet of every app (text goes to the clipboard of the Mac, a file to your Downloads), and the file picker (the Files app on iOS) has a place that opens the Mac folders you chose, read-only.
- **Emulator internet repair.** An Android emulator that stopped resolving names after the Mac slept is put right with one click, without a restart; Force Repair also switches its Wi-Fi off and on when the Wi-Fi will not connect although mobile data works.
- **Right-click a device's picture** to copy its name, serial or UDID and its properties, or to restart it, take a screenshot or record; a clock and a Stop button show over a recording.
- **AI assistants (MCP).** An opt-in server lets Claude Code, Cursor and other MCP clients drive your devices: boot them, look at the screen and its elements, tap and type, install apps, read logs and network traffic. It listens on this Mac only and needs a token. An AI tab lists every call as it happens, with a Pause, a read-only mode and a switch that refuses the destructive tools.
- **App tools.** A development build of an app can connect to Deckhand (agent-bridge protocol) and offer functions that an assistant calls inside the app: open a screen with given data, navigate, seed or read state. Any framework with a small WebSocket client works, and each device is told apart (a simulator by its UDID, an Android device by its own `adb reverse`).
- **Views.** The view tree of the app in front, with classes, ids, bounds and what is hidden, outlined on the mirror as you pick. In an iOS simulator app, or a debuggable Android app you attach to, it lists every view's properties and changes them live: hide a view, recolour it, edit its text.
- **Accessibility audit.** Controls that can be touched but have no label for VoiceOver or TalkBack, and touch targets under 44 pt (iOS) or 48 dp (Android), listed and outlined on the mirror.
- **App data.** The files, preferences and SQLite databases of an app in an iOS simulator or a debuggable Android app: browse them, edit a preference in place, run a query.
- **Flows.** Record what you do in the mirror, or what an AI assistant does, play it again, and export it as a Maestro test that runs on iOS and Android.
- **Design tools.** A mock-up of the design over the live screen (with a difference mode), the safe area (status bar, navigation bar, notch, keyboard) outlined by itself, a grid at the scale of the device, a ruler, the margins and gaps between elements, and a colour picker with WCAG contrast, in pixels and in points or dp.
- **Test conditions.** Send a push, grant or revoke a permission, start an app in another language, answer Face ID, set the battery level, receive a text or a call: the things that are awkward to set up by hand on a simulator or an emulator.
- **Logs.** `logcat` and `log stream` with search, levels, per-app filters and columns you can arrange.
- **Start headless.** Boot an emulator without its own window, or a simulator without opening the Simulator app, so the mirror is the only screen.
- **Shortcuts.** A Device menu with the Simulator's own keys, and the same ones on Android: Home, App Switcher, Lock, rotate, dark mode, text size, screenshot, recording.
- **APK library.** Keep the `.apk`, `.apks`, `.apkm` and `.xapk` builds you install often: drop them in once, see their name, icon and version, and install, update or uninstall them on an emulator from its tools with the installed ones marked.
- **Recordings and GIFs.** Record an emulator, a simulator or an Android phone as a small MP4 and turn any recording into a GIF.
- **Location on a map.** Click a place on an OpenFreeMap map, or draw a route (roads found with Valhalla) and play it with pause, speed and repeat; import a GPX file and replay its recorded speed, with a history of the files; for building and testing maps, tracking and navigation apps on simulators and emulators.
- **Per-device tools.** A grid of tiles with the tool you chose open under it, which gives way to icons in a short window. Screenshots, dark mode, open a URL, install apps (`.app`, `.apk`, `.apkm`, `.aab`, Expo and EAS builds, links), browse, launch and uninstall apps, set a location, clean status bar, a virtual camera for simulators and a camera source for emulators; real phones too (see the guide for what each can do).
- **Virtual devices.** Create, rename, clone and delete simulators and AVDs, with the advanced hardware options.
- **Light.** Native SwiftUI with no third-party dependencies. It makes no network requests of its own.

## Install

Signed and notarized builds are on the [Releases](https://github.com/ossappscollective/deckhand/releases) page, or with Homebrew:

```bash
brew tap ossappscollective/deckhand https://github.com/ossappscollective/deckhand
brew install --cask deckhand
```

To build it yourself:

```bash
git clone https://github.com/ossappscollective/deckhand.git
cd deckhand
DeckhandHelper/build.sh        # optional: bundles the Android helper app (JDK 17 or 21, Android SDK 36)
xcodebuild -project Deckhand.xcodeproj -scheme Deckhand -derivedDataPath build build
open build/Build/Products/Debug/Deckhand.app
```

Without the helper app, Android devices use the global proxy setting instead of the VPN. You can also open `Deckhand.xcodeproj` in Xcode and press Run.

## Requirements

- macOS 26 or later
- Xcode, for `xcrun simctl` (the iOS side)
- The Android SDK with `platform-tools` for a phone, and the `emulator` for virtual devices (the Android side)
- Optional: `brew install scrcpy` for a faster Android mirror, `brew install baguette` for touch and rotation on simulators. Settings › Tools lists them with their versions and installs them through Homebrew; when Deckhand needs one that is missing, it says so and shows the project page and the install command.

Each side works without the other: with no Xcode the iOS section shows a hint and Android keeps working, and the other way round.

## Using it

Click the phone icon in the menu bar, press ▶ to start a device and ■ to stop it. The **⋯** menu has Cold Boot, Wipe and the quick tools. **Open in the Deckhand window** opens the hub: pick a device in the sidebar, and use the toolbar to show the mirror, logs, network and tools. The [guide](docs/guide.md) covers every panel, the shortcuts, the network inspector and its limits.

## Demo apps

[`demo/`](demo/README.md) holds a small shop app for the iOS Simulator (SwiftUI) and for Android (Kotlin). It logs at every level and sends a mix of 200, 201, 404 and 500 requests, so the log and the network panel have something to show. The website's split view video was recorded with it, and the scripts for that are in `demo/video/`.

## Architecture

All device logic lives in `DeckhandCore`, a local Swift package with unit tests (parsers and services are tested against real CLI output). The app target only holds SwiftUI views. The Android helper is a small Kotlin app in `DeckhandHelper/`.

```bash
cd DeckhandCore
swift test
```

## Contributing

Contributions are welcome: see [CONTRIBUTING.md](CONTRIBUTING.md), and use the issue templates for bugs and feature requests.

## Acknowledgements

Deckhand began as a fork of [BootBar](https://github.com/dipendra-sharma/BootBar) by Dipendra Sharma, and keeps its MIT license. [MiniSim](https://github.com/okwasniewski/MiniSim) and [Control Room](https://github.com/twostraws/ControlRoom) explored this space first. The mirror stands on [scrcpy](https://github.com/Genymobile/scrcpy) and [Baguette](https://github.com/tddworks/baguette), and the network inspector owes its shape to [Proxyman](https://proxyman.com) and [HTTP Toolkit](https://httptoolkit.com).

## License

[MIT](LICENSE) © Dipendra Sharma and the Deckhand contributors
