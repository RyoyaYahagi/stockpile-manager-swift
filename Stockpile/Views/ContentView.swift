import SwiftUI
import SwiftData
import CloudKit

extension Notification.Name {
    static let didTapNotification = Notification.Name("didTapNotification")
    static let didAcceptCloudKitShare = Notification.Name("didAcceptCloudKitShare")
    static let didDetectCloudKitConflict = Notification.Name("didDetectCloudKitConflict")
    static let didReceiveRelayDeepLink = Notification.Name("didReceiveRelayDeepLink")
}

@MainActor
enum RelayDeepLinkRelay {
    private static var pendingDeepLink: RelayDeepLink?

    static func storeAndPost(_ deepLink: RelayDeepLink) {
        pendingDeepLink = deepLink
        NotificationCenter.default.post(name: .didReceiveRelayDeepLink, object: nil)
    }

    static func consumePending() -> RelayDeepLink? {
        defer { pendingDeepLink = nil }
        return pendingDeepLink
    }
}

@MainActor
enum NotificationTapRelay {
    private static var pendingUserInfo: [AnyHashable: Any]?
    
    static func storeAndPost(_ userInfo: [AnyHashable: Any]) {
        pendingUserInfo = userInfo
        NotificationCenter.default.post(
            name: .didTapNotification,
            object: nil,
            userInfo: userInfo
        )
    }
    
    static func consumePending() -> [AnyHashable: Any]? {
        defer { pendingUserInfo = nil }
        return pendingUserInfo
    }
}

@MainActor
enum CloudKitShareRelay {
    private static var pendingMetadata: CKShare.Metadata?

    static func storeAndPost(_ metadata: CKShare.Metadata) {
        pendingMetadata = metadata
        NotificationCenter.default.post(name: .didAcceptCloudKitShare, object: nil)
    }

    static func consumePending() -> CKShare.Metadata? {
        defer { pendingMetadata = nil }
        return pendingMetadata
    }
}

enum FirstLaunchTutorialPresentationPolicy {
    static func shouldPresentAutomatically(
        hasCompletedTutorial: Bool,
        hasCompletedInitialLanguageSelection: Bool,
        hasPresentedTutorial: Bool,
        isLanguageSelectionPresented: Bool,
        isTutorialPresented: Bool
    ) -> Bool {
        guard !isLanguageSelectionPresented, !isTutorialPresented else { return false }
        guard hasCompletedInitialLanguageSelection else { return false }
        return !hasCompletedTutorial && !hasPresentedTutorial
    }
}

struct ContentView: View {
    private static let isRunningUnderXCTest =
        ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil

    @State private var router = Router()
    @AppStorage(AppDesign.storageKey) private var design: AppDesign = .modern
    @State private var showLegacyGuide = false
    @State private var showRefreshGuide = false
    @State private var readiness = ReadinessStore()
    @Environment(\.modelContext) private var modelContext
    @Environment(\.scenePhase) private var scenePhase
    @Environment(LocalizationController.self) private var localizationController
    @Environment(PremiumAccessManager.self) private var premiumAccessManager
    @Query private var items: [Item]
    @Query private var bags: [Bag]
    @Query private var customCategories: [CustomCategory]
    @Query(sort: \NotificationSettings.createdAt, order: .forward)
    private var notificationSettingsList: [NotificationSettings]
    @Query(sort: \Family.createdAt, order: .reverse) private var families: [Family]
    @AppStorage("app.hasCompletedInitialLanguageSelection")
    private var hasCompletedInitialLanguageSelection = false
    @AppStorage("app.hasCompletedFirstLaunchTutorial")
    private var hasCompletedFirstLaunchTutorial = false
    @AppStorage("app.hasPresentedFirstLaunchTutorial")
    private var hasPresentedFirstLaunchTutorial = false
    @AppStorage("app.tutorial.replayRequestToken")
    private var tutorialReplayRequestToken = 0
    @State private var showInitialLanguageSelection = false
    @State private var tutorial = TutorialCoordinator()
    @State private var cloudKitShareSuccessMessage: String?
    @State private var cloudKitShareWarning = false
    @State private var cloudKitShareSuccessToken = UUID()
    @State private var pendingSharedFamilyRefreshTask: Task<Void, Never>?
    @State private var snapshotAutoUploadTrigger = 0
    @State private var relaySnapshotAutoPushTrigger = 0
    @State private var showScreenshotAddItemFullScreen = false
    @State private var signatureCache = ContentViewSignatureCache()
    @State private var pendingInventoryUndo: [DeletedItemInfo] = []
    @State private var inventoryUndoToken = UUID()
    @State private var inventoryUndoFailed = false
    
    private var currentFamily: Family? {
        CurrentFamilyResolver.currentFamily(from: families)
    }

    private var isRelayForegroundPollingEnabled: Bool {
        scenePhase == .active
            && !ScreenshotMode.isActive
            && RelayPermissionStore.shared.consentEnabled
            && RelayConfigurationStore.shared.isPaired
            && !RelayPermissionStore.shared.killSwitchEnabled
            && RelayConfigurationStore.shared.validatedRelayBaseURL != nil
    }

