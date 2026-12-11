import Foundation

/// リレー連携における各能力の3段階権限レベル（契約 §3.3 英語固定値）
enum RelayPermissionLevel: String, Codable, CaseIterable, Identifiable, Sendable {
    case denied = "denied"
    case approvalRequired = "approval_required"
    case allowed = "allowed"

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .denied:
            return "不可"
        case .approvalRequired:
            return "承認制"
        case .allowed:
            return "許可"
        }
    }
}

/// 能力の読み取り／書き込み種別
enum RelayCapabilityKind: String, Codable, Sendable {
    case read
    case write
}

/// Stockpile 能力カタログ全15種（契約 §3.3 W-02 #15）
enum RelayCapability: String, Codable, CaseIterable, Identifiable, Sendable {
    // 読み取り 5種
    case readStatus = "read.status"
    case readItems = "read.items"
    case readExpiring = "read.expiring"
    case readRestock = "read.restock"
    case readGet = "read.get"

    // 書き込み 10種
    case itemAdd = "item.add"
    case itemUpdate = "item.update"
    case itemAdjustQuantity = "item.adjust_quantity"
    case itemDelete = "item.delete"
    case bagAdd = "bag.add"
    case bagRename = "bag.rename"
    case bagDelete = "bag.delete"
    case categoryAdd = "category.add"
    case categoryRename = "category.rename"
    case categoryDelete = "category.delete"

    var id: String { rawValue }

    var kind: RelayCapabilityKind {
        switch self {
        case .readStatus, .readItems, .readExpiring, .readRestock, .readGet:
            return .read
        case .itemAdd, .itemUpdate, .itemAdjustQuantity, .itemDelete,
             .bagAdd, .bagRename, .bagDelete,
             .categoryAdd, .categoryRename, .categoryDelete:
            return .write
        }
    }

    /// 削除系3種のみ true（D1 上限・destructiveHint 対象）
    var isDestructive: Bool {
        switch self {
        case .itemDelete, .bagDelete, .categoryDelete:
            return true
        default:
            return false
        }
    }

    /// 設定可能な最大権限レベル（削除系は D1 上限により approvalRequired まで）
    var maxAllowedLevel: RelayPermissionLevel {
        isDestructive ? .approvalRequired : .allowed
    }

    /// UI で選択可能な権限レベル一覧
    var selectableLevels: [RelayPermissionLevel] {
        switch kind {
        case .read:
            return [.denied, .allowed]
        case .write:
            if isDestructive {
                return [.denied, .approvalRequired]
            }
            return [.denied, .approvalRequired, .allowed]
        }
    }

    /// 全15種の初期値は denied（契約 C-9）
    var defaultLevel: RelayPermissionLevel { .denied }

    var displayName: String {
        switch self {
        case .readStatus:
            return "備蓄サマリー参照"
        case .readItems:
            return "アイテム一覧参照"
        case .readExpiring:
            return "期限間近アイテム参照"
        case .readRestock:
            return "補充候補参照"
        case .readGet:
            return "アイテム詳細参照"
        case .itemAdd:
            return "アイテム追加"
        case .itemUpdate:
            return "アイテム編集"
        case .itemAdjustQuantity:
            return "数量の増減"
        case .itemDelete:
            return "アイテム削除"
        case .bagAdd:
            return "バッグ追加"
        case .bagRename:
            return "バッグ名変更"
        case .bagDelete:
            return "バッグ削除"
        case .categoryAdd:
            return "カテゴリ追加"
        case .categoryRename:
            return "カテゴリ名変更"
        case .categoryDelete:
            return "カテゴリ削除"
        }
    }

    var summary: String {
        switch self {
        case .readStatus:
            return "総アイテム数や期限切れ件数などのサマリーを読み取ります。"
        case .readItems:
            return "登録されている備蓄アイテムの一覧を読み取ります。"
        case .readExpiring:
            return "期限切れ・期限間近の備蓄アイテム一覧を読み取ります。"
        case .readRestock:
            return "在庫少や期限間近の補充候補アイテムを読み取ります。"
        case .readGet:
            return "指定したアイテムの詳細情報を読み取ります。"
        case .itemAdd:
            return "新しい備蓄アイテムを追加します。"
        case .itemUpdate:
            return "既存アイテムの名称・数量・期限・メモなどを編集します。"
        case .itemAdjustQuantity:
            return "既存アイテムの数量のみを増減します（他項目は変更しません）。"
        case .itemDelete:
            return "アイテムを30日間復元可能なゴミ箱へ移動します（承認制上限）。"
        case .bagAdd:
            return "新しい保管バッグを作成します。"
        case .bagRename:
            return "既存の保管バッグの名称を変更します。"
        case .bagDelete:
            return "空の保管バッグをゴミ箱へ移動します（承認制上限）。"
        case .categoryAdd:
            return "新しいカスタムカテゴリを作成します。"
        case .categoryRename:
            return "既存のカスタムカテゴリの名称を変更します。"
        case .categoryDelete:
            return "未使用のカスタムカテゴリをゴミ箱へ移動します（承認制上限）。"
        }
    }

    /// 契約上の制約（読み取りは承認制不可、削除系は許可不可）に従って権限レベルを強制クランプする
    func clamped(_ level: RelayPermissionLevel) -> RelayPermissionLevel {
        switch kind {
        case .read:
            if level == .approvalRequired {
                return .denied
            }
            return level
        case .write:
            if isDestructive && level == .allowed {
                return .approvalRequired
            }
            return level
        }
    }

    static var readCapabilities: [RelayCapability] {
        allCases.filter { $0.kind == .read }
    }

    static var writeCapabilities: [RelayCapability] {
        allCases.filter { $0.kind == .write }
    }
}
