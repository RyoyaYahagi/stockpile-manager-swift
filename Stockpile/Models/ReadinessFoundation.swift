import Foundation

/// Readiness is supplementary, local to this device, and has no SwiftData/CloudKit schema.
struct ReadinessScope: Hashable {
    let familyID: UUID?

    var key: String { familyID.map { "family:" + $0.uuidString } ?? "local" }
}

struct ReadinessPlan: Codable, Equatable {
    var adults = 0
    var children = 0
    var infants = 0
    var olderAdults = 0
    var pets = 0
    var days = 3

    var people: Int {
        let counts = [adults, children, infants, olderAdults]
        return counts.allSatisfy { (0...99).contains($0) } ? counts.reduce(0, +) : 0
    }

    var valid: Bool { (1...99).contains(people) && (0...99).contains(pets) && (1...30).contains(days) }
}

enum ReadinessUnit: String, Codable, CaseIterable, Identifiable {
    case milliliters, liters, grams, servings, pieces

    var id: String { rawValue }
    var label: String {
        switch self {
        case .milliliters: "mL"
        case .liters: "L"
        case .grams: "g"
        case .servings: "食"
        case .pieces: "個"
        }
    }

    var isVolume: Bool { self == .milliliters || self == .liters }
}

struct ReadinessMeasure: Codable, Equatable {
    /// Integer milliliters for volume (display units may be L), integer counts or grams otherwise.
    let amount: Int
    let unit: ReadinessUnit
    let drinkingWater: Bool

    var valid: Bool {
        (1...1_000_000).contains(amount) && unit != .liters && (!drinkingWater || unit == .milliliters)
    }

    static func parse(_ raw: String, unit: ReadinessUnit, drinkingWater: Bool) -> Self? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.utf8.count <= 32 else { return nil }
        let normalized = trimmed.applyingTransform(.fullwidthToHalfwidth, reverse: false) ?? trimmed
        guard normalized.range(of: #"^[0-9]{1,7}(?:\.[0-9]{1,3})?$"#, options: .regularExpression) != nil else {
            return nil
        }

        let parts = normalized.split(separator: ".")
        guard let whole = Int(parts[0]) else { return nil }
        let amount: Int
        if unit == .liters {
            let fraction = parts.count == 2 ? String(parts[1]) : ""
            let fractionML = Int(fraction.padding(toLength: 3, withPad: "0", startingAt: 0)) ?? 0
            amount = whole * 1_000 + fractionML
        } else {
            guard parts.count == 1 else { return nil }
            amount = whole
        }
        let result = Self(amount: amount, unit: unit == .liters ? .milliliters : unit, drinkingWater: drinkingWater)
        return result.valid ? result : nil
    }
}

/// A hint has no conversion into a confirmed record. The editor can only copy it
/// into a draft text field for the person to review and separately save.
struct ReadinessCapacityHint: Equatable {
    let text: String
    let unit: ReadinessUnit
}

protocol ReadinessHintProviding {
    func capacityHint(label: String) -> ReadinessCapacityHint?
}

struct ReadinessLabelHints: ReadinessHintProviding {
    func capacityHint(label: String) -> ReadinessCapacityHint? {
        guard label.utf8.count <= 256 else { return nil }
        let normalized = label.applyingTransform(.fullwidthToHalfwidth, reverse: false) ?? label
        guard normalized.range(of: #"(?:[×xX*]\s*[0-9]|[0-9]+\s*[本袋缶箱個])"#,
                               options: .regularExpression) == nil,
              let pattern = try? NSRegularExpression(pattern: #"(?<![\d.])([0-9]{1,7}(?:\.[0-9]{1,3})?)\s*(ml|l|ℓ|g)(?![A-Za-z])"#,
                                                     options: [.caseInsensitive]) else { return nil }
        let matches = pattern.matches(in: normalized, range: NSRange(normalized.startIndex..., in: normalized))
        guard matches.count == 1, let match = matches.first,
              let amountRange = Range(match.range(at: 1), in: normalized),
              let unitRange = Range(match.range(at: 2), in: normalized) else { return nil }
        let unit: ReadinessUnit
        switch normalized[unitRange].lowercased() {
        case "ml": unit = .milliliters
        case "g": unit = .grams
        default: unit = .liters
        }
        let text = String(normalized[amountRange])
        guard ReadinessMeasure.parse(text, unit: unit, drinkingWater: false) != nil else { return nil }
        return ReadinessCapacityHint(text: text, unit: unit)
    }
}

