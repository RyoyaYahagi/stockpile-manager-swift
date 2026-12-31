import Foundation
import SwiftData

extension Notification.Name {
    static let didFailInventoryCloudSync = Notification.Name("didFailInventoryCloudSync")
}

/// 現在の家族に属する備蓄品・収納場所の絞り込みと、保存＋同期の共通処理
enum InventoryStore {
    static func scopedItems(
        _ items: [Item],
        family: Family?,
        includeDeleted: Bool = false
    ) -> [Item] {
        let scoped: [Item]
        if let family {
            let familyItems = deduplicated(items.filter { $0.family?.id == family.id })
            if !familyItems.isEmpty || family.prefersStrictCloudKitScoping {
                scoped = familyItems
            } else {
                scoped = deduplicated(items.filter { $0.family == nil })
            }
        } else {
            scoped = deduplicated(items.filter { $0.family == nil })
        }
        return includeDeleted ? scoped : scoped.filter(\.isActive)
    }

    static func scopedBags(
        _ bags: [Bag],
        family: Family?,
        includeDeleted: Bool = false
    ) -> [Bag] {
        let scoped: [Bag]
        if let family {
            let familyBags = deduplicated(bags.filter { $0.family?.id == family.id })
            if !familyBags.isEmpty || family.prefersStrictCloudKitScoping {
                scoped = familyBags
            } else {
                scoped = deduplicated(bags.filter { $0.family == nil })
            }
        } else {
            scoped = deduplicated(bags.filter { $0.family == nil })
        }
        return includeDeleted ? scoped : scoped.filter(\.isActive)
    }

    static func scopedCustomCategories(
        _ categories: [CustomCategory],
        family: Family?,
        includeDeleted: Bool = false
    ) -> [CustomCategory] {
        let scoped: [CustomCategory]
        if let family {
            let familyCategories = deduplicated(categories.filter { $0.family?.id == family.id })
            if !familyCategories.isEmpty || family.prefersStrictCloudKitScoping {
                scoped = familyCategories
            } else {
                scoped = deduplicated(categories.filter { $0.family == nil })
            }
        } else {
            scoped = deduplicated(categories.filter { $0.family == nil })
        }
        return includeDeleted ? scoped : scoped.filter(\.isActive)
    }

    /// 安心度の内訳
    struct Readiness: Equatable {
        /// 期限に余裕があり（期限切れでも30日以内でもない）、数量が1以上の品目数
        let readyCount: Int
        let itemCount: Int
        var datedReadyCount: Int = 0
        /// 必須ジャンルのうち、使える在庫があるもの
        let coveredCategories: [ItemCategory]
        /// 必須ジャンルのうち、使える在庫がないもの
        let missingCategories: [ItemCategory]

        /// 期限と品ぞろえを半分ずつ合わせた安心度。0〜100
        var percent: Int {
            let expiryScore = itemCount == 0 ? 0 : Double(readyCount) / Double(itemCount)
            let essentialCount = coveredCategories.count + missingCategories.count
            let coverageScore = essentialCount == 0 ? 1 : Double(coveredCategories.count) / Double(essentialCount)
            return Int(((expiryScore + coverageScore) / 2 * 100).rounded())
        }
    }

    /// 品ぞろえの判定に使う必須ジャンル（お菓子・その他は含めない）
    static let essentialCategories: [ItemCategory] = [
        .waterDrink, .stapleFood, .sideDish, .hygiene, .medicine, .powerLight
    ]

    static func readiness(of items: [Item]) -> Readiness {
        var readyCount = 0
        var datedReadyCount = 0
        var usableCategories: Set<ItemCategory> = []
        for item in items {
            let status = item.expiryStatus
            if item.quantity > 0 && !status.needsAttention {
                readyCount += 1
                if status == .safe { datedReadyCount += 1 }
            }
            // 期限切れでなく数量が1以上なら、そのジャンルは「ある」とみなす
            if item.quantity > 0 && status != .expired {
                usableCategories.insert(item.resolvedCategory)
            }
        }
        return Readiness(
            readyCount: readyCount,
            itemCount: items.count,
            datedReadyCount: datedReadyCount,
            coveredCategories: essentialCategories.filter { usableCategories.contains($0) },
            missingCategories: essentialCategories.filter { !usableCategories.contains($0) }
        )
    }

