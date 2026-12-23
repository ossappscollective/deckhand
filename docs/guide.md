# Deckhand guide

Everything Deckhand does, in detail. The [README](../README.md) has the short version.

## Install with Homebrew

```bash
brew tap ossappscollective/deckhand https://github.com/ossappscollective/deckhand
brew install --cask deckhand
```

The cask is `Casks/deckhand.rb` in this repository, and the release workflow rewrites it with the new version and checksum after each release. Upgrade with `brew upgrade --cask deckhand`.

## Requirements

- macOS 26 or later
- Xcode (for `xcrun simctl` — iOS section)
- Android SDK with `platform-tools` (`adb`) for Android phones, and the `emulator` for virtual devices. `brew install --cask android-platform-tools` is enough for a phone: Deckhand finds the `adb` on your PATH or in Homebrew's folders when no SDK is set
- [Baguette](https://github.com/tddworks/baguette) (`brew install baguette`, 0.6 or later) to touch an iOS simulator or a real iPhone, and to read their screens

> [!IMPORTANT]
> Each platform section degrades independently. No Xcode? The iOS section shows a hint while Android keeps working — and vice versa. Neither toolchain is required for the app to launch.

## Usage

1. Click the phone icon in the menu bar
2. Press ▶ to boot a device, ■ to stop it
3. The ⋯ menu holds **Cold Boot** and **Erase / Wipe Data**
4. The panel auto-refreshes every 5 seconds while open
5. Set a custom Android SDK path via **Settings** in the footer

### Device tools

Click a device to open its page, or open its **⋯** menu for the quick actions (start without/with sound, cold boot, wipe, screenshot, recording, appearance) or **Manage…** for the rest. Nothing is queried when a menu opens: the installed-app list is fetched only when you open **Apps**, and the new-device form loads its options only when it opens.

| Tool | iOS | Android |
| --- | --- | --- |
| Screenshot / record | `simctl io` | `screencap` / emulator console `screenrecord` |
| Dark / light | `simctl ui appearance` | `cmd uimode night` |
| Open URL | `simctl openurl` | `am start -a VIEW` |
| Share | none (the Deckhand share sheet takes a file from a simulator to the Mac: see Share with this Mac) | `am start -a SEND` |
| Install | `simctl install` | `adb install -r`; `.apkm` / `.xapk` split bundles through `adb install-multiple`; `.aab` / `.apks` through `bundletool` (`brew install bundletool`) |
| Apps | `simctl listapps`, launch, terminate, uninstall, clear data (the app's data folder), show data folder | `pm list packages`, launch, force-stop, uninstall, clear data |
| Location | `simctl location set` | `emu geo fix` (position, height and speed) |
| Extras | clean 9:41 status bar, rotate, show taps (a dot in the mirror), on-screen keyboard, reboot | rotate, animations, show taps, on-screen keyboard, reboot, shell |
| Logs | `log stream` in a terminal | `logcat` in a terminal |

Shell and Logs open in the terminal chosen in Settings → Terminal: Terminal, iTerm2, Ghostty, kitty, WezTerm, Alacritty, Warp, or any other app that opens a `.command` file.

Install accepts a local file or an `http(s)` URL; archives (`.tar.gz`, `.zip`) are unpacked and the `.app` inside is installed. Screenshots and recordings go to the folder set in Settings (default: Desktop).

**Android recordings are MP4.** An emulator records WebM, which is large (about 12 Mbit/s: 80 MB for a minute of a phone screen). When you stop, Deckhand turns it into an MP4 with ffmpeg and removes the WebM: with the default **very fast** preset that minute is 3.5 MB and takes under two seconds. Settings › Screenshots & recordings › **Android video** picks the preset (fast is a little slower and no smaller, ultra fast is nearly instant and about four times bigger) or **WebM** to keep the file as the emulator wrote it. ffmpeg is an optional tool (`brew install ffmpeg`); without it the WebM is kept and the message says how to get the MP4. iOS simulators and iPhones already record H.264 `.mov` files, which are left as they are.

**A physical Android phone records with its own recorder** (`screenrecord`): an H.264 MP4 that is small already (8 Mbit/s, and a frame is only written when something on the screen changes, so a still screen is a few KB and a video of no length). Android stops it after three minutes, so Deckhand starts the next file when one is full and, when you stop, brings them here and joins them with ffmpeg without encoding them again; without ffmpeg the parts stay side by side (`…-1.mp4`, `…-2.mp4`). A screen that an app protects (a banking app, DRM video) records as black or not at all.

**GIFs.** The Capture card's **Video to GIF…** makes a GIF of any video you choose (a recording of Deckhand's or not), next to it; Settings › Screenshots & recordings › **Also save a GIF of each recording** makes one for every recording; the MCP tool `make_gif` takes a path, a `width` and an `fps`. A GIF is 320 pixels wide at 10 frames a second with a palette made for that video, and what decides its size is how much of the screen moves (a map that scrolls is about 7 MB for ten seconds, an ordinary screen with a few taps a few hundred KB). It needs ffmpeg.

**Right-click the picture of a device** for **Copy Name**, **Copy Serial** (Android) or **Copy UDID** (iOS), **Copy Device Info**, Screenshot, Start / Stop Recording, Rotate, **Restart**, Cold Boot and Stop (a phone has Reboot instead). **Restart** stops a simulator or emulator and starts it again from its saved state, in the mode it ran in (without a window stays without one); Cold Boot starts it from nothing.

**The tools column** (in the popover page of a device and in the window) is a grid of tiles, one for each tool the device has, in four groups: **Run** (Apps, Install, Open URL, Share, APK Library), **Conditions** (Location, Display, Network, Notifications, Permissions, Camera, Face ID or Emulator), **Look & capture** (Capture, Design) and **Device** (Tools, Device). **Tools** also lists the device's name, identifiers and properties (model, Android version and API level, CPU, screen size, AVD name and console port, a simulator's type, runtime and data folder), each with a button that copies it, and has a **Restart** button. Click a tile and its panel opens under the grid; the tool you chose last is remembered, and a device that does not have it shows the first it has. **⌥-click** a tile to keep a second tool open under the first (its tile has a dashed outline, and the panel has a close button). A **dot** on a tile says that something of it is on: red for a recording, green for a network capture or a mock-up, a grid or a measuring tool of the Design card. Tools a device does not have (Camera on Android, Face ID on an emulator, most of them on a phone) have no tile, so the others do not move.

When the column is too short for the grid and a panel the grid gives way, as much as is needed and no more: first the names of the groups, then the tiles become **one row of icons** (hover for the name) with a **…** menu at its end for the tools that do not fit, and in a column too short even for that, **one button that opens the list**. The panel keeps at least the room of a few lines of controls and scrolls when it has more. A wider column puts more tiles on a row, so it keeps the full grid at a lower height.

**Share (Android).** The **Share** tool hands text, a file or several files (images, videos, PDFs) to an app the way another app's Share button does, so you can test how your app receives it. Pick the app (it starts on the one in front, or type a package) and **Share**; with **Let the device ask which app** on, the system's own picker opens instead. A file is copied to `Download` first and handed over as a `content://` address with permission to read it, which is what apps expect. **Choose Files…** takes several at once (their names must differ): the app then gets one `ACTION_SEND_MULTIPLE` with all of them. Android's `am start` cannot carry a list of files, so for several the Deckhand helper app does the sending: Deckhand installs it (or updates it) on the device and allows it to read files with `appops`, which is the only thing it needs. Each file keeps its own type (`image/png`, `application/pdf`…, from its extension on the Mac), in the address the app receives and in the share's clip, as a file manager's share does; a file whose extension says none is `application/octet-stream`. Sharing several files to `com.deckhand.helper` sends them to the Mac. An app that does not take that kind of share is told so in the message. The same is MCP's `share_to_app` (`paths` for several files). An iOS simulator has no such tool: Apple gives no way to open a share sheet or reach an app's Share Extension from outside. **Open URL** (a deep link or universal link), **Add Media** by drag and drop, and the synced clipboard are what reach an iOS app from outside.

### Deckhand window

The window icon in the panel header (or **Open in the Deckhand window** on a device page) opens the hub. Select a device in the sidebar; the middle column shows its live screen and the right column holds the same tools as the panel. The **Mirror** toolbar button hides the middle column; the **Tools** button hides the right one. The two columns share the window: resizing it scales both, and the edge between them can be dragged. Showing or hiding a panel (the sidebar, the mirror, the tools column or the log panel) resizes the window to the width where the picture keeps its size, with the height and the top-left corner staying. With the sidebar and the tools column both hidden and a portrait picture, dragging a corner keeps the picture's shape; dragging an edge, a landscape picture or a window with panels resizes freely. The picture keeps its shape, with bars where the column is not the same shape. The button strip under the picture keeps navigation, power, rotate and screenshot; the engine, the device's own window and recording are in its **…** menu.

| Device | Mirror | Input |
| --- | --- | --- |
| Android emulator | the emulator's own screen stream (its gRPC server): the picture the emulator already has, at up to 60 fps, with no encoder in the emulated device to stutter. The pane shows which engine is active | click, drag and swipe, keyboard, Back / Home / Overview / volume / power buttons, through scrcpy when it is installed and through adb otherwise |
| Android phone, or an emulator without a gRPC server | scrcpy's server when scrcpy is installed (low latency, live touch and drag); otherwise the H.264 stream of `screenrecord`. The pane shows which engine is active | click, drag and swipe, Back / Home / Overview / volume / power buttons |
| iOS Simulator | the simulator's own framebuffer, shown as it is at the simulator's frame rate, with no encoding (Baguette's H.264 stream when Xcode's SimulatorKit cannot be used, screenshot polling without Baguette) | click, drag, swipe, keyboard, Home / App Switcher / Lock buttons, through Baguette (`brew install baguette`) |
| iPhone / iPad | macOS capture of the USB-connected device (needs camera permission and a cable) | none |

**Two fingers.** The mirror takes the Android Emulator's multi-touch controls. Hold **⌘** over the picture: two translucent circles show where the fingers will land, the second opposite the first through the centre of the screen. Press and drag to pinch (the circles move closer to or further from the centre) or to rotate (go round the centre); the scale and the turn so far show at the top of the picture. Hold **⌘⇧** for two circles side by side on the pointer, and drag to scroll or pan with two fingers (a map, a zoomed photo). The circles are stronger while they press. It works on an iOS Simulator (Baguette) and on an Android device or emulator through scrcpy; with adb alone there is no second finger, so ⌘ does nothing. A two-finger gesture is not recorded in a Flow.

**Trackpad.** The same two fingers come from the trackpad, with the pointer over the picture: pinch and rotate on the trackpad put a pair of fingers on the pointer that closes, opens and turns with your hand (the scale and turn show at the top, as for ⌘). A plain two-finger scroll is one finger dragging the content the way you scroll it, so lists and pages scroll as the Mac's setting for natural scrolling says; a mouse wheel does the same. Hold **⌥** and scroll to use two fingers side by side instead: drag up or down to tilt a map, or sideways to pan it. It needs the same engines as ⌘ (a simulator through Baguette, Android through scrcpy). A scroll is written down in a Flow as a swipe; a pinch, a rotate and an ⌥ scroll are not.

