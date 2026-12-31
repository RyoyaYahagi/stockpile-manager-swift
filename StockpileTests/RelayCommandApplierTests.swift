import Foundation
import SwiftData
import Testing
@testable import Stockpile

@MainActor
struct RelayCommandApplierTests {

    private func makeIsolatedDefaults() -> UserDefaults {
        let suiteName = "com.stockpile.tests.relay.applier.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        return defaults
    }

    private func makeInMemoryContainer() throws -> ModelContainer {
        let config = ModelConfiguration(isStoredInMemoryOnly: true, cloudKitDatabase: .none)
        return try ModelContainer(
            for: Family.self,
            User.self,
            Bag.self,
            Item.self,
            CustomCategory.self,
            CloudKitDeletionMarker.self,
            NotificationSettings.self,
            configurations: config
        )
    }

    private func makeApplier(
        context: ModelContext,
        defaults: UserDefaults
    ) -> (RelayCommandApplier, RelayIdempotencyStore) {
        let idempotency = RelayIdempotencyStore(
            userDefaults: defaults,
            storageKey: "test.idem.\(UUID().uuidString)"
        )
        let applier = RelayCommandApplier(
            modelContext: context,
            idempotencyStore: idempotency,
            saveHandler: { ctx, _ in
                do {
                    try ctx.save()
                    return true
                } catch {
                    return false
                }
            }
        )
        return (applier, idempotency)
    }

    private func iso8601(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        return formatter.string(from: date)
    }

    @Test
    func failedRelaySaveDoesNotLeaveQuantityChangeForAutosaveOrDoubleApplyRetry() throws {
        let container = try makeInMemoryContainer()
        let context = ModelContext(container)
        context.autosaveEnabled = false
        let time = Date(timeIntervalSince1970: 1_765_000_000)
        let item = Item(name: "試験用", quantity: 3)
        item.markUpdated(at: time)
        context.insert(item)
        try context.save()

        var fail = true
        let applier = RelayCommandApplier(modelContext: context, idempotencyStore: RelayIdempotencyStore(
            userDefaults: makeIsolatedDefaults(), storageKey: "test.p1.rollback"
        ), saveHandler: { ctx, _ in
            guard !fail else { return false }
            do { try ctx.save(); return true } catch { return false }
        })
        let command = RelayCommandEnvelope(
            commandId: "p1-save-failure", issuedAt: iso8601(time), origin: "test",
            type: RelayCapability.itemAdjustQuantity.rawValue,
            payload: ["id": .string(item.id.uuidString), "delta": .int(-1)], baseUpdatedAt: iso8601(time)
        )
        let attemptTime = time.addingTimeInterval(30)
        let failed = applier.apply(command, family: nil, now: attemptTime)
        #expect(failed.status == .error)
        #expect(failed.error?.retryable == true)
        #expect(item.quantity == 3)
        #expect(item.updatedAt == time)
        #expect(!context.hasChanges)
        let failedReadback = ModelContext(container)
        #expect(try failedReadback.fetch(FetchDescriptor<Item>()).first?.quantity == 3)

        fail = false
        let retried = applier.apply(command, family: nil, now: attemptTime)
        #expect(retried.status == .applied)
        #expect(item.quantity == 2)
        #expect(item.updatedAt == attemptTime)
        let successReadback = ModelContext(container)
        #expect(try successReadback.fetch(FetchDescriptor<Item>()).first?.quantity == 2)
    }

    // MARK: - item.add

