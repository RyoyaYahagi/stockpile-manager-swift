import Foundation
import SwiftData
import Testing
@testable import Stockpile

@MainActor
struct RelaySnapshotAndDeepLinkTests {

    private func makeIsolatedDefaults() -> UserDefaults {
        let suiteName = "com.stockpile.tests.relay.snapshot.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        return defaults
    }

    // MARK: - RelaySnapshotBuilder

    @Test
    func snapshotBuilderIncludesActiveEntitiesAndExcludesSoftDeletedOnes() throws {
        let now = Date(timeIntervalSince1970: 1_765_000_000)

        let activeBag = Bag(name: "玄関バッグ")
        activeBag.markUpdated(at: now)

        let deletedBag = Bag(name: "削除済みバッグ")
        TrashRetentionService.moveToTrash(deletedBag, now: now)

        let activeCategory = CustomCategory(name: "ベビー用品", icon: "figure.and.child.holdinghands")
        activeCategory.markUpdated(at: now)

        let deletedCategory = CustomCategory(name: "削除済みジャンル", icon: "trash")
        TrashRetentionService.moveToTrash(deletedCategory, now: now)

        let activeItem = Item(name: "保存水 2L", janCode: "4901777018686", quantity: 12)
        activeItem.bag = activeBag
        activeItem.customCategoryId = activeCategory.id
        activeItem.markUpdated(at: now)

        let deletedItem = Item(name: "古い缶詰", quantity: 1)
        TrashRetentionService.moveToTrash(deletedItem, now: now)

        let snapshot = try RelaySnapshotBuilder.makeSnapshot(
            items: [activeItem, deletedItem],
            bags: [activeBag, deletedBag],
            categories: [activeCategory, deletedCategory],
            familyName: "テスト家",
            generatedAt: now
        )

        #expect(snapshot.schemaVersion == 2)
        #expect(snapshot.source == "ios-app")
        #expect(snapshot.generatedAt == "2025-12-06T05:46:40Z")
        #expect(snapshot.revision.count == 16)
        #expect(snapshot.familyName == "テスト家")

        #expect(snapshot.items.count == 1)
        #expect(snapshot.items[0].id == activeItem.id.uuidString)
        #expect(snapshot.items[0].name == "保存水 2L")
        #expect(snapshot.items[0].quantity == 12)
        #expect(snapshot.items[0].bagId == activeBag.id.uuidString)
        #expect(snapshot.items[0].bagName == "玄関バッグ")
        #expect(snapshot.items[0].customCategoryId == activeCategory.id.uuidString)

        #expect(snapshot.bags.count == 1)
        #expect(snapshot.bags[0].id == activeBag.id.uuidString)
        #expect(snapshot.bags[0].name == "玄関バッグ")

        #expect(snapshot.categories.count == 1)
        #expect(snapshot.categories[0].id == activeCategory.id.uuidString)
        #expect(snapshot.categories[0].name == "ベビー用品")
        #expect(snapshot.categories[0].icon == "figure.and.child.holdinghands")
    }

    // MARK: - RelaySnapshotPushPolicy

    @Test
    func snapshotPushPolicyFailsClosedWhenConsentOffOrKillSwitchOnEvenIfForced() {
        let validURL = URL(string: "https://relay.example.ts.net")!

        // 同意 OFF -> force: true でも false
        #expect(
            RelaySnapshotPushPolicy.shouldPush(
                consentEnabled: false,
                killSwitchEnabled: false,
                isPaired: true,
                baseURL: validURL,
                fingerprint: "fp-1",
                lastPushedFingerprint: nil,
                force: true
            ) == false
        )

