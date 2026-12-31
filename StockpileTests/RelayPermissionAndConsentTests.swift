import Foundation
import SwiftData
import Testing
@testable import Stockpile

@MainActor
struct RelayPermissionAndConsentTests {

    private func makeIsolatedDefaults() -> UserDefaults {
        let suiteName = "com.stockpile.tests.relay.perm.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        return defaults
    }

    private func makeInMemoryContainer() throws -> ModelContainer {
        let config = ModelConfiguration(isStoredInMemoryOnly: true, cloudKitDatabase: .none)
        return try ModelContainer(
            for: Family.self,
            User.self,
            Bag.self,
            Item.self,
            CustomCategory.self,
            CloudKitDeletionMarker.self,
            NotificationSettings.self,
            configurations: config
        )
    }

    private func makeISO8601(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        return formatter.string(from: date)
    }

    @Test
    func emergencyStopRejectsLegacySendAndInvalidatesDebounceAcrossRestartAndResume() throws {
        let defaults = makeIsolatedDefaults()
        let key = "test.perm.legacy.sendgate"
        var cancellations = 0
        let store = RelayPermissionStore(userDefaults: defaults, keyPrefix: key,
                                         onEmergencyStop: { cancellations += 1 })
        let pending = try #require(LegacySnapshotSendGate.begin(using: store))
        try LegacySnapshotSendGate.require(pending, using: store)

        store.setKillSwitch(true)
        #expect(cancellations == 1)
        #expect(LegacySnapshotSendGate.begin(using: store) == nil)
        #expect(throws: LegacySnapshotSendGate.Stop.self) {
            try LegacySnapshotSendGate.require(pending, using: store)
        }
        let restarted = RelayPermissionStore(userDefaults: defaults, keyPrefix: key)
        #expect(LegacySnapshotSendGate.begin(using: restarted) == nil)
        #expect(!SnapshotAutoUploadPolicy.shouldUpload(killSwitchEnabled: true, isLinkEnabled: true,
                                                     isAutoUploadEnabled: true,
                                                     endpoint: URL(string: "https://example.invalid/"),
                                                     hasWriteToken: true, fingerprint: "changed",
                                                     lastUploadedFingerprint: nil))

        store.setKillSwitch(false)
        #expect(throws: LegacySnapshotSendGate.Stop.self) {
            try LegacySnapshotSendGate.require(pending, using: store)
        }
        let fresh = try #require(LegacySnapshotSendGate.begin(using: store))
        try LegacySnapshotSendGate.require(fresh, using: store)
    }

    @Test
    func allFifteenCapabilitiesDefaultToDenied() {
        let defaults = makeIsolatedDefaults()
        let store = RelayPermissionStore(userDefaults: defaults, keyPrefix: "test.perm.default")

        #expect(RelayCapability.allCases.count == 15)
        #expect(store.consentEnabled == false)
        #expect(store.killSwitchEnabled == false)
        #expect(store.enabledCapabilitiesCount == 0)

        for capability in RelayCapability.allCases {
            #expect(store.level(for: capability) == .denied)
            #expect(store.effectiveLevel(for: capability) == .denied)
        }
    }

    @Test
    func destructiveCapabilitiesClampAllowedToApprovalRequired() {
        let defaults = makeIsolatedDefaults()
        let store = RelayPermissionStore(userDefaults: defaults, keyPrefix: "test.perm.d1")
        store.grantConsent()

        let destructive: [RelayCapability] = [.itemDelete, .bagDelete, .categoryDelete]
        for capability in destructive {
            let result = store.setLevel(.allowed, for: capability)
            #expect(result == .approvalRequired)
            #expect(store.level(for: capability) == .approvalRequired)
            #expect(store.effectiveLevel(for: capability) == .approvalRequired)
        }
    }

    @Test
    func readCapabilitiesClampApprovalRequiredToDenied() {
        let defaults = makeIsolatedDefaults()
        let store = RelayPermissionStore(userDefaults: defaults, keyPrefix: "test.perm.readclamp")
        store.grantConsent()

        let reads: [RelayCapability] = [.readStatus, .readItems, .readExpiring, .readRestock, .readGet]
        #expect(reads.count == 5)

        for capability in reads {
            let result = store.setLevel(.approvalRequired, for: capability)
            #expect(result == .denied)
            #expect(store.level(for: capability) == .denied)
            #expect(store.effectiveLevel(for: capability) == .denied)
        }
    }

    @Test
    func consentOffForcesEffectiveLevelToDeniedEvenWhenAllowed() {
        let defaults = makeIsolatedDefaults()
        let store = RelayPermissionStore(userDefaults: defaults, keyPrefix: "test.perm.consent")

        store.setLevel(.allowed, for: .readItems)
        store.setLevel(.allowed, for: .itemAdd)
        store.setLevel(.approvalRequired, for: .itemDelete)

        #expect(store.consentEnabled == false)
        #expect(store.level(for: .readItems) == .allowed)
        #expect(store.effectiveLevel(for: .readItems) == .denied)
        #expect(store.effectiveLevel(for: .itemAdd) == .denied)
        #expect(store.effectiveLevel(for: .itemDelete) == .denied)
        #expect(store.enabledCapabilitiesCount == 0)

        store.grantConsent()
        #expect(store.effectiveLevel(for: .readItems) == .allowed)
        #expect(store.effectiveLevel(for: .itemAdd) == .allowed)
        #expect(store.effectiveLevel(for: .itemDelete) == .approvalRequired)
        #expect(store.enabledCapabilitiesCount == 3)
    }

    @Test
    func killSwitchDeniesAllAndWritesBackPendingCommands() async throws {
        let defaults = makeIsolatedDefaults()
        let secrets = InMemoryRelaySecretStore()
        let configStore = RelayConfigurationStore(
            userDefaults: defaults,
            secrets: secrets,
            keyPrefix: "test.cfg.killswitch"
        )
        let permissionStore = RelayPermissionStore(
            userDefaults: defaults,
            keyPrefix: "test.perm.killswitch"
        )
        let idempotencyStore = RelayIdempotencyStore(
            userDefaults: defaults,
            storageKey: "test.idem.killswitch"
        )
        let auditLog = RelayAuditLogStore(
            userDefaults: defaults,
            storageKey: "test.audit.killswitch"
        )

        let relayURL = URL(string: "https://relay.example.ts.net")!
        configStore.markPaired(relayURL: relayURL, tokenId: "tok-1", authToken: "secret-auth")
        permissionStore.grantConsent()
        permissionStore.setLevel(.approvalRequired, for: .itemAdd)
        permissionStore.setLevel(.allowed, for: .readItems)

        let now = Date(timeIntervalSince1970: 1_765_000_000)
        let pending1 = RelayPendingItem(
            envelope: RelayCommandEnvelope(
                commandId: "cmd-ks-1",
                issuedAt: makeISO8601(now),
                origin: "ai-client",
                type: RelayCapability.itemAdd.rawValue,
                payload: ["name": .string("水"), "quantity": .int(2)]
            ),
            expiresAt: makeISO8601(now.addingTimeInterval(3600))
        )
        let pending2 = RelayPendingItem(
            envelope: RelayCommandEnvelope(
                commandId: "cmd-ks-2",
                issuedAt: makeISO8601(now),
                origin: "ai-client",
                type: RelayCapability.itemAdd.rawValue,
                payload: ["name": .string("缶詰"), "quantity": .int(3)]
            ),
            expiresAt: makeISO8601(now.addingTimeInterval(3600))
        )

        let mockAPI = MockRelayAPIClientForPermTests()
        mockAPI.pendingToReturn = [pending1, pending2]

        let pusher = RelaySnapshotPusher(
            apiClient: mockAPI,
            permissionStore: permissionStore,
            configStore: configStore
        )
        let coordinator = RelayApprovalCoordinator(
            apiClient: mockAPI,
            permissionStore: permissionStore,
            configStore: configStore,
            snapshotPusher: pusher,
            idempotencyStore: idempotencyStore,
            auditLog: auditLog,
            biometricAuth: StubBiometricAuthenticator(shouldSucceed: true)
        )

        let container = try makeInMemoryContainer()
        let context = ModelContext(container)
        await coordinator.refreshPendingCommands(modelContext: context, family: nil, now: now)
        #expect(coordinator.pendingItems.count == 2)

        // キルスイッチ ON
        permissionStore.setKillSwitch(true)
        for capability in RelayCapability.allCases {
            #expect(permissionStore.effectiveLevel(for: capability) == .denied)
        }

        await coordinator.handleKillSwitchActivated(now: now)

        #expect(coordinator.pendingItems.isEmpty)
        let submitted = mockAPI.allSubmittedResults
        #expect(submitted.count == 2)
        #expect(Set(submitted.map(\.commandId)) == Set(["cmd-ks-1", "cmd-ks-2"]))
        for result in submitted {
            #expect(result.status == .denied)
            #expect(result.error?.code == .PERMISSION_DENIED)
        }
        #expect(mockAPI.syncedPermissionsHistory.last?.killSwitch == true)
    }

    @Test
    func revokeConsentDeletesRelayDataResetsStateAndStopsFutureSnapshotPushes() async throws {
        let defaults = makeIsolatedDefaults()
        let secrets = InMemoryRelaySecretStore()
        let configStore = RelayConfigurationStore(
            userDefaults: defaults,
            secrets: secrets,
            keyPrefix: "test.cfg.revoke"
        )
        let permissionStore = RelayPermissionStore(
            userDefaults: defaults,
            keyPrefix: "test.perm.revoke"
        )
        let idempotencyStore = RelayIdempotencyStore(
            userDefaults: defaults,
            storageKey: "test.idem.revoke"
        )
        let auditLog = RelayAuditLogStore(
            userDefaults: defaults,
            storageKey: "test.audit.revoke"
        )

        let relayURL = URL(string: "https://relay.example.ts.net")!
        configStore.markPaired(relayURL: relayURL, tokenId: "tok-revoke", authToken: "auth-revoke")
        permissionStore.grantConsent()
        permissionStore.setLevel(.allowed, for: .readStatus)
        permissionStore.setLevel(.allowed, for: .itemAdd)

        let mockAPI = MockRelayAPIClientForPermTests()
        let pusher = RelaySnapshotPusher(
            apiClient: mockAPI,
            permissionStore: permissionStore,
            configStore: configStore
        )
        let coordinator = RelayApprovalCoordinator(
            apiClient: mockAPI,
            permissionStore: permissionStore,
            configStore: configStore,
            snapshotPusher: pusher,
            idempotencyStore: idempotencyStore,
            auditLog: auditLog,
            biometricAuth: StubBiometricAuthenticator(shouldSucceed: true)
        )

        try await coordinator.revokeConsentAndDeleteRelayData()

        #expect(mockAPI.deleteRelayDataCallCount == 1)
        #expect(permissionStore.consentEnabled == false)
        for capability in RelayCapability.allCases {
            #expect(permissionStore.level(for: capability) == .denied)
            #expect(permissionStore.effectiveLevel(for: capability) == .denied)
        }
        #expect(configStore.isPaired == false)
        #expect(configStore.pairedTokenId == nil)
        #expect(configStore.readAuthToken() == nil)
        #expect(configStore.lastSnapshotFingerprint == nil)
        #expect(coordinator.pendingItems.isEmpty)

        // 同意撤回後のスナップショット送信は force: true でも停止される
        let item = Item(name: "水 2L", quantity: 6)
        let pushResult = await pusher.pushIfNeeded(
            items: [item],
            bags: [],
            categories: [],
            familyName: "テスト家",
            force: true
        )
        #expect(pushResult == .skipped)
        #expect(mockAPI.pushSnapshotCallCount == 0)
    }
}