    @Test
    func itemAddSucceedsWithZeroQuantityLocalExpiryAndExistingBag() throws {
        let container = try makeInMemoryContainer()
        let context = ModelContext(container)
        let defaults = makeIsolatedDefaults()
        let (applier, _) = makeApplier(context: context, defaults: defaults)

        let now = Date(timeIntervalSince1970: 1_765_000_000)
        let bag = Bag(name: "玄関バッグ")
        bag.markUpdated(at: now)
        context.insert(bag)
        try context.save()

        let envelope = RelayCommandEnvelope(
            commandId: "cmd-item-add-1",
            issuedAt: iso8601(now),
            origin: "ai-client",
            type: RelayCapability.itemAdd.rawValue,
            payload: [
                "name": .string("非常用飲料水"),
                "quantity": .int(0),
                "expiryDate": .string("2028-04-15"),
                "bagId": .string(bag.id.uuidString),
                "locationNote": .string("下段")
            ],
            baseUpdatedAt: nil
        )

        let result = applier.apply(envelope, family: nil, now: now)

        #expect(result.status == .applied)
        #expect(result.error == nil)
        #expect(result.affectedId != nil)
        #expect(result.item?.name == "非常用飲料水")
        #expect(result.item?.quantity == 0)
        #expect(result.item?.expiryDate == "2028-04-15")
        #expect(result.item?.bagId == bag.id.uuidString)
        #expect(result.item?.locationNote == "下段")

        let fetchedItems = try context.fetch(FetchDescriptor<Item>())
        #expect(fetchedItems.count == 1)
        let stored = fetchedItems[0]
        #expect(stored.quantity == 0)
        #expect(stored.bag?.id == bag.id)
        if let expiry = stored.expiryDate {
            let comps = Calendar.current.dateComponents([.year, .month, .day, .hour, .minute], from: expiry)
            #expect(comps.year == 2028)
            #expect(comps.month == 4)
            #expect(comps.day == 15)
            #expect(comps.hour == 0)
            #expect(comps.minute == 0)
        } else {
            Issue.record("expiryDate should not be nil")
        }
    }

    @Test
    func itemAddWithMissingBagIdReturnsNotFoundAndDoesNotCreateBag() throws {
        let container = try makeInMemoryContainer()
        let context = ModelContext(container)
        let defaults = makeIsolatedDefaults()
        let (applier, _) = makeApplier(context: context, defaults: defaults)

        let now = Date(timeIntervalSince1970: 1_765_000_000)
        let envelope = RelayCommandEnvelope(
            commandId: "cmd-item-add-missing-bag",
            issuedAt: iso8601(now),
            origin: "ai-client",
            type: RelayCapability.itemAdd.rawValue,
            payload: [
                "name": .string("乾パン"),
                "quantity": .int(2),
                "bagId": .string(UUID().uuidString)
            ]
        )

        let result = applier.apply(envelope, family: nil, now: now)

        #expect(result.status == .error)
        #expect(result.error?.code == .NOT_FOUND)
        #expect((try context.fetch(FetchDescriptor<Bag>())).isEmpty)
        #expect((try context.fetch(FetchDescriptor<Item>())).isEmpty)
    }

    @Test
    func itemAddWithNonNilBaseUpdatedAtReturnsInvalidArgument() throws {
        let container = try makeInMemoryContainer()
        let context = ModelContext(container)
        let defaults = makeIsolatedDefaults()
        let (applier, _) = makeApplier(context: context, defaults: defaults)

        let now = Date(timeIntervalSince1970: 1_765_000_000)
        let envelope = RelayCommandEnvelope(
            commandId: "cmd-item-add-bad-base",
            issuedAt: iso8601(now),
            origin: "ai-client",
            type: RelayCapability.itemAdd.rawValue,
            payload: [
                "name": .string("カイロ"),
                "quantity": .int(5)
            ],
            baseUpdatedAt: iso8601(now)
        )

        let result = applier.apply(envelope, family: nil, now: now)

        #expect(result.status == .error)
        #expect(result.error?.code == .INVALID_ARGUMENT)
    }

    // MARK: - item.update