struct ReadinessItemIdentity: Codable, Equatable {
    let id: UUID
    let familyID: UUID?
    let createdAt: Date
    let name: String
    let janCode: String?
    let category: String?

    var key: String { ReadinessScope(familyID: familyID).key + ":" + id.uuidString }
}

struct ReadinessWaterInput {
    let identity: ReadinessItemIdentity
    let mayBeWater: Bool
    let quantity: Int
    let expiry: Date?
    let isActive: Bool
}

/// A single unresolved inventory ID can require more than one input.
struct ReadinessWaterQuestion: Equatable, Identifiable {
    enum Reason: String, CaseIterable {
        case volume, expiry, quantity, duplicate, calculation

        var title: String {
            switch self {
            case .volume: "内容量未入力"
            case .expiry: "期限未確認"
            case .quantity: "数量を要確認"
            case .duplicate: "重複する登録を要確認"
            case .calculation: "内容量と数量を要確認"
            }
        }
    }

    let id: UUID
    let reasons: [Reason]
}

struct ReadinessConfirmedItem: Codable, Equatable {
    let identity: ReadinessItemIdentity
    let measure: ReadinessMeasure
}

enum ReadinessChecklist: String, Codable, CaseIterable, Identifiable {
    case staples, preservedFood, portableToilet, paper, stove, matches, light, whistle, slippers
    case firstAid, householdWater, personal, pets

    var id: String { rawValue }
    var title: String {
        switch self {
        case .staples: "主食・保存食"
        case .preservedFood: "缶詰などのおかず"
        case .portableToilet: "携帯・簡易トイレ"
        case .paper: "トイレットペーパー・ティッシュ"
        case .stove: "カセットコンロ本体"
        case .matches: "マッチ・ろうそく"
        case .light: "懐中電灯"
        case .whistle: "ホイッスル"
        case .slippers: "スリッパ"
        case .firstAid: "救急用品"
        case .householdWater: "生活用水"
        case .personal: "家族に合わせた備え"
        case .pets: "ペットの備え"
        }
    }
}

/// Inventory links are evidence of registration, never saved answers or availability claims.
enum ReadinessLinkCategory {
    case staples, sideDishes, hygiene, medicine, powerAndLight, drinks, unassigned

    var exactRow: ReadinessChecklist? {
        switch self {
        case .staples: .staples
        case .sideDishes: .preservedFood
        default: nil
        }
    }

    var possibleRows: [ReadinessChecklist] {
        switch self {
        case .hygiene: [.portableToilet, .paper, .personal]
        case .medicine: [.firstAid]
        case .powerAndLight: [.light, .matches, .stove]
        default: []
        }
    }

    var isReviewedAsDrink: Bool {
        if case .drinks = self { return true }
        return false
    }
}

struct ReadinessLinkInput {
    let id: UUID
    let familyID: UUID?
    let category: ReadinessLinkCategory
    let isActive: Bool
}

struct ReadinessAssortmentLinks {
    private var linksByRow: [ReadinessChecklist: [UUID]] = [:]
    private var possibleByRow: [ReadinessChecklist: [UUID]] = [:]
    private(set) var unlinkedIDs: [UUID] = []

    init(in scope: ReadinessScope, inputs: [ReadinessLinkInput]) {
        let scoped = inputs.filter { $0.isActive && $0.familyID == scope.familyID }
        let groups = Dictionary(grouping: scoped, by: \.id)
        for id in groups.keys.sorted(by: { $0.uuidString < $1.uuidString }) {
            guard let group = groups[id], let item = group.first else { continue }
            if group.count == 1, let row = item.category.exactRow {
                linksByRow[row, default: []].append(id)
            } else if group.contains(where: { !$0.category.isReviewedAsDrink }) {
                unlinkedIDs.append(id)
                let possible = Set(group.flatMap { entry in
                    entry.category.possibleRows + (entry.category.exactRow.map { [$0] } ?? [])
                })
                for row in possible {
                    possibleByRow[row, default: []].append(id)
                }
            }
        }
    }

    func linkedIDs(for row: ReadinessChecklist) -> [UUID] { linksByRow[row] ?? [] }
    func possibleIDs(for row: ReadinessChecklist) -> [UUID] { possibleByRow[row] ?? [] }
}

enum ReadinessChecklistAnswer: String, Codable, CaseIterable, Identifiable {
    case unknown, present, absent, notApplicable

    var id: String { rawValue }
    var label: String {
        switch self {
        case .unknown: "不明"
        case .present: "持っている"
        case .absent: "持っていない"
        case .notApplicable: "対象外"
        }
    }
}

