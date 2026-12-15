import Foundation
import Observation
import SwiftData

@MainActor
@Observable
final class RelayApprovalCoordinator {
    enum RefreshTrigger: Sendable, Equatable {
        case launch
        case foregroundResume
        case foregroundPoll
        case foregroundNotification(commandId: String?)
        case remoteNotification
        case manual

        fileprivate var priority: Int {
            switch self {
            case .manual: return 60
            case .foregroundNotification: return 50
            case .remoteNotification: return 40
            case .foregroundResume: return 30
            case .launch: return 20
            case .foregroundPoll: return 10
            }
        }

        fileprivate var commandId: String? {
            if case .foregroundNotification(let commandId) = self {
                return commandId
            }
            return nil
        }
    }

    struct AutoPresentRequest: Equatable, Sendable {
        let id: UUID
        let commandId: String?
    }

    static let shared = RelayApprovalCoordinator()

    private(set) var pendingItems: [RelayPendingItem] = []
    private(set) var isLoading = false
    private(set) var lastErrorMessage: String?
    private(set) var activeCommandId: String?
    private(set) var autoPresentRequest: AutoPresentRequest?
    var isApprovalSheetPresented: Bool = false

    @ObservationIgnored private let apiClient: RelayAPIClientProtocol
    @ObservationIgnored private let permissionStore: RelayPermissionStore
    @ObservationIgnored private let configStore: RelayConfigurationStore
    @ObservationIgnored private let snapshotPusher: RelaySnapshotPusher
    @ObservationIgnored private let idempotencyStore: RelayIdempotencyStore
    @ObservationIgnored private let auditLog: RelayAuditLogStore
    @ObservationIgnored private let biometricAuth: RelayBiometricAuthenticating

    @ObservationIgnored private var inFlightRefreshTask: Task<Void, Never>?
    @ObservationIgnored private var inFlightRefreshToken: UUID?
    @ObservationIgnored private var pendingCoalescedTrigger: RefreshTrigger?
    @ObservationIgnored private var pendingCoalescedContext: (modelContext: ModelContext, family: Family?, now: Date)?
    @ObservationIgnored private var stateEpoch: UInt64 = 0
    @ObservationIgnored private var isMutatingOrAuthenticating = false
    @ObservationIgnored private var autoPromptedCommandIds: Set<String> = []

    init(
        apiClient: RelayAPIClientProtocol = RelayAPIClient(),
        permissionStore: RelayPermissionStore = .shared,
        configStore: RelayConfigurationStore = .shared,
        snapshotPusher: RelaySnapshotPusher = .shared,
        idempotencyStore: RelayIdempotencyStore = .shared,
        auditLog: RelayAuditLogStore = .shared,
        biometricAuth: RelayBiometricAuthenticating = RelayBiometricAuthenticator()
    ) {
        self.apiClient = apiClient
        self.permissionStore = permissionStore
        self.configStore = configStore
        self.snapshotPusher = snapshotPusher
        self.idempotencyStore = idempotencyStore
        self.auditLog = auditLog
        self.biometricAuth = biometricAuth
    }

    // MARK: - Refresh & Dispatch

    func refreshPendingCommands(
        modelContext: ModelContext,
        family: Family?,
        now: Date = Date(),
        trigger: RefreshTrigger = .manual
    ) async {
        // 承認・却下や生体認証中に定期ポーリングが割り込んで状態が揺れないようにスキップする
        if trigger == .foregroundPoll && isMutatingOrAuthenticating {
            return
        }

        if let existingTask = inFlightRefreshTask {
            coalesceTrigger(trigger, modelContext: modelContext, family: family, now: now)
            await existingTask.value
            return
        }

        let runToken = UUID()
        inFlightRefreshToken = runToken

        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            var currentTrigger: RefreshTrigger? = trigger
            var currentContext = (modelContext: modelContext, family: family, now: now)

            while let activeTrigger = currentTrigger {
                guard !Task.isCancelled, self.inFlightRefreshToken == runToken else { break }
                await self.performSingleRefresh(
                    modelContext: currentContext.modelContext,
                    family: currentContext.family,
                    now: currentContext.now,
                    trigger: activeTrigger,
                    runToken: runToken
                )
                guard !Task.isCancelled, self.inFlightRefreshToken == runToken else { break }

                if let nextTrigger = self.pendingCoalescedTrigger,
                   let nextContext = self.pendingCoalescedContext {
                    self.pendingCoalescedTrigger = nil
                    self.pendingCoalescedContext = nil
                    currentTrigger = nextTrigger
                    currentContext = nextContext
                } else {
                    currentTrigger = nil
                }
            }

            if self.inFlightRefreshToken == runToken {
                self.inFlightRefreshTask = nil
                self.inFlightRefreshToken = nil
                if !self.isMutatingOrAuthenticating {
                    self.isLoading = false
                }
            }
        }

