# adb latency benchmark

Measures what mounting an Android device on macOS is made of, at the adb protocol level: the latency of the
operations a Finder volume turns into — stat, listing, small reads, ranged reads (what QuickLook and video
scrubbing ask for) and whole-file throughput — on an emulator, and on any phone plugged in, plus simulated
USB and Wi-Fi links when only an emulator is at hand.

It answers the question the mount design turns on, with numbers instead of guesses:

| operation | what it decides |
|---|---|
| warm stat | how fast Finder feels (it stats everything, constantly) |
| readdir-200 | folder opens |
| range-exec-socket vs range-recv-discard | whether a video can be scrubbed without downloading it |
| spawn-cli | what shelling out to `adb` per call would cost (the reason for a sync client, and later a device-side helper) |
| throughput | copying big files |
| finder-open-200 | the whole experience of opening a folder, end to end |

## Run it

```sh
cd Benchmarks/AdbLatency
./run-bench.sh                  # every attached device, plus simulated USB and Wi-Fi on emulators
./run-bench.sh emulator-5554    # one device
open results/report.html
```

Each run writes a json file of every sample to `results/`, and the report lands in
`results/report.html` and `results/report.md`.

## How it talks to the device

- The sync client speaks the adb `sync:` protocol through the adb server's socket (127.0.0.1:5037): the same
  frames `adb pull` sends, with no adb CLI process per operation. `probe --serial …` checks the framing against
  what `adb shell stat` reports.
- Ranged reads are compared three ways: streaming `RECV` and discarding bytes up to the window (what the sync
  protocol alone can do), `exec:` dd over the server socket (one device-side process, no CLI), and `adb
  exec-out` dd (the whole CLI). A device-side helper serving byte ranges, as Deckhand's bridge already can,
  would beat all three — that is the next step this benchmark is meant to justify.

## Simulated runs

No phone attached? `--rtt-ms 1` and `--rtt-ms 12 --bw-mibps 15` make an emulator behave like a phone on USB or
Wi-Fi: the round trip is added around every sync operation, the `sync:` handshake pays it once, and transfers
are throttled to the bandwidth. The protocol work and the bytes are real; the link is not. A real phone
benchmarked directly replaces these numbers — `run-bench.sh` picks up whatever is attached.

Sleeps quantize to roughly a millisecond, so the +1 ms USB profile lands nearer +2 ms per operation: read
simulated USB as the pessimistic end of a real cable, and plug in a phone before trusting either.

## What it does not measure

The mount layer itself (NFS, FSKit, File Provider) — that is the point: every layer would sit on the same
client and cache, so the numbers here are the floor all of them pay. Also not measured: MTP, and anything
root-only (`/data` without `run-as`).

## What MacDroid actually does (2.10, looked into the bundle)

Static look at `/Applications/MacDroid.app` — bundle inventory, entitlements, linked libraries, strings and
Swift symbol names. Three surfaces, one device layer:

- **KFS.framework is a user-space NFS v3 server.** It registers `MOUNT_PROGRAM`/`NFS_PROGRAM` V3 over TCP, and
  the app runs it on `127.0.0.1` port 49999; the binary contains the literal command
  `mount_nfs -o tcp,port=49999 127.0.0.1:/ <mountpoint>` — the classic "connect as drive" mode is a loopback
  NFS mount, raised with an administrator prompt (" with administrator privileges", "script unmount:").
- **MountProvider.macdroid.appex is the modern default:** a `com.apple.fileprovider-nonui` extension (Finder
  sidebar, materialized files, pin/unpin/evict, badges). It serves Finder through an XPC protocol to the main
  app — `folderContent:page:` (paged listing), `fetchContentsFor:` (whole files) and, crucially,
  `fetchPartialContentsFor:version:range:alignment:` (ranged reads, so QuickLook does not download a whole
  video) plus `fetchThumbnailWithIdentifier:` (thumbnails made in-app with CGImage). Their FinderSync
  extension does the context menus on the mounted volume. The app even drops a `.ql_disablethumbnails` file
  to stop macOS's thumbnail agent from hammering the mount.
- **The device layer is the adb CLI** (a bundled `adb`, plus `adb pair`/`tcpip` for Wi-Fi, plus `libmtp` over
  `libusb` for MTP without USB debugging) — no device-side helper, so every ranged read pays what our
  `range-exec-cli` row measures (~100 ms), and file data rides `pull`/`push`. Deckhand's sync-socket client
  (the `range-exec-socket` row, ~10× cheaper) and a bridge helper with byte ranges would beat that floor.

So the earlier guess was right: loopback NFS for the drive, and a File Provider with ranged fetch and
thumbnails where macOS integration matters. MacDroid also carries macfuse support strings
(`kGMUserFileSystemDidMount`), so an old FUSE path is in there too.
