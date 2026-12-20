import Foundation

@main struct ReadinessDomainChecks {
    static func main() throws {
        var count = 0
        func check(_ value: @autoclosure () -> Bool, _ label: String) {
            if !value() {
                FileHandle.standardError.write(Data(("FAIL: " + label + "\n").utf8))
                exit(1)
            }
            print("PASS: " + label)
            count += 1
        }

        let suite = "ReadinessDomainChecks-" + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let scope = ReadinessScope(familyID: nil)
        let another = ReadinessScope(familyID: UUID())
        let time = Date(timeIntervalSince1970: 1_900_000_000)
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(secondsFromGMT: 0)!
        let after = time.addingTimeInterval(86_400 * 31)
        let yesterday = time.addingTimeInterval(-86_400)
        let id = UUID()
        let identity = ReadinessItemIdentity(id: id, familyID: nil, createdAt: time, name: "架空 飲料水 2L",
                                             janCode: nil, category: "waterDrink")
        func source(_ target: ReadinessItemIdentity = identity, quantity: Int = 3,
                    date: Date? = after, active: Bool = true, mayBeWater: Bool = true) -> ReadinessWaterInput {
            .init(identity: target, mayBeWater: mayBeWater, quantity: quantity, expiry: date, isActive: active)
        }
        var ledger = ReadinessLedger()
        func water(_ inputs: [ReadinessWaterInput]) -> ReadinessWaterResult {
            ledger.waterResult(in: scope, inputs: inputs, on: time, calendar: cal)
        }

        check(AppDesign.stored(in: defaults) == .modern, "old install remains current")
        defaults.set("modern", forKey: AppDesign.storageKey)
        check(AppDesign.stored(in: defaults) == .modern, "modern raw value not repurposed")
        defaults.set("legacy", forKey: AppDesign.storageKey)
        check(AppDesign.stored(in: defaults) == .legacy, "legacy raw value not repurposed")
        defaults.set("refreshed", forKey: AppDesign.storageKey)
        check(AppDesign.stored(in: defaults) == .refreshed, "new explicit option decodes")
        defaults.set("future", forKey: AppDesign.storageKey)
        check(AppDesign.stored(in: defaults) == .modern, "unknown stored design falls back without a write")
        check(defaults.string(forKey: AppDesign.storageKey) == "future", "unknown raw value not silently overwritten")
        check(AppDesign.primaryChoices == [.refreshed, .modern] && AppDesign.allCases.contains(.legacy),
              "two main choices, Legacy retained separately")

        check(water([]).status == .unknown && water([]).confirmedML == nil, "no registration is unknown, not zero")
        check(ledger.plan(in: scope) == nil, "new point-in-time plan unset for historical inventories")
        check(!ledger.setPlan(.init(adults: Int.max, days: 3), in: scope), "malformed large plan rejected without overflow")
        check(!ledger.setPlan(.init(adults: 1, pets: 1, days: 0), in: scope), "invalid days rejected")
        check(ledger.setPlan(.init(adults: 1, pets: 1, days: 3), in: scope), "manually confirmed plan stored")
        check(ledger.plan(in: another) == nil && water([]).guideML == 9_000, "pet not in human reference and family isolated")
        ledger.recordReview(in: scope, on: time)
        check(ledger.lastReview(in: scope) == time && ledger.lastReview(in: another) == nil,
              "last review is a scoped timestamp, not a cached result")

        check(ReadinessLabelHints().capacityHint(label: identity.name)?.text == "2", "plain package hint can be shown")
        check(ReadinessLabelHints().capacityHint(label: "水 2L×6本") == nil, "ambiguous multiplier not guessed")
        check(ReadinessLabelHints().capacityHint(label: "500mL〜1L") == nil, "multiple measure range not guessed")
        check(water([source()]).status == .unknown && water([source()]).confirmedML == nil,
              "a displayed hint is not a confirmed amount")
        check(water([source(quantity: 0)]).status == .unknown, "unconfirmed zero-count beverage is not a water registration")
        check(!ledger.addWaterGap(in: scope, inputs: [source()], on: time, calendar: cal),
              "unknown quantity never invents a purchase gap")

        let confirmed = ReadinessMeasure.parse("２.０", unit: .liters, drinkingWater: true)
        check(confirmed?.amount == 2_000 && confirmed?.unit == .milliliters, "fullwidth liters use exact integer ml")
        check(ReadinessMeasure.parse("0.001", unit: .liters, drinkingWater: true)?.amount == 1, "one ml from liters")
        check(ReadinessMeasure.parse("1.2345", unit: .liters, drinkingWater: true) == nil, "finer unit not rounded")
        check(ReadinessMeasure.parse("1,000", unit: .liters, drinkingWater: false) == nil, "grouped ambiguous input refused")
        check(ReadinessMeasure.parse("1.2", unit: .grams, drinkingWater: false) == nil, "fraction in integer unit refused")
        check(ReadinessMeasure.parse("0", unit: .milliliters, drinkingWater: true) == nil, "zero container size not confirmation")
        check(ReadinessMeasure.parse("6", unit: .servings, drinkingWater: true) == nil, "non-volume cannot count as water")
        check(ReadinessMeasure.parse("1e3", unit: .milliliters, drinkingWater: false) == nil, "non-decimal representation refused")
        check(ReadinessMeasure.parse("2L", unit: .liters, drinkingWater: true) == nil, "typed suffix not partially parsed")
        check(ledger.setMeasure(confirmed, for: identity), "manual measurement recorded")

        check(water([source()]).status == .belowGuide && water([source()]).gapML == 3_000, "3 x 2L against 9L")
        check(water([source(quantity: 5)]).status == .withinGuide && water([source(quantity: 5)]).confirmedML == 10_000,
              "above reference says only within estimate")
        check(water([source(quantity: 0)]).status == .belowGuide && water([source(quantity: 0)]).confirmedML == 0,
              "explicit zero record differs from missing inventory")
        check(water([source(quantity: -1)]).status == .unknown && water([source(quantity: Int.max)]).status == .unknown,
              "invalid counts fail closed")
        check(water([source(date: nil)]).unknownCount == 1 && water([source(date: nil)]).confirmedML == nil,
              "unknown expiry is not presumed eligible")
        check(water([source(date: yesterday)]).expiredCount == 1 && water([source(date: yesterday)]).confirmedML == 0,
              "expired measured volume excluded")
        check(water([source(date: time)]).confirmedML == 6_000, "today uses day comparison, not current clock hour")
        check(water([source(active: false)]).confirmedML == nil, "tombstones do not appear to be stock")
        check(water([source(), source()]).unknownCount == 1 && water([source(), source()]).confirmedML == nil,
              "duplicate ids not counted twice")
        check(water([source(mayBeWater: false)]).confirmedML == 6_000, "explicit water confirmation beats inferred category")

        let moved = ReadinessItemIdentity(id: id, familyID: another.familyID, createdAt: time,
                                         name: identity.name, janCode: nil, category: "waterDrink")
        check(ledger.measure(for: moved) == nil && water([source(moved)]).confirmedML == nil,
              "scope moves cannot transfer old confirmed measurements")
        let renamed = ReadinessItemIdentity(id: id, familyID: nil, createdAt: time,
                                           name: "架空 変更後の製品", janCode: nil, category: "waterDrink")
        check(ledger.measure(for: renamed) == nil && water([source(renamed)]).status == .unknown,
              "rename invalidates old product identity")
        let copied = ReadinessItemIdentity(id: UUID(), familyID: nil, createdAt: time,
                                           name: identity.name, janCode: nil, category: "waterDrink")
        check(ledger.measure(for: copied) == nil, "new copy is not silently confirmed")
        check(water([source(), source(copied)]).confirmedML == 6_000
              && water([source(), source(copied)]).status == .unknown,
              "known portion preserved but incomplete total not judged")

        check(ledger.addWaterGap(in: scope, inputs: [source()], on: time, calendar: cal), "known gap can be copied to shopping")
        check(ledger.addWaterGap(in: scope, inputs: [source()], on: time, calendar: cal)
              && ledger.shopping(in: scope).count == 1, "rechecking updates one shopping entry")
        check(ledger.shopping(in: another).isEmpty, "shopping is isolated from unrelated household")
        check(ledger.setBought(true, id: "water", in: scope)
              && water([source()]).confirmedML == 6_000, "marking purchase has no inventory side effect")
        check(ledger.answer(.portableToilet, in: scope) == .unknown, "checklist defaults to unknown")
        ledger.answer(.portableToilet, with: .absent, in: scope, on: time)
        ledger.answer(.portableToilet, with: .absent, in: scope, on: time)
        ledger.answer(.pets, with: .notApplicable, in: scope, on: time)
        check(ledger.shopping(in: scope).map(\.id) == ["water", "portableToilet"], "only explicit absent creates one shopping item")
        check(ledger.answer(.portableToilet, in: another) == .unknown, "answers isolated by scope")

        let stockKey = "fixture.historical.inventory"
        let rawStock = Data(#"[{"id":"fixture-only","quantity":3,"category":"waterDrink","deletedAt":null}]"#.utf8)
        defaults.set(rawStock, forKey: stockKey)
        let empty = try ReadinessPersistence.load(defaults)
        check(empty.plan(in: scope) == nil && defaults.data(forKey: stockKey) == rawStock,
              "legacy-shaped inventory is not rewritten during sidecar startup")
        let saved = try ReadinessPersistence.edit(defaults) { target in target = ledger; return true }
        check(saved == ledger, "local versioned metadata saved separately")
        let reopened = try ReadinessPersistence.load(UserDefaults(suiteName: suite)!)
        check(reopened == ledger && defaults.data(forKey: stockKey) == rawStock, "new instance reopens without changing prior bytes")
        let rejected = try ReadinessPersistence.edit(defaults) { _ in false }
        let still = try ReadinessPersistence.load(defaults)
        check(rejected == nil && still == ledger, "rejected edit leaves saved metadata intact")

        let bad = Data("not a valid JSON document".utf8)
        defaults.set(bad, forKey: ReadinessLedger.storageKey)
        do {
            _ = try ReadinessPersistence.edit(defaults) { _ in true }
            check(false, "corrupted storage should not be accepted")
        } catch {
            check(defaults.data(forKey: ReadinessLedger.storageKey) == bad, "corrupt readiness bytes are not overwritten")
        }
        let futureData = try JSONEncoder().encode(ReadinessLedger(version: 99))
        defaults.set(futureData, forKey: ReadinessLedger.storageKey)
        do {
            _ = try ReadinessPersistence.edit(defaults) { _ in true }
            check(false, "future version should not be accepted")
        } catch {
            check(defaults.data(forKey: ReadinessLedger.storageKey) == futureData, "unknown future version fails without rewriting")
        }
        check(defaults.data(forKey: stockKey) == rawStock, "inventory fixture unchanged after rejected reads")
        print("\(count)/\(count) Foundation assertions passed (no Apple UI/SwiftData runtime).")
    }
}
