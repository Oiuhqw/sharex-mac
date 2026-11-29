import AppKit
import Observation
import ShareXAgent

@MainActor
@Observable
final class AgentCaptureService {
    static let enabledDefaultsKey = "agentCaptureEnabled"
    private(set) var storage = AgentStorageStatus()
    private(set) var enabled: Bool
    @ObservationIgnored private let targets = CaptureTargets()
    @ObservationIgnored private let sessions: CaptureSessions
    @ObservationIgnored private var storageReady: Task<Void, Error>?
    /// The recordings that run now, oldest first.
    private var recordings: [ActiveRecording] = []
    /// The last recording that ended. The windows show it when no recording runs.
    private var ended: CaptureSession?
    @ObservationIgnored private var requests: [UUID: PendingRequest] = [:]
    @ObservationIgnored private var screenshotBusy = false
    private(set) var shuttingDown = false
    private(set) var recordingError: String?
    @ObservationIgnored private var startingManual = false

    private struct PendingRequest { let request: AgentRequest; let task: Task<AgentResponse, Never> }
    @MainActor @Observable fileprivate final class ActiveRecording {
        let origin: CaptureOrigin
        let id: UUID
        let selection: CaptureSelection
        let options: RecordingOptions
        var recorder: ScreenRecorder?
        var partialURL: URL?
        var startup: Task<CaptureSession, Error>?
        var finalization: Task<CaptureSession, Error>?
        var monitor: Task<Void, Never>?
        var stopReason: String?
        var failure: AgentFailure?
        var snapshot: CaptureSession?
        init(id: UUID, selection: CaptureSelection, options: RecordingOptions, origin: CaptureOrigin) {
            self.origin = origin
            self.id = id; self.selection = selection; self.options = options
        }
    }

    init() {
        enabled = UserDefaults.standard.bool(forKey: Self.enabledDefaultsKey)
        let store = CaptureSessions()
        sessions = store
    }

    /// The recording that the menu and the windows show: the newest one that is not in finalization.
    private var shown: ActiveRecording? { recordings.last { $0.finalization == nil } ?? recordings.last }
    var recordingSnapshot: CaptureSession? { shown == nil ? ended : shown?.snapshot }
    var recordingState: RecordingState? {
        guard let shown else { return ended?.state }
        if shown.finalization != nil { return .finalizing }
        return shown.snapshot?.state ?? .starting
    }
    var recordingOrigin: CaptureOrigin? { shown?.origin ?? ended?.origin }
    var isRecording: Bool { !recordings.isEmpty }
    var recordingCount: Int { recordings.count }
    var evidenceDirectory: URL? { recordingSnapshot.map { sessions.root.appendingPathComponent($0.id.uuidString) } }
    var completedRecording: URL? {
        guard let session = recordingSnapshot, session.state == .completed,
              let path = session.artifacts.first(where: { $0.kind == .recording && $0.state == .completed })?.path else { return nil }
        return URL(fileURLWithPath: path)
    }

    func recordingTargets() async throws -> [CaptureTarget] {
        try requireCaptureAccess(origin: .human)
        return try await targets.list()
    }

    func startManual(target: String, includeCursor: Bool) async {
        // The start suspends before it owns the recording slot. A second click in that time has no effect.
        // Without this guard it reported the slot as busy while the first recording started.
        guard !startingManual else { return }
        startingManual = true
        defer { startingManual = false }
        recordingError = nil
        do {
            try requireCaptureAccess(origin: .human)
            try await startStorage()
            _ = try await start(CaptureSelection(target: target, includeCursor: includeCursor), options: RecordingOptions(), id: UUID(), origin: .human)
        } catch { recordingError = error.localizedDescription }
    }

    func closeAdmission() { shuttingDown = true }

    func quiesce() async throws {
        closeAdmission()
        let stopping = recordings
        for pending in Array(requests.values) { _ = await pending.task.value }
        var failure: Error?
        for result in await finishAll(stopping, reason: "maintenance") {
            do {
                let session = try result.get()
                guard session.state == .completed else {
                    throw AgentFailure(.recordingFailed, "The recording could not be saved. Incomplete evidence remains at \(sessions.root.path). \(session.failure?.message ?? "")")
                }
            } catch { failure = failure ?? error }
        }
        if let failure { throw failure }
    }

    var accessState: AgentAccessState { AgentAccessState(enabled: enabled, screenRecordingGranted: CGPreflightScreenCaptureAccess()) }
    var capabilities: AgentCapabilities {
        AgentCapabilities(access: accessState, sessionRoot: sessions.root.path, activeSessionIDs: recordings.map(\.id), storage: storage)
    }