        inFlightRefreshTask = task
        await task.value
    }

    func cancelRefresh() {
        pendingCoalescedTrigger = nil
        pendingCoalescedContext = nil
        inFlightRefreshToken = nil
        inFlightRefreshTask?.cancel()
        inFlightRefreshTask = nil
        isLoading = false
    }

    private func coalesceTrigger(
        _ incoming: RefreshTrigger,
        modelContext: ModelContext,
        family: Family?,
        now: Date
    ) {
        if let existing = pendingCoalescedTrigger {
            if incoming.priority >= existing.priority {
                pendingCoalescedTrigger = incoming
                pendingCoalescedContext = (modelContext: modelContext, family: family, now: now)
            }
        } else {
            pendingCoalescedTrigger = incoming
            pendingCoalescedContext = (modelContext: modelContext, family: family, now: now)
        }
    }

    private func performSingleRefresh(
        modelContext: ModelContext,
        family: Family?,
        now: Date,
        trigger: RefreshTrigger,
        runToken: UUID
    ) async {
        if trigger == .foregroundPoll && isMutatingOrAuthenticating {
            return
        }

        guard permissionStore.consentEnabled,
              configStore.isPaired,
              let baseURL = configStore.validatedRelayBaseURL
        else {
            pendingItems = []
            activeCommandId = nil
            lastErrorMessage = nil
            autoPresentRequest = nil
            autoPromptedCommandIds.removeAll()
            if inFlightRefreshToken == runToken && !isMutatingOrAuthenticating {
                isLoading = false
            }
            return
        }

        if permissionStore.killSwitchEnabled {
            await denyAllPendingForKillSwitch(baseURL: baseURL, now: now)
            return
        }

        // ポーリング時に既存の承認候補がある状態で isLoading を立てると操作中ボタンが無効化されちらつくため抑制する
        let shouldShowLoading = !(trigger == .foregroundPoll && !pendingItems.isEmpty)
        if shouldShowLoading {
            isLoading = true
        }
        lastErrorMessage = nil

        let capturedEpoch = stateEpoch
        let authToken = configStore.readAuthToken()
        let fetched: [RelayPendingItem]
        do {
            fetched = try await apiClient.fetchPendingCommands(
                baseURL: baseURL,
                authToken: authToken
            )
        } catch {
            if inFlightRefreshToken == runToken && !isMutatingOrAuthenticating {
                isLoading = false
            }
            if Task.isCancelled || inFlightRefreshToken != runToken || Self.isCancellationError(error) {
                return
            }
            lastErrorMessage = error.localizedDescription
            return
        }

        guard !Task.isCancelled, inFlightRefreshToken == runToken else {
            return
        }

        // 取得中に承認・却下・生体認証が走った場合、古いポーリング結果でゴースト復活させない
        guard stateEpoch == capturedEpoch, !isMutatingOrAuthenticating else {
            if !isMutatingOrAuthenticating {
                isLoading = false
            }
            return
        }

        let applier = RelayCommandApplier(
            modelContext: modelContext,
            idempotencyStore: idempotencyStore
        )

        var nextPending: [RelayPendingItem] = []
        var resultsToSubmit: [RelayCommandResult] = []
        var seenEntityKeys: Set<String> = []
        var didAutoApply = false
        let processedAt = Self.formatISO8601(now)

        for pending in fetched {
            let envelope = pending.envelope

            // 1. 7日 TTL 超過チェック
            if Self.isExpired(pending, now: now) {
                let expiredResult = RelayCommandResult(
                    commandId: envelope.commandId,
                    idempotencyKey: envelope.idempotencyKey,
                    type: envelope.type,
                    status: .expired,
                    processedAt: processedAt,
                    error: RelayErrorObject(
                        code: .EXPIRED,
                        message: "承認有効期限（7日）を超過したため失効しました。"
                    )
                )
                resultsToSubmit.append(expiredResult)
                auditLog.record(
                    action: "command.expired",
                    commandId: envelope.commandId,
                    commandType: envelope.type,
                    status: RelayCommandStatus.expired.rawValue,
                    summary: "有効期限超過によりコマンドを失効処理しました（\(envelope.type)）"
                )
                continue
            }

            // 2. 能力解決・権限チェック
            guard let capability = envelope.capability else {
                let unsupportedResult = RelayCommandResult(
                    commandId: envelope.commandId,
                    idempotencyKey: envelope.idempotencyKey,
                    type: envelope.type,
                    status: .error,
                    processedAt: processedAt,
                    error: RelayErrorObject(
                        code: .UNSUPPORTED_COMMAND,
                        message: "未対応のコマンド種別です（\(envelope.type)）。"
                    )
                )
                resultsToSubmit.append(unsupportedResult)
                auditLog.record(
                    action: "command.unsupported",
                    commandId: envelope.commandId,
                    commandType: envelope.type,
                    status: RelayCommandStatus.error.rawValue,
                    summary: "未対応コマンドを拒否しました（\(envelope.type)）"
                )
                continue
            }

            switch permissionStore.effectiveLevel(for: capability) {
            case .denied:
                let deniedResult = RelayCommandResult(
                    commandId: envelope.commandId,
                    idempotencyKey: envelope.idempotencyKey,
                    type: envelope.type,
                    status: .denied,
                    processedAt: processedAt,
                    error: RelayErrorObject(
                        code: .PERMISSION_DENIED,
                        message: "\(capability.displayName) は権限設定で「不可」になっています。"
                    )
                )
                resultsToSubmit.append(deniedResult)
                auditLog.record(
                    action: "command.denied",
                    commandId: envelope.commandId,
                    commandType: envelope.type,
                    status: RelayCommandStatus.denied.rawValue,
                    summary: "権限「不可」のため自動拒否しました（\(capability.displayName)）"
                )

            case .allowed:
                let appliedResult = applier.apply(envelope, family: family, now: now)
                resultsToSubmit.append(appliedResult)
                if appliedResult.status == .applied {
                    didAutoApply = true
                }
                auditLog.record(
                    action: "command.auto_applied",
                    commandId: envelope.commandId,
                    commandType: envelope.type,
                    status: appliedResult.status.rawValue,
                    summary: "権限「許可」により自動適用しました（\(capability.displayName): \(appliedResult.status.rawValue)）"
                )

            case .approvalRequired:
                // S5: 同一エンティティ対象の後続コマンド重複は CONFLICT 書き戻し
                if let entityKey = Self.targetEntityKey(for: envelope) {
                    if seenEntityKeys.contains(entityKey) {
                        let conflictResult = RelayCommandResult(
                            commandId: envelope.commandId,
                            idempotencyKey: envelope.idempotencyKey,
                            type: envelope.type,
                            status: .conflict,
                            processedAt: processedAt,
                            error: RelayErrorObject(
                                code: .CONFLICT,
                                message: "同一対象に対する承認待ちコマンドが既に存在するため競合しました。"
                            )
                        )
                        resultsToSubmit.append(conflictResult)
                        auditLog.record(
                            action: "command.conflict",
                            commandId: envelope.commandId,
                            commandType: envelope.type,
                            status: RelayCommandStatus.conflict.rawValue,
                            summary: "同一エンティティへの重複コマンドを競合として返却しました（\(capability.displayName)）"
                        )
                        continue
                    }
                    seenEntityKeys.insert(entityKey)
                }
                nextPending.append(pending)
            }
        }

        guard !Task.isCancelled, inFlightRefreshToken == runToken,
              stateEpoch == capturedEpoch, !isMutatingOrAuthenticating else {
            if inFlightRefreshToken == runToken && !isMutatingOrAuthenticating {
                isLoading = false
            }
            return
        }

        pendingItems = nextPending
        if let notifiedId = trigger.commandId,
           nextPending.contains(where: { $0.id == notifiedId }) {
            activeCommandId = notifiedId
        } else if let activeCommandId, !nextPending.contains(where: { $0.id == activeCommandId }) {
            self.activeCommandId = nil
        }

        updateAutoPresentRequestIfNeeded(for: nextPending, preferredCommandId: trigger.commandId)

        // 後続の結果書き戻しやスナップショット送信でローディング表示が居残らないよう、一覧確定直後に解除する
        if inFlightRefreshToken == runToken && !isMutatingOrAuthenticating {
            isLoading = false
        }

        if !resultsToSubmit.isEmpty {
            do {
                try await submitResults(resultsToSubmit, baseURL: baseURL, authToken: authToken)
            } catch {
                if !Task.isCancelled && !Self.isCancellationError(error) {
                    lastErrorMessage = error.localizedDescription
                }
            }
        }

        if didAutoApply && !Task.isCancelled {
            await pushCurrentSnapshot(modelContext: modelContext, family: family, force: true)
        }
    }

    // MARK: - Approve / Reject

    @discardableResult
    func approve(
        commandIds: [String],
        modelContext: ModelContext,
        family: Family?,
        now: Date = Date()
    ) async -> [RelayCommandResult] {
        let targetIdSet = Set(commandIds)
        let targets = pendingItems.filter { targetIdSet.contains($0.id) }
        guard !targets.isEmpty else { return [] }

        guard permissionStore.consentEnabled, !permissionStore.killSwitchEnabled else {
            lastErrorMessage = "外部連携が無効またはキルスイッチがオンのため承認できません。"
            return []
        }

        // 生体認証・適用中に進行中の古いポーリング結果で pendingItems が上書きされないよう世代を進める
        isMutatingOrAuthenticating = true
        stateEpoch &+= 1
        defer { isMutatingOrAuthenticating = false }

        let reason: String
        if targets.count == 1, let only = targets.first {
            let label = only.envelope.capability?.displayName ?? only.envelope.type
            reason = "AI からの操作「\(label)」を承認するために認証してください。"
        } else {
            reason = "AI からの \(targets.count) 件の操作を一括承認するために認証してください。"
        }

        let authenticated = await biometricAuth.authenticate(reason: reason)
        guard authenticated else {
            lastErrorMessage = "生体認証がキャンセルまたは失敗したため、操作は適用されませんでした。"
            auditLog.record(
                action: "command.auth_failed",
                commandId: targets.count == 1 ? targets.first?.id : nil,
                commandType: targets.count == 1 ? targets.first?.envelope.type : "batch",
                status: "cancelled",
                summary: "生体認証に失敗したため \(targets.count) 件の承認を中止しました"
            )
            return []
        }

        isLoading = true
        lastErrorMessage = nil
        defer { isLoading = false }

        let applier = RelayCommandApplier(
            modelContext: modelContext,
            idempotencyStore: idempotencyStore
        )
        let processedAt = Self.formatISO8601(now)
        var results: [RelayCommandResult] = []
        results.reserveCapacity(targets.count)

        for pending in targets {
            let envelope = pending.envelope
            let result: RelayCommandResult

            if let capability = envelope.capability,
               permissionStore.effectiveLevel(for: capability) == .denied {
                result = RelayCommandResult(
                    commandId: envelope.commandId,
                    idempotencyKey: envelope.idempotencyKey,
                    type: envelope.type,
                    status: .denied,
                    processedAt: processedAt,
                    error: RelayErrorObject(
                        code: .PERMISSION_DENIED,
                        message: "\(capability.displayName) の権限が「不可」に変更されたため拒否されました。"
                    )
                )
            } else {
                result = applier.apply(envelope, family: family, now: now)
            }

            results.append(result)
            let label = envelope.capability?.displayName ?? envelope.type
            auditLog.record(
                action: "command.approved",
                commandId: envelope.commandId,
                commandType: envelope.type,
                status: result.status.rawValue,
                summary: "承認して実行しました（\(label): \(result.status.rawValue)）"
            )
        }

        let processedIds = Set(targets.map(\.id))
        pendingItems.removeAll { processedIds.contains($0.id) }
        autoPromptedCommandIds.subtract(processedIds)
        stateEpoch &+= 1
        if let activeCommandId, processedIds.contains(activeCommandId) {
            self.activeCommandId = nil
        }

        if configStore.isPaired, let baseURL = configStore.validatedRelayBaseURL {
            do {
                try await submitResults(
                    results,
                    baseURL: baseURL,
                    authToken: configStore.readAuthToken()
                )
            } catch {
                lastErrorMessage = error.localizedDescription
            }
        }

        if results.contains(where: { $0.status == .applied }) {
            await pushCurrentSnapshot(modelContext: modelContext, family: family, force: true)
        }

        return results
    }

    @discardableResult
    func reject(
        commandIds: [String],
        now: Date = Date()
    ) async -> [RelayCommandResult] {
        let targetIdSet = Set(commandIds)
        let targets = pendingItems.filter { targetIdSet.contains($0.id) }
        guard !targets.isEmpty else { return [] }

        isMutatingOrAuthenticating = true
        stateEpoch &+= 1
        defer { isMutatingOrAuthenticating = false }

        isLoading = true
        lastErrorMessage = nil
        defer { isLoading = false }

        let processedAt = Self.formatISO8601(now)
        var results: [RelayCommandResult] = []
        results.reserveCapacity(targets.count)

        for pending in targets {
            let envelope = pending.envelope
            let result = RelayCommandResult(
                commandId: envelope.commandId,
                idempotencyKey: envelope.idempotencyKey,
                type: envelope.type,
                status: .rejected,
                processedAt: processedAt
            )
            results.append(result)

            let label = envelope.capability?.displayName ?? envelope.type
            auditLog.record(
                action: "command.rejected",
                commandId: envelope.commandId,
                commandType: envelope.type,
                status: RelayCommandStatus.rejected.rawValue,
                summary: "承認キューのコマンドを却下しました（\(label)）"
            )
        }

        let processedIds = Set(targets.map(\.id))
        pendingItems.removeAll { processedIds.contains($0.id) }
        autoPromptedCommandIds.subtract(processedIds)
        stateEpoch &+= 1
        if let activeCommandId, processedIds.contains(activeCommandId) {
            self.activeCommandId = nil
        }

        if configStore.isPaired, let baseURL = configStore.validatedRelayBaseURL {
            do {
                try await submitResults(
                    results,
                    baseURL: baseURL,
                    authToken: configStore.readAuthToken()
                )
            } catch {
                lastErrorMessage = error.localizedDescription
            }
        }

        return results
    }

    // MARK: - Kill Switch & Consent Revocation

    /// キルスイッチ有効化時に、滞留中コマンドを一括 `denied` 書き戻しして権限をリレーへ同期する。
    func handleKillSwitchActivated(now: Date = Date()) async {
        guard configStore.isPaired, let baseURL = configStore.validatedRelayBaseURL else {
            pendingItems = []
            activeCommandId = nil
            return
        }

        await denyAllPendingForKillSwitch(baseURL: baseURL, now: now)

        do {
            try await apiClient.syncPermissions(
                baseURL: baseURL,
                authToken: configStore.readAuthToken(),
                consentEnabled: permissionStore.consentEnabled,
                killSwitch: true,
                permissions: permissionStore.permissionsPayloadForRelay()
            )
        } catch {
            lastErrorMessage = error.localizedDescription
        }
    }

    /// 滞留中コマンドを一括 `denied` 書き戻ししたうえでリレー上の全データを削除し、
    /// ローカルの同意・権限・ペアリング・シークレット・キューを即時クリアする。
    func revokeConsentAndDeleteRelayData(now: Date = Date()) async throws {
        isLoading = true
        lastErrorMessage = nil
        defer { isLoading = false }

        if configStore.isPaired, let baseURL = configStore.validatedRelayBaseURL {
            let authToken = configStore.readAuthToken()
            let combinedPending = await collectAllPendingCommands(baseURL: baseURL, authToken: authToken)
            if !combinedPending.isEmpty {
                let processedAt = Self.formatISO8601(now)
                let deniedResults = combinedPending.map { pending in
                    RelayCommandResult(
                        commandId: pending.envelope.commandId,
                        idempotencyKey: pending.envelope.idempotencyKey,
                        type: pending.envelope.type,
                        status: .denied,
                        processedAt: processedAt,
                        error: RelayErrorObject(
                            code: .PERMISSION_DENIED,
                            message: "同意が撤回されたため拒否されました。"
                        )
                    )
                }
                try? await submitResults(deniedResults, baseURL: baseURL, authToken: authToken)
            }

            try await apiClient.deleteRelayData(baseURL: baseURL, authToken: authToken)
        }

        permissionStore.revokeConsent()
        configStore.clearPairingAndSecrets()
        idempotencyStore.clear()
        stateEpoch &+= 1
        pendingItems = []
        activeCommandId = nil
        autoPresentRequest = nil
        autoPromptedCommandIds.removeAll()
        isApprovalSheetPresented = false

        auditLog.record(
            action: "relay.data_deleted",
            status: "deleted",
            summary: "連携サーバー上のデータを削除し、同意・権限・ペアリング情報と承認キューをすべて消去しました"
        )
    }

    // MARK: - Sheet Presentation

    func openApprovalSheet(forCommandId commandId: String? = nil) {
        activeCommandId = commandId
        isApprovalSheetPresented = true
        autoPresentRequest = nil
    }

    func consumeAutoPresentRequest() -> String? {
        guard let request = autoPresentRequest else { return nil }
        autoPresentRequest = nil
        return request.commandId
    }

    func markApprovalSheetPresented(commandId: String?) {
        isApprovalSheetPresented = true
        if let commandId, !commandId.isEmpty {
            activeCommandId = commandId
        }
        autoPromptedCommandIds.formUnion(pendingItems.map(\.id))
        autoPresentRequest = nil
    }

    func markApprovalSheetDismissed() {
        isApprovalSheetPresented = false
    }

    private func updateAutoPresentRequestIfNeeded(
        for nextPending: [RelayPendingItem],
        preferredCommandId: String?
    ) {
        let currentIds = Set(nextPending.map(\.id))
        autoPromptedCommandIds.formIntersection(currentIds)

        let newIds = nextPending.map(\.id).filter { !autoPromptedCommandIds.contains($0) }
        guard !newIds.isEmpty else { return }

        // 同一 commandId で無限に再ポップアップしないよう、一度検知した ID は記録する
        autoPromptedCommandIds.formUnion(newIds)
        guard !isApprovalSheetPresented else { return }

        let targetCommandId: String?
        if let preferredCommandId, currentIds.contains(preferredCommandId) {
            targetCommandId = preferredCommandId
        } else {
            targetCommandId = newIds.first
        }
        autoPresentRequest = AutoPresentRequest(id: UUID(), commandId: targetCommandId)
    }

    private static func isCancellationError(_ error: Error) -> Bool {
        if error is CancellationError {
            return true
        }
        if let urlError = error as? URLError, urlError.code == .cancelled {
            return true
        }
        if case RelayAPIError.network(let detail) = error,
           detail.localizedCaseInsensitiveContains("cancel") {
            return true
        }
        return false
    }

    // MARK: - Private Helpers

    private func denyAllPendingForKillSwitch(baseURL: URL, now: Date) async {
        isLoading = true
        lastErrorMessage = nil
        defer { isLoading = false }

        let authToken = configStore.readAuthToken()
        let combined = await collectAllPendingCommands(baseURL: baseURL, authToken: authToken)
        let processedAt = Self.formatISO8601(now)

        if !combined.isEmpty {
            let deniedResults = combined.map { pending in
                RelayCommandResult(
                    commandId: pending.envelope.commandId,
                    idempotencyKey: pending.envelope.idempotencyKey,
                    type: pending.envelope.type,
                    status: .denied,
                    processedAt: processedAt,
                    error: RelayErrorObject(
                        code: .PERMISSION_DENIED,
                        message: "キルスイッチが有効なため一括拒否されました。"
                    )
                )
            }

            do {
                try await submitResults(deniedResults, baseURL: baseURL, authToken: authToken)
            } catch {
                lastErrorMessage = error.localizedDescription
            }

            auditLog.record(
                action: "command.kill_switch_denied",
                status: RelayCommandStatus.denied.rawValue,
                summary: "キルスイッチにより滞留中コマンド \(deniedResults.count) 件を一括拒否しました"
            )
        }

        pendingItems = []
        activeCommandId = nil
    }

    private func collectAllPendingCommands(
        baseURL: URL,
        authToken: String?
    ) async -> [RelayPendingItem] {
        let remote = (try? await apiClient.fetchPendingCommands(baseURL: baseURL, authToken: authToken)) ?? []
        var seen = Set<String>()
        var combined: [RelayPendingItem] = []
        for item in remote + pendingItems {
            if seen.insert(item.id).inserted {
                combined.append(item)
            }
        }
        return combined
    }

    private func submitResults(
        _ results: [RelayCommandResult],
        baseURL: URL,
        authToken: String?
    ) async throws {
        guard !results.isEmpty else { return }
        if results.count == 1, let single = results.first {
            try await apiClient.submitCommandResult(
                baseURL: baseURL,
                authToken: authToken,
                result: single
            )
        } else {
            try await apiClient.submitBatchResults(
                baseURL: baseURL,
                authToken: authToken,
                results: results
            )
        }
    }

    private func pushCurrentSnapshot(
        modelContext: ModelContext,
        family: Family?,
        force: Bool
    ) async {
        let allItems = (try? modelContext.fetch(FetchDescriptor<Item>())) ?? []
        let allBags = (try? modelContext.fetch(FetchDescriptor<Bag>())) ?? []
        let allCategories = (try? modelContext.fetch(FetchDescriptor<CustomCategory>())) ?? []

        let scopedItems = InventoryStore.scopedItems(allItems, family: family)
        let scopedBags = InventoryStore.scopedBags(allBags, family: family)
        let scopedCategories = InventoryStore.scopedCustomCategories(allCategories, family: family)

        _ = await snapshotPusher.pushIfNeeded(
            items: scopedItems,
            bags: scopedBags,
            categories: scopedCategories,
            familyName: family?.name,
            force: force
        )
    }

    private static func targetEntityKey(for envelope: RelayCommandEnvelope) -> String? {
        guard let capability = envelope.capability else { return nil }
        let payload = envelope.payload
        switch capability {
        case .itemUpdate, .itemAdjustQuantity, .itemDelete:
            guard let id = (payload["itemId"]?.stringValue ?? payload["id"]?.stringValue)?
                .trimmingCharacters(in: .whitespacesAndNewlines),
                  !id.isEmpty
            else {
                return nil
            }
            return "item:\(id.lowercased())"
        case .bagRename, .bagDelete:
            guard let id = (payload["bagId"]?.stringValue ?? payload["id"]?.stringValue)?
                .trimmingCharacters(in: .whitespacesAndNewlines),
                  !id.isEmpty
            else {
                return nil
            }
            return "bag:\(id.lowercased())"
        case .categoryRename, .categoryDelete:
            guard let id = (payload["categoryId"]?.stringValue ?? payload["id"]?.stringValue)?
                .trimmingCharacters(in: .whitespacesAndNewlines),
                  !id.isEmpty
            else {
                return nil
            }
            return "category:\(id.lowercased())"
        case .itemAdd, .bagAdd, .categoryAdd,
             .readStatus, .readItems, .readExpiring, .readRestock, .readGet:
            return nil
        }
    }

    private static func isExpired(_ pending: RelayPendingItem, now: Date) -> Bool {
        if let expiresDate = parseISO8601(pending.expiresAt), expiresDate <= now {
            return true
        }
        if let issuedDate = parseISO8601(pending.envelope.issuedAt) {
            let ttlSeconds = TimeInterval(RelayCommandApplier.approvalTTLDays) * 86_400
            if now.timeIntervalSince(issuedDate) > ttlSeconds {
                return true
            }
        }
        return false
    }

    private static func parseISO8601(_ raw: String) -> Date? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        let withFractional = ISO8601DateFormatter()
        withFractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = withFractional.date(from: trimmed) {
            return date
        }

        let standard = ISO8601DateFormatter()
        standard.formatOptions = [.withInternetDateTime]
        return standard.date(from: trimmed)
    }

    private static func formatISO8601(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.string(from: date)
    }
}
