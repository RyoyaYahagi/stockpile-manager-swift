import Foundation

/// 承認画面で表示する1フィールド分の変更差分
struct RelayFieldDiff: Identifiable, Equatable, Sendable {
    let id: String
    let fieldLabel: String
    let beforeValue: String?
    let afterValue: String?
    let isDestructive: Bool

    init(
        id: String,
        fieldLabel: String,
        beforeValue: String? = nil,
        afterValue: String? = nil,
        isDestructive: Bool = false
    ) {
        self.id = id
        self.fieldLabel = fieldLabel
        self.beforeValue = beforeValue
        self.afterValue = afterValue
        self.isDestructive = isDestructive
    }
}

/// 承認画面で表示する1コマンド分の差分サマリー
struct RelayCommandDiffSummary: Identifiable, Equatable, Sendable {
    let commandId: String
    let commandType: String
    let title: String
    let targetName: String
    let isDestructive: Bool
    let fields: [RelayFieldDiff]
    let warningMessage: String?

    var id: String { commandId }

    init(
        commandId: String,
        commandType: String,
        title: String,
        targetName: String,
        isDestructive: Bool = false,
        fields: [RelayFieldDiff] = [],
        warningMessage: String? = nil
    ) {
        self.commandId = commandId
        self.commandType = commandType
        self.title = title
        self.targetName = targetName
        self.isDestructive = isDestructive
        self.fields = fields
        self.warningMessage = warningMessage
    }
}

/// 全10書き込みコマンドについて、現在の SwiftData モデル値とペイロードの実差分を構築するビルダー
enum RelayDiffBuilder {
    private static let trashRetentionNotice = "30日間ゴミ箱へ移動（アプリ内から復元可能）"

    @MainActor
    static func buildDiff(
        for envelope: RelayCommandEnvelope,
        items: [Item],
        bags: [Bag],
        categories: [CustomCategory]
    ) -> RelayCommandDiffSummary {
        guard let capability = envelope.capability else {
            return RelayCommandDiffSummary(
                commandId: envelope.commandId,
                commandType: envelope.type,
                title: envelope.type,
                targetName: "不明な対象",
                isDestructive: false,
                fields: [],
                warningMessage: "未対応のコマンド種別です（\(envelope.type)）。"
            )
        }

        switch capability {
        case .itemAdd:
            return buildItemAddDiff(envelope: envelope, bags: bags, categories: categories)
        case .itemUpdate:
            return buildItemUpdateDiff(envelope: envelope, items: items, bags: bags, categories: categories)
        case .itemAdjustQuantity:
            return buildItemAdjustQuantityDiff(envelope: envelope, items: items)
        case .itemDelete:
            return buildItemDeleteDiff(envelope: envelope, items: items)
        case .bagAdd:
            return buildBagAddDiff(envelope: envelope)
        case .bagRename:
            return buildBagRenameDiff(envelope: envelope, bags: bags)
        case .bagDelete:
            return buildBagDeleteDiff(envelope: envelope, bags: bags)
        case .categoryAdd:
            return buildCategoryAddDiff(envelope: envelope)
        case .categoryRename:
            return buildCategoryRenameDiff(envelope: envelope, categories: categories)
        case .categoryDelete:
            return buildCategoryDeleteDiff(envelope: envelope, items: items, categories: categories)
        case .readStatus, .readItems, .readExpiring, .readRestock, .readGet:
            return RelayCommandDiffSummary(
                commandId: envelope.commandId,
                commandType: envelope.type,
                title: capability.displayName,
                targetName: capability.displayName,
                isDestructive: false,
                fields: [],
                warningMessage: "読み取りコマンドのため変更差分はありません。"
            )
        }
    }

    // MARK: - Item Commands

