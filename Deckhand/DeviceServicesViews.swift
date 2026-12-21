import DeckhandCore
import SwiftUI

enum DeviceServicesReader {
    static let service = DeviceServices(locateSDK: { Preferences.locateSDK() })
}

/// What a card of this file did last: a line under its buttons.
@MainActor
@Observable
private final class ServiceStatus {
    var text: String?
    var isError = false
    var isBusy = false

    func run(_ done: String, _ work: @escaping () async throws -> Void) {
        isBusy = true
        text = nil
        Task {
            defer { isBusy = false }
            do {
                try await work()
                text = done
                isError = false
            } catch {
                text = ErrorMessage.friendly(error)
                isError = true
            }
        }
    }
}

private struct StatusLine: View {
    let status: ServiceStatus

    var body: some View {
        if status.isBusy {
            ProgressView().controlSize(.small)
        } else if let text = status.text {
            Label(text, systemImage: status.isError ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                .font(.system(size: 11))
                .foregroundStyle(status.isError ? Color.red : Color.green)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

/// The installed apps of a device, to choose one from. It follows the app that is in front, so that what a card does goes to
/// the app being looked at; choosing or typing an app stops that, and the button turns it back on.
private struct AppChoice: View {
    let device: Device
    @Binding var app: String
    @State private var apps: [InstalledApp] = []
    @State private var loaded = false
    @State private var follows = true

    var body: some View {
        HStack {
            Menu {
                ForEach(apps) { item in
                    Button(item.name == item.id ? item.id : "\(item.name) — \(item.id)") {
                        follows = false
                        app = item.id
                    }
                }
            } label: {
                Text(label).lineLimit(1).truncationMode(.middle)
            }
            .controlSize(.small)
            .disabled(apps.isEmpty)
            TextField("or a bundle id", text: Binding(get: { app }, set: { follows = false; app = $0 }))
                .textFieldStyle(.roundedBorder).controlSize(.small)
            Button { follows.toggle() } label: {
                Image(systemName: "scope").foregroundStyle(follows ? Color.accentColor : .secondary)
            }
            .buttonStyle(.plain)
            .help(follows ? "Following the app in front; choose an app to stop" : "Use the app in front of the device")
        }
        .task(id: device.id) {
            apps = ((try? await AppDataReader.service.installedApps(on: device)) ?? [])
                .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
            loaded = true
        }
        .task(id: "\(device.id)|\(follows)") {
            guard follows else { return }
            while !Task.isCancelled {
                if let front = await DeviceServicesReader.service.foregroundApp(on: device), front != app { app = front }
                try? await Task.sleep(for: .seconds(3))
            }
        }
    }

    private var label: String {
        apps.first { $0.id == app }?.name ?? (loaded && apps.isEmpty ? "No apps" : "Choose an app")
    }
}

// MARK: Notifications

struct NotificationsView: View {
    let device: Device
    @State private var app = ""
    @State private var title = "Deckhand"
    @State private var message = "A test notification"
    @State private var status = ServiceStatus()

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if device.platform == .ios {
                AppChoice(device: device, app: $app)
            } else {
                Hint("Android shows it as a notification of the system: a push for one app needs that app's own service.")
            }
            TextField("Title", text: $title).textFieldStyle(.roundedBorder).controlSize(.small)
            TextField("Text", text: $message).textFieldStyle(.roundedBorder).controlSize(.small)
            HStack {
                ToolButton(title: "Send", systemImage: "bell.badge") {
                    let service = DeviceServicesReader.service
                    let (device, app, title, message) = (device, app, title, message)
                    status.run("Sent") { try await service.sendNotification(title: title, body: message, app: app, on: device) }
                }
                .disabled(title.isEmpty || (device.platform == .ios && app.isEmpty))
                StatusLine(status: status)
            }
            if device.platform == .ios {
                Hint("The app has to be allowed to show notifications, which it asks for itself: open it and accept the prompt.")
            }
        }
    }
}

/// The same notification on several devices: Android shows it as one of the system; a simulator needs the app it is for, and
/// is skipped without one.
struct GroupNotificationsView: View {
    let targets: ToolTargets
    @State private var app = ""
    @State private var title = "Deckhand"
    @State private var message = "A test notification"
    @State private var status = ServiceStatus()

    private var recipients: [Device] {
        targets.devices.filter { $0.state == .running && ($0.platform == .android || (!$0.isPhysical && !app.isEmpty)) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if targets.includes(.ios) {
                TextField("App of the simulators (bundle id)", text: $app).textFieldStyle(.roundedBorder).controlSize(.small)
            }
            TextField("Title", text: $title).textFieldStyle(.roundedBorder).controlSize(.small)
            TextField("Text", text: $message).textFieldStyle(.roundedBorder).controlSize(.small)
            HStack {
                ToolButton(title: "Send to \(recipients.count)", systemImage: "bell.badge") {
                    let service = DeviceServicesReader.service
                    let (devices, app, title, message) = (recipients, app, title, message)
                    status.run("Sent to \(devices.count) \(devices.count == 1 ? "device" : "devices")") {
                        var failures: [String] = []
                        for device in devices {
                            do {
                                try await service.sendNotification(title: title, body: message, app: app, on: device)
                            } catch {
                                failures.append("\(device.name): \(ErrorMessage.friendly(error))")
                            }
                        }
                        if let first = failures.first { throw DeviceServicesError.failed(failures.count > 1 ? first + " (+\(failures.count - 1) more)" : first) }
                    }
                }
                .disabled(title.isEmpty || recipients.isEmpty)
                StatusLine(status: status)
            }
            if targets.includes(.ios) {
                Hint("A simulator is skipped until you name its app, which has to be allowed to show notifications.")
            }
        }
    }
}

// MARK: Share

/// Android: hands text or a file to an app the way another app's Share button does, to test how the app receives it.
struct ShareToAppView: View {
    let targets: ToolTargets
    @Environment(DeviceToolsViewModel.self) private var tools
    @State private var isFile = false
    @State private var text = ""
    @State private var paths: [String] = []
    @State private var app = ""
    @State private var picks = false

    private var canShare: Bool {
        (isFile ? !paths.isEmpty : !text.isEmpty) && (picks || !app.trimmingCharacters(in: .whitespaces).isEmpty)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Picker("", selection: $isFile) {
                Text("Text").tag(false)
                Text("File").tag(true)
            }
            .pickerStyle(.segmented).labelsHidden().controlSize(.small)
            if isFile {
                HStack {
                    ToolButton(title: "Choose Files…", systemImage: "photo") { FilePicker.chooseFiles { paths = $0 } }
                    Text(filesSummary)
                        .font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                }
            } else {
                TextField("Text to share", text: $text, axis: .vertical)
                    .textFieldStyle(.roundedBorder).controlSize(.small).lineLimit(2...6)
            }
            if !picks {
                if targets.isGroup {
                    TextField("Package of the app", text: $app).textFieldStyle(.roundedBorder).controlSize(.small)
                } else {
                    AppChoice(device: targets.primary, app: $app)
                }
            }
            HStack {
                Toggle("Let the device ask which app", isOn: $picks).toggleStyle(.checkbox).controlSize(.small)
                Spacer()
                ToolButton(title: "Share", systemImage: "square.and.arrow.up", action: share).disabled(!canShare)
            }
            Hint("The app gets it as ACTION_SEND (ACTION_SEND_MULTIPLE for several files), the way another app's Share button sends it. Files are copied to Download first.")
        }
    }

    private var filesSummary: String {
        switch paths.count {
        case 0: "Images, videos, PDFs… one or several"
        case 1: (paths[0] as NSString).lastPathComponent
        default: "\(paths.count) files: " + paths.map { ($0 as NSString).lastPathComponent }.joined(separator: ", ")
        }
    }

    private func share() {
        let content: ShareContent = isFile ? (paths.count == 1 ? .file(paths[0]) : .files(paths)) : .text(text)
        let package = picks ? nil : app.trimmingCharacters(in: .whitespaces)
        Task { await tools.perform(.share(content, app: package), on: targets.devices) }
    }
}

// MARK: Permissions and language

struct PermissionsView: View {
    let device: Device
    @State private var app = ""
    @State private var android: [AndroidPermission] = []
    @State private var language = ""
    @State private var status = ServiceStatus()

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            AppChoice(device: device, app: $app)
            if device.platform == .ios { simulatorList } else { androidList }
            Divider()
            HStack {
                TextField("Language (fr, pt-BR)", text: $language).textFieldStyle(.roundedBorder).controlSize(.small)
                ToolButton(title: "Start in Language") {
                    let service = DeviceServicesReader.service
                    let (device, app, language) = (device, app, language)
                    status.run("Started in \(language)") { try await service.setLanguage(language, app: app, on: device) }
                }
                .disabled(app.isEmpty || language.isEmpty)
            }
            StatusLine(status: status)
        }
        .task(id: "\(device.id)|\(app)") { await loadAndroid() }
    }

    private var simulatorList: some View {
        VStack(alignment: .leading, spacing: 4) {
            ForEach(SimulatorPermission.allCases) { service in
                HStack(spacing: 4) {
                    Text(service.title).font(.system(size: 11)).frame(maxWidth: .infinity, alignment: .leading)
                    ForEach([PermissionAction.grant, .revoke, .reset], id: \.rawValue) { action in
                        Button(action.rawValue.capitalized) { apply(service, action) }
                            .controlSize(.mini).disabled(app.isEmpty && action != .reset)
                    }
                }
            }
            HStack {
                ToolButton(title: "Reset All") { apply(nil, .reset) }
                Spacer()
            }
            Hint("A change may quit the app. Reset asks again at the next use.")
        }
    }

    private var androidList: some View {
        VStack(alignment: .leading, spacing: 4) {
            if app.isEmpty {
                Hint("Choose an app to see the permissions it asks for.")
            } else if android.isEmpty {
                Hint("This app asks for no permission a person is asked about.")
            }
            ForEach($android) { $permission in
                Toggle(permission.shortName, isOn: Binding(get: { permission.isGranted }, set: { granted in
                    permission.isGranted = granted
                    let service = DeviceServicesReader.service
                    let (device, app, name) = (device, app, permission.name)
                    status.run("\(granted ? "Granted" : "Revoked") \(permission.shortName)") {
                        try await service.setAndroidPermission(name, granted: granted, app: app, on: device)
                    }
                }))
                .toggleStyle(.switch).controlSize(.mini).font(.system(size: 11))
            }
        }
    }

    private func apply(_ service: SimulatorPermission?, _ action: PermissionAction) {
        let runner = DeviceServicesReader.service
        let (device, app) = (device, app)
        let done = [PermissionAction.grant: "Granted", .revoke: "Revoked", .reset: "Reset"][action] ?? "Changed"
        status.run("\(done) \(service?.title ?? "everything")") {
            if let service {
                try await runner.setPermission(service, action, app: app, on: device)
            } else {
                try await runner.setAll(action, app: app.isEmpty ? nil : app, on: device)
            }
        }
    }

    private func loadAndroid() async {
        guard device.platform == .android, !app.isEmpty else { android = []; return }
        android = (try? await DeviceServicesReader.service.androidPermissions(of: app, on: device)) ?? []
    }
}