    func refreshStorage() async {
        let current = await sessions.storage()
        if current != storage { storage = current }
    }

    func oldCaptures() async -> [UUID] {
        do { try await startStorage() } catch { return [] }
        await refreshStorage()
        return await sessions.oldCaptures()
    }

    func deleteOldCaptures(_ ids: [UUID]) async {
        guard !shuttingDown else { return }
        do { try await startStorage() } catch { return }
        guard !shuttingDown else { return }
        await sessions.deleteOldCaptures(ids)
        await refreshStorage()
    }

    func setEnabled(_ value: Bool) {
        guard !shuttingDown else { return }
        enabled = value
        UserDefaults.standard.set(value, forKey: Self.enabledDefaultsKey)
        if !value {
            for recording in recordings where recording.origin == .agent {
                Task { _ = try? await finish(recording, reason: "access_revoked") }
            }
        }
    }

    /// The stop action of the menu and the windows. It stops every recording.
    func stopActive() async {
        for case .failure(let error) in await finishAll(recordings, reason: "user_stop") { recordingError = error.localizedDescription }
    }

    func shutdown() async {
        shuttingDown = true
        _ = await finishAll(recordings, reason: "app_quit")
        for pending in Array(requests.values) { _ = await pending.task.value }
    }

    func execute(_ request: AgentRequest) async -> AgentResponse {
        do {
            let command = try OperationCatalog.validate(request)
            if case .capabilities = command {
                await refreshStorage()
                return .success(request.id, try JSONValue.encode(capabilities))
            }
            guard enabled else { throw AgentFailure(.disabled, "Enable agent capture in ShareX Settings before using capture tools.") }
            guard !shuttingDown else { throw AgentFailure(.unavailable, "ShareX is closing and accepts no new work. Open it again, then retry.") }
            try await startStorage()
            guard !shuttingDown else { throw AgentFailure(.unavailable, "ShareX is closing and accepts no new work. Open it again, then retry.") }
            guard enabled else { throw AgentFailure(.disabled, "Agent capture is disabled.") }
            if let pending = requests[request.id] {
                guard pending.request == request else { throw AgentFailure(.requestConflict, "This request ID was already used with different command content.") }
                return await pending.task.value
            }
            guard request.operation.mutates else { return .success(request.id, try await run(command, requestID: request.id)) }
            guard requests.count < 64 else { throw AgentFailure(.busy, "Too many agent requests are in progress. Retry later with the same request ID.") }
            let task = Task<AgentResponse, Never> { @MainActor in
                do {
                    if let saved = try await sessions.request(request.id) {
                        guard saved.request == request else { return .failure(request.id, AgentFailure(.requestConflict, "This request ID was already used with different command content."), stored: true) }
                        return saved.response?.replayed ?? .failure(request.id, AgentFailure(.interrupted, "ShareX accepted this request and stopped before it stored a result. The request does not run again."), stored: true)
                    }
                    try await sessions.accept(request)
                } catch { return .failure(request.id, Self.failure(error, defaultCode: .storageFailed), stored: false) }
                let outcome: Result<JSONValue, AgentFailure>
                do { outcome = .success(try await run(command, requestID: request.id)) }
                catch { outcome = .failure(Self.failure(error)) }
                do { return try await sessions.settle(request, command: command, outcome: outcome) }
                // The accepted record stays without a result, so this request ID does not run again.
                catch { return .failure(request.id, Self.failure(error, defaultCode: .storageFailed), stored: true) }
            }
            requests[request.id] = PendingRequest(request: request, task: task)
            let response = await task.value
            requests[request.id] = nil
            await refreshStorage()
            return response
        // Every failure that reaches this point occurred before ShareX accepted the request.
        } catch { return .failure(request.id, Self.failure(error), stored: false) }
    }

    private func startStorage() async throws {
        if let storageReady { try await storageReady.value; return }
        let task = Task { try await sessions.initialize() }
        storageReady = task
        // Only the caller that started the task clears it, so a waiter on a failed start cannot drop a newer start.
        do { try await task.value } catch { storageReady = nil; throw error }
    }

