import Foundation
import SwiftData

/// リレー経由で受信した署名済み書き込みコマンド（全10操作）を検証・適用するエンジン
@MainActor
final class RelayCommandApplier {
    static let approvalTTLDays = 7
    static let quantityRange = 0...999_999

    private static let maxNameLength = 200
    private static let maxJanCodeLength = 32
    private static let maxLocationNoteLength = 2000
    private static let maxIconLength = 64

    private static let itemUpdatableKeys: Set<String> = [
        "name",
        "quantity",
        "janCode",
        "expiryDate",
        "bagId",
        "locationNote",
        "category",
        "customCategoryId"
    ]

    private enum OptionalPatch<Value> {
        case unchanged
        case clear
        case set(Value)
    }

    private let modelContext: ModelContext
    private let idempotencyStore: RelayIdempotencyStore
    private let saveHandler: (@MainActor (ModelContext, Family?) -> Bool)?

    init(
        modelContext: ModelContext,
        idempotencyStore: RelayIdempotencyStore = .shared,
        saveHandler: (@MainActor (ModelContext, Family?) -> Bool)? = nil
    ) {
        self.modelContext = modelContext
        self.idempotencyStore = idempotencyStore
        self.saveHandler = saveHandler
    }

    /// コマンド封筒を検証し、SwiftData モデルへ適用して確定結果を返す。
    func apply(
        _ envelope: RelayCommandEnvelope,
        family: Family?,
        now: Date = Date()
    ) -> RelayCommandResult {
        let idempotencyKey = envelope.idempotencyKey ?? envelope.commandId
        let payloadHash = envelope.canonicalPayloadHash()

        // 1. 冪等チェック
        switch idempotencyStore.lookup(key: idempotencyKey, payloadHash: payloadHash) {
        case .replay(let cachedResult):
            return cachedResult
        case .conflict:
            return makeErrorResult(
                envelope: envelope,
                idempotencyKey: idempotencyKey,
                status: .error,
                code: .IDEMPOTENCY_CONFLICT,
                message: "同一の冪等キーで異なるペイロードが送信されました。",
                now: now
            )
        case .notFound:
            break
        }

        // 2. 7日 TTL チェック
        guard let issuedDate = Self.parseISO8601(envelope.issuedAt) else {
            let result = makeErrorResult(
                envelope: envelope,
                idempotencyKey: idempotencyKey,
                status: .error,
                code: .INVALID_ARGUMENT,
                message: "issuedAt の形式が不正です（ISO 8601 形式で指定してください）。",
                now: now
            )
            return finalize(result, key: idempotencyKey, payloadHash: payloadHash, at: now)
        }

        if now.timeIntervalSince(issuedDate) > TimeInterval(Self.approvalTTLDays) * 86_400 {
            let result = makeErrorResult(
                envelope: envelope,
                idempotencyKey: idempotencyKey,
                status: .expired,
                code: .EXPIRED,
                message: "コマンドの発行から7日を超過しているため失効しました。",
                now: now
            )
            return finalize(result, key: idempotencyKey, payloadHash: payloadHash, at: now)
        }

        // Do not let a relay command commit another operation's unsaved data.
        modelContext.processPendingChanges()
        guard !modelContext.hasChanges else {
            return makeSaveFailureResult(envelope: envelope, idempotencyKey: idempotencyKey, now: now)
        }

        // 3. 操作種別ディスパッチ（全10操作）
        let result: RelayCommandResult
        switch envelope.type {
        case RelayCapability.itemAdd.rawValue:
            result = applyItemAdd(envelope, idempotencyKey: idempotencyKey, family: family, now: now)
        case RelayCapability.itemUpdate.rawValue:
            result = applyItemUpdate(envelope, idempotencyKey: idempotencyKey, family: family, now: now)
        case RelayCapability.itemAdjustQuantity.rawValue:
            result = applyItemAdjustQuantity(envelope, idempotencyKey: idempotencyKey, family: family, now: now)
        case RelayCapability.itemDelete.rawValue:
            result = applyItemDelete(envelope, idempotencyKey: idempotencyKey, family: family, now: now)
        case RelayCapability.bagAdd.rawValue:
            result = applyBagAdd(envelope, idempotencyKey: idempotencyKey, family: family, now: now)
        case RelayCapability.bagRename.rawValue:
            result = applyBagRename(envelope, idempotencyKey: idempotencyKey, family: family, now: now)
        case RelayCapability.bagDelete.rawValue:
            result = applyBagDelete(envelope, idempotencyKey: idempotencyKey, family: family, now: now)
        case RelayCapability.categoryAdd.rawValue:
            result = applyCategoryAdd(envelope, idempotencyKey: idempotencyKey, family: family, now: now)
        case RelayCapability.categoryRename.rawValue:
            result = applyCategoryRename(envelope, idempotencyKey: idempotencyKey, family: family, now: now)
        case RelayCapability.categoryDelete.rawValue:
            result = applyCategoryDelete(envelope, idempotencyKey: idempotencyKey, family: family, now: now)
        default:
            result = makeErrorResult(
                envelope: envelope,
                idempotencyKey: idempotencyKey,
                status: .error,
                code: .UNSUPPORTED_COMMAND,
                message: "未対応のコマンド種別です: \(envelope.type)",
                now: now
            )
        }

        // 4. 確定結果を冪等ストアへ記録して返却
        return finalize(result, key: idempotencyKey, payloadHash: payloadHash, at: now)
    }

    private struct SaveRejected: Error {}

    private func commitMutation(
        family: Family?, changing: (InventoryStore.RollbackJournal) -> Void
    ) -> Bool {
        guard InventoryStore.commit(modelContext, save: { context in
            if let saveHandler {
                guard saveHandler(context, family) else { throw SaveRejected() }
            } else {
                try context.save()
            }
        }, changing: changing) else { return false }
        if saveHandler == nil {
            InventoryStore.afterLocalSave(modelContext, families: family.map { [$0] } ?? [])
        }
        return true
    }

    // MARK: - Item Operations