        // キルスイッチ ON -> force: true でも false
        #expect(
            RelaySnapshotPushPolicy.shouldPush(
                consentEnabled: true,
                killSwitchEnabled: true,
                isPaired: true,
                baseURL: validURL,
                fingerprint: "fp-1",
                lastPushedFingerprint: nil,
                force: true
            ) == false
        )

        // 未ペアリング / URL 未設定 -> false
        #expect(
            RelaySnapshotPushPolicy.shouldPush(
                consentEnabled: true,
                killSwitchEnabled: false,
                isPaired: false,
                baseURL: validURL,
                fingerprint: "fp-1",
                lastPushedFingerprint: nil,
                force: true
            ) == false
        )
        #expect(
            RelaySnapshotPushPolicy.shouldPush(
                consentEnabled: true,
                killSwitchEnabled: false,
                isPaired: true,
                baseURL: nil,
                fingerprint: "fp-1",
                lastPushedFingerprint: nil,
                force: true
            ) == false
        )

        // 全条件を満たす場合
        #expect(
            RelaySnapshotPushPolicy.shouldPush(
                consentEnabled: true,
                killSwitchEnabled: false,
                isPaired: true,
                baseURL: validURL,
                fingerprint: "fp-1",
                lastPushedFingerprint: "fp-1",
                force: false
            ) == false
        )
        #expect(
            RelaySnapshotPushPolicy.shouldPush(
                consentEnabled: true,
                killSwitchEnabled: false,
                isPaired: true,
                baseURL: validURL,
                fingerprint: "fp-1",
                lastPushedFingerprint: "fp-1",
                force: true
            ) == true
        )
        #expect(
            RelaySnapshotPushPolicy.shouldPush(
                consentEnabled: true,
                killSwitchEnabled: false,
                isPaired: true,
                baseURL: validURL,
                fingerprint: "fp-2",
                lastPushedFingerprint: "fp-1",
                force: false
            ) == true
        )
    }

    // MARK: - RelaySnapshotPusher

    @Test
    func snapshotPusherDoesNotTransmitWhenConsentOffAndDeduplicatesUnchangedSnapshots() async {
        let defaults = makeIsolatedDefaults()
        let secrets = InMemoryRelaySecretStore()
        let configStore = RelayConfigurationStore(
            userDefaults: defaults,
            secrets: secrets,
            keyPrefix: "test.cfg.pusher"
        )
        let permissionStore = RelayPermissionStore(
            userDefaults: defaults,
            keyPrefix: "test.perm.pusher"
        )
        let mockAPI = MockRelayAPIClientForSnapshotTests()
        let pusher = RelaySnapshotPusher(
            apiClient: mockAPI,
            permissionStore: permissionStore,
            configStore: configStore
        )

        let relayURL = URL(string: "https://relay.example.ts.net")!
        configStore.markPaired(relayURL: relayURL, tokenId: "tok-push", authToken: "auth-push")

        let item = Item(name: "レトルトカレー", quantity: 4)

        // 1. 同意 OFF -> 一切通信しない
        let skippedWhenNoConsent = await pusher.pushIfNeeded(
            items: [item],
            bags: [],
            categories: [],
            familyName: "テスト家",
            force: true
        )
        #expect(skippedWhenNoConsent == .skipped)
        #expect(mockAPI.pushedPayloads.isEmpty)

        // 2. 同意 ON かつ初回（変更あり） -> プッシュ実行
        permissionStore.grantConsent()
        let firstPush = await pusher.pushIfNeeded(
            items: [item],
            bags: [],
            categories: [],
            familyName: "テスト家",
            force: false
        )
        if case .pushed(let itemCount, let revision) = firstPush {
            #expect(itemCount == 1)
            #expect(!revision.isEmpty)
        } else {
            Issue.record("Expected .pushed, got \(firstPush)")
        }
        #expect(mockAPI.pushedPayloads.count == 1)

        // 3. 変更なし -> スキップされ通信しない
        let secondPush = await pusher.pushIfNeeded(
            items: [item],
            bags: [],
            categories: [],
            familyName: "テスト家",
            force: false
        )
        #expect(secondPush == .skipped)
        #expect(mockAPI.pushedPayloads.count == 1)

        // 4. 内容変更あり -> 再プッシュされる
        item.quantity = 6
        let thirdPush = await pusher.pushIfNeeded(
            items: [item],
            bags: [],
            categories: [],
            familyName: "テスト家",
            force: false
        )
        if case .pushed(let itemCount, _) = thirdPush {
            #expect(itemCount == 1)
        } else {
            Issue.record("Expected .pushed after mutation, got \(thirdPush)")
        }
        #expect(mockAPI.pushedPayloads.count == 2)
    }

    // MARK: - RelayDeepLink

    @Test
    func deepLinkParsesValidPairAndApproveURLsAndRejectsInvalidOnes() throws {
        // 正常: pair
        let pairURL = try #require(
            URL(string: "stockpile://pair?relay=https%3A%2F%2Frelay.example.ts.net&token=tok_secret_123&tokenId=tid-42")
        )
        let parsedPair = RelayDeepLink.parse(pairURL)
        #expect(
            parsedPair == .pair(
                relayURL: URL(string: "https://relay.example.ts.net")!,
                token: "tok_secret_123",
                tokenId: "tid-42"
            )
        )

        // 正常: relay/approve?commandId=...
        let approveURL = try #require(URL(string: "stockpile://relay/approve?commandId=cmd-99"))
        #expect(RelayDeepLink.parse(approveURL) == .approve(commandId: "cmd-99"))

        // 正常: approve?commandId=... & commandId 省略
        let shortApproveURL = try #require(URL(string: "stockpile://approve?commandId=cmd-100"))
        #expect(RelayDeepLink.parse(shortApproveURL) == .approve(commandId: "cmd-100"))
        let approveNoId = try #require(URL(string: "stockpile://relay/approve"))
        #expect(RelayDeepLink.parse(approveNoId) == .approve(commandId: nil))

        // 拒否: 不正スキーム
        let wrongScheme = try #require(
            URL(string: "https://pair?relay=https%3A%2F%2Frelay.example.ts.net&token=abc")
        )
        #expect(RelayDeepLink.parse(wrongScheme) == nil)

        // 拒否: userinfo 付きリレー URL
        let userinfoRelay = try #require(
            URL(string: "stockpile://pair?relay=https%3A%2F%2Fuser%3Apass%40relay.example.ts.net&token=abc")
        )
        #expect(RelayDeepLink.parse(userinfoRelay) == nil)

        // 拒否: http/https 以外のリレー URL
        let ftpRelay = try #require(
            URL(string: "stockpile://pair?relay=ftp%3A%2F%2Frelay.example.ts.net&token=abc")
        )
        #expect(RelayDeepLink.parse(ftpRelay) == nil)

        // 拒否: 空トークン
        let emptyToken = try #require(
            URL(string: "stockpile://pair?relay=https%3A%2F%2Frelay.example.ts.net&token=")
        )
        #expect(RelayDeepLink.parse(emptyToken) == nil)
    }
}

