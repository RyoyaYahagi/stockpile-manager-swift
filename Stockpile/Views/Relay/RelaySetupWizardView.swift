import SwiftData
import SwiftUI
import UIKit

struct RelaySetupWizardView: View {
    @Environment(\.dismiss) private var dismiss

    @Query(sort: \Item.createdAt, order: .forward) private var items: [Item]
    @Query(sort: \Family.createdAt, order: .reverse) private var families: [Family]

    @State private var configStore = RelayConfigurationStore.shared
    @State private var permissionStore = RelayPermissionStore.shared

    @State private var deepLinkInput: String = ""
    @State private var relayURLString: String
    @State private var pairingToken: String
    @State private var pendingTokenId: String?
    @State private var authToken: String

    @State private var showConsentSheet = false
    @State private var isRedeeming = false
    @State private var statusBanner: BannerState?
    @State private var copiedFeedback: String?

    private let onCompleted: (() -> Void)?

    enum BannerState: Equatable {
        case success(String)
        case error(String)
    }

    init(
        initialRelayURL: URL? = nil,
        initialPairingToken: String? = nil,
        initialTokenId: String? = nil,
        onCompleted: (() -> Void)? = nil
    ) {
        let store = RelayConfigurationStore.shared
        _relayURLString = State(initialValue: initialRelayURL?.absoluteString ?? store.relayBaseURLString)
        _pairingToken = State(initialValue: initialPairingToken ?? "")
        _pendingTokenId = State(initialValue: initialTokenId)
        _authToken = State(initialValue: store.readAuthToken() ?? "")
        self.onCompleted = onCompleted
    }

    private var currentFamily: Family? {
        CurrentFamilyResolver.currentFamily(from: families)
    }

    private var scopedItems: [Item] {
        InventoryStore.scopedItems(items, family: currentFamily)
    }

    private var isSharedFamily: Bool {
        currentFamily?.isCloudKitSharedFamily ?? false
    }

    private var validatedURL: URL? {
        RelayURLValidator.validate(relayURLString)
    }

    private var canProceedToConsent: Bool {
        validatedURL != nil
            && !pairingToken.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !isRedeeming
    }

    var body: some View {
        ScrollView {
            VStack(spacing: 16) {
                headerCard
                    .riseIn(index: 0)

                if let statusBanner {
                    bannerView(statusBanner)
                        .riseIn(index: 1)
                }

                if configStore.isPaired && permissionStore.consentEnabled {
                    pairedSummaryCard
                        .riseIn(index: 2)
                }

                step1Card
                    .riseIn(index: 3)

                step2Card
                    .riseIn(index: 4)

                step3NotificationCard
                    .riseIn(index: 5)
            }
            .padding(.horizontal, 20)
            .padding(.top, 12)
            .padding(.bottom, 32)
        }
        .appScreenBackground()
        .tint(AppTheme.accent)
        .navigationTitle("AI連携セットアップ")
        .navigationBarTitleDisplayMode(.inline)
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
    }

    // MARK: - Header & Status

    private var headerCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                Image(systemName: "link.badge.plus")
                    .font(.title3.weight(.semibold))
                    .foregroundStyle(AppTheme.accent)
                    .frame(width: 40, height: 40)
                    .background(AppTheme.accentSoft, in: RoundedRectangle(cornerRadius: 12, style: .continuous))

                VStack(alignment: .leading, spacing: 2) {
                    Text("3ステップで連携サーバーとペアリング")
                        .font(.headline)
                        .foregroundStyle(AppTheme.ink)
                    Text("URL・トークン入力 → 明示的同意 → 通知経路の設定")
                        .font(.caption)
                        .foregroundStyle(AppTheme.inkSecondary)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(18)
        .cardSurface(radius: 20)
    }

