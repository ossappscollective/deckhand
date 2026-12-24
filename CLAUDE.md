# Deckhand

A native SwiftUI macOS menu bar and hub app for iOS Simulators, Android Emulators and physical devices. `DeckhandCore/` is a Swift package (logic and tests); `Deckhand/` is the app target (views, AppKit glue). The Xcode project uses a folder-synced group, so new files are picked up automatically.

## Commits

Release notes and the version history are built from commit messages, so every commit is a semantic (Conventional Commits) one:

```
<type>: <what changed, lower case, no full stop>

<why, and what it replaces; wrap at about 100 columns>

Co-Authored-By: Claude Sonnet 5.5 <noreply@anthropic.com>
```

| type | use for | in the release notes |
|---|---|---|
| `feat` | something a user can do or see that they could not before | Added |
| `fix` | a bug a user could hit, and a regression | Fixed |
| `perf` | the same behaviour, faster or lighter | Changed |
| `refactor` | structure only, no behaviour change | left out |
| `docs` | README, guide, site, CHANGELOG only | left out |
| `test` | tests only | left out |
| `ci` | workflows and `.github/scripts` | left out |
| `build`, `chore` | project files, dependencies, version bumps (`chore(release)` and `chore(cask)` come from the release workflow) | left out |

- One subject line per change, written for the person reading the release notes: say what the user gets (`feat: network capture belongs to each device`), not which file changed.
- A breaking change gets `!` after the type (`feat!:`) and says what to do in the body.
- Keep commits atomic: one change each, with its own docs and tests. Do not mix a fix with an unrelated feature.
- Use `/usr/bin/git` (a hook rewrites plain `git` in worktree sessions).
- Pushes to GitHub over SSH often time out: retry (`perl -e 'alarm 40; exec @ARGV' /usr/bin/git push`) and compare `HEAD` with `origin/main`. The release workflow pushes `chore(release)` and `chore(cask)` commits to `main`, so `git pull --rebase` before pushing.

## Docs go with the feature

A user-visible change also updates, in the same commit: `CHANGELOG.md` (under `## [Unreleased]`, `### Added`, `### Changed` or `### Fixed`, one line each, written for users), `docs/guide.md`, and `README.md` or `site/` when the feature list changes. The release uses the CHANGELOG section of the new version when there is one, and GitHub's generated notes otherwise.

## Build and test

