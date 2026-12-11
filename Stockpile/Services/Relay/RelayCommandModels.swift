import CryptoKit
import Foundation
import Observation

/// 契約 §3.1 共通エラーコード
enum RelayErrorCode: String, Codable, Sendable {
    case INVALID_ARGUMENT
    case SNAPSHOT_INVALID
    case STRICT_WARNING
    case PERMISSION_DENIED
    case APPROVAL_REQUIRED
    case NOT_FOUND
    case CONFLICT
    case IDEMPOTENCY_CONFLICT
    case EXPIRED
    case UNAUTHORIZED
    case UNSUPPORTED_COMMAND
    case INTERNAL_ERROR

    var exitCode: Int {
        switch self {
        case .INVALID_ARGUMENT: return 1
        case .SNAPSHOT_INVALID: return 2
        case .STRICT_WARNING: return 3
        case .PERMISSION_DENIED: return 10
        case .APPROVAL_REQUIRED: return 11
        case .NOT_FOUND: return 12
        case .CONFLICT: return 13
        case .IDEMPOTENCY_CONFLICT: return 14
        case .EXPIRED: return 15
        case .UNAUTHORIZED: return 16
        case .UNSUPPORTED_COMMAND: return 17
        case .INTERNAL_ERROR: return 99
        }
    }

    var defaultRetryable: Bool {
        self == .INTERNAL_ERROR
    }
}

/// 契約 §3.1 共通エラーオブジェクト
struct RelayErrorObject: Codable, Equatable, Sendable {
    let code: RelayErrorCode
    let message: String
    let retryable: Bool
    let details: [String: String]?

    init(
        code: RelayErrorCode,
        message: String,
        retryable: Bool? = nil,
        details: [String: String]? = nil
    ) {
        self.code = code
        self.message = message
        self.retryable = retryable ?? code.defaultRetryable
        self.details = details
    }
}

/// 契約 §3.4 コマンド処理結果ステータス（7種）
enum RelayCommandStatus: String, Codable, Sendable {
    case applied
    case pendingApproval = "pending_approval"
    case rejected
    case denied
    case conflict
    case expired
    case error
}

/// JSON の任意値を表現し、正規化 JSON 文字列化できる Codable 型
enum RelayJSONValue: Codable, Equatable, Sendable {
    case string(String)
    case int(Int)
    case double(Double)
    case bool(Bool)
    case null
    case array([RelayJSONValue])
    case object([String: RelayJSONValue])

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .null
        } else if let boolVal = try? container.decode(Bool.self) {
            self = .bool(boolVal)
        } else if let intVal = try? container.decode(Int.self) {
            self = .int(intVal)
        } else if let doubleVal = try? container.decode(Double.self) {
            self = .double(doubleVal)
        } else if let stringVal = try? container.decode(String.self) {
            self = .string(stringVal)
        } else if let arrayVal = try? container.decode([RelayJSONValue].self) {
            self = .array(arrayVal)
        } else if let objectVal = try? container.decode([String: RelayJSONValue].self) {
            self = .object(objectVal)
        } else {
            throw DecodingError.dataCorruptedError(
                in: container,
                debugDescription: "Unsupported JSON value"
            )
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .string(let value):
            try container.encode(value)
        case .int(let value):
            try container.encode(value)
        case .double(let value):
            try container.encode(value)
        case .bool(let value):
            try container.encode(value)
        case .null:
            try container.encodeNil()
        case .array(let values):
            try container.encode(values)
        case .object(let dict):
            try container.encode(dict)
        }
    }

    var stringValue: String? {
        if case .string(let value) = self { return value }
        return nil
    }

    var intValue: Int? {
        if case .int(let value) = self { return value }
        return nil
    }

    var doubleValue: Double? {
        switch self {
        case .double(let value): return value
        case .int(let value): return Double(value)
        default: return nil
        }
    }

    var boolValue: Bool? {
        if case .bool(let value) = self { return value }
        return nil
    }

    var isNull: Bool {
        if case .null = self { return true }
        return false
    }

    /// キーを辞書順ソートした決定論的な正規化 JSON 文字列を生成する
    func canonicalJSONString() -> String {
        switch self {
        case .null:
            return "null"
        case .bool(let value):
            return value ? "true" : "false"
        case .int(let value):
            return String(value)
        case .double(let value):
            if value.isFinite {
                return String(value)
            }
            return "null"
        case .string(let value):
            return Self.escapeJSONString(value)
        case .array(let elements):
            let body = elements.map { $0.canonicalJSONString() }.joined(separator: ",")
            return "[\(body)]"
        case .object(let dictionary):
            let sortedKeys = dictionary.keys.sorted()
            let body = sortedKeys.compactMap { key -> String? in
                guard let val = dictionary[key] else { return nil }
                return "\(Self.escapeJSONString(key)):\(val.canonicalJSONString())"
            }.joined(separator: ",")
            return "{\(body)}"
        }
    }

    private static func escapeJSONString(_ input: String) -> String {
        var result = "\""
        result.reserveCapacity(input.count + 2)
        for scalar in input.unicodeScalars {
            switch scalar.value {
            case 0x22: result += "\\\""
            case 0x5C: result += "\\\\"
            case 0x08: result += "\\b"
            case 0x0C: result += "\\f"
            case 0x0A: result += "\\n"
            case 0x0D: result += "\\r"
            case 0x09: result += "\\t"
            case 0x00...0x1F:
                result += String(format: "\\u%04x", scalar.value)
            default:
                result.unicodeScalars.append(scalar)
            }
        }
        result += "\""
        return result
    }
}