    private func applyItemAdd(
        _ envelope: RelayCommandEnvelope,
        idempotencyKey: String,
        family: Family?,
        now: Date
    ) -> RelayCommandResult {
        if envelope.baseUpdatedAt != nil {
            return makeErrorResult(
                envelope: envelope,
                idempotencyKey: idempotencyKey,
                status: .error,
                code: .INVALID_ARGUMENT,
                message: "item.add では baseUpdatedAt に null を指定してください。",
                now: now
            )
        }

        guard let name = parseRequiredName(from: envelope.payload["name"]) else {
            return makeErrorResult(
                envelope: envelope,
                idempotencyKey: idempotencyKey,
                status: .error,
                code: .INVALID_ARGUMENT,
                message: "name は1〜200文字の文字列で指定してください。",
                now: now
            )
        }

        guard let quantity = parseRequiredQuantity(from: envelope.payload["quantity"]) else {
            return makeErrorResult(
                envelope: envelope,
                idempotencyKey: idempotencyKey,
                status: .error,
                code: .INVALID_ARGUMENT,
                message: "quantity は 0〜999,999 の整数で指定してください。",
                now: now
            )
        }

        let janCode: String?
        switch parseOptionalString(from: envelope.payload["janCode"], maxLength: Self.maxJanCodeLength) {
        case .success(let value):
            janCode = value
        case .failure:
            return makeErrorResult(
                envelope: envelope,
                idempotencyKey: idempotencyKey,
                status: .error,
                code: .INVALID_ARGUMENT,
                message: "janCode は32文字以内の文字列で指定してください。",
                now: now
            )
        }

        let locationNote: String?
        switch parseOptionalString(from: envelope.payload["locationNote"], maxLength: Self.maxLocationNoteLength) {
        case .success(let value):
            locationNote = value
        case .failure:
            return makeErrorResult(
                envelope: envelope,
                idempotencyKey: idempotencyKey,
                status: .error,
                code: .INVALID_ARGUMENT,
                message: "locationNote は2000文字以内の文字列で指定してください。",
                now: now
            )
        }

        let expiryDate: Date?
        switch parseOptionalLocalDate(from: envelope.payload["expiryDate"]) {
        case .success(let value):
            expiryDate = value
        case .failure:
            return makeErrorResult(
                envelope: envelope,
                idempotencyKey: idempotencyKey,
                status: .error,
                code: .INVALID_ARGUMENT,
                message: "expiryDate は yyyy-MM-dd 形式で指定してください。",
                now: now
            )
        }

        let categoryRaw: String?
        switch parseOptionalItemCategory(from: envelope.payload["category"]) {
        case .success(let value):
            categoryRaw = value?.rawValue
        case .failure:
            return makeErrorResult(
                envelope: envelope,
                idempotencyKey: idempotencyKey,
                status: .error,
                code: .INVALID_ARGUMENT,
                message: "category の値が不正です。",
                now: now
            )
        }

        let bagId: UUID?
        switch parseOptionalUUID(from: envelope.payload["bagId"]) {
        case .success(let value):
            bagId = value
        case .failure:
            return makeErrorResult(
                envelope: envelope,
                idempotencyKey: idempotencyKey,
                status: .error,
                code: .INVALID_ARGUMENT,
                message: "bagId は有効な UUID で指定してください。",
                now: now
            )
        }

        let customCategoryId: UUID?
        switch parseOptionalUUID(from: envelope.payload["customCategoryId"]) {
        case .success(let value):
            customCategoryId = value
        case .failure:
            return makeErrorResult(
                envelope: envelope,
                idempotencyKey: idempotencyKey,
                status: .error,
                code: .INVALID_ARGUMENT,
                message: "customCategoryId は有効な UUID で指定してください。",
                now: now
            )
        }

        var resolvedBag: Bag? = nil
        if let bagId {
            guard let foundBag = findActiveBag(id: bagId, family: family) else {
                return makeErrorResult(
                    envelope: envelope,
                    idempotencyKey: idempotencyKey,
                    status: .error,
                    code: .NOT_FOUND,
                    message: "指定されたバッグが見つかりません。",
                    now: now
                )
            }
            resolvedBag = foundBag
        }

        if let customCategoryId {
            guard findActiveCustomCategory(id: customCategoryId, family: family) != nil else {
                return makeErrorResult(
                    envelope: envelope,
                    idempotencyKey: idempotencyKey,
                    status: .error,
                    code: .NOT_FOUND,
                    message: "指定されたカスタムカテゴリが見つかりません。",
                    now: now
                )
            }
        }

        let item = Item(
            name: name,
            janCode: janCode,
            quantity: quantity,
            expiryDate: expiryDate,
            locationNote: locationNote,
            category: categoryRaw,
            customCategoryId: customCategoryId
        )
        guard commitMutation(family: family, changing: { journal in
            journal.rememberLinks(family)
            journal.rememberLinks(resolvedBag)
            item.family = family
            item.bag = resolvedBag
            item.createdAt = now
            item.markUpdated(at: now)
            modelContext.insert(item)
        }) else {
            return makeSaveFailureResult(envelope: envelope, idempotencyKey: idempotencyKey, now: now)
        }

        return RelayCommandResult(
            commandId: envelope.commandId,
            idempotencyKey: idempotencyKey,
            type: envelope.type,
            status: .applied,
            processedAt: Self.formatISO8601UTC(now),
            idempotentReplay: false,
            affectedId: item.id.uuidString,
            item: Self.makeItemSnapshot(item)
        )
    }

