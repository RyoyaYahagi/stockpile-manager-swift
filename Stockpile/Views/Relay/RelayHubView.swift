import SwiftData
import SwiftUI

/// リレー連携の統合ハブ画面（ステータス・承認待ち・設定導線・30日ゴミ箱管理）
struct RelayHubView: View {
    @Environment(\.modelContext) private var modelContext

    @Query private var items: [Item]
    @Query private var bags: [Bag]
    @Query private var categories: [CustomCategory]
    @Query(sort: \Family.createdAt, order: .reverse) private var families: [Family]

    @State private var configStore = RelayConfigurationStore.shared
    @State private var permissionStore = RelayPermissionStore.shared
    @State private var coordinator = RelayApprovalCoordinator.shared
    @State private var auditStore = RelayAuditLogStore.shared

    @State private var showApprovalSheet = false
    @State private var trashFeedbackMessage: String?

    private var currentFamily: Family? {
        CurrentFamilyResolver.currentFamily(from: families)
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

    var body: some View {
        ZStack {
            AppTheme.background.ignoresSafeArea()

            ScrollView {
                VStack(spacing: 16) {
                    if permissionStore.killSwitchEnabled {
                        killSwitchWarningBanner
                    }

                    statusHeaderCard
                    pendingApprovalsCard
                    navigationMenuCard
                    trashSectionCard
                    independentPathNoteCard
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 16)
            }
        }
        .navigationTitle("AI リレー連携")
        .navigationBarTitleDisplayMode(.inline)
        .sheet(isPresented: $showApprovalSheet) {
            RelayApprovalSheet()
        }
        .task {
            await coordinator.refreshPendingCommands(
                modelContext: modelContext,
                family: currentFamily
            )
        }
    }

    // MARK: - Kill Switch Banner

    private var killSwitchWarningBanner: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: "hand.raised.fill")
                .font(.title3)
                .foregroundStyle(.white)
                .padding(8)
                .background(Color.red, in: Circle())

            VStack(alignment: .leading, spacing: 4) {
                Text("キルスイッチが有効です")
                    .font(.subheadline.weight(.bold))
                    .foregroundStyle(.red)
                Text("すべての外部連携・自動適用・承認受付を緊急停止しています。再開するには「権限設定・キルスイッチ」から解除してください。")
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

    // MARK: - Status Header Card

    private var statusHeaderCard: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Label("連携ステータス", systemImage: "antenna.radiowaves.left.and.right")
                    .font(.headline)
                    .foregroundStyle(AppTheme.ink)

                Spacer()

                statusPill(
                    text: permissionStore.consentEnabled ? "同意 ON" : "同意 OFF",
                    isPositive: permissionStore.consentEnabled
                )
            }

            LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 10) {
                statusMetricTile(
                    title: "ペアリング",
                    value: configStore.isPaired ? "接続済み" : "未設定",
                    subtitle: configStore.validatedRelayBaseURL?.host ?? "リレー未登録",
                    icon: configStore.isPaired ? "link.circle.fill" : "link.circle",
                    tint: configStore.isPaired ? AppTheme.accent : AppTheme.inkSecondary
                )

                statusMetricTile(
                    title: "有効な能力",
                    value: "\(permissionStore.enabledCapabilitiesCount) / \(RelayCapability.allCases.count)",
                    subtitle: permissionStore.killSwitchEnabled ? "キルスイッチ停止中" : "個別権限で管理",
                    icon: "slider.horizontal.3",
                    tint: permissionStore.enabledCapabilitiesCount > 0 ? AppTheme.accent : AppTheme.inkSecondary
                )
            }

            HStack(spacing: 8) {
                Image(systemName: "clock.arrow.circlepath")
                    .font(.caption)
                    .foregroundStyle(AppTheme.inkSecondary)
                Text("最終スナップショット送信:")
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

    private func statusPill(text: String, isPositive: Bool) -> some View {
        Text(text)
            .font(.caption.weight(.bold))
            .foregroundStyle(isPositive ? AppTheme.accentInk : AppTheme.inkSecondary)
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(isPositive ? AppTheme.accentSoft : AppTheme.softFill, in: Capsule())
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

            Button {
                showApprovalSheet = true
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

    // MARK: - Navigation Menu Card

    private var navigationMenuCard: some View {
        VStack(spacing: 0) {
            NavigationLink {
                RelaySetupWizardView()
            } label: {
                hubMenuRow(
                    icon: "qrcode.viewfinder",
                    tint: AppTheme.accent,
                    title: "セットアップ・ペアリング",
                    subtitle: configStore.isPaired ? "接続先リレーや通知方式を変更" : "リレー URL とトークンを設定"
                )
            }

            Divider().padding(.leading, 56)

            NavigationLink {
                RelayPermissionsView()
            } label: {
                hubMenuRow(
                    icon: "lock.shield",
                    tint: permissionStore.killSwitchEnabled ? .red : AppTheme.accent,
                    title: "権限設定・キルスイッチ",
                    subtitle: "全15能力の個別オンオフ・緊急停止・同意撤回"
                )
            }

            Divider().padding(.leading, 56)

            NavigationLink {
                RelayDiagnosticsView()
            } label: {
                hubMenuRow(
                    icon: "stethoscope",
                    tint: .blue,
                    title: "接続診断",
                    subtitle: "リレー疎通確認とスナップショット手動送信"
                )
            }

            Divider().padding(.leading, 56)

            NavigationLink {
                RelayAuditHistoryView()
            } label: {
                hubMenuRow(
                    icon: "list.bullet.rectangle.portrait",
                    tint: .purple,
                    title: "監査履歴",
                    subtitle: "実行・承認・設定変更の記録（\(auditStore.entries.count)件）"
                )
            }
        }
        .background(AppTheme.card, in: RoundedRectangle(cornerRadius: AppTheme.cardRadius, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: AppTheme.cardRadius, style: .continuous)
                .stroke(AppTheme.cardStroke, lineWidth: 1)
        )
    }

    private func hubMenuRow(
        icon: String,
        tint: Color,
        title: String,
        subtitle: String
    ) -> some View {
        HStack(spacing: 12) {
            Image(systemName: icon)
                .font(.title3)
                .foregroundStyle(tint)
                .frame(width: 34, height: 34)
                .background(tint.opacity(0.12), in: RoundedRectangle(cornerRadius: 10, style: .continuous))

            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(AppTheme.ink)
                Text(subtitle)
                    .font(.caption)
                    .foregroundStyle(AppTheme.inkSecondary)
                    .lineLimit(1)
            }

            Spacer()

            Image(systemName: "chevron.right")
                .font(.caption.weight(.semibold))
                .foregroundStyle(AppTheme.inkSecondary)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 14)
        .contentShape(Rectangle())
    }

    // MARK: - 30-Day Trash Section

    private var trashSectionCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label("30日ゴミ箱", systemImage: "trash")
                    .font(.headline)
                    .foregroundStyle(AppTheme.ink)

                Spacer()

                Text("アイテム \(trashedItems.count) / バッグ \(trashedBags.count)")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(AppTheme.inkSecondary)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 4)
                    .background(AppTheme.softFill, in: Capsule())
            }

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

    // MARK: - Independent Path Note

    private var independentPathNoteCard: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "info.circle.fill")
                .foregroundStyle(AppTheme.accent)
                .padding(.top, 1)

            Text("このリレー連携は、既存の snapshot.json（Google Drive / Cloudflare Worker）出力経路とは独立して動作します。リレー設定の変更や停止を行っても、既存の snapshot.json 連携には影響しません。")
                .font(.caption)
                .foregroundStyle(AppTheme.inkSecondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(AppTheme.softFill, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
    }

    // MARK: - Trash Actions

    private func restoreItem(_ item: Item) {
        TrashRetentionService.restore(item)
        _ = InventoryStore.saveAndSync(modelContext, family: currentFamily)
        trashFeedbackMessage = "アイテム「\(item.name)」を復元しました。"
    }

    private func restoreBag(_ bag: Bag) {
        TrashRetentionService.restore(bag)
        _ = InventoryStore.saveAndSync(modelContext, family: currentFamily)
        trashFeedbackMessage = "バッグ「\(bag.name)」を復元しました。"
    }

    private func restoreCategory(_ category: CustomCategory) {
        TrashRetentionService.restore(category)
        _ = InventoryStore.saveAndSync(modelContext, family: currentFamily)
        trashFeedbackMessage = "カテゴリ「\(category.name)」を復元しました。"
    }

    private func purgeExpiredTrash() {
        let purgedCount = TrashRetentionService.purgeExpiredTrash(
            in: modelContext,
            family: currentFamily
        )
        if purgedCount > 0 {
            _ = InventoryStore.saveAndSync(modelContext, family: currentFamily)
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
}