    private var relayForegroundPollingKey: String {
        guard isRelayForegroundPollingEnabled else { return "inactive" }
        return "active-\(currentFamily?.id.uuidString ?? "local")"
    }

    private var canAutoPresentRelayApproval: Bool {
        router.presentedSheet == nil
            && !tutorial.isActive
            && !showInitialLanguageSelection
            && !showLegacyGuide
            && !showRefreshGuide
            && premiumAccessManager.presentedPaywall == nil
            && !ScreenshotMode.isActive
    }

    private var shouldShowPendingApprovalBanner: Bool {
        !RelayApprovalCoordinator.shared.pendingItems.isEmpty
            && !RelayApprovalCoordinator.shared.isApprovalSheetPresented
            && !ScreenshotMode.isActive
    }

    private var notificationRescheduleSignature: String {
        signatureCache.notificationSignature(items: items, settings: notificationSettingsList.first)
    }

    private var snapshotAutoUploadTaskID: String {
        // 無効時に不要なフィンガープリント計算を避けるためショートサーキットする
        let permissions = RelayPermissionStore.shared
        guard !permissions.killSwitchEnabled, SnapshotLinkSettings.isEnabled else { return "disabled" }
        let scoped = SnapshotLinkScope.resolved(items: items, families: families)
        let fingerprint = signatureCache.snapshotFingerprint(items: scoped.items, family: scoped.family)
        return "\(fingerprint)#\(snapshotAutoUploadTrigger)#\(permissions.legacySendGeneration)"
    }

    private var relaySnapshotAutoPushTaskID: String {
        let family = currentFamily
        let scopedItems = InventoryStore.scopedItems(items, family: family)
        let scopedBags = InventoryStore.scopedBags(bags, family: family)
        let scopedCategories = InventoryStore.scopedCustomCategories(customCategories, family: family)
        let fingerprint = RelaySnapshotBuilder.computeFingerprint(
            items: scopedItems,
            bags: scopedBags,
            categories: scopedCategories,
            familyName: family?.name
        )
        return "\(fingerprint)#\(relaySnapshotAutoPushTrigger)#\(RelayPermissionStore.shared.consentEnabled)#\(RelayPermissionStore.shared.killSwitchEnabled)"
    }

    // Separate the SwiftUI modifier chains so each resolves its own opaque view type.
    private func launchContent(refreshToken: UUID) -> some View {
        Group {
            switch design {
            case .legacy:
                LegacyRootView()
            case .modern:
                MainTabView().tint(AppTheme.accent)
            case .refreshed:
                RefreshMainView()
            }
        }
        .id(refreshToken)
        .localizedRefresh()
        .environment(router)
        .environment(tutorial)
        .environment(\.readinessStore, readiness)
        .premiumPaywallSheet()
        .sheet(item: $router.presentedSheet, onDismiss: {
            router.handleSheetDismissed()
        }) { sheet in
            sheetContent(for: sheet)
                .environment(router)
                .environment(\.readinessStore, readiness)
                .id(refreshToken)
        }
        .task {
            LocalDataRepairService(modelContext: modelContext).repairInvalidAndDuplicateRecordsIfNeeded()

            if let pendingUserInfo = NotificationTapRelay.consumePending() {
                handleNotificationTap(
                    Notification(
                        name: .didTapNotification,
                        object: nil,
                        userInfo: pendingUserInfo
                    )
                )
            }

            if let pendingDeepLink = RelayDeepLinkRelay.consumePending() {
                handleRelayDeepLink(pendingDeepLink)
            }

            if ScreenshotMode.isActive {
                presentScreenshotTarget()
                return
            }

            _ = TrashRetentionService.purgeExpiredTrash(in: modelContext, family: currentFamily)

            // CloudKit 同期完了を待たずに承認キュー取得を並列実行して起動直後の検知遅延を防ぐ
            let familyForLaunch = currentFamily
            let cloudKitTask = Task { @MainActor in
                await refreshCloudKitSharedFamilies()
            }
            let relayTask = Task { @MainActor in
                await RelayApprovalCoordinator.shared.refreshPendingCommands(
                    modelContext: modelContext,
                    family: familyForLaunch,
                    trigger: .launch
                )
            }
            _ = await (cloudKitTask.value, relayTask.value)

            presentPendingFirstLaunchFlowIfNeeded()
        }
        .onChange(of: tutorialReplayRequestToken) { _, _ in
            startTutorial(at: 0)
        }
        .onChange(of: design) { _, newValue in
            tutorial.close()
            showLegacyGuide = false
            showRefreshGuide = false
            router.switchDesign(to: newValue)
        }
        .onChange(of: tutorial.finishCount) { _, _ in
            hasCompletedFirstLaunchTutorial = true
        }
        .task(id: currentFamily?.id) {
            guard !ScreenshotMode.isActive else { return }
            NotificationManager.shared.requestReschedule(using: modelContext)
        }
        .task(id: notificationRescheduleSignature) {
            guard !ScreenshotMode.isActive else { return }
            requestRescheduleForCurrentData()
        }
    }