    private func applyItemUpdate(
        _ envelope: RelayCommandEnvelope,
        idempotencyKey: String,
        family: Family?,
        now: Date
    ) -> RelayCommandResult {
        guard let baseDate = parseRequiredBaseUpdatedAt(envelope.baseUpdatedAt) else {
            return makeErrorResult(
                envelope: envelope,
                idempotencyKey: idempotencyKey,
                status: .error,
                code: .INVALID_ARGUMENT,
                message: "item.update では有効な ISO 8601 形式の baseUpdatedAt が必須です。",
                now: now
            )
        }

        guard let itemId = parseRequiredUUID(from: envelope.payload["id"]) else {
            return makeErrorResult(
                envelope: envelope,
                idempotencyKey: idempotencyKey,
                status: .error,
                code: .INVALID_ARGUMENT,
                message: "id は有効な UUID で指定してください。",
                now: now
            )
        }

        let hasAnyUpdatableField = Self.itemUpdatableKeys.contains { envelope.payload[$0] != nil }
        guard hasAnyUpdatableField else {
            return makeErrorResult(
                envelope: envelope,
                idempotencyKey: idempotencyKey,
                status: .error,
                code: .INVALID_ARGUMENT,
                message: "更新対象フィールドを1つ以上指定してください。",
                now: now
            )
        }

        let namePatch: String?
        if let rawName = envelope.payload["name"] {
            guard let parsed = parseRequiredName(from: rawName) else {
                return makeErrorResult(
                    envelope: envelope,
                    idempotencyKey: idempotencyKey,
                    status: .error,
                    code: .INVALID_ARGUMENT,
                    message: "name は1〜200文字の文字列で指定してください。",
                    now: now
                )
            }
            namePatch = parsed
        } else {
            namePatch = nil
        }

        let quantityPatch: Int?
        if let rawQuantity = envelope.payload["quantity"] {
            guard let parsed = parseRequiredQuantity(from: rawQuantity) else {
                return makeErrorResult(
                    envelope: envelope,
                    idempotencyKey: idempotencyKey,
                    status: .error,
                    code: .INVALID_ARGUMENT,
                    message: "quantity は 0〜999,999 の整数で指定してください。",
                    now: now
                )
            }
            quantityPatch = parsed
        } else {
            quantityPatch = nil
        }

        let janCodePatch: OptionalPatch<String>
        switch parseOptionalStringPatch(from: envelope.payload["janCode"], maxLength: Self.maxJanCodeLength) {
        case .success(let patch):
            janCodePatch = patch
        case .failure:
            return makeErrorResult(
                envelope: envelope,
                idempotencyKey: idempotencyKey,
                status: .error,
                code: .INVALID_ARGUMENT,
                message: "janCode は32文字以内の文字列または null で指定してください。",
                now: now
            )
        }

        let locationNotePatch: OptionalPatch<String>
        switch parseOptionalStringPatch(from: envelope.payload["locationNote"], maxLength: Self.maxLocationNoteLength) {
        case .success(let patch):
            locationNotePatch = patch
        case .failure:
            return makeErrorResult(
                envelope: envelope,
                idempotencyKey: idempotencyKey,
                status: .error,
                code: .INVALID_ARGUMENT,
                message: "locationNote は2000文字以内の文字列または null で指定してください。",
                now: now
            )
        }

        let expiryDatePatch: OptionalPatch<Date>
        switch parseOptionalLocalDatePatch(from: envelope.payload["expiryDate"]) {
        case .success(let patch):
            expiryDatePatch = patch
        case .failure:
            return makeErrorResult(
                envelope: envelope,
                idempotencyKey: idempotencyKey,
                status: .error,
                code: .INVALID_ARGUMENT,
                message: "expiryDate は yyyy-MM-dd 形式または null で指定してください。",
                now: now
            )
        }

        let categoryPatch: OptionalPatch<ItemCategory>
        switch parseOptionalItemCategoryPatch(from: envelope.payload["category"]) {
        case .success(let patch):
            categoryPatch = patch
        case .failure:
            return makeErrorResult(
                envelope: envelope,
                idempotencyKey: idempotencyKey,
                status: .error,
                code: .INVALID_ARGUMENT,
                message: "category の値が不正です。",
                now: now
            )
        }

        let bagIdPatch: OptionalPatch<UUID>
        switch parseOptionalUUIDPatch(from: envelope.payload["bagId"]) {
        case .success(let patch):
            bagIdPatch = patch
        case .failure:
            return makeErrorResult(
                envelope: envelope,
                idempotencyKey: idempotencyKey,
                status: .error,
                code: .INVALID_ARGUMENT,
                message: "bagId は有効な UUID または null で指定してください。",
                now: now
            )
        }

        let customCategoryIdPatch: OptionalPatch<UUID>
        switch parseOptionalUUIDPatch(from: envelope.payload["customCategoryId"]) {
        case .success(let patch):
            customCategoryIdPatch = patch
        case .failure:
            return makeErrorResult(
                envelope: envelope,
                idempotencyKey: idempotencyKey,
                status: .error,
                code: .INVALID_ARGUMENT,
                message: "customCategoryId は有効な UUID または null で指定してください。",
                now: now
            )
        }

        guard let item = findActiveItem(id: itemId, family: family) else {
            return makeErrorResult(
                envelope: envelope,
                idempotencyKey: idempotencyKey,
                status: .error,
                code: .NOT_FOUND,
                message: "指定されたアイテムが見つかりません。",
                now: now
            )
        }

        guard Self.timestampsMatchAtSecondPrecision(baseDate, item.syncTimestamp) else {
            return makeErrorResult(
                envelope: envelope,
                idempotencyKey: idempotencyKey,
                status: .conflict,
                code: .CONFLICT,
                message: "対象アイテムは別の操作で更新されています（baseUpdatedAt 不一致）。",
                now: now
            )
        }

        var resolvedBagToSet: Bag? = nil
        if case .set(let targetBagId) = bagIdPatch {
            guard let foundBag = findActiveBag(id: targetBagId, family: family) else {
                return makeErrorResult(
                    envelope: envelope,
                    idempotencyKey: idempotencyKey,
                    status: .error,
                    code: .NOT_FOUND,
                    message: "指定されたバッグが見つかりません。",
                    now: now
                )
            }
            resolvedBagToSet = foundBag
        }

        if case .set(let targetCategoryId) = customCategoryIdPatch {
            guard findActiveCustomCategory(id: targetCategoryId, family: family) != nil else {
                return makeErrorResult(
                    envelope: envelope,
                    idempotencyKey: idempotencyKey,
                    status: .error,
                    code: .NOT_FOUND,
                    message: "指定されたカスタムカテゴリが見つかりません。",
                    now: now
                )
            }
        }

        guard commitMutation(family: family, changing: { journal in
            journal.remember(item)
            journal.rememberLinks(item.bag)
            journal.rememberLinks(resolvedBagToSet)
            if let namePatch {
                item.name = namePatch
            }
            if let quantityPatch {
                item.quantity = quantityPatch
            }
            switch janCodePatch {
            case .unchanged: break
            case .clear: item.janCode = nil
            case .set(let value): item.janCode = value
            }
            switch locationNotePatch {
            case .unchanged: break
            case .clear: item.locationNote = nil
            case .set(let value): item.locationNote = value
            }
            switch expiryDatePatch {
            case .unchanged: break
            case .clear:
                item.expiryDate = nil
                item.notified30 = false
                item.notified7 = false
                item.notified1 = false
            case .set(let value):
                item.expiryDate = value
                item.notified30 = false
                item.notified7 = false
                item.notified1 = false
            }
            switch categoryPatch {
            case .unchanged: break
            case .clear: item.category = nil
            case .set(let value): item.category = value.rawValue
            }
            switch bagIdPatch {
            case .unchanged: break
            case .clear: item.bag = nil
            case .set: item.bag = resolvedBagToSet
            }
            switch customCategoryIdPatch {
            case .unchanged: break
            case .clear: item.customCategoryId = nil
            case .set(let value): item.customCategoryId = value
            }

            item.markUpdated(at: now)
        }) else {
            return makeSaveFailureResult(envelope: envelope, idempotencyKey: idempotencyKey, now: now)
        }

        return RelayCommandResult(
            commandId: envelope.commandId,
            idempotencyKey: idempotencyKey,
            type: envelope.type,
            status: .applied,
            processedAt: Self.formatISO8601UTC(now),
            idempotentReplay: false,
            affectedId: item.id.uuidString,
            item: Self.makeItemSnapshot(item)
        )
    }