    /// 品目ごとにジャンルを 1 回だけ解決し、1 回の走査でまとめる。
    /// ジャンルごとに全品目を filter すると、その回数だけ推定が走ってしまう。
    static func groupedByCategory(_ items: [Item]) -> [ItemCategory: [Item]] {
        var grouped: [ItemCategory: [Item]] = [:]
        grouped.reserveCapacity(ItemCategory.allCases.count)
        for item in items {
            grouped[item.resolvedCategory, default: []].append(item)
        }
        return grouped
    }

    static func readinessPercent(of items: [Item]) -> Int {
        readiness(of: items).percent
    }

    /// 期限切れ・30日以内を、期限の近い順に並べたもの
    static func attentionItems(in items: [Item]) -> [Item] {
        items
            .filter { $0.expiryStatus.needsAttention }
            .sorted { ($0.expiryDate ?? .distantFuture) < ($1.expiryDate ?? .distantFuture) }
    }

    static func useOne(of item: Item) {
        item.quantity = max(0, item.quantity - 1)
        item.markUpdated()
    }

    static func renew(_ item: Item, expiryDate: Date?, quantity: Int? = nil) {
        item.expiryDate = expiryDate
        if let quantity {
            item.quantity = max(1, quantity)
        }
        item.notified30 = false
        item.notified7 = false
        item.notified1 = false
        item.markUpdated()
    }

    /// SwiftData can clear its bookkeeping after a save failure while a registered object
    /// still returns the attempted values. Capture only this action's existing models before
    /// writing to them. Inserts/deletes remain SwiftData's responsibility; the journal never
    /// inserts, deletes, or saves during recovery.
    @MainActor
    final class RollbackJournal {
        private let context: ModelContext
        private var capturedModels = Set<ObjectIdentifier>()
        private var capturedLinks = Set<ObjectIdentifier>()
        private var modelRestores: [() -> Void] = []
        private var linkRestores: [() -> Void] = []

        fileprivate init(context: ModelContext) { self.context = context }

        private func field<M: PersistentModel, V: Equatable>(
            _ model: M, _ keyPath: ReferenceWritableKeyPath<M, V>
        ) -> () -> Void {
            let original = model[keyPath: keyPath]
            return { [context] in
                guard model.modelContext === context, model[keyPath: keyPath] != original else { return }
                model[keyPath: keyPath] = original
            }
        }

        private func capture<M: PersistentModel>(_ model: M) -> Bool {
            model.modelContext === context && capturedModels.insert(ObjectIdentifier(model)).inserted
        }

        private func captureLinks<M: PersistentModel>(_ model: M) -> Bool {
            model.modelContext === context && capturedLinks.insert(ObjectIdentifier(model)).inserted
        }

        func remember(_ item: Item) {
            guard capture(item) else { return }
            modelRestores += [
                field(item, \.name), field(item, \.janCode), field(item, \.quantity),
                field(item, \.expiryDate), field(item, \.locationNote), field(item, \.category),
                field(item, \.customCategoryId), field(item, \.notified30), field(item, \.notified7),
                field(item, \.notified1), field(item, \.updatedAt), field(item, \.deletedAt),
                field(item, \.family), field(item, \.bag)
            ]
        }

        func remember(_ bag: Bag) {
            guard capture(bag) else { return }
            modelRestores += [
                field(bag, \.name), field(bag, \.updatedAt), field(bag, \.deletedAt), field(bag, \.family)
            ]
        }

        func remember(_ category: CustomCategory) {
            guard capture(category) else { return }
            modelRestores += [
                field(category, \.name), field(category, \.icon),
                field(category, \.updatedAt), field(category, \.deletedAt)
            ]
        }

        func remember(_ marker: CloudKitDeletionMarker) {
            guard capture(marker) else { return }
            modelRestores += [field(marker, \.deletedAt), field(marker, \.isPendingUpload)]
        }