    private func reactiveContent(refreshToken: UUID) -> some View {
        launchContent(refreshToken: refreshToken)
        .task(id: snapshotAutoUploadTaskID) {
            guard !ScreenshotMode.isActive, let permit = LegacySnapshotSendGate.begin() else { return }
            // デバウンス: 連続変更ではこのタスクが再起動され続けるため、
            // 変更が落ち着いてから1回だけ送信される
            try? await Task.sleep(for: .seconds(5))
            guard !Task.isCancelled else { return }
            let scoped = SnapshotLinkScope.resolved(items: items, families: families)
            _ = await SnapshotAutoUploader.uploadIfNeeded(
                items: scoped.items, familyName: scoped.family?.name, permit: permit)
        }
        .task(id: relaySnapshotAutoPushTaskID) {
            await pushRelaySnapshotAfterDebounce()
        }
        .task(id: relayForegroundPollingKey) {
            guard isRelayForegroundPollingEnabled else { return }
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(15))
                guard !Task.isCancelled else { return }
                await RelayApprovalCoordinator.shared.refreshPendingCommands(
                    modelContext: modelContext,
                    family: currentFamily,
                    trigger: .foregroundPoll
                )
            }
        }
        .onChange(of: scenePhase) { _, newValue in
            guard newValue == .active, !ScreenshotMode.isActive else { return }
            if SnapshotLinkSettings.isEnabled {
                snapshotAutoUploadTrigger += 1
            }
            relaySnapshotAutoPushTrigger += 1
            LocalDataRepairService(modelContext: modelContext).repairInvalidAndDuplicateRecordsIfNeeded()
            _ = TrashRetentionService.purgeExpiredTrash(in: modelContext, family: currentFamily)
            premiumAccessManager.refreshUsageState()
            requestRescheduleForCurrentData()
            let familyForResume = currentFamily
            Task {
                await premiumAccessManager.refresh()
                await refreshCloudKitSharedFamilies()
            }
            Task {
                await RelayApprovalCoordinator.shared.refreshPendingCommands(
                    modelContext: modelContext,
                    family: familyForResume,
                    trigger: .foregroundResume
                )
            }
            presentPendingFirstLaunchFlowIfNeeded()
        }
        .onChange(of: RelayApprovalCoordinator.shared.autoPresentRequest) { _, newRequest in
            guard newRequest != nil, canAutoPresentRelayApproval else { return }
            let cid = RelayApprovalCoordinator.shared.consumeAutoPresentRequest()
            router.presentReplacingCurrent(.relayApproval(commandId: cid))
        }
        .onChange(of: router.presentedSheet?.id) { _, newValue in
            handleSheetChangeForTutorial(isPresented: newValue != nil)
        }
        .onReceive(NotificationCenter.default.publisher(for: .didReceiveRelayForegroundNotification)) { notification in
            let cid = notification.userInfo.flatMap { RelayNotificationPayload.extractCommandId(from: $0) }
            Task {
                await RelayApprovalCoordinator.shared.refreshPendingCommands(
                    modelContext: modelContext,
                    family: currentFamily,
                    trigger: .foregroundNotification(commandId: cid)
                )
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .didTapNotification)) { notification in
            _ = NotificationTapRelay.consumePending()
            handleNotificationTap(notification)
        }
        .onReceive(NotificationCenter.default.publisher(for: .didReceiveRelayDeepLink)) { _ in
            if let deepLink = RelayDeepLinkRelay.consumePending() {
                handleRelayDeepLink(deepLink)
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .didAcceptCloudKitShare)) { _ in
            Task {
                await refreshCloudKitSharedFamilies()
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .didFailInventoryCloudSync)) { _ in
            showCloudKitShareSuccess(
                L10n.string("この端末には保存しましたが、iCloud共有への反映を確認できませんでした。"),
                warning: true
            )
        }
        .onReceive(NotificationCenter.default.publisher(for: .didDetectCloudKitConflict)) { _ in
            showCloudKitShareSuccess(
                L10n.string("別の端末で同じデータが更新されたため、最新状態を再同期しています。")
            )
        }
        .onDisappear {
            pendingSharedFamilyRefreshTask?.cancel()
            pendingSharedFamilyRefreshTask = nil
        }
    }

    private var inventoryUndoMessage: String {
        if inventoryUndoFailed {
            return L10n.string("削除を取り消せませんでした。もう一度お試しください。")
        }
        if pendingInventoryUndo.count == 1, let item = pendingInventoryUndo.first {
            return L10n.format("「%@」を削除しました", item.name)
        }
        return L10n.format("%@件の備蓄品を削除しました", String(pendingInventoryUndo.count))
    }

    private func finishInventoryUndo() {
        guard InventoryStore.undoDeletion(pendingInventoryUndo, in: modelContext) else {
            inventoryUndoFailed = true
            inventoryUndoToken = UUID()
            return
        }
        pendingInventoryUndo = []
    }

    private func contentWithInventoryUndo(refreshToken: UUID) -> some View {
        reactiveContent(refreshToken: refreshToken)
            .onReceive(NotificationCenter.default.publisher(for: .didDeleteItems)) { notification in
                guard let snapshots = notification.object as? [DeletedItemInfo], !snapshots.isEmpty else { return }
                pendingInventoryUndo = snapshots
                inventoryUndoFailed = false
                inventoryUndoToken = UUID()
            }
            .overlay(alignment: .bottom) {
                if !pendingInventoryUndo.isEmpty {
                    Group {
                        if design == .legacy {
                            LegacyUndoSnackbar(message: inventoryUndoMessage, onUndo: finishInventoryUndo,
                                               onDismiss: { pendingInventoryUndo = [] })
                        } else {
                            UndoSnackbar(message: inventoryUndoMessage, onUndo: finishInventoryUndo,
                                         onDismiss: { pendingInventoryUndo = [] })
                        }
                    }
                    .padding(.horizontal)
                    .padding(.bottom, design == .legacy ? 80 : 100)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
                }
            }
            .task(id: inventoryUndoToken) {
                guard !pendingInventoryUndo.isEmpty, !inventoryUndoFailed else { return }
                do { try await Task.sleep(for: .seconds(5)) } catch { return }
                guard !Task.isCancelled else { return }
                pendingInventoryUndo = []
            }
    }

    var body: some View {
        let refreshToken = localizationController.uiRefreshToken
        contentWithInventoryUndo(refreshToken: refreshToken)
        .overlay(alignment: .top) {
            VStack(spacing: 8) {
                if let cloudKitShareSuccessMessage {
                    CloudKitShareSuccessBanner(
                        message: cloudKitShareSuccessMessage,
                        warning: cloudKitShareWarning,
                        onDismiss: dismissCloudKitShareSuccessBanner
                    )
                    .transition(.move(edge: .top).combined(with: .opacity))
                }

                if shouldShowPendingApprovalBanner {
                    RelayPendingApprovalBanner(
                        count: RelayApprovalCoordinator.shared.pendingItems.count
                    ) {
                        _ = RelayApprovalCoordinator.shared.consumeAutoPresentRequest()
                        router.presentReplacingCurrent(.relayApproval(commandId: nil))
                    }
                    .transition(.move(edge: .top).combined(with: .opacity))
                }
            }
            .padding(.top, 8)
            .padding(.horizontal, 16)
            .zIndex(1)
        }
        .task(id: cloudKitShareSuccessToken) {
            guard cloudKitShareSuccessMessage != nil else { return }
            do { try await Task.sleep(for: .seconds(3)) } catch { return }
            guard !Task.isCancelled else { return }
            dismissCloudKitShareSuccessBanner()
        }
        .fullScreenCover(isPresented: $showScreenshotAddItemFullScreen) {
            sheetContent(for: .addItem())
                .environment(router)
                .id(refreshToken)
        }
        .fullScreenCover(isPresented: $showInitialLanguageSelection) {
            InitialLanguageSelectionView(
                onContinue: handleInitialLanguageSelectionContinue
            )
            .id(refreshToken)
            .interactiveDismissDisabled()
        }
        .sheet(isPresented: $showLegacyGuide) {
            LegacyDesignGuide {
                hasCompletedFirstLaunchTutorial = true
                showLegacyGuide = false
            }
        }
        .sheet(isPresented: $showRefreshGuide) {
            RefreshDesignGuide {
                hasCompletedFirstLaunchTutorial = true
                showRefreshGuide = false
            }
        }
    }
    
    @MainActor
    private func pushRelaySnapshotAfterDebounce() async {
        guard !ScreenshotMode.isActive else { return }
        try? await Task.sleep(for: .seconds(3))
        guard !Task.isCancelled else { return }
        let family = currentFamily
        let scopedItems = InventoryStore.scopedItems(items, family: family)
        let scopedBags = InventoryStore.scopedBags(bags, family: family)
        let scopedCategories = InventoryStore.scopedCustomCategories(customCategories, family: family)
        _ = await RelaySnapshotPusher.shared.pushIfNeeded(
            items: scopedItems,
            bags: scopedBags,
            categories: scopedCategories,
            familyName: family?.name
        )
    }

    @ViewBuilder
    private func sheetContent(for sheet: Router.Sheet) -> some View {
        switch sheet {
        case .addMethod(let bagId):
            AddMethodSheet(bagId: bagId)
        case .addItem(let bagId, let prefill):
            if design == .legacy {
                LegacyItemFormSheet(mode: .add, preselectedBagId: bagId)
            } else {
                ItemFormSheet(mode: .add, preselectedBagId: bagId, prefill: prefill)
            }
        case .scanBarcode(let bagId):
            BarcodeScannerView { product in
                router.presentAfterDismiss(.addItem(
                    bagId: bagId,
                    prefill: .init(
                        name: product.name,
                        janCode: product.janCode,
                        productCategory: product.category,
                        message: L10n.string("バーコードから品名を入れました")
                    )
                ))
            }
        case .scanExpiry(let bagId):
            OCRCameraView { detectedDate in
                guard let detectedDate else { return }
                router.presentAfterDismiss(.addItem(
                    bagId: bagId,
                    prefill: .init(
                        expiryDate: detectedDate,
                        message: L10n.string("パッケージから賞味期限を読み取りました")
                    )
                ))
            }
        case .renewItem(let item):
            RenewExpirySheet(item: item)
        case .editItem(let item):
            if design == .legacy {
                LegacyItemFormSheet(mode: .edit(item))
            } else {
                ItemFormSheet(mode: .edit(item))
            }
        case .addBag:
            if design == .legacy {
                LegacyBagFormSheet()
            } else {
                BagFormSheet()
            }
        case .inviteCode(let code):
            InviteCodeView(code: code)
        case .importJSON:
            ImportJSONView()
        case .exportJSON:
            ExportJSONView()
        case .aiLink:
            AILinkSettingsView()
        case .relayHub:
            NavigationStack {
                RelayHubView()
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button("閉じる") { router.dismissSheet() }
                        }
                    }
            }
        case .relayApproval(let commandId):
            RelayApprovalSheet(initialCommandId: commandId)
        case .relaySetup(let relayURL, let token, let tokenId):
            NavigationStack {
                RelayHubView(
                    initialRelayURL: relayURL,
                    initialPairingToken: token,
                    initialTokenId: tokenId
                )
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("閉じる") { router.dismissSheet() }
                    }
                }
            }
        case .qrScanner:
            QRScannerView { _ in }
        }
    }
    
    private func handleNotificationTap(_ notification: Notification) {
        guard let userInfo = notification.userInfo else { return }

        if RelayNotificationPayload.isRelayNotification(userInfo) {
            let resolvedId = RelayNotificationPayload.extractCommandId(from: userInfo)
            RelayApprovalCoordinator.shared.openApprovalSheet(forCommandId: resolvedId)
            router.presentReplacingCurrent(.relayApproval(commandId: resolvedId))
            Task {
                await RelayApprovalCoordinator.shared.refreshPendingCommands(
                    modelContext: modelContext,
                    family: currentFamily,
                    trigger: .foregroundNotification(commandId: resolvedId)
                )
            }
            return
        }

        // 期限通知の遷移前に表示中シートを閉じる
        router.dismissSheet()

        if let itemId = extractItemId(from: userInfo["itemId"]) {
            if let item = items.first(where: { $0.id == itemId }) {
                Task { @MainActor in
                    await Task.yield()
                    router.popToRoot()
                    router.push(.itemDetail(item))
                }
            }
        } else if userInfo["itemIds"] != nil {
            Task { @MainActor in
                await Task.yield()
                router.popToRoot()
            }
        }
    }

    private func handleRelayDeepLink(_ deepLink: RelayDeepLink) {
        switch deepLink {
        case .pair(let relayURL, let token, let tokenId):
            router.presentReplacingCurrent(
                .relaySetup(relayURL: relayURL, token: token, tokenId: tokenId)
            )
        case .approve(let commandId):
            RelayApprovalCoordinator.shared.openApprovalSheet(forCommandId: commandId)
            router.presentReplacingCurrent(.relayApproval(commandId: commandId))
            Task {
                await RelayApprovalCoordinator.shared.refreshPendingCommands(
                    modelContext: modelContext,
                    family: currentFamily,
                    trigger: .foregroundNotification(commandId: commandId)
                )
            }
        }
    }
    
    private func startTutorial(at index: Int) {
        hasPresentedFirstLaunchTutorial = true
        if design == .legacy {
            router.dismissSheet()
            showLegacyGuide = true
            return
        }
        if design == .refreshed {
            router.dismissSheet()
            showRefreshGuide = true
            return
        }
        // 実際の画面の上に案内を重ねるので、開いている画面を閉じてホームから始める
        router.dismissSheet()
        router.homePath = NavigationPath()
        router.stockPath = NavigationPath()
        router.familyPath = NavigationPath()
        router.settingsPath = NavigationPath()
        tutorial.start(at: index)
    }

    /// ＋の手順で追加方法のシートを開いたら、閉じたあとに次の手順へ進む
    private func handleSheetChangeForTutorial(isPresented: Bool) {
        guard tutorial.isActive, tutorial.stepIndex == TutorialCoordinator.addStepIndex else { return }
        if isPresented {
            tutorial.awaitingAddSheet = true
            return
        }
        guard tutorial.awaitingAddSheet else { return }
        // 読み取り画面から追加フォームへ続けて出る間は、次へ進まない
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(800))
            guard tutorial.isActive,
                  tutorial.stepIndex == TutorialCoordinator.addStepIndex,
                  tutorial.awaitingAddSheet,
                  router.presentedSheet == nil else { return }
            withAnimation(AppTheme.indicatorAnimation) {
                tutorial.advance()
            }
        }
    }

    private func presentScreenshotTarget() {
        guard let screen = ScreenshotMode.requestedScreen else { return }
        switch screen {
        case "dashboard":
            break
        case "add-item":
            // 通常のシート表示だと背後の暗転が写り込むため、撮影時は全画面で提示する
            showScreenshotAddItemFullScreen = true
        case "bags":
            router.select(.stock)
        case "settings":
            router.select(.settings)
        case "family":
            if let family = currentFamily {
                router.push(.familySettings(family))
            }
        case "notifications":
            router.push(.notificationSettings)
        default:
            break
        }
    }

    private func presentPendingFirstLaunchFlowIfNeeded() {
        guard !ScreenshotMode.isActive else { return }
        guard !showInitialLanguageSelection else { return }
        guard !tutorial.isActive else { return }

        if !hasCompletedFirstLaunchTutorial && !hasCompletedInitialLanguageSelection {
            showInitialLanguageSelection = true
            return
        }

        if FirstLaunchTutorialPresentationPolicy.shouldPresentAutomatically(
            hasCompletedTutorial: hasCompletedFirstLaunchTutorial,
            hasCompletedInitialLanguageSelection: hasCompletedInitialLanguageSelection,
            hasPresentedTutorial: hasPresentedFirstLaunchTutorial,
            isLanguageSelectionPresented: showInitialLanguageSelection,
            isTutorialPresented: tutorial.isActive
        ) {
            startTutorial(at: 0)
        }
    }

    private func handleInitialLanguageSelectionContinue() {
        hasCompletedInitialLanguageSelection = true
        showInitialLanguageSelection = false

        guard !hasCompletedFirstLaunchTutorial else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
            startTutorial(at: 0)
        }
    }

    private func requestRescheduleForCurrentData() {
        let settings = ensureNotificationSettings()
        NotificationManager.shared.requestReschedule(items: items, settings: settings)
    }

    private func ensureNotificationSettings() -> NotificationSettings {
        if let existing = notificationSettingsList.first {
            if existing.migrateLegacyTimingRulesIfNeeded() {
                try? modelContext.save()
            }
            return existing
        }

        let created = NotificationSettings.createDefault(isPremium: premiumAccessManager.hasPremiumAccess)
        modelContext.insert(created)
        do {
            try modelContext.save()
        } catch {
            #if DEBUG
            print("通知設定の初期化保存に失敗: \(error)")
            #endif
        }
        return created
    }
    
    private func extractItemId(from rawValue: Any?) -> UUID? {
        if let uuid = rawValue as? UUID {
            return uuid
        }
        
        if let uuidString = rawValue as? String {
            return UUID(uuidString: uuidString)
        }
        
        return nil
    }

    private func refreshCloudKitSharedFamilies() async {
        guard !Self.isRunningUnderXCTest, !ScreenshotMode.isActive else { return }

        let sharingService = CloudKitFamilySharingService(modelContext: modelContext)

        if let metadata = CloudKitShareRelay.consumePending() {
            CloudKitSharingDiagnostics.log(
                event: "共有受理開始",
                details: [
                    "zoneName": metadata.share.recordID.zoneID.zoneName,
                    "ownerName": metadata.share.recordID.zoneID.ownerName,
                    "rootRecordID": metadata.rootRecord?.recordID.recordName ?? "nil"
                ]
            )
            do {
                #if DEBUG
                print("[CloudKitShare] 共有メタデータを検出し、受理フローを開始します。")
                #endif
                let acceptedFamily = try await sharingService.acceptShare(metadata: metadata)
                CloudKitSharingDiagnostics.log(
                    event: "共有受理成功",
                    details: [
                        "familyID": acceptedFamily.id.uuidString,
                        "familyName": acceptedFamily.name,
                        "shareState": acceptedFamily.shareState.label,
                        "scope": acceptedFamily.cloudKitDatabaseScope?.rawValue ?? "nil",
                        "zoneIdentity": acceptedFamily.cloudKitZoneIdentity ?? "-"
                    ]
                )
                #if DEBUG
                print("[CloudKitShare] 共有受理に成功しました。family=\(acceptedFamily.id.uuidString)")
                #endif
                showCloudKitShareSuccess(
                    acceptedFamily.cloudKitPendingSync
                        ? L10n.string("共有受理後の同期を再試行できます。CloudKit の共有データを同期中です。")
                        : L10n.string("データが共有されました")
                )
            } catch {
                logCloudKitShareError(error, context: "共有受理")
            }
        }

        let familiesToRefresh = cloudKitFamiliesForRefresh()
        do {
            try await sharingService.ensureAutomaticSyncSubscriptions(for: familiesToRefresh)
        } catch {
            logCloudKitShareError(error, context: "共有自動同期購読")
        }

        for family in familiesToRefresh {
            do {
                try await sharingService.syncFamilyDataToCloudKit(
                    for: family,
                    attachOrphanLocalData: false
                )
            } catch {
                logCloudKitShareError(
                    error,
                    context: "共有家族送信"
                )
            }

            do {
                try await sharingService.syncFamilyStateFromCloudKit(for: family)
            } catch {
                logCloudKitShareError(
                    error,
                    context: "共有家族同期"
                )
            }
        }

        updatePendingSharedFamilyRefreshSchedule()
    }

    private func cloudKitFamiliesForRefresh() -> [Family] {
        let storedFamilies = (try? modelContext.fetch(FetchDescriptor<Family>())) ?? families
        return storedFamilies.filter { $0.shareState != .localOnly }
    }

    private func logCloudKitShareError(_ error: Error, context: String) {
        CloudKitSharingDiagnostics.logError(context: context, error: error)
        #if DEBUG
        if let ckError = error as? CKError {
            print(
                "[CloudKitShare] \(context) に失敗: CKError(\(ckError.code.rawValue)) \(ckError.localizedDescription)"
            )
        } else {
            print("[CloudKitShare] \(context) に失敗: \(error.localizedDescription)")
        }
        #endif
    }

    private func showCloudKitShareSuccess(_ message: String, warning: Bool = false) {
        withAnimation {
            cloudKitShareWarning = warning
            cloudKitShareSuccessMessage = message
            cloudKitShareSuccessToken = UUID()
        }
    }

    private func updatePendingSharedFamilyRefreshSchedule() {
        let hasPendingSharedFamilies = cloudKitFamiliesForRefresh().contains {
            $0.cloudKitDatabaseScope == .sharedDatabase && $0.cloudKitPendingSync
        }

        guard hasPendingSharedFamilies else {
            pendingSharedFamilyRefreshTask?.cancel()
            pendingSharedFamilyRefreshTask = nil
            return
        }

        guard pendingSharedFamilyRefreshTask == nil else { return }

        pendingSharedFamilyRefreshTask = Task { @MainActor in
            defer { pendingSharedFamilyRefreshTask = nil }

            let retryIntervals: [UInt64] = [
                5_000_000_000,
                10_000_000_000,
                20_000_000_000,
                30_000_000_000
            ]

            for interval in retryIntervals {
                do {
                    try await Task.sleep(nanoseconds: interval)
                } catch {
                    return
                }

                guard !Task.isCancelled else { return }
                await refreshCloudKitSharedFamilies()
                guard cloudKitFamiliesForRefresh().contains(where: {
                    $0.cloudKitDatabaseScope == .sharedDatabase && $0.cloudKitPendingSync
                }) else {
                    return
                }
            }
        }
    }

    private func dismissCloudKitShareSuccessBanner() {
        guard cloudKitShareSuccessMessage != nil else { return }
        withAnimation {
            cloudKitShareSuccessMessage = nil
        }
    }
}