    private func applyItemAdjustQuantity(
        _ envelope: RelayCommandEnvelope,
        idempotencyKey: String,
        family: Family?,
        now: Date
    ) -> RelayCommandResult {
        guard let baseDate = parseRequiredBaseUpdatedAt(envelope.baseUpdatedAt) else {
            return makeErrorResult(
                envelope: envelope,
                idempotencyKey: idempotencyKey,
                status: .error,
                code: .INVALID_ARGUMENT,
                message: "item.adjust_quantity では有効な ISO 8601 形式の baseUpdatedAt が必須です。",
                now: now
            )
        }

        guard let itemId = parseRequiredUUID(from: envelope.payload["id"]) else {
            return makeErrorResult(
                envelope: envelope,
                idempotencyKey: idempotencyKey,
                status: .error,
                code: .INVALID_ARGUMENT,
                message: "id は有効な UUID で指定してください。",
                now: now
            )
        }

        guard case .int(let delta) = envelope.payload["delta"], delta != 0 else {
            return makeErrorResult(
                envelope: envelope,
                idempotencyKey: idempotencyKey,
                status: .error,
                code: .INVALID_ARGUMENT,
                message: "delta は 0 以外の整数で指定してください。",
                now: now
            )
        }

        guard let item = findActiveItem(id: itemId, family: family) else {
            return makeErrorResult(
                envelope: envelope,
                idempotencyKey: idempotencyKey,
                status: .error,
                code: .NOT_FOUND,
                message: "指定されたアイテムが見つかりません。",
                now: now
            )
        }

        guard Self.timestampsMatchAtSecondPrecision(baseDate, item.syncTimestamp) else {
            return makeErrorResult(
                envelope: envelope,
                idempotencyKey: idempotencyKey,
                status: .conflict,
                code: .CONFLICT,
                message: "対象アイテムは別の操作で更新されています（baseUpdatedAt 不一致）。",
                now: now
            )
        }

        let (newQuantity, overflow) = item.quantity.addingReportingOverflow(delta)
        guard !overflow, Self.quantityRange.contains(newQuantity) else {
            return makeErrorResult(
                envelope: envelope,
                idempotencyKey: idempotencyKey,
                status: .conflict,
                code: .CONFLICT,
                message: "増減後の数量が許容範囲（0〜999,999）を超えています。",
                now: now
            )
        }

        guard commitMutation(family: family, changing: { journal in
            journal.remember(item)
            item.quantity = newQuantity
            item.markUpdated(at: now)
        }) else {
            return makeSaveFailureResult(envelope: envelope, idempotencyKey: idempotencyKey, now: now)
        }

        return RelayCommandResult(
            commandId: envelope.commandId,
            idempotencyKey: idempotencyKey,
            type: envelope.type,
            status: .applied,
            processedAt: Self.formatISO8601UTC(now),
            idempotentReplay: false,
            affectedId: item.id.uuidString,
            item: Self.makeItemSnapshot(item)
        )
    }

    private func applyItemDelete(
        _ envelope: RelayCommandEnvelope,
        idempotencyKey: String,
        family: Family?,
        now: Date
    ) -> RelayCommandResult {
        guard let baseDate = parseRequiredBaseUpdatedAt(envelope.baseUpdatedAt) else {
            return makeErrorResult(
                envelope: envelope,
                idempotencyKey: idempotencyKey,
                status: .error,
                code: .INVALID_ARGUMENT,
                message: "item.delete では有効な ISO 8601 形式の baseUpdatedAt が必須です。",
                now: now
            )
        }

        guard let itemId = parseRequiredUUID(from: envelope.payload["id"]) else {
            return makeErrorResult(
                envelope: envelope,
                idempotencyKey: idempotencyKey,
                status: .error,
                code: .INVALID_ARGUMENT,
                message: "id は有効な UUID で指定してください。",
                now: now
            )
        }

        guard let item = findActiveItem(id: itemId, family: family) else {
            return makeErrorResult(
                envelope: envelope,
                idempotencyKey: idempotencyKey,
                status: .error,
                code: .NOT_FOUND,
                message: "指定されたアイテムが見つかりません。",
                now: now
            )
        }

        guard Self.timestampsMatchAtSecondPrecision(baseDate, item.syncTimestamp) else {
            return makeErrorResult(
                envelope: envelope,
                idempotencyKey: idempotencyKey,
                status: .conflict,
                code: .CONFLICT,
                message: "対象アイテムは別の操作で更新されています（baseUpdatedAt 不一致）。",
                now: now
            )
        }

        guard commitMutation(family: family, changing: { journal in
            journal.remember(item)
            TrashRetentionService.moveToTrash(item, now: now)
        }) else {
            return makeSaveFailureResult(envelope: envelope, idempotencyKey: idempotencyKey, now: now)
        }

        return RelayCommandResult(
            commandId: envelope.commandId,
            idempotencyKey: idempotencyKey,
            type: envelope.type,
            status: .applied,
            processedAt: Self.formatISO8601UTC(now),
            idempotentReplay: false,
            affectedId: item.id.uuidString,
            item: Self.makeItemSnapshot(item)
        )
    }

    // MARK: - Bag Operations

