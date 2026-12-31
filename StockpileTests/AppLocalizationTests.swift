import XCTest
import SwiftUI
import SwiftData
@testable import Stockpile

final class AppLocalizationTests: XCTestCase {
    func testSupportedInAppLanguagesExcludeEULocales() {
        XCTAssertEqual(
            AppLanguage.allCases.map(\.rawValue),
            ["system", "ja", "en", "zh-Hans", "zh-Hant", "ko"]
        )
    }

    func testCoachMarkKeysExistForSupportedInAppLanguages() throws {
        let keys = [
            "家の備えを、ひと目で",
            "食べ物や日用品を登録すると、期限が近いものを教えてくれます。ホームでは登録した備蓄の期限と品ぞろえを確認できます。",
            "使い方を見る",
            "右下の ＋ で追加します",
            "＋ を押すと、バーコード、賞味期限の撮影、手入力から追加方法を選べます。",
            "期限が近いものはホームで分かります",
            "「いま対応が必要」に、期限切れと30日以内の備蓄が並びます。使ったら「1つ使った」、買い替えたら「入れ替えた」を押します。",
            "次へ進む",
            "お知らせは設定タブで決めます",
            "設定タブの「お知らせ」で、賞味期限のお知らせのオン・オフ、いつ知らせるか、時刻を決められます。",
            "家族共有の準備もできます",
            "家族と使うときは共有を設定できます",
            "家族タブから共有リンクを送ると、家族と同じ一覧を見られます。",
            "家族タブで家族を作り、共有リンクで招待すると、同じ一覧を家族で共有できます。",
            "これで使い始められます",
            "分からなくなっても、設定から「はじめての使い方」を見直せます。",
            "使い始める",
            "あとで見る",
            "ここを押す",
            "入れ替えたらここを押す",
            "ここでお知らせを決める",
            "ここで共有を始めます",
            "ここから見直せます",
            "はじめての使い方を見る"
        ]

        let supportedLanguages = AppLanguage.allCases.filter { $0 != .system }

        for language in supportedLanguages {
            let bundle = AppLocalization.bundle(for: language)
            let stringsPath = try XCTUnwrap(
                bundle.path(forResource: "Localizable", ofType: "strings")
            )
            let entries = try XCTUnwrap(
                NSDictionary(contentsOfFile: stringsPath) as? [String: String]
            )

            for key in keys {
                XCTAssertNotNil(entries[key], "Missing localization for \(key) in \(language.rawValue)")
            }
        }
    }

    func testInviteCodeShareMessageKeyExistsForSupportedInAppLanguages() throws {
        let key = "備蓄管理アプリ「らくストック」に参加しよう！\n招待コード: %@\nまたはこちらのリンクから: stockpile://join?code=%@"
        let supportedLanguages = AppLanguage.allCases.filter { $0 != .system }

        for language in supportedLanguages {
            let bundle = AppLocalization.bundle(for: language)
            let stringsPath = try XCTUnwrap(
                bundle.path(forResource: "Localizable", ofType: "strings")
            )
            let entries = try XCTUnwrap(
                NSDictionary(contentsOfFile: stringsPath) as? [String: String]
            )

            XCTAssertNotNil(entries[key], "Missing localization for invite code sharing in \(language.rawValue)")
        }
    }
}

final class BackupImportValidatorTests: XCTestCase {
    func testAcceptsValidBackup() throws {
        let data = Data("[{\"name\":\"Water\",\"quantity\":3,\"expiryDate\":\"2027-01-31\"}]".utf8)
        XCTAssertEqual(try BackupImportValidator.decodeAndValidate(data).count, 1)
    }

    func testAcceptsZeroButRejectsOutOfRangeQuantities() throws {
        let zero = Data("[{\"name\":\"Water\",\"quantity\":0}]".utf8)
        XCTAssertEqual(try BackupImportValidator.decodeAndValidate(zero).first?.quantity, 0)
        for value in [-1, 1_000_000] {
            let data = Data("[{\"name\":\"Water\",\"quantity\":\(value)}]".utf8)
            XCTAssertThrowsError(try BackupImportValidator.decodeAndValidate(data))
        }
    }

    func testVersionedMissingQuantityDoesNotBecomeOne() throws {
        let file = try BackupJSONCodec.makeExportData(from: [Item(name: "水", quantity: 0)])
        var payload = try XCTUnwrap(JSONSerialization.jsonObject(with: file) as? [[String: Any]])
        payload[0].removeValue(forKey: "quantity")
        XCTAssertThrowsError(try BackupImportValidator.decodeAndValidate(JSONSerialization.data(withJSONObject: payload)))
        let legacy = Data("[{\"name\":\"水\"}]".utf8)
        XCTAssertNil(try BackupImportValidator.decodeAndValidate(legacy).first?.quantity)
    }

