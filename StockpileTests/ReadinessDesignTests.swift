import Foundation
import SwiftData
import SwiftUI
import XCTest
@testable import Stockpile

@MainActor
final class ReadinessDesignTests: XCTestCase {
    func testHistoricalDesignValuesAndNavigationStayReachable() {
        let suite = "ReadinessDesignTests-" + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        XCTAssertEqual(AppDesign.stored(in: defaults), .modern)
        XCTAssertEqual(AppDesign.primaryChoices, [.refreshed, .modern])
        defaults.set("legacy", forKey: AppDesign.storageKey)
        XCTAssertEqual(AppDesign.stored(in: defaults), .legacy)
        let router = Router(design: AppDesign.stored(in: defaults))
        router.switchDesign(to: .refreshed)
        XCTAssertEqual(router.selectedTab, .settings)
        router.select(.shopping)
        router.push(.bagList)
        XCTAssertEqual(router.shoppingPath.count, 1)
        router.switchDesign(to: .modern)
        XCTAssertTrue(router.shoppingPath.isEmpty)
        XCTAssertEqual(AppTab.currentDesignTabs, [.home, .stock, .family, .settings])
        XCTAssertEqual(router.selectedTab, .settings)
        router.switchDesign(to: .legacy)
        XCTAssertEqual(router.legacyPath.count, 1)
        defaults.set("refreshed", forKey: AppDesign.storageKey)
        XCTAssertEqual(AppDesign.stored(in: defaults), .refreshed)
    }

    func testRefreshedFamilyRouteAndExpiryFocusHaveVisibleDestination() {
        let router = Router(design: .refreshed)
        router.push(.familySetup)
        XCTAssertEqual(router.selectedTab, .settings)
        XCTAssertEqual(router.settingsPath.count, 1)
        router.showExpiryAttention()
        XCTAssertEqual(router.selectedTab, .stock)
        XCTAssertTrue(router.stockPath.isEmpty)
        guard case .expiryAttention? = router.stockFocusRequest?.target else {
            return XCTFail("refresh home must open the due inventory filter")
        }
    }

    func testPriorStoreShapeReopensAfterDesignSwitchAndSeparateReadinessSave() throws {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = folder.appendingPathComponent("old-test.store")
        let suite = "ReadinessOldStore-" + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: folder)
        }

        func container() throws -> ModelContainer {
            // The same seven types as the pre-redesign production schema. No readiness field added.
            let configuration = ModelConfiguration(url: url, cloudKitDatabase: .none)
            return try ModelContainer(
                for: Family.self, User.self, Bag.self, Item.self, CustomCategory.self,
                CloudKitDeletionMarker.self, NotificationSettings.self,
                configurations: configuration
            )
        }

        let expectedID: UUID
        do {
            let prior = try container()
            let context = prior.mainContext
            let item = Item(name: "テスト用 飲料水", janCode: "0000000000000", quantity: 3,
                            expiryDate: Date(timeIntervalSince1970: 2_000_000_000),
                            locationNote: "試験用メモ", category: "waterDrink")
            expectedID = item.id
            context.insert(item)
            try context.save()
        }
        defaults.set("modern", forKey: AppDesign.storageKey)

        do {
            let upgraded = try container()
            let rows = try upgraded.mainContext.fetch(FetchDescriptor<Item>())
            let item = try XCTUnwrap(rows.first)
            XCTAssertEqual(rows.count, 1)
            XCTAssertEqual(item.id, expectedID)
            XCTAssertEqual(item.quantity, 3)
            let scope = ReadinessScope(familyID: nil)
            let baseline = try ReadinessPersistence.load(defaults)
            XCTAssertNil(baseline.measure(for: item.readinessIdentity))
            XCTAssertEqual(baseline.waterResult(in: scope, inputs: [item.readinessWaterInput],
                                                on: Date(timeIntervalSince1970: 1_900_000_000)).status, .unknown)
            let router = Router(design: AppDesign.stored(in: defaults))
            router.switchDesign(to: .refreshed)
            XCTAssertNotNil(try ReadinessPersistence.edit(defaults) { ledger in
                ledger.setPlan(.init(adults: 1, days: 3), in: scope)
                    && ledger.setMeasure(.init(amount: 2_000, unit: .milliliters, drinkingWater: true),
                                         for: item.readinessIdentity)
            })
            router.switchDesign(to: .modern)
            router.switchDesign(to: .legacy)
            try upgraded.mainContext.save()
        }

        do {
            let restarted = try container()
            let rows = try restarted.mainContext.fetch(FetchDescriptor<Item>())
            let item = try XCTUnwrap(rows.first)
            XCTAssertEqual(rows.count, 1)
            XCTAssertEqual(item.id, expectedID)
            XCTAssertEqual(item.name, "テスト用 飲料水")
            XCTAssertEqual(item.janCode, "0000000000000")
            XCTAssertEqual(item.quantity, 3)
            XCTAssertEqual(item.expiryDate, Date(timeIntervalSince1970: 2_000_000_000))
            XCTAssertEqual(item.locationNote, "試験用メモ")
            XCTAssertNil(item.deletedAt)
            let reopened = try ReadinessPersistence.load(UserDefaults(suiteName: suite)!)
            let result = reopened.waterResult(in: .init(familyID: nil), inputs: [item.readinessWaterInput],
                                              on: Date(timeIntervalSince1970: 1_900_000_000))
            XCTAssertEqual(result.confirmedML, 6_000)
            XCTAssertEqual(result.gapML, 3_000)
            XCTAssertEqual(result.status, .belowGuide)
        }
    }

    func testUnconfirmedHintsCannotChangeReadinessAndShoppingDoesNotChangeInventory() throws {
        let item = Item(name: "テスト用 水 2L", quantity: 3, expiryDate: .distantFuture, category: "waterDrink")
        let scope = ReadinessScope(familyID: nil)
        let now = Date(timeIntervalSince1970: 1_900_000_000)
        var ledger = ReadinessLedger()
        XCTAssertTrue(ledger.setPlan(.init(adults: 1, days: 3), in: scope))
        let hint = try XCTUnwrap(ReadinessLabelHints().capacityHint(label: item.name))
        XCTAssertEqual(hint.text, "2")
        XCTAssertEqual(ledger.waterResult(in: scope, inputs: [item.readinessWaterInput], on: now).status, .unknown)
        XCTAssertFalse(ledger.addWaterGap(in: scope, inputs: [item.readinessWaterInput], on: now))
        XCTAssertTrue(ledger.setMeasure(.init(amount: 2_000, unit: .milliliters, drinkingWater: true),
                                        for: item.readinessIdentity))
        XCTAssertTrue(ledger.addWaterGap(in: scope, inputs: [item.readinessWaterInput], on: now))
        XCTAssertTrue(ledger.setBought(true, id: "water", in: scope))
        XCTAssertEqual(item.quantity, 3)
        item.name = "テスト用 別製品"
        XCTAssertNil(ledger.measure(for: item.readinessIdentity))
        XCTAssertEqual(ledger.waterResult(in: scope, inputs: [item.readinessWaterInput], on: now).status, .unknown)
    }
}