private struct CloudKitShareSuccessBanner: View {
    let message: String
    var warning = false
    let onDismiss: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: warning ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                .font(.title3)
                .foregroundStyle(warning ? AppTheme.color(for: .imminent) : AppTheme.accent)
            Text(message)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(AppTheme.ink)
                .multilineTextAlignment(.leading)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
            Button(action: onDismiss) {
                Image(systemName: "xmark")
                    .font(.footnote.weight(.bold))
                    .foregroundStyle(AppTheme.inkSecondary)
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(PressableButtonStyle(scale: 0.9))
            .accessibilityLabel("共有状態のメッセージを閉じる")
        }
        .padding(.leading, 16)
        .padding(.trailing, 4)
        .padding(.vertical, 4)
        .glassSurface(in: RoundedRectangle(cornerRadius: 20, style: .continuous))
    }
}

private struct RelayPendingApprovalBanner: View {
    let count: Int
    let onTapReview: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "checkmark.shield.fill")
                .font(.title3)
                .foregroundStyle(AppTheme.accent)

            Text("AIからの承認待ちが \(count) 件あります")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(AppTheme.ink)
                .multilineTextAlignment(.leading)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)

            Button("確認", action: onTapReview)
                .font(.subheadline.weight(.bold))
                .buttonStyle(.borderedProminent)
                .tint(AppTheme.accent)
                .controlSize(.small)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .glassSurface(in: RoundedRectangle(cornerRadius: 20, style: .continuous))
    }
}

