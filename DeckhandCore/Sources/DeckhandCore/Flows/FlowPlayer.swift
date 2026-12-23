import Foundation

/// Does the steps of a flow on a device again. An element is looked for on the screen as it is now and tapped where it is;
/// when it is not there, or the step has no element, the point of the recording is tapped.
public struct FlowPlayer: Sendable {
    let input: DeviceInput
    let screen: DeviceScreen
    let launch: @Sendable (String, Device) async throws -> Void
    /// Calls a tool of the app on a device, inside it, and says what it answered.
    let callApp: (@Sendable (Device, String, [JSONValue]) async throws -> JSONValue?)?
    /// How many times an element is looked for, and how long between, before the recorded point is used.
    var attempts = 3
    var pause: Duration = .milliseconds(700)

    public init(input: DeviceInput, screen: DeviceScreen, launch: @escaping @Sendable (String, Device) async throws -> Void,
                callApp: (@Sendable (Device, String, [JSONValue]) async throws -> JSONValue?)? = nil) {
        self.input = input
        self.screen = screen
        self.launch = launch
        self.callApp = callApp
    }

    /// Plays from a step on, telling which one it is on. Stops at the first step that fails, or when the task is cancelled.
    public func play(_ steps: [FlowStep], on device: Device, from first: Int = 0,
                     progress: @Sendable (Int) -> Void = { _ in }) async throws {
        for index in steps.indices where index >= first {
            try Task.checkCancellation()
            progress(index)
            do {
                try await perform(steps[index], on: device)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                throw FlowError.step(index + 1, steps[index].summary, ErrorMessage.friendly(error))
            }
        }
    }

    func perform(_ step: FlowStep, on device: Device) async throws {
        switch step {
        case .launch(let app):
            try await launch(app, device)
        case .tap(let target):
            let (x, y) = try await position(of: target, on: device)
            try await input.tap(device, x: x, y: y)
        case .longPress(let target):
            let (x, y) = try await position(of: target, on: device)
            try await input.tap(device, x: x, y: y, hold: .milliseconds(800))
        case .swipe(let fromX, let fromY, let toX, let toY, let duration):
            let size = try await screen.size(of: device)
            func pixel(_ fraction: Double, _ length: Int) -> Int { min(max(Int(fraction * Double(length)), 0), length - 1) }
            try await input.swipe(device, from: (pixel(fromX, size.width), pixel(fromY, size.height)),
                                  to: (pixel(toX, size.width), pixel(toY, size.height)), duration: .milliseconds(duration))
        case .type(let text):
            try await input.type(device, text: text)
        case .key(let key):
            try await input.press(device, key: key)
        case .wait(let ms):
            try await Task.sleep(for: .milliseconds(min(max(ms, 0), FlowRecorder.longestWait)))
        case .call(let tool, let args):
            _ = try await call(tool, args, on: device)
        case .assertCall(let tool, let args, let equals, let contains):
            let value = try await call(tool, args, on: device)
            guard FlowStep.meets(value, equals: equals, contains: contains) else {
                throw FlowAppError("\(tool) answered \(value?.text ?? "nothing"), not what the flow expects")
            }
        }
    }

    private func call(_ tool: String, _ args: [JSONValue], on device: Device) async throws -> JSONValue? {
        guard let callApp else { throw FlowAppError("App tools are not available: turn them on in Settings › MCP › App tools") }
        return try await callApp(device, tool, args)
    }

    /// Where a target is now, in pixels.
    func position(of target: FlowTarget, on device: Device) async throws -> (Int, Int) {
        if target.hasElement {
            for attempt in 0..<attempts {
                if attempt > 0 { try await Task.sleep(for: pause) }
                guard let tree = try? await screen.tree(device) else { break }
                let found = DeckhandMCP.elements(in: tree, label: nil, identifier: target.id).first
                    ?? DeckhandMCP.elements(in: tree, label: target.text, identifier: nil).first
                if let found { return (found.centerX, found.centerY) }
            }
        }
        let size = try await screen.size(of: device)
        return (min(max(Int(target.x * Double(size.width)), 0), size.width - 1),
                min(max(Int(target.y * Double(size.height)), 0), size.height - 1))
    }
}

public enum FlowError: Error, Equatable, CustomStringConvertible {
    case step(Int, String, String)
    case notRecording

    public var description: String {
        switch self {
        case .step(let number, let summary, let reason): "Step \(number) (\(summary)) failed: \(reason)"
        case .notRecording: "Nothing is being recorded. Start with flow_record_start."
        }
    }
}

/// A step inside the app that failed, with what to tell the person.
public struct FlowAppError: Error, LocalizedError, Equatable {
    public let message: String

    public init(_ message: String) {
        self.message = message
    }

    public var errorDescription: String? { message }
}
