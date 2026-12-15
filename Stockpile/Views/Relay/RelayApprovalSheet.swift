import SwiftData
import SwiftUI

struct RelayApprovalSheet: View {
    let initialCommandId: String?

    @Environment(\.dismiss) private var dismiss
    @Environment(\.modelContext) private var modelContext

    @Query private var items: [Item]
    @Query private var bags: [Bag]
    @Query private var categories: [CustomCategory]
    @Query(sort: \Family.createdAt, order: .reverse) private var families: [Family]

    @State private var coordinator = RelayApprovalCoordinator.shared
    @State private var selectedCommandIds: Set<String> = []
    @State private var isExecuting = false
    @State private var isSlowLoading = false
    @State private var executionSummary: ExecutionSummary?

    init(initialCommandId: String? = nil) {
        self.initialCommandId = initialCommandId
    }

    private struct ExecutionSummary: Equatable {
        let appliedCount: Int
        let rejectedCount: Int
        let failedCount: Int
        let detailMessage: String?

        var isSuccessOnly: Bool {
            failedCount == 0
        }
    }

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

    private var allPendingIds: [String] {
        coordinator.pendingItems.map(\.id)
    }

    private var allSelected: Bool {
        !allPendingIds.isEmpty && selectedCommandIds.count == allPendingIds.count
    }

    private var orderedSelectedIds: [String] {
        coordinator.pendingItems
            .map(\.id)
            .filter { selectedCommandIds.contains($0) }
    }

