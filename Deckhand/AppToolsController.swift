import Foundation
import DeckhandCore
import Observation

/// Runs the app tools channel while Settings says so: development builds of apps connect out to it and offer tools that an
/// assistant calls through the MCP server (`app_call`).
@MainActor
@Observable
final class AppToolsController {
    enum State: Equatable {
        case off
        case listening(port: Int)
        case failed(String)
    }

    let server = AppToolsServer(peerResolver: ProcessTablePeerResolver())
    private(set) var state: State = .off
    /// How many apps are connected now.
    private(set) var appCount = 0

    var isEnabled: Bool {
        didSet {
            guard isEnabled != oldValue else { return }
            defaults.set(isEnabled, forKey: Preferences.appToolsEnabledKey)
            apply()
        }
    }
    var port: Int {
        didSet {
            guard port != oldValue else { return }
            defaults.set(port, forKey: Preferences.appToolsPortKey)
            if isEnabled { apply() }
        }
    }
    /// Empty: only this Mac's own processes can connect. With one, any host that says it can (a phone on the network).
    var token: String {
        didSet {
            guard token != oldValue else { return }
            defaults.set(token, forKey: Preferences.appToolsTokenKey)
            if isEnabled { apply() }
        }
    }

    private let defaults: UserDefaults
    private var devices: (@MainActor () -> [Device])?
    private var link: AppToolsAndroidLink?
    private var task: Task<Void, Never>?

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        isEnabled = defaults.bool(forKey: Preferences.appToolsEnabledKey)
        let saved = defaults.integer(forKey: Preferences.appToolsPortKey)
        port = saved > 0 ? saved : 8099
        token = defaults.string(forKey: Preferences.appToolsTokenKey) ?? ""
        forwardsToAndroid = defaults.object(forKey: Preferences.appToolsForwardKey) as? Bool ?? true
        server.onChange = { [weak self] in
            let count = self?.server.apps().count ?? 0
            Task { @MainActor in self?.appCount = count }
        }
    }

    /// Gives it the devices that are running, so each Android device gets its own way in. The app calls it once its models exist.
    func attach(devices: @escaping @MainActor () -> [Device]) {
        self.devices = devices
        apply()
    }

    /// Makes the channel match the setting: listening when on, closed when off. Each change waits for the one before to end.
    private func apply() {
        let previous = task
        previous?.cancel()
        let old = link
        link = nil
        guard isEnabled, devices != nil else {
            state = .off
            appCount = 0
            task = Task { [server] in
                await previous?.value
                await old?.stop()
                server.stop()
            }
            return
        }
        let port = port
        guard let number = UInt16(exactly: port), number > 0 else {
            state = .failed("The port is a number from 1 to 65535")
            task = Task { [server] in
                await previous?.value
                await old?.stop()
                server.stop()
            }
            return
        }
        let defaults = defaults
        let link = AppToolsAndroidLink(server: server, devicePort: number,
                                       shouldForward: { Self.forwards(to: $0, defaults: defaults) }, locateSDK: { Preferences.locateSDK() })
        self.link = link
        let token = token
        task = Task { [weak self, server] in
            await previous?.value
            await old?.stop()
            server.stop()
            guard !Task.isCancelled else { return }
            server.token = token
            // a port that is taken (another bridge daemon, a Deckhand that is still closing) is tried again
            while !Task.isCancelled {
                do {
                    try await server.listen(port: number)
                    self?.state = .listening(port: port)
                    break
                } catch {
                    self?.state = .failed("Could not listen on port \(port): \(error.localizedDescription)")
                    try? await Task.sleep(for: .seconds(3))
                }
            }
            while !Task.isCancelled {
                guard let devices = self?.devices?() else { return }
                await link.sync(devices)
                // the pass is made again at once when a setting changes: a quarter of a second at a time, six seconds at most
                for _ in 0..<24 where self?.takeSyncRequest() == false {
                    try? await Task.sleep(for: .milliseconds(250))
                }
            }
            await link.stop()
        }
    }

    // MARK: Forwarding the port to Android devices

    /// Whether the port is forwarded to Android devices with `adb reverse`, for the devices that do not say otherwise.
    var forwardsToAndroid: Bool {
        didSet {
            guard forwardsToAndroid != oldValue else { return }
            defaults.set(forwardsToAndroid, forKey: Preferences.appToolsForwardKey)
            requestSync()
        }
    }

    /// What a device says: follow the setting above, on or off. A device that is not an Android one has none.
    func forwarding(for device: Device) -> AppToolsForwarding.Mode {
        AppToolsForwarding.mode(for: device, in: defaults.dictionary(forKey: Preferences.appToolsDeviceForwardingKey) as? [String: String] ?? [:])
    }

    func setForwarding(_ mode: AppToolsForwarding.Mode, for device: Device) {
        let stored = defaults.dictionary(forKey: Preferences.appToolsDeviceForwardingKey) as? [String: String] ?? [:]
        defaults.set(AppToolsForwarding.setting(mode, for: device, in: stored), forKey: Preferences.appToolsDeviceForwardingKey)
        requestSync()
    }

    nonisolated static func forwards(to device: Device, defaults: UserDefaults) -> Bool {
        let stored = defaults.dictionary(forKey: Preferences.appToolsDeviceForwardingKey) as? [String: String] ?? [:]
        let global = defaults.object(forKey: Preferences.appToolsForwardKey) as? Bool ?? true
        return AppToolsForwarding.effective(mode: AppToolsForwarding.mode(for: device, in: stored), global: global)
    }

    private var syncRequested = false

    private func requestSync() { syncRequested = true }

    private func takeSyncRequest() -> Bool {
        defer { syncRequested = false }
        return syncRequested
    }
}
