import Foundation
import SwiftData

/// ユーザー定義カスタムジャンルモデル
@Model
final class CustomCategory {
    var id: UUID = UUID()
    var name: String = ""
    var icon: String? = nil
    var createdAt: Date = Date()
    var updatedAt: Date = Date.distantPast
    var deletedAt: Date? = nil

    var family: Family?

    init(
        name: String,
        icon: String? = nil,
        family: Family? = nil
    ) {
        self.id = UUID()
        self.name = name
        self.icon = icon
        self.createdAt = Date()
        self.updatedAt = createdAt
        self.deletedAt = nil
        self.family = family
    }

    var isDeleted: Bool {
        deletedAt != nil
    }

    var isActive: Bool {
        deletedAt == nil
    }

    func markUpdated(at date: Date = Date()) {
        updatedAt = date
    }

    var syncTimestamp: Date {
        updatedAt == .distantPast ? createdAt : updatedAt
    }
}
