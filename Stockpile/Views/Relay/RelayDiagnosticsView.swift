import SwiftData
import SwiftUI

struct RelayDiagnosticsView: View {
    @Query(sort: \Item.createdAt, order: .forward) private var items: [Item]
    @Query private var bags: [Bag]
    @Query private var categories: [CustomCategory]
    @Query(sort: \Family.createdAt, order: .reverse) private var families: [Family]

    @State private var configStore = RelayConfigurationStore.shared
    @State private var permissionStore = RelayPermissionStore.shared

    @State private var diagnostics: RelayDiagnosticsResponse?
    @State private var isChecking = false
    @State private var isPushingSnapshot = false
    @State private var feedbackBanner: FeedbackBanner?

    enum FeedbackBanner: Equatable {
        case success(String)
        case warning(String)
        case error(String)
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

    private var canRunDiagnostics: Bool {
        configStore.validatedRelayBaseURL != nil && !isChecking
    }

    private var canPushSnapshot: Bool {
        configStore.isPaired
            && configStore.validatedRelayBaseURL != nil
            && permissionStore.consentEnabled
            && !permissionStore.killSwitchEnabled
            && !isPushingSnapshot
    }

    var body: some View {
        ScrollView {
            VStack(spacing: 16) {
                connectionSummaryCard
                    .riseIn(index: 0)

                if let feedbackBanner {
                    bannerView(feedbackBanner)
                        .riseIn(index: 1)
                }

                actionsCard
                    .riseIn(index: 2)

                if let diagnostics {
                    diagnosticsResultCard(diagnostics)
                        .riseIn(index: 3)
                } else {
                    emptyDiagnosticsCard
                        .riseIn(index: 3)
                }
            }
            .padding(.horizontal, 20)
            .padding(.top, 12)
            .padding(.bottom, 32)
        }
        .appScreenBackground()
        .tint(AppTheme.accent)
        .navigationTitle("接続診断")
        .navigationBarTitleDisplayMode(.inline)
    }

    // MARK: - Cards

    private var connectionSummaryCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                Image(systemName: "waveform.path.ecg")
                    .font(.title3.weight(.semibold))
                    .foregroundStyle(AppTheme.accent)
                    .frame(width: 40, height: 40)
                    .background(AppTheme.accentSoft, in: RoundedRectangle(cornerRadius: 12, style: .continuous))

