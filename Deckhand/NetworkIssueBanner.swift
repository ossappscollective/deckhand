import DeckhandCore
import SwiftUI

/// Over the picture of an emulator whose network stopped working, usually after the Mac slept: apps fail by name while
/// everything else looks fine, and the person is left to restart the emulator. Offer to bring the network back instead.
struct NetworkIssueBanner: View {
    let device: Device
    let issue: EmulatorNetworkIssue
    @Environment(NetworkViewModel.self) private var network
    @Environment(DeviceListViewModel.self) private var list

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            switch issue {
            case .broken(let health): offer(for: health)
            case .repairing: repairing
            case .needsRestart(let reason): restart(reason)
            }
        }
        .padding(12)
        .frame(maxWidth: 330, alignment: .leading)
        // always on the dark card: it stands over a picture, and a light one under grey text did not read
        .background(Color(white: 0.13), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(.white.opacity(0.14), lineWidth: 1))
        .environment(\.colorScheme, .dark)
        .shadow(color: .black.opacity(0.4), radius: 12, y: 4)
        .transition(.move(edge: .bottom).combined(with: .opacity))
    }

    @ViewBuilder
    private func offer(for health: EmulatorNetworkHealth) -> some View {
        Label("\(device.name) has no internet", systemImage: "wifi.slash")
            .font(.system(size: 12, weight: .semibold)).lineLimit(1)
        detail(health == .dnsDown
               ? "Names no longer resolve, which happens when the Mac sleeps. Repair points the emulator at your Mac's DNS again, without restarting it."
               : "Nothing gets out of the emulator. Repair turns its network off and on again, without restarting it.")
        HStack(spacing: 8) {
            Button("Repair") { Task { await network.repairEmulatorNetwork(device) } }
                .buttonStyle(.borderedProminent)
            Button("Not Now") { network.dismissEmulatorIssue(device) }
        }
        .controlSize(.small)
    }

    @ViewBuilder
    private var repairing: some View {
        HStack(spacing: 8) {
            ProgressView().controlSize(.small)
            Text("Repairing the network of \(device.name)…").font(.system(size: 12, weight: .semibold)).lineLimit(1)
        }
    }

    @ViewBuilder
    private func restart(_ reason: String) -> some View {
        Label("\(device.name) still has no internet", systemImage: "wifi.slash")
            .font(.system(size: 12, weight: .semibold)).lineLimit(1)
        detail(reason)
        HStack(spacing: 8) {
            Button("Restart Emulator") { Task { await restartEmulator() } }
                .buttonStyle(.borderedProminent)
            Button("Not Now") { network.dismissEmulatorIssue(device) }
        }
        .controlSize(.small)
    }

    private func detail(_ text: String) -> some View {
        Text(text).font(.system(size: 11)).foregroundStyle(.white.opacity(0.75)).fixedSize(horizontal: false, vertical: true)
    }

    /// Stops it and starts it again from its saved state, which finds the DNS of the Mac again.
    private func restartEmulator() async {
        await list.perform(.stop, on: device)
        await list.perform(.start, on: device)
    }
}
