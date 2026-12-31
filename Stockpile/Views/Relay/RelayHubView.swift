import SwiftData
import SwiftUI
import UIKit

/// AI連携（MCP）の統合1画面ハブ（ステータス・承認待ち・接続・権限・通知・診断・管理）
struct RelayHubView: View {
    @Environment(\.modelContext) private var modelContext
    @Environment(Router.self) private var router

    @Query(sort: \Item.createdAt, order: .forward) private var items: [Item]
    @Query private var bags: [Bag]
    @Query private var categories: [CustomCategory]
    @Query(sort: \Family.createdAt, order: .reverse) private var families: [Family]

    @State private var configStore = RelayConfigurationStore.shared
    @State private var permissionStore = RelayPermissionStore.shared
    @State private var coordinator = RelayApprovalCoordinator.shared
    @State private var auditStore = RelayAuditLogStore.shared

    // Step 1: 同意と接続
    @State private var isStep1Expanded: Bool
    @State private var deepLinkInput = ""
    @State private var relayURLString: String
    @State private var pairingToken: String
    @State private var pendingTokenId: String?
    @State private var authToken: String
    @State private var isAdvancedAuthExpanded = false
    @State private var showConsentSheet = false
    @State private var isRedeeming = false

    // Step 2: 権限と緊急停止
    @State private var expandedCapabilityGroups: Set<String> = []
    @State private var showKillSwitchConfirmAlert = false
    @State private var showResetAllConfirmAlert = false
    @State private var isSyncingPermissions = false
    @State private var isProcessingPermissionAction = false

    // Step 3: 承認通知
    @State private var isStep3Expanded: Bool
    @State private var copiedFeedback: String?

    // Step 4: 接続診断・手動同期
    @State private var isStep4Expanded = false
    @State private var diagnostics: RelayDiagnosticsResponse?
    @State private var isCheckingDiagnostics = false
    @State private var isPushingSnapshot = false

    // 補助・管理
    @State private var isTrashExpanded = false
    @State private var didInitializeTrashExpansion = false
    @State private var trashFeedbackMessage: String?
    @State private var showRevokeConsentAlert = false

    @State private var feedbackBanner: FeedbackBanner?

    private enum FeedbackBanner: Equatable {
        case success(String)
        case info(String)
        case warning(String)
        case error(String)
    }

    private struct CapabilityGroup: Identifiable {
        let id: String
        let title: String
        let icon: String
        let capabilities: [RelayCapability]
    }

    init(
        initialRelayURL: URL? = nil,
        initialPairingToken: String? = nil,
        initialTokenId: String? = nil
    ) {
        let store = RelayConfigurationStore.shared
        let permissions = RelayPermissionStore.shared
        let hasPrefill = initialRelayURL != nil || initialPairingToken != nil || initialTokenId != nil
        let isConnected = store.isPaired && permissions.consentEnabled

        _relayURLString = State(initialValue: initialRelayURL?.absoluteString ?? store.relayBaseURLString)
        _pairingToken = State(initialValue: initialPairingToken ?? "")
        _pendingTokenId = State(initialValue: initialTokenId)
        _authToken = State(initialValue: store.readAuthToken() ?? "")
        _isStep1Expanded = State(initialValue: !isConnected || hasPrefill)
        _isStep3Expanded = State(initialValue: isConnected)
    }

    // MARK: - Derived State

    private var currentFamily: Family? {
        CurrentFamilyResolver.currentFamily(from: families)
    }

    private var scopedItems: [Item] {
        InventoryStore.scopedItems(items, family: currentFamily)
    }

    private var scopedBags: [Bag] {
        InventoryStore.scopedBags(bags, family: currentFamily)
    }

    private var scopedCategories: [CustomCategory] {
        InventoryStore.scopedCustomCategories(categories, family: currentFamily)
    }

    private var isSharedFamily: Bool {
        currentFamily?.isCloudKitSharedFamily ?? false
    }

    private var isConnected: Bool {
        configStore.isPaired && permissionStore.consentEnabled
    }

    private var connectionStatusLabel: String {
        if permissionStore.killSwitchEnabled {
            return "停止中"
        }
        return isConnected ? "接続済み" : "未設定"
    }

    private var connectionStatusTint: Color {
        if permissionStore.killSwitchEnabled {
            return .red
        }
        return isConnected ? AppTheme.accent : AppTheme.inkSecondary
    }

    private var validatedURL: URL? {
        RelayURLValidator.validate(relayURLString)
    }

    private var canProceedToConsent: Bool {
        validatedURL != nil
            && !pairingToken.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !isRedeeming
    }

    private var canRunDiagnostics: Bool {
        configStore.validatedRelayBaseURL != nil && !isCheckingDiagnostics
    }

    private var canPushSnapshot: Bool {
        configStore.isPaired
            && configStore.validatedRelayBaseURL != nil
            && permissionStore.consentEnabled
            && !permissionStore.killSwitchEnabled
            && !isPushingSnapshot
    }

    private var capabilityGroups: [CapabilityGroup] {
        [
            CapabilityGroup(
                id: "read",
                title: "読み取り",
                icon: "doc.text.magnifyingglass",
                capabilities: [.readStatus, .readItems, .readExpiring, .readRestock, .readGet]
            ),
            CapabilityGroup(
                id: "item",
                title: "アイテム操作",
                icon: "shippingbox",
                capabilities: [.itemAdd, .itemUpdate, .itemAdjustQuantity, .itemDelete]
            ),
            CapabilityGroup(
                id: "bag",
                title: "収納場所（バッグ）操作",
                icon: "bag",
                capabilities: [.bagAdd, .bagRename, .bagDelete]
            ),
            CapabilityGroup(
                id: "category",
                title: "カスタムカテゴリ操作",
                icon: "tag",
                capabilities: [.categoryAdd, .categoryRename, .categoryDelete]
            )
        ]
    }

    private var trashedItems: [Item] {
        InventoryStore.scopedItems(items, family: currentFamily, includeDeleted: true)
            .filter(\.isDeleted)
            .sorted { ($0.deletedAt ?? .distantPast) > ($1.deletedAt ?? .distantPast) }
    }

    private var trashedBags: [Bag] {
        InventoryStore.scopedBags(bags, family: currentFamily, includeDeleted: true)
            .filter(\.isDeleted)
            .sorted { ($0.deletedAt ?? .distantPast) > ($1.deletedAt ?? .distantPast) }
    }

    private var trashedCategories: [CustomCategory] {
        InventoryStore.scopedCustomCategories(categories, family: currentFamily, includeDeleted: true)
            .filter(\.isDeleted)
            .sorted { ($0.deletedAt ?? .distantPast) > ($1.deletedAt ?? .distantPast) }
    }