        func rememberLinks(_ family: Family?) {
            guard let family, captureLinks(family) else { return }
            linkRestores += [field(family, \.items), field(family, \.bags)]
        }

        func rememberLinks(_ bag: Bag?) {
            guard let bag, captureLinks(bag) else { return }
            linkRestores.append(field(bag, \.items))
        }

        fileprivate func restore() {
            // Restore both the direct references and the inverse collections displayed in the UI.
            for restore in modelRestores { restore() }
            for restore in linkRestores { restore() }
        }
    }

    /// Mutations run synchronously from a clean context. A failed action cannot overwrite an
    /// unrelated unsaved edit, trigger notifications/sync, or leave a mutation for autosave.
    @MainActor
    static func commit(
        _ context: ModelContext, save: (ModelContext) throws -> Void = { try $0.save() },
        changing: (RollbackJournal) throws -> Void
    ) -> Bool {
        context.processPendingChanges()
        let journal = RollbackJournal(context: context)
        return commit(hasChanges: context.hasChanges, changing: {
            try changing(journal)
            context.processPendingChanges()
        }, save: {
            try save(context)
        }, rollback: {
            context.processPendingChanges()
            context.rollback()
            journal.restore()
            context.processPendingChanges()
            // Compensation writes only saved values; clear any bookkeeping they caused.
            if context.hasChanges { context.rollback() }
        })
    }

    static func commit(
        hasChanges: Bool, changing: () throws -> Void, save: () throws -> Void, rollback: () -> Void
    ) -> Bool {
        guard !hasChanges else { return false }
        do {
            try changing()
            try save()
            return true
        } catch {
            rollback()
            return false
        }
    }

    @MainActor
    static func change(
        _ context: ModelContext, family: Family?, needsNotificationReschedule: Bool = true,
        changing: (RollbackJournal) throws -> Void
    ) -> Bool {
        guard commit(context, changing: changing) else { return false }
        afterLocalSave(context, families: family.map { [$0] } ?? [],
                       needsNotificationReschedule: needsNotificationReschedule)
        return true
    }

    @MainActor
    static func familyForAddingItem(in context: ModelContext, selectedFamily: Family?) throws -> Family? {
        guard let selectedFamily, !selectedFamily.prefersStrictCloudKitScoping else { return selectedFamily }
        let allItems = try context.fetch(FetchDescriptor<Item>())
        if !allItems.contains(where: { $0.family?.id == selectedFamily.id }),
           allItems.contains(where: { $0.family == nil }) {
            return nil
        }
        return selectedFamily
    }

    @MainActor
    static func deleteItems(_ items: [Item], in context: ModelContext, family: Family?) -> [DeletedItemInfo]? {
        guard !items.isEmpty else { return [] }
        let snapshots = items.map { DeletedItemInfo(item: $0, deletionFamily: $0.family ?? family) }
        // Capture families before SwiftData invalidates deleted items.
        let deletionTargets = items.map { ($0, $0.family ?? family) }
        let families = deletionTargets.compactMap { $0.1 }
        guard commit(context, changing: { journal in
            let sharing = CloudKitFamilySharingService(modelContext: context)
            for (item, target) in deletionTargets {
                try sharing.deleteItemLocally(item, in: target, journal: journal)
            }
        }) else { return nil }
        afterLocalSave(context, families: families)
        return snapshots
    }

    private enum UndoError: Error { case missingOriginalRelationship, conflictingIdentity }