/// 契約 §3.4 コマンド封筒（6フィールド＋任意 idempotencyKey）
struct RelayCommandEnvelope: Codable, Equatable, Identifiable, Sendable {
    let commandId: String
    let issuedAt: String
    let origin: String
    let type: String
    let payload: [String: RelayJSONValue]
    let baseUpdatedAt: String?
    var idempotencyKey: String?

    var id: String { commandId }

    var capability: RelayCapability? {
        RelayCapability(rawValue: type)
    }

    init(
        commandId: String,
        issuedAt: String,
        origin: String,
        type: String,
        payload: [String: RelayJSONValue],
        baseUpdatedAt: String? = nil,
        idempotencyKey: String? = nil
    ) {
        self.commandId = commandId
        self.issuedAt = issuedAt
        self.origin = origin
        self.type = type
        self.payload = payload
        self.baseUpdatedAt = baseUpdatedAt
        self.idempotencyKey = idempotencyKey
    }

    /// ソート済み payload・type・baseUpdatedAt から決定論的な SHA-256 ハッシュ（小文字 hex）を生成する
    func canonicalPayloadHash() -> String {
        let canonicalObject: RelayJSONValue = .object([
            "baseUpdatedAt": baseUpdatedAt.map { .string($0) } ?? .null,
            "payload": .object(payload),
            "type": .string(type)
        ])
        let canonicalString = canonicalObject.canonicalJSONString()
        let digest = SHA256.hash(data: Data(canonicalString.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }
}

/// 適用後の最新エンティティスナップショット（Read-Your-Writes 保証用）
struct RelayEntitySnapshot: Codable, Equatable, Sendable {
    let id: String
    let entityType: String
    var name: String?
    var quantity: Int?
    var category: String?
    var customCategoryId: String?
    var expiryDate: String?
    var bagId: String?
    var locationNote: String?
    var janCode: String?
    var icon: String?
    var updatedAt: String?
    var deletedAt: String?

    init(
        id: String,
        entityType: String,
        name: String? = nil,
        quantity: Int? = nil,
        category: String? = nil,
        customCategoryId: String? = nil,
        expiryDate: String? = nil,
        bagId: String? = nil,
        locationNote: String? = nil,
        janCode: String? = nil,
        icon: String? = nil,
        updatedAt: String? = nil,
        deletedAt: String? = nil
    ) {
        self.id = id
        self.entityType = entityType
        self.name = name
        self.quantity = quantity
        self.category = category
        self.customCategoryId = customCategoryId
        self.expiryDate = expiryDate
        self.bagId = bagId
        self.locationNote = locationNote
        self.janCode = janCode
        self.icon = icon
        self.updatedAt = updatedAt
        self.deletedAt = deletedAt
    }
}

/// コマンド実行結果（リレー書き戻し・冪等キャッシュ用）
struct RelayCommandResult: Codable, Equatable, Sendable {
    let commandId: String
    let idempotencyKey: String?
    let type: String
    let status: RelayCommandStatus
    let processedAt: String
    var idempotentReplay: Bool
    var affectedId: String?
    var item: RelayEntitySnapshot?
    var bag: RelayEntitySnapshot?
    var category: RelayEntitySnapshot?
    var error: RelayErrorObject?

    init(
        commandId: String,
        idempotencyKey: String? = nil,
        type: String,
        status: RelayCommandStatus,
        processedAt: String,
        idempotentReplay: Bool = false,
        affectedId: String? = nil,
        item: RelayEntitySnapshot? = nil,
        bag: RelayEntitySnapshot? = nil,
        category: RelayEntitySnapshot? = nil,
        error: RelayErrorObject? = nil
    ) {
        self.commandId = commandId
        self.idempotencyKey = idempotencyKey
        self.type = type
        self.status = status
        self.processedAt = processedAt
        self.idempotentReplay = idempotentReplay
        self.affectedId = affectedId
        self.item = item
        self.bag = bag
        self.category = category
        self.error = error
    }
}

/// 承認キューに滞留中のコマンド項目
struct RelayPendingItem: Codable, Equatable, Identifiable, Sendable {
    let envelope: RelayCommandEnvelope
    let expiresAt: String
    let state: RelayCommandStatus

    var id: String { envelope.commandId }

    init(
        envelope: RelayCommandEnvelope,
        expiresAt: String,
        state: RelayCommandStatus = .pendingApproval
    ) {
        self.envelope = envelope
        self.expiresAt = expiresAt
        self.state = state
    }
}

/// 監査ログ1件
struct RelayAuditEvent: Codable, Equatable, Identifiable, Sendable {
    let id: UUID
    let timestamp: Date
    let action: String
    let commandId: String?
    let commandType: String?
    let status: String
    let summary: String

    init(
        id: UUID = UUID(),
        timestamp: Date = Date(),
        action: String,
        commandId: String? = nil,
        commandType: String? = nil,
        status: String,
        summary: String
    ) {
        self.id = id
        self.timestamp = timestamp
        self.action = action
        self.commandId = commandId
        self.commandType = commandType
        self.status = status
        self.summary = summary
    }
}

/// リレー連携のローカル監査ログストア（最大500件、UserDefaults 永続化）
@MainActor
@Observable
final class RelayAuditLogStore {
    static let shared = RelayAuditLogStore()
    static let maxEntries = 500

    private(set) var entries: [RelayAuditEvent]

    @ObservationIgnored private let userDefaults: UserDefaults
    @ObservationIgnored private let storageKey: String

    init(
        userDefaults: UserDefaults = .standard,
        storageKey: String = "relay.auditLog.v1"
    ) {
        self.userDefaults = userDefaults
        self.storageKey = storageKey
        self.entries = Self.loadEntries(from: userDefaults, key: storageKey)
    }

    func record(
        action: String,
        commandId: String? = nil,
        commandType: String? = nil,
        status: String,
        summary: String
    ) {
        let event = RelayAuditEvent(
            action: action,
            commandId: commandId,
            commandType: commandType,
            status: status,
            summary: summary
        )
        entries.insert(event, at: 0)
        if entries.count > Self.maxEntries {
            entries = Array(entries.prefix(Self.maxEntries))
        }
        persist()
    }

    func clear() {
        entries = []
        userDefaults.removeObject(forKey: storageKey)
    }

    private func persist() {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        if let data = try? encoder.encode(entries) {
            userDefaults.set(data, forKey: storageKey)
        }
    }

    private static func loadEntries(from userDefaults: UserDefaults, key: String) -> [RelayAuditEvent] {
        guard let data = userDefaults.data(forKey: key) else { return [] }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let decoded = try? decoder.decode([RelayAuditEvent].self, from: data) else {
            return []
        }
        if decoded.count > maxEntries {
            return Array(decoded.prefix(maxEntries))
        }
        return decoded
    }
}