    private func applyBagAdd(
        _ envelope: RelayCommandEnvelope,
        idempotencyKey: String,
        family: Family?,
        now: Date
    ) -> RelayCommandResult {
        if envelope.baseUpdatedAt != nil {
            return makeErrorResult(
                envelope: envelope,
                idempotencyKey: idempotencyKey,
                status: .error,
                code: .INVALID_ARGUMENT,
                message: "bag.add では baseUpdatedAt に null を指定してください。",
                now: now
            )
        }

        guard let name = parseRequiredName(from: envelope.payload["name"]) else {
            return makeErrorResult(
                envelope: envelope,
                idempotencyKey: idempotencyKey,
                status: .error,
                code: .INVALID_ARGUMENT,
                message: "name は1〜200文字の文字列で指定してください。",
                now: now
            )
        }

        let bag = Bag(name: name)
        guard commitMutation(family: family, changing: { journal in
            journal.rememberLinks(family)
            bag.family = family
            bag.createdAt = now
            bag.markUpdated(at: now)
            modelContext.insert(bag)
        }) else {
            return makeSaveFailureResult(envelope: envelope, idempotencyKey: idempotencyKey, now: now)
        }

        return RelayCommandResult(
            commandId: envelope.commandId,
            idempotencyKey: idempotencyKey,
            type: envelope.type,
            status: .applied,
            processedAt: Self.formatISO8601UTC(now),
            idempotentReplay: false,
            affectedId: bag.id.uuidString,
            bag: Self.makeBagSnapshot(bag)
        )
    }

    private func applyBagRename(
        _ envelope: RelayCommandEnvelope,
        idempotencyKey: String,
        family: Family?,
        now: Date
    ) -> RelayCommandResult {
        guard let baseDate = parseRequiredBaseUpdatedAt(envelope.baseUpdatedAt) else {
            return makeErrorResult(
                envelope: envelope,
                idempotencyKey: idempotencyKey,
                status: .error,
                code: .INVALID_ARGUMENT,
                message: "bag.rename では有効な ISO 8601 形式の baseUpdatedAt が必須です。",
                now: now
            )
        }

        guard let bagId = parseRequiredUUID(from: envelope.payload["bagId"] ?? envelope.payload["id"]) else {
            return makeErrorResult(
                envelope: envelope,
                idempotencyKey: idempotencyKey,
                status: .error,
                code: .INVALID_ARGUMENT,
                message: "bagId は有効な UUID で指定してください。",
                now: now
            )
        }

        guard let newName = parseRequiredName(from: envelope.payload["newName"]) else {
            return makeErrorResult(
                envelope: envelope,
                idempotencyKey: idempotencyKey,
                status: .error,
                code: .INVALID_ARGUMENT,
                message: "newName は1〜200文字の文字列で指定してください。",
                now: now
            )
        }

        guard let bag = findActiveBag(id: bagId, family: family) else {
            return makeErrorResult(
                envelope: envelope,
                idempotencyKey: idempotencyKey,
                status: .error,
                code: .NOT_FOUND,
                message: "指定されたバッグが見つかりません。",
                now: now
            )
        }

        guard Self.timestampsMatchAtSecondPrecision(baseDate, bag.syncTimestamp) else {
            return makeErrorResult(
                envelope: envelope,
                idempotencyKey: idempotencyKey,
                status: .conflict,
                code: .CONFLICT,
                message: "対象バッグは別の操作で更新されています（baseUpdatedAt 不一致）。",
                now: now
            )
        }

        guard commitMutation(family: family, changing: { journal in
            journal.remember(bag)
            bag.name = newName
            bag.markUpdated(at: now)
        }) else {
            return makeSaveFailureResult(envelope: envelope, idempotencyKey: idempotencyKey, now: now)
        }

        return RelayCommandResult(
            commandId: envelope.commandId,
            idempotencyKey: idempotencyKey,
            type: envelope.type,
            status: .applied,
            processedAt: Self.formatISO8601UTC(now),
            idempotentReplay: false,
            affectedId: bag.id.uuidString,
            bag: Self.makeBagSnapshot(bag)
        )
    }

    private func applyBagDelete(
        _ envelope: RelayCommandEnvelope,
        idempotencyKey: String,
        family: Family?,
        now: Date
    ) -> RelayCommandResult {
        guard let baseDate = parseRequiredBaseUpdatedAt(envelope.baseUpdatedAt) else {
            return makeErrorResult(
                envelope: envelope,
                idempotencyKey: idempotencyKey,
                status: .error,
                code: .INVALID_ARGUMENT,
                message: "bag.delete では有効な ISO 8601 形式の baseUpdatedAt が必須です。",
                now: now
            )
        }

        guard let bagId = parseRequiredUUID(from: envelope.payload["bagId"] ?? envelope.payload["id"]) else {
            return makeErrorResult(
                envelope: envelope,
                idempotencyKey: idempotencyKey,
                status: .error,
                code: .INVALID_ARGUMENT,
                message: "bagId は有効な UUID で指定してください。",
                now: now
            )
        }

        guard let bag = findActiveBag(id: bagId, family: family) else {
            return makeErrorResult(
                envelope: envelope,
                idempotencyKey: idempotencyKey,
                status: .error,
                code: .NOT_FOUND,
                message: "指定されたバッグが見つかりません。",
                now: now
            )
        }

        guard Self.timestampsMatchAtSecondPrecision(baseDate, bag.syncTimestamp) else {
            return makeErrorResult(
                envelope: envelope,
                idempotencyKey: idempotencyKey,
                status: .conflict,
                code: .CONFLICT,
                message: "対象バッグは別の操作で更新されています（baseUpdatedAt 不一致）。",
                now: now
            )
        }

        let hasActiveItemsInRelationship = !bag.activeItems.isEmpty
        let hasActiveItemsInStore = fetchScopedActiveItems(family: family).contains { $0.bag?.id == bag.id }
        if hasActiveItemsInRelationship || hasActiveItemsInStore {
            return makeErrorResult(
                envelope: envelope,
                idempotencyKey: idempotencyKey,
                status: .conflict,
                code: .CONFLICT,
                message: "有効なアイテムが紐付いているバッグは削除できません。",
                now: now
            )
        }

        guard commitMutation(family: family, changing: { journal in
            journal.remember(bag)
            TrashRetentionService.moveToTrash(bag, now: now)
        }) else {
            return makeSaveFailureResult(envelope: envelope, idempotencyKey: idempotencyKey, now: now)
        }

        return RelayCommandResult(
            commandId: envelope.commandId,
            idempotencyKey: idempotencyKey,
            type: envelope.type,
            status: .applied,
            processedAt: Self.formatISO8601UTC(now),
            idempotentReplay: false,
            affectedId: bag.id.uuidString,
            bag: Self.makeBagSnapshot(bag)
        )
    }

    // MARK: - Category Operations

