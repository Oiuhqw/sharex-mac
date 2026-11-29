import Foundation
import Testing
@testable import ShareXAgent

private let start = Date(timeIntervalSinceReferenceDate: 1_000)
private func marker(_ seconds: Double, _ label: String, _ outcome: TestOutcome? = nil) -> SessionMarker {
    SessionMarker(timestamp: start.addingTimeInterval(seconds), label: label, outcome: outcome)
}

@Test func captionsShowEachMarkerAtItsTimeInTheVideo() throws {
    let text = try #require(SessionCaptions.subRip(markers: [
        marker(1.25, "Open the login page"), marker(3, "Submit the form", .failed), marker(61.5, "Read the result", .passed)
    ], startedAt: start, videoSeconds: 70))
    #expect(text == """
        1
        00:00:01,250 --> 00:00:03,000
        Open the login page

        2
        00:00:03,000 --> 00:00:08,000
        Submit the form [failed]

        3
        00:01:01,500 --> 00:01:06,500
        Read the result [passed]

        """)
}

@Test func captionsStayInsideTheVideo() throws {
    // A marker before the first frame shows at the start. A marker at or after the end has no caption.
    let text = try #require(SessionCaptions.subRip(markers: [
        marker(9, "Last step"), marker(-2, "Before the first frame"), marker(10, "At the end"), marker(30, "After the stop")
    ], startedAt: start, videoSeconds: 10))
    #expect(text == "1\n00:00:00,000 --> 00:00:05,000\nBefore the first frame\n\n2\n00:00:09,000 --> 00:00:10,000\nLast step\n")
    #expect(SessionCaptions.subRip(markers: [marker(30, "After the stop")], startedAt: start, videoSeconds: 10) == nil)
    #expect(SessionCaptions.subRip(markers: [], startedAt: start, videoSeconds: 10) == nil)
    for length in [0, -1, Double.nan, .infinity] {
        #expect(SessionCaptions.subRip(markers: [marker(0, "Step")], startedAt: start, videoSeconds: length) == nil)
    }
}

@Test func captionsAtTheSameTimeShareTheScreenInMarkerOrder() throws {
    let text = try #require(SessionCaptions.subRip(markers: [marker(2, "Second"), marker(2, "Third"), marker(1, "First")],
                                                   startedAt: start, videoSeconds: 20))
    #expect(text == "1\n00:00:01,000 --> 00:00:02,000\nFirst\n\n2\n00:00:02,000 --> 00:00:07,000\nSecond\n\n3\n00:00:02,000 --> 00:00:07,000\nThird\n")
}

@Test func captionTextCannotBreakTheSubRipFormat() throws {
    // A blank line ends a cue and an arrow starts a time line.
    let text = try #require(SessionCaptions.subRip(markers: [
        marker(1, "  Line one \r\n\r\n  Line two --> next  \n"), marker(2, " \n ", .unknown), marker(3, "   ")
    ], startedAt: start, videoSeconds: 20))
    #expect(text == "1\n00:00:01,000 --> 00:00:02,000\nLine one\nLine two -> next\n\n2\n00:00:02,000 --> 00:00:07,000\n[unknown]\n")
}

private func region(_ x: Double, _ y: Double, _ width: Double, _ height: Double) -> CaptureRegion {
    CaptureRegion(x: x, y: y, width: width, height: height)
}

@Test func windowPlacementGivesARegionThatTheDisplayAccepts() throws {
    let main = CaptureTarget(token: "main", kind: .display, name: "Main", widthPoints: 1512, heightPoints: 982, pixelScale: 2)
    let displays = [(token: "main", frame: region(0, 0, 1512, 982)), (token: "left", frame: region(-1920, -98, 1920, 1080))]

    let inside = try #require(CaptureGeometry.placement(of: region(60, 40, 640, 480), on: displays))
    #expect(inside.display == "main" && inside.region == region(60, 40, 640, 480))

    // The global origin of the other display is not zero. Its region is local to it.
    let other = try #require(CaptureGeometry.placement(of: region(-1000, 100, 800, 600), on: displays))
    #expect(other.display == "left" && other.region == region(920, 198, 800, 600))

    // A window on two displays belongs to the display with the larger part. The region stops at the display edge.
    let across = try #require(CaptureGeometry.placement(of: region(-100, 200, 700, 500), on: displays))
    #expect(across.display == "main" && across.region == region(0, 200, 600, 500))

    // A window that extends past the display, at a position that is not a whole point.
    let partial = try #require(CaptureGeometry.placement(of: region(1200.5, 700.25, 640.5, 480), on: displays))
    #expect(partial.display == "main" && partial.region == region(1200, 700, 312, 282))
    for placed in [inside, across, partial] { try CaptureGeometry.validate(region: placed.region, target: main) }

    #expect(CaptureGeometry.placement(of: region(5000, 5000, 100, 100), on: displays) == nil)
    #expect(CaptureGeometry.placement(of: region(.nan, 0, 100, 100), on: displays) == nil)
    #expect(CaptureGeometry.placement(of: region(0, 0, 100, 100), on: []) == nil)
}

@Test func windowTargetCarriesItsPlacementAndADisplayDoesNot() throws {
    let window = CaptureTarget(token: "w", kind: .window, name: "Browser", application: "Browser", widthPoints: 640, heightPoints: 480,
                               pixelScale: 2, display: "main", displayRegion: region(60, 40, 640, 480))
    let wire = try JSONDecoder().decode([String: JSONValue].self, from: JSONEncoder().encode(window))
    #expect(wire["display"] == .string("main"))
    #expect(wire["displayRegion"] == .object(["x": .number(60), "y": .number(40), "width": .number(640), "height": .number(480)]))
    #expect(try JSONDecoder().decode(CaptureTarget.self, from: JSONEncoder().encode(window)) == window)

    let display = CaptureTarget(token: "main", kind: .display, name: "Main", widthPoints: 1512, heightPoints: 982, pixelScale: 2)
    let displayWire = try JSONDecoder().decode([String: JSONValue].self, from: JSONEncoder().encode(display))
    #expect(displayWire["display"] == nil && displayWire["displayRegion"] == nil)
}

@Test func clickRingsAreARecordingOptionOnly() throws {
    let on = AgentRequest(operation: .recordingStart, arguments: ["target": .string("display"), "showClicks": .bool(true)])
    #expect(try OperationCatalog.validate(on) == .recordingStart(CaptureSelection(target: "display"), RecordingOptions(showClicks: true)))
    guard case .request(let cli) = try AgentCLI.parse(["recording", "start", "--target", "display", "--show-clicks"]) else {
        Issue.record("Expected a request"); return
    }
    #expect(cli.arguments == on.arguments)
    for bad in [AgentRequest(operation: .screenshot, arguments: ["target": .string("display"), "showClicks": .bool(true)]),
                AgentRequest(operation: .recordingStart, arguments: ["target": .string("display"), "showClicks": .string("yes")])] {
        #expect(throws: AgentFailure.self) { try OperationCatalog.validate(bad) }
    }
    #expect(throws: AgentFailure.self) { try AgentCLI.parse(["recording", "start", "--target", "display", "--show-clicks", "--show-clicks"]) }
}

@Test func manifestFromAnEarlierVersionDecodesWithoutTheNewFields() throws {
    let display = CaptureTarget(token: "display", kind: .display, name: "Test", widthPoints: 1920, heightPoints: 1080, pixelScale: 2)
    var session = CaptureSession(source: display, selection: CaptureSelection(target: "display"), options: RecordingOptions(showClicks: true))
    var recording = CaptureArtifact(kind: .recording, state: .completed)
    recording.captionsPath = "/sessions/a/b/capture.srt"
    session.artifacts = [recording]
    let stored = try JSONEncoder().encode(session)
    #expect(try JSONDecoder().decode(CaptureSession.self, from: stored) == session)

    var earlier = try JSONDecoder().decode([String: JSONValue].self, from: stored)
    guard case .object(var options) = earlier["options"], case .array(let artifacts) = earlier["artifacts"],
          case .object(var artifact) = artifacts.first else { Issue.record("Unexpected manifest shape"); return }
    options["showClicks"] = nil
    artifact["captionsPath"] = nil
    earlier["options"] = .object(options)
    earlier["artifacts"] = .array([.object(artifact)])
    let decoded = try JSONDecoder().decode(CaptureSession.self, from: JSONEncoder().encode(earlier))
    #expect(decoded.options == RecordingOptions())
    #expect(decoded.artifacts.first?.captionsPath == nil)
    #expect(decoded.id == session.id)
}

@Test func capabilitiesListEveryActiveRecordingAndTheLimit() throws {
    let first = UUID(), second = UUID()
    let capabilities = AgentCapabilities(access: AgentAccessState(enabled: true, screenRecordingGranted: true), sessionRoot: "/sessions",
                                         activeSessionIDs: [first, second])
    let wire = try JSONDecoder().decode([String: JSONValue].self, from: JSONEncoder().encode(capabilities))
    #expect(wire["activeSessionIDs"] == .array([.string(first.uuidString), .string(second.uuidString)]))
    #expect(wire["activeSessionID"] == nil)
    guard case .object(let limits) = wire["limits"] else { Issue.record("Missing limits"); return }
    #expect(limits["maxConcurrentRecordings"] == .number(Double(CaptureLimits().maxConcurrentRecordings)))
    #expect(CaptureLimits().maxConcurrentRecordings > 1)
}

@Test func toolTextTellsAnAgentHowToRecordAClickThrough() throws {
    // An agent has only this text. It must name the fields that the catalog and the targets really have.
    let start = OperationCatalog.definition(for: .recordingStart)
    #expect(start.description.contains("displayRegion") && start.description.contains("\(CaptureLimits().maxConcurrentRecordings) recordings"))
    #expect(OperationCatalog.definition(for: .targetsList).description.contains("displayRegion"))
    #expect(OperationCatalog.definition(for: .recordingStop).description.contains("captionsPath"))
    guard case .object(let schema) = start.inputSchema, case .object(let properties) = schema["properties"] else {
        Issue.record("Missing schema"); return
    }
    #expect(properties["showClicks"] != nil)
    let server = MCPServer { .success($0.id, .object([:])) }
    let response = try rpc(server, #"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-11-25","capabilities":{},"clientInfo":{"name":"test","version":"1"}}}"#)
    guard case .object(let result) = response["result"], case .string(let instructions) = result["instructions"] else {
        Issue.record("Missing instructions"); return
    }
    for word in ["displayRegion", "session_mark", "showClicks", "includeCursor"] { #expect(instructions.contains(word)) }
}