- Core tests: `swift test --package-path DeckhandCore` (wrap in `perl -e 'alarm 900; exec @ARGV' …`; there is no `timeout` on macOS). A few real-network proxy tests are flaky on their own (about 1 run in 10).
- App: `xcodebuild -project Deckhand.xcodeproj -scheme Deckhand -configuration Debug -derivedDataPath /private/tmp/dhderived build`. Relaunch with `pkill -TERM -f "^/private/tmp/dhderived/Build/Products/Debug/Deckhand.app/Contents/MacOS/Deckhand"; sleep 2; open /private/tmp/dhderived/Build/Products/Debug/Deckhand.app`.
- Never start a second Deckhand while the user's own is running: it reaps the other instance's helpers. Do not open `deckhand://` links, which launch `/Applications/Deckhand.app`.
- Keep long SwiftUI modifier chains split into steps (`HubView.content`): one long chain made the release compiler fail with "unable to type-check this expression in reasonable time" on CI, though it built locally.
- The Android helper (`DeckhandHelper/`) is built by the release workflow. `Deckhand/DeckhandHelper.apk` is git-ignored: rebuild it with `DeckhandHelper/build.sh` after changing the helper, and bump `versionCode` there and `AndroidHelper.version` together. The helper is also the share target and the file picker place of every Android device: it connects out to `DeviceBridgeServer` (`Sharing/`, a unix socket per device joined by `adb reverse localabstract:deckhand-bridge`, a line of JSON and then the bytes; requests carry a token that `DeviceSharing` pushes with `am broadcast` to `ConfigureReceiver`). Change `MacLink.kt` and the server together.
- The iOS view inspector (`DeckhandInspector/inspector.m`, loaded into simulators) is built by the release workflow and CI. `Deckhand/DeckhandInspector.zip` is git-ignored: rebuild it with `DeckhandInspector/build.sh` after changing the library. It must not link UIKit (it is loaded into every process of the simulator), and the app carries it zipped because Xcode would link a bare `.dylib` in `Deckhand/` into the Mac app. A simulator's dyld wants the linker's own signature, and rejects a replaced library at the same path, so each version is copied to a path of its own (`InspectorDylib`).
- The iOS share app (`DeckhandShareIOS/`: a stub app, a Share extension and a File Provider extension, compiled with `swiftc` and put together by `DeckhandShareIOS/build.sh`, no Xcode project; CI and the release workflow run it) goes zipped into the git-ignored `Deckhand/DeckhandShareIOS.zip`, and `DeviceSharing`/`IOSShareApp` install it on running simulators with `simctl install` and start it once with `--register`. The extensions speak the bridge protocol over a unix socket whose place and token are in `~/Library/Application Support/Deckhand/Sharing/ios.json` (`Link.swift`, same messages as `MacLink.kt` and `DeviceBridgeServer`). UIKit apps built with the iOS 27 SDK need the scene life cycle. iOS keeps a new Share extension and a new Files location off until the user turns them on. The Files extension is the older `NSFileProviderExtension` (app group `group.com.deckhand.share`, in `Info/Files.entitlements`), not the replicated one: the simulator's fileproviderd fails to create the items of a replicated extension ("cannotSetMetadata") and the Files app stays empty.
- The Android view inspector (`DeckhandInspectorAndroid/`: Java in `java/`, a few lines of C++ in `agent/`) is built by `DeckhandInspectorAndroid/build.sh` (SDK with NDK and build-tools, no Gradle; CI and the release workflow run it), into the git-ignored `Deckhand/DeckhandAndroidInspector.zip`, which also carries `hierarchy.dex` (`java/com/deckhand/hierarchy`): the screen reader `AndroidHierarchy` runs on a device with `app_process` while a flow is recorded or played (it keeps UI automation connected, answers `dump` in milliseconds, and ends with its input; only one program can hold UI automation at a time). Deckhand attaches it to a running debuggable app with `cmd activity attach-agent`; it connects out through `adb reverse localabstract:deckhand-inspector localfilesystem:<per-device socket>`. It speaks the same messages as the iOS library (see both for the protocol); change both together. `dumpsys activity top` does not reliably list the app in front: the views come from `dumpsys activity <package>` of the foreground package.
- Android devices as drives (an emulator or phone mounted on the Mac over adb, as a drive or as a Finder location). The layers are SwiftPM targets of `DeckhandCore/`: `DriveKit` (the `DeviceFileSystem` contract, `CachedDeviceFileSystem`), `DriveAdb` (adb sync client), `DriveNFS` (XDR, RPC, MOUNT and NFS v3 server on 127.0.0.1, write-back staging, `NFSMount`), `DriveProvider` (File Provider logic) and `DeckhandCore/Drive` (mount lifecycle, registry, watchdog, view model); the app side is `Deckhand/Drive`, and `DeckhandFileProvider/` is the extension. Tests are `DriveNFSTests`, `DriveAdbTests`, `DriveProviderTests` and `DeckhandCoreTests/Drive*`; they must leave no temp folder, thread or socket behind.
  - **Hard rule: never stop, kill or let the process end under a live NFS mount.** The in-kernel client panicked this Mac when a server was killed during a write to its loopback mount. A mount always has a live server: the unmount comes first and the server stops after it (`DriveMount`), and nothing unmounts or deletes a mount that is not ours. Never run `mount_nfs`, `umount` or `diskutil` on an NFS volume from a test or an agent session; the only code that mounts is `DriveNFSTests/LiveMountTests`, off unless `DECKHAND_LIVE_MOUNT=1` and `DECKHAND_LIVE_MOUNT_ACK_PANIC_RISK=1` are set. To try the server against a real NFS client use a Linux one in a container (`Benchmarks/NFSHarness`, dev only, see its README).
  - Live device tests are off by default: `DriveAdbTests/LiveDeviceTests` needs `DECKHAND_LIVE_SERIAL`, `DriveProviderTests/LiveDeviceTests` needs `DECKHAND_LIVE_DRIVE=1` and `-Xswiftc -DLIVE_ADB`. They write only below `/sdcard/deckhand-drive-test/`.
  - `Shared/DriveProviderXPC.swift` (the XPC contract of app and extension) is compiled into both targets: a class missing from an interface's allowed classes builds but traps when macOS starts the extension, so run `sh DeckhandFileProvider/SelfTest/run.sh` after changing it. The extension's `MARKETING_VERSION` and `CURRENT_PROJECT_VERSION` must equal the app's, each on its own line in `project.pbxproj` (`release.yml` sets them with `sed`). `.github/scripts/check-bundle.sh Deckhand.app` checks the built app (CI and the release run it).