// MARK: - Test Double

private final class MockRelayAPIClientForSnapshotTests: RelayAPIClientProtocol, @unchecked Sendable {
    private let lock = NSLock()
    private(set) var pushedPayloads: [Data] = []

    func checkDiagnostics(baseURL: URL, authToken: String?) async throws -> RelayDiagnosticsResponse {
        RelayDiagnosticsResponse(ok: true)
    }

    func redeemPairing(
        baseURL: URL,
        token: String,
        enableConsent: Bool,
        authToken: String?
    ) async throws -> RelayPairingRedeemResponse {
        RelayPairingRedeemResponse(
            ok: true,
            app: "stockpile",
            tokenId: "tok-mock",
            relayUrl: baseURL.absoluteString,
            redeemedAt: "2026-12-11T00:00:00Z",
            consentEnabled: enableConsent
        )
    }

    func syncPermissions(
        baseURL: URL,
        authToken: String?,
        consentEnabled: Bool,
        killSwitch: Bool,
        permissions: [String: String]
    ) async throws {}

    func pushSnapshot(baseURL: URL, authToken: String?, data: Data) async throws {
        lock.lock()
        defer { lock.unlock() }
        pushedPayloads.append(data)
    }

    func fetchPendingCommands(baseURL: URL, authToken: String?) async throws -> [RelayPendingItem] {
        []
    }

    func submitCommandResult(baseURL: URL, authToken: String?, result: RelayCommandResult) async throws {}
    func submitBatchResults(baseURL: URL, authToken: String?, results: [RelayCommandResult]) async throws {}
    func deleteRelayData(baseURL: URL, authToken: String?) async throws {}
}