    private func run(_ command: AgentCommand, requestID: UUID) async throws -> JSONValue {
        switch command {
        case .capabilities: return try JSONValue.encode(capabilities)
        case .targetsList: return .object(["targets": try JSONValue.encode(await targets.list())])
        case .screenshot(let selection, let sessionID):
            return try JSONValue.encode(await screenshot(selection, sessionID: sessionID, requestID: requestID))
        case .recordingStart(let selection, let options):
            return try JSONValue.encode(await start(selection, options: options, id: requestID))
        case .recordingStatus(let id), .artifactsList(let id):
            return try JSONValue.encode(await status(id))
        case .recordingStop(let id):
            if let recording = recordings.first(where: { $0.id == id }) {
                try recording.origin.requireAgentOwnership()
                return try JSONValue.encode(await finish(recording, reason: "user_stop"))
            }
            let session = try await sessions.load(id)
            try session.requireAgentOwnership()
            return try JSONValue.encode(session)
        case .sessionMark(let id, let label, let outcome):
            let session = try await sessions.updateFromAgent(id) { session in
                guard !session.markers.contains(where: { $0.id == requestID }) else { throw AgentFailure(.requestConflict, "This request ID already wrote a marker in this session.") }
                guard session.markers.count < CaptureLimits().maxMarkers else { throw AgentFailure(.limitReached, "The session marker limit is reached.") }
                session.markers.append(SessionMarker(id: requestID, label: label, outcome: outcome))
            }
            updateSnapshot(session)
            return try JSONValue.encode(session)
        }
    }

    private func screenshot(_ selection: CaptureSelection, sessionID: UUID?, requestID: UUID) async throws -> CaptureSession {
        guard !screenshotBusy else { throw AgentFailure(.busy, "A screenshot is already in progress.") }
        screenshotBusy = true
        defer { screenshotBusy = false }
        if let sessionID { try await sessions.load(sessionID).requireAgentOwnership() }
        try await sessions.checkReserve()
        let resolved = try await targets.resolve(selection)
        try requireCaptureAccess()
        let id = sessionID ?? requestID
        if sessionID == nil {
            try await sessions.create(CaptureSession(id: id, source: resolved.target, selection: selection))
        }
        var artifact = CaptureArtifact(id: requestID, kind: .screenshot)
        artifact.source = resolved.target; artifact.selection = selection
        let pendingArtifact = artifact
        _ = try await sessions.updateFromAgent(id) { session in
            guard !session.artifacts.contains(where: { $0.id == pendingArtifact.id }) else { throw AgentFailure(.requestConflict, "This request ID already wrote an artifact in this session.") }
            guard session.artifacts.count < CaptureLimits().maxArtifactsPerSession else { throw AgentFailure(.limitReached, "The session artifact limit is reached.") }
            session.artifacts.append(pendingArtifact)
        }
        do {
            let image = try await ScreenCapture.captureAgent(filter: resolved.filter, configuration: resolved.configuration)
            try requireCaptureAccess()
            _ = try await targets.resolve(selection)
            guard let png = await Export.encodePNGOffMain(image, scale: resolved.scale) else {
                throw AgentFailure(.captureFailed, "The screenshot could not be encoded as PNG.")
            }
            try requireCaptureAccess()
            try await sessions.checkReserve(additionalBytes: Int64(png.count))
            let url = try await sessions.artifactURL(sessionID: id, artifactID: artifact.id, extension: "png")
            let width = image.width, height = image.height
            let completed = try await Task.detached(priority: .utility) {
                try CaptureSessions.publishPNG(png, at: url, width: width, height: height)
            }.value
            artifact.state = .completed; artifact.path = completed.0.path; artifact.byteCount = completed.1; artifact.sha256 = completed.2
            artifact.widthPixels = width; artifact.heightPixels = height
            let completedArtifact = artifact
            let session = try await sessions.update(id) { session in
                if let index = session.artifacts.firstIndex(where: { $0.id == completedArtifact.id }) { session.artifacts[index] = completedArtifact }
                if sessionID == nil { session.state = .completed; session.startedAt = completedArtifact.createdAt; session.endedAt = Date() }
            }
            updateSnapshot(session)
            return session
        } catch {
            artifact.state = .failed; artifact.failure = Self.failure(error)
            let failedArtifact = artifact
            _ = try await sessions.update(id) { session in
                if let index = session.artifacts.firstIndex(where: { $0.id == failedArtifact.id }) { session.artifacts[index] = failedArtifact }
                if sessionID == nil { session.state = .failed; session.failure = failedArtifact.failure; session.endedAt = Date() }
            }
            throw error
        }
    }

