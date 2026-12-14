import SwiftUI

/// AI連携（MCP）の操作・承認・設定変更の監査履歴画面
struct RelayAuditHistoryView: View {
    @State private var auditStore = RelayAuditLogStore.shared
    @State private var selectedFilter: AuditFilter = .all
    @State private var showClearConfirmAlert = false

    private enum AuditFilter: String, CaseIterable, Identifiable {
        case all = "すべて"
        case applied = "適用"
        case approval = "承認・却下"
        case deniedOrConflict = "拒否・競合"
        case settings = "設定変更"

        var id: String { rawValue }

        func matches(_ event: RelayAuditEvent) -> Bool {
            switch self {
            case .all:
                return true
            case .applied:
                return event.action == "command.applied" || event.status == RelayCommandStatus.applied.rawValue
            case .approval:
                return event.action == "command.rejected"
                    || event.action == "command.approved"
                    || event.action == "command.pending_approval"
                    || event.status == RelayCommandStatus.rejected.rawValue
                    || event.status == RelayCommandStatus.pendingApproval.rawValue
            case .deniedOrConflict:
                return event.action == "command.denied"
                    || event.action == "command.conflict"
                    || event.action == "command.expired"
                    || event.action == "command.error"
                    || event.status == RelayCommandStatus.denied.rawValue
                    || event.status == RelayCommandStatus.conflict.rawValue
                    || event.status == RelayCommandStatus.expired.rawValue
                    || event.status == RelayCommandStatus.error.rawValue
            case .settings:
                return event.action.hasPrefix("consent.")
                    || event.action.hasPrefix("kill_switch.")
                    || event.action.hasPrefix("permission.")
                    || event.action.hasPrefix("pairing.")
            }
        }
    }

    private var sortedEntries: [RelayAuditEvent] {
        auditStore.entries.sorted { $0.timestamp > $1.timestamp }
    }

    private var filteredEntries: [RelayAuditEvent] {
        sortedEntries.filter { selectedFilter.matches($0) }
    }