struct ReadinessPurchase: Codable, Equatable, Identifiable {
    /// Known checklist key or the separate "water" item. There is no purchasing integration.
    let id: String
    let referenceDate: Date
    let gapML: Int?
    let plan: ReadinessPlan?
    var isBought = false

    var title: String { ReadinessChecklist(rawValue: id)?.title ?? "飲料水" }
}

struct ReadinessLedger: Codable, Equatable {
    static let storageKey = "readiness.local.v1"
    static let schemaVersion = 1

    var version = Self.schemaVersion
    private(set) var plans: [String: ReadinessPlan] = [:]
    private(set) var measurements: [String: ReadinessConfirmedItem] = [:]
    private(set) var answers: [String: [String: ReadinessChecklistAnswer]] = [:]
    private(set) var purchases: [String: [ReadinessPurchase]] = [:]
    private(set) var reviewTimes: [String: Date] = [:]

    func lastReview(in scope: ReadinessScope) -> Date? { reviewTimes[scope.key] }

    mutating func recordReview(in scope: ReadinessScope, on date: Date) {
        reviewTimes[scope.key] = date
    }

    func plan(in scope: ReadinessScope) -> ReadinessPlan? {
        guard let plan = plans[scope.key], plan.valid else { return nil }
        return plan
    }

    @discardableResult
    mutating func setPlan(_ plan: ReadinessPlan, in scope: ReadinessScope) -> Bool {
        guard plan.valid else { return false }
        plans[scope.key] = plan
        return true
    }

    func measure(for identity: ReadinessItemIdentity) -> ReadinessMeasure? {
        guard let saved = measurements[identity.key], saved.identity == identity, saved.measure.valid else { return nil }
        return saved.measure
    }

    @discardableResult
    mutating func setMeasure(_ measure: ReadinessMeasure?, for identity: ReadinessItemIdentity) -> Bool {
        if let measure {
            guard measure.valid else { return false }
            measurements[identity.key] = .init(identity: identity, measure: measure)
        } else if measurements[identity.key]?.identity == identity {
            measurements.removeValue(forKey: identity.key)
        }
        return true
    }

    func answer(_ row: ReadinessChecklist, in scope: ReadinessScope) -> ReadinessChecklistAnswer {
        answers[scope.key]?[row.rawValue] ?? .unknown
    }

    mutating func answer(_ row: ReadinessChecklist, with value: ReadinessChecklistAnswer,
                         in scope: ReadinessScope, on date: Date) {
        answers[scope.key, default: [:]][row.rawValue] = value
        if value == .absent,
           !shopping(in: scope).contains(where: { $0.id == row.rawValue && !$0.isBought }) {
            upsert(.init(id: row.rawValue, referenceDate: date, gapML: nil, plan: nil), in: scope)
        }
    }

    func shopping(in scope: ReadinessScope) -> [ReadinessPurchase] {
        purchases[scope.key] ?? []
    }

    @discardableResult
    mutating func addWaterGap(in scope: ReadinessScope, inputs: [ReadinessWaterInput],
                              on date: Date, calendar: Calendar = .current) -> Bool {
        let result = waterResult(in: scope, inputs: inputs, on: date, calendar: calendar)
        guard result.status == .belowGuide, let gap = result.gapML, gap > 0, let plan = result.plan else {
            return false
        }
        upsert(.init(id: "water", referenceDate: date, gapML: gap, plan: plan), in: scope)
        return true
    }

    @discardableResult
    mutating func setBought(_ bought: Bool, id: String, in scope: ReadinessScope) -> Bool {
        guard let index = purchases[scope.key]?.firstIndex(where: { $0.id == id }) else { return false }
        purchases[scope.key]?[index].isBought = bought
        return true
    }

    private mutating func upsert(_ row: ReadinessPurchase, in scope: ReadinessScope) {
        if let index = purchases[scope.key]?.firstIndex(where: { $0.id == row.id }) {
            purchases[scope.key]?[index] = row
        } else {
            purchases[scope.key, default: []].append(row)
        }
    }