                VStack(alignment: .leading, spacing: 2) {
                    Text("AI連携（MCP）接続ステータス")
                        .font(.headline)
                        .foregroundStyle(AppTheme.ink)
                    Text(configStore.validatedRelayBaseURL?.absoluteString ?? "連携サーバー URL 未設定")
                        .font(.caption.monospaced())
                        .foregroundStyle(AppTheme.inkSecondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }

            Divider()

            HStack {
                Text("最終診断")
                    .font(.caption)
                    .foregroundStyle(AppTheme.inkSecondary)
                Spacer()
                Text(configStore.lastDiagnosticsAt.map(formattedDate) ?? "未実行")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(AppTheme.ink)
            }

            HStack {
                Text("最終スナップショット送信")
                    .font(.caption)
                    .foregroundStyle(AppTheme.inkSecondary)
                Spacer()
                Text(configStore.lastSnapshotPushedAt.map(formattedDate) ?? "未送信")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(AppTheme.ink)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(18)
        .cardSurface(radius: 20)
    }

    private var actionsCard: some View {
        VStack(spacing: 12) {
            Button {
                Task { await runDiagnostics() }
            } label: {
                HStack(spacing: 8) {
                    if isChecking {
                        ProgressView()
                            .tint(.white)
                    } else {
                        Image(systemName: "stethoscope")
                    }
                    Text(isChecking ? "診断中..." : "接続診断を実行")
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
                    Text(isPushingSnapshot ? "送信中..." : "今すぐ最小化 snapshot を送信")
                }
                .frame(maxWidth: .infinity)
            }
            .buttonStyle(SecondaryActionButtonStyle())
            .disabled(!canPushSnapshot)
            .opacity(canPushSnapshot ? 1 : 0.55)

            if !canPushSnapshot && !isPushingSnapshot {
                Text("スナップショット送信にはペアリング完了・明示的同意オン・キルスイッチオフが必要です。")
                    .font(.caption2)
                    .foregroundStyle(AppTheme.inkSecondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(18)
        .cardSurface(radius: 20)
    }

    private var emptyDiagnosticsCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label("診断結果", systemImage: "info.circle")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(AppTheme.ink)
            Text("「接続診断を実行」をタップすると、サーバー疎通・同意状態・スナップショット鮮度・承認待ち件数・通知プロバイダの状態を確認できます。")
                .font(.footnote)
                .foregroundStyle(AppTheme.inkSecondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(18)
        .cardSurface(radius: 20)
    }

    private func diagnosticsResultCard(_ result: RelayDiagnosticsResponse) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label("診断結果", systemImage: "checkmark.shield")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(AppTheme.ink)
                Spacer()
                statusBadge(
                    text: result.ok ? "正常" : "異常",
                    color: result.ok ? AppTheme.accent : .red
                )
            }

            Divider()

            diagnosticRow(
                label: "サーバー疎通",
                value: result.ok ? "OK" : "NG",
                valueColor: result.ok ? AppTheme.accent : .red
            )
            diagnosticRow(
                label: "サーバーバージョン",
                value: result.version ?? "不明"
            )
            if let checkedAt = result.checkedAt {
                diagnosticRow(
                    label: "サーバー診断時刻",
                    value: checkedAt,
                    monospaced: true
                )
            }

            Divider()

            diagnosticRow(
                label: "同意状態",
                value: result.consentEnabled ? "有効" : "無効",
                valueColor: result.consentEnabled ? AppTheme.accent : .orange
            )
            diagnosticRow(
                label: "キルスイッチ",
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
                label: "snapshot キャッシュ",
                value: result.snapshotCached ? "あり" : "なし",
                valueColor: result.snapshotCached ? AppTheme.accent : AppTheme.inkSecondary
            )
            if let generatedAt = result.snapshotGeneratedAt {
                diagnosticRow(
                    label: "snapshot 生成時刻",
                    value: generatedAt,
                    monospaced: true
                )
            }
            if let ageSeconds = result.snapshotAgeSeconds {
                diagnosticRow(
                    label: "snapshot 鮮度",
                    value: formattedAge(ageSeconds)
                )
            }

            Divider()

            diagnosticRow(
                label: "通知プロバイダ",
                value: result.notifierProvider ?? "未設定"
            )
            diagnosticRow(
                label: "通知設定状態",
                value: result.notifierConfigured ? "設定済み" : "未設定",
                valueColor: result.notifierConfigured ? AppTheme.accent : .orange
            )
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(18)
        .cardSurface(radius: 20)
    }

    // MARK: - Actions

    private func runDiagnostics() async {
        guard let baseURL = configStore.validatedRelayBaseURL else {
            feedbackBanner = .error("有効な連携サーバー URL が設定されていません。")
            return
        }

        isChecking = true
        feedbackBanner = nil
        defer { isChecking = false }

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
            feedbackBanner = .success("最小化スナップショットを送信しました（\(itemCount) 件 / rev: \(revision.prefix(8))）。")
        case .skipped:
            feedbackBanner = .warning("送信条件を満たしていないためスキップされました。同意・キルスイッチ・ペアリング状態を確認してください。")
        case .failed(let message):
            feedbackBanner = .error("スナップショット送信に失敗しました: \(message)")
        }
    }

    // MARK: - Helpers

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

    private func statusBadge(text: String, color: Color) -> some View {
        Text(text)
            .font(.caption2.weight(.bold))
            .foregroundStyle(color)
            .padding(.horizontal, 10)
            .padding(.vertical, 4)
            .background(color.opacity(0.14), in: Capsule())
    }

    private func bannerView(_ banner: FeedbackBanner) -> some View {
        let color: Color
        let icon: String
        let message: String
        switch banner {
        case .success(let text):
            color = AppTheme.accent
            icon = "checkmark.circle.fill"
            message = text
        case .warning(let text):
            color = .orange
            icon = "exclamationmark.triangle.fill"
            message = text
        case .error(let text):
            color = .red
            icon = "exclamationmark.circle.fill"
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
        }
        .padding(14)
        .background(color.opacity(0.10), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .stroke(color.opacity(0.28), lineWidth: 1)
        )
    }

    private func formattedAge(_ seconds: Int) -> String {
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

    private func formattedDate(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .short
        return formatter.string(from: date)
    }
}
