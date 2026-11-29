// Drives the real storage actor and capture service on Linux, with stand-ins for the Apple capture frameworks.
// `run.sh` compiles `App/Sources/CaptureSessions.swift` and `App/Sources/AgentCaptureService.swift` into this package.
// Each check prints PASS or FAIL. The process exits with 1 when a check fails.
import Foundation
import ShareXAgent
#if canImport(Glibc)
import Glibc
#endif

@main
@MainActor
struct Driver {
    static var failures = 0
    static let files = FileManager.default
    static let root = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/ShareX/AgentSessions", isDirectory: true)
    static let target: [String: JSONValue] = ["target": .string("display")]

    static func check(_ name: String, _ passed: Bool, _ detail: String = "") {
        print(passed ? "PASS" : "FAIL", name, passed ? "" : detail)
        if !passed { failures += 1 }
    }

    static func newService() -> AgentCaptureService {
        let service = AgentCaptureService()
        service.setEnabled(true)
        return service
    }

    static func send(_ service: AgentCaptureService, _ operation: AgentOperation, _ arguments: [String: JSONValue] = [:]) async -> AgentResponse {
        await service.execute(AgentRequest(operation: operation, arguments: arguments))
    }

    static func session(_ response: AgentResponse) -> CaptureSession? { try? response.result?.decode(CaptureSession.self) }
    static func folder(_ id: UUID) -> URL { root.appendingPathComponent(id.uuidString, isDirectory: true) }
    static func record(_ id: UUID) -> URL { root.appendingPathComponent("requests/\(id.uuidString).json") }
    static func exists(_ url: URL) -> Bool { files.fileExists(atPath: url.path) }
    static func chmod(_ url: URL, _ mode: Int) { try! files.setAttributes([.posixPermissions: mode], ofItemAtPath: url.path) }
    static func folderCount() -> Int {
        ((try? files.contentsOfDirectory(atPath: root.path)) ?? []).filter { UUID(uuidString: $0) != nil }.count
    }
    static func describe(_ response: AgentResponse) -> String {
        response.error.map { "\($0.code.rawValue): \($0.message)" } ?? "ok"
    }
    static func aged(_ manifest: Data, days: Double, artifacts: Bool = true) -> Data {
        var session = try! JSONSerialization.jsonObject(with: manifest) as! [String: Any]
        for key in ["createdAt", "startedAt", "endedAt"] {
            if let date = session[key] as? Double { session[key] = date - days * 86_400 }
        }
        if artifacts {
            session["artifacts"] = (session["artifacts"] as! [[String: Any]]).map { artifact in
                artifact.merging(["createdAt": (artifact["createdAt"] as! Double) - days * 86_400]) { $1 }
            }
        }
        return try! JSONSerialization.data(withJSONObject: session)
    }

    static func main() async {
        try? files.removeItem(at: root)
        await refusedStartRunsOnRetry()
        let (bad, good) = await unreadableFolderDoesNotBlockStorage()
        await newBehavior(bad: bad, good: good)
        await sessionListing()
        await secondManualStartHasNoEffect()
        await manualRecordingRunsAlone()
        await markersBecomeCaptions()
        await hardenedMetadataReads()
        print(failures == 0 ? "ALL PASS" : "FAILURES: \(failures)")
        exit(failures == 0 ? 0 : 1)
    }

