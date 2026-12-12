import Foundation
import SwiftData

/// 収納場所モデル
/// 物理的な収納場所（非常袋、車載ボックス等）
@Model
final class Bag {
    var id: UUID = UUID()
    var name: String = ""
    var createdAt: Date = Date()
    var updatedAt: Date = Date.distantPast
    var deletedAt: Date? = nil
    
    var family: Family?
    
    @Relationship(deleteRule: .nullify, inverse: \Item.bag)
    var items: [Item]? = []
    
    init(name: String, deletedAt: Date? = nil) {
        self.id = UUID()
        self.name = name
        self.createdAt = Date()
        self.updatedAt = createdAt
        self.deletedAt = deletedAt
    }

    var isDeleted: Bool {
        deletedAt != nil
    }

    var isActive: Bool {
        deletedAt == nil
    }

    var resolvedItems: [Item] {
        items ?? []
    }

    var activeItems: [Item] {
        resolvedItems.filter { !$0.isDeleted }
    }

    func markUpdated(at date: Date = Date()) {
        updatedAt = date
    }

    var syncTimestamp: Date {
        updatedAt == .distantPast ? createdAt : updatedAt
    }
}
