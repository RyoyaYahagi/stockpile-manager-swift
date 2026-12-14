import Foundation
import SwiftData
import Testing
@testable import Stockpile

@MainActor
struct RelayForegroundApprovalTests {

    private func makeIsolatedDefaults() -> UserDefaults {
        let suiteName = "com.stockpile.tests.relay.fg.\(UUID().uuidString)"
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

    private static func iso8601(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        return formatter.string(from: date)
    }

    private static func makePendingItem(
        id: String,
        type: RelayCapability = .bagAdd,
        payload: [String: RelayJSONValue] = ["name": .string("防災バッグ")],
        now: Date
    ) -> RelayPendingItem {
        RelayPendingItem(
            envelope: RelayCommandEnvelope(
                commandId: id,
                issuedAt: iso8601(now),
                origin: "ai-client",
                type: type.rawValue,
                payload: payload
            ),
            expiresAt: iso8601(now.addingTimeInterval(3600))
        )
    }

    private func makeFixture(
        apiClient: RelayAPIClientProtocol,
        biometricSucceeds: Bool = true,
        capability: RelayCapability = .bagAdd,
        permissionLevel: RelayPermissionLevel = .approvalRequired
    ) throws -> (RelayApprovalCoordinator, ModelContext) {
        let defaults = makeIsolatedDefaults()
        let secrets = InMemoryRelaySecretStore()
        let configStore = RelayConfigurationStore(
            userDefaults: defaults,
            secrets: secrets,
            keyPrefix: "test.cfg.\(UUID().uuidString)"
        )
        let permissionStore = RelayPermissionStore(
            userDefaults: defaults,
            keyPrefix: "test.perm.\(UUID().uuidString)"
        )
        let idempotencyStore = RelayIdempotencyStore(
            userDefaults: defaults,
            storageKey: "test.idem.\(UUID().uuidString)"
        )
        let auditLog = RelayAuditLogStore(
            userDefaults: defaults,
            storageKey: "test.audit.\(UUID().uuidString)"
        )

        let relayURL = URL(string: "https://relay.example.ts.net")!
        configStore.markPaired(relayURL: relayURL, tokenId: "tok-fg", authToken: "auth-fg")
        permissionStore.grantConsent()
        permissionStore.setLevel(permissionLevel, for: capability)

        let pusher = RelaySnapshotPusher(
            apiClient: apiClient,
            permissionStore: permissionStore,
            configStore: configStore
        )
        let coordinator = RelayApprovalCoordinator(
            apiClient: apiClient,
            permissionStore: permissionStore,
            configStore: configStore,
            snapshotPusher: pusher,
            idempotencyStore: idempotencyStore,
            auditLog: auditLog,
            biometricAuth: StubBiometricAuthenticator(shouldSucceed: biometricSucceeds)
        )
        let container = try makeInMemoryContainer()
        return (coordinator, ModelContext(container))
    }

    // MARK: - 1. Single-Flight & Coalescing

    @Test
    func singleFlightCoalescesConcurrentRefreshesAndClearsLoading() async throws {
        let now = Date(timeIntervalSince1970: 1_765_000_000)
        let pending = Self.makePendingItem(id: "cmd-sf-1", now: now)
        let mockAPI = ControlledRelayAPIClient()
        mockAPI.fetchHandler = { attempt in
            if attempt == 1 {
                try await Task.sleep(for: .milliseconds(80))
            }
            return [pending]
        }

        let (coordinator, context) = try makeFixture(apiClient: mockAPI)

        await withTaskGroup(of: Void.self) { group in
            group.addTask { @MainActor in
                await coordinator.refreshPendingCommands(
                    modelContext: context,
                    family: nil,
                    now: now,
                    trigger: .launch
                )
            }
            group.addTask { @MainActor in
                try? await Task.sleep(for: .milliseconds(10))
                await coordinator.refreshPendingCommands(
                    modelContext: context,
                    family: nil,
                    now: now,
                    trigger: .foregroundPoll
                )
            }
            group.addTask { @MainActor in
                try? await Task.sleep(for: .milliseconds(20))
                await coordinator.refreshPendingCommands(
                    modelContext: context,
                    family: nil,
                    now: now,
                    trigger: .manual
                )
            }
        }

        #expect(mockAPI.maxConcurrentFetches == 1)
        #expect(mockAPI.fetchCount <= 2)
        #expect(coordinator.isLoading == false)
        #expect(coordinator.pendingItems.map(\.id) == ["cmd-sf-1"])
    }

    // MARK: - 2. Early isLoading Release Before Snapshot Push

    @Test
    func clearsIsLoadingImmediatelyAfterFetchEvenWhilePushSnapshotDelays() async throws {
        let now = Date(timeIntervalSince1970: 1_765_000_000)
        let pending = Self.makePendingItem(id: "cmd-auto-push", type: .bagAdd, now: now)
        let mockAPI = ControlledRelayAPIClient()
        mockAPI.fetchHandler = { _ in
            [pending]
        }

        let pushStarted = AsyncGate()
        let releasePush = AsyncGate()
        mockAPI.pushSnapshotHandler = {
            await pushStarted.signal()
            await releasePush.wait()
        }

        let (coordinator, context) = try makeFixture(
            apiClient: mockAPI,
            capability: .bagAdd,
            permissionLevel: .allowed
        )

        let refreshTask = Task { @MainActor in
            await coordinator.refreshPendingCommands(
                modelContext: context,
                family: nil,
                now: now,
                trigger: .manual
            )
        }

        await pushStarted.wait()
        #expect(coordinator.isLoading == false)
        #expect(coordinator.pendingItems.isEmpty)

        await releasePush.signal()
        await refreshTask.value
        #expect(coordinator.isLoading == false)
    }

    // MARK: - 3. Timeout / Network Error & Retry Recovery

    @Test
    func timeoutErrorClearsLoadingSetsMessageAndRecoversOnRetry() async throws {
        let now = Date(timeIntervalSince1970: 1_765_000_000)
        let pending = Self.makePendingItem(id: "cmd-retry-ok", now: now)
        let mockAPI = ControlledRelayAPIClient()
        mockAPI.fetchHandler = { attempt in
            if attempt == 1 {
                throw RelayAPIError.network("The request timed out.")
            }
            return [pending]
        }

        let (coordinator, context) = try makeFixture(apiClient: mockAPI)

        await coordinator.refreshPendingCommands(
            modelContext: context,
            family: nil,
            now: now,
            trigger: .manual
        )
        #expect(coordinator.isLoading == false)
        #expect(coordinator.lastErrorMessage != nil)
        #expect(coordinator.pendingItems.isEmpty)

        await coordinator.refreshPendingCommands(
            modelContext: context,
            family: nil,
            now: now,
            trigger: .manual
        )
        #expect(coordinator.isLoading == false)
        #expect(coordinator.lastErrorMessage == nil)
        #expect(coordinator.pendingItems.map(\.id) == ["cmd-retry-ok"])
    }

    // MARK: - 4. cancelRefresh() & Immediate Retry

    @Test
    func cancelRefreshAbortsInFlightFetchAndAllowsImmediateRetry() async throws {
        let now = Date(timeIntervalSince1970: 1_765_000_000)
        let pending = Self.makePendingItem(id: "cmd-after-cancel", now: now)
        let mockAPI = ControlledRelayAPIClient()
        let firstFetchStarted = AsyncGate()

        mockAPI.fetchHandler = { attempt in
            if attempt == 1 {
                await firstFetchStarted.signal()
                try await Task.sleep(for: .seconds(30))
                return []
            }
            return [pending]
        }

        let (coordinator, context) = try makeFixture(apiClient: mockAPI)

        let stuckTask = Task { @MainActor in
            await coordinator.refreshPendingCommands(
                modelContext: context,
                family: nil,
                now: now,
                trigger: .manual
            )
        }

        await firstFetchStarted.wait()
        #expect(coordinator.isLoading == true)

        coordinator.cancelRefresh()
        #expect(coordinator.isLoading == false)

        await coordinator.refreshPendingCommands(
            modelContext: context,
            family: nil,
            now: now,
            trigger: .manual
        )
        await stuckTask.value

        #expect(coordinator.isLoading == false)
        #expect(coordinator.lastErrorMessage == nil)
        #expect(coordinator.pendingItems.map(\.id) == ["cmd-after-cancel"])
    }

    // MARK: - 5. State Epoch Prevents Ghost Resurrection

    @Test
    func stalePollResultDoesNotResurrectApprovedItemAfterStateEpochAdvance() async throws {
        let now = Date(timeIntervalSince1970: 1_765_000_000)
        let pending = Self.makePendingItem(id: "cmd-ghost-1", now: now)
        let mockAPI = ControlledRelayAPIClient()
        let secondPollStarted = AsyncGate()
        let releaseSecondPoll = AsyncGate()

        mockAPI.fetchHandler = { attempt in
            if attempt == 1 {
                return [pending]
            }
            await secondPollStarted.signal()
            await releaseSecondPoll.wait()
            return [pending]
        }

        let (coordinator, context) = try makeFixture(apiClient: mockAPI)

        await coordinator.refreshPendingCommands(
            modelContext: context,
            family: nil,
            now: now,
            trigger: .manual
        )
        #expect(coordinator.pendingItems.map(\.id) == ["cmd-ghost-1"])

        let stalePollTask = Task { @MainActor in
            await coordinator.refreshPendingCommands(
                modelContext: context,
                family: nil,
                now: now,
                trigger: .foregroundPoll
            )
        }

        await secondPollStarted.wait()

        let results = await coordinator.approve(
            commandIds: ["cmd-ghost-1"],
            modelContext: context,
            family: nil,
            now: now
        )
        #expect(results.count == 1)
        #expect(results[0].status == .applied)
        #expect(coordinator.pendingItems.isEmpty)

        await releaseSecondPoll.signal()
        await stalePollTask.value

        #expect(coordinator.pendingItems.isEmpty)
        #expect(coordinator.isLoading == false)
    }

    // MARK: - 6. Auto-Present Policy

    @Test
    func autoPresentPolicyEmitsOncePerNewCommandIdAndNeverRepromptsSameId() async throws {
        let now = Date(timeIntervalSince1970: 1_765_000_000)
        let item1 = Self.makePendingItem(id: "cmd-auto-1", now: now)
        let item2 = Self.makePendingItem(id: "cmd-auto-2", now: now)
        let item3 = Self.makePendingItem(id: "cmd-auto-3", now: now)

        let mockAPI = ControlledRelayAPIClient()
        mockAPI.fetchHandler = { attempt in
            switch attempt {
            case 1, 2:
                return [item1]
            case 3:
                return [item1, item2]
            default:
                return [item1, item2, item3]
            }
        }

        let (coordinator, context) = try makeFixture(apiClient: mockAPI)

        await coordinator.refreshPendingCommands(modelContext: context, family: nil, now: now, trigger: .foregroundPoll)
        #expect(coordinator.autoPresentRequest?.commandId == "cmd-auto-1")
        #expect(coordinator.consumeAutoPresentRequest() == "cmd-auto-1")
        #expect(coordinator.autoPresentRequest == nil)

        // 同一 ID のまま再取得しても再ポップアップしない
        await coordinator.refreshPendingCommands(modelContext: context, family: nil, now: now, trigger: .foregroundPoll)
        #expect(coordinator.autoPresentRequest == nil)

        // 新着 ID が増えたら新着 ID に対して1回発行
        await coordinator.refreshPendingCommands(modelContext: context, family: nil, now: now, trigger: .foregroundPoll)
        #expect(coordinator.autoPresentRequest?.commandId == "cmd-auto-2")
        #expect(coordinator.consumeAutoPresentRequest() == "cmd-auto-2")

        // 承認シート表示中に新着が来ても自動提示リクエストは発行せず、閉じた後も再ポップアップしない
        coordinator.markApprovalSheetPresented(commandId: "cmd-auto-2")
        await coordinator.refreshPendingCommands(modelContext: context, family: nil, now: now, trigger: .foregroundPoll)
        #expect(coordinator.autoPresentRequest == nil)

        coordinator.markApprovalSheetDismissed()
        await coordinator.refreshPendingCommands(modelContext: context, family: nil, now: now, trigger: .foregroundPoll)
        #expect(coordinator.autoPresentRequest == nil)
    }

    // MARK: - 7. RelayNotificationPayload

    @Test
    func relayNotificationPayloadClassifiesRelayAndRegularNotificationsAccurately() {
        #expect(RelayNotificationPayload.isRelayNotification(["commandId": "cmd-1"]) == true)
        #expect(RelayNotificationPayload.extractCommandId(from: ["commandId": " cmd-1 "]) == "cmd-1")

        #expect(RelayNotificationPayload.isRelayNotification(["relayCommandId": "cmd-2"]) == true)
        #expect(RelayNotificationPayload.extractCommandId(from: ["relayCommandId": "cmd-2"]) == "cmd-2")

        #expect(RelayNotificationPayload.isRelayNotification(["source": "mcp-thin-relay"]) == true)
        #expect(RelayNotificationPayload.extractCommandId(from: ["source": "mcp-thin-relay"]) == nil)

        let deepLinkWithId = ["deepLink": "stockpile://relay/approve?commandId=cmd-3"]
        #expect(RelayNotificationPayload.isRelayNotification(deepLinkWithId) == true)
        #expect(RelayNotificationPayload.extractCommandId(from: deepLinkWithId) == "cmd-3")

        let deepLinkWithoutId = ["deepLink": "stockpile://relay/approve"]
        #expect(RelayNotificationPayload.isRelayNotification(deepLinkWithoutId) == true)
        #expect(RelayNotificationPayload.extractCommandId(from: deepLinkWithoutId) == nil)

        let regularSingle: [AnyHashable: Any] = ["itemId": UUID().uuidString]
        let regularMulti: [AnyHashable: Any] = ["itemIds": [UUID().uuidString]]
        #expect(RelayNotificationPayload.isRelayNotification(regularSingle) == false)
        #expect(RelayNotificationPayload.extractCommandId(from: regularSingle) == nil)
        #expect(RelayNotificationPayload.isRelayNotification(regularMulti) == false)
    }

    // MARK: - 8. Router Deterministic Sheet Replacement

    @Test
    func routerPresentReplacingCurrentMaintainsApprovalInPlaceAndQueuesOtherSheets() async {
        let router = Router(design: .modern)

        router.presentReplacingCurrent(.relayApproval(commandId: "c1"))
        #expect(router.presentedSheet?.id == "relayApproval-c1")
        #expect(router.queuedSheetAfterDismiss == nil)

        // 承認シート表示中に別の承認通知が来ても閉じずにインプレース維持
        router.presentReplacingCurrent(.relayApproval(commandId: "c2"))
        #expect(router.presentedSheet?.id == "relayApproval-c1")
        #expect(router.queuedSheetAfterDismiss == nil)

        // 別シート表示中に承認シートが来たら現在シートを閉じて保留し、onDismiss で次ターン提示
        router.presentedSheet = .addBag
        router.presentReplacingCurrent(.relayApproval(commandId: "c3"))
        #expect(router.presentedSheet == nil)
        #expect(router.queuedSheetAfterDismiss?.id == "relayApproval-c3")

        router.handleSheetDismissed()
        await Task.yield()
        await Task.yield()
        #expect(router.presentedSheet?.id == "relayApproval-c3")
        #expect(router.queuedSheetAfterDismiss == nil)

        let setupA = Router.Sheet.relaySetup(
            relayURL: URL(string: "https://a.example.ts.net"),
            token: "tok-a",
            tokenId: nil
        )
        let setupB = Router.Sheet.relaySetup(
            relayURL: URL(string: "https://b.example.ts.net"),
            token: "tok-b",
            tokenId: nil
        )
        #expect(setupA.id != setupB.id)
    }
}

// MARK: - Test Helpers

private actor AsyncGate {
    private var signaled = false
    private var continuations: [CheckedContinuation<Void, Never>] = []

    func signal() {
        signaled = true
        let pending = continuations
        continuations.removeAll()
        for continuation in pending {
            continuation.resume()
        }
    }

    func wait() async {
        if signaled { return }
        await withCheckedContinuation { continuation in
            continuations.append(continuation)
        }
    }
}

private final class ControlledRelayAPIClient: RelayAPIClientProtocol, @unchecked Sendable {
    private let lock = NSLock()
    private var _fetchCount = 0
    private var _currentConcurrentFetches = 0
    private var _maxConcurrentFetches = 0