    @MainActor
    static func undoDeletion(_ snapshots: [DeletedItemInfo], in context: ModelContext) -> Bool {
        var syncFamilies: [Family] = []
        let restoredAt = Date()
        guard commit(context, changing: { journal in
            let families = try context.fetch(FetchDescriptor<Family>())
            let bags = try context.fetch(FetchDescriptor<Bag>())
            let itemsByID = Dictionary(grouping: try context.fetch(FetchDescriptor<Item>()), by: \.id)
            let sharing = CloudKitFamilySharingService(modelContext: context)
            for snapshot in snapshots {
                let familyMatches = families.filter { $0.id == snapshot.familyID }
                let markerMatches = families.filter { $0.id == snapshot.deletionFamilyID }
                let bagMatches = bags.filter {
                    $0.id == snapshot.bagID && $0.family?.id == snapshot.bagFamilyID
                        && $0.createdAt == snapshot.bagCreatedAt && $0.isActive
                }
                guard familyMatches.count <= 1, markerMatches.count <= 1, bagMatches.count <= 1 else {
                    throw UndoError.conflictingIdentity
                }
                let family = familyMatches.first
                let markerFamily = markerMatches.first
                let bag = bagMatches.first
                guard (snapshot.familyID == nil || family != nil),
                      (snapshot.deletionFamilyID == nil || markerFamily != nil),
                      (snapshot.bagID == nil || bag != nil) else {
                    throw UndoError.missingOriginalRelationship
                }
                if let colliding = itemsByID[snapshot.id] {
                    guard colliding.count == 1, let existing = colliding.first, existing.isActive,
                          existing.family?.id == snapshot.familyID, existing.createdAt == snapshot.createdAt else {
                        throw UndoError.conflictingIdentity
                    }
                } else {
                    journal.rememberLinks(family)
                    journal.rememberLinks(bag)
                    context.insert(snapshot.restoredItem(family: family, bag: bag, at: restoredAt))
                }
                if let markerFamily {
                    try sharing.removeDeletionMarkerIfNeeded(forItemID: snapshot.id, family: markerFamily)
                    syncFamilies.append(markerFamily)
                }
                if let family { syncFamilies.append(family) }
            }
        }) else { return false }
        afterLocalSave(context, families: syncFamilies)
        return true
    }

    @MainActor
    static func familyForAddingBag(in context: ModelContext, selectedFamily: Family?) throws -> Family? {
        guard let selectedFamily, !selectedFamily.prefersStrictCloudKitScoping else { return selectedFamily }
        let allBags = try context.fetch(FetchDescriptor<Bag>())
        if !allBags.contains(where: { $0.family?.id == selectedFamily.id }),
           allBags.contains(where: { $0.family == nil }) {
            return nil
        }
        return selectedFamily
    }

    @MainActor
    static func deleteBag(_ bag: Bag, in context: ModelContext, family: Family?) -> DeletedBagInfo? {
        let markerFamily = bag.family ?? family
        let info = DeletedBagInfo(id: bag.id, name: bag.name, createdAt: bag.createdAt,
                                  familyID: bag.family?.id, deletionFamilyID: markerFamily?.id,
                                  linkedItems: Set(bag.resolvedItems.map(DeletedBagInfo.LinkedItem.init)))
        guard change(context, family: markerFamily, needsNotificationReschedule: false, changing: { journal in
            try CloudKitFamilySharingService(modelContext: context)
                .deleteBagLocally(bag, in: markerFamily, journal: journal)
        }) else { return nil }
        return info
    }

    @MainActor
    static func undoBagDeletion(_ info: DeletedBagInfo, in context: ModelContext) -> Bool {
        var markerFamily: Family?
        guard commit(context, changing: { journal in
            let families = try context.fetch(FetchDescriptor<Family>())
            let familyMatches = families.filter { $0.id == info.familyID }
            let markerMatches = families.filter { $0.id == info.deletionFamilyID }
            guard familyMatches.count <= 1, markerMatches.count <= 1 else {
                throw UndoError.conflictingIdentity
            }
            let family = familyMatches.first
            markerFamily = markerMatches.first
            guard (info.familyID == nil || family != nil),
                  (info.deletionFamilyID == nil || markerFamily != nil) else {
                throw UndoError.missingOriginalRelationship
            }

            let bags = try context.fetch(FetchDescriptor<Bag>())
            guard !bags.contains(where: { $0.id == info.id }) else {
                throw UndoError.conflictingIdentity
            }
            journal.rememberLinks(family)
            let newBag = Bag(name: info.name)
            newBag.id = info.id
            newBag.createdAt = info.createdAt
            newBag.family = family
            newBag.markUpdated()
            context.insert(newBag)

            let items = try context.fetch(FetchDescriptor<Item>())
            let matching = items.filter { info.linkedItems.contains(DeletedBagInfo.LinkedItem($0)) }
            guard Set(matching.map(DeletedBagInfo.LinkedItem.init)).count == matching.count else {
                throw UndoError.conflictingIdentity
            }
            for item in matching where item.bag == nil {
                journal.remember(item)
                item.bag = newBag
                item.markUpdated()
            }
            if let markerFamily {
                try CloudKitFamilySharingService(modelContext: context)
                    .removeDeletionMarkerIfNeeded(forBagID: info.id, family: markerFamily)
            }
        }) else { return false }
        afterLocalSave(context, families: markerFamily.map { [$0] } ?? [], needsNotificationReschedule: false)
        return true
    }