    func waterResult(in scope: ReadinessScope, inputs: [ReadinessWaterInput],
                     on date: Date, calendar: Calendar = .current) -> ReadinessWaterResult {
        let plan = plan(in: scope)
        let guideML = plan.map { $0.people * $0.days * ReadinessWaterResult.dailyML }
        var confirmed = 0
        var matchedRecords = 0
        var questions: [ReadinessWaterQuestion] = []
        var expiredCount = 0

        // Do not silently reuse measurements when the product changed or in a different household.
        let scoped = inputs.filter { $0.isActive && $0.identity.familyID == scope.familyID }
        let groups = Dictionary(grouping: scoped, by: { $0.identity.id })
        for id in groups.keys.sorted(by: { $0.uuidString < $1.uuidString }) {
            guard let group = groups[id] else { continue }
            guard group.count == 1, let candidate = group.first else {
                if group.contains(where: { $0.mayBeWater || measure(for: $0.identity)?.drinkingWater == true }) {
                    questions.append(.init(id: id, reasons: [.duplicate]))
                }
                continue
            }
            let saved = measure(for: candidate.identity)
            guard candidate.mayBeWater || saved?.drinkingWater == true else { continue }
            if let saved, !saved.drinkingWater { continue }

            var reasons: [ReadinessWaterQuestion.Reason] = []
            if saved == nil { reasons.append(.volume) }
            if !(0...9_999).contains(candidate.quantity) { reasons.append(.quantity) }
            if candidate.quantity > 0, candidate.expiry == nil { reasons.append(.expiry) }
            guard reasons.isEmpty, let saved else {
                questions.append(.init(id: id, reasons: reasons))
                continue
            }
            // Zero is known only when the person has explicitly confirmed this drinking-water item.
            if candidate.quantity == 0 {
                matchedRecords += 1
                continue
            }
            if let expiry = candidate.expiry,
               calendar.startOfDay(for: expiry) < calendar.startOfDay(for: date) {
                matchedRecords += 1
                expiredCount += 1
                continue
            }
            let amount = candidate.quantity.multipliedReportingOverflow(by: saved.amount)
            let sum = confirmed.addingReportingOverflow(amount.partialValue)
            guard !amount.overflow, !sum.overflow else {
                questions.append(.init(id: id, reasons: [.calculation]))
                continue
            }
            matchedRecords += 1
            confirmed = sum.partialValue
        }
        let status: ReadinessWaterResult.Status
        if let guideML, matchedRecords > 0, questions.isEmpty {
            status = confirmed < guideML ? .belowGuide : .withinGuide
        } else {
            status = .unknown
        }
        return .init(status: status, plan: plan, on: date, confirmedML: matchedRecords > 0 ? confirmed : nil,
                     guideML: guideML, questions: questions, expiredCount: expiredCount)
    }
}

struct ReadinessWaterResult: Equatable {
    static let dailyML = 3_000
    static let guidanceURL = URL(string: "https://www.kantei.go.jp/jp/headline/bousai/sonae.html")!

    enum Status: Equatable {
        case unknown, belowGuide, withinGuide

        var headline: String {
            switch self {
            case .unknown: "不明"
            case .belowGuide: "目安を下回る"
            case .withinGuide: "目安内（概算）"
            }
        }
    }

    let status: Status
    let plan: ReadinessPlan?
    let on: Date
    let confirmedML: Int?
    let guideML: Int?
    let questions: [ReadinessWaterQuestion]
    let expiredCount: Int

    var unknownCount: Int { questions.count }

    func count(for reason: ReadinessWaterQuestion.Reason) -> Int {
        questions.count(where: { $0.reasons.contains(reason) })
    }

    var gapML: Int? {
        guard status == .belowGuide, let guideML, let confirmedML else { return nil }
        return max(0, guideML - confirmedML)
    }
}

enum ReadinessPersistence {
    enum Failure: Error { case unreadable, unsupportedVersion, writeCheckFailed }

    static func decode(_ data: Data?) throws -> ReadinessLedger {
        guard let data else { return ReadinessLedger() }
        guard let decoded = try? JSONDecoder().decode(ReadinessLedger.self, from: data) else {
            throw Failure.unreadable
        }
        guard decoded.version == ReadinessLedger.schemaVersion else { throw Failure.unsupportedVersion }
        return decoded
    }

    static func load(_ defaults: UserDefaults) throws -> ReadinessLedger {
        guard let stored = defaults.object(forKey: ReadinessLedger.storageKey) else { return ReadinessLedger() }
        guard let data = stored as? Data else { throw Failure.unreadable }
        return try decode(data)
    }

    static func edit(_ defaults: UserDefaults,
                     mutation: (inout ReadinessLedger) -> Bool) throws -> ReadinessLedger? {
        var ledger = try load(defaults)
        guard mutation(&ledger) else { return nil }
        let data = try JSONEncoder().encode(ledger)
        defaults.set(data, forKey: ReadinessLedger.storageKey)
        guard defaults.data(forKey: ReadinessLedger.storageKey) == data else { throw Failure.writeCheckFailed }
        return ledger
    }
}