    private func start(_ selection: CaptureSelection, options: RecordingOptions, id: UUID, origin: CaptureOrigin = .agent) async throws -> CaptureSession {
        // A manual recording runs alone. Agent recordings run together up to the limit.
        let manual = origin == .human || recordings.contains { $0.origin == .human }
        let limit = manual ? 1 : CaptureLimits().maxConcurrentRecordings
        guard recordings.count < limit else {
            let active = recordings.map(\.id.uuidString).joined(separator: ", ")
            throw AgentFailure(.busy, origin == .human ? "Stop the active recording before you start a manual recording."
                : manual ? "A manual recording is active. Retry after it ends."
                : "\(limit) recordings are active, which is the limit. Stop one, then retry. Active sessions: \(active).")
        }
        try requireCaptureAccess(origin: origin)
        recordingError = nil
        ended = nil
        let recording = ActiveRecording(id: id, selection: selection, options: options, origin: origin)
        recordings.append(recording)
        let startup = Task { @MainActor in try await prepare(recording) }
        recording.startup = startup
        return try await startup.value
    }

    private func prepare(_ recording: ActiveRecording) async throws -> CaptureSession {
        do {
            try await sessions.checkReserve()
            let target = try await targets.resolve(recording.selection, recording: true)
            try requireCaptureAccess(origin: recording.origin)
            guard recording.stopReason == nil else { throw AgentFailure(.interrupted, "Recording stopped during target resolution.") }
            var session = CaptureSession(id: recording.id, source: target.target, selection: recording.selection, options: recording.options, origin: recording.origin)
            var artifact = CaptureArtifact(kind: .recording)
            artifact.source = target.target; artifact.selection = recording.selection
            session.artifacts.append(artifact)
            try await sessions.create(session)
            recording.snapshot = session
            let url = try await sessions.artifactURL(sessionID: session.id, artifactID: artifact.id, extension: "mp4")
            recording.partialURL = url
            try requireCaptureAccess(origin: recording.origin)
            guard recording.stopReason == nil else { throw AgentFailure(.interrupted, "Recording stopped before stream startup.") }
            let recorder = try ScreenRecorder(target: target, options: recording.options, url: url, onFailure: { [weak self, weak recording] error in
                Task { @MainActor in
                    guard let self, let recording, self.holdsSlot(recording) else { return }
                    recording.failure = error
                    _ = try? await self.finish(recording, reason: error.code == .startupTimeout ? "startup_timeout" : "stream_error")
                }
            }, onLimit: { [weak self, weak recording] reason in
                Task { @MainActor in
                    guard let self, let recording, self.holdsSlot(recording) else { return }
                    _ = try? await self.finish(recording, reason: reason)
                }
            })
            recording.recorder = recorder
            let stats = try await recorder.start()
            session = try await sessions.update(recording.id) { session in
                session.state = .recording; session.startedAt = stats.startedAt
                session.apply(stats)
            }
            recording.snapshot = session
            recording.monitor = Task { @MainActor in await monitor(recording) }
            return session
        } catch {
            recording.failure = Self.failure(error)
            recordingError = error.localizedDescription
            if let recorder = recording.recorder { _ = try? await recorder.finish() }
            let failure = Self.failure(error), reason = recording.stopReason ?? "startup_failed"
            if let session = try? await sessions.update(recording.id, { $0.failRecording(failure, reason: reason) }) {
                recording.snapshot = session
            }
            if recording.finalization == nil { release(recording) }
            throw error
        }
    }

    private func finish(_ recording: ActiveRecording, reason: String) async throws -> CaptureSession {
        if let task = recording.finalization { return try await task.value }
        recording.stopReason = reason
        recording.monitor?.cancel()
        recording.recorder?.cancelStartup()
        let task = Task { @MainActor in
            do {
                _ = try await recording.startup?.value
                guard let recorder = recording.recorder, let partial = recording.partialURL else {
                    throw AgentFailure(.recordingFailed, "The recording did not start.")
                }
                var session = try await sessions.update(recording.id) { session in
                    session.state = .finalizing; session.stopReason = reason
                }
                recording.snapshot = session
                let video = try await recorder.finish()
                if let failure = recording.failure { throw failure }
                let size = try await sessions.byteCount(at: partial)
                guard size <= recording.options.maxBytes else { throw AgentFailure(.limitReached, "The finalized recording exceeds its byte limit. The partial file is incomplete evidence.") }
                let published = try await Task.detached(priority: .utility) { try CaptureSessions.publish(partial) }.value
                session = try await sessions.update(recording.id) { session in
                    guard let index = session.artifacts.firstIndex(where: { $0.kind == .recording }) else {
                        throw AgentFailure(.storageFailed, "The recording artifact is missing from the manifest.")
                    }
                    session.artifacts[index].state = .completed; session.artifacts[index].path = published.0.path
                    session.artifacts[index].byteCount = published.1; session.artifacts[index].sha256 = published.2
                    session.artifacts[index].widthPixels = video.width; session.artifacts[index].heightPixels = video.height
                    session.artifacts[index].durationSeconds = video.duration
                    session.apply(video.statistics)
                    session.state = .completed; session.endedAt = Date(); session.stopReason = reason
                    // The video is complete without captions, so a caption failure does not fail the recording.
                    if let started = session.startedAt,
                       let text = SessionCaptions.subRip(markers: session.markers, startedAt: started, videoSeconds: video.duration),
                       let captions = try? CaptureSessions.publishCaptions(text, beside: published.0) {
                        session.artifacts[index].captionsPath = captions.path
                    }
                }
                recording.snapshot = session
                release(recording)
                return session
            } catch {
                if let recorder = recording.recorder { _ = try? await recorder.finish() }
                let failure = Self.failure(error)
                if let session = try? await sessions.update(recording.id, { $0.failRecording(failure, reason: reason) }) {
                    recording.snapshot = session
                    release(recording)
                    return session
                }
                release(recording)
                throw error
            }
        }
        recording.finalization = task
        return try await task.value
    }