private struct InitialLanguageSelectionView: View {
    @Environment(LocalizationController.self) private var localizationController

    let onContinue: () -> Void

    var body: some View {
        ZStack {
            AppBackground()

            ScrollView {
                VStack(spacing: 24) {
                    VStack(spacing: 12) {
                        Image(systemName: "globe")
                            .font(.system(size: 36, weight: .semibold))
                            .foregroundStyle(AppTheme.accentInk)
                            .frame(width: 84, height: 84)
                            .background(AppTheme.accentSoft, in: Circle())
                            .accessibilityHidden(true)

                        Text("Stockpileへようこそ")
                            .font(.system(.title, design: .rounded, weight: .bold))
                            .foregroundStyle(AppTheme.ink)
                            .multilineTextAlignment(.center)

                        Text("最初に表示する言語")
                            .font(.title3.weight(.semibold))
                            .foregroundStyle(AppTheme.ink)
                            .multilineTextAlignment(.center)

                        Text("システムの言語のままでも進められます")
                            .font(.subheadline)
                            .foregroundStyle(AppTheme.inkSecondary)
                            .multilineTextAlignment(.center)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(.top, 28)
                    .riseIn()

                    VStack(spacing: 12) {
                        ForEach(Array(AppLanguage.allCases.enumerated()), id: \.element.id) { index, language in
                            Button {
                                localizationController.selectLanguage(language)
                            } label: {
                                LanguageOptionCard(
                                    title: language.displayName,
                                    isSelected: localizationController.selectedLanguage == language
                                )
                            }
                            .buttonStyle(PressableButtonStyle(scale: 0.98))
                            .riseIn(index: index + 1)
                        }
                    }
                }
                .padding(.horizontal, 20)
                .padding(.bottom, 24)
            }
        }
        .safeAreaInset(edge: .bottom) {
            Button("続ける") {
                onContinue()
            }
            .buttonStyle(PrimaryActionButtonStyle())
            .padding(.horizontal, 20)
            .padding(.top, 12)
            .padding(.bottom, 8)
            .background {
                Rectangle()
                    .fill(.ultraThinMaterial)
                    .ignoresSafeArea(edges: .bottom)
            }
        }
        .localizedRefresh()
    }
}

private struct LanguageOptionCard: View {
    let title: String
    let isSelected: Bool

