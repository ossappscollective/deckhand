# App tools protocol

How an app connects to Deckhand's **app tools** channel (Settings › MCP › App tools), so that an assistant can call functions inside it with `app_tools` and `app_call`. It is the app ↔ daemon protocol version 1 of [agent-bridge](https://github.com/avas-app/agent-bridge): any client that speaks it works (an agent-bridge library for React Native, native iOS or Android, or your own for NativeScript, Flutter, a web page…). Deckhand's server was written from that description; this file says exactly what it does.

## Transport

- The app is the WebSocket client of `ws://<host>:<port>`, `8099` by default (Settings › MCP › App tools). Each text frame is one JSON object with a `type`. A binary frame is ignored.
- A receiver ignores a `type` it does not know, and fields it does not know.
- A frame is at most 16 MiB, and `hello` at most 64 KiB. At most 16 connections may wait for their `hello` at once (more are closed), and a connection that has not said hello within 10 seconds is closed.
- Deckhand pings every 5 seconds and drops an app that has not answered for 15 seconds.
- Reconnect with a growing wait (250 ms, doubling to 3 s) and send `hello` again. A call in flight when the socket drops fails; do not answer it later.

## Where an app dials

| Device | Address the app dials | How Deckhand knows the device |
| --- | --- | --- |
| iOS simulator | `127.0.0.1:8099` (the simulator shares the Mac's network) | `hello.device.udid`: the app sends `SIMULATOR_UDID` from its environment. An app that sends none (agent-bridge's own React Native and Swift clients) is looked up: the process that holds the other end of the connection (`lsof -iTCP:<port>`) and its path (`…/CoreSimulator/Devices/<UDID>/…`) say the simulator |
| Android emulator or phone on a cable | `127.0.0.1:8099` | Deckhand runs `adb -s <serial> reverse tcp:8099 tcp:<port of the device>` for every running Android device that is to be forwarded (the setting **Forward the port to Android devices with adb reverse**, which a device can override; checked every 6 seconds), and each such device has a listener of its own: an app that comes in by it is on that device. A device that is not forwarded gets no reverse, and the one Deckhand made is taken away |
| Android emulator, no reverse | `10.0.2.2:8099`: it reaches the main listener (the emulator maps the address to the Mac's loopback) | the connection comes from the emulator's own process (`qemu-system-… -avd <AVD> [-port <n>]`, found with `lsof -iTCP:<port>` and `ps`): the AVD (the id of the device in Deckhand) or the serial binds the app to its device |
| Android phone, no reverse | `<address of this Mac>:8099` | none (a phone's connection comes from the network); with several Android devices say `device` or `app` to `app_call`. Needs a token |
| Real iPhone, another computer | `<address of this Mac>:8099` | none; needs a **token** (the listener is on the loopback interface until one is set) |

An app that names no device fits any device of its platform. When several apps fit, `app_call` and `app_tools` ask for a `device` or an `app` (a name, a part of it, or the `deviceId`); an app that names the device wins over one that names none.

## Clients of agent-bridge

The published runtime of agent-bridge (React Native, web, NitroUI) and its Swift and Kotlin libraries speak this protocol. What they send, and what Deckhand does with it:

- `hello.device`: `deviceId`, `name`, `platform`, `protocol`, `tools`, and `runtime` (`rn`, `nitroui`, `ios`, `android`, `web`; Deckhand takes any text), `installId`, `loadId`, `openId`, `origin`. The ones that Deckhand has no use for are ignored.
- `result`: `from`, `ms`, `loadId`, and for the JavaScript runtime `pending`, `journal` and `journalData`, the undo journal of `bridge.restore`. Deckhand answers calls with the result and ignores the journal. It sends no `journalAck` or `journalKey` in a `call` (they belong to a session of agent-bridge's own command line), so `bridge.restore` works while the app is not reloaded, and what a reload loses is not put back.
- After a call the runtime sends a `toolsChanged` when its tools changed: Deckhand updates the list.
- A reload of the app starts a new bridge (a new `deviceId`, a new `loadId`) with the same pin: the old socket is dropped when it does not answer `listTools` (see above).
- A web page's `Origin` is the page's: `localhost` and `127.0.0.1` are accepted, another host needs a token.

## Connection

1. The app opens the socket and sends `hello`.
2. Deckhand answers `welcome`, or `error` and closes the socket (close code 1008). After a wrong token it waits 500 ms first.
3. Deckhand sends `call` and `listTools`; the app sends `result`, `toolsChanged` and `event`.

### App → Deckhand

`hello`

```json
{ "type": "hello", "protocolVersion": 1, "token": "optional",
  "device": { "deviceId": "random, new at every start", "installId": "optional", "name": "my-app",
              "platform": "ios", "runtime": "ios", "framework": "optional, ours: nativescript",
              "udid": "optional, ours: the simulator",
              "protocol": 1, "tools": [{ "name": "nav.go", "description": "Opens a route" }] } }
```

`runtime` is any text. agent-bridge's own daemon only takes `rn`, `nitroui`, `ios`, `android` and `web`, so a client of another framework that has to work with it too sends one of those and says the framework in `framework` (any text, cut at 64 characters; unknown fields are ignored by other daemons). Deckhand shows the `framework` as the runtime of the app in `app_tools`, `list_devices` (`apps_with_tools`) and `app_events`, and the `runtime` when there is none.

`name`, `platform` and the `framework` (or the `runtime` when there is none) are the app's **pin**: two apps of the same name that run on another framework do not replace each other. When an app connects with the pin of one that is connected, Deckhand sends the older one `listTools` and drops it if no `toolsChanged` comes back within 2 seconds (a reload makes a new `deviceId`; two simulators running the same app answer and both stay). A `hello` with the `deviceId` of a connected app gets the same question first: if that app answers, the new one is refused with `duplicate`.

`result`: the answer to one `call`: `{ "type": "result", "id", "from": <deviceId>, "ok": true, "value": <any JSON>, "ms": 3 }`, or `"ok": false, "error": "…"`. Optional `logs` (`[{ "level": "error", "message": "…" }]`, errors the app logged since its last answer) are shown to the assistant. An answer for a call that belongs to another app is ignored.

`toolsChanged`: `{ "type": "toolsChanged", "tools": [...] }`, the whole list: send it when it changes and in answer to every `listTools`.

`event`: `{ "type": "event", "name": "route", "data": … }`. The last 200 are kept for `app_events`.

A **picture** is a value `{ "image": "data:image/png;base64,…", …rest }` (png, jpeg, webp or gif, and the bytes must be that type). `app_call` returns it as an image, and the rest as text.

### Deckhand → app

- `welcome` `{ "protocolVersion": 1 }`.
- `error` `{ "code": "unauthorized" | "protocol" | "bad-message" | "duplicate", "message": "…" }`, then the socket is closed. `protocol` is a version other than 1.
- `call` `{ "id", "tool", "args": [...] }`: answer with exactly one `result`. Calls can overlap, and answers can come in any order. `args` is left out when there are none.
- `listTools`: answer with `toolsChanged`.

A malformed message from an app that has said hello is ignored; a malformed first message is refused with `bad-message`.

## Who may connect

- **No token (the default).** The listener is on the loopback interface: only processes of this Mac, the simulators, an emulator through `10.0.2.2` and a device through `adb reverse` reach it. A WebSocket `Upgrade` with an `Origin` that is not `localhost`, `127.0.0.1`, `[::1]`, `10.0.2.2` or `10.0.3.2` is refused, because a browser lets any web page open a socket to this Mac. No `Origin` is fine.
- **With a token.** The listener is on every interface, and `hello.token` has to be the token. Use it for a real iPhone.

An app that connects can offer any function, and an assistant that can call `app_call` can run it: this is a development tool. An app must not ship the client; build it so it is an empty stub in a release build.