    func testRejectsInvalidDateBeforeImport() {
        let data = Data("[{\"name\":\"Water\",\"expiryDate\":\"2027-02-30\"}]".utf8)
        XCTAssertThrowsError(try BackupImportValidator.decodeAndValidate(data))
    }

    func testRejectsOversizedBackupBeforeDecoding() {
        let data = Data(repeating: 0x20, count: BackupImportValidator.maximumFileSize + 1)
        XCTAssertThrowsError(try BackupImportValidator.decodeAndValidate(data))
    }

    @MainActor
    private func makeBackupContext() throws -> ModelContext {
        let config = ModelConfiguration(isStoredInMemoryOnly: true, cloudKitDatabase: .none)
        let container = try ModelContainer(for: Item.self, Bag.self, Family.self, User.self,
                                           configurations: config)
        let context = ModelContext(container)
        context.autosaveEnabled = false
        return context
    }

    @MainActor
    private func restore(_ file: Data, to family: Family?, in context: ModelContext) throws -> Int {
        let rows = try BackupImportValidator.decodeAndValidate(file)
        let prepared = try BackupRestoreService.prepareRestore(for: rows, targetFamily: family,
                                                               includeExistingData: true, in: context)
        XCTAssertTrue(InventoryStore.commit(context) { journal in
            BackupRestoreService.insert(prepared, in: context, journal: journal)
        })
        return prepared.rows.count
    }

    @MainActor
    func testFailedBackupRestoreDoesNotAddRowsOrLeaveLinksOnExistingBag() throws {
        let context = try makeBackupContext()
        let bag = Bag(name: "玄関")
        let original = Item(name: "既存在庫", quantity: 3)
        original.bag = bag
        context.insert(bag)
        context.insert(original)
        try context.save()
        let originalLinks = Set(bag.resolvedItems.map(\.id))
        let file = Data("""
            [{"name":"旧形式の数量0","quantity":0,"bagName":"玄関"},
             {"name":"別の収納","quantity":2,"bagName":"新しい収納"}]
            """.utf8)
        let rows = try BackupImportValidator.decodeAndValidate(file)
        let prepared = try BackupRestoreService.prepareRestore(for: rows, targetFamily: nil,
                                                               includeExistingData: true, in: context)
        XCTAssertEqual(prepared.rows.count, 2)
        struct SimulatedDiskFailure: Error {}
        XCTAssertFalse(InventoryStore.commit(context, save: { _ in throw SimulatedDiskFailure() }) { journal in
            BackupRestoreService.insert(prepared, in: context, journal: journal)
        })
        XCTAssertEqual(Set(bag.resolvedItems.map(\.id)), originalLinks)
        XCTAssertEqual(try context.fetch(FetchDescriptor<Item>()).map(\.id), [original.id])
        XCTAssertEqual(try context.fetch(FetchDescriptor<Bag>()).map(\.id), [bag.id])
        XCTAssertFalse(context.hasChanges)
        XCTAssertEqual(try restore(file, to: nil, in: context), 2)
        XCTAssertEqual(try context.fetch(FetchDescriptor<Item>()).map(\.quantity).sorted(), [0, 2, 3])
        XCTAssertEqual(try context.fetch(FetchDescriptor<Bag>()).count, 2)
    }

    @MainActor
    func testBackupRoundTripIncludesZeroAndSeparateIdenticalRowsAndDoesNotReviveTrash() throws {
        let quantityZero = Item(name: "使用済み", quantity: 0)
        let duplicateA = Item(name: "同じ内容", quantity: 2, category: "waterDrink")
        let duplicateB = Item(name: "同じ内容", quantity: 2, category: "waterDrink")
        let trash = Item(name: "ゴミ箱", quantity: 9, deletedAt: Date())
        let file = try BackupJSONCodec.makeExportData(from: [quantityZero, duplicateA, duplicateB, trash])
        let context = try makeBackupContext()

        XCTAssertEqual(try restore(file, to: nil, in: context), 3)
        var restored = try context.fetch(FetchDescriptor<Item>())
        XCTAssertEqual(Set(restored.map(\.id)), Set([quantityZero.id, duplicateA.id, duplicateB.id]))
        XCTAssertEqual(restored.map(\.quantity).sorted(), [0, 2, 2])
        XCTAssertEqual(restored.map(\.quantity).reduce(0, +), 4)
        XCTAssertEqual(restored.first { $0.id == duplicateA.id }?.createdAt, duplicateA.createdAt)

        let changed = try XCTUnwrap(restored.first { $0.id == duplicateA.id })
        changed.quantity = 1
        try context.save()
        XCTAssertEqual(try restore(file, to: nil, in: context), 0)
        restored = try context.fetch(FetchDescriptor<Item>())
        XCTAssertEqual(restored.map(\.quantity).sorted(), [0, 1, 2])
    }

