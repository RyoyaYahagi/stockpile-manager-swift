import SwiftUI
import Observation

@MainActor
@Observable
final class ReadinessStore {
    private let defaults: UserDefaults
    private(set) var ledger: ReadinessLedger?

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        ledger = try? ReadinessPersistence.load(defaults)
    }

    @discardableResult
    func edit(_ mutation: (inout ReadinessLedger) -> Bool) -> Bool {
        do {
            guard let saved = try ReadinessPersistence.edit(defaults, mutation: mutation) else { return false }
            ledger = saved
            return true
        } catch {
            ledger = try? ReadinessPersistence.load(defaults)
            return false
        }
    }
}

private struct ReadinessStoreKey: EnvironmentKey {
    static let defaultValue: ReadinessStore? = nil
}

extension EnvironmentValues {
    var readinessStore: ReadinessStore? {
        get { self[ReadinessStoreKey.self] }
        set { self[ReadinessStoreKey.self] = newValue }
    }
}

extension Item {
    var readinessIdentity: ReadinessItemIdentity {
        .init(id: id, familyID: family?.id, createdAt: createdAt, name: name, janCode: janCode, category: category)
    }

    var readinessWaterInput: ReadinessWaterInput {
        .init(identity: readinessIdentity, mayBeWater: resolvedCategory == .waterDrink,
              quantity: quantity, expiry: expiryDate, isActive: isActive)
    }
}

extension ReadinessMeasure {
    var display: String { "\(amount.formatted()) \(unit.label)" }
}

struct ReadinessMeasureDraft: Equatable {
    var text = ""
    var unit: ReadinessUnit = .milliliters
    var drinkingWater = false

    init(_ measure: ReadinessMeasure? = nil) {
        if let measure {
            text = String(measure.amount)
            unit = measure.unit
            drinkingWater = measure.drinkingWater
        }
    }

    var empty: Bool { text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !drinkingWater }
    var result: ReadinessMeasure? { .parse(text, unit: unit, drinkingWater: drinkingWater) }
    var valid: Bool { empty || result != nil }
}
