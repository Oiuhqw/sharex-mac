import Foundation

public enum JSONValue: Codable, Equatable, Sendable {
    case null, bool(Bool), number(Double), string(String), array([JSONValue]), object([String: JSONValue])

    public init(from decoder: any Decoder) throws {
        let value = try decoder.singleValueContainer()
        if value.decodeNil() { self = .null }
        else if let string = try? value.decode(String.self) { self = .string(string) }
        else if let bool = try? value.decode(Bool.self) { self = .bool(bool) }
        else if let number = try? value.decode(Double.self) { self = .number(number) }
        else if let object = try? value.decode([String: JSONValue].self) { self = .object(object) }
        else { self = .array(try value.decode([JSONValue].self)) }
    }

    public func encode(to encoder: any Encoder) throws {
        var value = encoder.singleValueContainer()
        switch self {
        case .null: try value.encodeNil()
        case .bool(let bool): try value.encode(bool)
        case .number(let number): try value.encode(number)
        case .string(let string): try value.encode(string)
        case .array(let array): try value.encode(array)
        case .object(let object): try value.encode(object)
        }
    }

    public static func encode<T: Encodable>(_ value: T) throws -> JSONValue {
        try JSONDecoder().decode(JSONValue.self, from: JSONEncoder().encode(value))
    }

    public func decode<T: Decodable>(_ type: T.Type) throws -> T {
        try JSONDecoder().decode(type, from: JSONEncoder().encode(self))
    }
}

public enum AgentOperation: String, Codable, CaseIterable, Sendable {
    case capabilities, targetsList = "targets.list", screenshot
    case recordingStart = "recording.start", recordingStatus = "recording.status", recordingStop = "recording.stop"
    case sessionMark = "session.mark", artifactsList = "artifacts.list"

    public var mutates: Bool {
        switch self {
        case .screenshot, .recordingStart, .recordingStop, .sessionMark: true
        default: false
        }
    }
}

public struct AgentRequest: Codable, Equatable, Sendable {
    public let version: Int
    public let id: UUID
    public let operation: AgentOperation
    public let arguments: [String: JSONValue]

    public init(version: Int = 1, id: UUID = UUID(), operation: AgentOperation, arguments: [String: JSONValue] = [:]) {
        self.version = version; self.id = id; self.operation = operation; self.arguments = arguments
    }

    public func canonicalData() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(self)
    }
}

/// Each code names one cause. `RetryAdvice` in the reply, not the code, says which request ID to use next.
public enum AgentErrorCode: String, Codable, Sendable {
    case invalidRequest = "invalid_request", unsupportedVersion = "unsupported_version"
    case disabled, permissionDenied = "permission_denied", busy
    case targetNotFound = "target_not_found", targetChanged = "target_changed"
    case sessionNotFound = "session_not_found", requestConflict = "request_conflict"
    case diskFull = "disk_full", limitReached = "limit_reached"
    case captureFailed = "capture_failed", recordingFailed = "recording_failed"
    case storageFailed = "storage_failed", internalError = "internal_error"
    /// ShareX stopped accepted work before it finished: a quit, a restart, maintenance, or a stop during recording startup.
    case interrupted
    /// A recording did not receive its first complete frame before the startup deadline.
    case startupTimeout = "startup_timeout"
    /// The client cannot reach the app, or the app is closing and accepts no new work.
    case unavailable
    /// The connection closed before the reply arrived. The result of the request is unknown.
    case connectionLost = "connection_lost"
    /// No reply arrived before the deadline. The request can still be in progress.
    case timeout

    /// A newer app can send a code that this version does not know. The reply then still decodes, with its
    /// message and its retry advice, and the code becomes `internal_error`.
    public init(from decoder: any Decoder) throws {
        self = AgentErrorCode(rawValue: try decoder.singleValueContainer().decode(String.self)) ?? .internalError
    }
}

/// The request ID to use when a caller tries again after a failure. It does not promise that the next try succeeds.
public enum RetryAdvice: String, Codable, Sendable {
    /// No final result is stored for the request ID. Correct the cause, then send the request again with the same ID.
    case sameRequestID = "same_request_id"
    /// The request ID is finished. It returns this result again, or it belongs to other content. Use a new ID for new work.
    case newRequestID = "new_request_id"

    /// - Parameter stored: A final result for the request ID is in the request store.
    public init(for failure: AgentFailure, stored: Bool) {
        self = stored || failure.code == .requestConflict ? .newRequestID : .sameRequestID
    }
}

public struct AgentFailure: Error, Codable, Equatable, Sendable, LocalizedError {
    public let code: AgentErrorCode
    public let message: String
    public init(_ code: AgentErrorCode, _ message: String) { self.code = code; self.message = message }
    public var errorDescription: String? { message }
}

public struct AgentResponse: Codable, Equatable, Sendable {
    public let version: Int
    public let id: UUID
    public let ok: Bool
    public let result: JSONValue?
    public let error: AgentFailure?
    /// Set on every failure. A failure that an earlier version stored has none until `replayed` adds it.
    public let retry: RetryAdvice?

    private init(id: UUID, result: JSONValue?, error: AgentFailure?, retry: RetryAdvice?) {
        version = 1; self.id = id; ok = error == nil; self.result = result; self.error = error; self.retry = retry
    }

    public static func success(_ id: UUID, _ result: JSONValue) -> AgentResponse {
        AgentResponse(id: id, result: result, error: nil, retry: nil)
    }
    /// - Parameter stored: A final result for the request ID is in the request store.
    public static func failure(_ id: UUID, _ error: AgentFailure, stored: Bool) -> AgentResponse {
        AgentResponse(id: id, result: nil, error: error, retry: RetryAdvice(for: error, stored: stored))
    }

    /// A reply that was read from the request store. A stored failure always finishes its request ID.
    public var replayed: AgentResponse {
        guard let error else { return self }
        return .failure(id, error, stored: true)
    }
}