    private var totalTrashCount: Int {
        trashedItems.count + trashedBags.count + trashedCategories.count
    }

    private var killSwitchBinding: Binding<Bool> {
        Binding(
            get: { permissionStore.killSwitchEnabled },
            set: { newValue in
                if newValue {
                    showKillSwitchConfirmAlert = true
                } else {
                    permissionStore.setKillSwitch(false)
                    Task {
                        await syncPermissionsToServer()
                        feedbackBanner = .info("緊急停止（キルスイッチ）を解除しました。")
                    }
                }
            }
        )
    }

    // MARK: - Body

    var body: some View {
        ZStack {
            AppTheme.background.ignoresSafeArea()

            ScrollView {
                VStack(spacing: 16) {
                    if permissionStore.killSwitchEnabled {
                        killSwitchWarningBanner
                    }

                    if let feedbackBanner {
                        bannerView(feedbackBanner)
                    }

                    statusHeaderCard
                    pendingApprovalsCard
                    step1ConnectionSection
                    step2PermissionsSection
                    step3NotificationSection
                    step4DiagnosticsSection
                    managementSection
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 16)
            }
        }
        .tint(AppTheme.accent)
        .navigationTitle("AI連携（MCP）")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                if isSyncingPermissions || isProcessingPermissionAction {
                    ProgressView()
                }
            }
        }
        .sheet(isPresented: $showConsentSheet) {
            RelayConsentSheet(
                relayURLString: validatedURL?.absoluteString ?? relayURLString,
                itemCount: scopedItems.count,
                isSharedFamily: isSharedFamily,
                onAgree: {
                    Task { await redeemAndActivate() }
                },
                onCancel: {}
            )
        }
        .alert("外部連携をすべて停止しますか？", isPresented: $showKillSwitchConfirmAlert) {
            Button("キャンセル", role: .cancel) {}
            Button("停止する", role: .destructive) {
                Task {
                    isProcessingPermissionAction = true
                    permissionStore.setKillSwitch(true)
                    feedbackBanner = .info("この端末でAI連携（MCP）の操作と旧Museへの送信を停止しました。")
                    await coordinator.handleKillSwitchActivated()
                    if configStore.isPaired, coordinator.lastErrorMessage != nil {
                        feedbackBanner = .warning("この端末では停止しましたが、連携サーバーへの反映を確認できませんでした。")
                    }
                    await syncPermissionsToServer()
                    isProcessingPermissionAction = false
                }
            }
        } message: {
            Text("AI連携（MCP）からの操作と旧Museの自動・手動送信を停止します。すでに送信済みのデータは取り消せません。")
        }
        .alert("すべての能力を「不可」に戻しますか？", isPresented: $showResetAllConfirmAlert) {
            Button("キャンセル", role: .cancel) {}
            Button("すべて不可に戻す", role: .destructive) {
                permissionStore.resetAllToDenied()
                Task {
                    await syncPermissionsToServer()
                    feedbackBanner = .info("全15機能の権限を「不可」にリセットしました。")
                }
            }
        } message: {
            Text("読み取り・書き込みを含む全15機能の権限設定が初期値（不可）に戻ります。")
        }
        .alert("同意を撤回して連携サーバー上のデータを削除しますか？", isPresented: $showRevokeConsentAlert) {
            Button("キャンセル", role: .cancel) {}
            Button("撤回して削除", role: .destructive) {
                Task {
                    isProcessingPermissionAction = true
                    defer { isProcessingPermissionAction = false }
                    do {
                        try await coordinator.revokeConsentAndDeleteRelayData()
                        isStep1Expanded = true
                        isStep3Expanded = false
                        feedbackBanner = .success("同意を撤回し、連携サーバー上のデータを削除しました。")
                    } catch {
                        feedbackBanner = .error("同意の撤回または連携サーバー上のデータ削除に失敗しました: \(error.localizedDescription)")
                    }
                }
            }
        } message: {
            Text("連携サーバーへの送信を即時停止し、連携サーバー上のキャッシュ・承認待ちコマンド・処理結果を削除します。全機能の権限も「不可」にリセットされます。")
        }
        .task {
            if !didInitializeTrashExpansion {
                isTrashExpanded = totalTrashCount > 0
                didInitializeTrashExpansion = true
            }
            await coordinator.refreshPendingCommands(
                modelContext: modelContext,
                family: currentFamily
            )
        }
    }

    // MARK: - Top Banners

    private var killSwitchWarningBanner: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: "hand.raised.fill")
                .font(.title3)
                .foregroundStyle(.white)
                .padding(8)
                .background(Color.red, in: Circle())

            VStack(alignment: .leading, spacing: 4) {
                Text("緊急停止（キルスイッチ）が有効です")
                    .font(.subheadline.weight(.bold))
                    .foregroundStyle(.red)
                Text("AI連携（MCP）からの操作と旧Museへの送信を停止中です。「権限と緊急停止」から解除できます。")
                    .font(.caption)
                    .foregroundStyle(AppTheme.ink)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.red.opacity(0.12), in: RoundedRectangle(cornerRadius: AppTheme.cardRadius, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: AppTheme.cardRadius, style: .continuous)
                .stroke(Color.red.opacity(0.35), lineWidth: 1)
        )
    }

    private func bannerView(_ banner: FeedbackBanner) -> some View {
        let icon: String
        let color: Color
        let message: String

        switch banner {
        case .success(let text):
            icon = "checkmark.circle.fill"
            color = AppTheme.accent
            message = text
        case .info(let text):
            icon = "info.circle.fill"
            color = .blue
            message = text
        case .warning(let text):
            icon = "exclamationmark.triangle.fill"
            color = .orange
            message = text
        case .error(let text):
            icon = "exclamationmark.circle.fill"
            color = .red
            message = text
        }

        return HStack(alignment: .top, spacing: 10) {
            Image(systemName: icon)
                .foregroundStyle(color)
                .padding(.top, 1)
            Text(message)
                .font(.footnote)
                .foregroundStyle(AppTheme.ink)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
            Button {
                feedbackBanner = nil
            } label: {
                Image(systemName: "xmark")
                    .font(.caption.weight(.bold))
                    .foregroundStyle(AppTheme.inkSecondary)
            }
            .buttonStyle(.plain)
        }
        .padding(14)
        .background(color.opacity(0.12), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .stroke(color.opacity(0.30), lineWidth: 1)
        )
    }

    // MARK: - Status Header Card

    private var statusHeaderCard: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 8) {
                Label("連携ステータス", systemImage: "antenna.radiowaves.left.and.right")
                    .font(.headline)
                    .foregroundStyle(AppTheme.ink)

                Spacer()

                statusPill(
                    text: connectionStatusLabel,
                    foreground: permissionStore.killSwitchEnabled ? .red : (isConnected ? AppTheme.accentInk : AppTheme.inkSecondary),
                    background: permissionStore.killSwitchEnabled ? Color.red.opacity(0.14) : (isConnected ? AppTheme.accentSoft : AppTheme.softFill)
                )

                statusPill(
                    text: permissionStore.consentEnabled ? "同意 ON" : "同意 OFF",
                    foreground: permissionStore.consentEnabled ? AppTheme.accentInk : AppTheme.inkSecondary,
                    background: permissionStore.consentEnabled ? AppTheme.accentSoft : AppTheme.softFill
                )
            }

            LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 10) {
                statusMetricTile(
                    title: "接続先",
                    value: connectionStatusLabel,
                    subtitle: configStore.validatedRelayBaseURL?.host ?? "未設定",
                    icon: isConnected ? "link.circle.fill" : "link.circle",
                    tint: connectionStatusTint
                )

                statusMetricTile(
                    title: "有効な能力",
                    value: "\(permissionStore.enabledCapabilitiesCount) / \(RelayCapability.allCases.count)",
                    subtitle: permissionStore.killSwitchEnabled ? "緊急停止中" : "個別権限で管理",
                    icon: "slider.horizontal.3",
                    tint: permissionStore.enabledCapabilitiesCount > 0 ? AppTheme.accent : AppTheme.inkSecondary
                )
            }

            HStack(spacing: 8) {
                Image(systemName: "clock.arrow.circlepath")
                    .font(.caption)
                    .foregroundStyle(AppTheme.inkSecondary)
                Text("最終データ送信:")
                    .font(.caption)
                    .foregroundStyle(AppTheme.inkSecondary)
                Spacer()
                Text(Self.formatOptionalDate(configStore.lastSnapshotPushedAt))
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(AppTheme.ink)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 9)
            .background(AppTheme.softFill, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        }
        .padding(16)
        .background(AppTheme.card, in: RoundedRectangle(cornerRadius: AppTheme.cardRadius, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: AppTheme.cardRadius, style: .continuous)
                .stroke(AppTheme.cardStroke, lineWidth: 1)
        )
    }

    private func statusPill(text: String, foreground: Color, background: Color) -> some View {
        Text(text)
            .font(.caption2.weight(.bold))
            .foregroundStyle(foreground)
            .padding(.horizontal, 9)
            .padding(.vertical, 4)
            .background(background, in: Capsule())
    }

    private func statusMetricTile(
        title: String,
        value: String,
        subtitle: String,
        icon: String,
        tint: Color
    ) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: icon)
                    .foregroundStyle(tint)
                Text(title)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(AppTheme.inkSecondary)
            }

            Text(value)
                .font(.title3.weight(.bold))
                .foregroundStyle(AppTheme.ink)

            Text(subtitle)
                .font(.caption2)
                .foregroundStyle(AppTheme.inkSecondary)
                .lineLimit(1)
                .truncationMode(.middle)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(AppTheme.softFill, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
    }

    // MARK: - Pending Approvals Card

    private var pendingApprovalsCard: some View {
        let pendingCount = coordinator.pendingItems.count
        let hasPending = pendingCount > 0

        return VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                Image(systemName: hasPending ? "bell.badge.fill" : "checkmark.seal.fill")
                    .font(.title2)
                    .foregroundStyle(hasPending ? .orange : AppTheme.accent)

                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 8) {
                        Text("承認待ちの操作")
                            .font(.headline)
                            .foregroundStyle(AppTheme.ink)

                        if hasPending {
                            Text("\(pendingCount)件")
                                .font(.caption.weight(.bold))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 8)
                                .padding(.vertical, 3)
                                .background(Color.orange, in: Capsule())
                        }
                    }

                    Text(
                        hasPending
                            ? "実差分を確認して、Face ID 等で承認または却下してください。"
                            : "現在、承認待ちの AI 操作はありません。"
                    )
                    .font(.caption)
                    .foregroundStyle(AppTheme.inkSecondary)
                }

                Spacer()

                Button {
                    Task {
                        await coordinator.refreshPendingCommands(
                            modelContext: modelContext,
                            family: currentFamily
                        )
                    }
                } label: {
                    if coordinator.isLoading {
                        ProgressView()
                            .controlSize(.small)
                    } else {
                        Image(systemName: "arrow.clockwise")
                            .font(.subheadline.weight(.semibold))
                    }
                }
                .buttonStyle(.bordered)
                .tint(AppTheme.accent)
                .disabled(coordinator.isLoading)
                .accessibilityLabel("承認待ちを再取得")
            }

            if let errorMessage = coordinator.lastErrorMessage, !errorMessage.isEmpty {
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.red)
                        .padding(.top, 1)
                    VStack(alignment: .leading, spacing: 6) {
                        Text(errorMessage)
                            .font(.caption)
                            .foregroundStyle(AppTheme.ink)
                            .fixedSize(horizontal: false, vertical: true)
                        Button("再試行") {
                            Task {
                                await coordinator.refreshPendingCommands(
                                    modelContext: modelContext,
                                    family: currentFamily
                                )
                            }
                        }
                        .font(.caption.weight(.bold))
                        .buttonStyle(.bordered)
                        .tint(.red)
                        .disabled(coordinator.isLoading)
                    }
                }
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.red.opacity(0.08), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            }

            Button {
                router.presentReplacingCurrent(.relayApproval(commandId: nil))
            } label: {
                HStack {
                    Image(systemName: "checkmark.shield")
                    Text(hasPending ? "承認シートを開く（\(pendingCount)件）" : "承認シートを開く")
                        .font(.subheadline.weight(.bold))
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 10)
            }
            .buttonStyle(.borderedProminent)
            .tint(hasPending ? .orange : AppTheme.accent)
        }
        .padding(16)
        .background(
            RoundedRectangle(cornerRadius: AppTheme.cardRadius, style: .continuous)
                .fill(hasPending ? Color.orange.opacity(0.08) : AppTheme.card)
        )
        .overlay(
            RoundedRectangle(cornerRadius: AppTheme.cardRadius, style: .continuous)
                .stroke(hasPending ? Color.orange.opacity(0.45) : AppTheme.cardStroke, lineWidth: hasPending ? 1.5 : 1)
        )
    }

    // MARK: - Step 1: Consent & Connection

    private var step1ConnectionSection: some View {
        VStack(alignment: .leading, spacing: 0) {
            if isConnected {
                DisclosureGroup(isExpanded: $isStep1Expanded) {
                    step1Content
                        .padding(.top, 14)
                } label: {
                    stepHeader(number: 1, title: "同意と接続", badge: "接続済み")
                }
                .tint(AppTheme.inkSecondary)
            } else {
                VStack(alignment: .leading, spacing: 14) {
                    stepHeader(number: 1, title: "同意と接続", badge: "未設定")
                    step1Content
                }
            }
        }
        .padding(16)
        .background(AppTheme.card, in: RoundedRectangle(cornerRadius: AppTheme.cardRadius, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: AppTheme.cardRadius, style: .continuous)
                .stroke(AppTheme.cardStroke, lineWidth: 1)
        )
    }

    private var step1Content: some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 6) {
                Text("ペアリング URL を貼り付けて自動展開（任意）")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(AppTheme.inkSecondary)

                HStack(spacing: 8) {
                    TextField("stockpile://pair?relay=...&token=...", text: $deepLinkInput)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.URL)
                        .font(.footnote.monospaced())
                        .padding(10)
                        .background(AppTheme.softFill, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                        .onChange(of: deepLinkInput) { _, newValue in
                            applyDeepLinkIfValid(newValue, showErrorIfInvalid: false)
                        }

                    Button {
                        if let pasted = UIPasteboard.general.string {
                            deepLinkInput = pasted
                            applyDeepLinkIfValid(pasted, showErrorIfInvalid: true)
                        }
                    } label: {
                        Label("貼付", systemImage: "doc.on.clipboard")
                            .font(.caption.weight(.semibold))
                    }
                    .buttonStyle(SecondaryActionButtonStyle())
                }
            }

            Divider()

            VStack(alignment: .leading, spacing: 6) {
                Text("連携サーバー URL（http / https）")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(AppTheme.inkSecondary)

                TextField("https://mcp.example.ts.net", text: $relayURLString)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .keyboardType(.URL)
                    .font(.footnote.monospaced())
                    .padding(10)
                    .background(AppTheme.softFill, in: RoundedRectangle(cornerRadius: 12, style: .continuous))

                if !relayURLString.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && validatedURL == nil {
                    Text("認証情報を含まない有効な http / https URL を入力してください。")
                        .font(.caption2)
                        .foregroundStyle(.red)
                }
            }

            VStack(alignment: .leading, spacing: 6) {
                Text("ペアリングトークン")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(AppTheme.inkSecondary)

                SecureField("連携サーバー発行のワンタイムトークン", text: $pairingToken)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .font(.footnote.monospaced())
                    .padding(10)
                    .background(AppTheme.softFill, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            }

            DisclosureGroup("詳細オプション", isExpanded: $isAdvancedAuthExpanded) {
                VStack(alignment: .leading, spacing: 6) {
                    Text("内部認証トークン（任意・Keychain 保存）")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(AppTheme.inkSecondary)

                    SecureField("X-Internal-Auth / Bearer トークン", text: $authToken)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .font(.footnote.monospaced())
                        .padding(10)
                        .background(AppTheme.softFill, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                }
                .padding(.top, 8)
            }
            .font(.caption.weight(.semibold))
            .foregroundStyle(AppTheme.inkSecondary)

            Button {
                feedbackBanner = nil
                showConsentSheet = true
            } label: {
                HStack(spacing: 8) {
                    if isRedeeming {
                        ProgressView()
                            .tint(.white)
                    } else {
                        Image(systemName: "checkmark.shield.fill")
                    }
                    Text(isRedeeming ? "接続中..." : "同意内容を確認して接続")
                }
                .frame(maxWidth: .infinity)
            }
            .buttonStyle(PrimaryActionButtonStyle())
            .disabled(!canProceedToConsent)
            .opacity(canProceedToConsent ? 1 : 0.55)
        }
    }

    // MARK: - Step 2: Permissions & Kill Switch

    private var step2PermissionsSection: some View {
        VStack(alignment: .leading, spacing: 14) {
            stepHeader(
                number: 2,
                title: "権限と緊急停止",
                badge: "\(permissionStore.enabledCapabilitiesCount) / \(RelayCapability.allCases.count)"
            )

            if !permissionStore.consentEnabled {
                HStack(alignment: .top, spacing: 10) {
                    Image(systemName: "hand.raised.fill")
                        .foregroundStyle(.orange)
                    Text("同意が有効になるまで、個別設定にかかわらずすべての能力は実効「不可」として扱われます。")
                        .font(.caption)
                        .foregroundStyle(AppTheme.inkSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.orange.opacity(0.10), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            }

            // 緊急キルスイッチ
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 10) {
                    Image(systemName: "exclamationmark.octagon.fill")
                        .font(.title3.weight(.bold))
                        .foregroundStyle(.red)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("外部連携をすべて停止")
                            .font(.subheadline.weight(.bold))
                            .foregroundStyle(.red)
                        Text("緊急キルスイッチ")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.red.opacity(0.85))
                    }
                    Spacer()
                    Toggle("外部連携をすべて停止", isOn: killSwitchBinding)
                        .labelsHidden()
                        .tint(.red)
                        .disabled(isProcessingPermissionAction)
                }

                Text(
                    permissionStore.killSwitchEnabled
                        ? "現在はAI連携（MCP）からの操作と旧Museへの送信を停止しています。"
                        : "オンにするとAI連携（MCP）からの操作と旧Museへの送信を止め、承認待ちコマンドを拒否します。"
                )
                .font(.caption)
                .foregroundStyle(AppTheme.inkSecondary)
                .fixedSize(horizontal: false, vertical: true)
            }
            .padding(14)
            .background(
                Color.red.opacity(permissionStore.killSwitchEnabled ? 0.14 : 0.06),
                in: RoundedRectangle(cornerRadius: 16, style: .continuous)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .stroke(Color.red.opacity(permissionStore.killSwitchEnabled ? 0.6 : 0.25), lineWidth: 1)
            )

            // 全15能力（4グループ別 DisclosureGroup）
            VStack(spacing: 10) {
                ForEach(capabilityGroups) { group in
                    capabilityGroupDisclosure(group)
                }
            }

            Button {
                showResetAllConfirmAlert = true
            } label: {
                Label("すべて不可に戻す", systemImage: "arrow.counterclockwise")
                    .font(.subheadline.weight(.semibold))
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 10)
            }
            .buttonStyle(.bordered)
            .tint(AppTheme.ink)
            .disabled(isProcessingPermissionAction)
        }
        .padding(16)
        .background(AppTheme.card, in: RoundedRectangle(cornerRadius: AppTheme.cardRadius, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: AppTheme.cardRadius, style: .continuous)
                .stroke(AppTheme.cardStroke, lineWidth: 1)
        )
    }

    private func capabilityGroupDisclosure(_ group: CapabilityGroup) -> some View {
        let enabledCount = group.capabilities.filter { permissionStore.level(for: $0) != .denied }.count
        let isExpanded = Binding<Bool>(
            get: { expandedCapabilityGroups.contains(group.id) },
            set: { expanded in
                if expanded {
                    expandedCapabilityGroups.insert(group.id)
                } else {
                    expandedCapabilityGroups.remove(group.id)
                }
            }
        )

        return DisclosureGroup(isExpanded: isExpanded) {
            VStack(spacing: 12) {
                ForEach(Array(group.capabilities.enumerated()), id: \.element.id) { index, capability in
                    if index > 0 {
                        Divider()
                    }
                    capabilityRow(capability)
                }
            }
            .padding(.top, 12)
        } label: {
            HStack(spacing: 8) {
                Image(systemName: group.icon)
                    .foregroundStyle(AppTheme.accent)
                    .font(.subheadline.weight(.semibold))
                    .frame(width: 22)
                Text(group.title)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(AppTheme.ink)
                Spacer()
                Text("\(enabledCount) / \(group.capabilities.count)")
                    .font(.caption.weight(.bold).monospacedDigit())
                    .foregroundStyle(enabledCount > 0 ? AppTheme.accentInk : AppTheme.inkSecondary)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(enabledCount > 0 ? AppTheme.accentSoft : AppTheme.card, in: Capsule())
            }
        }
        .padding(12)
        .background(AppTheme.softFill, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .tint(AppTheme.inkSecondary)
    }

    private func capabilityRow(_ capability: RelayCapability) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(capability.displayName)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(AppTheme.ink)
                Spacer()
                Text(capability.rawValue)
                    .font(.caption2.monospaced())
                    .foregroundStyle(AppTheme.inkSecondary)
            }

            Text(capability.summary)
                .font(.caption)
                .foregroundStyle(AppTheme.inkSecondary)
                .fixedSize(horizontal: false, vertical: true)

            if capability.isDestructive {
                HStack(spacing: 5) {
                    Image(systemName: "shield.lefthalf.filled")
                        .font(.caption2.weight(.semibold))
                    Text("削除系は承認制が上限（自動許可不可）")
                        .font(.caption2.weight(.semibold))
                }
                .foregroundStyle(.orange)
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(Color.orange.opacity(0.14), in: Capsule())
            }

            Picker(
                capability.displayName,
                selection: permissionBinding(for: capability)
            ) {
                ForEach(capability.selectableLevels) { level in
                    Text(level.displayName).tag(level)
                }
            }
            .pickerStyle(.segmented)
            .disabled(isProcessingPermissionAction)
        }
    }

    // MARK: - Step 3: Approval Notifications

    private var step3NotificationSection: some View {
        DisclosureGroup(isExpanded: $isStep3Expanded) {
            VStack(alignment: .leading, spacing: 14) {
                Picker("通知方式", selection: $configStore.notificationTransport) {
                    ForEach(RelayNotificationTransport.allCases) { transport in
                        Text(transport.displayName).tag(transport)
                    }
                }
                .pickerStyle(.segmented)

                switch configStore.notificationTransport {
                case .ntfy:
                    ntfyGuideSection
                case .apns:
                    apnsGuideSection
                }

                if let copiedFeedback {
                    Text(copiedFeedback)
                        .font(.caption2)
                        .foregroundStyle(AppTheme.accent)
                }
            }
            .padding(.top, 14)
        } label: {
            stepHeader(number: 3, title: "承認通知", badge: configStore.notificationTransport.displayName)
        }
        .tint(AppTheme.inkSecondary)
        .padding(16)
        .background(AppTheme.card, in: RoundedRectangle(cornerRadius: AppTheme.cardRadius, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: AppTheme.cardRadius, style: .continuous)
                .stroke(AppTheme.cardStroke, lineWidth: 1)
        )
    }

    private var ntfyGuideSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("ntfy アプリと URL Scheme を組み合わせることで、App Store 配布版でも軽量に承認通知を受け取れます。")
                .font(.footnote)
                .foregroundStyle(AppTheme.inkSecondary)
                .fixedSize(horizontal: false, vertical: true)

            VStack(alignment: .leading, spacing: 6) {
                Text("ntfy サーバー URL")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(AppTheme.inkSecondary)
                TextField("https://ntfy.sh", text: $configStore.ntfyBaseURLString)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .keyboardType(.URL)
                    .font(.footnote.monospaced())
                    .padding(10)
                    .background(AppTheme.softFill, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            }

            VStack(alignment: .leading, spacing: 6) {
                Text("ntfy トピック名")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(AppTheme.inkSecondary)
                TextField("例: stockpile-approval-xxxx", text: $configStore.ntfyTopic)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .font(.footnote.monospaced())
                    .padding(10)
                    .background(AppTheme.softFill, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            }

            VStack(alignment: .leading, spacing: 6) {
                Text("承認画面を開く URL Scheme")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(AppTheme.inkSecondary)

                HStack(spacing: 8) {
                    Text("stockpile://relay/approve")
                        .font(.caption.monospaced())
                        .foregroundStyle(AppTheme.ink)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)

                    Button {
                        copyToPasteboard("stockpile://relay/approve", label: "URL Scheme をコピーしました")
                    } label: {
                        Image(systemName: "doc.on.doc")
                            .font(.caption.weight(.semibold))
                    }
                    .buttonStyle(SecondaryActionButtonStyle())
                }
                .padding(10)
                .background(AppTheme.softFill, in: RoundedRectangle(cornerRadius: 12, style: .continuous))

                Text("通知のタップアクションに `stockpile://relay/approve?commandId=<ID>` を設定すると該当の承認画面へ直接移動します。")
                    .font(.caption2)
                    .foregroundStyle(AppTheme.inkSecondary)
            }
        }
    }

    private var apnsGuideSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("個人開発・自前サーバー運用では APNs デバイストークンを連携サーバー側へ登録することでネイティブプッシュ通知を利用できます。")
                .font(.footnote)
                .foregroundStyle(AppTheme.inkSecondary)
                .fixedSize(horizontal: false, vertical: true)

            VStack(alignment: .leading, spacing: 6) {
                Text("APNs デバイストークン")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(AppTheme.inkSecondary)

                if let token = configStore.readAPNsDeviceToken() {
                    HStack(spacing: 8) {
                        Text(token)
                            .font(.caption2.monospaced())
                            .foregroundStyle(AppTheme.ink)
                            .lineLimit(2)
                            .truncationMode(.middle)
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)

                        Button {
                            copyToPasteboard(token, label: "APNs トークンをコピーしました")
                        } label: {
                            Image(systemName: "doc.on.doc")
                                .font(.caption.weight(.semibold))
                        }
                        .buttonStyle(SecondaryActionButtonStyle())
                    }
                    .padding(10)
                    .background(AppTheme.softFill, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                } else {
                    Text("未取得（通知許可後に自動保存されます）")
                        .font(.caption)
                        .foregroundStyle(AppTheme.inkSecondary)
                        .padding(10)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(AppTheme.softFill, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                }
            }
        }
    }

    // MARK: - Step 4: Diagnostics & Manual Sync

    private var step4DiagnosticsSection: some View {
        DisclosureGroup(isExpanded: $isStep4Expanded) {
            VStack(alignment: .leading, spacing: 12) {
                Button {
                    Task { await runDiagnostics() }
                } label: {
                    HStack(spacing: 8) {
                        if isCheckingDiagnostics {
                            ProgressView()
                                .tint(.white)
                        } else {
                            Image(systemName: "stethoscope")
                        }
                        Text(isCheckingDiagnostics ? "診断中..." : "接続診断を実行")
                    }
                    .frame(maxWidth: .infinity)
                }
                .buttonStyle(PrimaryActionButtonStyle())
                .disabled(!canRunDiagnostics)
                .opacity(canRunDiagnostics ? 1 : 0.55)

                Button {
                    Task { await pushSnapshotNow() }
                } label: {
                    HStack(spacing: 8) {
                        if isPushingSnapshot {
                            ProgressView()
                        } else {
                            Image(systemName: "arrow.up.doc")
                        }
                        Text(isPushingSnapshot ? "送信中..." : "今すぐデータを送信")
                    }
                    .frame(maxWidth: .infinity)
                }
                .buttonStyle(SecondaryActionButtonStyle())
                .disabled(!canPushSnapshot)
                .opacity(canPushSnapshot ? 1 : 0.55)

                if !canPushSnapshot && !isPushingSnapshot {
                    Text("手動送信にはペアリング完了・明示的同意オン・緊急停止オフが必要です。")
                        .font(.caption2)
                        .foregroundStyle(AppTheme.inkSecondary)
                }

                if let diagnostics {
                    diagnosticsResultCard(diagnostics)
                }
            }
            .padding(.top, 14)
        } label: {
            stepHeader(
                number: 4,
                title: "接続診断・手動同期",
                badge: diagnostics.map { $0.ok ? "正常" : "異常" }
            )
        }
        .tint(AppTheme.inkSecondary)
        .padding(16)
        .background(AppTheme.card, in: RoundedRectangle(cornerRadius: AppTheme.cardRadius, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: AppTheme.cardRadius, style: .continuous)
                .stroke(AppTheme.cardStroke, lineWidth: 1)
        )
    }

    private func diagnosticsResultCard(_ result: RelayDiagnosticsResponse) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label("診断結果", systemImage: "checkmark.shield")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(AppTheme.ink)
                Spacer()
                statusPill(
                    text: result.ok ? "正常" : "異常",
                    foreground: result.ok ? AppTheme.accent : .red,
                    background: (result.ok ? AppTheme.accent : .red).opacity(0.14)
                )
            }

            Divider()

            diagnosticRow(
                label: "サーバー疎通",
                value: result.ok ? "OK" : "NG",
                valueColor: result.ok ? AppTheme.accent : .red
            )
            diagnosticRow(label: "サーバーバージョン", value: result.version ?? "不明")
            if let checkedAt = result.checkedAt {
                diagnosticRow(label: "診断時刻", value: checkedAt, monospaced: true)
            }

            Divider()

            diagnosticRow(
                label: "同意状態",
                value: result.consentEnabled ? "有効" : "無効",
                valueColor: result.consentEnabled ? AppTheme.accent : .orange
            )
            diagnosticRow(
                label: "緊急停止",
                value: result.killSwitch ? "オン（全停止中）" : "オフ",
                valueColor: result.killSwitch ? .red : AppTheme.ink
            )
            diagnosticRow(
                label: "承認待ち件数",
                value: "\(result.pendingCommandsCount) 件",
                valueColor: result.pendingCommandsCount > 0 ? .orange : AppTheme.ink
            )

            Divider()

            diagnosticRow(
                label: "データキャッシュ",
                value: result.snapshotCached ? "あり" : "なし",
                valueColor: result.snapshotCached ? AppTheme.accent : AppTheme.inkSecondary
            )
            if let generatedAt = result.snapshotGeneratedAt {
                diagnosticRow(label: "生成時刻", value: generatedAt, monospaced: true)
            }
            if let ageSeconds = result.snapshotAgeSeconds {
                diagnosticRow(label: "データ鮮度", value: Self.formattedAge(ageSeconds))
            }

            Divider()

            diagnosticRow(label: "通知プロバイダ", value: result.notifierProvider ?? "未設定")
            diagnosticRow(
                label: "通知設定状態",
                value: result.notifierConfigured ? "設定済み" : "未設定",
                valueColor: result.notifierConfigured ? AppTheme.accent : .orange
            )
        }
        .padding(14)
        .background(AppTheme.softFill, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
    }

    private func diagnosticRow(
        label: String,
        value: String,
        valueColor: Color = AppTheme.ink,
        monospaced: Bool = false
    ) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Text(label)
                .font(.caption)
                .foregroundStyle(AppTheme.inkSecondary)
            Spacer()
            Text(value)
                .font(monospaced ? .caption2.monospaced() : .caption.weight(.medium))
                .foregroundStyle(valueColor)
                .multilineTextAlignment(.trailing)
        }
    }

    // MARK: - Management Section (Trash / Audit / Revoke)

    private var managementSection: some View {
        VStack(spacing: 16) {
            trashSectionCard
            auditHistoryLinkCard
            revokeConsentCard
        }
    }

    private var trashSectionCard: some View {
        DisclosureGroup(isExpanded: $isTrashExpanded) {
            VStack(alignment: .leading, spacing: 12) {
                Text("AI からの削除操作で移動したアイテム・バッグは30日間保持されます。誤削除からの復元はこのアプリ内からのみ行えます。")
                    .font(.caption)
                    .foregroundStyle(AppTheme.inkSecondary)
                    .fixedSize(horizontal: false, vertical: true)

                if let feedback = trashFeedbackMessage {
                    HStack(spacing: 8) {
                        Image(systemName: "checkmark.circle.fill")
                            .foregroundStyle(AppTheme.accent)
                        Text(feedback)
                            .font(.caption)
                            .foregroundStyle(AppTheme.ink)
                        Spacer()
                    }
                    .padding(10)
                    .background(AppTheme.accentSoft, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                }

                if totalTrashCount == 0 {
                    Text("現在、ゴミ箱に入っているデータはありません。")
                        .font(.caption)
                        .foregroundStyle(AppTheme.inkSecondary)
                        .padding(.vertical, 4)
                } else {
                    VStack(spacing: 8) {
                        ForEach(trashedItems) { item in
                            trashRestoreRow(
                                icon: "shippingbox",
                                title: item.name,
                                detail: "アイテム・\(Self.formatDeletedLabel(item.deletedAt))"
                            ) {
                                restoreItem(item)
                            }
                        }

                        ForEach(trashedBags) { bag in
                            trashRestoreRow(
                                icon: "bag",
                                title: bag.name,
                                detail: "バッグ・\(Self.formatDeletedLabel(bag.deletedAt))"
                            ) {
                                restoreBag(bag)
                            }
                        }

                        ForEach(trashedCategories) { category in
                            trashRestoreRow(
                                icon: "tag",
                                title: category.name,
                                detail: "カスタムカテゴリ・\(Self.formatDeletedLabel(category.deletedAt))"
                            ) {
                                restoreCategory(category)
                            }
                        }
                    }
                }

                Button {
                    purgeExpiredTrash()
                } label: {
                    Label("期限切れゴミ箱を整理", systemImage: "sparkles")
                        .font(.subheadline.weight(.semibold))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 9)
                }
                .buttonStyle(.bordered)
                .tint(AppTheme.accent)
            }
            .padding(.top, 12)
        } label: {
            HStack {
                Label("30日ゴミ箱", systemImage: "trash")
                    .font(.headline)
                    .foregroundStyle(AppTheme.ink)
                Spacer()
                Text("\(totalTrashCount)件")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(AppTheme.inkSecondary)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 4)
                    .background(AppTheme.softFill, in: Capsule())
            }
        }
        .tint(AppTheme.inkSecondary)
        .padding(16)
        .background(AppTheme.card, in: RoundedRectangle(cornerRadius: AppTheme.cardRadius, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: AppTheme.cardRadius, style: .continuous)
                .stroke(AppTheme.cardStroke, lineWidth: 1)
        )
    }

    private func trashRestoreRow(
        icon: String,
        title: String,
        detail: String,
        onRestore: @escaping () -> Void
    ) -> some View {
        HStack(spacing: 10) {
            Image(systemName: icon)
                .foregroundStyle(AppTheme.inkSecondary)
                .frame(width: 24)

            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(AppTheme.ink)
                    .lineLimit(1)
                Text(detail)
                    .font(.caption2)
                    .foregroundStyle(AppTheme.inkSecondary)
            }

            Spacer()

            Button("復元") {
                onRestore()
            }
            .font(.caption.weight(.bold))
            .buttonStyle(.bordered)
            .tint(AppTheme.accent)
        }
        .padding(10)
        .background(AppTheme.softFill, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    private var auditHistoryLinkCard: some View {
        NavigationLink {
            RelayAuditHistoryView()
        } label: {
            HStack(spacing: 12) {
                Image(systemName: "list.bullet.rectangle.portrait")
                    .font(.title3)
                    .foregroundStyle(.purple)
                    .frame(width: 34, height: 34)
                    .background(Color.purple.opacity(0.12), in: RoundedRectangle(cornerRadius: 10, style: .continuous))

                VStack(alignment: .leading, spacing: 2) {
                    Text("監査履歴")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(AppTheme.ink)
                    Text("実行・承認・設定変更の記録（\(auditStore.entries.count)件）")
                        .font(.caption)
                        .foregroundStyle(AppTheme.inkSecondary)
                        .lineLimit(1)
                }

                Spacer()

                Image(systemName: "chevron.right")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(AppTheme.inkSecondary)
            }
            .padding(16)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .background(AppTheme.card, in: RoundedRectangle(cornerRadius: AppTheme.cardRadius, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: AppTheme.cardRadius, style: .continuous)
                .stroke(AppTheme.cardStroke, lineWidth: 1)
        )
    }

    private var revokeConsentCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: "trash.slash.fill")
                    .foregroundStyle(.red)
                Text("同意の撤回と連携データ削除")
                    .font(.headline)
                    .foregroundStyle(AppTheme.ink)
            }

            Text("AI連携（MCP）への同意を撤回すると、連携サーバーへの送信を即時停止し、連携サーバー上に保存されているキャッシュ・未処理コマンド・処理結果をすべて削除します。")
                .font(.caption)
                .foregroundStyle(AppTheme.inkSecondary)
                .fixedSize(horizontal: false, vertical: true)

            Button(role: .destructive) {
                showRevokeConsentAlert = true
            } label: {
                Label("同意を撤回して連携データを削除", systemImage: "xmark.shield.fill")
                    .font(.subheadline.weight(.semibold))
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 10)
            }
            .buttonStyle(.borderedProminent)
            .tint(.red)
            .disabled(isProcessingPermissionAction)
        }
        .padding(16)
        .background(AppTheme.card, in: RoundedRectangle(cornerRadius: AppTheme.cardRadius, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: AppTheme.cardRadius, style: .continuous)
                .stroke(Color.red.opacity(0.35), lineWidth: 1)
        )
    }

    // MARK: - Step Header Helper

    private func stepHeader(number: Int, title: String, badge: String? = nil) -> some View {
        HStack(spacing: 8) {
            Text("Step \(number)")
                .font(.caption.weight(.bold))
                .foregroundStyle(AppTheme.accentInk)
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(AppTheme.accentSoft, in: Capsule())

            Text(title)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(AppTheme.ink)

            Spacer()

            if let badge {
                Text(badge)
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(AppTheme.inkSecondary)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(AppTheme.softFill, in: Capsule())
            }
        }
    }

    // MARK: - Actions

    private func applyDeepLinkIfValid(_ raw: String, showErrorIfInvalid: Bool) {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        guard let url = URL(string: trimmed),
              let parsed = RelayDeepLink.parse(url)
        else {
            if showErrorIfInvalid {
                feedbackBanner = .error("有効な stockpile://pair URL として解析できませんでした。")
            }
            return
        }

        switch parsed {
        case .pair(let relayURL, let token, let tokenId):
            relayURLString = relayURL.absoluteString
            pairingToken = token
            pendingTokenId = tokenId
            feedbackBanner = .success("ペアリング URL から接続先とトークンを展開しました。")
        case .approve:
            if showErrorIfInvalid {
                feedbackBanner = .error("承認用 URL です。ペアリングには stockpile://pair?... を使用してください。")
            }
        }
    }

    private func redeemAndActivate() async {
        guard let baseURL = validatedURL else {
            feedbackBanner = .error("有効な連携サーバー URL を入力してください。")
            return
        }
        let trimmedPairingToken = pairingToken.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedPairingToken.isEmpty else {
            feedbackBanner = .error("ペアリングトークンを入力してください。")
            return
        }

        let trimmedAuth = authToken.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedAuthToken: String? = trimmedAuth.isEmpty ? nil : trimmedAuth

        isRedeeming = true
        defer { isRedeeming = false }

        let client = RelayAPIClient()
        do {
            let redeemed = try await client.redeemPairing(
                baseURL: baseURL,
                token: trimmedPairingToken,
                enableConsent: true,
                authToken: resolvedAuthToken
            )

            let finalURL = RelayURLValidator.validate(redeemed.relayUrl) ?? baseURL
            configStore.markPaired(
                relayURL: finalURL,
                tokenId: redeemed.tokenId.isEmpty ? pendingTokenId : redeemed.tokenId,
                authToken: resolvedAuthToken
            )
            permissionStore.grantConsent()

            try await client.syncPermissions(
                baseURL: finalURL,
                authToken: resolvedAuthToken,
                consentEnabled: permissionStore.consentEnabled,
                killSwitch: permissionStore.killSwitchEnabled,
                permissions: permissionStore.permissionsPayloadForRelay()
            )

            relayURLString = finalURL.absoluteString
            pairingToken = ""
            isStep1Expanded = false
            isStep3Expanded = true
            feedbackBanner = .success("接続と同意設定が完了しました。Step 2 から許可する操作を選択できます。")
        } catch let error as RelayAPIError {
            feedbackBanner = .error(error.localizedDescription)
        } catch {
            feedbackBanner = .error(error.localizedDescription)
        }
    }

    private func permissionBinding(for capability: RelayCapability) -> Binding<RelayPermissionLevel> {
        Binding(
            get: { permissionStore.level(for: capability) },
            set: { newLevel in
                permissionStore.setLevel(newLevel, for: capability)
                Task {
                    await syncPermissionsToServer()
                }
            }
        )
    }

    private func syncPermissionsToServer() async {
        guard configStore.isPaired,
              permissionStore.consentEnabled,
              let baseURL = configStore.validatedRelayBaseURL
        else {
            return
        }

        isSyncingPermissions = true
        defer { isSyncingPermissions = false }

        do {
            try await RelayAPIClient().syncPermissions(
                baseURL: baseURL,
                authToken: configStore.readAuthToken(),
                consentEnabled: permissionStore.consentEnabled,
                killSwitch: permissionStore.killSwitchEnabled,
                permissions: permissionStore.permissionsPayloadForRelay()
            )
        } catch {
            feedbackBanner = .error("連携サーバーへの権限同期に失敗しました: \(error.localizedDescription)")
        }
    }

    private func runDiagnostics() async {
        guard let baseURL = configStore.validatedRelayBaseURL else {
            feedbackBanner = .error("有効な連携サーバー URL が設定されていません。")
            return
        }

        isCheckingDiagnostics = true
        feedbackBanner = nil
        defer { isCheckingDiagnostics = false }

        do {
            let response = try await RelayAPIClient().checkDiagnostics(
                baseURL: baseURL,
                authToken: configStore.readAuthToken()
            )
            diagnostics = response
            configStore.lastDiagnosticsAt = Date()
            if response.ok {
                feedbackBanner = .success("連携サーバーとの接続診断が完了しました。")
            } else {
                feedbackBanner = .warning("連携サーバーから異常ステータスが返されました。詳細を確認してください。")
            }
        } catch let error as RelayAPIError {
            feedbackBanner = .error(error.localizedDescription)
        } catch {
            feedbackBanner = .error(error.localizedDescription)
        }
    }

    private func pushSnapshotNow() async {
        isPushingSnapshot = true
        feedbackBanner = nil
        defer { isPushingSnapshot = false }

        let result = await RelaySnapshotPusher.shared.pushIfNeeded(
            items: scopedItems,
            bags: scopedBags,
            categories: scopedCategories,
            familyName: currentFamily?.name,
            force: true
        )

        switch result {
        case .pushed(let itemCount, let revision):
            feedbackBanner = .success("データを送信しました（\(itemCount) 件 / rev: \(revision.prefix(8))）。")
        case .skipped:
            feedbackBanner = .warning("送信条件を満たしていないためスキップされました。同意・緊急停止・ペアリング状態を確認してください。")
        case .failed(let message):
            feedbackBanner = .error("データ送信に失敗しました: \(message)")
        }
    }

    private func copyToPasteboard(_ text: String, label: String) {
        UIPasteboard.general.string = text
        copiedFeedback = label
    }

    private func restoreItem(_ item: Item) {
        guard InventoryStore.change(modelContext, family: currentFamily, changing: { journal in
            journal.remember(item)
            TrashRetentionService.restore(item)
        }) else {
            trashFeedbackMessage = L10n.string("変更を保存できませんでした。もう一度お試しください。")
            return
        }
        trashFeedbackMessage = "アイテム「\(item.name)」を復元しました。"
    }

    private func restoreBag(_ bag: Bag) {
        guard InventoryStore.change(modelContext, family: currentFamily, changing: { journal in
            journal.remember(bag)
            TrashRetentionService.restore(bag)
        }) else {
            trashFeedbackMessage = L10n.string("変更を保存できませんでした。もう一度お試しください。")
            return
        }
        trashFeedbackMessage = "バッグ「\(bag.name)」を復元しました。"
    }

    private func restoreCategory(_ category: CustomCategory) {
        guard InventoryStore.change(modelContext, family: currentFamily, changing: { journal in
            journal.remember(category)
            TrashRetentionService.restore(category)
        }) else {
            trashFeedbackMessage = L10n.string("変更を保存できませんでした。もう一度お試しください。")
            return
        }
        trashFeedbackMessage = "カテゴリ「\(category.name)」を復元しました。"
    }

    private func purgeExpiredTrash() {
        guard let purgedCount = TrashRetentionService.purgeExpiredTrashResult(
            in: modelContext,
            family: currentFamily,
            syncAfterSave: true
        ) else {
            trashFeedbackMessage = L10n.string("変更を保存できませんでした。もう一度お試しください。")
            return
        }
        if purgedCount > 0 {
            trashFeedbackMessage = "30日を超過したゴミ箱データを \(purgedCount) 件整理しました。"
        } else {
            trashFeedbackMessage = "30日を超過したゴミ箱データはありませんでした。"
        }
    }

    // MARK: - Formatting

    private static func formatOptionalDate(_ date: Date?) -> String {
        guard let date else { return "未送信" }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "ja_JP")
        formatter.dateFormat = "M/d HH:mm"
        return formatter.string(from: date)
    }

    private static func formatDeletedLabel(_ deletedAt: Date?) -> String {
        guard let deletedAt else { return "削除日時不明" }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "ja_JP")
        formatter.dateFormat = "M/d削除"
        return formatter.string(from: deletedAt)
    }

    private static func formattedAge(_ seconds: Int) -> String {
        if seconds < 60 {
            return "\(seconds) 秒前"
        }
        let minutes = seconds / 60
        if minutes < 60 {
            return "\(minutes) 分前（\(seconds) 秒）"
        }
        let hours = minutes / 60
        let remainingMinutes = minutes % 60
        return "\(hours) 時間 \(remainingMinutes) 分前"
    }
}