    @Test
    func itemUpdateSupportsPartialUpdateAndEnforcesOptimisticLock() throws {
        let container = try makeInMemoryContainer()
        let context = ModelContext(container)
        let defaults = makeIsolatedDefaults()
        let (applier, _) = makeApplier(context: context, defaults: defaults)

        let t0 = Date(timeIntervalSince1970: 1_765_000_000)
        let t1 = Date(timeIntervalSince1970: 1_765_000_120)
        let item = Item(name: "アルファ米", janCode: "4900000000001", quantity: 4, locationNote: "押し入れ")
        item.markUpdated(at: t0)
        context.insert(item)
        try context.save()

        // baseUpdatedAt == nil -> INVALID_ARGUMENT
        let missingBase = RelayCommandEnvelope(
            commandId: "cmd-item-upd-nil",
            issuedAt: iso8601(t1),
            origin: "ai-client",
            type: RelayCapability.itemUpdate.rawValue,
            payload: ["id": .string(item.id.uuidString), "name": .string("五目ごはん")],
            baseUpdatedAt: nil
        )
        let nilResult = applier.apply(missingBase, family: nil, now: t1)
        #expect(nilResult.status == .error)
        #expect(nilResult.error?.code == .INVALID_ARGUMENT)

        // baseUpdatedAt 不一致 -> CONFLICT
        let mismatchBase = RelayCommandEnvelope(
            commandId: "cmd-item-upd-conflict",
            issuedAt: iso8601(t1),
            origin: "ai-client",
            type: RelayCapability.itemUpdate.rawValue,
            payload: ["id": .string(item.id.uuidString), "name": .string("五目ごはん")],
            baseUpdatedAt: iso8601(t0.addingTimeInterval(-60))
        )
        let conflictResult = applier.apply(mismatchBase, family: nil, now: t1)
        #expect(conflictResult.status == .conflict)
        #expect(conflictResult.error?.code == .CONFLICT)

        // 正常部分更新（name のみ更新し quantity / janCode / locationNote は維持）
        let validUpdate = RelayCommandEnvelope(
            commandId: "cmd-item-upd-ok",
            issuedAt: iso8601(t1),
            origin: "ai-client",
            type: RelayCapability.itemUpdate.rawValue,
            payload: ["id": .string(item.id.uuidString), "name": .string("五目ごはん")],
            baseUpdatedAt: iso8601(t0)
        )
        let okResult = applier.apply(validUpdate, family: nil, now: t1)
        #expect(okResult.status == .applied)
        #expect(okResult.item?.name == "五目ごはん")
        #expect(okResult.item?.quantity == 4)
        #expect(okResult.item?.janCode == "4900000000001")
        #expect(okResult.item?.locationNote == "押し入れ")
    }

    // MARK: - item.adjust_quantity

    @Test
    func itemAdjustQuantityValidatesDeltaNegativeResultAndLock() throws {
        let container = try makeInMemoryContainer()
        let context = ModelContext(container)
        let defaults = makeIsolatedDefaults()
        let (applier, _) = makeApplier(context: context, defaults: defaults)

        let t0 = Date(timeIntervalSince1970: 1_765_000_000)
        let t1 = Date(timeIntervalSince1970: 1_765_000_060)
        let item = Item(name: "乾電池", janCode: "4902222222222", quantity: 3, locationNote: "引き出し")
        item.markUpdated(at: t0)
        context.insert(item)
        try context.save()

        // delta == 0 -> INVALID_ARGUMENT
        let zeroDelta = RelayCommandEnvelope(
            commandId: "cmd-adj-0",
            issuedAt: iso8601(t1),
            origin: "ai-client",
            type: RelayCapability.itemAdjustQuantity.rawValue,
            payload: ["id": .string(item.id.uuidString), "delta": .int(0)],
            baseUpdatedAt: iso8601(t0)
        )
        let zeroRes = applier.apply(zeroDelta, family: nil, now: t1)
        #expect(zeroRes.status == .error)
        #expect(zeroRes.error?.code == .INVALID_ARGUMENT)

        // 結果が負数 -> CONFLICT
        let negativeDelta = RelayCommandEnvelope(
            commandId: "cmd-adj-neg",
            issuedAt: iso8601(t1),
            origin: "ai-client",
            type: RelayCapability.itemAdjustQuantity.rawValue,
            payload: ["id": .string(item.id.uuidString), "delta": .int(-5)],
            baseUpdatedAt: iso8601(t0)
        )
        let negRes = applier.apply(negativeDelta, family: nil, now: t1)
        #expect(negRes.status == .conflict)
        #expect(negRes.error?.code == .CONFLICT)

        // baseUpdatedAt 不一致 -> CONFLICT
        let staleDelta = RelayCommandEnvelope(
            commandId: "cmd-adj-stale",
            issuedAt: iso8601(t1),
            origin: "ai-client",
            type: RelayCapability.itemAdjustQuantity.rawValue,
            payload: ["id": .string(item.id.uuidString), "delta": .int(2)],
            baseUpdatedAt: iso8601(t0.addingTimeInterval(-300))
        )
        let staleRes = applier.apply(staleDelta, family: nil, now: t1)
        #expect(staleRes.status == .conflict)
        #expect(staleRes.error?.code == .CONFLICT)

        // 正常増減（他フィールド不変）
        let okDelta = RelayCommandEnvelope(
            commandId: "cmd-adj-ok",
            issuedAt: iso8601(t1),
            origin: "ai-client",
            type: RelayCapability.itemAdjustQuantity.rawValue,
            payload: ["id": .string(item.id.uuidString), "delta": .int(4)],
            baseUpdatedAt: iso8601(t0)
        )
        let okRes = applier.apply(okDelta, family: nil, now: t1)
        #expect(okRes.status == .applied)
        #expect(okRes.item?.quantity == 7)
        #expect(okRes.item?.name == "乾電池")
        #expect(okRes.item?.janCode == "4902222222222")
        #expect(okRes.item?.locationNote == "引き出し")
    }