    @MainActor
    func testLegacyFieldsMultiplicityAndExistingUnassignedFallbackStillRestore() throws {
        let file = Data("""
            [
              {"name":"同じ内容","jan":"4900000000000","quantity":2,"expiryDate":"2031-5-7","bag_name":"玄関","createdAt":"external-note","itemID":"vendor-5"},
              {"name":"同じ内容","barcode":"4900000000000","quantity":2,"expiryDate":"2031-05-07","storageName":"玄関"},
              {"name":"使用済み","quantity":0}
            ]
            """.utf8)
        let context = try makeBackupContext()
        let family = Family(name: "既存のローカル世帯")
        let bag = Bag(name: "玄関")
        let identical = Item(name: "同じ内容", janCode: "4900000000000", quantity: 2,
                             expiryDate: BackupJSONCodec.makeDayFormatter().date(from: "2031-05-07"))
        identical.bag = bag
        context.insert(family)
        context.insert(bag)
        context.insert(identical)
        try context.save()

        XCTAssertEqual(try restore(file, to: family, in: context), 2)
        XCTAssertEqual(try restore(file, to: family, in: context), 0)
        let rows = InventoryStore.scopedItems(try context.fetch(FetchDescriptor<Item>()), family: family)
        XCTAssertEqual(rows.map(\.quantity).sorted(), [0, 2, 2])
        XCTAssertTrue(rows.allSatisfy { $0.family == nil })
        XCTAssertEqual(try context.fetch(FetchDescriptor<Bag>()).count, 1)
    }

    @MainActor
    func testUnestablishedSharedRestoreDoesNotHideOrSendUnassignedStock() throws {
        let context = try makeBackupContext()
        let pendingShare = Family(name: "準備中")
        pendingShare.cloudKitPendingSync = true
        let privateStock = Item(name: "端末の未所属在庫", quantity: 7)
        context.insert(pendingShare)
        context.insert(privateStock)
        try context.save()

        let data = Data("[{\"name\":\"復元候補\",\"quantity\":2}]".utf8)
        let rows = try BackupImportValidator.decodeAndValidate(data)
        XCTAssertThrowsError(try BackupRestoreService.prepareRestore(for: rows, targetFamily: pendingShare,
                                                                     includeExistingData: true, willSyncToCloudKit: true,
                                                                     in: context))
        XCTAssertNil(privateStock.family)
        XCTAssertEqual(try context.fetch(FetchDescriptor<Item>()).count, 1)
    }

    @MainActor
    func testVersionedRestoreToAnotherFamilyDoesNotReuseOrReplaceSourceID() throws {
        let context = try makeBackupContext()
        let home = Family(name: "元")
        let other = Family(name: "復元先")
        let row = Item(name: "水", quantity: 2)
        row.family = home
        context.insert(home)
        context.insert(other)
        context.insert(row)
        try context.save()

        let file = try BackupJSONCodec.makeExportData(from: [row])
        XCTAssertEqual(try restore(file, to: other, in: context), 1)
        XCTAssertEqual(try restore(file, to: other, in: context), 0)
        let all = try context.fetch(FetchDescriptor<Item>())
        XCTAssertEqual(all.count, 2)
        XCTAssertEqual(Set(all.map(\.id)).count, 2)
        XCTAssertEqual(all.first { $0.family?.id == home.id }?.id, row.id)
        XCTAssertEqual(all.first { $0.family?.id == other.id }?.quantity, 2)
    }

    func testVersionedCollisionIsNotSilentlyDroppedOrMerged() throws {
        let existing = Item(name: "既存在庫", quantity: 8)
        existing.createdAt = Date(timeIntervalSince1970: 1_700_000_000)
        let incoming = Item(name: "別商品", quantity: 2)
        incoming.id = existing.id
        incoming.createdAt = existing.createdAt.addingTimeInterval(5)
        let file = try BackupJSONCodec.makeExportData(from: [incoming])
        let payload = try BackupImportValidator.decodeAndValidate(file)
        XCTAssertThrowsError(try BackupRestorePlanner.plan(payload, existingAll: [existing], targetFamilyID: nil))
        XCTAssertEqual(existing.quantity, 8)
        XCTAssertThrowsError(try BackupJSONCodec.makeExportData(from: [existing, incoming]))
    }

}

