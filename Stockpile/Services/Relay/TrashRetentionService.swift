import Foundation
import SwiftData

/// 論理削除（30日ゴミ箱）および期限切れレコードの物理削除を管理するサービス
enum TrashRetentionService {
    static let retentionDays: Int = 30

    // MARK: - Move to Trash (Soft Delete)

    /// 備蓄品をゴミ箱へ移動する（論理削除のみ。CloudKitDeletionMarker は発行しない）
    static func moveToTrash(_ item: Item, now: Date = Date()) {
        item.deletedAt = now
        item.markUpdated(at: now)
    }

    /// 収納場所をゴミ箱へ移動する（論理削除のみ。CloudKitDeletionMarker は発行しない）
    static func moveToTrash(_ bag: Bag, now: Date = Date()) {
        bag.deletedAt = now
        bag.markUpdated(at: now)
    }

    /// カスタムジャンルをゴミ箱へ移動する（論理削除のみ。CloudKitDeletionMarker は発行しない）
    static func moveToTrash(_ category: CustomCategory, now: Date = Date()) {
        category.deletedAt = now
        category.markUpdated(at: now)
    }

    // MARK: - Restore

    /// ゴミ箱から備蓄品を復元する
    static func restore(_ item: Item, now: Date = Date()) {
        item.deletedAt = nil
        item.markUpdated(at: now)
    }

    /// ゴミ箱から収納場所を復元する
    static func restore(_ bag: Bag, now: Date = Date()) {
        bag.deletedAt = nil
        bag.markUpdated(at: now)
    }

    /// ゴミ箱からカスタムジャンルを復元する
    static func restore(_ category: CustomCategory, now: Date = Date()) {
        category.deletedAt = nil
        category.markUpdated(at: now)
    }

    // MARK: - Purge Expired Trash

    /// `deletedAt` から `retentionDays`（30日）以上経過したレコードを物理削除する。
    /// Item / Bag が共有家族に属する場合は、この物理削除時点でのみ `CloudKitDeletionMarker` を発行する。
    /// - Returns: 物理削除したレコードの合計件数
    @MainActor
    @discardableResult
    static func purgeExpiredTrash(
        in modelContext: ModelContext,
        family: Family?,
        now: Date = Date()
    ) -> Int {
        purgeExpiredTrashResult(in: modelContext, family: family, now: now) ?? 0
    }

    /// Nil means the local operation did not commit; zero is a successful no-op.
    @MainActor
    static func purgeExpiredTrashResult(
        in modelContext: ModelContext, family: Family?, now: Date = Date(), syncAfterSave: Bool = false
    ) -> Int? {
        let cutoffDate = Calendar.current.date(byAdding: .day, value: -retentionDays, to: now)
            ?? now.addingTimeInterval(-TimeInterval(retentionDays) * 86_400)

        var purgedCount = 0

        guard InventoryStore.commit(modelContext, changing: { journal in
            let allItems = try modelContext.fetch(FetchDescriptor<Item>())
            let scopedItems = InventoryStore.scopedItems(allItems, family: family, includeDeleted: true)
            for item in scopedItems {
                guard let deletedAt = item.deletedAt, deletedAt <= cutoffDate else { continue }
                journal.remember(item)
                journal.rememberLinks(item.family)
                journal.rememberLinks(item.bag)
                let targetFamily = family ?? item.family
                if let targetFamily, targetFamily.isCloudKitSharedFamily {
                    try upsertDeletionMarker(
                        in: modelContext,
                        familyID: targetFamily.id,
                        entityType: .item,
                        targetRecordID: item.id.uuidString,
                        deletedAt: now, journal: journal
                    )
                }
                modelContext.delete(item)
                purgedCount += 1
            }
            let allBags = try modelContext.fetch(FetchDescriptor<Bag>())
            let scopedBags = InventoryStore.scopedBags(allBags, family: family, includeDeleted: true)
            for bag in scopedBags {
                guard let deletedAt = bag.deletedAt, deletedAt <= cutoffDate else { continue }
                journal.remember(bag)
                journal.rememberLinks(bag)
                journal.rememberLinks(bag.family)
                for linkedItem in bag.resolvedItems {
                    journal.remember(linkedItem)
                    if !linkedItem.isDeleted {
                        linkedItem.bag = nil
                        linkedItem.markUpdated(at: now)
                    }
                }
                let targetFamily = family ?? bag.family
                if let targetFamily, targetFamily.isCloudKitSharedFamily {
                    try upsertDeletionMarker(
                        in: modelContext,
                        familyID: targetFamily.id,
                        entityType: .bag,
                        targetRecordID: bag.id.uuidString,
                        deletedAt: now, journal: journal
                    )
                }
                modelContext.delete(bag)
                purgedCount += 1
            }
            let allCategories = try modelContext.fetch(FetchDescriptor<CustomCategory>())
            let scopedCategories = InventoryStore.scopedCustomCategories(
                allCategories,
                family: family,
                includeDeleted: true
            )
            for category in scopedCategories {
                guard let deletedAt = category.deletedAt, deletedAt <= cutoffDate else { continue }
                modelContext.delete(category)
                purgedCount += 1
            }
        }) else { return nil }

        if syncAfterSave && purgedCount > 0 {
            InventoryStore.afterLocalSave(modelContext, families: family.map { [$0] } ?? [])
        }

        return purgedCount
    }

    @MainActor
    private static func upsertDeletionMarker(
        in modelContext: ModelContext,
        familyID: UUID,
        entityType: CloudKitDeletionMarkerEntityType,
        targetRecordID: String,
        deletedAt: Date,
        journal: InventoryStore.RollbackJournal
    ) throws {
        let entityTypeRawValue = entityType.rawValue
        let descriptor = FetchDescriptor<CloudKitDeletionMarker>(
            predicate: #Predicate {
                $0.familyID == familyID
                    && $0.entityTypeRawValue == entityTypeRawValue
                    && $0.targetRecordID == targetRecordID
            }
        )
        if let existing = try modelContext.fetch(descriptor).first {
            journal.remember(existing)
            existing.deletedAt = max(existing.deletedAt, deletedAt)
            existing.isPendingUpload = true
            return
        }

        let marker = CloudKitDeletionMarker(
            familyID: familyID,
            entityType: entityType,
            targetRecordID: targetRecordID,
            deletedAt: deletedAt,
            isPendingUpload: true
        )
        modelContext.insert(marker)
    }
}