    // MARK: - item.delete & TrashRetentionService

    @Test
    func itemDeleteSoftDeletesRestoresAndPurgesOnlyAfter30DaysWithMarker() throws {
        let container = try makeInMemoryContainer()
        let context = ModelContext(container)
        let defaults = makeIsolatedDefaults()
        let (applier, _) = makeApplier(context: context, defaults: defaults)

        let family = Family(name: "共有テスト家")
        family.cloudKitZoneName = "shared-zone-1"
        context.insert(family)

        let t0 = Date(timeIntervalSince1970: 1_765_000_000)
        let tDelete = Date(timeIntervalSince1970: 1_765_000_060)
        let item = Item(name: "ツナ缶", quantity: 5)
        item.family = family
        item.markUpdated(at: t0)
        context.insert(item)
        try context.save()

        let deleteEnvelope = RelayCommandEnvelope(
            commandId: "cmd-item-del-1",
            issuedAt: iso8601(tDelete),
            origin: "ai-client",
            type: RelayCapability.itemDelete.rawValue,
            payload: ["id": .string(item.id.uuidString)],
            baseUpdatedAt: iso8601(t0)
        )
        let deleteResult = applier.apply(deleteEnvelope, family: family, now: tDelete)

        #expect(deleteResult.status == .applied)
        #expect(item.deletedAt != nil)
        #expect((try context.fetch(FetchDescriptor<Item>())).count == 1)
        #expect((try context.fetch(FetchDescriptor<CloudKitDeletionMarker>())).isEmpty)

        // 復元可能
        TrashRetentionService.restore(item, now: tDelete.addingTimeInterval(60))
        #expect(item.deletedAt == nil)

        // 再度ゴミ箱へ移動し、29日後はまだ物理削除されない
        TrashRetentionService.moveToTrash(item, now: tDelete)
        try context.save()
        let day29 = Calendar.current.date(byAdding: .day, value: 29, to: tDelete)!
        let purgedAt29 = TrashRetentionService.purgeExpiredTrash(in: context, family: family, now: day29)
        #expect(purgedAt29 == 0)
        #expect((try context.fetch(FetchDescriptor<Item>())).count == 1)
        #expect((try context.fetch(FetchDescriptor<CloudKitDeletionMarker>())).isEmpty)

        // 30日経過後に物理削除され CloudKitDeletionMarker が発行される
        let day31 = Calendar.current.date(byAdding: .day, value: 31, to: tDelete)!
        let purgedAt31 = TrashRetentionService.purgeExpiredTrash(in: context, family: family, now: day31)
        #expect(purgedAt31 == 1)
        #expect((try context.fetch(FetchDescriptor<Item>())).isEmpty)

        let markers = try context.fetch(FetchDescriptor<CloudKitDeletionMarker>())
        #expect(markers.count == 1)
        #expect(markers[0].targetRecordID == item.id.uuidString)
        #expect(markers[0].entityType == .item)
    }

    // MARK: - bag.add / bag.rename / bag.delete