    @MainActor
    static func afterLocalSave(
        _ modelContext: ModelContext, families: [Family], needsNotificationReschedule: Bool = true
    ) {
        if needsNotificationReschedule {
            NotificationManager.shared.requestReschedule(using: modelContext)
        }
        for family in deduplicated(families) where family.isCloudKitSharedFamily {
            Task {
                do {
                    let sharingService = CloudKitFamilySharingService(modelContext: modelContext)
                    try await sharingService.syncFamilyDataToCloudKit(for: family)
                } catch {
                    #if DEBUG
                    print("CloudKit同期に失敗: \(error)")
                    #endif
                    NotificationCenter.default.post(name: .didFailInventoryCloudSync, object: nil)
                }
            }
        }
    }

    private static func deduplicated<T: Identifiable>(_ source: [T]) -> [T] where T.ID == UUID {
        var seen = Set<UUID>()
        return source.filter { seen.insert($0.id).inserted }
    }
}

extension ExpiryStatus {
    /// ホームの「いま対応が必要」に出す状態か
    var needsAttention: Bool {
        self == .expired || self == .imminent || self == .approaching
    }
}

/// In-memory snapshot of the original stock record, not the currently selected family's record.
struct DeletedItemInfo {
    let id: UUID
    let name: String
    let janCode: String?
    let quantity: Int
    let expiryDate: Date?
    let locationNote: String?
    let category: String?
    let customCategoryID: UUID?
    let bagID: UUID?
    let bagFamilyID: UUID?
    let bagCreatedAt: Date?
    let familyID: UUID?
    let deletionFamilyID: UUID?
    let createdAt: Date
    let notified30: Bool
    let notified7: Bool
    let notified1: Bool

    init(item: Item, deletionFamily: Family?) {
        id = item.id
        name = item.name
        janCode = item.janCode
        quantity = item.quantity
        expiryDate = item.expiryDate
        locationNote = item.locationNote
        category = item.category
        customCategoryID = item.customCategoryId
        bagID = item.bag?.id
        bagFamilyID = item.bag?.family?.id
        bagCreatedAt = item.bag?.createdAt
        familyID = item.family?.id
        deletionFamilyID = deletionFamily?.id
        createdAt = item.createdAt
        notified30 = item.notified30
        notified7 = item.notified7
        notified1 = item.notified1
    }

    func restoredItem(family: Family?, bag: Bag?, at restoredAt: Date) -> Item {
        let item = Item(name: name, janCode: janCode, quantity: quantity, expiryDate: expiryDate,
                        locationNote: locationNote, category: category, customCategoryId: customCategoryID)
        item.id = id
        item.createdAt = createdAt
        item.family = family
        item.bag = bag
        item.notified30 = notified30
        item.notified7 = notified7
        item.notified1 = notified1
        // A newer modification timestamp is intentional so a previous deletion cannot win.
        item.markUpdated(at: restoredAt)
        return item
    }
}

struct DeletedBagInfo {
    let id: UUID
    let name: String
    let createdAt: Date
    let familyID: UUID?
    let deletionFamilyID: UUID?
    let linkedItems: Set<LinkedItem>

    struct LinkedItem: Hashable {
        let id: UUID
        let familyID: UUID?
        let createdAt: Date
        let isActive: Bool

        init(_ item: Item) {
            id = item.id
            familyID = item.family?.id
            createdAt = item.createdAt
            isActive = item.isActive
        }
    }
}