    private func monitor(_ recording: ActiveRecording) async {
        var ticks = 0
        while !Task.isCancelled, holdsSlot(recording), recording.finalization == nil {
            do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
            guard !Task.isCancelled, holdsSlot(recording), recording.finalization == nil else { return }
            ticks += 1
            do {
                guard recording.origin == .human || enabled else { _ = try await finish(recording, reason: "access_revoked"); return }
                guard CGPreflightScreenCaptureAccess() else { _ = try await finish(recording, reason: "permission_revoked"); return }
                let stats = await recording.recorder?.statistics()
                if ticks % 4 == 0 {
                    _ = try await targets.resolve(recording.selection, recording: true)
                    if let stats {
                        if var session = recording.snapshot {
                            session.apply(stats)
                            recording.snapshot = session
                        } else if var session = try? await sessions.load(recording.id) {
                            session.apply(stats)
                            recording.snapshot = session
                        }
                    }
                }
            } catch {
                // A stop that arrived during this check owns the result. The monitor must not turn it into a failure.
                guard recording.finalization == nil else { return }
                let failure = Self.failure(error)
                if failure.code == .diskFull { _ = try? await finish(recording, reason: "disk_reserve"); return }
                recording.failure = failure
                _ = try? await finish(recording, reason: failure.code == .targetChanged ? "target_changed" : "target_lost")
                return
            }
        }
    }

    private func status(_ id: UUID) async throws -> CaptureSession {
        var session = try await sessions.load(id)
        if let stats = await recordings.first(where: { $0.id == id })?.recorder?.statistics() { session.apply(stats) }
        return session
    }
    /// Stops the recordings. They finalize at the same time. The results have the order of `list`.
    private func finishAll(_ list: [ActiveRecording], reason: String) async -> [Result<CaptureSession, Error>] {
        let tasks = list.map { recording in Task { @MainActor in try await self.finish(recording, reason: reason) } }
        var results: [Result<CaptureSession, Error>] = []
        for task in tasks { results.append(await task.result) }
        return results
    }
    private func holdsSlot(_ recording: ActiveRecording) -> Bool { recordings.contains { $0 === recording } }
    /// Frees the slot of a recording and keeps its last state for the windows.
    private func release(_ recording: ActiveRecording) {
        guard let index = recordings.firstIndex(where: { $0 === recording }) else { return }
        recordings.remove(at: index)
        ended = recording.snapshot
    }
    private func requireCaptureAccess(origin: CaptureOrigin = .agent) throws {
        guard !shuttingDown else { throw AgentFailure(.interrupted, "ShareX is stopping capture for maintenance or quit.") }
        guard origin == .human || enabled else { throw AgentFailure(.disabled, "Agent capture is disabled.") }
        guard CGPreflightScreenCaptureAccess() else { throw AgentFailure(.permissionDenied, "Grant ShareX Screen Recording permission in System Settings.") }
    }
    private func updateSnapshot(_ session: CaptureSession) {
        if let recording = recordings.first(where: { $0.id == session.id }) { recording.snapshot = session }
        else if ended?.id == session.id { ended = session }
    }
    private static func failure(_ error: Error, defaultCode: AgentErrorCode = .captureFailed) -> AgentFailure {
        error as? AgentFailure ?? AgentFailure(defaultCode, error.localizedDescription)
    }
}

private extension CaptureSession {
    mutating func apply(_ statistics: RecorderStatistics) {
        acceptedFrames = statistics.acceptedFrames; droppedFrames = statistics.droppedFrames
        longestSourceGapSeconds = statistics.longestSourceGapSeconds
    }
}