`brew install scrcpy` switches the window to scrcpy's server automatically for a phone, and gives an emulator quick touch, keys and clipboard (Deckhand talks to it directly, no scrcpy window opens). **Tools → scrcpy** still opens scrcpy's own window. While the window is open Deckhand also shows in the Dock.

**Several devices at once.** ⌘-click (or shift-click) devices in the sidebar, or right-click one → **Add to the View**, to see up to four mirrors in the window; a plain click shows one device alone again, and a pane's ✕ takes it off, and so does a middle click on the pane, its header or its sidebar row. The panes sit side by side, stacked or two by two, every picture at the same height and each at its own shape (a simulator held in landscape is wider). A pane is never narrower than its row of buttons, so with four devices the pictures stand centred in panes a little wider than they are. **Layout** in the toolbar sets the arrangement: **Automatic** tries them all and keeps the one that shows the pictures biggest, **Side by Side**, **Stacked** or **Grid** fix it. With **Reorder Automatically** on, the panes may also change places when that makes the pictures bigger (a phone and a tablet on each row rather than two phones above two tablets); the order you gave is kept unless another makes them clearly bigger, so panes do not jump about while you resize the window. Drag a pane's header onto another to swap them, which turns Reorder Automatically off. Each pane has a colour that also marks the device in the sidebar, and the logo of its platform (Apple's, or the Android robot's) so an iOS and an Android device are told apart at a glance; the same logo is on the chips of the log and network panels. The **focused** pane (click it; blue top edge) takes the keyboard, the Device menu and the tools column, the log and the network panel. Window fitting to the picture and the corner-drag shape lock only apply to one device.

**The window follows the devices.** Showing or hiding the sidebar, the tools column or the log or network panel does the same: the window gets or loses that panel's width (its height stays), so the pictures keep their size, unless the screen has no room, and then the window stays and the pictures shrink. Adding a device to the view makes the window bigger by what the new pane needs (wider, and taller for the header and for panes stacked), so the pictures already there keep their size. When the screen has no room for that, the window stays as it is and the pictures shrink to share it. **Fit Window to Devices** (the button left of the title, beside the sidebar's button, always visible) sizes the window to the pictures it shows now and removes any black margin beside or under them; when that would not fit the screen, the pictures get as big as the screen allows. It does nothing in full screen.

**Keep on top.** The pin button in the toolbar (beside Fit Window to Devices), **Window › Keep on Top** or ⌥⌘P keeps the Deckhand window above the windows of other apps, so a mirror stays in sight beside your editor or the app you are testing. It is remembered between launches and applies to the Deckhand window only (the screenshot thumbnail already floats).