// MARK: - Test Double

private final class MockRelayAPIClientForPermTests: RelayAPIClientProtocol, @unchecked Sendable {
    struct SyncPermissionsCall {
        let consentEnabled: Bool
        let killSwitch: Bool
        let permissions: [String: String]
    }

    private let lock = NSLock()
    var pendingToReturn: [RelayPendingItem] = []
    private(set) var singleSubmittedResults: [RelayCommandResult] = []
    private(set) var batchSubmittedResults: [[RelayCommandResult]] = []
    private(set) var syncedPermissionsHistory: [SyncPermissionsCall] = []
    private(set) var deleteRelayDataCallCount = 0
    private(set) var pushSnapshotCallCount = 0

    var allSubmittedResults: [RelayCommandResult] {
        lock.lock()
        defer { lock.unlock() }
        return singleSubmittedResults + batchSubmittedResults.flatMap { $0 }
    }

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
    ) async throws {
        lock.withLock {
            syncedPermissionsHistory.append(
                SyncPermissionsCall(
                    consentEnabled: consentEnabled,
                    killSwitch: killSwitch,
                    permissions: permissions
                )
            )
        }
    }

    func pushSnapshot(baseURL: URL, authToken: String?, data: Data) async throws {
        lock.withLock {
            pushSnapshotCallCount += 1
        }
    }

    func fetchPendingCommands(baseURL: URL, authToken: String?) async throws -> [RelayPendingItem] {
        lock.withLock {
            pendingToReturn
        }
    }

    func submitCommandResult(baseURL: URL, authToken: String?, result: RelayCommandResult) async throws {
        lock.withLock {
            singleSubmittedResults.append(result)
        }
    }

    func submitBatchResults(baseURL: URL, authToken: String?, results: [RelayCommandResult]) async throws {
        lock.withLock {
            batchSubmittedResults.append(results)
        }
    }

    func deleteRelayData(baseURL: URL, authToken: String?) async throws {
        lock.withLock {
            deleteRelayDataCallCount += 1
        }
    }
}
