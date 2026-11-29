import Foundation
import Testing
@testable import ShareXAgent
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

private struct AgentSplitMix64: RandomNumberGenerator {
    var state: UInt64
    init(_ seed: UInt64) { state = seed }
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}

private let agentFuzzSeed = UInt64(ProcessInfo.processInfo.environment["FUZZ_SEED"] ?? "") ?? 0x5AE7_A6E7
private let agentFuzzScale = max(1, Int(ProcessInfo.processInfo.environment["FUZZ_SCALE"] ?? "") ?? 1)

@Suite(.serialized)
struct AgentFuzzTests {
    @Test func fuzzJSONDepthControlCharactersAndDecoderSafety() {
        var rng = AgentSplitMix64(agentFuzzSeed)
        let server = MCPServer { .success($0.id, .object([:])) }
        // Every unescaped ASCII control byte 0x00...0x1F inside a JSON key or value must be refused safely without trapping.
        for ascii in UInt8(0)...UInt8(0x1f) {
            var keyPayload = Array(#"{"jsonrpc":"2.0","id":1,"method":"ping","k"#.utf8)
            keyPayload.append(ascii)
            keyPayload.append(contentsOf: #"ey":1}"#.utf8)
            let keyData = Data(keyPayload)
            #expect(!JSONDepth.isWithinLimit(keyData))
            let reply = server.handle(keyData)
            if case .object(let obj) = reply { #expect(obj["error"] != nil) }
            else { Issue.record("Expected JSON-RPC error for control byte \(ascii)") }

            var reqPayload = Array(#"{"version":1,"id":"\#(UUID().uuidString)","operation":"capabilities","arguments":{"a"#.utf8)
            reqPayload.append(ascii)
            reqPayload.append(contentsOf: #"b":1}}"#.utf8)
            #expect(!JSONDepth.isWithinLimit(Data(reqPayload)))
        }
        // Invalid UTF-8 sequences in keys/strings (which previously trapped FoundationEssentials' JSONDecoder.swift:1193)
        // and malformed escapes / unpaired UTF-16 surrogates must be refused safely without trapping.
        let invalidUTF8AndEscapes: [[UInt8]] = [
            Array(#"{"jsonrpc":"2.0","id":1,"method":"ping","k"#.utf8) + [0xFF] + Array(#"y":1}"#.utf8),
            Array(#"{"jsonrpc":"2.0","id":1,"method":"ping","k"#.utf8) + [0xC0, 0xAF] + Array(#"y":1}"#.utf8),
            Array(#"{"jsonrpc":"2.0","id":1,"method":"ping","k"#.utf8) + [0xED, 0xA0, 0x80] + Array(#"y":1}"#.utf8),
            Array(#"{"jsonrpc":"2.0","id":1,"method":"ping","k"#.utf8) + [0xF4, 0x90, 0x80, 0x80] + Array(#"y":1}"#.utf8),
            Array(#"{"jsonrpc":"2.0","id":1,"method":"ping","k\uD800y":1}"#.utf8),
            Array(#"{"jsonrpc":"2.0","id":1,"method":"ping","k\uDC00y":1}"#.utf8),
            Array(#"{"jsonrpc":"2.0","id":1,"method":"ping","k\xy":1}"#.utf8),
            Array(#"{"jsonrpc":"2.0","id":1,"method":"ping","k\u123Gy":1}"#.utf8)
        ]
        for raw in invalidUTF8AndEscapes {
            let payload = Data(raw)
            #expect(!JSONDepth.isWithinLimit(payload))
            if case .object(let obj) = server.handle(payload) { #expect(obj["error"] != nil) }
            else { Issue.record("Expected JSON-RPC error for invalid UTF-8 / escape payload") }
        }
        // Valid multi-byte UTF-8 and valid UTF-16 surrogate pairs must still be accepted.
        let validUTF8 = Data(#"{"jsonrpc":"2.0","id":1,"method":"ping","params":{"note":"中文 🎯 \uD83D\uDE00 \u0000"}}"#.utf8)
        #expect(JSONDepth.isWithinLimit(validUTF8))
        if case .object(let obj) = server.handle(validUTF8) { #expect(obj["result"] == .object([:])) }
        else { Issue.record("Expected valid UTF-8 ping to succeed") }
        // Random & mutated JSON bytes fuzzed through JSONDepth + MCPServer.handle + AgentRequest decode.
        let validTemplates = [
            Data(#"{"jsonrpc":"2.0","id":1,"method":"ping"}"#.utf8),
            Data(#"{"jsonrpc":"2.0","id":"abc","method":"initialize","params":{"protocolVersion":"2025-11-25","capabilities":{},"clientInfo":{"name":"f","version":"1"}}}"#.utf8),
            Data(#"{"version":1,"id":"\#(UUID().uuidString)","operation":"screenshot","arguments":{"target":"d1"}}"#.utf8)
        ]
        for i in 0..<(10_000 * agentFuzzScale) {
            let data: Data
            switch i % 4 {
            case 0:
                let length = Int.random(in: 0...192, using: &rng)
                data = Data((0..<length).map { _ in UInt8.random(in: 0...255, using: &rng) })
            case 1:
                var bytes = [UInt8](validTemplates[i % validTemplates.count])
                for _ in 0..<Int.random(in: 1...6, using: &rng) {
                    bytes[Int.random(in: 0..<bytes.count, using: &rng)] = UInt8.random(in: 0...255, using: &rng)
                }
                data = Data(bytes)
            case 2:
                let depth = Int.random(in: 1...128, using: &rng)
                data = Data((String(repeating: "[", count: depth) + String(repeating: "]", count: depth)).utf8)
            default:
                let base = validTemplates[i % validTemplates.count]
                data = base.prefix(Int.random(in: 0...base.count, using: &rng))
            }
            _ = server.handle(data)
            if JSONDepth.isWithinLimit(data) {
                _ = try? JSONDecoder().decode(AgentRequest.self, from: data)
                _ = try? JSONDecoder().decode(AgentResponse.self, from: data)
            }
        }
    }

    @Test func fuzzCLIAndOperationCatalogValidation() {
        var rng = AgentSplitMix64(agentFuzzSeed &+ 1)
        let verbs: [[String]] = [
            [], ["help"], ["--help"], ["mcp"], ["capabilities"], ["targets", "list"], ["screenshot"],
            ["recording", "start"], ["recording", "status"], ["recording", "stop"],
            ["session", "mark"], ["artifacts", "list"], ["unknown"], ["targets"], ["recording", "bad"]
        ]
        let flags = ["--target", "--region", "--session", "--duration", "--fps", "--max-bytes", "--label", "--outcome", "--include-cursor", "--request-id", "--bogus"]
        let values = [
            "", "display", UUID().uuidString, "0,0,100,100", "-1,0,10,10", "0,0,NaN,10", "1e309,0,1,1",
            "0,0,1,2,3", "30", "30.5", "0", "-5", "7200", "7201", "1048576", "2147483648", "2147483649",
            "inf", "-inf", "NaN", "passed", "failed", "unknown", "other", String(repeating: "a", count: 600),
            "line1\nline2 --> \0"
        ]
        for _ in 0..<(10_000 * agentFuzzScale) {
            var args = verbs.randomElement(using: &rng)!
            for _ in 0..<Int.random(in: 0...6, using: &rng) {
                args.append(flags.randomElement(using: &rng)!)
                if Bool.random(using: &rng) { args.append(values.randomElement(using: &rng)!) }
            }
            do {
                let invocation = try AgentCLI.parse(args)
                if case .request(let request) = invocation {
                    let command = try OperationCatalog.validate(request)
                    // Any validated request must stay under the canonical byte limit.
                    #expect((try request.canonicalData()).count <= CaptureLimits().maxRequestBytes)
                    if case .recordingStart(_, let opts) = command {
                        #expect((1...60).contains(opts.fps))
                        #expect(opts.maxDurationSeconds >= 1 && opts.maxDurationSeconds <= Double(CaptureLimits().maxDurationSeconds))
                        #expect(opts.maxBytes >= 1_048_576 && opts.maxBytes <= CaptureLimits().maxRecordingBytes)
                    }
                }
            } catch let failure as AgentFailure {
                #expect(AgentCLI.exitCode(for: failure) != 0)
            } catch {
                Issue.record("Unexpected non-AgentFailure error: \(error)")
            }
        }
    }

    @Test func fuzzSessionCaptionsInvariantsAndInjectionSafety() {
        var rng = AgentSplitMix64(agentFuzzSeed &+ 2)
        let start = Date(timeIntervalSinceReferenceDate: 100_000)
        let extremeDurations: [Double] = [
            -.infinity, -1e18, -1, -0.0, 0, 1e-9, 0.0004, 0.001, 0.002, 1, 10, 7200,
            1e9, 1e15, 1e18, .greatestFiniteMagnitude, .infinity, .nan
        ]
        let trickyLabels = [
            "", "   ", "\n\r\n", "normal", "a --> b", "a ---> b", "a ----> b", "----->",
            "line1\r\n\r\nline2", "null\0byte", "-->\n--->\n---->", "emoji 🎯 --> ✅"
        ]
        let outcomes: [TestOutcome?] = [nil, .passed, .failed, .unknown]
        for _ in 0..<(5_000 * agentFuzzScale) {
            let duration = Bool.random(using: &rng) ? extremeDurations.randomElement(using: &rng)! : Double.random(in: -5...10_000, using: &rng)
            let count = Int.random(in: 0...12, using: &rng)
            let markers = (0..<count).map { _ -> SessionMarker in
                let offset: Double = Bool.random(using: &rng)
                    ? [-1e12, -5, -0.001, 0, duration - 0.0001, duration, duration + 1, 1e18, .nan, .infinity].randomElement(using: &rng)!
                    : Double.random(in: -2...max(1, min(duration.isFinite ? duration : 10, 10_000)), using: &rng)
                return SessionMarker(timestamp: start.addingTimeInterval(offset),
                                     label: trickyLabels.randomElement(using: &rng)!,
                                     outcome: outcomes.randomElement(using: &rng)!)
            }
            guard let srt = SessionCaptions.subRip(markers: markers, startedAt: start, videoSeconds: duration) else { continue }
            let cues = srt.components(separatedBy: "\n\n")
            for (idx, cue) in cues.enumerated() {
                let lines = cue.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
                let nonTrailing = lines.last == "" ? Array(lines.dropLast()) : lines
                #expect(nonTrailing.count >= 3, "Malformed cue: \(cue)")
                #expect(nonTrailing[0] == "\(idx + 1)")
                let timing = nonTrailing[1].components(separatedBy: " --> ")
                #expect(timing.count == 2)
                #expect(timing[0] < timing[1], "Cue must have positive duration: \(nonTrailing[1])")
                for textLine in nonTrailing.dropFirst(2) {
                    #expect(!textLine.isEmpty)
                    #expect(!textLine.contains("-->"), "Unescaped SRT arrow in cue text: \(textLine)")
                    #expect(!textLine.contains("\0"), "NUL byte leaked into SRT cue")
                }
            }
        }
    }

    @Test func fuzzCaptureGeometryValidationPlacementAndRecordingSize() {
        var rng = AgentSplitMix64(agentFuzzSeed &+ 3)
        let floats: [Double] = [-.infinity, -.greatestFiniteMagnitude, -1e308, -100, 0, 0.25, 1, 100, 1920, 1e308, .greatestFiniteMagnitude, .infinity, .nan]
        let ints = [Int.min, -100, -1, 0, 1, 2, 3, 1920, 3840, 3841, 7680, 100_000, Int.max]
        func randDouble() -> Double { Bool.random(using: &rng) ? floats.randomElement(using: &rng)! : Double.random(in: -4000...8000, using: &rng) }
        for _ in 0..<(8_000 * agentFuzzScale) {
            let win = CaptureRegion(x: randDouble(), y: randDouble(), width: randDouble(), height: randDouble())
            let displayCount = Int.random(in: 0...4, using: &rng)
            var displays: [(token: String, frame: CaptureRegion)] = []
            var targets: [String: CaptureTarget] = [:]
            for d in 0..<displayCount {
                let token = "d\(d)"
                let frame = CaptureRegion(x: randDouble(), y: randDouble(), width: randDouble(), height: randDouble())
                displays.append((token, frame))
                targets[token] = CaptureTarget(token: token, kind: .display, name: token, widthPoints: frame.width, heightPoints: frame.height, pixelScale: 2)
            }
            if let placed = CaptureGeometry.placement(of: win, on: displays), let target = targets[placed.display] {
                #expect(placed.region.x >= 0 && placed.region.y >= 0 && placed.region.width > 0 && placed.region.height > 0)
                #expect((try? CaptureGeometry.validate(region: placed.region, target: target)) != nil)
            }
            let w = ints.randomElement(using: &rng)!, h = ints.randomElement(using: &rng)!
            if let size = try? CaptureGeometry.recordingSize(widthPixels: w, heightPixels: h) {
                #expect(size.width >= 2 && size.height >= 2)
                #expect(size.width % 2 == 0 && size.height % 2 == 0)
                #expect(size.width <= CaptureLimits().maxWidthPixels && size.height <= CaptureLimits().maxHeightPixels)
            }
        }
    }

    @Test func fuzzLocalTransportHostileFramesAndControlCharsStayAlive() throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let endpoint = AgentEndpoint(directory: root.path)
        let server = try LocalAgentServer(endpoint: endpoint) { .success($0.id, .object([:])) }
        defer { server.stop() }

        // 1. Infinite/NaN client timeouts must never trap Deadline.
        #expect(try LocalAgentClient(endpoint: endpoint, timeout: .infinity).send(AgentRequest(operation: .capabilities)).ok)
        #expect(throws: AgentFailure.self) {
            try LocalAgentClient(endpoint: endpoint, timeout: .nan).send(AgentRequest(operation: .capabilities))
        }
        // 2. Embedded NUL in socket path must be rejected cleanly.
        #expect(throws: AgentFailure.self) {
            try LocalAgentServer(endpoint: AgentEndpoint(directory: root.path + "/bad\0dir")) { .success($0.id, .null) }
        }
        // 3. Control-character JSON key frame over raw Unix socket must not crash the server process.
        let controlBody = Data("{\"version\":1,\"id\":\"\(UUID().uuidString)\",\"operation\":\"capabilities\",\"arguments\":{\"a\u{10}b\":1}}".utf8)
        let hugeHeaderNoBody: [UInt8] = [0x00, 0x00, 0xFF, 0xFF] // 65535 claimed, 0 sent -> closes immediately
        let overMaxHeader: [UInt8] = [0x00, 0x80, 0x00, 0x00] // 8 MiB claimed -> rejected by server limit
        var framedControl = withUnsafeBytes(of: UInt32(controlBody.count).bigEndian) { Array($0) }
        framedControl.append(contentsOf: controlBody)
        for payload in [framedControl, hugeHeaderNoBody, overMaxHeader] {
            let fd = try connectRaw(endpoint)
            defer { close(fd) }
            _ = payload.withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
            _ = shutdown(fd, Int32(SHUT_WR))
            var b: UInt8 = 0
            _ = read(fd, &b, 1)
        }
        // Listener must still answer valid requests cleanly.
        #expect(try LocalAgentClient(endpoint: endpoint).send(AgentRequest(operation: .capabilities)).ok)
    }

    @Test func fuzzScreenshotPreviewRejectsSymlinksAndUnsafePaths() throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let realPNG = root.appendingPathComponent("real.png")
        try Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0, 0, 0, 0]).write(to: realPNG)
        let symlink = root.appendingPathComponent("link.png")
        try FileManager.default.createSymbolicLink(at: symlink, withDestinationURL: realPNG)

        func response(path: String) throws -> AgentResponse {
            let id = UUID()
            let display = CaptureTarget(token: "d", kind: .display, name: "D", widthPoints: 10, heightPoints: 10, pixelScale: 1)
            var session = CaptureSession(source: display, selection: CaptureSelection(target: "d"))
            var artifact = CaptureArtifact(id: id, kind: .screenshot, state: .completed)
            artifact.path = path
            session.artifacts = [artifact]
            return .success(id, try JSONValue.encode(session))
        }
        #expect(ScreenshotPreview.imageBlock(for: try response(path: symlink.path)) == nil)
        #expect(ScreenshotPreview.imageBlock(for: try response(path: root.path)) == nil)
        #expect(ScreenshotPreview.imageBlock(for: try response(path: realPNG.path + "\0extra")) == nil)
        #expect(ScreenshotPreview.imageBlock(for: try response(path: "")) == nil)
    }
}

private func connectRaw(_ endpoint: AgentEndpoint) throws -> Int32 {
    #if canImport(Darwin)
    let descriptor = socket(AF_UNIX, SOCK_STREAM, 0)
    #else
    let descriptor = socket(AF_UNIX, Int32(SOCK_STREAM.rawValue), 0)
    #endif
    guard descriptor >= 0 else { throw AgentFailure(.internalError, "socket failed") }
    var address = sockaddr_un()
    address.sun_family = sa_family_t(AF_UNIX)
    #if canImport(Darwin)
    address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
    #endif
    let bytes = Array(endpoint.socketPath.utf8) + [0]
    withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: bytes) }
    let rc = withUnsafePointer(to: &address) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
    }
    guard rc == 0 else { close(descriptor); throw AgentFailure(.internalError, "connect failed") }
    var timeout = timeval(tv_sec: 2, tv_usec: 0)
    _ = setsockopt(descriptor, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
    return descriptor
}
