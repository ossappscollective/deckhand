# Changelog

All notable changes to Deckhand are documented here.

## [Unreleased]

### Added

- **Network rules and repeating a request**: right-click a request in the Network panel → **Rule from This Request** to answer matching requests with a response of your own (**Mock Response…**, prefilled from the real one), with a file on your Mac, **Delay** them or **Block** them as a dropped connection does, or open **Rules** in the panel header to add, edit, switch and remove them (a `*` in the address stands for any text; a rule can be limited to one method; the first match wins; rules are kept between launches and only touch the devices being captured). A request that a rule answered carries a wand in the list. **Repeat** sends a request again, and **Edit and Repeat…** changes its method, address, headers or body first; the answer is added to the list. MCP gets `network_mock`, `network_block`, `network_delay`, `network_map_local`, `network_rules`, `network_set_rule`, `network_remove_rule` and `network_repeat`, so an assistant can test an error state or a slow endpoint by itself
- **AI activity and limits**: an AI tab in the bottom panel (⌥⌘6) lists every call an assistant makes through MCP as it happens (the tool, what was asked, whether it worked, how long it took, and the error when not), with **Pause AI**, which refuses everything until resumed, and limits: **read-only** (it may look, not change anything) and **destructive tools off** (erase, uninstall, clear data, shell). The same two limits are in Settings › MCP. A refused call says why, in words the model reads
- MCP tools for reliable flows: `wait_for_element` (present or absent, with a timeout; 0 makes it an assertion), `wait_for_idle` (until the screen stops changing), `tap_view` (by the `@address` from `view_tree`) and `get_crashes` (iOS simulator crash reports, Android crash buffer and ANRs, with the top of the stack)
- **Accessibility audit** in the Views panel (Tree | Audit): lists controls that can be touched but have no label, so VoiceOver or TalkBack says nothing for them, and touch targets under 44 pt (iOS) or 48 dp (Android), with the size in the platform's unit. A control is named by its own text or by text inside it, and a control inside an unlabelled one is not a second finding. Click a finding to select the view and outline it on the mirror. Labels need the tree with text (an iOS simulator, or an Android app with the inspector); the device's own dump checks sizes only. MCP gets `accessibility_audit`
- **View inspector for Android**: the Views panel offers **Attach to <package>** for a debuggable app that is running (a debug build of your own app, or any app on a debuggable image), with no change to the app and nothing installed: Deckhand has the app load a small agent with `cmd activity attach-agent`, which loads the inspector. Every view then has its text, and the detail column lists its properties (visibility, alpha, size, translation, scale, rotation, background, text, text colour and size, and more) and changes them live; Hide / Show, Reset View and Reset All as on iOS. It ends when the app's process does. MCP gets `attach_view_inspector`, and `view_properties`, `set_view_property` and `reset_view_properties` work on Android views. A release build cannot take it, and the Views panel says so
- Android: the Views panel and `view_tree` read the views of the app that is in front (`dumpsys activity <package>`), where `dumpsys activity top` could list other apps and not the one on the screen
- **View inspector for iOS simulators**: with the Views panel open, Deckhand loads a small library into the simulator (the way the virtual camera is loaded), and an app that starts from then on tells Deckhand its real view hierarchy: every `UIView` with its class, frame, alpha and state, where accessibility gave a few levels of generic elements. A banner offers to relaunch the app in front. The detail column lists the selected view's properties and changes them live in the app: hide or show it, alpha, frame, colours, corner radius, border, and the text, colour and size of labels, fields and buttons; Reset View and a header button put changes back. MCP gets `view_properties`, `set_view_property` and `reset_view_properties`, and `view_tree` shows the full hierarchy with an `@address` for each view. The library connects out to Deckhand over a private socket and is taken out of the simulator when the panel closes or Deckhand quits
- **Views panel**: a third tab beside Logs and Network (toolbar button or ⌥⌘5) shows the views of the app in front of the selected device as a tree that follows the screen. On Android these are the real views with their classes, ids, position, size and state (gone, invisible, clickable, focused), read from `dumpsys activity top`; on an iOS simulator it is the accessibility tree (needs Baguette). Selecting a view, or hovering it in the list, outlines it on the mirror; the crosshair button turns a click on the picture into picking a view instead of touching the device. Search by class, id or text, fold branches, copy a view's class, id, frame or path. MCP gets a `view_tree` tool with the same tree
- **MCP server** for AI assistants: Settings → MCP turns on a server (Streamable HTTP on `127.0.0.1`, protected by a token) that Claude Code, Cursor and other MCP clients use to drive simulators, emulators and phones. They can list, boot and stop devices, take screenshots, read the screen as elements (`ui_tree`: accessibility tree on iOS, uiautomator on Android) and tap an element by its label, swipe, type and press keys (touch on a simulator needs Baguette), install, launch and uninstall apps, open URLs and deep links, set the location, appearance and text size, read the device log, record and read network traffic with bodies, slow the network, give a simulator a camera, use the APK library, record the screen and run `adb shell`. The settings tab copies the `claude mcp add` command or a JSON config. What an assistant starts or captures shows in the window and the other way round
- **APK Library** for Android: drop `.apk`, `.apks`, `.apkm` or `.xapk` files on the library (sidebar → APK Library, or the APK Library section of an Android device's tools) and Deckhand keeps a copy, with the name, icon and version read from the build, so there is no need to download it again. The section of the focused emulator or phone lists the library, shows which apps are installed on it (and whether it is another version), and installs, updates, opens or uninstalls them in one click; another version of the same app is kept next to the first. Names and versions come from `aapt2` in the Android SDK's build-tools (bundles carry their own)
- A platform logo in the header of each pane and on the device chips of the log and network panels (Apple's for iOS, the Android robot's for Android), to tell the two apart when both are in the window; its tooltip says whether it is a simulator, an emulator or a phone
- Android: `.apkm` and `.xapk` bundles install like an `.apk`, from a drop on the window, Install App or a link (their split APKs are installed together with `adb install-multiple`)
- Settings → Mirror → **Keep the camera ready in the simulators shown**: the simulator camera library stays loaded in the simulators in the window, so apps that start from then on can use a camera you start afterwards with no restart. Off by default, because until a camera is started those apps see one that shows nothing instead of none
- The simulator camera offers itself: when an app in an iOS simulator looks for a camera and none is running (each time it opens its camera screen, not only the first), a banner over the mirror says which app and offers to start the camera (your webcam, or the last source you used) and relaunch the app so it sees it. Not Now closes it, and Don't Ask Again keeps it from coming back for that app until Deckhand quits. Starting the camera brings a second banner offering to restart the app, since an app only gets the camera when it starts: it restarts on confirmation (or says to close and reopen it when its bundle is unknown). A camera started by hand, or an app that was already open, brings the same offer
- When macOS has the camera switched off for Deckhand, starting a webcam shows an alert with a button that opens System Settings → Privacy & Security → Camera, instead of only a line of red text. The camera is no longer armed in the simulator before that is settled
- **Fit Window to Devices**, a button in the toolbar on the left of the title (beside the sidebar's button, so always in sight): the window takes the size of the pictures it shows, with no black margin beside or under them, or as big as the screen allows when they would not fit
- The sidebar of the Deckhand window shows a round Start/Stop button and the … menu of a device under the pointer, as the menu bar popover does (Start, Start with Window, Cold Boot, Erase, Screenshot, Recording, Appearance, Delete). A middle click on a pane, its header or its sidebar row takes the device off the view
- Several devices in the Deckhand window, up to four: ⌘-click (or shift-click) devices in the sidebar, or right-click → Add to the View. They sit side by side, stacked or two by two, and Automatic picks whichever makes the pictures biggest; Layout in the toolbar chooses the arrangement. Drag a pane's header onto another to swap them, or let Automatic reorder them (dragging by hand turns that off). Each pane has its own colour, header, buttons and progress; the focused pane (click it) takes the keyboard, the Device menu, and the tools, log and network panels
- Logs of several devices in one list: every device in the window streams into it, each line with a Device column (shown only when there are several) and a stripe in its pane's colour. Chips above the list show one device alone (click) or show or hide devices (⌘-click), and Clear asks which device's lines go
- Network requests of several devices in one list: every device in the window shows in it, each request with a Device column (shown only when there are several) and a stripe in its pane's colour. A chip for each device shows it alone (click) or shows or hides devices (⌘-click), and its record button captures that device (staging a device never starts capturing). Android devices each reach the proxy through a port of their own, so two emulators are told apart; the slowdown is per device too
- With several devices in the window, the tools column can act on all of them: a Focused / All switch applies Install App (each build goes to the devices it fits), Open URL, Location, Display & Developer, Network and Capture to every running device at once, with one message for the group that names what failed or was skipped. A file dropped on the window goes to all of them too. The switch returns to Focused when the devices in the window change
- A progress over the mirror for what takes a while: installing an app and copying or dropping files (the name, the device, and how many files are done when there are several), and stopping, restarting or erasing a device. With the mirror hidden, a small pill shows it in the corner
- The mirror's messages (Start, Starting, Retry, errors) stand on a dimmed layer, with large native buttons; Start and Start with Window are stacked
- The keys under the mirror are larger, and light up when pressed and for a moment after, so a quick click is seen. When the mirror is narrow, Rotate and Screenshot move into the More menu
- Slowing down a simulator or a phone starts capturing it by itself (it goes through Deckhand's proxy) and says so; setting it back to No Limit ends that capturing again, unless you started it yourself. Stopping the capture ends the slowdown. Android emulators are slowed by the emulator and need no capturing
- Network capture belongs to each device: switching device in the Network panel shows that device's own state (Capture or Stop), and a device you switched away from keeps capturing. The proxy runs while any device captures and stops with the last one; a device that stops ends only its own capture. A simulator that is not being captured is not recorded
- A red record button in the sidebar marks every device that is capturing; clicking it stops that device's capture
- The menu bar popover closes by itself when it opens the Deckhand window, a device or Settings, when it starts a device, and when you switch to another app (Command-Tab)
- Showing or hiding the sidebar, the mirror, the tools column or the log panel gives the window the width at which the pictures keep their size, so no black bars appear beside them (the height and the top-left corner stay), with one device or several. When the screen has no room for the wider window, the window stays and the pictures shrink to share it
- The window grows and shrinks together with the panels (the sidebar, the mirror, the tools column, the logs and network panels slide in and out) instead of after them
- With only a portrait picture in the window, dragging a corner keeps the picture's shape, smoothly; dragging an edge resizes freely, and so do landscape pictures and windows with panels
- Device → **Screenshot with Thumbnail** (⌃S): takes the screenshot and shows a thumbnail in the bottom-right corner, like macOS's own screenshot tool. It is not saved to the capture folder: the file is in a temporary folder (kept 3 days) and is for dragging into an app or folder. Swipe it to the right (or wait a few seconds) to send it away, click it to open the file, right-click for Save, Show in Finder, Copy and Move to Trash
- In the Deckhand window, Start boots a device headless (the mirror is its screen) and Start with Window opens the Simulator app or the emulator window as well
- Popover: **Start in Deckhand** (headless, opens the window on the device), **Start in Background** and **Start with Simulator/Emulator Window** in a device's **…** menu; the right-click menu has a **Start in Deckhand** list of the stopped devices
- Popover: click a device to open it, double-click to open it the other way (the Deckhand window, or the Simulator app or emulator window); Settings picks which one the click does
- The popover looks like the system's own menus: round device badges, controls on hover, menu rows for Settings and Quit
- Right-click (or control-click) the menu bar icon for a menu: open the Deckhand window, the running simulators and emulators (each opens the window on it), refresh, Settings, About and Quit
- The menu bar icon shows when a simulator or emulator is running: the phone gets radio waves and, if you like, the number of running devices. Settings → General → Menu bar turns it to icon only or off
- Homebrew: `brew tap ossappscollective/deckhand https://github.com/ossappscollective/deckhand`, then `brew install --cask deckhand`. The release workflow rewrites `Casks/deckhand.rb` for every release
- When an action needs scrcpy, Baguette or bundletool and it is not installed, Deckhand explains what it is for and opens a popover with a link to the project and the `brew install` command (in the mirror bar, the **…** menu, the camera section, the log panel and the notices)
- Network panel: capture and inspect the HTTP and HTTPS requests of iOS simulators and Android devices, with search (URL, headers, bodies, regex), method/status/app filters, headers, query parameters, request and response bodies, pretty JSON and image previews, timing, copy (URL, cURL, headers, bodies) and save response
- Built-in intercepting proxy in Swift with an on-the-fly certificate authority, and Set Up actions that trust the certificate and route the device (simulator keychain and macOS proxy, `adb reverse` and the Android proxy setting)
- Start Headless for emulators (`-no-window`) and simulators (the Simulator app stays closed), and Start and Start Headless buttons in the mirror of a stopped device
- Capturing stops by itself when the captured device stops
- Device and Panels menus with the Simulator's shortcuts (Home, App Switcher, Lock, rotate, dark mode, text size, screenshot, recording) for simulators and emulators
- Android rotation goes through the window manager (every app obeys it, and phones can rotate too) and the mirror follows the new size
- The mirror and the tools column share the window in proportion, with a draggable edge between them like Xcode's Device Hub; the window is never resized by Deckhand. The button strip keeps navigation, power, rotate and screenshot, the rest is in a **…** menu
- Rotating animates the picture; iOS simulators can be rotated too (through Baguette)
- Android rotation always locks the orientation and goes from a landscape back to portrait (a phone never turns upside down)
- Fixed: the scrcpy mirror died on the first rotation (the stream's session packet was read as video data)
- Network: slow the network down (Wi-Fi, LTE, 3G, Edge, Very Bad Network, Offline or custom): emulators through the emulator, simulators and phones through the proxy
- Network: a small Kotlin helper app (VPN) that points Android devices at the proxy; it connects when Deckhand starts capturing and disconnects when it stops, and shows its state
- Network: iPhones and iPads over Wi-Fi (the proxy listens on the network on request, `http://deckhand.proxy` serves the certificate), and a proxy port setting (automatic by default: 8899, or a free port when taken)
- Network: a host whose app rejected the Deckhand certificate is tunnelled afterwards instead of failing again
- Network: Android shows whether the certificate is trusted by every app (system store), could be (the image allows root) or cannot be (a Google Play image or production build), in the setup checklist, a dismissible banner and the helper app; the helper is updated on the device when Deckhand bundles a newer one
- Network: the Android system certificate is installed like HTTP Toolkit does, in the running apps and the zygotes, checked from the apps' point of view, and a failure is reported instead of silently falling back to the user store
- Network: the helper app has the Deckhand icon, is built in the release workflow and attached to the release, and replaces a copy signed with another key
- The log and network panels share their column, app filter and resize code
- Android: start without sound, as a global option (device menu then offers Start with Sound) and as a per-launch menu entry
- Android: extra emulator arguments applied to every start, cold boot and wipe
- Per-device tools for simulators and emulators: screenshot, screen recording, dark/light mode, open URL, install app (file, archive or URL), app list with launch/stop/uninstall, location, logs, shell, and platform extras
- Create, rename, clone (iOS) and delete simulators and Android virtual devices
- Release workflow that builds, signs, notarizes and publishes to GitHub (or uploads a build-only artifact)

- Deckhand window with a device sidebar, optional live mirror (Android via an in-app H.264 decoder, simulators via screenshots, USB iPhones via macOS capture) and a management column
- Android touch, swipe and key input from the mirror
- Physical Android and iOS devices: listing, install, apps, screenshot, logs and more
- Advanced options when creating an Android emulator (RAM, cores, storage, bezel, GPU, cameras, …) and an Edit Hardware form for existing ones
- `expo-orbit://` and `deckhand://install` links with an install confirmation
- 60 fps simulator mirror from Baguette's H.264 stream, with screenshot polling as the fallback
- Touch, keyboard and buttons for the simulator mirror through Baguette, healing Xcode 27's Device Hub input shadowing first
- Choose the terminal for Shell and Logs (Terminal, iTerm2, Ghostty, kitty, WezTerm, Alacritty, Warp or any other)
- Log panel in the Deckhand window: live logcat and simulator logs with search, regular expressions, level and app filters, pause, follow and copy, resizable or full height
- Log panel: foreground-app shortcut, a bounded app picker, per-device filters and configurable columns (reorder, resize, hide, shorter time)
- Log panel: following sticks to the end and stays put when you scroll up, multi-line selection with copy lines or messages, and a Settings → Logs buffer length
- Helper processes (log streams, mirrors, input sessions) are ended when Deckhand quits or is terminated, and the next launch reaps any a crashed run left behind
- Settings are split into General, Android and Mirror tabs so the window fits on screen
- Delete a device from its row menu, with confirmation
- scrcpy-server engine for the Android mirror (low latency, live touch and drag) with automatic fallback to `screenrecord`
- Install `.aab` and `.apks` on Android through bundletool
- The window shows a Dock icon while it is open
- Button to hide the tools panel; the window shrinks to the device screen
- Keyboard input and Cmd+C/X/A/V for the Android mirror, with automatic clipboard sync for Android (scrcpy) and simulators
- Drag and drop files and folders onto a device: install apps, add photos and videos to simulators, copy anything else to Android's Download folder or a simulator's Files app
- Virtual camera for iOS simulators (webcam, image or looping video), using Baguette's injected `VirtualCamera.dylib`, plus a Relaunch action for simulator apps

### Changed

- Android installs allow a version downgrade (`adb install -d`), so an older build from the APK Library replaces a newer one where Android permits it

- An iOS simulator's picture is taken from the simulator's own framebuffer (the surface Simulator and Device Hub draw from) and shown as it is, with no H.264 encoder, decoder or pipe in between, so it follows the simulator frame for frame. It needs the Xcode's private SimulatorKit, and falls back to Baguette's stream, then to screenshots, when that is not available
- The Android emulator's picture comes from the emulator's own screen stream instead of an H.264 encoder running inside the emulated device, which shared the emulator's CPU and made the picture stutter: moving things stay smooth, with no hiccups every few frames. Touch, keys and the clipboard still go through scrcpy (or adb when scrcpy is not installed), and an emulator without a gRPC server, or a phone, keeps the scrcpy and `screenrecord` engines
- Errors read better: the message over the mirror is white on red, wider and selectable, and an app that adb refuses to install says the reason ("Install failed: Downgrade detected: Update version code 86 is older than current 90") instead of repeating the command and the path
- Adding a device to the window makes the window bigger (wider, and taller when its header or stacking asks for it) so the devices already there keep their size, when the screen has room for it; when it has not, the window stays and the pictures shrink to share it, as before
- Settings → Emulator launch → **Draw with the Mac's GPU** (on by default) starts every emulator with `-gpu host`. An emulator started without a window otherwise draws on the CPU, which made the mirror slow and choppy; turn it off to use each emulator's own Graphics option
- New Android emulators are created with Graphics set to Hardware in their `config.ini`, so they draw with your Mac's GPU however they are started (Deckhand, an agent, a script, Android Studio). The automatic setting falls back to software rendering when the emulator runs without a window, which made the screen slow and choppy; change it under Advanced options, or under Manage → Device → Edit Hardware… for an existing emulator
- The headers of the log and the network panel no longer count lines or requests: the log says only when it is paused, and the network panel which port it listens on
- Renamed from BootBar to Deckhand (a fork of BootBar by Dipendra Sharma, still MIT): the app, the `DeckhandCore` package, the bundle id `com.ossappscollective.Deckhand`, the Android helper `com.deckhand.helper`, the `deckhand://` link scheme and `deckhand.proxy`. Settings and the certificate of the old name are not carried over

- Clicking a device opens its management page
- Settings are grouped into Android, emulator launch and capture sections

### Fixed

- **Relaunch** (Apps → ⋯) did nothing on an iOS simulator: the app is now terminated and started again, which the camera banner's Restart button relies on
- The sections of the tools column (Apps, Camera, Tools…) open and close from the whole title row, and from the whole card when closed, not only from the chevron
- The round Start button of a device in the menu bar popover starts it without a window of its own and shows it in the Deckhand window, as a click on the row does, instead of opening the emulator or Simulator window
- The screenshot picture of the simulator mirror (used without Baguette) is drawn at the full resolution of a Retina screen
- The simulator mirror allows Baguette a higher bitrate (24 Mbit/s instead of 8) for busy screens
- Dragging the home indicator of a simulator in the mirror works again: up for the home screen, up and hold for the app switcher (Deckhand marked only the first event of the drag as starting at the edge)
- The Android mirror starts again by itself when its stream drops (an adb restart, an emulator hiccup), with the last picture kept on screen, instead of showing Retry at once; Retry appears only after it fails five times in a minute. Starting scrcpy is quicker, and the adb engine restarts after a failed stream too
- Stopping a device no longer spins for ever when `adb` or `simctl` stops answering: the device lists give up on a command after 20 seconds (and the command is ended), show what did not answer, and keep the last list; stop, start and erase give up after two minutes
- With several devices in the window, a pane is as wide as its row of buttons needs and the picture is centred in it, so the buttons no longer spill over the next pane and the focus outline follows the pane
- The log and the request list show the focused device, whose filter and setup they are about: focusing a hidden pane shows its chip, and hiding the focused chip moves the focus to a device that shows
- The log and the request list follow their newest row again: reaching the end by scrolling takes hold of it, and the jump-to-end button now lands on the end even when the rows were not drawn yet


## [1.1] - 2026-09-16

### Added

- Menu bar panel listing iOS Simulators and Android Emulators with live state indicators
- Start, stop, cold boot, and erase/wipe actions per device
- Optimistic booting state while emulators register with adb
- Automatic simulator host quit when the last simulator stops
- Support for Xcode 27, which replaces Simulator.app with Device Hub, while keeping Xcode 26 and earlier working
- Android SDK auto-detection with manual override in Settings
- Light and dark mode panel
