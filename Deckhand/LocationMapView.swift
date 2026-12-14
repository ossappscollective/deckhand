import AppKit
import DeckhandCore
import SwiftUI
import WebKit

/// What the map shows, as the page needs it. The view compares two of these to send only what changed.
struct LocationMapState: Equatable {
    var mode: LocationMode
    var pin: GeoPoint?
    var waypoints: [GeoPoint]
    var pathRevision: Int
    var hasPath: Bool
    var traveled: Int
    var device: GeoPoint?
    var bearing: Double
    var follow: Bool
    var style: String
    var fitRevision: Int
    var refreshRevision: Int
    var focus: LocationViewModel.MapFocus?
}

/// The map's web view. The map would take every scroll of the wheel or trackpad to zoom, which leaves no way to scroll the tools
/// column past it: a plain scroll goes to the column, and zooming with the scroll takes ⌘ (pinching and the buttons still zoom).
private final class MapWebView: WKWebView {
    override func scrollWheel(with event: NSEvent) {
        if event.modifierFlags.contains(.command) {
            super.scrollWheel(with: event)
        } else {
            nextResponder?.scrollWheel(with: event)
        }
    }
}

/// The map of the Location tool: MapLibre in a web view, on OpenFreeMap's vector tiles. The page (in `LocationMap/`) draws what it is
/// told and reports clicks, drags and moves; what they mean is decided here.
struct LocationMapView: NSViewRepresentable {
    let model: LocationViewModel
    let state: LocationMapState

    func makeCoordinator() -> Coordinator { Coordinator(model: model) }

