import DeckhandCore
import SwiftUI

/// Switches for the Wi-Fi, mobile data, Bluetooth, NFC and airplane mode of Android devices, to see how an app takes losing one.
/// A group of devices is switched together and shows the state of the first.
struct RadiosView: View {
    let devices: [Device]
    @Environment(NetworkViewModel.self) private var network
    @State private var states: [AndroidRadio: Bool] = [:]
    @State private var working: AndroidRadio?
    @State private var error: String?

    private var primary: Device? { devices.first }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            ForEach(AndroidRadio.allCases) { radio in
                Toggle(isOn: Binding(get: { states[radio] ?? false }, set: { switchRadio(radio, $0) })) {
                    HStack(spacing: 6) {
                        Image(systemName: radio.symbol).font(.system(size: 11)).frame(width: 16)
                        Text(radio.title).font(.system(size: 11))
                        if working == radio { ProgressView().controlSize(.mini) }
                    }
                }
                .toggleStyle(.switch).controlSize(.small)
                .disabled(working != nil || (!states.isEmpty && states[radio] == nil))
                .help(!states.isEmpty && states[radio] == nil ? "\(primary?.name ?? "The device") has no \(radio.title)" : radio.title)
            }
            if let error { Text(error).font(.system(size: 11)).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true) }
        }
        .task(id: devices.map(\.id)) { await refresh() }
    }

    private func refresh() async {
        guard let primary else { return }
        states = await network.radioStates(primary)
    }

    private func switchRadio(_ radio: AndroidRadio, _ enabled: Bool) {
        working = radio
        error = nil
        Task {
            for (index, device) in devices.enumerated() {
                do {
                    let now = try await network.setRadio(radio, enabled: enabled, on: device)
                    if index == 0 { states = now }
                } catch {
                    self.error = error.localizedDescription
                }
            }
            working = nil
        }
    }
}

/// The same switches in the header of the Network panel.
struct RadiosMenu: View {
    let device: Device
    @Environment(NetworkViewModel.self) private var network
    @State private var states: [AndroidRadio: Bool] = [:]

    var body: some View {
        Menu {
            ForEach(AndroidRadio.allCases) { radio in
                Button {
                    Task { states = (try? await network.setRadio(radio, enabled: !(states[radio] ?? false), on: device)) ?? states }
                } label: {
                    if states[radio] == true { Label(radio.title, systemImage: "checkmark") } else { Text(radio.title) }
                }
                .disabled(!states.isEmpty && states[radio] == nil)
            }
        } label: {
            Label("Radios", systemImage: "wifi")
                .labelStyle(.titleAndIcon).font(.system(size: 11))
                .foregroundStyle(states[.airplane] == true || states[.wifi] == false ? Color.orange : Color.secondary)
        }
        .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
        .help("Switch Wi-Fi, mobile data, Bluetooth, NFC or airplane mode of \(device.name)")
        .task(id: "\(device.id)|\(device.state)") { states = await network.radioStates(device) }
    }
}