    static func hardenedMetadataReads() async {
        let service = newService()
        let controlID = UUID(), nestedID = UUID(), fifoID = UUID()
        for id in [controlID, nestedID, fifoID] {
            try! files.createDirectory(at: folder(id), withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        }
        // Raw control character in JSON object key must return storage_failed without crashing JSONDecoder.
        try! Data("{\"id\":\"\(controlID.uuidString)\",\"bad\u{10}key\":1}".utf8).write(to: folder(controlID).appendingPathComponent("manifest.json"))
        let controlReply = await send(service, .artifactsList, ["sessionID": .string(controlID.uuidString)])
        check("control-character manifest returns storage_failed instead of crashing", controlReply.error?.code == .storageFailed, describe(controlReply))

        // Deeply nested manifest must be refused by JSONDepth before JSONDecoder recurses.
        let deep = "{\"a\":" + String(repeating: "[", count: 64) + String(repeating: "]", count: 64) + "}"
        try! Data(deep.utf8).write(to: folder(nestedID).appendingPathComponent("manifest.json"))
        let deepReply = await send(service, .artifactsList, ["sessionID": .string(nestedID.uuidString)])
        check("deeply nested manifest returns storage_failed", deepReply.error?.code == .storageFailed, describe(deepReply))

        // FIFO at manifest.json must be rejected immediately without blocking the actor.
        let fifoPath = folder(fifoID).appendingPathComponent("manifest.json").path
        #if canImport(Glibc)
        _ = mkfifo(fifoPath, 0o600)
        let fifoReply = await send(service, .artifactsList, ["sessionID": .string(fifoID.uuidString)])
        check("FIFO manifest is rejected without blocking", fifoReply.error?.code == .storageFailed, describe(fifoReply))
        #endif
        for id in [controlID, nestedID, fifoID] { try? files.removeItem(at: folder(id)) }
    }

    /// Two clicks on Start Recording reach the service before the first one owns the recording slot.
    static func secondManualStartHasNoEffect() async {
        let service = newService()
        let before = folderCount()
        async let first: Void = service.startManual(target: "display", includeCursor: true)
        async let second: Void = service.startManual(target: "display", includeCursor: true)
        _ = await (first, second)
        check("a second manual start during the first one shows no error and starts one recording",
              service.recordingError == nil && service.isRecording && folderCount() == before + 1,
              service.recordingError ?? "no error text")
        await service.stopActive()
    }

    static func refusedStartRunsOnRetry() async {
        let service = newService()
        let limit = CaptureLimits().maxConcurrentRecordings
        let running = (0..<limit).map { _ in AgentRequest(operation: .recordingStart, arguments: target) }
        var started: [AgentResponse] = []
        for request in running { started.append(await service.execute(request)) }
        let active = await capabilities(service)?.activeSessionIDs
        check("\(limit) recordings run at one time and capabilities lists them oldest first",
              limit > 1 && started.allSatisfy { session($0)?.state == .recording } && active == running.map(\.id),
              "\(started.map { describe($0) }) | \(String(describing: active))")
        let extra = AgentRequest(operation: .recordingStart, arguments: target)
        let refused = await service.execute(extra)
        check("a start above the limit is refused as busy and advises the same request ID",
              refused.error?.code == .busy && refused.retry == .sameRequestID
                && running.allSatisfy { refused.error?.message.contains($0.id.uuidString) == true }, describe(refused))
        let stopped = await send(service, .recordingStop, ["sessionID": .string(running[0].id.uuidString)])
        let afterStop = await capabilities(service)?.activeSessionIDs
        check("a stop ends its own recording and no other", session(stopped)?.state == .completed && afterStop == running.dropFirst().map(\.id),
              "\(describe(stopped)) | \(String(describing: afterStop))")
        let retried = await service.execute(extra)
        check("the refused start runs on retry with the same request ID", retried.ok && session(retried)?.id == extra.id, describe(retried))
        await service.stopActive()
        var states: [RecordingState?] = []
        for request in running + [extra] {
            states.append(session(await send(service, .recordingStatus, ["sessionID": .string(request.id.uuidString)]))?.state)
        }
        let afterAll = await capabilities(service)?.activeSessionIDs
        check("the stop action of ShareX stops every recording", states.allSatisfy { $0 == .completed } && afterAll == [] && !service.isRecording,
              "\(states) | \(String(describing: afterAll))")
    }

    static func manualRecordingRunsAlone() async {
        let service = newService()
        await service.startManual(target: "display", includeCursor: true)
        let refused = await send(service, .recordingStart, target)
        check("an agent start during a manual recording is refused as busy",
              service.recordingError == nil && service.recordingCount == 1 && refused.error?.code == .busy && refused.retry == .sameRequestID,
              describe(refused))
        await service.stopActive()
        let agent = AgentRequest(operation: .recordingStart, arguments: target)
        let started = await service.execute(agent)
        let before = folderCount()
        await service.startManual(target: "display", includeCursor: true)
        check("a manual start during an agent recording shows an error and starts nothing",
              session(started)?.state == .recording && service.recordingError != nil && service.recordingCount == 1 && folderCount() == before,
              service.recordingError ?? "no error text")
        _ = await send(service, .recordingStop, ["sessionID": .string(agent.id.uuidString)])
    }

    static func markersBecomeCaptions() async {
        let service = newService()
        func recording(_ response: AgentResponse) -> CaptureArtifact? { session(response)?.artifacts.first { $0.kind == .recording } }
        let marked = AgentRequest(operation: .recordingStart, arguments: target)
        _ = await service.execute(marked)
        _ = await send(service, .sessionMark, ["sessionID": .string(marked.id.uuidString), "label": .string("Open the login page"), "outcome": .string("passed")])
        let stopped = await send(service, .recordingStop, ["sessionID": .string(marked.id.uuidString)])
        let video = recording(stopped)?.path.map { URL(fileURLWithPath: $0) }
        let captions = recording(stopped)?.captionsPath.map { URL(fileURLWithPath: $0) }
        let text = captions.flatMap { try? String(contentsOf: $0, encoding: .utf8) }
        check("a marker of a recording becomes a caption file next to the video",
              captions != nil && captions?.lastPathComponent == SessionCaptions.fileName
                && captions?.deletingLastPathComponent() == video?.deletingLastPathComponent()
                && text?.hasPrefix("1\n00:00:00,") == true && text?.contains("Open the login page [passed]") == true,
              "\(describe(stopped)) | \(String(describing: captions?.path)) | \(text ?? "no text")")
        let late = await send(service, .sessionMark, ["sessionID": .string(marked.id.uuidString), "label": .string("After the video")])
        let lateText = captions.flatMap { try? String(contentsOf: $0, encoding: .utf8) }
        check("a marker after the stop does not change the caption file", late.ok && lateText == text, describe(late))

        let plain = AgentRequest(operation: .recordingStart, arguments: target)
        _ = await service.execute(plain)
        let plainStop = await send(service, .recordingStop, ["sessionID": .string(plain.id.uuidString)])
        let folder = recording(plainStop)?.path.map { URL(fileURLWithPath: $0).deletingLastPathComponent() }
        check("a recording without markers has no caption file",
              session(plainStop)?.state == .completed && recording(plainStop)?.captionsPath == nil
                && folder.map { !exists($0.appendingPathComponent(SessionCaptions.fileName)) } == true, describe(plainStop))
    }

    static func unreadableFolderDoesNotBlockStorage() async -> (UUID, UUID) {
        let service = newService()
        let bad = AgentRequest(operation: .screenshot, arguments: target)
        let good = AgentRequest(operation: .screenshot, arguments: target)
        let badShot = await service.execute(bad), goodShot = await service.execute(good)
        check("two screenshots are saved", session(badShot)?.state == .completed && session(goodShot)?.state == .completed, describe(badShot))
        chmod(folder(bad.id), 0o755)
        let restarted = newService()
        let listed = await send(restarted, .targetsList)
        check("one folder at mode 755 does not block gated operations after a restart", listed.ok, describe(listed))
        let named = await send(restarted, .artifactsList, ["sessionID": .string(bad.id.uuidString)])
        check("the unreadable session returns storage_failed and names its folder",
              named.error?.code == .storageFailed && (named.error?.message.contains(folder(bad.id).path) ?? false), describe(named))
        let other = await send(restarted, .artifactsList, ["sessionID": .string(good.id.uuidString)])
        check("the other session still loads", other.ok, describe(other))
        return (bad.id, good.id)
    }

    static func capabilities(_ service: AgentCaptureService) async -> AgentCapabilities? {
        let response = await send(service, .capabilities)
        return try? response.result?.decode(AgentCapabilities.self)
    }

    static func storage(_ service: AgentCaptureService) async -> AgentStorageStatus? { await capabilities(service)?.storage }

    static func newBehavior(bad: UUID, good: UUID) async {
        let cold = AgentCaptureService()
        cold.setEnabled(false)
        let coldStorage = await storage(cold)
        check("capabilities answers when access is disabled and storage has not started",
              coldStorage == AgentStorageStatus(sessionCount: folderCount(), unreadableSessions: 0), "\(String(describing: coldStorage))")
        let disabled = await send(cold, .targetsList)
        check("a gated operation is refused when access is disabled", disabled.error?.code == .disabled, describe(disabled))
        cold.setEnabled(true)
        _ = await send(cold, .targetsList)
        let warmStorage = await storage(cold)
        check("the unreadable folder is counted after storage starts",
              warmStorage == AgentStorageStatus(sessionCount: folderCount(), unreadableSessions: 1), "\(String(describing: warmStorage))")

        chmod(folder(bad), 0o700)
        let healed = await send(cold, .artifactsList, ["sessionID": .string(bad.uuidString)])
        let healedStorage = await storage(cold)
        check("a repaired folder loads without a restart", healed.ok && healedStorage?.unreadableSessions == 0, describe(healed))

        let shot = AgentRequest(operation: .screenshot, arguments: target)
        let first = await cold.execute(shot)
        let count = folderCount()
        let again = await cold.execute(shot)
        check("a success is replayed and does not run twice", first.ok && again == first && folderCount() == count, describe(again))
        let conflict = await cold.execute(AgentRequest(id: shot.id, operation: .screenshot, arguments: ["target": .string("display"), "includeCursor": .bool(true)]))
        check("the same ID with other arguments is request_conflict and advises a new request ID", conflict.error?.code == .requestConflict && conflict.retry == .newRequestID, describe(conflict))

        let twin = AgentRequest(operation: .screenshot, arguments: target)
        async let one = cold.execute(twin), two = cold.execute(twin)
        let (left, right) = await (one, two)
        check("concurrent duplicates share one result", left.ok && left == right && folderCount() == count + 1, describe(left))

        Stub.permission = false
        let denied = AgentRequest(operation: .screenshot, arguments: target)
        let deniedFirst = await cold.execute(denied)
        let deniedRecord = exists(record(denied.id))
        Stub.permission = true
        let deniedRetry = await cold.execute(denied)
        check("permission_denied at admission is not stored and the retry runs",
              deniedFirst.error?.code == .permissionDenied && deniedFirst.retry == .sameRequestID && !deniedRecord && deniedRetry.ok, describe(deniedFirst))

        Stub.targetMissing = true
        let missing = AgentRequest(operation: .recordingStart, arguments: target)
        let missingFirst = await cold.execute(missing)
        Stub.targetMissing = false
        let missingRetry = await cold.execute(missing)
        check("target_not_found at admission is not stored and the retry runs",
              missingFirst.error?.code == .targetNotFound && session(missingRetry)?.state == .recording, describe(missingRetry))
        _ = await send(cold, .recordingStop, ["sessionID": .string(missing.id.uuidString)])

        Stub.captureFails = true
        let failing = AgentRequest(operation: .screenshot, arguments: target)
        let failedFirst = await cold.execute(failing)
        Stub.captureFails = false
        let failedRetry = await cold.execute(failing)
        let failedSession = await send(cold, .artifactsList, ["sessionID": .string(failing.id.uuidString)])
        check("a failure after the session exists is replayed and never runs twice",
              failedFirst.error?.code == .captureFailed && failedFirst.retry == .newRequestID && failedRetry == failedFirst && session(failedSession)?.state == .failed
                && session(failedSession)?.artifacts.count == 1, describe(failedRetry))

        Stub.permission = false
        let checkpoint = AgentRequest(operation: .screenshot, arguments: ["target": .string("display"), "sessionID": .string(shot.id.uuidString)])
        let checkpointFirst = await cold.execute(checkpoint)
        Stub.permission = true
        let checkpointRetry = await cold.execute(checkpoint)
        let checkpointAgain = await cold.execute(checkpoint)
        check("a refused checkpoint runs on retry and writes one artifact",
              checkpointFirst.error?.code == .permissionDenied && session(checkpointRetry)?.artifacts.count == 2 && checkpointAgain == checkpointRetry,
              describe(checkpointRetry))

        Stub.captureFails = true
        let brokenCheckpoint = AgentRequest(operation: .screenshot, arguments: ["target": .string("display"), "sessionID": .string(shot.id.uuidString)])
        let brokenFirst = await cold.execute(brokenCheckpoint)
        Stub.captureFails = false
        let brokenRetry = await cold.execute(brokenCheckpoint)
        let afterBroken = await send(cold, .artifactsList, ["sessionID": .string(shot.id.uuidString)])
        check("a checkpoint that failed after its artifact record is replayed",
              brokenFirst.error?.code == .captureFailed && brokenRetry == brokenFirst && session(afterBroken)?.artifacts.count == 3
                && session(afterBroken)?.artifacts.last?.state == .failed, describe(brokenRetry))

        let mark = AgentRequest(operation: .sessionMark, arguments: ["sessionID": .string(shot.id.uuidString), "label": .string("step")])
        let markFirst = await cold.execute(mark), markAgain = await cold.execute(mark)
        check("a marker is written once", markFirst.ok && markAgain == markFirst && session(markFirst)?.markers.count == 1, describe(markFirst))

        let ghost = AgentRequest(operation: .recordingStop, arguments: ["sessionID": .string(UUID().uuidString)])
        let ghostStop = await cold.execute(ghost)
        check("a refused request leaves no request record and a stored success keeps one",
              ghostStop.error?.code == .sessionNotFound && !exists(record(ghost.id)) && exists(record(shot.id)), describe(ghostStop))

        let unfinished = AgentRequest(operation: .recordingStart, arguments: target)
        let unfinishedStart = await cold.execute(unfinished)
        let lost = AgentRequest(operation: .screenshot, arguments: target)
        try! JSONEncoder().encode(CaptureSessions.RequestRecord(request: lost, response: nil)).write(to: record(lost.id))
        for expired in [shot.id, checkpoint.id, mark.id, missing.id] {
            try! files.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -8 * 86_400)], ofItemAtPath: record(expired).path)
        }
        try! files.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -6 * 86_400)], ofItemAtPath: record(twin.id).path)
        let restarted = newService()
        let before = folderCount()
        let lostFirst = await restarted.execute(lost), lostAgain = await restarted.execute(lost)
        check("a request that a restart interrupted becomes interrupted and never runs",
              lostFirst.error?.code == .interrupted && lostFirst.retry == .newRequestID && lostAgain == lostFirst && folderCount() == before, describe(lostFirst))
        check("request records older than 7 days are deleted when storage starts", !exists(record(shot.id)) && exists(record(twin.id)))
        let recovered = await send(restarted, .recordingStatus, ["sessionID": .string(unfinished.id.uuidString)])
        check("recovery still marks an unfinished recording interrupted",
              session(unfinishedStart)?.state == .recording && session(recovered)?.state == .interrupted, describe(recovered))

        let reusedShot = await restarted.execute(shot), reusedCheckpoint = await restarted.execute(checkpoint), reusedMark = await restarted.execute(mark)
        let afterReuse = await send(restarted, .artifactsList, ["sessionID": .string(shot.id.uuidString)])
        check("a request ID whose record expired never writes a second time",
              reusedShot.error?.code == .requestConflict && !exists(record(shot.id))
                && reusedCheckpoint.error?.code == .requestConflict && reusedMark.error?.code == .requestConflict
                && session(afterReuse)?.artifacts.map(\.state) == [.completed, .completed, .failed] && session(afterReuse)?.markers.count == 1
                && folderCount() == before,
              "\(describe(reusedShot)) | \(describe(reusedCheckpoint)) | \(describe(reusedMark))")

        let startManifest = folder(missing.id).appendingPathComponent("manifest.json")
        let startBefore = try! Data(contentsOf: startManifest)
        check("the start record expired and its session is still completed",
              !exists(record(missing.id)) && (try? JSONDecoder().decode(CaptureSession.self, from: startBefore))?.state == .completed)
        let reusedStart = await restarted.execute(missing)
        let startAfter = try! Data(contentsOf: startManifest)
        let startSession = try? JSONDecoder().decode(CaptureSession.self, from: startAfter)
        check("a start that reuses the ID of a finished session returns request_conflict",
              reusedStart.error?.code == .requestConflict, describe(reusedStart))
        check("the reused start leaves the old session manifest byte-identical", startAfter == startBefore,
              "state: \(String(describing: startSession?.state)), stopReason: \(String(describing: startSession?.stopReason)), \(startBefore.count) -> \(startAfter.count) bytes")
        check("the reused start stores no request record", !exists(record(missing.id)))
        let reusedAgain = await restarted.execute(missing)
        let reusedOther = await restarted.execute(AgentRequest(id: missing.id, operation: .recordingStart, arguments: ["target": .string("display"), "fps": .number(15)]))
        check("the reused start ID conflicts on every later request, with the same or other arguments",
              reusedAgain.error?.code == .requestConflict && reusedOther.error?.code == .requestConflict
                && (try? Data(contentsOf: startManifest)) == startBefore && !exists(record(missing.id)),
              "\(describe(reusedAgain)) | \(describe(reusedOther))")
        let afterConflict = AgentRequest(operation: .recordingStart, arguments: target)
        let afterConflictStart = await restarted.execute(afterConflict)
        let afterConflictStop = await send(restarted, .recordingStop, ["sessionID": .string(afterConflict.id.uuidString)])
        check("the refused start does not hold the recording slot",
              session(afterConflictStart)?.state == .recording && session(afterConflictStop)?.state == .completed, describe(afterConflictStart))

        chmod(root, 0o755)
        let fresh = newService()
        let blocked = await send(fresh, .targetsList)
        chmod(root, 0o700)
        let unblocked = await send(fresh, .targetsList)
        check("a failed storage start is retried on the next request", blocked.error?.code == .storageFailed && unblocked.ok, describe(unblocked))

        let baseline = await storage(fresh)
        try! files.removeItem(at: folder(twin.id))
        let afterRemoval = await storage(fresh)
        check("the session count follows a folder deleted by hand",
              baseline != nil && afterRemoval?.sessionCount == (baseline?.sessionCount ?? 0) - 1, "\(String(describing: afterRemoval))")

        let fillers = (folderCount()..<2048).map { _ in plant() }
        let full = AgentRequest(operation: .screenshot, arguments: target)
        let limited = await fresh.execute(full)
        check("the session limit returns the contract message",
              limited.error == AgentFailure(.limitReached, "The session limit is reached. Delete old captures in ShareX Settings > Agents."), describe(limited))
        let limitedStorage = await storage(fresh)
        check("capabilities reports the full store", limitedStorage?.sessionCount == 2048 && limitedStorage?.sessionLimit == 2048)
        for filler in fillers { try! files.removeItem(at: filler) }
        let afterCleanup = await fresh.execute(full)
        check("capture works again after folders are deleted by hand, with the same request ID", afterCleanup.ok, describe(afterCleanup))

        let manifest = folder(shot.id).appendingPathComponent("manifest.json")
        let shotData = try! Data(contentsOf: manifest)
        try! aged(shotData, days: 31, artifacts: false).write(to: manifest)
        let newerArtifact = await fresh.oldCaptures()
        check("a final session that ended 31 days ago and holds a newer artifact is not an old capture", newerArtifact.isEmpty, "\(newerArtifact)")
        let oldData = aged(shotData, days: 31)
        try! oldData.write(to: manifest)
        let unreadableID = UUID(), liveID = UUID()
        let unreadableOld = folder(unreadableID)
        try! files.createDirectory(at: unreadableOld, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        try! oldData.write(to: unreadableOld.appendingPathComponent("manifest.json"))
        chmod(unreadableOld, 0o755)
        var live = try! JSONSerialization.jsonObject(with: oldData) as! [String: Any]
        live["state"] = "recording"
        live["createdAt"] = (live["createdAt"] as! Double) - 40 * 86_400
        live.removeValue(forKey: "endedAt")
        let liveOld = folder(liveID)
        try! files.createDirectory(at: liveOld, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        try! JSONSerialization.data(withJSONObject: live).write(to: liveOld.appendingPathComponent("manifest.json"))
        let counted = await fresh.oldCaptures()
        check("only a final session older than 30 days counts as an old capture", counted == [shot.id], "\(counted)")
        let lateManifest = folder(failing.id).appendingPathComponent("manifest.json")
        let lateData = try! Data(contentsOf: lateManifest)
        try! aged(lateData, days: 31).write(to: lateManifest)
        await fresh.deleteOldCaptures(counted)
        check("deletion removes the counted old session and keeps the live, unreadable and recent sessions",
              !exists(folder(shot.id)) && exists(unreadableOld) && exists(liveOld) && exists(folder(good)))
        check("a session that became old after the count is not deleted", exists(folder(failing.id)))
        check("the observed storage status follows the deletion",
              fresh.storage == AgentStorageStatus(sessionCount: folderCount(), unreadableSessions: 1), "\(fresh.storage)")
        let recounted = await fresh.oldCaptures()
        try? lateData.write(to: lateManifest)
        await fresh.deleteOldCaptures(recounted + [unreadableID, liveID, good])
        check("deletion skips a counted session that is no longer old, and a live, an unreadable and a recent session that are named",
              recounted == [failing.id] && exists(folder(failing.id)) && exists(unreadableOld) && exists(liveOld) && exists(folder(good)),
              "\(recounted)")
        let countAfter = await fresh.oldCaptures()
        check("a later count finds nothing to delete", countAfter.isEmpty, "\(countAfter)")
    }

    static func plant() -> URL {
        let url = folder(UUID())
        try! files.createDirectory(at: url, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        return url
    }

    static func sessionListing() async {
        let service = newService()
        func counted(_ name: String, _ status: AgentStorageStatus?, _ expected: Int, _ also: Bool = true) {
            check(name, also && status?.sessionCount == expected && folderCount() == expected,
                  "expected \(expected), on disk \(folderCount()), reported \(String(describing: status?.sessionCount)), other conditions \(also)")
        }
        let start = await storage(service), repeated = await storage(service)
        let base = folderCount()
        counted("two storage reads with no change between them are equal", repeated, base, start != nil && repeated == start)

        let shot = AgentRequest(operation: .screenshot, arguments: target), spare = AgentRequest(operation: .screenshot, arguments: target)
        let taken = await service.execute(shot)
        counted("the session count follows a session created through the service", await storage(service), base + 1, taken.ok)
        let planted = plant()
        counted("the session count follows a folder added by hand", await storage(service), base + 2)
        try! files.removeItem(at: planted)
        counted("the session count follows that folder deleted by hand", await storage(service), base + 1)

        let spared = await service.execute(spare)
        for id in [shot.id, spare.id] {
            let manifest = folder(id).appendingPathComponent("manifest.json")
            try! aged(Data(contentsOf: manifest), days: 31).write(to: manifest)
        }
        let old = await service.oldCaptures().filter { $0 != spare.id }
        await service.deleteOldCaptures(old)
        counted("the session count follows old captures deleted through the service", await storage(service), base + 2 - old.count,
                spared.ok && old.contains(shot.id) && !exists(folder(shot.id)))

        // A filesystem with coarse dates keeps the folder date through a change that follows a listing at once.
        // The fixed date gives the storage actor that condition. The service is not called while the date is fixed.
        let store = CaptureSessions()
        let fixed = Date(timeIntervalSince1970: 1_700_000_000)
        func fixDate() -> Bool {
            try! files.setAttributes([.modificationDate: fixed], ofItemAtPath: root.path)
            return (try! files.attributesOfItem(atPath: root.path))[.modificationDate] as? Date == fixed
        }
        var dateHeld = fixDate()
        let listed = await store.storage().sessionCount
        let direct = CaptureSession(source: CaptureTarget(token: "display", kind: .display, name: "Direct", widthPoints: 100, heightPoints: 50, pixelScale: 1),
                                    selection: CaptureSelection(target: "display"))
        try! await store.create(direct)
        dateHeld = fixDate() && dateHeld
        counted("a session created while the folder date stays the same is counted", await store.storage(), listed + 1, dateHeld)
        await store.deleteOldCaptures([spare.id])
        dateHeld = fixDate() && dateHeld
        counted("old captures deleted while the folder date stays the same are not counted", await store.storage(), listed,
                dateHeld && !exists(folder(spare.id)))
        try! files.removeItem(at: folder(direct.id))
        counted("the service count follows the changes that were made outside it", await storage(service), listed - 1)
    }
}