    private func applyCategoryAdd(
        _ envelope: RelayCommandEnvelope,
        idempotencyKey: String,
        family: Family?,
        now: Date
    ) -> RelayCommandResult {
        if envelope.baseUpdatedAt != nil {
            return makeErrorResult(
                envelope: envelope,
                idempotencyKey: idempotencyKey,
                status: .error,
                code: .INVALID_ARGUMENT,
                message: "category.add では baseUpdatedAt に null を指定してください。",
                now: now
            )
        }

        guard let name = parseRequiredName(from: envelope.payload["name"]) else {
            return makeErrorResult(
                envelope: envelope,
                idempotencyKey: idempotencyKey,
                status: .error,
                code: .INVALID_ARGUMENT,
                message: "name は1〜200文字の文字列で指定してください。",
                now: now
            )
        }

        let icon: String?
        switch parseOptionalString(from: envelope.payload["icon"], maxLength: Self.maxIconLength) {
        case .success(let value):
            icon = value
        case .failure:
            return makeErrorResult(
                envelope: envelope,
                idempotencyKey: idempotencyKey,
                status: .error,
                code: .INVALID_ARGUMENT,
                message: "icon は64文字以内の文字列で指定してください。",
                now: now
            )
        }

        if hasCategoryNameConflict(name, excludingCategoryId: nil, family: family) {
            return makeErrorResult(
                envelope: envelope,
                idempotencyKey: idempotencyKey,
                status: .conflict,
                code: .CONFLICT,
                message: "同名のカテゴリがすでに存在します。",
                now: now
            )
        }

        let category = CustomCategory(name: name, icon: icon, family: family)
        guard commitMutation(family: family, changing: { _ in
            category.createdAt = now
            category.markUpdated(at: now)
            modelContext.insert(category)
        }) else {
            return makeSaveFailureResult(envelope: envelope, idempotencyKey: idempotencyKey, now: now)
        }

        return RelayCommandResult(
            commandId: envelope.commandId,
            idempotencyKey: idempotencyKey,
            type: envelope.type,
            status: .applied,
            processedAt: Self.formatISO8601UTC(now),
            idempotentReplay: false,
            affectedId: category.id.uuidString,
            category: Self.makeCategorySnapshot(category)
        )
    }

    private func applyCategoryRename(
        _ envelope: RelayCommandEnvelope,
        idempotencyKey: String,
        family: Family?,
        now: Date
    ) -> RelayCommandResult {
        guard let baseDate = parseRequiredBaseUpdatedAt(envelope.baseUpdatedAt) else {
            return makeErrorResult(
                envelope: envelope,
                idempotencyKey: idempotencyKey,
                status: .error,
                code: .INVALID_ARGUMENT,
                message: "category.rename では有効な ISO 8601 形式の baseUpdatedAt が必須です。",
                now: now
            )
        }

        guard let categoryId = parseRequiredUUID(from: envelope.payload["categoryId"] ?? envelope.payload["id"]) else {
            return makeErrorResult(
                envelope: envelope,
                idempotencyKey: idempotencyKey,
                status: .error,
                code: .INVALID_ARGUMENT,
                message: "categoryId は有効な UUID で指定してください。",
                now: now
            )
        }

        guard let newName = parseRequiredName(from: envelope.payload["newName"]) else {
            return makeErrorResult(
                envelope: envelope,
                idempotencyKey: idempotencyKey,
                status: .error,
                code: .INVALID_ARGUMENT,
                message: "newName は1〜200文字の文字列で指定してください。",
                now: now
            )
        }

        guard let category = findActiveCustomCategory(id: categoryId, family: family) else {
            return makeErrorResult(
                envelope: envelope,
                idempotencyKey: idempotencyKey,
                status: .error,
                code: .NOT_FOUND,
                message: "指定されたカスタムカテゴリが見つかりません。",
                now: now
            )
        }

        guard Self.timestampsMatchAtSecondPrecision(baseDate, category.syncTimestamp) else {
            return makeErrorResult(
                envelope: envelope,
                idempotencyKey: idempotencyKey,
                status: .conflict,
                code: .CONFLICT,
                message: "対象カテゴリは別の操作で更新されています（baseUpdatedAt 不一致）。",
                now: now
            )
        }

        if hasCategoryNameConflict(newName, excludingCategoryId: category.id, family: family) {
            return makeErrorResult(
                envelope: envelope,
                idempotencyKey: idempotencyKey,
                status: .conflict,
                code: .CONFLICT,
                message: "同名のカテゴリがすでに存在します。",
                now: now
            )
        }

        guard commitMutation(family: family, changing: { journal in
            journal.remember(category)
            category.name = newName
            category.markUpdated(at: now)
        }) else {
            return makeSaveFailureResult(envelope: envelope, idempotencyKey: idempotencyKey, now: now)
        }

        return RelayCommandResult(
            commandId: envelope.commandId,
            idempotencyKey: idempotencyKey,
            type: envelope.type,
            status: .applied,
            processedAt: Self.formatISO8601UTC(now),
            idempotentReplay: false,
            affectedId: category.id.uuidString,
            category: Self.makeCategorySnapshot(category)
        )
    }

    private func applyCategoryDelete(
        _ envelope: RelayCommandEnvelope,
        idempotencyKey: String,
        family: Family?,
        now: Date
    ) -> RelayCommandResult {
        guard let baseDate = parseRequiredBaseUpdatedAt(envelope.baseUpdatedAt) else {
            return makeErrorResult(
                envelope: envelope,
                idempotencyKey: idempotencyKey,
                status: .error,
                code: .INVALID_ARGUMENT,
                message: "category.delete では有効な ISO 8601 形式の baseUpdatedAt が必須です。",
                now: now
            )
        }

        guard let categoryId = parseRequiredUUID(from: envelope.payload["categoryId"] ?? envelope.payload["id"]) else {
            return makeErrorResult(
                envelope: envelope,
                idempotencyKey: idempotencyKey,
                status: .error,
                code: .INVALID_ARGUMENT,
                message: "categoryId は有効な UUID で指定してください。",
                now: now
            )
        }

        guard let category = findActiveCustomCategory(id: categoryId, family: family) else {
            return makeErrorResult(
                envelope: envelope,
                idempotencyKey: idempotencyKey,
                status: .error,
                code: .NOT_FOUND,
                message: "指定されたカスタムカテゴリが見つかりません。",
                now: now
            )
        }

        guard Self.timestampsMatchAtSecondPrecision(baseDate, category.syncTimestamp) else {
            return makeErrorResult(
                envelope: envelope,
                idempotencyKey: idempotencyKey,
                status: .conflict,
                code: .CONFLICT,
                message: "対象カテゴリは別の操作で更新されています（baseUpdatedAt 不一致）。",
                now: now
            )
        }

        let hasLinkedActiveItems = fetchScopedActiveItems(family: family).contains {
            $0.customCategoryId == category.id
        }
        if hasLinkedActiveItems {
            return makeErrorResult(
                envelope: envelope,
                idempotencyKey: idempotencyKey,
                status: .conflict,
                code: .CONFLICT,
                message: "有効なアイテムが紐付いているカスタムカテゴリは削除できません。",
                now: now
            )
        }

        guard commitMutation(family: family, changing: { journal in
            journal.remember(category)
            TrashRetentionService.moveToTrash(category, now: now)
        }) else {
            return makeSaveFailureResult(envelope: envelope, idempotencyKey: idempotencyKey, now: now)
        }

        return RelayCommandResult(
            commandId: envelope.commandId,
            idempotencyKey: idempotencyKey,
            type: envelope.type,
            status: .applied,
            processedAt: Self.formatISO8601UTC(now),
            idempotentReplay: false,
            affectedId: category.id.uuidString,
            category: Self.makeCategorySnapshot(category)
        )
    }