    @Test
    func bagCommandsAllowDuplicateNamesEnforceRenameLockAndDeleteRules() throws {
        let container = try makeInMemoryContainer()
        let context = ModelContext(container)
        let defaults = makeIsolatedDefaults()
        let (applier, _) = makeApplier(context: context, defaults: defaults)

        let t0 = Date(timeIntervalSince1970: 1_765_000_000)

        // 同名バッグの追加を許可
        let add1 = applier.apply(
            RelayCommandEnvelope(
                commandId: "cmd-bag-add-1",
                issuedAt: iso8601(t0),
                origin: "ai-client",
                type: RelayCapability.bagAdd.rawValue,
                payload: ["name": .string("非常袋")]
            ),
            family: nil,
            now: t0
        )
        let add2 = applier.apply(
            RelayCommandEnvelope(
                commandId: "cmd-bag-add-2",
                issuedAt: iso8601(t0),
                origin: "ai-client",
                type: RelayCapability.bagAdd.rawValue,
                payload: ["name": .string("非常袋")]
            ),
            family: nil,
            now: t0
        )
        #expect(add1.status == .applied)
        #expect(add2.status == .applied)
        #expect(add1.affectedId != add2.affectedId)

        let bagId = try #require(add1.affectedId)
        let bagBase = try #require(add1.bag?.updatedAt)
        let t1 = t0.addingTimeInterval(60)

        // bag.rename 楽観ロック不一致 -> CONFLICT
        let renameConflict = applier.apply(
            RelayCommandEnvelope(
                commandId: "cmd-bag-ren-conflict",
                issuedAt: iso8601(t1),
                origin: "ai-client",
                type: RelayCapability.bagRename.rawValue,
                payload: ["bagId": .string(bagId), "newName": .string("玄関用非常袋")],
                baseUpdatedAt: iso8601(t0.addingTimeInterval(-60))
            ),
            family: nil,
            now: t1
        )
        #expect(renameConflict.status == .conflict)
        #expect(renameConflict.error?.code == .CONFLICT)

        // bag.rename 正常適用
        let renameOk = applier.apply(
            RelayCommandEnvelope(
                commandId: "cmd-bag-ren-ok",
                issuedAt: iso8601(t1),
                origin: "ai-client",
                type: RelayCapability.bagRename.rawValue,
                payload: ["bagId": .string(bagId), "newName": .string("玄関用非常袋")],
                baseUpdatedAt: bagBase
            ),
            family: nil,
            now: t1
        )
        #expect(renameOk.status == .applied)
        #expect(renameOk.bag?.name == "玄関用非常袋")

        // 有効アイテムが紐付いている間は bag.delete -> CONFLICT
        let bags = try context.fetch(FetchDescriptor<Bag>())
        let targetBag = try #require(bags.first { $0.id.uuidString == bagId })
        let linkedItem = Item(name: "懐中電灯", quantity: 1)
        linkedItem.bag = targetBag
        linkedItem.markUpdated(at: t1)
        context.insert(linkedItem)
        try context.save()

        let updatedBagBase = try #require(renameOk.bag?.updatedAt)
        let t2 = t1.addingTimeInterval(60)
        let deleteWhileActive = applier.apply(
            RelayCommandEnvelope(
                commandId: "cmd-bag-del-active",
                issuedAt: iso8601(t2),
                origin: "ai-client",
                type: RelayCapability.bagDelete.rawValue,
                payload: ["bagId": .string(bagId)],
                baseUpdatedAt: updatedBagBase
            ),
            family: nil,
            now: t2
        )
        #expect(deleteWhileActive.status == .conflict)
        #expect(deleteWhileActive.error?.code == .CONFLICT)

        // アイテムがゴミ箱内のみになれば bag.delete 成功（30日ゴミ箱へ移動）
        TrashRetentionService.moveToTrash(linkedItem, now: t2)
        try context.save()

        let deleteWhenTrashedOnly = applier.apply(
            RelayCommandEnvelope(
                commandId: "cmd-bag-del-ok",
                issuedAt: iso8601(t2),
                origin: "ai-client",
                type: RelayCapability.bagDelete.rawValue,
                payload: ["bagId": .string(bagId)],
                baseUpdatedAt: updatedBagBase
            ),
            family: nil,
            now: t2
        )
        #expect(deleteWhenTrashedOnly.status == .applied)
        #expect(targetBag.deletedAt != nil)
    }

    // MARK: - category.add / category.rename / category.delete

