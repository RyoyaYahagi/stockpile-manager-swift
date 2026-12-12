import CryptoKit
import Foundation

/// リレー配信用の最小化スナップショット v2 ドキュメント（契約 §3.4 / §6）
struct RelaySnapshotDocument: Codable, Equatable, Sendable {
    let schemaVersion: Int
    let generatedAt: String
    let source: String
    let revision: String
    let familyName: String?
    let items: [SnapshotItem]
    let bags: [SnapshotBag]
    let categories: [SnapshotCategory]

    struct SnapshotItem: Codable, Equatable, Sendable {
        let id: String
        let name: String
        let quantity: Int
        let category: String?
        let customCategoryId: String?
        let expiryDate: String?
        let bagId: String?
        let bagName: String?
        let locationNote: String?
        let janCode: String?
        let updatedAt: String
    }

    struct SnapshotBag: Codable, Equatable, Sendable {
        let id: String
        let name: String
        let updatedAt: String
    }

    struct SnapshotCategory: Codable, Equatable, Sendable {
        let id: String
        let name: String
        let icon: String?
        let updatedAt: String
    }
}

/// 最小化スナップショット構築エラー（契約 §3.1 `SNAPSHOT_INVALID` 上限チェック）
enum RelaySnapshotBuildError: Error, LocalizedError, Equatable {
    case itemLimitExceeded(count: Int, max: Int)
    case sizeLimitExceeded(bytes: Int, maxBytes: Int)

    var errorDescription: String? {
        switch self {
        case .itemLimitExceeded(let count, let max):
            return "スナップショットのアイテム数が上限を超えています（\(count)件 / 上限\(max)件）。"
        case .sizeLimitExceeded(let bytes, let maxBytes):
            return "スナップショットのデータサイズが上限を超えています（\(bytes) bytes / 上限\(maxBytes) bytes）。"
        }
    }
}

/// リレー用最小化スナップショット v2 ビルダー
enum RelaySnapshotBuilder {
    static let schemaVersion = 2
    static let maxItems = 5000
    static let maxBytes = 5 * 1024 * 1024

    private struct FingerprintPayload: Encodable {
        let familyName: String?
        let items: [RelaySnapshotDocument.SnapshotItem]
        let bags: [RelaySnapshotDocument.SnapshotBag]
        let categories: [RelaySnapshotDocument.SnapshotCategory]
    }

    /// `deletedAt == nil` の有効レコードのみから `generatedAt` を除外した決定論的 SHA-256 hex を計算する
    static func computeFingerprint(
        items: [Item],
        bags: [Bag],
        categories: [CustomCategory],
        familyName: String?
    ) -> String {
        let payload = buildContentPayload(
            items: items,
            bags: bags,
            categories: categories,
            familyName: familyName
        )
        return sha256Hex(for: payload)
    }

    /// 有効レコードのみを ID 昇順で格納した決定論的スナップショット v2 を生成する
    static func makeSnapshot(
        items: [Item],
        bags: [Bag],
        categories: [CustomCategory],
        familyName: String?,
        generatedAt: Date = Date()
    ) throws -> RelaySnapshotDocument {
        let activeItemsCount = items.reduce(into: 0) { count, item in
            if item.deletedAt == nil {
                count += 1
            }
        }
        if activeItemsCount > maxItems {
            throw RelaySnapshotBuildError.itemLimitExceeded(count: activeItemsCount, max: maxItems)
        }

        let payload = buildContentPayload(
            items: items,
            bags: bags,
            categories: categories,
            familyName: familyName
        )
        let fingerprint = sha256Hex(for: payload)
        let revision = String(fingerprint.prefix(16))

        return RelaySnapshotDocument(
            schemaVersion: schemaVersion,
            generatedAt: makeUTCDateTimeFormatter().string(from: generatedAt),
            source: "ios-app",
            revision: revision,
            familyName: payload.familyName,
            items: payload.items,
            bags: payload.bags,
            categories: payload.categories
        )
    }

    /// スナップショット v2 を決定論的 JSON Data にエンコードし、5MB 上限を検証する
    static func makeJSONData(
        items: [Item],
        bags: [Bag],
        categories: [CustomCategory],
        familyName: String?,
        generatedAt: Date = Date()
    ) throws -> Data {
        let snapshot = try makeSnapshot(
            items: items,
            bags: bags,
            categories: categories,
            familyName: familyName,
            generatedAt: generatedAt
        )
        return try encodeJSONData(snapshot)
    }

    /// 構築済み `RelaySnapshotDocument` を JSON Data 化し 5MB 上限を検証する
    static func encodeJSONData(_ snapshot: RelaySnapshotDocument) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let data = try encoder.encode(snapshot)
        if data.count > maxBytes {
            throw RelaySnapshotBuildError.sizeLimitExceeded(bytes: data.count, maxBytes: maxBytes)
        }
        return data
    }

    // MARK: - Private Helpers

    private static func buildContentPayload(
        items: [Item],
        bags: [Bag],
        categories: [CustomCategory],
        familyName: String?
    ) -> FingerprintPayload {
        let utcFormatter = makeUTCDateTimeFormatter()
        let dayFormatter = makeLocalDayFormatter()

        let snapshotItems = items
            .filter { $0.deletedAt == nil }
            .map { item -> RelaySnapshotDocument.SnapshotItem in
                let activeBag = (item.bag?.deletedAt == nil) ? item.bag : nil
                return RelaySnapshotDocument.SnapshotItem(
                    id: item.id.uuidString,
                    name: item.name,
                    quantity: item.quantity,
                    category: item.category,
                    customCategoryId: item.customCategoryId?.uuidString,
                    expiryDate: item.expiryDate.map { dayFormatter.string(from: $0) },
                    bagId: activeBag?.id.uuidString,
                    bagName: activeBag?.name,
                    locationNote: item.locationNote,
                    janCode: item.janCode,
                    updatedAt: utcFormatter.string(from: item.syncTimestamp)
                )
            }
            .sorted { $0.id < $1.id }

        let snapshotBags = bags
            .filter { $0.deletedAt == nil }
            .map { bag in
                RelaySnapshotDocument.SnapshotBag(
                    id: bag.id.uuidString,
                    name: bag.name,
                    updatedAt: utcFormatter.string(from: bag.syncTimestamp)
                )
            }
            .sorted { $0.id < $1.id }

        let snapshotCategories = categories
            .filter { $0.deletedAt == nil }
            .map { category in
                RelaySnapshotDocument.SnapshotCategory(
                    id: category.id.uuidString,
                    name: category.name,
                    icon: category.icon,
                    updatedAt: utcFormatter.string(from: category.syncTimestamp)
                )
            }
            .sorted { $0.id < $1.id }

        return FingerprintPayload(
            familyName: familyName,
            items: snapshotItems,
            bags: snapshotBags,
            categories: snapshotCategories
        )
    }

    private static func sha256Hex(for payload: FingerprintPayload) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let data = (try? encoder.encode(payload)) ?? Data()
        let digest = SHA256.hash(data: data)
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    private static func makeUTCDateTimeFormatter() -> ISO8601DateFormatter {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        return formatter
    }

    private static func makeLocalDayFormatter() -> DateFormatter {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone.current
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter
    }
}