**Tools for all devices at once.** With several devices in the window, the tools column has a **Focused | All** switch. In **All** the tools act on every running device in the window: Install App, Open URL, Location, Display & Developer, Accessibility, Network and Capture (Screenshot saves one file per device, Record and Stop Recording start and stop each device's own recording), and a file dropped on the window goes to all of them. Dark and Light, animations and the like set the same value on every device, so there is no toggle that could leave them swapped. Each device runs its own command, so one that fails does not stop the others, and a single message says how many worked, names the first failure and the devices that were skipped because they cannot do it (an `.apk` is skipped on a simulator, an `.app` on an emulator). Apps, Camera, Tools and the device's own settings (rename, hardware, delete) are for one device and only show in Focused. The switch goes back to Focused whenever a device is added to or taken off the window, so an action meant for the ones that were there never reaches a new one.

**Sidebar controls.** Under the pointer, a sidebar row shows a round Start/Stop button and a **…** menu like the popover's (Start, Start with Window, Cold Boot, Erase or Wipe Data, Screenshot, Recording, Appearance, Delete). The button starts headless.

**Start headless.** In the Deckhand window, **Start** boots the device without a window of its own, because the mirror is the screen: an emulator runs with `-no-window`, and a simulator is booted without opening the Simulator app. **Start with Window** (in the mirror, the sidebar menu and the Device menu) opens the Simulator app or the emulator's own window as well. In the popover, the round **Start** button does the same as **Start in Deckhand** (and so does a click on the row), and a device's **…** menu has **Start in Deckhand** (headless, and the Deckhand window opens on it), **Start in Background** (headless, nothing opens) and **Start with Simulator/Emulator Window**. Capturing in the Network panel stops by itself when its device stops.

**Device and Panels menus.** They work on the selected device whether it is a simulator or an emulator, and use the Simulator's shortcuts where it has one:

| Shortcut | Action |
| --- | --- |
| ⇧⌘H | Home |
| ⌃⌘H | App Switcher |
| ⌘[ | Back (Android) |
| ⌘L | Lock / power |
| ⌥⌘↑ / ⌥⌘↓ | Volume up / down |
| ⌘← / ⌘→ | Rotate left / right (Android; simulators need Baguette) |
| ⇧⌘A | Toggle dark mode |
| ⌥⌘= / ⌥⌘- | Larger / smaller text |
| ⌘S | Screenshot (saved, and shown in the Finder) |
| ⌃S | Screenshot with Thumbnail: a thumbnail slides in at the bottom right of the screen like macOS's own screenshot tool. The picture is not saved to the capture folder; its file is in a temporary folder (kept 3 days). Drag it into any app or folder, click it to open the file, swipe it to the right or wait a few seconds to send it away, right-click for Save (to the capture folder), Show in Finder, Copy and Move to Trash |
| ⌥⌘R | Start / stop recording (while one runs, the picture shows a clock and a **Stop** button, which you can drag aside) |
| ⌥⌘1 … 4 | Show the mirror, logs, network, tools |

### Logs

The **Logs** toolbar button opens the selected device's log at the bottom of the right panel: `adb logcat` for Android emulators and phones, `log stream` for simulators (a real iPhone has no log stream Apple exposes outside Console.app). Drag the bar above it to resize, or use the expand button to give the log the whole right panel and hide the tools.

- Search by text or regular expression (matches message, tag and app) and filter by minimum level.
- **Apps:** the target button shows only the app in the foreground (`dumpsys` on Android, the accessibility root through Baguette on simulators). The Apps button opens a bounded, alphabetical picker with your own apps first and everything seen in the log below; Android apps include their other processes. Right-click a line to show or hide its app.
- **Per device:** each device remembers its own filter, also across launches. The filter and the Apps picker belong to the focused device.
- **Several devices:** with more than one device in the window, every device's log streams into the same list, in the order the lines arrive. Each line has a **Device** column and a stripe in the colour of its pane (the column is in the header's menu, and only shows when there is more than one device). A chip for each device sits above the list: click one to see that device alone (click it again to see them all), Command-click to show or hide one and keep the others. The search, level and apps filter belong to the focused device, so it always shows: focusing a pane that is hidden shows it, and hiding the focused device's chip moves the focus to one that shows. Hidden devices go on collecting, so nothing is lost. The trash button asks whether to clear everything or one device's lines. A device that stops keeps its lines and starts a new log when it runs again; a device taken off the view takes its lines with it. The buffer is one, so a device that logs a lot pushes out the oldest lines of the others.
- **Columns:** drag a header to reorder, drag its right edge to resize, right-click the header to hide columns (including PID, hidden by default), pick a shorter time format or reset.
- **Only while open:** nothing is read from the device until the panel is open, and closing it (or hiding the right panel, closing the window or stopping the device) ends the `logcat` / `log stream` process.
- **Following:** a newly opened panel starts at the end and follows it; at the end of the list new lines keep it there; scroll up and the view stays exactly where you are. The arrow button jumps back and follows again.
- **Selecting and copying:** click a line, Shift-click to extend, Command-click to toggle, Command-A for all. Cmd+C or the context menu copies the selected lines with line breaks; *Copy Messages* copies only the messages, also one per line. The copy button in the header copies everything visible.
- Pause keeps collecting without scrolling. The buffer holds 50,000 lines by default; Settings → Logs changes it (5,000 to 500,000).

### Network

The **Network** toolbar button (or the Logs/Network switch in the panel header) shows the HTTP and HTTPS requests of the selected simulator or Android device, in the spirit of Proxyman and HTTP Toolkit.

- Capture belongs to each device: **Capture** and **Stop** act on the selected device only, and switching device keeps the others capturing. Devices that are capturing have a red record button in the sidebar; click it to stop that device. The proxy runs while any device captures and stops (and puts the Mac's proxy settings back) with the last one. 
- **Several devices:** with more than one device in the window, the requests of all of them are in one list. Each request has a **Device** column (in the header's menu; it only shows when there are several) and a stripe in its pane's colour. A chip for each device sits above the list: click its name to see that device alone (again to see them all), Command-click to show or hide it and keep the others; the record button on the chip starts or stops capturing that device. The filter and the setup belong to the focused device, so it always shows, the same way as in the log. Putting a device in the window never starts capturing it, because capturing changes the device's proxy settings. Each Android device reaches the proxy through a port of its own, so two emulators are told apart; two iPhones or iPads on the network cannot be, and their requests show without a device. The slowdown is per device too (a chip shows an orange name such as 3G), and **Set Up**, the filter and the Network menu in the header are the focused device's. "Only devices in the view" in the **…** menu also shows what other captured devices sent.
- **Capture** starts Deckhand's own proxy (port 8899, or a free port when that one is taken; Settings → Network sets a fixed one). **Set Up** does what the device needs: it trusts Deckhand's certificate (`simctl keychain add-root-cert` on a simulator; the system store on a rootable Android emulator, otherwise the user store plus a pointer to the security settings) and points the device at the proxy (the macOS web proxy for simulators; `adb reverse` and the global proxy setting for Android).
- While capturing, other apps on the Mac are passed through untouched and are not recorded. Apple hosts and the private APIs of Google Play services and Firebase, which pin their certificates, are tunnelled, not decrypted. The macOS proxy settings are put back when you stop, quit, or relaunch after a crash.
- Click a request for Headers, Request, Response (Preview or Raw: pretty JSON, images, text, hex) and Timing. Right-click for Copy URL, Copy as cURL, headers and bodies, and Save Response.

- **Android helper app:** Set Up installs a tiny Kotlin app (`DeckhandHelper/`, about 70 KB, package `com.deckhand.helper`) and turns on its automatic mode over `adb` (Deckhand pre-approves the VPN with `appops`, so no dialog). From then on it follows Deckhand by itself: while Deckhand is capturing, `adb reverse` lets the helper reach the proxy and it connects its VPN; when capturing stops the VPN is taken down again. Its screen shows Waiting for Deckhand, Connecting, Connected, Allow the VPN or Off. The VPN carries no traffic itself: it gives the device a network whose HTTP proxy is Deckhand, so apps that respect the system proxy use it. Stop Routing turns the helper off. Without the bundled APK the global proxy setting is used instead. The APK is not in git: releases build it in the workflow, and `DeckhandHelper/build.sh` (JDK 17 or 21, Android SDK 36) builds it for a local run and puts it at `Deckhand/DeckhandHelper.apk`. It is signed with a debug key; Deckhand reinstalls it when the key on the device differs. Bump `versionCode` in `DeckhandHelper/app/build.gradle.kts` and `DeviceProxySetup.helperVersion` together when the app changes: devices with an older one get the new build.
- **iPhone and iPad** (USB or not, on the same Wi-Fi as the Mac): Set Up makes the proxy listen on the local network and shows what to do on the phone: Wi-Fi › Configure Proxy › Manual with the Mac's address and port, then open `http://deckhand.proxy` in Safari to download the certificate, install it, and trust it in Settings › General › About › Certificate Trust Settings. Anyone on that Wi-Fi can use the proxy while it listens there; Stop Routing closes it. The same page works for the Android browser.

When an app rejects the Deckhand certificate, that host is passed through untouched from then on (shown as a tunnel), so the app keeps working after its first failed request; installing the certificate again lifts this.

On Android, apps that target Android 7 or later ignore the user certificate store, so only the system store decrypts them all. That needs an emulator image that allows `adb root` (AOSP or Google APIs, not Google Play). Deckhand reads the device's state and says so in the setup popover, in a banner above the list ("System trust disabled" with a Trust System-Wide button when the image allows root), and in the helper app. The system certificate lasts until the device restarts. Set Up also puts it in the apps that are already running, and checks that new apps see it.

Limits: HTTP/1.1 only (HTTP/2 and gRPC apps may fail), WebSocket frames are not shown, apps that pin certificates cannot be decrypted (the first connection of such an app to a host fails, then Deckhand remembers the host, also after a restart, and tunnels it; the hosts show as tunnels), Android apps only trust the user store if they opt in.

### Rules: mock, block, delay and repeat

For the devices being captured, the proxy can answer for the server. Right-click a request → **Rule from This Request**, or **Rules** (the wand in the panel header) → **Add…**:

- **Mock Response…** answers matching requests with a status, headers and body of your own, without asking the server (the editor starts from the real response). Test an error, an empty list, an odd answer.
- **Respond with a File…** answers with a file on your Mac, read each time and typed by its extension.
- **Delay…** holds the request for a while before it goes to the server; **Block** fails it as a dropped connection does.

A rule has an address with `*` for any text and `?` for one character (`https://api.example.com/v1/*`, or `*/login`; without a scheme it is matched against the host and what follows), and optionally one method. The first enabled rule that matches wins; the order is the list's. Rules are kept between launches, switch on and off in the list, and count the requests they used. A request a rule answered has a wand in the Path column. Only inspected devices are affected, never the other apps on the Mac.

**Repeat** sends a request again as it was; **Edit and Repeat…** changes the method, address, headers or body first. It is sent from the Mac, not through the proxy, without following redirects, and the answer is added to the list as a request of "Deckhand (repeat)".

### Wi-Fi, mobile data, Bluetooth, NFC and airplane mode

On an Android device that runs (emulator or phone), the **Connections** switches of the Network card and the **Radios** menu of the Network panel turn each of them on or off, to see how an app takes losing one. The state shown is what the device reports after the switch, so a radio that did not change (an emulator has no NFC) shows as it is. A simulator has none of these. MCP: `network_radios`.

### An emulator that lost its internet

After the Mac sleeps, an Android emulator can stop resolving names while everything else looks fine: apps cannot load, `adb shell ping 8.8.8.8` answers, `ping example.com` says `unknown host`. The emulator finds the DNS servers of the Mac once, when it starts, and its own forwarder (the `10.0.2.3` that the device is given) then keeps asking a server that no longer answers. Restarting it was the only cure.

Deckhand looks for this: when the Mac wakes it looks a name up from inside every running emulator (after eight seconds, and again ten seconds later before it believes it), and a **banner** over the emulator's picture offers **Repair**. The **Network** card of the tools column has **Check**, **Repair** and **Force Repair** buttons, and MCP has `network_repair`. **Check** also says what the emulator reports of its Wi-Fi (`Wifi is connected to "AndroidWifi"` or `Wifi is not connected`).

- **Names do not resolve:** Repair reads the DNS server the Mac uses now (`scutil --dns`; a server on the Mac itself is reached at `10.0.2.2`) and has the emulator send the lookups for `10.0.2.3` there, with `iptables` in a chain of its own (`DECKHAND_DNS`) under `su`, so no restart and no app is touched. Doing it again replaces the server (the Mac may have moved to another network since), and it ends when the emulator restarts. If the Mac's server does not answer the emulator, Repair tries the Mac's other servers and then `8.8.8.8` and `1.1.1.1`, and says which one it used. Android asks the emulator's forwarder over TLS before it asks in the clear, which the redirect does not see, so Repair turns Private DNS off first (only when it is on Automatic; a provider you chose is left alone). It needs an image that has `su`: the Google APIs and AOSP images do, the ones with the Play Store do not, and the banner then says so and offers **Restart Emulator** (stop, then start from the saved state, which finds the Mac's DNS again).
- **Names never resolve, restart or not:** the emulator takes the Mac's *first* DNS server and no other, so a Mac whose first server answers `REFUSED` to everything (the Mac itself falls back to the next one) leaves the emulator without names. When Deckhand starts an emulator it asks each of the Mac's servers for a name and, if one does not answer, starts the emulator with `-dns-server` set to the ones that do, then `1.1.1.1` and `8.8.8.8`. Set `-dns-server` in **Settings › Android › Extra arguments** to choose the servers yourself.
- **No Wi-Fi although mobile data works:** when the Mac wakes, once, 40 seconds after an emulator starts or stops, and on **Check**, Deckhand asks every emulator for its Wi-Fi (`cmd wifi status`, and whether `wlan0` has an address). One that is on and not joined, or joined without an address, gets a banner with **Join Wi-Fi**, which asks for `AndroidWifi` by name. If it still has no address, the banner says the shared access point is stuck and offers **Restart Wi-Fi Network**, which stops every running emulator, quits `netsimd` and starts them again from their saved state (anything open in them is kept by the saved state, a running process is not). If it cannot find its network at all (`Wifi is not connected` after asking for it), it started before the shared access point did (another emulator was started after it, which launched `netsimd`) and never sees it: the banner offers **Restart Emulator**, which is enough, with the other emulators left running. A Wi-Fi you switched off yourself is left alone.
- **Your Mac's first DNS server refuses:** the Network card and the banner of an emulator without names say when the first DNS server of the Mac answers `REFUSED` (or nothing) while the next one answers. Deckhand names the DHCP server that handed it out, when the network did, which is where to change it (the router's admin page), because the Mac falls back silently and an emulator does not. Emulators that Deckhand starts use the servers that answer, so only ones started by something else are affected.
- **Nothing gets out:** Repair switches the emulator's network off and on again (airplane mode), which makes Android look at its connection again.
- **The Wi-Fi does not connect although mobile data works:** an emulator can have no Wi-Fi while its mobile data answers every lookup, so Check and Repair find nothing wrong. **Force Repair** (`force` in `network_repair`) repairs anyway: it does what Repair does for what is broken, switches the emulator's Wi-Fi off and on (`svc wifi`), waits for it to join again and says where it ended. If the Wi-Fi is still not connected, Force Repair asks for `AndroidWifi` by name (`cmd wifi connect-network`), which undoes the pause Android puts on a network after a failed DHCP. When even that gets no address (`Wifi is connected` but `wlan0` has no `inet`), the emulators' shared Wi-Fi access point (`netsimd`) has stopped answering DHCP, typically after the Mac slept for days: stop the emulators, quit `netsimd` (`pkill -f emulator/netsimd`) and start them again. A restart of one emulator alone does not help, as it reuses the same `netsimd`.
- A network that was cut on purpose (Offline in the Network menu) is not checked. **Not Now** keeps the banner away until the network has worked and breaks again.

### Slow network

The **Network** menu of the Network panel slows the selected device down, with the Network Link Conditioner presets (Wi-Fi, LTE, 3G, Edge, Very Bad Network, Offline) or a custom latency, download and upload speed. An Android emulator is slowed by the emulator itself (`adb emu network speed` and `delay`, airplane mode for Offline), so all its traffic is affected and it works without capturing. Simulators and phones are slowed through the proxy: every request pays the latency, the transfer is limited to the speed, and Offline fails each connection (recorded as a failed request). That needs capturing, so choosing a speed starts it for that device (the sidebar shows the red record button) and a message says so; choosing No Limit ends it again, unless you started the capturing yourself, and stopping the capture ends the slowdown. Only traffic that goes through the macOS proxy is slowed: apps that ignore the system proxy, use HTTP/3 (QUIC), bring a networking stack of their own (a game or a map engine) or use raw sockets are not; an Android emulator is slowed whatever the app does. The menu shows the active preset in orange. The **Network** section of the tools panel has the same presets and custom values, for a device whose Network panel is closed.

**Rotate and Show taps.** Rotate turns a simulator (through Baguette) or an Android device a quarter turn and the mirror with it; it reads the shape of a simulator's screen first, so a simulator turned in Simulator.app is turned back and not left alone. An Android emulator streams its screen in the shape it always has, so the mirror asks the emulator how it holds it (every second) and stands the picture upright, also when an app turns it by itself. **Show taps** (Display) draws a dot under the pointer in the mirror while the picture is pressed, for recordings of the window; on Android it also switches on the system's dots, which show a finger on a phone and not the touches Deckhand sends.

**Keyboard (Display tool).** **Show** makes the on-screen keyboard appear when a text field takes the focus, **Default** lets the device decide again. An emulator or simulator hides its keyboard while it counts a hardware keyboard as connected. On an Android device Show turns on `show_ime_with_hard_keyboard`, and when the input method in use is one a test tool left behind (agent-device's, Maestro's, ADB Keyboard's: they type for the tool and draw nothing) it puts the normal one back, the one the tool says it replaced first. On an iOS simulator it tells CoreSimulator that no hardware keyboard is connected, which is what Simulator.app's Connect Hardware Keyboard item does; a field that has the focus already needs a tap to bring the keyboard up. A phone on a cable has no such switch, except an Android one. MCP has `set_soft_keyboard`.

**A tile with the Android robot or the Apple logo** is a tool that only that platform has (Share and APK Library: Android).

**All devices.** With **All** chosen above the tools, a tool acts on every running device: Install, Open URL, Location, Display, Network, Capture and, with one id or one text for all of them, Apps (launch, stop, relaunch, clear data), Share, Notifications and Tools (reboot). The list of apps, Permissions, APK Library, Camera, Face ID or Emulator, Design and the device's own settings are for one device.

### Keyboard, clipboard and drag & drop

- **Keyboard** (Android): click the picture and type. Text, Return, Delete, Tab, arrows and Esc (Back) go to the device; Cmd+C / X / A / V copy, cut, select all and paste. With the adb fallback engine only typing and special keys work.
- **Clipboard**: while a mirror is open the Mac and the device clipboards are kept in sync (scrcpy engine for Android, `simctl pbsync` for simulators). Settings → Mirror turns it off.
- **Stream quality.** The **…** menu under an Android mirror (scrcpy engine) has **Stream quality**: Automatic, High quality (1600 px, 12 Mbit/s, 60 fps), Balanced (1024 px, 6 Mbit/s, 60 fps) and Fast (800 px, 3 Mbit/s, 30 fps). Picking one starts the stream again and is remembered for that device. Automatic uses Balanced for a phone connected over Wi-Fi (an `ip:port` serial), where a heavy stream arrives late, and High for USB and emulators. Try Fast if the picture still lags.
- **APK Library.** Android builds you install often live in the library, so they need no new download: **APK Library** in the sidebar opens it in the window, and the same list is the **APK Library** section of an Android device's tools (focused device only). Drop `.apk`, `.apks`, `.apkm` or `.xapk` files on either (or use **Add…**) and Deckhand copies them into `~/Library/Application Support/Deckhand/APK Library`, reading the name, icon, package and version from the build with `aapt2` from the SDK's `build-tools` (an `.apkm` or `.xapk` carries its own details; without `aapt2` an `.apk` is kept under its file name and its install state is not shown). In the device's section each app says whether the device has it (*Installed*, or *Installed: build N* for another version), and has an Install / Reinstall / Update / Downgrade button; the **…** menu opens or uninstalls it, shows the file in the Finder or removes it from the library. The same package and version code added twice is one entry; a different version is kept next to it. `.aab` files are not kept in the library. The **Install App** tool of an Android device shows the same list under the file picker (a group of devices has a **From Library** menu instead). A build that is on the device shows **Open** and a trash button (**Reinstall** is in the **…** menu), one that is not shows **Install**, **Update** or **Downgrade**. Dropping a file on a device (below) still installs it without keeping it.
- **Drag & drop** files or folders on the window. Android: `.apk` / `.apkm` / `.xapk` / `.aab` / `.apks` install, everything else (folders included) is copied to `Download`. Simulators: `.app` / `.tar.gz` / `.zip` install, photos and videos go to the Photos library, everything else (folders included) lands in Files › On My iPhone. iPhones and iPads: `.ipa` / `.app` install; Apple gives no way to copy arbitrary files to a real device. A progress card over the mirror shows what is being installed or copied (and which file of several); with the mirror hidden a small pill in the corner does. Stopping, restarting or erasing a device shows one too.
- Simulators: touch, swipe, typing (non-ASCII is pasted) and the Mac shortcuts (⌘C / V / A / X / Z, Shift, Option and ⌘ with the arrows) work through [Baguette](https://github.com/tddworks/baguette)'s `baguette input`, which uses the private SimulatorKit input surface Apple does not expose. Without Baguette the picture is view-only. On Xcode 27 the first connection runs `baguette heal` (restarts SpringBoard) so Device Hub does not swallow the touches. **Open Simulator** jumps to the real host app.

### Share with this Mac

Deckhand puts a small app on every Android device and iOS simulator that is running (Settings → **Sharing** → **Share with this Mac**, on by default; turn it off and the app stays installed but is no longer linked) and links it to the Mac: with `adb reverse` for Android, through a socket of Deckhand's for a simulator. Two things follow.

- **From the device to the Mac.** **Deckhand (Mac)** is in the share sheet of every app. Shared text is copied to the clipboard of the Mac; a file, or several, is saved in `~/Downloads` or the **Save files to** folder of the Sharing tab. A name that exists is not overwritten: the new file is `photo 2.png`. A toast on the device says what happened, or why not (Deckhand not running, sharing off).
- **From the Mac to the device.** The file picker of every app (Files, and any app's Open or Attach) lists a **Deckhand** place with the folders you add under **Mac folders in the device's file picker**. Apps open those files as they open any other: read-only, nothing outside the folders can be named, and links that lead out of them are refused. A file is copied to the device when an app opens it (and again when it changed on the Mac), so Deckhand has to be running. No folder is shared until you add one.

**On an iOS simulator** the app is **Deckhand** (it has no icon worth opening: it only carries two extensions). Its **Share extension** sends what you share (text, a web address, an image, a file) to the Mac the same way. Its **File Provider extension** adds a **Deckhand** location to the Files app and to every app's document picker, with the same folders. iOS keeps a new extension off until you turn it on, once for each simulator: in the share sheet scroll the row of apps to **More** and switch **Deckhand** on, and in Files choose **Browse**, **⋯**, **Edit** and switch **Deckhand** on.

The Android helper reaches Deckhand through a socket that `adb reverse` joins to one of Deckhand's, a different one for each device, and every request carries a token that Deckhand gave the helper over adb, which other apps cannot read, so an app of the device cannot send files to the Mac or read its folders. The simulator extensions find Deckhand's socket and token in a file under `~/Library/Application Support/Deckhand/Sharing`, which only your user can read: any app of your simulators could read it too, so keep a simulator that runs apps you do not trust out of this. A physical iPhone is not covered: it has no channel to the Mac.

### Camera of an Android emulator

**Camera** (emulator page) chooses what the **Back** and **Front** cameras of the emulator show: *As the device is set up* (its own settings), *Emulated* (the software camera: a moving test picture), one entry for each camera of this Mac that `emulator -webcam-list` finds (the MacBook's, a USB one, a virtual one such as OBS's), by name, *Virtual scene* (a 3D room with posters that the camera looks at), or an *Image*, a looping *Video* or a *Panorama* from a file (`-camera-back imagefile:`, `videofile:` and `image360:`). The emulator reads them when it starts, so **Restart to Apply** boots it again from scratch; Deckhand keeps the choice for each device, a webcam by its name (the `webcam0` the emulator calls it by changes when cameras are plugged in or out, and Deckhand looks it up at each start; a camera that is not connected leaves the device as it is set up), and starts it with it from then on, from every way of starting it (a `-camera-back` or `-camera-front` typed in Settings › Android launch options wins). Apps that use the camera have to be opened again. With the virtual scene as the camera, **Wall** and **Table** hang a picture of your choice in the room at once (`emu virtualscene-image`), and **Reset** brings the emulator's own back. A real phone has no such control. MCP: `set_emulator_camera` (camera, source, path, webcam, restart) and `set_virtual_scene_image`.

### Virtual camera for iOS simulators

A simulator has no camera. **Camera** (simulator page) feeds a Mac webcam, a still image or a looping video to the camera of any app launched afterwards, so scanners, photo capture and viewfinders can be tested.

1. `brew install baguette` once. Deckhand uses [Baguette](https://github.com/tddworks/baguette)'s `VirtualCamera.dylib` (it fakes the camera inside the app); Deckhand supplies the frames and arms it in the simulator.
2. Pick a source and press **Start Camera**.
3. **Relaunch the app** (Apps → ⋯ → **Relaunch**): the library is only loaded when an app starts. You do not have to remember: when an app looks for a camera and none is running (every time it opens its camera screen), a banner over the mirror offers to start the camera and relaunch that app for you (**Start Camera**; **Not Now**, or **Don't Ask Again** until Deckhand quits). If the camera was started by hand, or the app was already open when it started, the banner asks to restart that app instead (**Restart <app>**).
   If macOS has the camera switched off for Deckhand, an alert takes you to System Settings → Privacy & Security → Camera.
   To avoid the restart, turn on **Settings → Mirror → Keep the camera ready in the simulators shown**: the library then stays loaded in the simulators in the window (an app that started before that still needs one restart), and a camera you start later reaches the apps already open. Until you start one those apps see a camera that shows nothing instead of none, so leave it off to test how an app behaves with no camera.
4. **Stop Camera** removes it again, and so does quitting Deckhand. Only one camera can run at a time on the Mac, and Deckhand and Baguette cannot both run one.

Limits (they come from the library): no audio, and no barcode metadata objects are synthesised, so apps that scan through `AVCaptureMetadataOutput` see the picture but detect nothing.

### Views

The **Views** toolbar button (⌥⌘5, or the Views tab of the bottom panel) shows how the screen of the selected device is built, as a tree that follows the screen about once a second while the panel is open.

- **Android:** the real views of the app in front, from `dumpsys activity <package>` (the package of the app in front): class (`androidx.compose.ui.platform.ComposeView`, `RecyclerView`…), resource id, position and size in screen pixels, and state: gone or invisible (and so what is inside them), clickable, focusable, focused, selected, scrolls. Compose and custom-drawn content show as one view, and the dump has no text. Positions of views inside a scrolled `ScrollView` are approximate.
- **iOS simulator, accessibility tree:** until an app has the inspector (below), the tree comes from Baguette (`baguette describe-ui`): roles, labels and identifiers. It is what accessibility exposes, not the view hierarchy: no view classes, and often only a few levels. A banner offers to start the app again with the inspector.
- **iOS simulator, inspector:** with the Views panel open, Deckhand loads a small library (`DeckhandInspector/`, about 40 KB) into the simulator, the way the virtual camera is loaded, so **an app that starts from then on** tells Deckhand every `UIView` with its class, frame, alpha and state (SwiftUI shows as its hosting views, not as individual SwiftUI views). **Relaunch &lt;App&gt;** in the banner starts the app in front again. The library connects out to Deckhand over a unix socket owned by you, and listens on nothing. It is taken out of the simulator when the panel closes and when Deckhand quits; apps that already have it keep it until they quit. A real iPhone cannot be read.
- **Android, inspector:** for a **debuggable** app that is running, **Attach to <package>** in the banner gives it the inspector while it runs. Deckhand puts a small native library (`DeckhandInspectorAndroid/`) in the app's own `code_cache` and has Android load it with `cmd activity attach-agent` (Android 9 or later; the app must be debuggable, which is how a debug build of your own app is, and an app from a store is not). Nothing in the app changes and nothing is installed; it ends when the app's process does, and the app connects out to Deckhand through `adb reverse`. Every view then has its text, and its properties can be read and changed like an iOS view's: visibility (visible, invisible or gone), alpha, size, translation, scale, rotation, background, elevation, text, text colour and size, content description. Compose and custom-drawn content are still one view.
- **Changing views (inspector only):** the selected view's properties are listed in the detail column, with a control for each that can change: hidden, alpha, user interaction, clips to bounds, frame, background, tint, corner radius, border, and for labels, fields and buttons their text, colour and font size. A change is made in the app at once and shows on the mirror. **Hide** / **Show** is one click, **Reset View** puts back what was changed on the view, and the orange arrow in the panel header puts back everything. Changes live in the running app only, and the app's own code may set a property again when it redraws.
- **On the picture:** the selected view is outlined and filled on the mirror, and the view under the pointer in the list is outlined lightly. The crosshair button in the panel header turns on picking: a click on the picture then selects the view under it (and the list scrolls to it) instead of touching the device.
- **Audit:** the **Audit** tab beside Tree checks the screen for what is hard to use with a screen reader or a thumb. A control that can be touched but has no label (its own text, or text inside it, as a screen reader reads a row) is an error; a touch target under 44 pt (iOS) or 48 dp (Android) is a warning, or an error under half of it. Labels need a tree with text (an iOS simulator, or an Android app with the inspector); the device's own dump has none, so only sizes are checked. Click a finding to select the view. Contrast and text size are not checked.
- **Search** by class, id or text shows matching views with the views around them; the chevrons fold branches. The detail column gives the full class, id, text, frame, state and path, and **Copy** puts one of them on the clipboard.

### Notifications, permissions and hardware

Cards of the tools column for one simulator or emulator (not for a group of devices), each a wrapper of a command the simulator or emulator already has. Where a card asks for an app, it follows the app that is in front of the device (every few seconds; an iOS simulator needs Baguette to tell, and the home screen changes nothing): open an app on the device and it is the one selected. Choosing or typing an app stops that, and the scope button beside the field turns it back on.

- **Accessibility:** a switch for each setting an app can be checked against: on an iOS simulator Reduce motion, Reduce transparency, Increase contrast, Differentiate without color, Button shapes and Invert colors; on an Android emulator or phone Reduce motion (the animation scales to 0), Increase contrast (high contrast text), Invert colors, Grayscale (the color correction mode) and Bold text. The switches show what the device has on. A simulator holds these as preferences of its own (`com.apple.Accessibility`, and `simctl ui … increase_contrast`), which an iOS app reads when it starts: start it again to see a change. An iPhone or iPad on a cable has none to switch from here. With several devices in **All** a switch sets every device that has it.
- **Notifications:** on an iOS simulator, **Send** gives an app a push as Apple's servers would (`simctl push`): choose the app, a title and a text. The app has to have been allowed to show notifications, which it asks for itself, so open it and accept its prompt once; the card says so when it was not. On Android it posts a notification of the system (`cmd notification post`), which is not from any app.
- **Permissions & Language, simulator:** for the app you choose, **Grant**, **Revoke** or **Reset** each service (`simctl privacy`: calendar, contacts, location, photos, microphone, motion, reminders, Siri…) with no prompt; Reset asks again at the next use, and Reset All does it for every service. A change may quit the app. The simulator cannot say which services an app has, so there is no on or off state.
- **Permissions & Language, Android:** the runtime permissions the app asks for, each with a switch (`pm grant` and `pm revoke`); the app may be restarted by the system.
- **Start in Language:** a language tag (`fr`, `pt-BR`) starts the app in that language. An iOS app is quit and launched again with `-AppleLanguages`; an Android 13 or later app has its own language changed through the locale manager and redraws. On iOS the language is for that launch only: the next start is in the simulator's own language. On Android it stays until you change it back, with `adb shell cmd locale set-app-locales <package> --locales ""`.
- **Face ID & Touch ID (simulator):** **Enroll** or **Remove** the enrolment, then **Matching** or **Non-matching** answers an app's prompt.
- **Emulator (Android emulators, not phones):** the battery level and whether it charges, **Receive Text** and **Call** / **Hang Up** from a number, and **Touch Fingerprint Sensor** (a fingerprint has to be enrolled in the emulator's Settings first). These are commands of the emulator console.

### App data

The **Data** toolbar button (⌥⌘6, or the Data tab of the bottom panel) looks into the storage of one app of the selected device: choose the app, then **Files**, **Preferences** or **Database**.

- **iOS simulator:** an app's storage is a folder of this Mac (`xcrun simctl get_app_container <device> <bundle id> data`), so Deckhand reads it where it is. A real iPhone keeps its apps' files out of reach.
- **Android:** an app's private storage (`/data/data/<package>`) is reached with `run-as`, which Android allows only for a **debuggable** app: a debug build of your own app, or any app on a debuggable image. For any other app the panel says it is not debuggable. Nothing is installed or changed in the app.
- **Files:** folders first, then files with their size and date; a click opens a folder or shows a file's text (a binary file shows its size and first bytes). The path above the list goes back up.
  - **Out:** drag a file or folder to Finder or any app (a folder comes as a zip), or right-click → **Save To…** (a file asks for a name, a folder for where to put its copy). A copy is made when you drop it; large files take a moment. **Show in Finder** (simulators) opens the app's own copy: do not change files there while the app runs.
  - **In:** drop files or folders from Finder on the list to copy them into the folder shown, or on a folder row to copy them into it; the **+** button above the list chooses them in a dialog. A file with the same name is replaced.
  - **Delete:** right-click → **Delete…** (or the trash in an open file's header) asks, then removes the file or the folder with everything in it. There is no undo. Stop the app first when it has the file open.
- **Preferences:** every key of the app's `UserDefaults` (iOS) or `SharedPreferences` (Android, with the file each one is in), with its type. A string, whole number, number or bool is changed in place (press Return; a bool is a switch); right-click to copy a value or delete the key. Arrays, dictionaries, dates and data are shown but not edited. The change is written to the app's preferences file. An iOS app is quit first, since it keeps its preferences in memory and would write its own back; an Android app reads the file again when it starts, so stop it and launch it again.
- **Database:** the `.db`, `.sqlite` and `.sqlite3` files of the app. Choose one to see its tables and indexes, double-click a table to browse it (a query is cut at 500 rows), or write a query. **Run** is read-only. **Run and change** (simulators only) lets the statement change the database: quit the app first when it has the database open. An Android database is read from a copy of its files, including the write-ahead log, so what the app has not written yet is not in it, and it cannot be changed.

MCP gets the same through `app_files`, `app_file_read`, `app_file_save` (to a path on this Mac), `app_file_upload`, `app_file_delete`, `app_preferences`, `set_app_preference`, `delete_app_preference`, `app_databases`, `query_app_database` and `execute_app_database`. The tools that change something (`app_file_upload`, `app_file_delete`, `set_app_preference`, `delete_app_preference`, `execute_app_database`) are marked destructive.

### App tools: call functions inside an app

Deckhand sees an app from the outside: its views, text and taps. **App tools** add the inside. A development build of the app connects out to Deckhand and lists functions it offers: open a dialog with given data, go to a route, seed or read its state, check something. An assistant lists them with `app_tools` and runs one with `app_call`, in milliseconds and without tapping through the app; Deckhand still takes the screenshot and sees what the app drew.

Turn it on in **Settings → MCP → App tools** (it is off by default; the port is 8099). The app connects to `ws://127.0.0.1:8099` (an Android emulator can also use `10.0.2.2`) and speaks the [agent-bridge](https://github.com/avas-app/agent-bridge) protocol, so its libraries work, and writing a client for another framework is a small WebSocket program: see [app-tools-protocol.md](app-tools-protocol.md) for the messages, where each kind of device dials and how Deckhand knows which device an app is on (an iOS simulator says its UDID; Deckhand gives each running Android device its own `adb reverse`).

- `app_tools` lists the connected apps with their tools and what they run on (the optional `framework` of the app, such as `nativescript`, or else its `runtime`), optionally for one `device` or `app`; `list_devices` says which devices have an app with tools.
- `app_call` runs a tool: `tool`, `args` (a list), and `device` or `app` when several apps are connected. A picture that the tool returns comes back as an image.
- `app_events` lists what apps announced on their own.
- Without a token only this Mac's own processes can connect, and a web page of another origin is refused. With a token (Settings), any host that knows it can: use it for a real iPhone that reaches the Mac by its address.
- An app that offers tools can do anything its code can, so ship the client in debug builds only.

#### Connecting an app

Deckhand listens where agent-bridge's own daemon does (port 8099), so the clients of agent-bridge connect to it as they are. In a development build only:

- **React Native, Expo:** `useAgentBridge({ name: 'my-app', transports: [daemonTransport({ url: 'ws://127.0.0.1:8099' })], tools })`, with `daemonTransport` from `@avasapp/agent-bridge`. (`expoTransport()` and `cdpTransport()` go through Metro, not Deckhand.) An Android emulator or phone reaches Deckhand through the `adb reverse` that Deckhand sets up; a simulator uses the Mac's loopback.
- **Web page:** `useAgentBridge` from `@avasapp/agent-bridge/web` dials `ws://<host of the page>:8099`; the page has to be on `localhost`, or Deckhand needs a token (a page on another origin is refused without one).
- **Native iOS (Swift `AgentBridge`), native Android (Kotlin `agent-bridge`):** their default is the daemon's address, so start the bridge as their docs say and nothing else is needed (an Android emulator dials `10.0.2.2:8099`, which Deckhand also answers).
- **NativeScript:** the client in the `tools` of the apps (`app-tools`, `app/dev/agentBridge`) sends `runtime` `ios` or `android`, its `framework` (`nativescript`) and, on a simulator, its `udid`.
- **Any other language:** the protocol is a few JSON messages over a WebSocket: [app-tools-protocol.md](app-tools-protocol.md).

An iOS app that sends no `udid` (their React Native and Swift clients send none) is bound to its simulator anyway: Deckhand looks at the process on the other end of the connection (`lsof`) and reads the simulator from its path (`…/CoreSimulator/Devices/<UDID>/…`). Deckhand does not keep the undo journal of `bridge.restore` across a reload of the app (the `journal` fields of results are ignored, and no `journalAck` is sent): `bridge.restore` works as long as the app is not reloaded.

#### Script flows

A flow file is a small program that calls the tools of the app and checks the result: `*.flow.mjs`, in the format of [agent-bridge](https://github.com/avas-app/agent-bridge) (`docs/flows.md` there), so flows written for it run here unchanged. Deckhand runs them itself, in JavaScriptCore: each call goes straight to the app (no HTTP, no node), a few milliseconds each, and the result is a table of steps with their times.

```js
export const name = 'option-select';          // optional; scenario / scenarios work too
export default async ({ step, call, expect, scenarios }) => {
    await step('open the dialog', 'ui.showOptionSelect', { title: 'Pick one', options });   // step(label, tool, ...args)
    await expect.text('Beta');                  // also expect.gone, expect.route(path), expect.result(tool, args, match)
    const lines = String(await call('screen.snapshot')).split('\n');                          // call(tool, ...args) → value
    await step('pick Beta', 'screen.press', 'Beta');
};
```

- **`bridge.restore` runs after every flow**, pass or fail, and a restorer that failed fails the flow; `keep` skips it. A failed flow prints the route and the screen the app has.
- **`strict`** fails a flow when the app logged an error while it ran (the results of the app carry its `logs`). **`bail`** stops a directory at the first flow that fails. A directory runs its `*.flow.mjs` in name order.
- **What a flow has:** `call`, `step`, `expect`, `scenarios`, `bridge.tools()`, and the globals `console`, `process.env` (set with `env`; the command line passes every `BRIDGE_*` variable), `setTimeout`, `performance` and `Date`. It cannot `import` (Deckhand says so), and it has no `fetch` or file access.
- **MCP:** `app_flow_run` with a `path` (a file or a directory) or the `source` of a flow, and `device`, `app`, `strict`, `bail`, `keep`, `env`. It returns the table, and is an error when a flow failed.
- **Command line:** `deckhand` (install it from **Settings › MCP › Command line tool**, see below) runs flows without an assistant, through the running Deckhand: `deckhand flow run flows/ --device "iPhone 17" --strict --bail`. The exit code is 0 when every flow passed, 1 when one failed and 2 when Deckhand cannot be reached. It reads the port and the token of **Settings › MCP**; `DECKHAND_PORT` and `DECKHAND_TOKEN` override them. Needs `curl` (it is on every Mac).
- Flows recorded from tools (the **Flow** tab) and script flows are two things: the tab plays recorded steps; script flows run from the command line and MCP.

#### Installing the command line tool

**Settings › MCP › Command line tool** shows whether `deckhand` is installed and whether your shell finds it, and installs it:

- **Install** copies it to `~/.local/bin/deckhand` (a copy, not a link, so moving or updating Deckhand cannot break it; no administrator needed). When Deckhand starts it replaces the copy of a newer version, only while the file still carries Deckhand's marker line. **Update** does the same by hand, and **Uninstall** removes the copy and the lines below. A file called `deckhand` that is not Deckhand's is never replaced or removed.
- **Add to your PATH**: when `~/.local/bin` is not on the PATH of your login shell (Deckhand asks it with `$SHELL -ilc`, in the background), a disclosure shows the exact lines and the files they go in; **Add to PATH** writes them. It is one block between `# >>> deckhand >>>` and `# <<< deckhand <<<` per file, put once (again is a no-op), and a copy of a file it changes is kept as `<file>.deckhand-backup`. A startup file that is a link to somewhere outside your home is not written (it says so). The files: zsh `~/.zshenv` (read by every zsh, interactive or not); bash the first of `~/.bash_profile`, `~/.bash_login`, `~/.profile` that exists (macOS login shells read that one; `~/.bash_profile` is created when none is there) and `~/.bashrc` when it exists; fish `~/.config/fish/conf.d/deckhand.fish`, a file of Deckhand's own; sh, dash and ksh `~/.profile`. Besides your login shell, the other shells that have startup files get the block too. Open a new terminal window afterwards (or `source` the file).
- **Install for All Programs in `/usr/local/bin`…** asks for the administrator's password (macOS shows its own dialog) and puts the copy where every shell already looks, so no block is needed. Deckhand does not update that copy by itself (it cannot without asking again).
- If another `deckhand` comes first on your PATH, the section says which.

### Flows

The **Flow** tab of the bottom panel (⌥⌘8) writes down what is done on a device and turns it into a test. Press **Record**, then use the device in the mirror, or let an AI assistant drive it through the MCP tools: both end up in the same list. Press **Stop** when done.

- **What a step is:** a tap, a press and hold (the finger stays more than half a second), a swipe, a text (letters typed one after the other are one text, and a letter you delete is never in it), a key (Home, Back, Enter…), a wait, or the launch of an app. A pause of a second and a half or more between two of *your* steps is written as a wait, in half seconds up to ten: the next screen may have needed that long. An AI's pauses are its thinking and are left out.
- **Elements, not points.** Deckhand reads the screen (the same accessibility tree as `ui_tree`) while it records, so a tap says what was under the finger. It is the thing on top that takes a tap (a button on a sheet, not the list behind it), named by its id when it has one and by its text when no other element has the same; a button with nothing on it that says what it is takes the text inside it, or the id of a view of the same size inside it (React Native puts a test id there); a button described as “Week” that has the text “Week” on it is one “Week”. A list that scrolls is not what a finger presses. A flow of elements keeps working on another screen size or after the layout changes. A step with only a point says so in the list (a **point** badge). A read counts for a tap only if it began after the step before had settled and was over before the tap began (a read that was going on when the finger came may hold the screen the tap led to). That is by design where Deckhand cannot be sure: a tap on something with no text or id, one on a text that appears twice, and one that comes before the screen has settled after the step before it (about half a second on Android, a second after a swipe, and a little more on an iOS simulator), because a read then may be of the screen before.
- **What cannot be named.** A test tool can only find what the app tells accessibility. An app that draws its own text on a canvas (OSS Weather's cards and hours, charts, games) has none of it, so a tap on such a view is a point for Deckhand and for Maestro alike; the fix is in the app, an accessibility label (`accessibilityLabel` in NativeScript, `testID` in React Native, `contentDescription` in Android views) on the view. A button whose text is one character of an icon font is named by that character: the list shows its code (`icon U+F035C`) and the Maestro flow has the character itself.
- **Android is read through a small reader that Deckhand runs on the device while it records** (and while it plays a flow). `uiautomator dump` takes two seconds for each read, so a tap that followed another sooner than that never had a screen to say what it touched; the reader stays connected and answers in milliseconds, four times a second. Android lets only one program use UI automation at a time, so while a recording or a playing runs on a device, `uiautomator dump`, Maestro and Appium cannot use it on that device; Stop gives it back. If the reader cannot start (an Android before 9, or UI automation held by another program), the panel says so and the slow way is used.
- **Edit:** drag a step to move it, select and press Delete (or right-click → Delete), **Insert a Wait Before**, **Wait Longer** and **Wait Less**, **Edit Text…** for a typed text.
- **Play:** **Play** does the steps again on the selected device, or from the selected step; right-click → **Play from Here**. The app of the flow is started first. An element is looked for by its id or text where it is *now*, for about two seconds, and the recorded point is the fallback. It stops at the first step that fails and says which.
- **Export:** a **Maestro** flow (https://maestro.mobile.dev), copied or saved as a `.yaml` file, runs on iOS and Android with `maestro test flow.yaml`. A tap becomes `tapOn` by id (the part after `/` of an Android resource id) or by text, with the characters Maestro reads as a pattern escaped, or by `point` in percent; swipes, text and keys become `swipe`, `inputText` and `pressKey`, and a wait becomes `waitForAnimationToEnd`. A key Maestro has no command for (App Switcher, Escape, the arrows) is left as a comment. **Save Deckhand Flow…** keeps the steps as JSON, which **Open Deckhand Flow…** takes back.
- An iOS flow and an Android one are not the same (an app's texts and ids differ), so play a flow on the platform it was recorded on. A real iPhone cannot be touched from the Mac, so there is no recording on one.

- **Steps inside the app.** While a flow is recorded on a device, an `app_call` (see *App tools*) to the app on that device is a **Call** step; with `expect` or `contains` it is a **Check** step that fails the flow when the app answers something else. Play does them again, and the file has them as `{"do": "call", "tool": …, "args": […]}` and `{"do": "assert", …, "equals": … | "contains": …}`. Maestro cannot reach the inside of an app, so the export keeps them as comments.

MCP: `flow_record_start` (the app is the one in front unless `app` is given), `flow_record_stop`, `flow_steps`, `flow_export` (`maestro` or `json`; with `path` it is also written to a new file), `flow_import` and `flow_replay`. An assistant can do a task, then call `flow_export` for a test of what it did.

### Design tools

The **Design** card of the tools column (for a simulator or an emulator in the window) is for whoever draws the screens. The size of the screen is at the top of it in pixels and in points (iOS) or dp (Android), with the scale between them: every measurement below is given in both.

- **Mock-up over the screen.** **Choose Image…** takes a picture of the design (PNG, JPEG, HEIC, TIFF, WebP) and lays it over the live screen. **Opacity** makes it more or less there; **Fit** puts it on the screen as a whole, as wide as the screen from the top (how a mock-up is usually drawn), or pixel for pixel; the arrows move it a pixel (⇧ ten) and **Scale** stretches it, for a picture that is not exactly the size of the screen. **Show only what differs** subtracts one from the other (it is blended with the video of the mirror in its own layers, so it works with the live screen, and a picture of the screen itself shows black): what the picture and the screen share is black, and what is not the same shows, which is the quickest way to see a margin that is a few pixels out. The picture does not take clicks: the screen under it can still be used. It is kept for each device.
- **System bars and safe area.** One switch draws what the system keeps on the screen, as the device is turned now: the **status bar** and the **navigation bar** or **home indicator** as tinted bands with their sizes, the **camera hole, notch or Dynamic Island** outlined, the **keyboard** when it is up, and a dashed green line round the **safe area** that is left, with its size. An Android device says it itself (the frames of `dumpsys window`: so a phone with three buttons, a gesture bar, a taller status bar or a camera hole at the side shows what it really has, and a navigation bar that an app hides is not drawn). An iOS simulator does not say, so it is the known safe area of the model, found by the size of its screen in points (the iPhone 8 to the iPhone 17 Pro Max families and iPads); a size that is not known draws nothing and says so. Turn the device and the guides turn with it. The sizes are in pixels and in points or dp, and `display_info` gives the same numbers to an assistant.
- **Grid.** Lines every 4, 8 or any number of points or dp, drawn at the scale of the device, **margin guides** (dashed) at a distance from the left and the right, and **centre lines**.
- **Ruler.** Drag on the screen: the rectangle says its width and height, as pixels and as points or dp. Up to six stay until **Clear**.
- **Spacing.** Point at an element and the lines to the edges of the screen say its margins; click it and point at another and they say the gap between the two (or the margins of one inside the other). The elements are the ones of `ui_tree`, taken when the tool was turned on; **Refresh** takes them again.
- **Colours.** A loupe follows the pointer with the pixels around it magnified and the colour of the one under it. The colour is read off the picture the device made, as it is (the numbers it wrote, with no colour management and no compression), so that it is the colour of the hex in the app. Click to keep it: it is copied as hex, and the last eight are listed with their HSL. The **contrast** of the last two is given with what WCAG says of text in them: AA needs 4.5 to 1, AAA 7, large text 3.

While a tool is on, the screen takes no touches (a drag measures instead of scrolling); **Done** gives them back.

MCP: `display_info` (the size and scale), `pick_color` (the colour of a pixel, or of two with their contrast) and `measure` (between two elements by label or id, or the margins of one to the screen).

### Location: a place, a route, a GPX file

The **Location** tool of the tools column has a map of OpenFreeMap on which a simulator or an emulator is moved. It is a card like the others, so the log or the network panel can stay open beside it (**⤢** at its top makes the map taller; scrolling over the map scrolls the column; hold **⌘** to zoom the map with the scroll, or pinch). It acts on the devices the tools column acts on (the focused one, or every running one with the **All** switch), and not on a real phone, which cannot be given a position this way. It works for developing anything that reads GPS: a map, a delivery or ride app, a tracker, a navigation app.

- **Place.** Click the map, or drag the red pin, and the device is there. Type or paste a position (`48.8584, 2.2945`, `48.8584° N, 2.2945° E`, a `geo:` link, or a Google or Apple Maps link) or search a name (Photon, on OpenStreetMap data) in the field over the map: choosing a result goes there too. The last position is kept, with the map view, and **Send Again** puts it on a device that started after it was chosen. **Clear** takes an iOS simulator back to no location; an Android emulator has no way to forget its last position.
- **Route.** In **Route** mode a click adds a place the route goes through; drag one to move it, double-click it (or its minus button) to remove it. The way between the places is found by a [Valhalla](https://valhalla.github.io/valhalla/) server on OpenStreetMap roads, for a car, a motorbike, a bicycle, a walk, a truck or a bus, or **Straight lines** with no router at all. **Reverse** goes the other way and **Clear** starts again. The last route is kept and is there at the next launch, with no request to the router. The public server of the OpenStreetMap community is the default; it is shared and asks for light use, so for heavy use or offline work set the address of your own server in Settings → Location.
- **Play.** **Play** sends a position every second (0.5, 2 or 5 seconds in **Options**), with the speed, and on Android the height, so the app sees a device that moves, and **Pause**, **Resume**, **Stop** and the slider (drag to go anywhere on the route, the device follows at once) work as on a player. **Fixed** speed is in km/h, with presets from a walk to a motorway; **Road speeds** uses the pace of each road that the router estimated, or **Recorded** the pace of a GPX file. **Faster** plays the route 0.25 to 100 times as fast (and tells the device the speed it would then have). **Repeat** can play it once, in a loop, or back and forth. The map keeps the device in view while it plays; drag the map to stop that.
- **GPX.** **Import…** (or drop a `.gpx` file on the panel) plays the longest track or route of a file, with the times, heights and speeds it recorded: the device stops where the recording stopped and goes as fast as it went. A file of waypoints only becomes a route for the router to find. Each imported file is kept in a **history** (the newest first; right-click to rename, show in Finder or remove) and a route drawn here can be kept in it too with **Save…**; **Export…** writes the route as a GPX file. The same file imported twice is kept once.
- **Options.** **GPS noise** makes each position a little wrong the way a receiver is, a drifting error of 3 to 50 metres; **Altitude** is the height for what has none.

What a device is told. An iOS simulator takes a latitude and a longitude only (`simctl location set`): an app reads no speed or heading from it, and works them out from the moves if it needs them. An Android emulator is also given the height and the speed (`emu geo fix`); the emulator makes the heading from the moves. Playing needs `xcrun` or the Android SDK as the other tools do, and the map and routes need the network (the map tiles, the router, the search).

MCP: `play_route` (waypoints or a GPX file, profile, speed, speed factor, repeat) and `route_playback` (status, pause, resume, stop, seek, speed). Their route is the one of the Location tool.

### AI assistants (MCP)

Deckhand can be driven by an AI assistant through the [Model Context Protocol](https://modelcontextprotocol.io). It is off by default: **Settings → MCP → Let AI assistants drive devices** starts a server on `http://127.0.0.1:8765/mcp` (the port can be changed). It listens on this Mac only, and every request needs the token shown in the same tab (`Authorization: Bearer <token>`); requests whose Host or Origin is not `127.0.0.1` or `localhost` are refused, so a web page cannot reach it. **New Token…** ends every connection that uses the old one.

Connect a client from the same tab: pick the assistant (Claude Code, Codex, opencode, Gemini CLI, Cursor, VS Code or Claude Desktop) and **Copy** gives the command or the file entry for it, with the token, and the tab says where it goes. For Claude Code that is

```bash
claude mcp add --scope user --transport http deckhand http://127.0.0.1:8765/mcp --header "Authorization: Bearer <token>"
```

`--scope user` makes Deckhand available in every project; leave it out for the current one. Any other client that speaks Streamable HTTP takes the same address and `Authorization` header; one that only speaks stdio goes through `mcp-remote`: `npx -y mcp-remote http://127.0.0.1:8765/mcp --header "Authorization: Bearer <token>"`.

The server is part of the app and works on the same devices and models as the window: a device an assistant boots, a capture it starts or a recording it makes shows there, and the other way round. Deckhand has to be running.

| Area | Tools |
| --- | --- |
| Devices | `list_devices`, `device_start` (headless unless a window is asked for, or cold boot; waits until the device has booted), `device_restart` (stops a simulator or emulator and starts it again from its saved state, in the mode it ran in; waits until it is ready), `device_info` (name, identifiers, system and what the device reports of itself), `device_stop`, `device_erase` |
| Screen | `screenshot`, `ui_tree`, `view_tree` (the real views with classes), `attach_view_inspector` (Android), `accessibility_audit`, `view_properties`, `set_view_property`, `reset_view_properties` (apps with the inspector), `tap`, `tap_element`, `swipe` (with `hold_ms` it presses first and drags after: moves an icon, reorders a list, starts a drag and drop; Android holds for its long-press time, about half a second), `type_text`, `press_key`, `rotate` |
| Apps | `list_apps`, `launch_app`, `stop_app`, `relaunch_app`, `install_app`, `uninstall_app`, `clear_app_data`, `open_url`, `share_to_app`, `send_file` |
| Environment | `set_location`, `clear_location`, `play_route`, `route_playback`, `set_appearance`, `set_text_size`, `set_status_bar`, `keep_awake`, `set_animations`, `set_soft_keyboard`, `set_accessibility`, `accessibility_settings`, `set_show_taps`, `reboot`, `start_recording`, `stop_recording`, `make_gif`, `adb_shell` |
| Services | `current_app`, `send_notification`, `app_permissions`, `set_app_permission`, `set_app_language`, `set_battery`, `emulator_sms`, `emulator_call`, `biometric` |
| Design | `display_info`, `pick_color`, `measure` |
| Flows | `flow_record_start`, `flow_record_stop`, `flow_steps`, `flow_export`, `flow_import`, `flow_replay` |
| App data | `app_files`, `app_file_read`, `app_file_save`, `app_file_upload`, `app_file_delete`, `app_preferences`, `set_app_preference`, `delete_app_preference`, `app_databases`, `query_app_database`, `execute_app_database` |
| Waiting | `wait_for_element`, `wait_for_idle`, `tap_view`, `get_crashes` |
| Logs | `get_logs` (last lines of the device log, with level, text and app filters) |
| Network | `network_start`, `network_stop`, `network_requests`, `network_request` (headers and decoded bodies), `network_clear`, `network_conditions`, `network_radios` (switch an Android device's Wi-Fi, mobile data, Bluetooth, NFC or airplane mode, or report them), `network_repair` (bring an emulator's internet back without a restart), `network_repeat`, and the rules `network_mock`, `network_block`, `network_delay`, `network_map_local`, `network_rules`, `network_set_rule`, `network_remove_rule` |
| App tools | `app_tools`, `app_call`, `app_events` (functions inside a development build of an app that connects to Deckhand) |
| Sharing | `received_from_devices` (what devices shared to the Mac), `shared_folders` (the Mac folders devices can open); `send_file` and `share_to_app` put something on a device, and `share_to_app` with `com.deckhand.helper` shares from an Android device to the Mac |
| Camera | `camera_start`, `camera_stop` (iOS simulators), `set_emulator_camera`, `set_virtual_scene_image` (Android emulators) |
| APK library | `apk_library_list`, `apk_library_add`, `apk_library_install`, `apk_library_remove` |

**What the AI did, and your hand on it.** The **AI** tab of the bottom panel (⌥⌘7) lists every call as it happens: the tool, what it was asked, whether it worked, how long it took and the error when it did not. **Pause AI** refuses everything an assistant asks until you resume. **Read-only** (the shield menu, or Settings › MCP) lets it look (screenshots, trees, logs) and refuses what changes anything; **Allow destructive tools** off refuses erase, uninstall, clear data and `adb_shell`. A refused call comes back to the model with the reason, so it can tell you. The pause is not kept across launches; the two limits are.

For flows that do not flake: `wait_for_element` waits for an element to appear or to go (with `timeout_seconds` 0 it is an assertion), `wait_for_idle` waits until the screen stops changing, `tap_view` taps a view by its `@address`, and `get_crashes` gives the exception and the top of the stack of the app's latest crashes (iOS simulator reports, Android crash buffer and ANRs).

Every tool takes a `device` (id, serial, name or a part of the name; left out, the only running device). **Coordinates are pixels of the screenshot**: `screenshot` says its size, `ui_tree` lists each element with its centre in the same space, and `tap`, `swipe` and `tap_element` use it, on iOS and Android alike. `ui_tree` reads the accessibility tree of an iOS simulator through Baguette (`baguette describe-ui`) and Android's uiautomator; a real iPhone cannot be read. On a simulator, touch, swipe, keys and typing need Baguette too, like the mirror; a real iPhone cannot be touched at all. Android types ASCII only through `adb`.

An assistant can do anything a person can do here, including `adb shell`, erase and uninstall. The tools say so in their annotations (read-only, destructive), so clients that ask before a destructive call will; the token is what keeps everyone else out.

### Physical devices

Shown in their own section of the sidebar (Settings → Physical devices turns it off). **Keep awake** (the Tools card of an iPhone, and the MCP tool `keep_awake`) keeps a phone from locking while you or an assistant work on it: Deckhand presses Shift on it every 20 seconds, which types nothing and counts as someone being there, until the time is up (30 minutes) or you let it lock again. Settings → Physical devices sets the interval (5 to 300 seconds, shorter than the phone's Auto-Lock delay) and the time. It needs a Baguette that has keys for phones and takes the Shift key on its own ([tddworks/baguette#222](https://github.com/tddworks/baguette/pull/222)), and it cannot unlock a phone that has locked already: that takes its passcode. The phone's Auto-Lock setting is not changed. A phone is not started, stopped or erased from here, and has no emulator console, so what is offered is what a real device can do. What follows is exactly that.

**Before anything works**

- **Android phone:** turn on *USB debugging* (Developer options) and accept the prompt on the phone; a phone on Wi-Fi works once `adb connect` has it (its serial is `ip:port`); it says *Wi-Fi* under its name, and **Disconnect** in its ⋯ or right-click menu ends the connection (the phone may connect again by itself). A phone that is on the cable and on Wi-Fi at once is listed twice, once for each. A phone that says *Unauthorized* has not accepted the prompt, and one that says *Offline* needs its cable again.
- **iPhone or iPad:** pair it with this Mac (plug it in, tap *Trust*), turn on *Developer Mode* (Settings › Privacy & Security), and have Xcode 27 or later installed: Deckhand drives the phone through `xcrun devicectl`. The list comes from `xcrun devicectl` and, when Baguette is installed, from `baguette list` too, so a phone that only Baguette sees still shows (its apps, install and screenshots need `devicectl`, which then says why). A phone that is not paired, or that CoreDevice cannot reach (locked, asleep, a loose cable), is listed as unavailable with the reason, and a command that fails for that reason says to unlock the phone and check the cable. Some commands need the phone unlocked.

**The screen**

| | Android phone | iPhone or iPad |
| --- | --- | --- |
| Picture | scrcpy at full speed (`brew install scrcpy`), else `adb` screen recording | Baguette's live stream of the phone (up to 60 fps; the phone shows that the Mac is watching); without Baguette, or when it cannot, the screen as a USB capture device (camera access for Deckhand in Privacy & Security), and with no cable a screenshot every moment |
| Touch, swipe | yes (scrcpy; without it `adb input`, one finger) | yes, with Baguette: touches and swipes (an edge swipe from the bottom goes Home) through CoreDevice. The phone has to be unlocked, awake, on a cable, with its developer disk image mounted (Xcode does it, or `xcrun devicectl device info ddiServices --device <udid>`) |
| Keys, typing, buttons, clipboard | yes | no buttons: Home, App Switcher and the others are the swipes of the strip under the mirror. **Typing** goes through a Baguette that has keys for phones (Baguette's `type` and `key` on a phone, through the same CoreDevice service as its touches; [tddworks/baguette#216](https://github.com/tddworks/baguette/issues/216)): the phone takes the keys as a hardware keyboard's, instantly, with a field in focus and no keyboard to read, and **Return, Backspace, Tab, Escape and the arrows** work too (in the mirror, Shift selects, Option moves by a word and ⌘ goes to the start or end of the line or text, and ⌘A, ⌘C, ⌘X, ⌘Z and ⇧⌘Z are the phone's edit shortcuts; ⌘C copies on the phone, not to the Mac). The phone turns the keys into characters with the layout of its hardware keyboard setting (Settings, General, Keyboard, Hardware Keyboard), which follows its region: a French phone reads `w` as `z`. **Settings › Physical devices › Keyboard layout of iPhones** tells Deckhand which one (Automatic follows this Mac's region; US and French AZERTY are there). With the Baguette of Homebrew, which gives a phone touches only, typing touches the keys of the phone's on-screen keyboard instead, which has to be up with a field in focus: what you type in the mirror, `type_text` and `press_key` for Return and Backspace (the keyboard is read once, two or three seconds, then each key is a touch; the keys are found by what they are, not by the language of the phone). A capital touches Shift first; after a sentence's end or a new line the keyboard is read again, since the phone may have put Shift down itself; a character the letters do not have (digits, a full stop) goes through the numbers layer, which costs a read each way. ⌘V, and what the keys do not have (an emoji), paste instead (the text goes on the phone's pasteboard, the field is held until its menu shows and Paste is tapped: about five seconds, found by its label in the phone's language, and the phone may ask to allow the paste). The strip under the mirror has Home, App Switcher, Notifications and Control Center, which are swipes from the edges of the screen (it is no use on an iPhone with a Home button), and Screenshot and the recording in its menu |
| Rotate | yes | no: `devicectl` answers a turn with success and the phone stays as its sensors hold it, so turn the phone by hand |

**The tools**

| Tool | Android phone | iPhone or iPad |
| --- | --- | --- |
| Apps | list, launch, stop, clear data, uninstall | list, launch, stop, uninstall |
| Install | `.apk`, `.apkm`, `.xapk`, `.apks`, `.aab`, a link, the APK Library | a signed `.ipa` or `.app`, or an archive with one, a link |
| Open URL | yes | yes |
| Share to an app | yes | no |
| Location | no (an Android phone lets only an app that is its mock-location app do it) | yes (`devicectl device simulate location`; Clear Location puts the real one back) |
| Display | dark and light, rotate, animations, show taps (a dot in the mirror, and the system's dots for a finger) | dark and light, rotate |
| Network | slow down, capture and decode through Deckhand's proxy, with the helper app and its VPN | slow down and capture once the phone's Wi-Fi proxy points at Deckhand (the steps are shown; the certificate is installed by hand) |
| Notifications, permissions, language | yes | no |
| Capture | screenshot, recording (MP4, three minutes at a time), GIF | screenshot, recording (`.mov`) |
| Tools | logs, shell, scrcpy, reboot | reboot |
| Flows, views, app data (debuggable apps) | yes | no |
| Design (mock-up, grid) | yes | the tile is there; it was made for simulators and emulators and is not tried on a phone |
| Camera, battery, SMS and calls, Face ID | no (an emulator has them) | no |

**What an assistant can do** (MCP): everything the tables give: `screenshot`, `ui_tree` (an iPhone's accessibility tree, through Baguette, in a couple of seconds), `tap`, `tap_element`, `swipe`, `install_app`, `launch_app`, `stop_app`, `open_url`, `set_appearance`, `set_location`, `reboot`, recordings; on an Android phone also `type_text`, `press_key`, `rotate`, `adb_shell`, logs and network capture. `type_text` types on an iPhone's keyboard, and `press_key` takes Return and Backspace there (see above); the other keys and `rotate` do not work on it: it takes touches only.

**Limits worth knowing.** Not every iPhone can do everything `devicectl` offers: an iPhone 12 cannot simulate its status bar, for instance, and a tool the phone lacks says so (“This phone does not support …”). A simulated location stays on an iPhone until you clear it with Clear Location, so clear it before you put the phone down. Reboot restarts a real phone. Nothing erases or starts a phone from Deckhand, on purpose.

### Install links

`expo-orbit:///download?url=https://…` and `deckhand://install?url=https://…` open the window with a confirmation sheet listing the running devices that can take the build (`.apk`, `.apkm`, `.xapk`, `.apks` or `.aab` for Android, `.tar.gz` for simulators, `.ipa` for iPhones). Each has a box (simulators and emulators are ticked, an iPhone or a phone on a cable is not), so one link can go to several devices; nothing is downloaded until you press **Download & Install**, which closes the sheet and installs on every ticked device at once, with a banner over the window for how it goes. `deckhand://hub` just opens the window. Expo Orbit registers the same `expo-orbit` scheme; choose who gets the links in Settings → Install links.

### Android hardware options

When creating an emulator, **Advanced options** sets memory, CPU cores, internal storage, SD card, VM heap, screen density, graphics mode (new emulators get Hardware in their `config.ini` unless you pick another mode; Automatic draws in software when the emulator starts without a window, which is slow), device frame (bezel), hardware keyboard, cold-boot behaviour, cameras and orientation. They are written to the AVD's `config.ini`. The same form is under **Manage → Device → Edit Hardware…** for stopped emulators.

### Launch options (Android)

In **Settings → Emulator launch**:

- **Start without sound** adds `-no-audio` to every start, cold boot and wipe. The device menu then offers **Start with Sound** for a single launch; with the option off it offers **Start without Sound**.
- **Draw with the Mac's GPU** (on by default) adds `-gpu host` to every start, cold boot and wipe. The emulator's own automatic mode draws on the CPU when it starts without a window, which is slow and choppy. It overrides each emulator's Graphics option; turn it off to keep theirs. A `-gpu` typed in Extra arguments wins over it.
- **Extra arguments** are appended to every launch, e.g. `-gpu host -no-boot-anim`.

### Virtual devices

The **+** button in each section creates a device. iOS uses the installed runtimes and device types; Android uses the system images already installed in your SDK together with `avdmanager` (found under `cmdline-tools`, run with Android Studio's bundled Java when `JAVA_HOME` is not set). Rename, clone and delete live under **Manage… → Device** and require the device to be stopped.

| Action | iOS | Android |
| --- | --- | --- |
| Start | `simctl boot` + opens the simulator host app | `emulator -avd` |
| Stop | `simctl shutdown` | `adb emu kill` |
| Cold Boot | shutdown → boot | restart with `-no-snapshot-load` |
| Erase / Wipe | `simctl erase` | restart with `-wipe-data` |

## Architecture

All device logic lives in `DeckhandCore`, a local Swift package with full unit test coverage (parsers and services tested against real CLI output fixtures). The app target contains only SwiftUI views.

```bash
cd DeckhandCore
swift test
```

## Menu bar icon

Click it for the device popover. Right-click (or control-click) it for a menu: **Open Deckhand**, the running simulators and emulators (choose one to open the window on it), **Refresh Devices**, **Settings…**, **About Deckhand** and **Quit Deckhand**.

The icon shows when something is running: the phone gets radio waves, and the number of running simulators and emulators appears beside it. It follows the menu bar's own tint, so it looks right on any wallpaper. **Settings → General → Menu bar** switches the number off or turns the indicator off. With the indicator on, Deckhand checks the device list every 5 seconds in the background even when the popover is closed; with it off, only while the popover is open.

### The popover

It follows the system's own menus: a round badge per device, filled green while it is running, controls under the pointer, and Settings and Quit as menu rows. **Click** a device to open it, **double-click** to open it the other way. By default a click opens it in the Deckhand window (a stopped device is started headless first) and a double-click in the Simulator app or the emulator's own window (a stopped device is started with it). **Settings → General → Menu bar → Clicking a device in the popover opens** swaps the two. Everything else a device can do is in its **…** menu, including **Manage…**.

## Optional tools

scrcpy, Baguette, bundletool and ffmpeg are open source programs that Deckhand uses when they are installed. **Settings › Tools** lists them: whether each is on this Mac, its version, where it is and what it gives you. A tool that is missing has **Install in Terminal**, which runs `brew install` in the terminal chosen in Settings › General (Homebrew's own output is what you read, and Deckhand reads the list again when you come back); **Copy** gives the command to run yourself. A tool older than Deckhand needs (Baguette before 0.6) says so and has **Update in Terminal** (`brew upgrade`). Deckhand does not check for newer releases and makes no network call for this: it only looks at the programs on the Mac. **Locate…** points Deckhand at a copy that is not in `/opt/homebrew/bin` or `/usr/local/bin` (**Use the Default** forgets it); `DECKHAND_BAGUETTE` still names a Baguette of your own build and wins over Homebrew's.

When you ask for something that needs a tool that is missing, a **How to install** (or **Install …**) button opens a popover with what the tool gives you, a link to its project and the `brew install` command to copy. A real iPhone mirrored with a Baguette that has no keys for phones touches the on-screen keyboard to type, and its **More** menu offers **Type instantly: update Baguette…**. Android still mirrors without scrcpy, through adb, and a simulator is view-only without Baguette.

## FAQ

**No iOS simulators listed?** Make sure Xcode is installed and `xcrun simctl list devices` works in a terminal.

**No Android emulators listed?** Deckhand looks for the SDK at `$ANDROID_HOME`, `$ANDROID_SDK_ROOT`, then `~/Library/Android/sdk`. Set the path manually in Settings if yours lives elsewhere.

**A device stays "Booting…" for a while?** Android emulators take 30-60 s to register with `adb` after launch. The dot turns green as soon as the device reports in.

**Does it phone home?** No. Deckhand makes no network requests of its own; the only download is the one you trigger with *Install App → URL*.