// MARK: Hardware

struct HardwareView: View {
    let device: Device
    @State private var level = 50.0
    @State private var charging = false
    @State private var number = "5551234"
    @State private var text = "Your code is 123456"
    @State private var status = ServiceStatus()

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if device.platform == .android { emulator } else { biometrics }
            StatusLine(status: status)
        }
    }

    private var emulator: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Battery \(Int(level))%").font(.system(size: 11)).frame(width: 80, alignment: .leading)
                Slider(value: $level, in: 0...100, step: 1).controlSize(.small)
                Toggle("Charging", isOn: $charging).toggleStyle(.checkbox).controlSize(.small)
                ToolButton(title: "Set") {
                    let service = DeviceServicesReader.service
                    let (device, level, charging) = (device, Int(level), charging)
                    status.run("Battery \(level)%") { try await service.setBattery(level: level, charging: charging, on: device) }
                }
            }
            Divider()
            TextField("Number", text: $number).textFieldStyle(.roundedBorder).controlSize(.small)
            TextField("Text message", text: $text).textFieldStyle(.roundedBorder).controlSize(.small)
            HStack {
                ToolButton(title: "Receive Text", systemImage: "message") { run("Message received") { try await $0.sendSMS(from: number, text: text, on: device) } }
                ToolButton(title: "Call", systemImage: "phone.arrow.down.left") { run("Ringing") { try await $0.call(from: number, on: device) } }
                ToolButton(title: "Hang Up", systemImage: "phone.down") { run("Call ended") { try await $0.endCall(from: number, on: device) } }
            }
            Divider()
            HStack {
                ToolButton(title: "Touch Fingerprint Sensor", systemImage: "touchid") { run("Touched") { try await $0.touchFingerprint(on: device) } }
            }
            Hint("The fingerprint has to be enrolled in the emulator's Settings first.")
        }
    }

    private var biometrics: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                ToolButton(title: "Enroll", systemImage: "faceid") { run("Enrolled") { try await $0.biometric(.enroll, on: device) } }
                ToolButton(title: "Remove") { run("Enrollment removed") { try await $0.biometric(.unenroll, on: device) } }
            }
            HStack {
                ToolButton(title: "Matching", systemImage: "checkmark.circle") { run("Matched") { try await $0.biometric(.match, on: device) } }
                ToolButton(title: "Non-matching", systemImage: "xmark.circle") { run("Did not match") { try await $0.biometric(.noMatch, on: device) } }
            }
            Hint("Enroll once, then answer an app's Face ID or Touch ID prompt.")
        }
    }

    private func run(_ done: String, _ work: @escaping @Sendable (DeviceServices) async throws -> Void) {
        let service = DeviceServicesReader.service
        status.run(done) { try await work(service) }
    }
}