final class FirstLaunchTutorialPresentationPolicyTests: XCTestCase {
    func testPresentsOnceAfterInitialLanguageSelection() {
        XCTAssertTrue(
            FirstLaunchTutorialPresentationPolicy.shouldPresentAutomatically(
                hasCompletedTutorial: false,
                hasCompletedInitialLanguageSelection: true,
                hasPresentedTutorial: false,
                isLanguageSelectionPresented: false,
                isTutorialPresented: false
            )
        )
    }

    func testDoesNotPresentAgainAfterTutorialWasShownAndClosed() {
        XCTAssertFalse(
            FirstLaunchTutorialPresentationPolicy.shouldPresentAutomatically(
                hasCompletedTutorial: false,
                hasCompletedInitialLanguageSelection: true,
                hasPresentedTutorial: true,
                isLanguageSelectionPresented: false,
                isTutorialPresented: false
            )
        )
    }

    func testDoesNotPresentBeforeInitialLanguageSelectionIsComplete() {
        XCTAssertFalse(
            FirstLaunchTutorialPresentationPolicy.shouldPresentAutomatically(
                hasCompletedTutorial: false,
                hasCompletedInitialLanguageSelection: false,
                hasPresentedTutorial: false,
                isLanguageSelectionPresented: false,
                isTutorialPresented: false
            )
        )
    }
}

final class AppDesignTests: XCTestCase {
    func testPreferenceSurvivesReloadAndUnknownValuesUseModernDesign() throws {
        let suite = "AppDesignTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        XCTAssertEqual(AppDesign.stored(in: defaults), .modern)
        defaults.set(AppDesign.legacy.rawValue, forKey: AppDesign.storageKey)
        XCTAssertEqual(AppDesign.stored(in: try XCTUnwrap(UserDefaults(suiteName: suite))), .legacy)
        defaults.set("unknown", forKey: AppDesign.storageKey)
        XCTAssertEqual(AppDesign.stored(in: defaults), .modern)
    }

    func testSwitchToLegacyClearsModernNavigationAndKeepsSettingsReachable() {
        let router = Router(design: .modern)
        router.homePath.append(Destination.bagList)
        router.stockPath.append(Destination.bagList)
        router.familyPath.append(Destination.familySetup)
        router.settingsPath.append(Destination.notificationSettings)
        router.present(.addItem())
        router.isTabBarHidden = true
        router.showStock(focusing: UUID())

        router.switchDesign(to: .legacy)

        XCTAssertEqual(router.design, .legacy)
        XCTAssertEqual(router.legacyPath.count, 1)
        XCTAssertEqual(router.path, router.legacyPath)
        XCTAssertTrue(router.homePath.isEmpty)
        XCTAssertTrue(router.stockPath.isEmpty)
        XCTAssertTrue(router.familyPath.isEmpty)
        XCTAssertTrue(router.settingsPath.isEmpty)
        XCTAssertNil(router.presentedSheet)
        XCTAssertNil(router.stockFocusRequest)
        XCTAssertFalse(router.isTabBarHidden)
        router.pop()
        XCTAssertTrue(router.path.isEmpty)
    }

    func testLegacyDestinationsUseTheSingleNavigationStack() {
        let router = Router(design: .legacy)
        router.push(.settings)
        router.push(.familySetup)
        router.push(.notificationSettings)
        XCTAssertEqual(router.legacyPath.count, 3)
        XCTAssertTrue(router.settingsPath.isEmpty)
        XCTAssertTrue(router.familyPath.isEmpty)
        router.popToRoot()
        XCTAssertTrue(router.legacyPath.isEmpty)
    }

    func testSwitchBackToModernOpensSettingsAndRestoresTabRouting() {
        let router = Router(design: .legacy)
        router.push(.settings)
        router.push(.notificationSettings)
        router.switchDesign(to: .modern)
        XCTAssertEqual(router.design, .modern)
        XCTAssertEqual(router.selectedTab, .settings)
        XCTAssertTrue(router.legacyPath.isEmpty)
        XCTAssertTrue(router.path.isEmpty)
        router.push(.bagList)
        XCTAssertEqual(router.settingsPath.count, 1)
        router.push(.familySetup)
        XCTAssertEqual(router.selectedTab, .family)
    }

    func testDesignLabelsExistInEverySupportedLanguage() throws {
        for language in AppLanguage.allCases where language != .system {
            let bundle = AppLocalization.bundle(for: language)
            let path = try XCTUnwrap(bundle.path(forResource: "Localizable", ofType: "strings"))
            let entries = try XCTUnwrap(NSDictionary(contentsOfFile: path) as? [String: String])
            for key in ["デザイン", "新デザイン", "旧デザイン"] {
                XCTAssertNotNil(entries[key], "Missing \(key) in \(language.rawValue)")
            }
        }
    }
}