    var body: some View {
        NavigationStack {
            ZStack {
                AppTheme.background.ignoresSafeArea()

                VStack(spacing: 0) {
                    if let summary = executionSummary {
                        summaryBanner(summary)
                            .padding(.horizontal, 16)
                            .padding(.top, 12)
                    }

                    if let errorMessage = coordinator.lastErrorMessage,
                       !errorMessage.isEmpty,
                       !coordinator.pendingItems.isEmpty {
                        errorBanner(errorMessage)
                            .padding(.horizontal, 16)
                            .padding(.top, 10)
                    }

                    contentBody
                }
            }
            .navigationTitle("AI 操作の承認")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button {
                        Task {
                            await refresh()
                        }
                    } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                    .disabled(coordinator.isLoading || isExecuting)
                    .accessibilityLabel("承認待ちを更新")
                }

                ToolbarItem(placement: .topBarTrailing) {
                    Button("閉じる") {
                        dismiss()
                    }
                    .disabled(isExecuting)
                }
            }
            .safeAreaInset(edge: .bottom) {
                if !coordinator.pendingItems.isEmpty {
                    bottomActionBar
                }
            }
            .onAppear {
                coordinator.markApprovalSheetPresented(commandId: initialCommandId)
            }
            .onDisappear {
                coordinator.markApprovalSheetDismissed()
            }
            .task {
                await refresh()
            }
            .onChange(of: allPendingIds) { _, newIds in
                let validSet = Set(newIds)
                selectedCommandIds = selectedCommandIds.intersection(validSet)
            }
        }
    }

    // MARK: - Content

    @ViewBuilder
    private var contentBody: some View {
        if coordinator.isLoading && coordinator.pendingItems.isEmpty {
            VStack(spacing: 14) {
                ProgressView()
                    .controlSize(.large)
                Text("承認待ちの操作を確認しています…")
                    .font(.subheadline)
                    .foregroundStyle(AppTheme.inkSecondary)

                if isSlowLoading {
                    Text("応答に時間がかかっています。通信状態を確認するか、再試行してください。")
                        .font(.caption)
                        .foregroundStyle(AppTheme.inkSecondary)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 24)
                }

                Button {
                    Task {
                        coordinator.cancelRefresh()
                        isSlowLoading = false
                        await refresh()
                    }
                } label: {
                    Label("キャンセルして再試行", systemImage: "arrow.clockwise")
                        .font(.subheadline.weight(.semibold))
                        .padding(.horizontal, 16)
                        .padding(.vertical, 8)
                }
                .buttonStyle(.bordered)
                .tint(AppTheme.accent)
                .padding(.top, 4)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .padding(24)
            .task {
                isSlowLoading = false
                try? await Task.sleep(for: .seconds(4))
                guard !Task.isCancelled else { return }
                isSlowLoading = true
            }
        } else if let errorMessage = coordinator.lastErrorMessage,
                  !errorMessage.isEmpty,
                  coordinator.pendingItems.isEmpty {
            errorStateView(message: errorMessage)
        } else if coordinator.pendingItems.isEmpty {
            emptyStateView
        } else {
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(spacing: 14) {
                        selectionHeaderBar

                        ForEach(coordinator.pendingItems) { pending in
                            let diff = RelayDiffBuilder.buildDiff(
                                for: pending.envelope,
                                items: scopedItems,
                                bags: scopedBags,
                                categories: scopedCategories
                            )
                            approvalCard(pending: pending, diff: diff)
                                .id(pending.id)
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.top, 12)
                    .padding(.bottom, 24)
                }
                .onAppear {
                    scrollToActiveIfNeeded(using: proxy)
                }
                .onChange(of: coordinator.activeCommandId) { _, _ in
                    scrollToActiveIfNeeded(using: proxy)
                }
            }
        }
    }

    private func errorStateView(message: String) -> some View {
        VStack(spacing: 16) {
            Image(systemName: "wifi.exclamationmark")
                .font(.system(size: 46))
                .foregroundStyle(.red)

            Text("承認待ちの取得に失敗しました")
                .font(.headline)
                .foregroundStyle(AppTheme.ink)

            Text(message)
                .font(.subheadline)
                .foregroundStyle(AppTheme.inkSecondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 24)

            Button {
                Task {
                    await refresh()
                }
            } label: {
                Label("再試行", systemImage: "arrow.clockwise")
                    .font(.subheadline.weight(.semibold))
                    .padding(.horizontal, 18)
                    .padding(.vertical, 10)
            }
            .buttonStyle(.borderedProminent)
            .tint(AppTheme.accent)
            .disabled(coordinator.isLoading || isExecuting)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(24)
    }

    private var emptyStateView: some View {
        VStack(spacing: 16) {
            Image(systemName: "checkmark.shield.fill")
                .font(.system(size: 46))
                .foregroundStyle(AppTheme.accent)

            Text("承認待ちの操作はありません")
                .font(.headline)
                .foregroundStyle(AppTheme.ink)

            Text("承認制に設定された AI からの変更リクエストが届くと、ここに変更前後の実差分が表示されます。")
                .font(.subheadline)
                .foregroundStyle(AppTheme.inkSecondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 24)

            Button {
                Task {
                    await refresh()
                }
            } label: {
                Label("再読み込み", systemImage: "arrow.clockwise")
                    .font(.subheadline.weight(.semibold))
                    .padding(.horizontal, 18)
                    .padding(.vertical, 10)
            }
            .buttonStyle(.bordered)
            .tint(AppTheme.accent)
            .disabled(coordinator.isLoading || isExecuting)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(24)
    }

    private var selectionHeaderBar: some View {
        HStack {
            Button {
                if allSelected {
                    selectedCommandIds.removeAll()
                } else {
                    selectedCommandIds = Set(allPendingIds)
                }
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: allSelected ? "checkmark.square.fill" : "square")
                        .font(.title3)
                        .foregroundStyle(allSelected ? AppTheme.accent : AppTheme.inkSecondary)
                    Text(allSelected ? "すべて解除" : "すべて選択")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(AppTheme.ink)
                }
            }
            .buttonStyle(.plain)
            .disabled(isExecuting)

            Spacer()

            Text("\(selectedCommandIds.count) / \(coordinator.pendingItems.count) 件選択中")
                .font(.caption.weight(.semibold))
                .foregroundStyle(AppTheme.accentInk)
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(AppTheme.accentSoft, in: Capsule())
        }
        .padding(.horizontal, 4)
    }

    // MARK: - Approval Card

    private func approvalCard(
        pending: RelayPendingItem,
        diff: RelayCommandDiffSummary
    ) -> some View {
        let isSelected = selectedCommandIds.contains(pending.id)
        let isActive = coordinator.activeCommandId == pending.id

        return VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .top, spacing: 12) {
                Button {
                    toggleSelection(pending.id)
                } label: {
                    Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                        .font(.title2)
                        .foregroundStyle(isSelected ? AppTheme.accent : AppTheme.inkSecondary)
                }
                .buttonStyle(.plain)
                .disabled(isExecuting)
                .padding(.top, 2)

                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 6) {
                        Text(diff.title)
                            .font(.caption.weight(.bold))
                            .foregroundStyle(diff.isDestructive ? Color.red : AppTheme.accentInk)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                            .background(
                                (diff.isDestructive ? Color.red.opacity(0.14) : AppTheme.accentSoft),
                                in: Capsule()
                            )

                        Text(diff.commandType)
                            .font(.caption2.monospaced())
                            .foregroundStyle(AppTheme.inkSecondary)

                        Spacer(minLength: 4)

                        if isActive {
                            Text("通知対象")
                                .font(.caption2.weight(.bold))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 8)
                                .padding(.vertical, 3)
                                .background(AppTheme.accent, in: Capsule())
                        }
                    }

                    Text(diff.targetName)
                        .font(.headline)
                        .foregroundStyle(AppTheme.ink)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            if diff.isDestructive {
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.red)
                        .font(.subheadline)
                        .padding(.top, 1)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("削除操作（30日ゴミ箱へ移動）")
                            .font(.caption.weight(.bold))
                            .foregroundStyle(.red)
                        Text(diff.warningMessage ?? "承認すると30日間復元可能なゴミ箱へ移動します。復元はアプリ内からのみ行えます。")
                            .font(.caption)
                            .foregroundStyle(AppTheme.ink)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.red.opacity(0.10), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            } else if let warning = diff.warningMessage, !warning.isEmpty {
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: "exclamationmark.circle.fill")
                        .foregroundStyle(.orange)
                        .font(.subheadline)
                        .padding(.top, 1)
                    Text(warning)
                        .font(.caption)
                        .foregroundStyle(AppTheme.ink)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            }

            if !diff.fields.isEmpty {
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(diff.fields) { field in
                        fieldDiffRow(field)
                    }
                }
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(AppTheme.softFill, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            }

            HStack(spacing: 12) {
                Label(pending.envelope.origin, systemImage: "paperplane")
                    .font(.caption2)
                    .foregroundStyle(AppTheme.inkSecondary)
                    .lineLimit(1)

                Spacer()

                Label("期限: \(Self.formatDisplayDate(pending.expiresAt))", systemImage: "clock")
                    .font(.caption2)
                    .foregroundStyle(AppTheme.inkSecondary)
                    .lineLimit(1)
            }
        }
        .padding(16)
        .background(
            RoundedRectangle(cornerRadius: AppTheme.cardRadius, style: .continuous)
                .fill(isActive ? AppTheme.accentSoft.opacity(0.35) : AppTheme.card)
        )
        .overlay(
            RoundedRectangle(cornerRadius: AppTheme.cardRadius, style: .continuous)
                .stroke(
                    isActive
                        ? AppTheme.accent
                        : (diff.isDestructive ? Color.red.opacity(0.35) : AppTheme.cardStroke),
                    lineWidth: isActive ? 2 : 1
                )
        )
        .contentShape(RoundedRectangle(cornerRadius: AppTheme.cardRadius, style: .continuous))
        .onTapGesture {
            if !isExecuting {
                toggleSelection(pending.id)
            }
        }
    }

    private func fieldDiffRow(_ field: RelayFieldDiff) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(field.fieldLabel)
                .font(.caption.weight(.semibold))
                .foregroundStyle(AppTheme.inkSecondary)

            HStack(alignment: .firstTextBaseline, spacing: 6) {
                if let before = field.beforeValue {
                    Text(before)
                        .font(.subheadline)
                        .foregroundStyle(AppTheme.inkSecondary)
                        .strikethrough(field.afterValue != nil, color: AppTheme.inkSecondary)

                    Image(systemName: "arrow.right")
                        .font(.caption2.weight(.bold))
                        .foregroundStyle(field.isDestructive ? Color.red : AppTheme.accent)
                }

                Text(field.afterValue ?? "（クリア）")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(field.isDestructive ? Color.red : AppTheme.ink)
            }
            .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    // MARK: - Bottom Action Bar

    private var bottomActionBar: some View {
        VStack(spacing: 10) {
            Button {
                Task {
                    await executeApprove()
                }
            } label: {
                HStack(spacing: 8) {
                    if isExecuting {
                        ProgressView()
                            .tint(.white)
                    } else {
                        Image(systemName: "faceid")
                    }
                    Text("Face ID 等で選択項目を承認（\(selectedCommandIds.count)件）")
                        .font(.subheadline.weight(.bold))
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 13)
            }
            .buttonStyle(.borderedProminent)
            .tint(AppTheme.accent)
            .disabled(selectedCommandIds.isEmpty || isExecuting || coordinator.isLoading)

            Button(role: .destructive) {
                Task {
                    await executeReject()
                }
            } label: {
                Text("選択項目を却下")
                    .font(.subheadline.weight(.semibold))
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 10)
            }
            .buttonStyle(.bordered)
            .tint(.red)
            .disabled(selectedCommandIds.isEmpty || isExecuting || coordinator.isLoading)
        }
        .padding(.horizontal, 16)
        .padding(.top, 12)
        .padding(.bottom, 12)
        .background(.ultraThinMaterial)
        .overlay(alignment: .top) {
            Divider()
        }
    }

    // MARK: - Banners

    private func summaryBanner(_ summary: ExecutionSummary) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: summary.isSuccessOnly ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                .foregroundStyle(summary.isSuccessOnly ? AppTheme.accent : .orange)
                .font(.title3)

            VStack(alignment: .leading, spacing: 4) {
                Text(summaryTitle(summary))
                    .font(.subheadline.weight(.bold))
                    .foregroundStyle(AppTheme.ink)

                Text(summarySubtitle(summary))
                    .font(.caption)
                    .foregroundStyle(AppTheme.inkSecondary)

                if let detail = summary.detailMessage, !detail.isEmpty {
                    Text(detail)
                        .font(.caption2)
                        .foregroundStyle(.red)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            Spacer()

            Button {
                executionSummary = nil
            } label: {
                Image(systemName: "xmark")
                    .font(.caption.weight(.bold))
                    .foregroundStyle(AppTheme.inkSecondary)
            }
            .buttonStyle(.plain)
        }
        .padding(12)
        .background(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(summary.isSuccessOnly ? AppTheme.accentSoft : Color.orange.opacity(0.14))
        )
    }

    private func errorBanner(_ message: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "exclamationmark.octagon.fill")
                .foregroundStyle(.red)
            Text(message)
                .font(.caption)
                .foregroundStyle(AppTheme.ink)
                .fixedSize(horizontal: false, vertical: true)
            Spacer()
        }
        .padding(12)
        .background(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(Color.red.opacity(0.12))
        )
    }

    private func summaryTitle(_ summary: ExecutionSummary) -> String {
        if summary.appliedCount > 0 && summary.failedCount == 0 {
            return "\(summary.appliedCount)件の操作を適用しました"
        }
        if summary.rejectedCount > 0 && summary.failedCount == 0 {
            return "\(summary.rejectedCount)件の操作を却下しました"
        }
        return "処理が完了しました（一部競合・エラーあり）"
    }

    private func summarySubtitle(_ summary: ExecutionSummary) -> String {
        var parts: [String] = []
        if summary.appliedCount > 0 { parts.append("適用: \(summary.appliedCount)件") }
        if summary.rejectedCount > 0 { parts.append("却下: \(summary.rejectedCount)件") }
        if summary.failedCount > 0 { parts.append("競合・エラー: \(summary.failedCount)件") }
        return parts.joined(separator: " / ")
    }

    // MARK: - Actions

    private func toggleSelection(_ commandId: String) {
        if selectedCommandIds.contains(commandId) {
            selectedCommandIds.remove(commandId)
        } else {
            selectedCommandIds.insert(commandId)
        }
    }

    private func refresh() async {
        await coordinator.refreshPendingCommands(
            modelContext: modelContext,
            family: currentFamily,
            trigger: .manual
        )
        let validIds = Set(coordinator.pendingItems.map(\.id))
        let preservedSelection = selectedCommandIds.intersection(validIds)
        if !preservedSelection.isEmpty {
            selectedCommandIds = preservedSelection
        } else if let activeId = coordinator.activeCommandId, validIds.contains(activeId) {
            selectedCommandIds = [activeId]
        } else {
            selectedCommandIds = validIds
        }
    }

    private func executeApprove() async {
        let targetIds = orderedSelectedIds
        guard !targetIds.isEmpty else { return }

        isExecuting = true
        defer { isExecuting = false }

        let results = await coordinator.approve(
            commandIds: targetIds,
            modelContext: modelContext,
            family: currentFamily
        )
        guard !results.isEmpty else { return }

        let appliedCount = results.filter { $0.status == .applied }.count
        let failedResults = results.filter { $0.status != .applied }
        let firstError = failedResults.compactMap { $0.error?.message }.first

        executionSummary = ExecutionSummary(
            appliedCount: appliedCount,
            rejectedCount: 0,
            failedCount: failedResults.count,
            detailMessage: firstError
        )
        selectedCommandIds.subtract(targetIds)
    }

    private func executeReject() async {
        let targetIds = orderedSelectedIds
        guard !targetIds.isEmpty else { return }

        isExecuting = true
        defer { isExecuting = false }

        let results = await coordinator.reject(commandIds: targetIds)
        guard !results.isEmpty else { return }

        let rejectedCount = results.filter { $0.status == .rejected }.count
        let failedCount = results.count - rejectedCount

        executionSummary = ExecutionSummary(
            appliedCount: 0,
            rejectedCount: rejectedCount,
            failedCount: failedCount,
            detailMessage: nil
        )
        selectedCommandIds.subtract(targetIds)
    }

    private func scrollToActiveIfNeeded(using proxy: ScrollViewProxy) {
        guard let activeId = coordinator.activeCommandId,
              coordinator.pendingItems.contains(where: { $0.id == activeId })
        else {
            return
        }
        withAnimation(.easeInOut(duration: 0.25)) {
            proxy.scrollTo(activeId, anchor: .center)
        }
    }

    private static func formatDisplayDate(_ isoString: String) -> String {
        let withFractional = ISO8601DateFormatter()
        withFractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let standard = ISO8601DateFormatter()
        standard.formatOptions = [.withInternetDateTime]

        guard let date = withFractional.date(from: isoString) ?? standard.date(from: isoString) else {
            return isoString
        }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "ja_JP")
        formatter.dateFormat = "M/d HH:mm"
        return formatter.string(from: date)
    }
}