    var fetchHandler: (@Sendable (Int) async throws -> [RelayPendingItem])?
    var pushSnapshotHandler: (@Sendable () async throws -> Void)?

    var fetchCount: Int {
        lock.withLock { _fetchCount }
    }

    var maxConcurrentFetches: Int {
        lock.withLock { _maxConcurrentFetches }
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
    ) async throws {}

    func pushSnapshot(baseURL: URL, authToken: String?, data: Data) async throws {
        if let pushSnapshotHandler {
            try await pushSnapshotHandler()
        }
    }

    func fetchPendingCommands(baseURL: URL, authToken: String?) async throws -> [RelayPendingItem] {
        let attempt: Int = lock.withLock {
            _fetchCount += 1
            _currentConcurrentFetches += 1
            if _currentConcurrentFetches > _maxConcurrentFetches {
                _maxConcurrentFetches = _currentConcurrentFetches
            }
            return _fetchCount
        }
        defer {
            lock.withLock {
                _currentConcurrentFetches -= 1
            }
        }
        if let fetchHandler {
            return try await fetchHandler(attempt)
        }
        return []
    }

    func submitCommandResult(baseURL: URL, authToken: String?, result: RelayCommandResult) async throws {}

    func submitBatchResults(baseURL: URL, authToken: String?, results: [RelayCommandResult]) async throws {}

    func deleteRelayData(baseURL: URL, authToken: String?) async throws {}
}
