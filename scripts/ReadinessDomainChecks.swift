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

        let overlapping = source(copied, date: nil)
        let reasons = water([source(date: nil), overlapping])
        check(reasons.unknownCount == 2 && reasons.count(for: .volume) == 1
              && reasons.count(for: .expiry) == 2, "reason totals can overlap without double-counting records")
        check(reasons.questions.first(where: { $0.id == copied.id })?.reasons == [.volume, .expiry],
              "identified row exposes both fields that need input")
        check(water([source(quantity: -3, date: nil)]).questions.first?.reasons == [.quantity],
              "negative quantity is marked for correction without inventing an expiry requirement")
        check(water([source(), source()]).questions.first?.reasons == [.duplicate],
              "duplicate ID is an actionable question, not a counted item")
        check(water([source(quantity: 30), overlapping]).status == .unknown
              && water([source(quantity: 30), overlapping]).confirmedML == 60_000,
              "even an above-guide partial amount with unresolved rows stays unknown")
        check(water([source(quantity: 30), overlapping]).gapML == nil,
              "an incomplete result cannot add a numeric shopping gap")
        check(water([source(quantity: 0, date: nil)]).questions.isEmpty,
              "a confirmed zero quantity does not require an expiry")
        check(water([source(moved), source(active: false)]).questions.isEmpty,
              "out-of-scope and deleted rows produce no questions")

        let excluded = ReadinessItemIdentity(id: UUID(), familyID: nil, createdAt: time,
                                             name: "架空 お茶", janCode: nil, category: "waterDrink")
        var withExcluded = ledger
        check(withExcluded.setMeasure(.init(amount: 500, unit: .milliliters, drinkingWater: false),
                                      for: excluded), "explicit non-drinking-water evidence is accepted")
        let exclusion = withExcluded.waterResult(in: scope, inputs: [source(excluded, date: nil)], on: time, calendar: cal)
        check(exclusion.questions.isEmpty && exclusion.confirmedML == nil && exclusion.status == .unknown,
              "a deliberately excluded beverage is neither water nor evidence of absence")

        func link(_ category: ReadinessLinkCategory, id: UUID = UUID(), household: UUID? = nil,
                  active: Bool = true) -> ReadinessLinkInput {
            .init(id: id, familyID: household, category: category, isActive: active)
        }
        let staples = link(.staples)
        let side = link(.sideDishes)
        let hygienic = link(.hygiene)
        let powered = link(.powerAndLight)
        let medication = link(.medicine)
        let unknown = link(.unassigned)
        let beverage = link(.drinks)
        let foreign = link(.staples, household: another.familyID)
        let deleted = link(.sideDishes, active: false)
        let repeated = link(.staples)
        let snapshot = [staples, side, hygienic, powered, medication, unknown, beverage,
                        foreign, deleted, repeated, link(.sideDishes, id: repeated.id)]
        let savedBeforeLinks = ledger
        let links = ReadinessAssortmentLinks(in: scope, inputs: snapshot)
        check(links.linkedIDs(for: .staples) == [staples.id], "only one distinct scoped staple automatically linked")
        check(links.linkedIDs(for: .preservedFood) == [side.id], "exact side-dish genre can link without an answer")
        check(links.linkedIDs(for: .paper).isEmpty && links.linkedIDs(for: .portableToilet).isEmpty,
              "hygiene cannot prove paper or a toilet")
        check(links.possibleIDs(for: .paper) == [hygienic.id]
              && links.possibleIDs(for: .portableToilet) == [hygienic.id],
              "broad hygiene remains an actionable candidate")
        check(links.linkedIDs(for: .light).isEmpty && links.possibleIDs(for: .light) == [powered.id],
              "batteries and power devices cannot prove a flashlight")
        check(links.linkedIDs(for: .firstAid).isEmpty && links.possibleIDs(for: .firstAid) == [medication.id],
              "medicine alone does not prove a first-aid kit")
        check(links.linkedIDs(for: .householdWater).isEmpty && !links.unlinkedIDs.contains(beverage.id),
              "drinks are reviewed separately and never counted as household water")
        check(Set(links.unlinkedIDs) == Set([hygienic.id, powered.id, medication.id, unknown.id, repeated.id]),
              "ambiguous, unsaved and duplicated categories stay reachable without automatic assignment")
        check(links.possibleIDs(for: .staples) == [repeated.id]
              && links.possibleIDs(for: .preservedFood) == [repeated.id],
              "duplicate conflicting links remain review candidates, not evidence")
        check(!links.unlinkedIDs.contains(foreign.id) && !links.unlinkedIDs.contains(deleted.id),
              "another household and inactive rows are excluded from linkage and review")
        check(ReadinessAssortmentLinks(in: another, inputs: snapshot).linkedIDs(for: .staples) == [foreign.id],
              "both households can see their own linked stock without overwriting the other")
        check(ledger == savedBeforeLinks && ledger.answer(.staples, in: scope) == .unknown,
              "links do not save a present or absent answer and never add shopping")
        var manual = ledger
        manual.answer(.staples, with: .absent, in: scope, on: time)
        let priorManual = manual
        _ = ReadinessAssortmentLinks(in: scope, inputs: snapshot)
        check(manual == priorManual && manual.answer(.staples, in: scope) == .absent,
              "a contradictory manual answer remains in the ledger for the person to resolve")

        let sampleDate = Date(timeIntervalSince1970: 1_766_000_000)
        let future = sampleDate.addingTimeInterval(86_400 * 21)
        var sample = ReadinessLedger()
        check(sample.setPlan(.init(adults: 2, days: 7), in: scope), "synthetic household target has a valid plan")
        let sampleInputs = (0..<13).map { i -> ReadinessWaterInput in
            let item = ReadinessItemIdentity(id: UUID(), familyID: nil, createdAt: sampleDate,
                                             name: "架空の水 \(i + 1)", janCode: nil, category: "waterDrink")
            if i >= 11 {
                _ = sample.setMeasure(.init(amount: 2_000, unit: .milliliters, drinkingWater: true), for: item)
            }
            return source(item, quantity: 2, date: i >= 8 ? nil : future)
        }
        let sampleResult = sample.waterResult(in: scope, inputs: sampleInputs, on: sampleDate, calendar: cal)
        check(sampleResult.status == .unknown && sampleResult.unknownCount == 13 && sampleResult.guideML == 42_000,
              "the 42 L / 13 unresolved synthetic scenario stays unknown")
        check(sampleResult.count(for: .volume) == 11 && sampleResult.count(for: .expiry) == 5,
              "the same 13 rows explain 11 missing sizes and five missing dates")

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
