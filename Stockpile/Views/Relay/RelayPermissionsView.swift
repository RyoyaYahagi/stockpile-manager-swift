import SwiftUI

/// AI連携（MCP）のキルスイッチ・機能別個別権限（全15能力）・同意撤回を管理する設定画面
struct RelayPermissionsView: View {
    @State private var permissionStore = RelayPermissionStore.shared
    @State private var configStore = RelayConfigurationStore.shared

    @State private var showKillSwitchConfirmAlert = false
    @State private var showResetAllConfirmAlert = false
    @State private var showRevokeConsentAlert = false
    @State private var isSyncing = false
    @State private var isProcessingAction = false
    @State private var statusBanner: StatusBanner?

    private enum StatusBanner: Equatable {
        case success(String)
        case info(String)
        case error(String)
    }

    private struct CapabilityGroup: Identifiable {
        let id: String
        let title: String
        let icon: String
        let capabilities: [RelayCapability]
    }

    private var capabilityGroups: [CapabilityGroup] {
        [
            CapabilityGroup(
                id: "read",
                title: "読み取り（5機能）",
                icon: "doc.text.magnifyingglass",
                capabilities: [.readStatus, .readItems, .readExpiring, .readRestock, .readGet]
            ),
            CapabilityGroup(
                id: "item",
                title: "アイテム操作（4機能）",
                icon: "shippingbox",
                capabilities: [.itemAdd, .itemUpdate, .itemAdjustQuantity, .itemDelete]
            ),
            CapabilityGroup(
                id: "bag",
                title: "収納場所（バッグ）操作（3機能）",
                icon: "bag",
                capabilities: [.bagAdd, .bagRename, .bagDelete]
            ),
            CapabilityGroup(
                id: "category",
                title: "カスタムカテゴリ操作（3機能）",
                icon: "tag",
                capabilities: [.categoryAdd, .categoryRename, .categoryDelete]
            )
        ]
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
                        await syncPermissionsToRelay()
                        statusBanner = .info("キルスイッチをオフにしました。")
                    }
                }
            }
        )
    }

    var body: some View {
        ScrollView {
            VStack(spacing: 16) {
                if let statusBanner {
                    bannerView(statusBanner)
                }

                if !permissionStore.consentEnabled {
                    consentNoticeCard
                }

                killSwitchCard

                summaryBar

                ForEach(capabilityGroups) { group in
                    capabilityGroupCard(group)
                }

                resetAllButton

                revokeConsentCard
            }
            .padding(.horizontal, 20)
            .padding(.top, 12)
            .padding(.bottom, 32)
        }
        .appScreenBackground()
        .tint(AppTheme.accent)
        .navigationTitle("AI 連携の権限管理")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                if isSyncing || isProcessingAction {
                    ProgressView()
                }
            }
        }
        .alert("外部連携をすべて停止しますか？", isPresented: $showKillSwitchConfirmAlert) {
            Button("キャンセル", role: .cancel) {}
            Button("停止する", role: .destructive) {
                Task {
                    isProcessingAction = true
                    permissionStore.setKillSwitch(true)
                    await RelayApprovalCoordinator.shared.handleKillSwitchActivated()
                    await syncPermissionsToRelay()
                    isProcessingAction = false
                    statusBanner = .info("外部連携をすべて停止し、滞留中の承認待ちコマンドを拒否しました。")
                }
            }
        } message: {
            Text("滞留中の承認待ちコマンドもすべて拒否されます。再開するまで AI からの読み取り・書き込みはすべて遮断されます。")
        }
        .alert("すべての能力を「不可」に戻しますか？", isPresented: $showResetAllConfirmAlert) {
            Button("キャンセル", role: .cancel) {}
            Button("すべて不可に戻す", role: .destructive) {
                permissionStore.resetAllToDenied()
                Task {
                    await syncPermissionsToRelay()
                    statusBanner = .info("全15機能の権限を「不可」にリセットしました。")
                }
            }
        } message: {
            Text("読み取り・書き込みを含む全15機能の権限設定が初期値（不可）に戻ります。")
        }
        .alert("同意を撤回して連携サーバー上のデータを削除しますか？", isPresented: $showRevokeConsentAlert) {
            Button("キャンセル", role: .cancel) {}
            Button("撤回して削除", role: .destructive) {
                Task {
                    isProcessingAction = true
                    defer { isProcessingAction = false }
                    do {
                        try await RelayApprovalCoordinator.shared.revokeConsentAndDeleteRelayData()
                        statusBanner = .success("同意を撤回し、連携サーバー上のデータを削除しました。")
                    } catch {
                        statusBanner = .error("同意の撤回または連携サーバー上のデータ削除に失敗しました: \(error.localizedDescription)")
                    }
                }
            }
        } message: {
            Text("連携サーバーへの送信を即時停止し、連携サーバー上のキャッシュ・承認待ちコマンド・処理結果を削除します。全機能の権限も「不可」にリセットされます。")
        }
    }

    // MARK: - Subviews

    private func bannerView(_ banner: StatusBanner) -> some View {
        let icon: String
        let color: Color
        let text: String

        switch banner {
        case .success(let message):
            icon = "checkmark.circle.fill"
            color = AppTheme.accent
            text = message
        case .info(let message):
            icon = "info.circle.fill"
            color = .blue
            text = message
        case .error(let message):
            icon = "exclamationmark.triangle.fill"
            color = .red
            text = message
        }

        return HStack(alignment: .top, spacing: 10) {
            Image(systemName: icon)
                .foregroundStyle(color)
                .font(.body.weight(.semibold))
            Text(text)
                .font(.footnote)
                .foregroundStyle(AppTheme.ink)
                .frame(maxWidth: .infinity, alignment: .leading)
            Button {
                statusBanner = nil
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
                .stroke(color.opacity(0.3), lineWidth: 1)
        )
    }

    private var consentNoticeCard: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "hand.raised.fill")
                .foregroundStyle(.orange)
            VStack(alignment: .leading, spacing: 4) {
                Text("明示的同意が未有効です")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(AppTheme.ink)
                Text("同意が有効になるまで、個別設定にかかわらずすべての能力は実効「不可」として扱われます。")
                    .font(.caption)
                    .foregroundStyle(AppTheme.inkSecondary)
            }
            Spacer(minLength: 0)
        }
        .padding(14)
        .background(Color.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .stroke(Color.orange.opacity(0.35), lineWidth: 1)
        )
    }

    private var killSwitchCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                Image(systemName: "exclamationmark.octagon.fill")
                    .font(.title3.weight(.bold))
                    .foregroundStyle(.red)
                VStack(alignment: .leading, spacing: 2) {
                    Text("外部連携をすべて停止")
                        .font(.headline)
                        .foregroundStyle(.red)
                    Text("緊急キルスイッチ")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.red.opacity(0.85))
                }
                Spacer()
                Toggle("外部連携をすべて停止", isOn: killSwitchBinding)
                    .labelsHidden()
                    .tint(.red)
                    .disabled(isProcessingAction)
            }

            Text(
                permissionStore.killSwitchEnabled
                    ? "現在キルスイッチがオンです。個別権限の設定にかかわらず、すべての読み取り・書き込み操作が拒否されます。"
                    : "オンにすると個別設定にかかわらず外部からの操作を即時遮断し、滞留中の承認待ちコマンドもすべて拒否します。"
            )
            .font(.caption)
            .foregroundStyle(AppTheme.inkSecondary)
            .fixedSize(horizontal: false, vertical: true)
        }
        .padding(16)
        .background(Color.red.opacity(permissionStore.killSwitchEnabled ? 0.16 : 0.08), in: RoundedRectangle(cornerRadius: 20, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .stroke(Color.red.opacity(permissionStore.killSwitchEnabled ? 0.65 : 0.3), lineWidth: 1.2)
        )
    }

    private var summaryBar: some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text("機能別個別権限（全15機能）")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(AppTheme.ink)
                Text("初期値はすべて「不可」です。必要な機能のみ個別に許可してください。")
                    .font(.caption)
                    .foregroundStyle(AppTheme.inkSecondary)
            }
            Spacer()
            Text("\(permissionStore.enabledCapabilitiesCount) / \(RelayCapability.allCases.count)")
                .font(.caption.weight(.bold).monospacedDigit())
                .foregroundStyle(AppTheme.accentInk)
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(AppTheme.accentSoft, in: Capsule())
        }
        .padding(.horizontal, 4)
    }

    private func capabilityGroupCard(_ group: CapabilityGroup) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Image(systemName: group.icon)
                    .foregroundStyle(AppTheme.accent)
                    .font(.subheadline.weight(.semibold))
                Text(group.title)
                    .font(.headline)
                    .foregroundStyle(AppTheme.ink)
            }

            VStack(spacing: 12) {
                ForEach(Array(group.capabilities.enumerated()), id: \.element.id) { index, capability in
                    if index > 0 {
                        Divider()
                    }
                    capabilityRow(capability)
                }
            }
        }
        .padding(16)
        .background(AppTheme.card, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .stroke(AppTheme.cardStroke, lineWidth: 1)
        )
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
                selection: binding(for: capability)
            ) {
                ForEach(capability.selectableLevels) { level in
                    Text(level.displayName).tag(level)
                }
            }
            .pickerStyle(.segmented)
            .disabled(isProcessingAction)
        }
    }

    private var resetAllButton: some View {
        Button {
            showResetAllConfirmAlert = true
        } label: {
            Label("すべて不可に戻す", systemImage: "arrow.counterclockwise")
                .font(.subheadline.weight(.semibold))
                .frame(maxWidth: .infinity)
                .padding(.vertical, 12)
        }
        .buttonStyle(.bordered)
        .tint(AppTheme.ink)
        .disabled(isProcessingAction)
    }

    private var revokeConsentCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: "trash.slash.fill")
                    .foregroundStyle(.red)
                Text("同意の撤回とデータ削除")
                    .font(.headline)
                    .foregroundStyle(AppTheme.ink)
            }

            Text("AI連携（MCP）への同意を撤回すると、連携サーバーへの送信を即時停止し、連携サーバー上に保存されているデータキャッシュ・未処理コマンド・処理結果をすべて削除します。")
                .font(.caption)
                .foregroundStyle(AppTheme.inkSecondary)
                .fixedSize(horizontal: false, vertical: true)

            Button(role: .destructive) {
                showRevokeConsentAlert = true
            } label: {
                Label("同意を撤回して連携サーバー上のデータを削除", systemImage: "xmark.shield.fill")
                    .font(.subheadline.weight(.semibold))
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 10)
            }
            .buttonStyle(.borderedProminent)
            .tint(.red)
            .disabled(isProcessingAction)
        }
        .padding(16)
        .background(AppTheme.card, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .stroke(Color.red.opacity(0.25), lineWidth: 1)
        )
    }

    // MARK: - Actions

    private func binding(for capability: RelayCapability) -> Binding<RelayPermissionLevel> {
        Binding(
            get: { permissionStore.level(for: capability) },
            set: { newLevel in
                permissionStore.setLevel(newLevel, for: capability)
                Task {
                    await syncPermissionsToRelay()
                }
            }
        )
    }

    private func syncPermissionsToRelay() async {
        guard configStore.isPaired,
              permissionStore.consentEnabled,
              let baseURL = configStore.validatedRelayBaseURL
        else {
            return
        }

        isSyncing = true
        defer { isSyncing = false }

        do {
            try await RelayAPIClient().syncPermissions(
                baseURL: baseURL,
                authToken: configStore.readAuthToken(),
                consentEnabled: permissionStore.consentEnabled,
                killSwitch: permissionStore.killSwitchEnabled,
                permissions: permissionStore.permissionsPayloadForRelay()
            )
        } catch {
            statusBanner = .error("連携サーバーへの権限同期に失敗しました: \(error.localizedDescription)")
        }
    }
}