    @Test
    func categoryCommandsSupportAddRenameAndDeleteWithActiveItemCheck() throws {
        let container = try makeInMemoryContainer()
        let context = ModelContext(container)
        let defaults = makeIsolatedDefaults()
        let (applier, _) = makeApplier(context: context, defaults: defaults)

        let t0 = Date(timeIntervalSince1970: 1_765_000_000)
        let addRes = applier.apply(
            RelayCommandEnvelope(
                commandId: "cmd-cat-add-1",
                issuedAt: iso8601(t0),
                origin: "ai-client",
                type: RelayCapability.categoryAdd.rawValue,
                payload: ["name": .string("ペット用品"), "icon": .string("pawprint.fill")]
            ),
            family: nil,
            now: t0
        )
        #expect(addRes.status == .applied)
        let catId = try #require(addRes.affectedId)
        let catBase = try #require(addRes.category?.updatedAt)

        let t1 = t0.addingTimeInterval(60)
        let renameRes = applier.apply(
            RelayCommandEnvelope(
                commandId: "cmd-cat-ren-1",
                issuedAt: iso8601(t1),
                origin: "ai-client",
                type: RelayCapability.categoryRename.rawValue,
                payload: ["categoryId": .string(catId), "newName": .string("犬猫備蓄")],
                baseUpdatedAt: catBase
            ),
            family: nil,
            now: t1
        )
        #expect(renameRes.status == .applied)
        #expect(renameRes.category?.name == "犬猫備蓄")

        let renamedBase = try #require(renameRes.category?.updatedAt)
        let catUUID = try #require(UUID(uuidString: catId))

        // 有効アイテム紐付き -> CONFLICT
        let item = Item(name: "ペットフード", quantity: 2)
        item.customCategoryId = catUUID
        context.insert(item)
        try context.save()

        let t2 = t1.addingTimeInterval(60)
        let deleteConflict = applier.apply(
            RelayCommandEnvelope(
                commandId: "cmd-cat-del-conflict",
                issuedAt: iso8601(t2),
                origin: "ai-client",
                type: RelayCapability.categoryDelete.rawValue,
                payload: ["categoryId": .string(catId)],
                baseUpdatedAt: renamedBase
            ),
            family: nil,
            now: t2
        )
        #expect(deleteConflict.status == .conflict)
        #expect(deleteConflict.error?.code == .CONFLICT)

        // 未使用（アイテムをゴミ箱移動）-> 30日ゴミ箱へ移動成功
        TrashRetentionService.moveToTrash(item, now: t2)
        try context.save()

        let deleteOk = applier.apply(
            RelayCommandEnvelope(
                commandId: "cmd-cat-del-ok",
                issuedAt: iso8601(t2),
                origin: "ai-client",
                type: RelayCapability.categoryDelete.rawValue,
                payload: ["categoryId": .string(catId)],
                baseUpdatedAt: renamedBase
            ),
            family: nil,
            now: t2
        )
        #expect(deleteOk.status == .applied)
        let categories = try context.fetch(FetchDescriptor<CustomCategory>())
        let storedCat = try #require(categories.first { $0.id == catUUID })
        #expect(storedCat.deletedAt != nil)
    }

    // MARK: - Idempotency & TTL

    @Test
    func idempotencyReplaysIdenticalPayloadAndRejectsDifferentPayload() throws {
        let container = try makeInMemoryContainer()
        let context = ModelContext(container)
        let defaults = makeIsolatedDefaults()
        let (applier, _) = makeApplier(context: context, defaults: defaults)

        let now = Date(timeIntervalSince1970: 1_765_000_000)
        let envelope1 = RelayCommandEnvelope(
            commandId: "cmd-idem-1",
            issuedAt: iso8601(now),
            origin: "ai-client",
            type: RelayCapability.bagAdd.rawValue,
            payload: ["name": .string("寝室バッグ")],
            idempotencyKey: "idem-key-shared"
        )

        let first = applier.apply(envelope1, family: nil, now: now)
        #expect(first.status == .applied)
        #expect(first.idempotentReplay == false)

        // 同一キー＋同一ペイロード再送 -> 二重適用せず idempotentReplay == true
        let replayEnvelope = RelayCommandEnvelope(
            commandId: "cmd-idem-2",
            issuedAt: iso8601(now),
            origin: "ai-client",
            type: RelayCapability.bagAdd.rawValue,
            payload: ["name": .string("寝室バッグ")],
            idempotencyKey: "idem-key-shared"
        )
        let replay = applier.apply(replayEnvelope, family: nil, now: now)
        #expect(replay.status == .applied)
        #expect(replay.idempotentReplay == true)
        #expect(replay.affectedId == first.affectedId)
        #expect((try context.fetch(FetchDescriptor<Bag>())).count == 1)

        // 同一キー＋別ペイロード -> IDEMPOTENCY_CONFLICT
        let differentPayloadEnvelope = RelayCommandEnvelope(
            commandId: "cmd-idem-3",
            issuedAt: iso8601(now),
            origin: "ai-client",
            type: RelayCapability.bagAdd.rawValue,
            payload: ["name": .string("別名バッグ")],
            idempotencyKey: "idem-key-shared"
        )
        let conflict = applier.apply(differentPayloadEnvelope, family: nil, now: now)
        #expect(conflict.status == .error)
        #expect(conflict.error?.code == .IDEMPOTENCY_CONFLICT)
        #expect((try context.fetch(FetchDescriptor<Bag>())).count == 1)
    }