    // MARK: - SwiftData Queries

    private func fetchScopedActiveItems(family: Family?) -> [Item] {
        let allItems = (try? modelContext.fetch(FetchDescriptor<Item>())) ?? []
        return InventoryStore.scopedItems(allItems, family: family, includeDeleted: false)
    }

    private func fetchScopedActiveBags(family: Family?) -> [Bag] {
        let allBags = (try? modelContext.fetch(FetchDescriptor<Bag>())) ?? []
        return InventoryStore.scopedBags(allBags, family: family, includeDeleted: false)
    }

    private func fetchScopedActiveCustomCategories(family: Family?) -> [CustomCategory] {
        let allCategories = (try? modelContext.fetch(FetchDescriptor<CustomCategory>())) ?? []
        return InventoryStore.scopedCustomCategories(allCategories, family: family, includeDeleted: false)
    }

    private func findActiveItem(id: UUID, family: Family?) -> Item? {
        fetchScopedActiveItems(family: family).first { $0.id == id }
    }

    private func findActiveBag(id: UUID, family: Family?) -> Bag? {
        fetchScopedActiveBags(family: family).first { $0.id == id }
    }

    private func findActiveCustomCategory(id: UUID, family: Family?) -> CustomCategory? {
        fetchScopedActiveCustomCategories(family: family).first { $0.id == id }
    }

    private func hasCategoryNameConflict(
        _ candidateName: String,
        excludingCategoryId: UUID?,
        family: Family?
    ) -> Bool {
        let trimmedCandidate = candidateName.trimmingCharacters(in: .whitespacesAndNewlines)

        for builtIn in ItemCategory.allCases {
            let builtInDisplay = builtIn.displayName.trimmingCharacters(in: .whitespacesAndNewlines)
            if builtInDisplay.localizedCaseInsensitiveCompare(trimmedCandidate) == .orderedSame {
                return true
            }
        }

        for existing in fetchScopedActiveCustomCategories(family: family) {
            if let excludingCategoryId, existing.id == excludingCategoryId {
                continue
            }
            let existingName = existing.name.trimmingCharacters(in: .whitespacesAndNewlines)
            if existingName.localizedCaseInsensitiveCompare(trimmedCandidate) == .orderedSame {
                return true
            }
        }

        return false
    }

    // MARK: - Validation & Parsing

    private enum ValidationError: Error {
        case invalid
    }

    private func parseRequiredBaseUpdatedAt(_ value: String?) -> Date? {
        guard let value else { return nil }
        return Self.parseISO8601(value)
    }

    private func parseRequiredName(from value: RelayJSONValue?) -> String? {
        guard case .string(let raw) = value else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= Self.maxNameLength else { return nil }
        return trimmed
    }

    private func parseRequiredQuantity(from value: RelayJSONValue?) -> Int? {
        guard case .int(let quantity) = value, Self.quantityRange.contains(quantity) else {
            return nil
        }
        return quantity
    }

