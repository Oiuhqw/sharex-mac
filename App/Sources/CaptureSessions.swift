import Foundation
import CryptoKit
import Darwin
import ImageIO
import ShareXAgent

actor CaptureSessions {
    struct RequestRecord: Codable, Sendable {
        let request: AgentRequest
        var response: AgentResponse?
    }
    nonisolated let root: URL
    private let fileManager = FileManager.default
    private let maximumRequests = 20_000
    private static let metadataLimit = 2_097_152
    private let jsonEncoder: JSONEncoder = {
        let value = JSONEncoder()
        value.outputFormatting = [.sortedKeys, .prettyPrinted, .withoutEscapingSlashes]
        return value
    }()
    private let jsonDecoder = JSONDecoder()
    private var unreadable: Set<UUID> = []
    private var requestCount = 0
    // The session IDs as listed when the root folder had this modification date. A filesystem can store coarse dates,
    // so a method that adds or removes a session folder must clear this value and not rely on a new date.
    private var listing: (modified: Date, ids: [UUID])?

    init() {
        root = fileManager.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/ShareX/AgentSessions", isDirectory: true)
    }

    func initialize() throws {
        try fileManager.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try Self.checkPrivateDirectory(root)
        let requests = root.appendingPathComponent("requests", isDirectory: true)
        if !fileManager.fileExists(atPath: requests.path) {
            try fileManager.createDirectory(at: requests, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        }
        try Self.checkPrivateDirectory(requests)
        try recover()
    }

    func storage() -> AgentStorageStatus {
        let ids = (try? sessionIDs()) ?? []
        return AgentStorageStatus(sessionCount: ids.count, unreadableSessions: unreadable.intersection(ids).count)
    }

    func create(_ session: CaptureSession) throws {
        guard !storage().sessionLimitReached else { throw AgentFailure(.limitReached, "The session limit is reached. Delete old captures in ShareX Settings > Agents.") }
        try checkReserve()
        let directory = directory(session.id)
        guard mkdir(directory.path, 0o700) == 0 else { throw storageError("Cannot create the session directory") }
        listing = nil
        try Self.syncDirectory(root)
        try save(session)
    }

    func load(_ id: UUID) throws -> CaptureSession {
        let folder = directory(id)
        guard fileManager.fileExists(atPath: folder.path) else {
            unreadable.remove(id)
            throw AgentFailure(.sessionNotFound, "No session exists with that ID.")
        }
        do {
            try Self.checkPrivateDirectory(folder)
            let manifest = folder.appendingPathComponent("manifest.json")
            var status = stat()
            guard lstat(manifest.path, &status) == 0 || errno != ENOENT else { throw AgentFailure(.sessionNotFound, "No session exists with that ID.") }
            let session = try read(CaptureSession.self, at: manifest)
            unreadable.remove(id)
            return session
        } catch {
            unreadable.insert(id)
            if let failure = error as? AgentFailure, failure.code == .sessionNotFound { throw failure }
            throw AgentFailure(.storageFailed, "The session folder \(folder.path) is unreadable. \(error.localizedDescription)")
        }
    }

    func save(_ session: CaptureSession) throws {
        try Self.checkPrivateDirectory(directory(session.id))
        try atomicJSON(session, to: directory(session.id).appendingPathComponent("manifest.json"))
    }

    func update(_ id: UUID, _ change: @Sendable (inout CaptureSession) throws -> Void) throws -> CaptureSession {
        var session = try load(id)
        try change(&session)
        try save(session)
        return session
    }

    func updateFromAgent(_ id: UUID, _ change: @Sendable (inout CaptureSession) throws -> Void) throws -> CaptureSession {
        try update(id) { session in
            try session.requireAgentOwnership()
            try change(&session)
        }
    }

    func request(_ id: UUID) throws -> RequestRecord? {
        let url = requestURL(id)
        guard fileManager.fileExists(atPath: url.path) else { return nil }
        return try read(RequestRecord.self, at: url)
    }

    func accept(_ request: AgentRequest) throws {
        // A session folder has the ID of the request that created it, and it stays after that request record expires.
        var status = stat()
        guard lstat(directory(request.id).path, &status) != 0 else {
            throw AgentFailure(.requestConflict, "This request ID already created a session. Use a new request ID.")
        }
        if requestCount >= maximumRequests { pruneExpiredRequests() }
        guard requestCount < maximumRequests else { throw AgentFailure(.limitReached, "The stored request limit is reached. Restart ShareX to remove request records older than 7 days.") }
        // A stop adds no capture data. A refused stop would leave the recorder running on a disk that is almost full.
        if request.operation != .recordingStop { try checkReserve() }
        let bytes = try jsonEncoder.encode(RequestRecord(request: request, response: nil))
        try AtomicFile.create(bytes, at: requestURL(request.id))
        requestCount += 1
    }

    /// Stores the result when a retry must return it again, and removes the accepted record when a retry must run again.
    /// The reply states which of the two occurred.
    func settle(_ request: AgentRequest, command: AgentCommand, outcome: Result<JSONValue, AgentFailure>) throws -> AgentResponse {
        var status = stat()
        let response: AgentResponse
        let keeps: Bool
        switch outcome {
        case .success(let value):
            keeps = true
            response = .success(request.id, value)
        case .failure(let failure):
            keeps = RequestReplayPolicy.keepsResult(of: command, requestID: request.id, succeeded: false,
                requestSessionExists: lstat(directory(request.id).path, &status) == 0,
                targetSession: RequestReplayPolicy.targetSession(of: command).flatMap { try? load($0) })
            response = .failure(request.id, failure, stored: keeps)
        }
        if keeps {
            try atomicJSON(RequestRecord(request: request, response: response), to: requestURL(request.id))
        } else {
            guard unlink(requestURL(request.id).path) == 0 || errno == ENOENT else { throw storageError("Cannot discard the request record") }
            requestCount = max(0, requestCount - 1)
        }
        return response
    }

    func artifactURL(sessionID: UUID, artifactID: UUID, extension suffix: String) throws -> URL {
        let folder = directory(sessionID).appendingPathComponent(artifactID.uuidString, isDirectory: true)
        guard mkdir(folder.path, 0o700) == 0 else { throw storageError("Cannot reserve the artifact directory") }
        return folder.appendingPathComponent("capture.partial.\(suffix)")
    }

    func checkReserve(additionalBytes: Int64 = 0) throws {
        let reserve = CaptureLimits().diskReserveBytes
        guard let available = try Self.availableBytes(at: root), available >= reserve + additionalBytes else {
            throw AgentFailure(.diskFull, "Capture requires at least \(reserve / 1_048_576) MiB of free disk reserve.")
        }
    }

    /// The free space on the volume of `url`. A URL object keeps the resource values that it read, and only a pass
    /// of a run loop clears them. This code has no run loop, so each reading uses a new URL object.
    nonisolated static func availableBytes(at url: URL) throws -> Int64? {
        try URL(fileURLWithPath: url.path).resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
            .volumeAvailableCapacityForImportantUsage
    }

    func byteCount(at url: URL) throws -> Int64 {
        (try fileManager.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.int64Value ?? 0
    }

    func directory(_ id: UUID) -> URL { root.appendingPathComponent(id.uuidString, isDirectory: true) }

    func oldCaptures() -> [UUID] {
        ((try? sessionIDs()) ?? []).filter { isOldCapture($0) }
    }

    func deleteOldCaptures(_ ids: [UUID]) {
        for id in ids where isOldCapture(id) { try? fileManager.removeItem(at: directory(id)) }
        listing = nil
    }

    nonisolated static func publishPNG(_ png: Data, at partial: URL, width: Int, height: Int) throws -> (URL, Int64, String) {
        try AtomicFile.create(png, at: partial)
        #if canImport(ImageIO)
        let options: [CFString: Any] = [kCGImageSourceShouldCache: false]
        let decodedOK: Bool = autoreleasepool {
            guard let source = CGImageSourceCreateWithURL(partial as CFURL, options as CFDictionary),
                  let image = CGImageSourceCreateImageAtIndex(source, 0, options as CFDictionary) else { return false }
            return image.width == width && image.height == height
        }
        #else
        let decodedOK: Bool = {
            guard let source = CGImageSourceCreateWithURL(partial as CFURL, nil),
                  let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { return false }
            return image.width == width && image.height == height
        }()
        #endif
        guard decodedOK else {
            throw AgentFailure(.captureFailed, "The written PNG could not be decoded at the expected dimensions.")
        }
        return try publish(partial)
    }

    nonisolated static func publish(_ partial: URL) throws -> (URL, Int64, String) {
        let parent = partial.deletingLastPathComponent()
        let partialName = partial.lastPathComponent
        let finalName = "capture.\(partial.pathExtension)"
        let dirFD = open(parent.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard dirFD >= 0 else { throw AgentFailure(.storageFailed, "Cannot open the artifact directory.") }
        defer { close(dirFD) }
        let descriptor = openat(dirFD, partialName, O_RDWR | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard descriptor >= 0 else { throw AgentFailure(.storageFailed, "Cannot open the completed artifact for synchronization.") }
        defer { close(descriptor) }
        var info = stat()
        guard fstat(descriptor, &info) == 0,
              info.st_mode & S_IFMT == S_IFREG,
              info.st_uid == getuid(),
              info.st_nlink == 1 else {
            throw AgentFailure(.storageFailed, "The completed artifact must be a single regular file owned by the current user.")
        }
        guard fchmod(descriptor, 0o600) == 0, fsync(descriptor) == 0, lseek(descriptor, 0, SEEK_SET) == 0 else {
            throw AgentFailure(.storageFailed, "Cannot synchronize the completed artifact data.")
        }
        var digest = SHA256()
        var size: Int64 = 0
        let started = ProcessInfo.processInfo.systemUptime
        var chunk = [UInt8](repeating: 0, count: 262_144)
        while true {
            let received = chunk.withUnsafeMutableBytes { posixRead(descriptor, $0.baseAddress, $0.count) }
            if received == 0 { break }
            if received < 0 {
                if errno == EINTR { continue }
                throw AgentFailure(.storageFailed, "Cannot read the completed artifact for hashing.")
            }
            guard ProcessInfo.processInfo.systemUptime - started < 120 else {
                throw AgentFailure(.storageFailed, "Artifact hashing exceeded 120 seconds. The file was not published.")
            }
            chunk.withUnsafeMutableBytes { buffer in
                digest.update(data: Data(bytesNoCopy: buffer.baseAddress!, count: received, deallocator: .none))
            }
            size += Int64(received)
        }
        let hash = digest.finalize().map { String(format: "%02x", $0) }.joined()
        let final = parent.appendingPathComponent(finalName)
        // linkat is an exclusive publish. A pre-existing destination is never replaced.
        guard linkat(dirFD, partialName, dirFD, finalName, 0) == 0 else { throw AgentFailure(.storageFailed, "Cannot publish the completed artifact.") }
        guard unlinkat(dirFD, partialName, 0) == 0 else { throw AgentFailure(.storageFailed, "Cannot retire the partial artifact name.") }
        guard fsync(dirFD) == 0 else { throw AgentFailure(.storageFailed, "Cannot synchronize the capture directory.") }
        return (final, size, hash)
    }

    /// Writes the caption file next to a published video. A caption file is never replaced.
    nonisolated static func publishCaptions(_ text: String, beside video: URL) throws -> URL {
        let url = video.deletingLastPathComponent().appendingPathComponent(SessionCaptions.fileName)
        try AtomicFile.create(Data(text.utf8), at: url)
        return url
    }

    private func pruneExpiredRequests() {
        guard let entries = try? fileManager.contentsOfDirectory(at: root.appendingPathComponent("requests"),
                                                                 includingPropertiesForKeys: [.contentModificationDateKey]) else { return }
        var remaining = 0
        for url in entries where UUID(uuidString: url.deletingPathExtension().lastPathComponent) != nil && url.pathExtension == "json" {
            let modified = try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
            if let modified, RequestReplayPolicy.recordExpired(modifiedAt: modified), unlink(url.path) == 0 { continue }
            remaining += 1
        }
        requestCount = remaining
    }

    private func recover() throws {
        for id in try sessionIDs() {
            guard var session = try? load(id) else { continue }
            if session.recoverAfterRestart() {
                do { try save(session) } catch { unreadable.insert(id) }
            }
        }
        let requests = try fileManager.contentsOfDirectory(at: root.appendingPathComponent("requests"), includingPropertiesForKeys: [.contentModificationDateKey])
            .filter { UUID(uuidString: $0.deletingPathExtension().lastPathComponent) != nil && $0.pathExtension == "json" }
        requestCount = 0
        for url in requests {
            let modified = try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
            if let modified, RequestReplayPolicy.recordExpired(modifiedAt: modified), unlink(url.path) == 0 { continue }
            requestCount += 1
            guard var record = try? read(RequestRecord.self, at: url), record.response == nil else { continue }
            record.response = .failure(record.request.id, AgentFailure(.interrupted, "ShareX accepted this request and then restarted. Inspect the session manifests. The request does not run again."), stored: true)
            try? atomicJSON(record, to: url)
        }
    }

    private func sessionIDs() throws -> [UUID] {
        // The date is read before the list. A change between the two reads then makes the next call list again.
        let modified = try? fileManager.attributesOfItem(atPath: root.path)[.modificationDate] as? Date
        if let modified, let listing, listing.modified == modified { return listing.ids }
        listing = nil
        do {
            let ids = try fileManager.contentsOfDirectory(atPath: root.path).compactMap { UUID(uuidString: $0) }
            if let modified { listing = (modified, ids) }
            return ids
        } catch { throw AgentFailure(.storageFailed, "Cannot list the session folder \(root.path): \(error.localizedDescription)") }
    }

    private func isOldCapture(_ id: UUID) -> Bool { (try? load(id))?.isOldCapture() ?? false }

    private func requestURL(_ id: UUID) -> URL { root.appendingPathComponent("requests/\(id.uuidString).json") }
    private func read<T: Decodable>(_ type: T.Type, at url: URL) throws -> T {
        let descriptor = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard descriptor >= 0 else { throw storageError("Cannot read agent metadata") }
        defer { close(descriptor) }
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_uid == getuid() else {
            throw AgentFailure(.storageFailed, "Agent metadata must be a regular file owned by the current user.")
        }
        guard info.st_size <= Int64(Self.metadataLimit) else {
            throw AgentFailure(.storageFailed, "Agent metadata exceeds its size limit.")
        }
        var data = Data()
        data.reserveCapacity(max(0, min(Int(info.st_size), Self.metadataLimit)))
        var chunk = [UInt8](repeating: 0, count: 16_384)
        while true {
            let count = chunk.withUnsafeMutableBytes { posixRead(descriptor, $0.baseAddress, $0.count) }
            if count == 0 { break }
            if count < 0 {
                if errno == EINTR { continue }
                throw storageError("Cannot read agent metadata")
            }
            guard data.count + count <= Self.metadataLimit else {
                throw AgentFailure(.storageFailed, "Agent metadata exceeds its size limit.")
            }
            data.append(contentsOf: chunk.prefix(count))
        }
        guard JSONDepth.isWithinLimit(data) else {
            throw AgentFailure(.storageFailed, "Agent metadata contains unsupported control characters or excessive JSON nesting.")
        }
        return try jsonDecoder.decode(type, from: data)
    }
    private func atomicJSON<T: Encodable>(_ value: T, to url: URL) throws {
        let data = try jsonEncoder.encode(value)
        guard data.count <= Self.metadataLimit else { throw AgentFailure(.limitReached, "The session metadata limit is reached.") }
        try AtomicFile.replace(data, at: url)
    }
    nonisolated private static func syncDirectory(_ directory: URL) throws {
        let descriptor = open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else { throw AgentFailure(.storageFailed, "Cannot open the capture directory.") }
        defer { close(descriptor) }
        guard fsync(descriptor) == 0 else { throw AgentFailure(.storageFailed, "Cannot synchronize the capture directory.") }
    }
    nonisolated private static func checkPrivateDirectory(_ directory: URL) throws {
        var status = stat()
        guard lstat(directory.path, &status) == 0, status.st_mode & S_IFMT == S_IFDIR,
              status.st_uid == getuid(), status.st_mode & 0o077 == 0 else {
            throw AgentFailure(.storageFailed, "Agent storage must be a private directory owned by the current user.")
        }
    }
    private func storageError(_ message: String) -> AgentFailure { AgentFailure(.storageFailed, "\(message): \(String(cString: strerror(errno)))") }
}

private func posixRead(_ descriptor: Int32, _ buffer: UnsafeMutableRawPointer?, _ count: Int) -> Int {
    read(descriptor, buffer, count)
}
