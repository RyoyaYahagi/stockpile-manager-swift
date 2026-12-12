import Foundation

/// 処理済みコマンドの冪等キャッシュ1件
struct RelayIdempotencyRecord: Codable, Equatable, Sendable {
    let key: String
    let payloadHash: String
    let result: RelayCommandResult
    let recordedAt: Date

    init(
        key: String,
        payloadHash: String,
        result: RelayCommandResult,
        recordedAt: Date
    ) {
        self.key = key
        self.payloadHash = payloadHash
        self.result = result
        self.recordedAt = recordedAt
    }
}

/// 冪等キー照会結果
enum RelayIdempotencyLookup: Equatable, Sendable {
    case notFound
    case replay(RelayCommandResult)
    case conflict
}

/// 処理済みコマンドの冪等キーとペイロードハッシュを永続管理するストア（最大1000件）
@MainActor
final class RelayIdempotencyStore {
    static let shared = RelayIdempotencyStore()
    static let maxRecords = 1000

    private let userDefaults: UserDefaults
    private let storageKey: String
    private var records: [RelayIdempotencyRecord]

    init(
        userDefaults: UserDefaults = .standard,
        storageKey: String = "relay.idempotency.v1"
    ) {
        self.userDefaults = userDefaults
        self.storageKey = storageKey
        self.records = Self.loadRecords(from: userDefaults, key: storageKey)
    }

    var count: Int {
        records.count
    }

    /// 同一キーの過去記録を照会する。
    /// - 同一キー＋同一ハッシュ: `idempotentReplay = true` を付与して `.replay` を返す
    /// - 同一キー＋別ハッシュ: `.conflict` を返す
    /// - 未登録: `.notFound` を返す
    func lookup(key: String, payloadHash: String) -> RelayIdempotencyLookup {
        guard let existing = records.first(where: { $0.key == key }) else {
            return .notFound
        }
        if existing.payloadHash == payloadHash {
            var replayedResult = existing.result
            replayedResult.idempotentReplay = true
            return .replay(replayedResult)
        }
        return .conflict
    }

    /// 確定したコマンド実行結果を記録する（最新最大1000件を保持）
    func record(
        key: String,
        payloadHash: String,
        result: RelayCommandResult,
        at date: Date = Date()
    ) {
        records.removeAll { $0.key == key }
        let entry = RelayIdempotencyRecord(
            key: key,
            payloadHash: payloadHash,
            result: result,
            recordedAt: date
        )
        records.insert(entry, at: 0)
        if records.count > Self.maxRecords {
            records = Array(records.prefix(Self.maxRecords))
        }
        persist()
    }

    /// 保持している冪等キャッシュをすべて削除する
    func clear() {
        records = []
        userDefaults.removeObject(forKey: storageKey)
    }

    private func persist() {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        if let data = try? encoder.encode(records) {
            userDefaults.set(data, forKey: storageKey)
        }
    }

    private static func loadRecords(
        from userDefaults: UserDefaults,
        key: String
    ) -> [RelayIdempotencyRecord] {
        guard let data = userDefaults.data(forKey: key) else { return [] }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let decoded = try? decoder.decode([RelayIdempotencyRecord].self, from: data) else {
            return []
        }
        if decoded.count > maxRecords {
            return Array(decoded.prefix(maxRecords))
        }
        return decoded
    }
}