    func makeNSView(context: Context) -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.userContentController.add(context.coordinator, name: "deckhand")
        let webView = MapWebView(frame: .zero, configuration: configuration)
        webView.navigationDelegate = context.coordinator
        webView.setValue(false, forKey: "drawsBackground")
        context.coordinator.webView = webView
        if let page = Self.pageURL {
            webView.loadFileURL(page, allowingReadAccessTo: page.deletingLastPathComponent())
        }
        return webView
    }

    func updateNSView(_ webView: WKWebView, context: Context) {
        context.coordinator.model = model
        context.coordinator.update(to: state)
    }

    static func dismantleNSView(_ webView: WKWebView, coordinator: Coordinator) {
        webView.configuration.userContentController.removeScriptMessageHandler(forName: "deckhand")
        webView.navigationDelegate = nil
    }

    /// The page, wherever the build put it: Xcode may keep the folder or flatten it.
    private static var pageURL: URL? {
        Bundle.main.url(forResource: "deckhand-map", withExtension: "html")
            ?? Bundle.main.url(forResource: "deckhand-map", withExtension: "html", subdirectory: "LocationMap")
    }

    @MainActor
    final class Coordinator: NSObject, WKScriptMessageHandler, WKNavigationDelegate {
        var model: LocationViewModel
        weak var webView: WKWebView?
        private var isReady = false
        private var pushed: LocationMapState?
        private var wanted: LocationMapState?

        init(model: LocationViewModel) { self.model = model }

        // MARK: To the page

        func update(to state: LocationMapState) {
            wanted = state
            guard isReady else { return }
            push(state)
        }

        private func call(_ script: String) {
            webView?.evaluateJavaScript(script) { _, error in
                if let error { NSLog("Deckhand map: %@", error.localizedDescription) }
            }
        }

        private func push(_ state: LocationMapState) {
            let old = pushed
            pushed = state
            var values: [String: Any] = [:]
            let refreshed = old?.refreshRevision != state.refreshRevision
            if old?.mode != state.mode { values["mode"] = state.mode == .point ? "pin" : "route"; values["cursor"] = "crosshair" }
            if old?.style != state.style { values["style"] = state.style }
            if old == nil || old?.pin != state.pin || old?.mode != state.mode || refreshed {
                values["pin"] = state.mode == .point ? Self.object(state.pin) : NSNull()
            }
            if old == nil || old?.waypoints != state.waypoints || old?.mode != state.mode || refreshed {
                values["waypoints"] = state.mode == .route ? state.waypoints.map { Self.object($0) } : []
            }
            if old?.pathRevision != state.pathRevision || old?.mode != state.mode {
                values["path"] = state.mode == .route && state.hasPath ? Self.pathJSON(model.path) : NSNull()
            }
            if old?.traveled != state.traveled || old?.pathRevision != state.pathRevision { values["traveled"] = state.traveled }
            if old == nil || old?.device != state.device || old?.bearing != state.bearing {
                values["device"] = state.device.map { ["lat": $0.latitude, "lon": $0.longitude, "bearing": state.bearing] } ?? NSNull()
            }
            if old?.follow != state.follow { values["follow"] = state.follow }
            if !values.isEmpty, let json = Self.json(values) { call("DeckhandMap.setState(\(json))") }
            if let focus = state.focus, focus.revision != old?.focus?.revision {
                call("DeckhandMap.flyTo(\(focus.point.latitude), \(focus.point.longitude), \(focus.zoom.map { String($0) } ?? "undefined"))")
            }
            if old != nil, old?.fitRevision != state.fitRevision { fit() }
        }

        private func fit() {
            guard let points = model.path?.points ?? (model.waypoints.isEmpty ? nil : model.waypoints), let first = points.first else { return }
            var minLat = first.latitude, maxLat = first.latitude, minLon = first.longitude, maxLon = first.longitude
            for point in points {
                minLat = min(minLat, point.latitude); maxLat = max(maxLat, point.latitude)
                minLon = min(minLon, point.longitude); maxLon = max(maxLon, point.longitude)
            }
            call("DeckhandMap.fitBounds([[\(minLon),\(minLat)],[\(maxLon),\(maxLat)]], 50)")
        }

        private static func object(_ point: GeoPoint?) -> Any {
            point.map { ["lat": $0.latitude, "lon": $0.longitude] } ?? NSNull()
        }

        private static func pathJSON(_ path: RoutePath?) -> Any {
            (path?.points ?? []).map { [$0.longitude, $0.latitude] }
        }

        private static func json(_ values: [String: Any]) -> String? {
            guard let data = try? JSONSerialization.data(withJSONObject: values, options: [.fragmentsAllowed]) else { return nil }
            return String(data: data, encoding: .utf8)
        }

        // MARK: From the page

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {}

        func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
            guard let body = message.body as? [String: Any], let type = body["type"] as? String else { return }
            func number(_ key: String) -> Double? { (body[key] as? NSNumber)?.doubleValue }
            let place = number("lat").flatMap { lat in number("lon").map { GeoPoint(latitude: lat, longitude: $0) } }
            switch type {
            case "ready":
                isReady = true
                if let center = model.mapCenter {
                    call("DeckhandMap.jumpTo(\(center.latitude), \(center.longitude), \(model.mapZoom ?? 13))")
                } else if let pin = model.pin {
                    call("DeckhandMap.jumpTo(\(pin.latitude), \(pin.longitude), 14)")
                }
                if let wanted {
                    pushed = nil
                    push(wanted)
                    // a route that was kept is shown whole the first time
                    if model.mapCenter == nil, model.path != nil { fit() }
                }
            case "click":
                guard let place else { return }
                if model.mode == .point {
                    Task { await model.setPoint(place) }
                } else {
                    model.addWaypoint(place)
                }
            case "pinMoved":
                if let place { Task { await model.setPoint(place) } }
            case "waypointMoved":
                if let place, let index = number("index") { model.moveWaypoint(Int(index), to: place) }
            case "waypointRemoved":
                if let index = number("index") { model.removeWaypoint(Int(index)) }
            case "viewChanged":
                if let place, let zoom = number("zoom") { model.mapMoved(center: place, zoom: zoom) }
            case "followBroken":
                model.followsDevice = false
            case "error":
                NSLog("Deckhand map page: %@", (body["message"] as? String) ?? "")
            default:
                break
            }
        }
    }
}

extension LocationViewModel {
    /// What the map is to show for the model as it is.
    var mapState: LocationMapState {
        let active = playback.isActive || playback == .finished
        return LocationMapState(
            mode: mode, pin: pin, waypoints: waypoints, pathRevision: pathRevision, hasPath: path != nil,
            traveled: active ? (current?.passed ?? 0) : 0,
            device: active ? current?.point : nil, bearing: current?.bearing ?? 0,
            follow: followsDevice && playback == .playing, style: mapStyle, fitRevision: fitRevision,
            refreshRevision: refreshRevision, focus: focus)
    }
}
