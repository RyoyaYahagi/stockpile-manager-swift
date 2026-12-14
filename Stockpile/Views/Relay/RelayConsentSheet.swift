import SwiftUI

struct RelayConsentSheet: View {
    let relayURLString: String
    let itemCount: Int
    let isSharedFamily: Bool
    let onAgree: () -> Void
    let onCancel: () -> Void

    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 16) {
                    headerCard
                        .riseIn(index: 0)

                    destinationAndScopeCard
                        .riseIn(index: 1)

                    defaultDeniedCard
                        .riseIn(index: 2)

                    if isSharedFamily {
                        familyWarningCard
                            .riseIn(index: 3)
                    }

                    revocationCard
                        .riseIn(index: isSharedFamily ? 4 : 3)

                    actionButtons
                        .riseIn(index: isSharedFamily ? 5 : 4)
                }
                .padding(.horizontal, 20)
                .padding(.top, 12)
                .padding(.bottom, 32)
            }
            .appScreenBackground()
            .tint(AppTheme.accent)
            .navigationTitle("AI連携（MCP）の明示的同意")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("キャンセル") {
                        onCancel()
                        dismiss()
                    }
                }
            }
        }
    }

    private var headerCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                Image(systemName: "hand.raised.fill")
                    .font(.title3.weight(.semibold))
                    .foregroundStyle(AppTheme.accent)
                    .frame(width: 40, height: 40)
                    .background(AppTheme.accentSoft, in: RoundedRectangle(cornerRadius: 12, style: .continuous))

                VStack(alignment: .leading, spacing: 2) {
                    Text("AI連携（MCP）を有効にしますか？")
                        .font(.headline)
                        .foregroundStyle(AppTheme.ink)
                    Text("既定ではオフです。内容をご確認のうえ同意してください。")
                        .font(.caption)
                        .foregroundStyle(AppTheme.inkSecondary)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(18)
        .cardSurface(radius: 20)
    }

    private var destinationAndScopeCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label("送信先と送信範囲", systemImage: "arrow.up.forward.app")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(AppTheme.ink)

            VStack(alignment: .leading, spacing: 6) {
                Text("送信先連携サーバー URL")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(AppTheme.inkSecondary)
                Text(relayURLString.isEmpty ? "未設定" : relayURLString)
                    .font(.footnote.monospaced())
                    .foregroundStyle(AppTheme.ink)
                    .textSelection(.enabled)
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(AppTheme.softFill, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            }

            Divider()

            VStack(alignment: .leading, spacing: 8) {
                consentBullet(
                    icon: "doc.text",
                    text: "送信対象: 最小化スナップショット（現在 \(itemCount) 件のアイテムの品名・数量・期限・カテゴリ・バッグ情報等）"
                )
                consentBullet(
                    icon: "checkmark.shield",
                    text: "操作範囲: あなたが個別に許可した操作のみを受け付け、変更操作は承認キュー経由で実行されます。"
                )
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(18)
        .cardSurface(radius: 20)
    }

    private var defaultDeniedCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label("初期権限はすべて「不可 (denied)」", systemImage: "lock.shield.fill")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(AppTheme.ink)

            Text("同意を有効にした直後は、すべての機能権限が「不可 (denied)」のままです。読み取りや更新コマンドを許可する場合は、連携後に権限設定画面から個別に有効化してください。")
                .font(.footnote)
                .foregroundStyle(AppTheme.inkSecondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(18)
        .cardSurface(radius: 20)
    }

    private var familyWarningCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label("家族共有中のデータが含まれます", systemImage: "exclamationmark.triangle.fill")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.orange)

            Text("現在選択中の家族は共有状態です。連携を有効にすると、共有中の家族の備蓄データも設定した連携サーバーへ送信されます。信頼できる自分専用の連携サーバーのみを設定してください。")
                .font(.footnote)
                .foregroundStyle(AppTheme.inkSecondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(18)
        .background(Color.orange.opacity(0.08), in: RoundedRectangle(cornerRadius: 20, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .stroke(Color.orange.opacity(0.28), lineWidth: 1)
        )
    }

    private var revocationCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label("いつでも同意を撤回できます", systemImage: "trash.slash")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(AppTheme.ink)

            Text("設定画面からいつでも同意を撤回し、連携サーバー上に保存されているデータおよび保留コマンドを即時削除できます。また、キルスイッチで外部連携を即座に全停止することも可能です。")
                .font(.footnote)
                .foregroundStyle(AppTheme.inkSecondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(18)
        .cardSurface(radius: 20)
    }

    private var actionButtons: some View {
        VStack(spacing: 12) {
            Button {
                onAgree()
                dismiss()
            } label: {
                Text("同意して連携を有効にする")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(PrimaryActionButtonStyle())

            Button {
                onCancel()
                dismiss()
            } label: {
                Text("キャンセル")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(SecondaryActionButtonStyle())
        }
    }

    private func consentBullet(icon: String, text: String) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: icon)
                .font(.footnote.weight(.semibold))
                .foregroundStyle(AppTheme.accent)
                .frame(width: 18, alignment: .center)
                .padding(.top, 2)
            Text(text)
                .font(.footnote)
                .foregroundStyle(AppTheme.inkSecondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}