    var body: some View {
        VStack(spacing: 0) {
            filterChipBar

            if filteredEntries.isEmpty {
                emptyStateView
            } else {
                ScrollView {
                    LazyVStack(spacing: 12) {
                        ForEach(filteredEntries) { event in
                            auditRowCard(event)
                        }
                    }
                    .padding(.horizontal, 20)
                    .padding(.top, 8)
                    .padding(.bottom, 32)
                }
            }
        }
        .appScreenBackground()
        .tint(AppTheme.accent)
        .navigationTitle("AI 連携の監査履歴")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button("履歴をクリア", role: .destructive) {
                    showClearConfirmAlert = true
                }
                .disabled(auditStore.entries.isEmpty)
            }
        }
        .alert("監査履歴をすべてクリアしますか？", isPresented: $showClearConfirmAlert) {
            Button("キャンセル", role: .cancel) {}
            Button("クリアする", role: .destructive) {
                auditStore.clear()
            }
        } message: {
            Text("この端末に保存されている AI 連携の操作・設定変更履歴（\(auditStore.entries.count)件）を削除します。この操作は元に戻せません。")
        }
    }

    // MARK: - Subviews

    private var filterChipBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(AuditFilter.allCases) { filter in
                    let isSelected = selectedFilter == filter
                    Button {
                        withAnimation(.easeInOut(duration: 0.18)) {
                            selectedFilter = filter
                        }
                    } label: {
                        Text(filter.rawValue)
                            .font(.subheadline.weight(isSelected ? .semibold : .regular))
                            .foregroundStyle(isSelected ? Color.white : AppTheme.ink)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 7)
                            .background(
                                isSelected ? AppTheme.accent : AppTheme.card,
                                in: Capsule()
                            )
                            .overlay(
                                Capsule()
                                    .stroke(
                                        isSelected ? Color.clear : AppTheme.cardStroke,
                                        lineWidth: 1
                                    )
                            )
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 10)
        }
    }

    private var emptyStateView: some View {
        Group {
            if auditStore.entries.isEmpty {
                ContentUnavailableView(
                    "監査履歴はありません",
                    systemImage: "clock.arrow.circlepath",
                    description: Text("AI 連携によるコマンド実行、承認・却下、権限変更などの履歴がここに記録されます。")
                )
            } else {
                ContentUnavailableView(
                    "該当する履歴はありません",
                    systemImage: "line.3.horizontal.decrease.circle",
                    description: Text("「\(selectedFilter.rawValue)」に一致するイベントは見つかりませんでした。")
                )
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func auditRowCard(_ event: RelayAuditEvent) -> some View {
        let appearance = rowAppearance(for: event)

        return HStack(alignment: .top, spacing: 12) {
            Image(systemName: appearance.symbol)
                .font(.body.weight(.semibold))
                .foregroundStyle(appearance.color)
                .frame(width: 34, height: 34)
                .background(appearance.color.opacity(0.14), in: Circle())

            VStack(alignment: .leading, spacing: 6) {
                HStack(alignment: .center, spacing: 8) {
                    Text(actionDisplayName(for: event.action))
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(AppTheme.ink)
                        .lineLimit(1)

                    Spacer(minLength: 4)

                    Text(statusDisplayName(for: event.status))
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(appearance.color)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(appearance.color.opacity(0.14), in: Capsule())
                }

                if let commandType = event.commandType, !commandType.isEmpty {
                    HStack(spacing: 6) {
                        if let capability = RelayCapability(rawValue: commandType) {
                            Text(capability.displayName)
                                .font(.caption.weight(.medium))
                                .foregroundStyle(AppTheme.accentInk)
                        }
                        Text(commandType)
                            .font(.caption2.monospaced())
                            .foregroundStyle(AppTheme.inkSecondary)
                    }
                }

                Text(event.summary)
                    .font(.caption)
                    .foregroundStyle(AppTheme.ink)
                    .fixedSize(horizontal: false, vertical: true)

                HStack(spacing: 8) {
                    Text(Self.timestampFormatter.string(from: event.timestamp))
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(AppTheme.inkSecondary)

                    if let commandId = event.commandId, !commandId.isEmpty {
                        Text("ID: \(commandId.prefix(8))")
                            .font(.caption2.monospaced())
                            .foregroundStyle(AppTheme.inkSecondary)
                    }
                }
            }
        }
        .padding(14)
        .background(AppTheme.card, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .stroke(AppTheme.cardStroke, lineWidth: 1)
        )
    }

    // MARK: - Formatting Helpers

    private func rowAppearance(for event: RelayAuditEvent) -> (symbol: String, color: Color) {
        switch event.action {
        case "command.applied":
            return ("checkmark.circle.fill", AppTheme.accent)
        case "command.rejected":
            return ("hand.thumbsdown.fill", .orange)
        case "command.denied":
            return ("nosign", .red)
        case "command.conflict":
            return ("exclamationmark.triangle.fill", .orange)
        case "command.expired":
            return ("clock.badge.exclamationmark", .secondary)
        case "consent.granted":
            return ("checkmark.shield.fill", AppTheme.accent)
        case "consent.revoked":
            return ("xmark.shield.fill", .red)
        case "kill_switch.toggled":
            return ("exclamationmark.octagon.fill", event.status == "enabled" ? .red : .blue)
        case "permission.changed":
            return ("slider.horizontal.3", .blue)
        case "pairing.completed":
            return ("link.circle.fill", AppTheme.accent)
        default:
            if event.status == RelayCommandStatus.error.rawValue {
                return ("xmark.circle.fill", .red)
            }
            return ("doc.text.fill", AppTheme.inkSecondary)
        }
    }

    private func actionDisplayName(for action: String) -> String {
        switch action {
        case "command.applied": return "コマンド適用"
        case "command.rejected": return "承認却下"
        case "command.denied": return "コマンド拒否"
        case "command.conflict": return "競合検出"
        case "command.expired": return "期限切れ失効"
        case "command.pending_approval": return "承認待ち受付"
        case "command.error": return "実行エラー"
        case "consent.granted": return "同意を有効化"
        case "consent.revoked": return "同意を撤回"
        case "kill_switch.toggled": return "キルスイッチ切替"
        case "permission.changed": return "権限設定を変更"
        case "pairing.completed": return "ペアリング完了"
        default: return action
        }
    }

    private func statusDisplayName(for status: String) -> String {
        switch status {
        case "applied": return "適用済み"
        case "pending_approval": return "承認待ち"
        case "rejected": return "却下"
        case "denied": return "拒否"
        case "conflict": return "競合"
        case "expired": return "失効"
        case "error": return "エラー"
        case "enabled": return "有効"
        case "disabled": return "無効"
        case "revoked": return "撤回済み"
        case "allowed": return "許可"
        case "approval_required": return "承認制"
        default: return status
        }
    }

    private static let timestampFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "ja_JP")
        formatter.dateFormat = "yyyy/MM/dd HH:mm:ss"
        return formatter
    }()
}