    private func parseRequiredUUID(from value: RelayJSONValue?) -> UUID? {
        guard case .string(let raw) = value else { return nil }
        return UUID(uuidString: raw.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    private func parseOptionalString(
        from value: RelayJSONValue?,
        maxLength: Int
    ) -> Result<String?, ValidationError> {
        guard let value else { return .success(nil) }
        switch value {
        case .null:
            return .success(nil)
        case .string(let raw):
            guard raw.count <= maxLength else { return .failure(.invalid) }
            return .success(raw)
        default:
            return .failure(.invalid)
        }
    }

    private func parseOptionalStringPatch(
        from value: RelayJSONValue?,
        maxLength: Int
    ) -> Result<OptionalPatch<String>, ValidationError> {
        guard let value else { return .success(.unchanged) }
        switch value {
        case .null:
            return .success(.clear)
        case .string(let raw):
            guard raw.count <= maxLength else { return .failure(.invalid) }
            return .success(.set(raw))
        default:
            return .failure(.invalid)
        }
    }

    private func parseOptionalUUID(from value: RelayJSONValue?) -> Result<UUID?, ValidationError> {
        guard let value else { return .success(nil) }
        switch value {
        case .null:
            return .success(nil)
        case .string(let raw):
            guard let uuid = UUID(uuidString: raw.trimmingCharacters(in: .whitespacesAndNewlines)) else {
                return .failure(.invalid)
            }
            return .success(uuid)
        default:
            return .failure(.invalid)
        }
    }

    private func parseOptionalUUIDPatch(from value: RelayJSONValue?) -> Result<OptionalPatch<UUID>, ValidationError> {
        guard let value else { return .success(.unchanged) }
        switch value {
        case .null:
            return .success(.clear)
        case .string(let raw):
            guard let uuid = UUID(uuidString: raw.trimmingCharacters(in: .whitespacesAndNewlines)) else {
                return .failure(.invalid)
            }
            return .success(.set(uuid))
        default:
            return .failure(.invalid)
        }
    }

    private func parseOptionalItemCategory(from value: RelayJSONValue?) -> Result<ItemCategory?, ValidationError> {
        guard let value else { return .success(nil) }
        switch value {
        case .null:
            return .success(nil)
        case .string(let raw):
            guard let category = ItemCategory(rawValue: raw) else {
                return .failure(.invalid)
            }
            return .success(category)
        default:
            return .failure(.invalid)
        }
    }

    private func parseOptionalItemCategoryPatch(
        from value: RelayJSONValue?
    ) -> Result<OptionalPatch<ItemCategory>, ValidationError> {
        guard let value else { return .success(.unchanged) }
        switch value {
        case .null:
            return .success(.clear)
        case .string(let raw):
            guard let category = ItemCategory(rawValue: raw) else {
                return .failure(.invalid)
            }
            return .success(.set(category))
        default:
            return .failure(.invalid)
        }
    }

    private func parseOptionalLocalDate(from value: RelayJSONValue?) -> Result<Date?, ValidationError> {
        guard let value else { return .success(nil) }
        switch value {
        case .null:
            return .success(nil)
        case .string(let raw):
            guard let date = Self.parseLocalDate(raw) else {
                return .failure(.invalid)
            }
            return .success(date)
        default:
            return .failure(.invalid)
        }
    }

    private func parseOptionalLocalDatePatch(
        from value: RelayJSONValue?
    ) -> Result<OptionalPatch<Date>, ValidationError> {
        guard let value else { return .success(.unchanged) }
        switch value {
        case .null:
            return .success(.clear)
        case .string(let raw):
            guard let date = Self.parseLocalDate(raw) else {
                return .failure(.invalid)
            }
            return .success(.set(date))
        default:
            return .failure(.invalid)
        }
    }

    // MARK: - Date & Snapshot Helpers

    private static func parseISO8601(_ string: String) -> Date? {
        let withFractional = ISO8601DateFormatter()
        withFractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = withFractional.date(from: string) {
            return date
        }
        let standard = ISO8601DateFormatter()
        standard.formatOptions = [.withInternetDateTime]
        return standard.date(from: string)
    }

    private static func formatISO8601UTC(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        return formatter.string(from: date)
    }

    private static func timestampsMatchAtSecondPrecision(_ lhs: Date, _ rhs: Date) -> Bool {
        Int64(floor(lhs.timeIntervalSince1970)) == Int64(floor(rhs.timeIntervalSince1970))
    }

    /// `yyyy-MM-dd` 文字列を端末ローカル TZ の日付として厳密解釈し、時刻部分を破棄して正規化する（契約 S追加2）
    private static func parseLocalDate(_ string: String, calendar: Calendar = .current) -> Date? {
        let parts = string.split(separator: "-", omittingEmptySubsequences: false)
        guard parts.count == 3,
              parts[0].count == 4,
              parts[1].count == 2,
              parts[2].count == 2,
              parts.allSatisfy({ $0.allSatisfy(\.isASCII) && $0.allSatisfy(\.isNumber) }),
              let year = Int(parts[0]),
              let month = Int(parts[1]),
              let day = Int(parts[2])
        else {
            return nil
        }

        var localCalendar = calendar
        localCalendar.timeZone = TimeZone.current

        var components = DateComponents()
        components.calendar = localCalendar
        components.timeZone = TimeZone.current
        components.year = year
        components.month = month
        components.day = day
        components.hour = 0
        components.minute = 0
        components.second = 0

        guard let date = localCalendar.date(from: components) else {
            return nil
        }
        let verified = localCalendar.dateComponents([.year, .month, .day], from: date)
        guard verified.year == year, verified.month == month, verified.day == day else {
            return nil
        }
        return localCalendar.startOfDay(for: date)
    }

    private static func formatLocalDate(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar.current
        formatter.timeZone = TimeZone.current
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter.string(from: date)
    }

    private static func makeItemSnapshot(_ item: Item) -> RelayEntitySnapshot {
        RelayEntitySnapshot(
            id: item.id.uuidString,
            entityType: "item",
            name: item.name,
            quantity: item.quantity,
            category: item.category,
            customCategoryId: item.customCategoryId?.uuidString,
            expiryDate: item.expiryDate.map { formatLocalDate($0) },
            bagId: item.bag?.id.uuidString,
            locationNote: item.locationNote,
            janCode: item.janCode,
            updatedAt: formatISO8601UTC(item.syncTimestamp),
            deletedAt: item.deletedAt.map { formatISO8601UTC($0) }
        )
    }

    private static func makeBagSnapshot(_ bag: Bag) -> RelayEntitySnapshot {
        RelayEntitySnapshot(
            id: bag.id.uuidString,
            entityType: "bag",
            name: bag.name,
            updatedAt: formatISO8601UTC(bag.syncTimestamp),
            deletedAt: bag.deletedAt.map { formatISO8601UTC($0) }
        )
    }

    private static func makeCategorySnapshot(_ category: CustomCategory) -> RelayEntitySnapshot {
        RelayEntitySnapshot(
            id: category.id.uuidString,
            entityType: "category",
            name: category.name,
            icon: category.icon,
            updatedAt: formatISO8601UTC(category.syncTimestamp),
            deletedAt: category.deletedAt.map { formatISO8601UTC($0) }
        )
    }

    // MARK: - Result Builders

    private func makeErrorResult(
        envelope: RelayCommandEnvelope,
        idempotencyKey: String,
        status: RelayCommandStatus,
        code: RelayErrorCode,
        message: String,
        retryable: Bool? = nil,
        now: Date
    ) -> RelayCommandResult {
        RelayCommandResult(
            commandId: envelope.commandId,
            idempotencyKey: idempotencyKey,
            type: envelope.type,
            status: status,
            processedAt: Self.formatISO8601UTC(now),
            idempotentReplay: false,
            error: RelayErrorObject(
                code: code,
                message: message,
                retryable: retryable
            )
        )
    }

    private func makeSaveFailureResult(
        envelope: RelayCommandEnvelope,
        idempotencyKey: String,
        now: Date
    ) -> RelayCommandResult {
        makeErrorResult(
            envelope: envelope,
            idempotencyKey: idempotencyKey,
            status: .error,
            code: .INTERNAL_ERROR,
            message: "変更の保存に失敗しました。",
            retryable: true,
            now: now
        )
    }

    private func finalize(
        _ result: RelayCommandResult,
        key: String,
        payloadHash: String,
        at date: Date
    ) -> RelayCommandResult {
        if result.error?.retryable != true {
            idempotencyStore.record(key: key, payloadHash: payloadHash, result: result, at: date)
        }
        return result
    }
}
