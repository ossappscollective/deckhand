# Demo apps

A small shop app, once for the iOS Simulator and once for Android, to give Deckhand's log and network panels something to show. Both draw the same screen (a product list, Coupon, Refresh and Checkout) and do the same things:

| Action | Requests | Log lines |
|---|---|---|
| Load | `GET dummyjson.com/products` (200), then a thumbnail for each product | `Loaded 12 products` |
| Add (`+`) | `POST dummyjson.com/carts/add` (201) | `Added … , cart now N items`, `Cart saved on the server` |
| Coupon | `GET dummyjson.com/products/9999` (404) | warning: `Coupon SPRING is not valid` |
| Checkout | `PUT httpbin.org/status/500`, then `PUT httpbin.org/anything/checkout` (200) | errors: `PUT /checkout failed: HTTP 500`, `Retrying in 1s`; then `Order accepted` |
| Refresh | `GET dummyjson.com/products?limit=30&delay=1800` (slow) | `Refreshing the full catalogue` |

Every line starts with `[Shop]`, so one search in the log panel separates it from the system's own lines. The **Auto** switch loops through these actions by itself, three seconds apart. Launch with `-auto 1 -step N` (iOS) or `--ez auto true --ei step N` (Android) to start it at launch, N steps into the loop, so several devices do not move in lockstep.

The requests go to public HTTPS APIs, so the network panel has real traffic to decrypt. The Android app trusts user-installed certificates (`network_security_config.xml`), which is what lets Deckhand's proxy read its HTTPS on any emulator.

## iOS

```bash
demo/ios/build.sh                     # builds demo/ios/build/ShopDemo.app with swiftc, no Xcode project
xcrun simctl install booted demo/ios/build/ShopDemo.app
xcrun simctl launch booted dev.deckhand.shopdemo -auto 1
```

## Android

```bash
demo/android/build.sh                 # needs a JDK 17 or 21 and the Android SDK; writes demo/android/ShopDemo.apk
adb install -r demo/android/ShopDemo.apk
adb shell am start -n dev.deckhand.shopdemo/.MainActivity --ez auto true
```

Start the apps after **Capture** has started, or after the device was set up: the iOS app opens a new URL session for each request, so it follows the proxy whenever it starts, but an app that was already running keeps what it knew.

## The video

`demo/video/` is how the website's split view video was made: `record_demo.py` drives the Deckhand window with synthetic mouse events while `WindowRecorder.swift` films it with ScreenCaptureKit, and `make_video.py` masks, captions and encodes the take. They need the Accessibility and Screen Recording permissions, four demo devices running the apps above, and a Deckhand window that has nothing else in it. The recording Mac's other devices show in the sidebar: `make_video.py` paints over those rows, so check every frame of what it writes before publishing.