    var body: some View {
        HStack(spacing: 14) {
            Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                .font(.title3.weight(.semibold))
                .foregroundStyle(isSelected ? AppTheme.accent : AppTheme.inkSecondary.opacity(0.5))

            Text(title)
                .font(.body.weight(.semibold))
                .foregroundStyle(AppTheme.ink)
                .multilineTextAlignment(.leading)

            Spacer(minLength: 0)
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 16)
        .frame(minHeight: 56)
        .background {
            if isSelected {
                RoundedRectangle(cornerRadius: 20, style: .continuous)
                    .fill(AppTheme.accentSoft)
                    .overlay {
                        RoundedRectangle(cornerRadius: 20, style: .continuous)
                            .strokeBorder(AppTheme.accent, lineWidth: 1.5)
                    }
            } else {
                Color.clear.cardSurface(radius: 20)
            }
        }
        .contentShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

#Preview {
    ContentView()
        .modelContainer(for: [Family.self, User.self, Bag.self, Item.self, NotificationSettings.self], inMemory: true)
        .environment(PremiumAccessManager.shared)
}

/// ContentView の body で毎回組み立てていた文字列を、品目が変わったときだけ作り直す
@MainActor
private final class ContentViewSignatureCache {
    private var notificationItemSignature: Int?
    private var notificationSettingsSignature: String?
    private var notificationValue = ""
    private var snapshotItemSignature: Int?
    private var snapshotFamilyKey: String?
    private var snapshotValue = ""

