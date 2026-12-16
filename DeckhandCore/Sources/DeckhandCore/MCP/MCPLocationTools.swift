import Foundation

extension DeckhandMCP {
    /// Routes and GPX files played on a device. They drive the Location tool of the window, so its map shows what an
    /// assistant started, and what is stopped there stops here.
    func locationTools() -> [MCPTool] {
        guard let location else { return [] }
        let place: JSONValue = ["type": "object", "properties": ["latitude": ["type": "number"], "longitude": ["type": "number"]],
                                "required": ["latitude", "longitude"]]
        return [
            MCPTool(name: "play_route",
                    description: "Moves a simulator or emulator along a route, as a car or a person on a trip would, for testing a navigation or "
                        + "tracking app. Give the places to go through (a router finds the roads between them) or a GPX file. The position "
                        + "is sent every second or so with the speed and, on Android, the height. Control it with route_playback. "
                        + "Not for a real iPhone or Android phone (set_location puts an iPhone at one point).",
                    properties: [
                        "device": Schema.device,
                        "waypoints": ["type": "array", "items": place, "minItems": 2,
                                      "description": "The places in order: at least two, each with latitude and longitude."],
                        "gpx_path": Schema.string("An absolute path of a GPX file to play, instead of waypoints. A track with times or speeds "
                                                  + "is played at its own pace unless speed_kmh is given."),
                        "profile": Schema.string("How the roads are chosen between waypoints. Default auto (car).",
                                                 options: RoutingProfile.allCases.map(\.rawValue)),
                        "speed_kmh": Schema.number("A constant speed in km/h. Without it, a GPX file keeps its own speeds and a drawn route "
                                                   + "the speed of each road."),
                        "speed_factor": Schema.number("Plays the route this many times faster (0.25 to 100). Default 1."),
                        "repeat": Schema.string("What happens at the end. Default once.", options: ["once", "loop", "back_and_forth"]),
                        "start": Schema.boolean("false only loads the route, to start it with route_playback. Default true.")
                    ]) { arguments in
                let device = try await device(arguments)
                guard DeviceTool.location(latitude: 0, longitude: 0).isSupported(for: device) else {
                    throw MCPToolError("\(device.name) cannot be given a position: it is a real phone.")
                }
                let factor = try arguments.optionalDouble("speed_factor") ?? 1
                guard (0.25...100).contains(factor) else { throw MCPToolError("speed_factor is 0.25 to 100.") }
                let speed = try arguments.optionalDouble("speed_kmh")
                if let speed, !(0.1...1000).contains(speed) { throw MCPToolError("speed_kmh is 0.1 to 1000.") }
                let profile = try arguments.optionalString("profile").map { name -> RoutingProfile in
                    guard let profile = RoutingProfile(rawValue: name) else { throw MCPToolError("Unknown profile “\(name)”.") }
                    return profile
                } ?? .auto
                var repeatMode = RoutePlayer.Repeat.once
                if let name = try arguments.optionalString("repeat") {
                    switch name {
                    case "once": repeatMode = .once
                    case "loop": repeatMode = .loop
                    case "back_and_forth": repeatMode = .backAndForth
                    default: throw MCPToolError("repeat is once, loop or back_and_forth.")
                    }
                }
                let gpx = try arguments.optionalString("gpx_path")
                let places = try arguments.values["waypoints"]?.array?.map { entry -> GeoPoint in
                    guard let latitude = entry["latitude"]?.double, let longitude = entry["longitude"]?.double else {
                        throw MCPToolError("Each waypoint needs a latitude and a longitude.")
                    }
                    let point = GeoPoint(latitude: latitude, longitude: longitude)
                    guard point.isValid else { throw MCPToolError("Latitude is -90 to 90 and longitude -180 to 180.") }
                    return point
                }
                guard (gpx == nil) != (places == nil) else { throw MCPToolError("Give either waypoints or gpx_path.") }
                if let places, places.count < 2 { throw MCPToolError("A route needs at least two waypoints.") }
                await location.setTargets([device])
                await location.stop()
                if let gpx {
                    guard FileManager.default.fileExists(atPath: gpx) else { throw MCPToolError("There is no file at \(gpx).") }
                    await location.importGPX(at: URL(fileURLWithPath: gpx))
                    if let message = await location.message, message.isError { throw MCPToolError(message.text) }
                } else if let places {
                    await location.drawRoute(through: places, profile: profile)
                    if case .failed(let reason) = await location.routing { throw MCPToolError(reason) }
                }
                guard await location.isPlayable else { throw MCPToolError("The route has nowhere to go.") }
                await location.apply(speedKmh: speed, factor: factor, repeatMode: repeatMode)
                let summary = await location.routeSummary
                if try arguments.bool("start", default: true) {
                    await location.play()
                    if let message = await location.message, message.isError { throw MCPToolError(message.text) }
                    return .text("Playing \(summary) on \(device.name).")
                }
                return .text("Loaded \(summary). Start it with route_playback.")
            },
            MCPTool(name: "route_playback",
                    description: "Controls the route that play_route started, or the one the Location tool of the window has: pause, resume, "
                        + "stop (back to the start), go to a share of it, change the speed, or say where it is.",
                    properties: [
                        "action": Schema.string("What to do.", options: ["status", "pause", "resume", "stop", "seek"]),
                        "fraction": Schema.number("For seek: 0 is the start and 1 the end."),
                        "speed_factor": Schema.number("Plays faster or slower from now on (0.25 to 100).")
                    ],
                    required: ["action"]) { arguments in
                if let factor = try arguments.optionalDouble("speed_factor") {
                    guard (0.25...100).contains(factor) else { throw MCPToolError("speed_factor is 0.25 to 100.") }
                    await location.apply(speedKmh: nil, factor: factor, repeatMode: nil)
                }
                switch try arguments.string("action") {
                case "pause": await location.pause()
                case "resume": await location.resume()
                case "stop": await location.stop()
                case "seek":
                    let fraction = try arguments.double("fraction")
                    guard (0.0...1.0).contains(fraction) else { throw MCPToolError("fraction is 0 to 1.") }
                    await location.seek(to: fraction)
                case "status": break
                default: throw MCPToolError("action is status, pause, resume, stop or seek.")
                }
                if let message = await location.message, message.isError { throw MCPToolError(message.text) }
                return .text(await location.statusText)
            }
        ]
    }
}