    private var pairedSummaryCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: "checkmark.seal.fill")
                    .foregroundStyle(AppTheme.accent)
                Text("ペアリング済み・同意有効")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(AppTheme.ink)
            }

            if let url = configStore.validatedRelayBaseURL {
                Text(url.absoluteString)
                    .font(.caption.monospaced())
                    .foregroundStyle(AppTheme.inkSecondary)
                    .textSelection(.enabled)
            }

            if let pairedAt = configStore.pairedAt {
                Text("ペアリング日時: \(formattedDate(pairedAt))")
                    .font(.caption)
                    .foregroundStyle(AppTheme.inkSecondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(18)
        .background(AppTheme.accentSoft.opacity(0.65), in: RoundedRectangle(cornerRadius: 20, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .stroke(AppTheme.accent.opacity(0.25), lineWidth: 1)
        )
    }

    // MARK: - Step 1: Pairing Input & Deep Link

    private var step1Card: some View {
        VStack(alignment: .leading, spacing: 14) {
            stepHeader(number: 1, title: "接続先とペアリングトークン")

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

                TextField("https://relay.example.ts.net", text: $relayURLString)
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
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(18)
        .cardSurface(radius: 20)
    }

    // MARK: - Step 2: Explicit Consent & Redeem

    private var step2Card: some View {
        VStack(alignment: .leading, spacing: 12) {
            stepHeader(number: 2, title: "明示的同意とペアリング実行")

            Text("同意シートで送信先・データ範囲・初期権限（すべて不可）を確認したうえでペアリングを完了します。")
                .font(.footnote)
                .foregroundStyle(AppTheme.inkSecondary)
                .fixedSize(horizontal: false, vertical: true)

            Button {
                statusBanner = nil
                showConsentSheet = true
            } label: {
                HStack(spacing: 8) {
                    if isRedeeming {
                        ProgressView()
                            .tint(.white)
                    } else {
                        Image(systemName: "checkmark.shield.fill")
                    }
                    Text(isRedeeming ? "ペアリング中..." : "同意内容を確認してペアリング")
                }
                .frame(maxWidth: .infinity)
            }
            .buttonStyle(PrimaryActionButtonStyle())
            .disabled(!canProceedToConsent)
            .opacity(canProceedToConsent ? 1 : 0.55)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(18)
        .cardSurface(radius: 20)
    }

    // MARK: - Step 3: Notification Transport

    private var step3NotificationCard: some View {
        VStack(alignment: .leading, spacing: 14) {
            stepHeader(number: 3, title: "承認通知の経路設定")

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
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(18)
        .cardSurface(radius: 20)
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

            if let copiedFeedback {
                Text(copiedFeedback)
                    .font(.caption2)
                    .foregroundStyle(AppTheme.accent)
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

            if let copiedFeedback {
                Text(copiedFeedback)
                    .font(.caption2)
                    .foregroundStyle(AppTheme.accent)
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
                statusBanner = .error("有効な stockpile://pair URL として解析できませんでした。")
            }
            return
        }

        switch parsed {
        case .pair(let relayURL, let token, let tokenId):
            relayURLString = relayURL.absoluteString
            pairingToken = token
            pendingTokenId = tokenId
            statusBanner = .success("ペアリング URL から接続先とトークンを展開しました。")
        case .approve:
            if showErrorIfInvalid {
                statusBanner = .error("承認用 URL です。ペアリングには stockpile://pair?... を使用してください。")
            }
        }
    }

    private func redeemAndActivate() async {
        guard let baseURL = validatedURL else {
            statusBanner = .error("有効な連携サーバー URL を入力してください。")
            return
        }
        let trimmedPairingToken = pairingToken.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedPairingToken.isEmpty else {
            statusBanner = .error("ペアリングトークンを入力してください。")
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
            statusBanner = .success("ペアリングと同意設定が完了しました。権限画面から許可する操作を選択できます。")
            onCompleted?()
        } catch let error as RelayAPIError {
            statusBanner = .error(error.localizedDescription)
        } catch {
            statusBanner = .error(error.localizedDescription)
        }
    }

    // MARK: - Helpers

    private func stepHeader(number: Int, title: String) -> some View {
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
        }
    }

    private func bannerView(_ banner: BannerState) -> some View {
        let isError: Bool
        let message: String
        switch banner {
        case .success(let text):
            isError = false
            message = text
        case .error(let text):
            isError = true
            message = text
        }

        let color: Color = isError ? .red : AppTheme.accent
        return HStack(alignment: .top, spacing: 10) {
            Image(systemName: isError ? "exclamationmark.circle.fill" : "checkmark.circle.fill")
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

    private func copyToPasteboard(_ text: String, label: String) {
        UIPasteboard.general.string = text
        copiedFeedback = label
    }

    private func formattedDate(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .short
        return formatter.string(from: date)
    }
}