    func notificationSignature(items: [Item], settings: NotificationSettings?) -> String {
        let itemKey = Self.itemSignature(items)
        let languageKey = "\(AppLanguage.current.rawValue):\(AppLanguage.currentLanguageCandidates.first ?? "")"
        let settingsKey = "\(languageKey)#\(settings.map(Self.settingsSignature) ?? "missing")"
        if itemKey != notificationItemSignature || settingsKey != notificationSettingsSignature {
            notificationItemSignature = itemKey
            notificationSettingsSignature = settingsKey
            notificationValue = Self.makeNotificationSignature(items: items, settings: settings)
        }
        return notificationValue
    }

    func snapshotFingerprint(items: [Item], family: Family?) -> String {
        let itemKey = Self.itemSignature(items)
        let familyKey = family.map { "\($0.id.uuidString)|\($0.name)" } ?? "none"
        if itemKey != snapshotItemSignature || familyKey != snapshotFamilyKey {
            snapshotItemSignature = itemKey
            snapshotFamilyKey = familyKey
            snapshotValue = SnapshotFingerprint.compute(items: items, familyName: family?.name)
        }
        return snapshotValue
    }

    private static func settingsSignature(_ settings: NotificationSettings) -> String {
        [
            settings.isEnabled ? "1" : "0",
            settings.notificationTimingSignature,
            "\(settings.notificationHour)",
            "\(settings.notificationMinute)"
        ].joined(separator: ":")
    }

    private static func makeNotificationSignature(
        items: [Item],
        settings: NotificationSettings?
    ) -> String {
        let settingsKey = settings.map(Self.settingsSignature) ?? "missing"
        let languageKey = "\(AppLanguage.current.rawValue):\(AppLanguage.currentLanguageCandidates.first ?? "")"
        let itemSignature = items
            .map { item in
                "\(item.id.uuidString):\(item.expiryDate?.timeIntervalSince1970 ?? -1):\(item.quantity)"
            }
            .sorted()
            .joined(separator: "|")
        return "\(languageKey)#\(settingsKey)#\(itemSignature)"
    }

    private static func itemSignature(_ items: [Item]) -> Int {
        var hasher = Hasher()
        for item in items {
            hasher.combine(item.id)
            hasher.combine(item.name)
            hasher.combine(item.janCode)
            hasher.combine(item.quantity)
            hasher.combine(item.expiryDate)
            hasher.combine(item.locationNote)
            hasher.combine(item.category)
            hasher.combine(item.updatedAt)
            hasher.combine(item.createdAt)
            hasher.combine(item.bag?.id)
            hasher.combine(item.bag?.name)
        }
        return hasher.finalize()
    }
}