    @Test
    func commandIssuedMoreThanSevenDaysAgoExpires() throws {
        let container = try makeInMemoryContainer()
        let context = ModelContext(container)
        let defaults = makeIsolatedDefaults()
        let (applier, _) = makeApplier(context: context, defaults: defaults)

        let now = Date(timeIntervalSince1970: 1_765_000_000)
        let eightDaysAgo = now.addingTimeInterval(-8 * 86_400)
        let expiredEnvelope = RelayCommandEnvelope(
            commandId: "cmd-expired-1",
            issuedAt: iso8601(eightDaysAgo),
            origin: "ai-client",
            type: RelayCapability.bagAdd.rawValue,
            payload: ["name": .string("古い要求")]
        )

        let result = applier.apply(expiredEnvelope, family: nil, now: now)
        #expect(result.status == .expired)
        #expect(result.error?.code == .EXPIRED)
        #expect((try context.fetch(FetchDescriptor<Bag>())).isEmpty)
    }

    // MARK: - Pending Queue Duplicate Conflict & Batch Biometric Approval

    @Test
    func coordinatorRejectsDuplicateTargetInQueueAndEnforcesBiometricOnBatchApprove() async throws {
        let container = try makeInMemoryContainer()
        let context = ModelContext(container)
        let defaults = makeIsolatedDefaults()

        let now = Date(timeIntervalSince1970: 1_765_000_000)
        let existingItem = Item(name: "ミネラルウォーター", quantity: 6)
        existingItem.markUpdated(at: now)
        context.insert(existingItem)
        try context.save()

        let secrets = InMemoryRelaySecretStore()
        let configStore = RelayConfigurationStore(
            userDefaults: defaults,
            secrets: secrets,
            keyPrefix: "test.cfg.coord"
        )
        let permissionStore = RelayPermissionStore(
            userDefaults: defaults,
            keyPrefix: "test.perm.coord"
        )
        let idempotencyStore = RelayIdempotencyStore(
            userDefaults: defaults,
            storageKey: "test.idem.coord"
        )
        let auditLog = RelayAuditLogStore(
            userDefaults: defaults,
            storageKey: "test.audit.coord"
        )

        let relayURL = URL(string: "https://relay.example.ts.net")!
        configStore.markPaired(relayURL: relayURL, tokenId: "tok-c", authToken: "auth-c")
        permissionStore.grantConsent()
        permissionStore.setLevel(.approvalRequired, for: .itemAdjustQuantity)
        permissionStore.setLevel(.approvalRequired, for: .bagAdd)

        let pendingFirstForItem = RelayPendingItem(
            envelope: RelayCommandEnvelope(
                commandId: "cmd-dup-1",
                issuedAt: iso8601(now),
                origin: "ai-client",
                type: RelayCapability.itemAdjustQuantity.rawValue,
                payload: ["id": .string(existingItem.id.uuidString), "delta": .int(2)],
                baseUpdatedAt: iso8601(now)
            ),
            expiresAt: iso8601(now.addingTimeInterval(3600))
        )
        let pendingDuplicateForSameItem = RelayPendingItem(
            envelope: RelayCommandEnvelope(
                commandId: "cmd-dup-2",
                issuedAt: iso8601(now),
                origin: "ai-client",
                type: RelayCapability.itemAdjustQuantity.rawValue,
                payload: ["id": .string(existingItem.id.uuidString), "delta": .int(3)],
                baseUpdatedAt: iso8601(now)
            ),
            expiresAt: iso8601(now.addingTimeInterval(3600))
        )
        let pendingBagAdd = RelayPendingItem(
            envelope: RelayCommandEnvelope(
                commandId: "cmd-bag-batch-1",
                issuedAt: iso8601(now),
                origin: "ai-client",
                type: RelayCapability.bagAdd.rawValue,
                payload: ["name": .string("車載バッグ")]
            ),
            expiresAt: iso8601(now.addingTimeInterval(3600))
        )

        let mockAPI = MockRelayAPIClientForApplierTests()
        mockAPI.pendingToReturn = [pendingFirstForItem, pendingDuplicateForSameItem, pendingBagAdd]

        let pusher = RelaySnapshotPusher(
            apiClient: mockAPI,
            permissionStore: permissionStore,
            configStore: configStore
        )

        // 1. 生体認証失敗スタブで重複検出 + バッチ承認失敗を検証
        let failingCoordinator = RelayApprovalCoordinator(
            apiClient: mockAPI,
            permissionStore: permissionStore,
            configStore: configStore,
            snapshotPusher: pusher,
            idempotencyStore: idempotencyStore,
            auditLog: auditLog,
            biometricAuth: StubBiometricAuthenticator(shouldSucceed: false)
        )

        await failingCoordinator.refreshPendingCommands(modelContext: context, family: nil, now: now)

        // 同一対象後続コマンド cmd-dup-2 が CONFLICT として即書き戻され、キューには 2 件残る
        #expect(failingCoordinator.pendingItems.map(\.id) == ["cmd-dup-1", "cmd-bag-batch-1"])
        let conflictSubmission = mockAPI.allSubmittedResults.first { $0.commandId == "cmd-dup-2" }
        #expect(conflictSubmission?.status == .conflict)
        #expect(conflictSubmission?.error?.code == .CONFLICT)

        // 生体認証失敗時は適用されずキューに残る
        let failedBatch = await failingCoordinator.approve(
            commandIds: ["cmd-dup-1", "cmd-bag-batch-1"],
            modelContext: context,
            family: nil,
            now: now
        )
        #expect(failedBatch.isEmpty)
        #expect(failingCoordinator.pendingItems.count == 2)
        #expect(existingItem.quantity == 6)

        // 2. 生体認証成功スタブでバッチ承認成功を検証
        let succeedingCoordinator = RelayApprovalCoordinator(
            apiClient: mockAPI,
            permissionStore: permissionStore,
            configStore: configStore,
            snapshotPusher: pusher,
            idempotencyStore: idempotencyStore,
            auditLog: auditLog,
            biometricAuth: StubBiometricAuthenticator(shouldSucceed: true)
        )
        mockAPI.pendingToReturn = [pendingFirstForItem, pendingBagAdd]
        await succeedingCoordinator.refreshPendingCommands(modelContext: context, family: nil, now: now)

        let approvedResults = await succeedingCoordinator.approve(
            commandIds: ["cmd-dup-1", "cmd-bag-batch-1"],
            modelContext: context,
            family: nil,
            now: now
        )
        #expect(approvedResults.count == 2)
        #expect(approvedResults.allSatisfy { $0.status == .applied })
        #expect(succeedingCoordinator.pendingItems.isEmpty)
        #expect(existingItem.quantity == 8)
        #expect((try context.fetch(FetchDescriptor<Bag>())).count == 1)
    }
}

