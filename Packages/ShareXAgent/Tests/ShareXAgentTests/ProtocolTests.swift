import Foundation
import Testing
@testable import ShareXAgent

@Test func catalogContainsEveryOperationOnce() {
    #expect(Set(OperationCatalog.definitions.map(\.operation)) == Set(AgentOperation.allCases))
    #expect(OperationCatalog.definitions.count == 8)
}

@Test func commandRoundTripAndDefaults() throws {
    let request = AgentRequest(operation: .recordingStart, arguments: ["target": .string("opaque-token")])
    let decoded = try JSONDecoder().decode(AgentRequest.self, from: request.canonicalData())
    #expect(decoded == request)
    #expect(try OperationCatalog.validate(decoded) == .recordingStart(CaptureSelection(target: "opaque-token"), RecordingOptions()))
}

@Test func strictBoundaryRejectsUnknownAndWrongFields() {
    let cases: [[String: JSONValue]] = [
        [:], ["target": .number(2)], ["target": .string("a"), "path": .string("/tmp/overwrite")],
        ["target": .string("a"), "fps": .number(30.5)], ["target": .string("a"), "maxBytes": .number(2_147_483_649)],
        ["target": .string("a"), "region": .object(["x": .number(-1), "y": .number(0), "width": .number(20), "height": .number(20)])],
        ["target": .string("a"), "region": .object(["x": .number(0), "y": .number(0), "width": .number(0), "height": .number(20)])]
    ]
    for arguments in cases {
        #expect(throws: AgentFailure.self) { try OperationCatalog.validate(AgentRequest(operation: .recordingStart, arguments: arguments)) }
    }
}

@Test func markersKeepTestOutcomeSeparateFromCapture() throws {
    let id = UUID()
    let request = AgentRequest(operation: .sessionMark, arguments: ["sessionID": .string(id.uuidString), "label": .string("login"), "outcome": .string("failed")])
    #expect(try OperationCatalog.validate(request) == .sessionMark(id, label: "login", outcome: .failed))
    let bad = AgentRequest(operation: .sessionMark, arguments: ["sessionID": .string(id.uuidString), "label": .string("login"), "outcome": .string("complete")])
    #expect(throws: AgentFailure.self) { try OperationCatalog.validate(bad) }
}

@Test func equivalentObjectOrderHasSameRequestFingerprint() throws {
    let id = UUID()
    let a = AgentRequest(id: id, operation: .screenshot, arguments: ["target": .string("a"), "includeCursor": .bool(true)])
    let b = AgentRequest(id: id, operation: .screenshot, arguments: ["includeCursor": .bool(true), "target": .string("a")])
    #expect(try a.canonicalData() == b.canonicalData())
    let c = AgentRequest(id: id, operation: .screenshot, arguments: ["target": .string("b")])
    #expect(try a.canonicalData() != c.canonicalData())
}

@Test func responsePreservesActionableFailure() throws {
    let response = AgentResponse.failure(UUID(), AgentFailure(.permissionDenied, "Grant Screen Recording permission in Settings."), stored: false)
    #expect(try JSONDecoder().decode(AgentResponse.self, from: JSONEncoder().encode(response)) == response)
    #expect(response.result == nil)
    #expect(!response.ok)
}

@Test func failureStatesWhichRequestIDToUseNext() throws {
    let id = UUID()
    // The same cause gives different advice. Only the request store decides it.
    let refused = AgentResponse.failure(id, AgentFailure(.permissionDenied, "Refused before capture."), stored: false)
    let recorded = AgentResponse.failure(id, AgentFailure(.permissionDenied, "Revoked during capture."), stored: true)
    #expect(refused.retry == .sameRequestID)
    #expect(recorded.retry == .newRequestID)
    // A request ID that belongs to other content is finished, although this failure is not stored.
    #expect(AgentResponse.failure(id, AgentFailure(.requestConflict, "Other content."), stored: false).retry == .newRequestID)
    #expect(AgentResponse.success(id, .null).retry == nil)

    let wire = try JSONDecoder().decode([String: JSONValue].self, from: JSONEncoder().encode(refused))
    #expect(wire["retry"] == .string("same_request_id"))
    #expect(try JSONDecoder().decode([String: JSONValue].self, from: JSONEncoder().encode(AgentResponse.success(id, .null)))["retry"] == nil)
}

@Test func storedFailureFromAnEarlierVersionGainsAdviceOnReplay() throws {
    let id = UUID()
    let earlier = #"{"version":1,"id":"\#(id.uuidString)","ok":false,"error":{"code":"capture_failed","message":"The screenshot failed."}}"#
    let stored = try JSONDecoder().decode(AgentResponse.self, from: Data(earlier.utf8))
    #expect(stored.retry == nil)
    #expect(stored.replayed.retry == .newRequestID)
    #expect(stored.replayed.error == stored.error)
    let success = AgentResponse.success(id, .object(["state": .string("completed")]))
    #expect(success.replayed == success)
}

@Test func errorCodesKeepTheirWireNames() {
    // Clients and the guide match on these strings, so a rename is a protocol change.
    let codes: [AgentErrorCode] = [.interrupted, .startupTimeout, .unavailable, .connectionLost, .timeout]
    #expect(codes.map(\.rawValue) == ["interrupted", "startup_timeout", "unavailable", "connection_lost", "timeout"])
}

@Test func replyWithAnErrorCodeFromANewerAppStillDecodes() throws {
    let id = UUID()
    let newer = #"{"version":1,"id":"\#(id.uuidString)","ok":false,"retry":"same_request_id","#
        + #""error":{"code":"quota_exceeded","message":"The daily capture quota is used."}}"#
    let response = try JSONDecoder().decode(AgentResponse.self, from: Data(newer.utf8))
    #expect(response.error?.code == .internalError)
    #expect(response.error?.message == "The daily capture quota is used.")
    #expect(response.retry == .sameRequestID)
    // A known code is not changed.
    let known = try JSONDecoder().decode(AgentFailure.self, from: Data(#"{"code":"connection_lost","message":"Closed."}"#.utf8))
    #expect(known.code == .connectionLost)
    #expect(throws: DecodingError.self) {
        try JSONDecoder().decode(AgentFailure.self, from: Data(#"{"code":7,"message":"Not a string."}"#.utf8))
    }
}