    @MainActor
    private static func buildItemAddDiff(
        envelope: RelayCommandEnvelope,
        bags: [Bag],
        categories: [CustomCategory]
    ) -> RelayCommandDiffSummary {
        let payload = envelope.payload
        let name = payload["name"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "名称未設定"
        var fields: [RelayFieldDiff] = [
            RelayFieldDiff(id: "name", fieldLabel: "品名", beforeValue: nil, afterValue: name)
        ]

        let quantity = payload["quantity"]?.intValue ?? 1
        fields.append(
            RelayFieldDiff(id: "quantity", fieldLabel: "数量", beforeValue: nil, afterValue: "\(quantity)個")
        )

        if let rawCategory = payload["category"]?.stringValue, !rawCategory.isEmpty {
            fields.append(
                RelayFieldDiff(
                    id: "category",
                    fieldLabel: "ジャンル",
                    beforeValue: nil,
                    afterValue: formatCategory(rawCategory)
                )
            )
        }

        if let customCategoryId = payload["customCategoryId"]?.stringValue, !customCategoryId.isEmpty {
            fields.append(
                RelayFieldDiff(
                    id: "customCategoryId",
                    fieldLabel: "カスタムカテゴリ",
                    beforeValue: nil,
                    afterValue: resolveCategoryName(idString: customCategoryId, categories: categories)
                )
            )
        }

        if let expiry = payload["expiryDate"]?.stringValue, !expiry.isEmpty {
            fields.append(
                RelayFieldDiff(
                    id: "expiryDate",
                    fieldLabel: "消費・賞味期限",
                    beforeValue: nil,
                    afterValue: formatDateString(expiry)
                )
            )
        }

        if let bagId = payload["bagId"]?.stringValue, !bagId.isEmpty {
            fields.append(
                RelayFieldDiff(
                    id: "bagId",
                    fieldLabel: "収納バッグ",
                    beforeValue: nil,
                    afterValue: resolveBagName(idString: bagId, bags: bags)
                )
            )
        }

        if let note = payload["locationNote"]?.stringValue, !note.isEmpty {
            fields.append(
                RelayFieldDiff(id: "locationNote", fieldLabel: "保管場所メモ", beforeValue: nil, afterValue: note)
            )
        }

        if let jan = payload["janCode"]?.stringValue, !jan.isEmpty {
            fields.append(
                RelayFieldDiff(id: "janCode", fieldLabel: "JANコード", beforeValue: nil, afterValue: jan)
            )
        }

        return RelayCommandDiffSummary(
            commandId: envelope.commandId,
            commandType: envelope.type,
            title: RelayCapability.itemAdd.displayName,
            targetName: name,
            isDestructive: false,
            fields: fields,
            warningMessage: nil
        )
    }

    @MainActor
    private static func buildItemUpdateDiff(
        envelope: RelayCommandEnvelope,
        items: [Item],
        bags: [Bag],
        categories: [CustomCategory]
    ) -> RelayCommandDiffSummary {
        let payload = envelope.payload
        let targetIdString = payload["itemId"]?.stringValue ?? payload["id"]?.stringValue
        let existing = findItem(idString: targetIdString, in: items)
        let targetName = existing?.name ?? payload["name"]?.stringValue ?? targetIdString ?? "不明なアイテム"

        var fields: [RelayFieldDiff] = []

        if let value = payload["name"] {
            let before = existing?.name
            let after = value.stringValue ?? "未設定"
            if before != after {
                fields.append(RelayFieldDiff(id: "name", fieldLabel: "品名", beforeValue: before, afterValue: after))
            }
        }

        if let value = payload["quantity"] {
            let before = existing.map { "\($0.quantity)個" }
            let after = value.intValue.map { "\($0)個" } ?? "未設定"
            if before != after {
                fields.append(RelayFieldDiff(id: "quantity", fieldLabel: "数量", beforeValue: before, afterValue: after))
            }
        }

        if let value = payload["category"] {
            let before = existing.map { formatCategory($0.category ?? $0.resolvedCategory.rawValue) }
            let after = value.isNull ? "未設定" : formatCategory(value.stringValue ?? "")
            if before != after {
                fields.append(RelayFieldDiff(id: "category", fieldLabel: "ジャンル", beforeValue: before, afterValue: after))
            }
        }

        if let value = payload["customCategoryId"] {
            let before = existing?.customCategoryId.map {
                resolveCategoryName(idString: $0.uuidString, categories: categories)
            } ?? "未設定"
            let after = value.isNull
                ? "未設定"
                : resolveCategoryName(idString: value.stringValue ?? "", categories: categories)
            if before != after {
                fields.append(
                    RelayFieldDiff(
                        id: "customCategoryId",
                        fieldLabel: "カスタムカテゴリ",
                        beforeValue: before,
                        afterValue: after
                    )
                )
            }
        }

        if let value = payload["expiryDate"] {
            let before = existing?.expiryDate.map(formatDate) ?? "期限なし"
            let after: String
            if value.isNull || (value.stringValue?.isEmpty ?? true) {
                after = "期限なし"
            } else {
                after = formatDateString(value.stringValue ?? "")
            }
            if before != after {
                fields.append(
                    RelayFieldDiff(id: "expiryDate", fieldLabel: "消費・賞味期限", beforeValue: before, afterValue: after)
                )
            }
        }

        if let value = payload["bagId"] {
            let before = existing?.bag?.name ?? "未設定"
            let after = value.isNull
                ? "未設定"
                : resolveBagName(idString: value.stringValue ?? "", bags: bags)
            if before != after {
                fields.append(RelayFieldDiff(id: "bagId", fieldLabel: "収納バッグ", beforeValue: before, afterValue: after))
            }
        }

        if let value = payload["locationNote"] {
            let before = nonEmptyOrUnset(existing?.locationNote)
            let after = value.isNull ? "未設定" : nonEmptyOrUnset(value.stringValue)
            if before != after {
                fields.append(
                    RelayFieldDiff(id: "locationNote", fieldLabel: "保管場所メモ", beforeValue: before, afterValue: after)
                )
            }
        }

        if let value = payload["janCode"] {
            let before = nonEmptyOrUnset(existing?.janCode)
            let after = value.isNull ? "未設定" : nonEmptyOrUnset(value.stringValue)
            if before != after {
                fields.append(
                    RelayFieldDiff(id: "janCode", fieldLabel: "JANコード", beforeValue: before, afterValue: after)
                )
            }
        }

        var warning: String?
        if existing == nil {
            warning = "対象のアイテムが見つかりません（既に削除されている可能性があります）。"
        } else if fields.isEmpty {
            warning = "現在の内容からの変更差分はありません。"
        }

        return RelayCommandDiffSummary(
            commandId: envelope.commandId,
            commandType: envelope.type,
            title: RelayCapability.itemUpdate.displayName,
            targetName: targetName,
            isDestructive: false,
            fields: fields,
            warningMessage: warning
        )
    }

    @MainActor
    private static func buildItemAdjustQuantityDiff(
        envelope: RelayCommandEnvelope,
        items: [Item]
    ) -> RelayCommandDiffSummary {
        let payload = envelope.payload
        let targetIdString = payload["itemId"]?.stringValue ?? payload["id"]?.stringValue
        let existing = findItem(idString: targetIdString, in: items)
        let targetName = existing?.name ?? targetIdString ?? "不明なアイテム"

        var fields: [RelayFieldDiff] = []
        if let delta = payload["delta"]?.intValue {
            let signedDelta = delta >= 0 ? "+\(delta)" : "\(delta)"
            if let existing {
                let afterQuantity = max(0, existing.quantity + delta)
                fields.append(
                    RelayFieldDiff(
                        id: "quantity",
                        fieldLabel: "数量",
                        beforeValue: "\(existing.quantity)個",
                        afterValue: "\(afterQuantity)個（\(signedDelta)）"
                    )
                )
            } else {
                fields.append(
                    RelayFieldDiff(
                        id: "quantity",
                        fieldLabel: "数量増減",
                        beforeValue: "不明",
                        afterValue: "\(signedDelta)個"
                    )
                )
            }
        } else if let absoluteQuantity = payload["quantity"]?.intValue {
            let clamped = max(0, absoluteQuantity)
            fields.append(
                RelayFieldDiff(
                    id: "quantity",
                    fieldLabel: "数量",
                    beforeValue: existing.map { "\($0.quantity)個" } ?? "不明",
                    afterValue: "\(clamped)個"
                )
            )
        }

        let warning = existing == nil
            ? "対象のアイテムが見つかりません（既に削除されている可能性があります）。"
            : nil

        return RelayCommandDiffSummary(
            commandId: envelope.commandId,
            commandType: envelope.type,
            title: RelayCapability.itemAdjustQuantity.displayName,
            targetName: targetName,
            isDestructive: false,
            fields: fields,
            warningMessage: warning
        )
    }

    @MainActor
    private static func buildItemDeleteDiff(
        envelope: RelayCommandEnvelope,
        items: [Item]
    ) -> RelayCommandDiffSummary {
        let payload = envelope.payload
        let targetIdString = payload["itemId"]?.stringValue ?? payload["id"]?.stringValue
        let existing = findItem(idString: targetIdString, in: items)
        let targetName = existing?.name ?? targetIdString ?? "不明なアイテム"

        let beforeStatus: String
        if let existing {
            beforeStatus = "保管中（数量: \(existing.quantity)個）"
        } else {
            beforeStatus = "対象不明"
        }

        let fields = [
            RelayFieldDiff(
                id: "status",
                fieldLabel: "操作内容",
                beforeValue: beforeStatus,
                afterValue: trashRetentionNotice,
                isDestructive: true
            )
        ]

        let warning: String
        if existing == nil {
            warning = "対象のアイテムが見つかりません。\(trashRetentionNotice)。"
        } else {
            warning = "このアイテムは\(trashRetentionNotice)されます。"
        }

        return RelayCommandDiffSummary(
            commandId: envelope.commandId,
            commandType: envelope.type,
            title: RelayCapability.itemDelete.displayName,
            targetName: targetName,
            isDestructive: true,
            fields: fields,
            warningMessage: warning
        )
    }

    // MARK: - Bag Commands

    private static func buildBagAddDiff(envelope: RelayCommandEnvelope) -> RelayCommandDiffSummary {
        let name = envelope.payload["name"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "名称未設定"
        let fields = [
            RelayFieldDiff(id: "name", fieldLabel: "バッグ名", beforeValue: nil, afterValue: name)
        ]
        return RelayCommandDiffSummary(
            commandId: envelope.commandId,
            commandType: envelope.type,
            title: RelayCapability.bagAdd.displayName,
            targetName: name,
            isDestructive: false,
            fields: fields,
            warningMessage: nil
        )
    }

    @MainActor
    private static func buildBagRenameDiff(
        envelope: RelayCommandEnvelope,
        bags: [Bag]
    ) -> RelayCommandDiffSummary {
        let payload = envelope.payload
        let targetIdString = payload["bagId"]?.stringValue ?? payload["id"]?.stringValue
        let existing = findBag(idString: targetIdString, in: bags)
        let newName = (payload["name"]?.stringValue ?? payload["newName"]?.stringValue)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? "名称未設定"
        let targetName = existing?.name ?? targetIdString ?? newName

        let fields = [
            RelayFieldDiff(
                id: "name",
                fieldLabel: "バッグ名",
                beforeValue: existing?.name ?? "不明",
                afterValue: newName
            )
        ]

        let warning = existing == nil
            ? "対象のバッグが見つかりません（既に削除されている可能性があります）。"
            : nil

        return RelayCommandDiffSummary(
            commandId: envelope.commandId,
            commandType: envelope.type,
            title: RelayCapability.bagRename.displayName,
            targetName: targetName,
            isDestructive: false,
            fields: fields,
            warningMessage: warning
        )
    }

    @MainActor
    private static func buildBagDeleteDiff(
        envelope: RelayCommandEnvelope,
        bags: [Bag]
    ) -> RelayCommandDiffSummary {
        let payload = envelope.payload
        let targetIdString = payload["bagId"]?.stringValue ?? payload["id"]?.stringValue
        let existing = findBag(idString: targetIdString, in: bags)
        let targetName = existing?.name ?? targetIdString ?? "不明なバッグ"

        let activeCount = existing?.activeItems.count ?? 0
        let beforeStatus: String
        if existing != nil {
            beforeStatus = "使用中（登録アイテム: \(activeCount)件）"
        } else {
            beforeStatus = "対象不明"
        }

        let fields = [
            RelayFieldDiff(
                id: "status",
                fieldLabel: "操作内容",
                beforeValue: beforeStatus,
                afterValue: trashRetentionNotice,
                isDestructive: true
            )
        ]

        let warning: String
        if existing == nil {
            warning = "対象のバッグが見つかりません。\(trashRetentionNotice)。"
        } else if activeCount > 0 {
            warning = "このバッグには \(activeCount) 件のアイテムが残っています。空でないバッグは削除が拒否される場合があります（\(trashRetentionNotice)）。"
        } else {
            warning = "このバッグは\(trashRetentionNotice)されます。"
        }

        return RelayCommandDiffSummary(
            commandId: envelope.commandId,
            commandType: envelope.type,
            title: RelayCapability.bagDelete.displayName,
            targetName: targetName,
            isDestructive: true,
            fields: fields,
            warningMessage: warning
        )
    }

    // MARK: - Category Commands

    private static func buildCategoryAddDiff(envelope: RelayCommandEnvelope) -> RelayCommandDiffSummary {
        let payload = envelope.payload
        let name = payload["name"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "名称未設定"
        var fields = [
            RelayFieldDiff(id: "name", fieldLabel: "カテゴリ名", beforeValue: nil, afterValue: name)
        ]
        if let icon = payload["icon"]?.stringValue, !icon.isEmpty {
            fields.append(RelayFieldDiff(id: "icon", fieldLabel: "アイコン", beforeValue: nil, afterValue: icon))
        }
        return RelayCommandDiffSummary(
            commandId: envelope.commandId,
            commandType: envelope.type,
            title: RelayCapability.categoryAdd.displayName,
            targetName: name,
            isDestructive: false,
            fields: fields,
            warningMessage: nil
        )
    }

    @MainActor
    private static func buildCategoryRenameDiff(
        envelope: RelayCommandEnvelope,
        categories: [CustomCategory]
    ) -> RelayCommandDiffSummary {
        let payload = envelope.payload
        let targetIdString = payload["categoryId"]?.stringValue ?? payload["id"]?.stringValue
        let existing = findCategory(idString: targetIdString, in: categories)
        let newName = (payload["name"]?.stringValue ?? payload["newName"]?.stringValue)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? "名称未設定"
        let targetName = existing?.name ?? targetIdString ?? newName

        var fields = [
            RelayFieldDiff(
                id: "name",
                fieldLabel: "カテゴリ名",
                beforeValue: existing?.name ?? "不明",
                afterValue: newName
            )
        ]

        if let iconValue = payload["icon"] {
            let beforeIcon = nonEmptyOrUnset(existing?.icon)
            let afterIcon = iconValue.isNull ? "未設定" : nonEmptyOrUnset(iconValue.stringValue)
            if beforeIcon != afterIcon {
                fields.append(
                    RelayFieldDiff(id: "icon", fieldLabel: "アイコン", beforeValue: beforeIcon, afterValue: afterIcon)
                )
            }
        }

        let warning = existing == nil
            ? "対象のカスタムカテゴリが見つかりません（既に削除されている可能性があります）。"
            : nil

        return RelayCommandDiffSummary(
            commandId: envelope.commandId,
            commandType: envelope.type,
            title: RelayCapability.categoryRename.displayName,
            targetName: targetName,
            isDestructive: false,
            fields: fields,
            warningMessage: warning
        )
    }

    @MainActor
    private static func buildCategoryDeleteDiff(
        envelope: RelayCommandEnvelope,
        items: [Item],
        categories: [CustomCategory]
    ) -> RelayCommandDiffSummary {
        let payload = envelope.payload
        let targetIdString = payload["categoryId"]?.stringValue ?? payload["id"]?.stringValue
        let existing = findCategory(idString: targetIdString, in: categories)
        let targetName = existing?.name ?? targetIdString ?? "不明なカテゴリ"

        let referencedCount: Int
        if let existing {
            referencedCount = items.filter { $0.isActive && $0.customCategoryId == existing.id }.count
        } else {
            referencedCount = 0
        }

        let beforeStatus: String
        if existing != nil {
            beforeStatus = referencedCount > 0 ? "使用中（\(referencedCount)件のアイテムが参照）" : "未使用"
        } else {
            beforeStatus = "対象不明"
        }

        let fields = [
            RelayFieldDiff(
                id: "status",
                fieldLabel: "操作内容",
                beforeValue: beforeStatus,
                afterValue: trashRetentionNotice,
                isDestructive: true
            )
        ]

        let warning: String
        if existing == nil {
            warning = "対象のカスタムカテゴリが見つかりません。\(trashRetentionNotice)。"
        } else if referencedCount > 0 {
            warning = "このカテゴリは \(referencedCount) 件のアイテムで使用中のため削除が拒否される場合があります（\(trashRetentionNotice)）。"
        } else {
            warning = "このカスタムカテゴリは\(trashRetentionNotice)されます。"
        }

        return RelayCommandDiffSummary(
            commandId: envelope.commandId,
            commandType: envelope.type,
            title: RelayCapability.categoryDelete.displayName,
            targetName: targetName,
            isDestructive: true,
            fields: fields,
            warningMessage: warning
        )
    }

    // MARK: - Lookup & Formatting Helpers

    @MainActor
    private static func findItem(idString: String?, in items: [Item]) -> Item? {
        guard let idString, let uuid = UUID(uuidString: idString) else { return nil }
        return items.first { $0.id == uuid && $0.isActive }
            ?? items.first { $0.id == uuid }
    }

    @MainActor
    private static func findBag(idString: String?, in bags: [Bag]) -> Bag? {
        guard let idString, let uuid = UUID(uuidString: idString) else { return nil }
        return bags.first { $0.id == uuid && $0.isActive }
            ?? bags.first { $0.id == uuid }
    }

    @MainActor
    private static func findCategory(idString: String?, in categories: [CustomCategory]) -> CustomCategory? {
        guard let idString, let uuid = UUID(uuidString: idString) else { return nil }
        return categories.first { $0.id == uuid && $0.isActive }
            ?? categories.first { $0.id == uuid }
    }

    @MainActor
    private static func resolveBagName(idString: String, bags: [Bag]) -> String {
        guard !idString.isEmpty else { return "未設定" }
        if let bag = findBag(idString: idString, in: bags) {
            return bag.name
        }
        return idString
    }

    @MainActor
    private static func resolveCategoryName(idString: String, categories: [CustomCategory]) -> String {
        guard !idString.isEmpty else { return "未設定" }
        if let category = findCategory(idString: idString, in: categories) {
            return category.name
        }
        return idString
    }

    private static func formatCategory(_ rawValue: String) -> String {
        if let builtIn = ItemCategory(rawValue: rawValue) {
            return builtIn.displayName
        }
        return rawValue.isEmpty ? "未設定" : rawValue
    }

    private static func nonEmptyOrUnset(_ value: String?) -> String {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return "未設定"
        }
        return trimmed
    }

    private static func formatDate(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.locale = Locale(identifier: "ja_JP")
        formatter.dateFormat = "yyyy/MM/dd"
        return formatter.string(from: date)
    }

    private static func formatDateString(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "期限なし" }

        let isoWithFractional = ISO8601DateFormatter()
        isoWithFractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = isoWithFractional.date(from: trimmed) {
            return formatDate(date)
        }

        let isoStandard = ISO8601DateFormatter()
        isoStandard.formatOptions = [.withInternetDateTime]
        if let date = isoStandard.date(from: trimmed) {
            return formatDate(date)
        }

        let dateOnly = DateFormatter()
        dateOnly.calendar = Calendar(identifier: .gregorian)
        dateOnly.locale = Locale(identifier: "en_US_POSIX")
        dateOnly.dateFormat = "yyyy-MM-dd"
        if let date = dateOnly.date(from: trimmed) {
            return formatDate(date)
        }

        return trimmed
    }
}