// MARK: - Test Double

private final class MockRelayAPIClientForApplierTests: RelayAPIClientProtocol, @unchecked Sendable {
    private let lock = NSLock()
    var pendingToReturn: [RelayPendingItem] = []
    private(set) var singleSubmitted: [RelayCommandResult] = []
    private(set) var batchSubmitted: [[RelayCommandResult]] = []
    private(set) var pushCount = 0

    var allSubmittedResults: [RelayCommandResult] {
        lock.lock()
        defer { lock.unlock() }
        return singleSubmitted + batchSubmitted.flatMap { $0 }
    }

    func checkDiagnostics(baseURL: URL, authToken: String?) async throws -> RelayDiagnosticsResponse {
        RelayDiagnosticsResponse(ok: true)
    }

    func redeemPairing(
        baseURL: URL,
        token: String,
        enableConsent: Bool,
        authToken: String?
    ) async throws -> RelayPairingRedeemResponse {
        RelayPairingRedeemResponse(
            ok: true,
            app: "stockpile",
            tokenId: "tok-mock",
            relayUrl: baseURL.absoluteString,
            redeemedAt: "2026-12-11T00:00:00Z",
            consentEnabled: enableConsent
        )
    }

    func syncPermissions(
        baseURL: URL,
        authToken: String?,
        consentEnabled: Bool,
        killSwitch: Bool,
        permissions: [String: String]
    ) async throws {}

    func pushSnapshot(baseURL: URL, authToken: String?, data: Data) async throws {
        lock.withLock {
            pushCount += 1
        }
    }

    func fetchPendingCommands(baseURL: URL, authToken: String?) async throws -> [RelayPendingItem] {
        lock.withLock {
            pendingToReturn
        }
    }

    func submitCommandResult(baseURL: URL, authToken: String?, result: RelayCommandResult) async throws {
        lock.withLock {
            singleSubmitted.append(result)
        }
    }

    func submitBatchResults(baseURL: URL, authToken: String?, results: [RelayCommandResult]) async throws {
        lock.withLock {
            batchSubmitted.append(results)
        }
    }

    func deleteRelayData(baseURL: URL, authToken: String?) async throws {}
}
