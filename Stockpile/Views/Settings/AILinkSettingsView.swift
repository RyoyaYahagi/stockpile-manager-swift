import SwiftData
import SwiftUI

/// Muse連携（読み取り専用）の設定ビュー
/// 利用者が自分の送信先（Cloudflare Worker 等）を設定し、備蓄スナップショットを送る。
/// 連携は無料・デフォルトOFF。書き込みトークンは Keychain にだけ保存する。
struct AILinkSettingsView: View {
  @Environment(\.dismiss) private var dismiss

  @Query(sort: \Item.createdAt, order: .forward) private var items: [Item]
  @Query(sort: \Family.createdAt, order: .reverse) private var families: [Family]

  @State private var isEnabled = SnapshotLinkSettings.isEnabled
  @State private var destination = SnapshotLinkSettings.destination
  @State private var autoUploadEnabled = SnapshotLinkSettings.autoUploadEnabled
  @State private var endpointString = SnapshotLinkSettings.endpointURLString
  @State private var writeToken = SnapshotLinkKeychain.readWriteToken() ?? ""
  @State private var isSending = false
  @State private var showSendConfirmation = false
  @State private var showCleanupConfirmation = false
  @State private var sendResult: SendResult?
  @State private var cleanupCompletedMessage: String?
  @State private var promptCopied = false

  @Environment(GoogleDriveLinkManager.self) private var googleLink
  @State private var isGoogleSigningIn = false
  @State private var googleError: String?

  enum SendResult {
    case success(String)
    case error(String)
  }

  private var currentFamily: Family? {
    CurrentFamilyResolver.currentFamily(from: families)
  }

  /// 書き出し（バックアップ）と同じスコープ規則（自動送信と共通）
  private var scopedItems: [Item] {
    SnapshotLinkScope.resolved(items: items, families: families).items
  }

  /// 前回の送信成功時点から内容が変わっているか
  private var hasUnsentChanges: Bool {
    SnapshotFingerprint.compute(items: scopedItems, familyName: currentFamily?.name)
      != SnapshotLinkSettings.lastUploadedFingerprint(for: destination)
  }

  private var isSharedFamily: Bool {
    currentFamily?.isCloudKitSharedFamily ?? false
  }

  private var lastSentText: String? {
    guard let date = SnapshotLinkSettings.lastSentAt(for: destination) else { return nil }
    let formatter = DateFormatter()
    formatter.dateStyle = .medium
    formatter.timeStyle = .short
    return formatter.string(from: date)
  }

  var body: some View {
    NavigationStack {
      ScrollView {
        VStack(spacing: 16) {
          deprecationNoticeCard
            .riseIn(index: 0)

          BackupHeaderCard(
            icon: "sparkles",
            title: "旧Muse連携（非推奨）",
            subtitle: "備蓄データを読み取り専用で渡す旧方式です"
          )
          .riseIn(index: 1)

          if RelayPermissionStore.shared.killSwitchEnabled {
            BackupWarningCard(
              title: L10n.string("旧Museへの送信は停止中"),
              message: L10n.string("緊急停止中は自動・手動送信ができません。旧設定やトークンの解除は引き続きできます。")
            )
          }

          if let sendResult {
            resultView(sendResult)
              .riseIn(index: 2)
          }

          settingsCard
            .riseIn(index: 3)

          if isSharedFamily {
            BackupWarningCard(
              title: L10n.string("家族共有中のデータが含まれます"),
              message: L10n.string("この連携を有効にすると、共有中の家族の備蓄データが、あなたが設定した送信先に送られます。送信はこの端末からのみ行われます。")
            )
            .riseIn(index: 4)
          }

          BackupWarningCard(
            title: L10n.string("送信データは暗号化されません"),
            message: L10n.string(
              "スナップショットは平文のJSONです。アイテム名、JAN、期限、収納場所メモが含まれます。送信先は自分で管理する場所だけを設定してください。")
          )
          .riseIn(index: 5)

          sendCard
            .riseIn(index: 6)

          promptCard
            .riseIn(index: 7)

          cleanupCard
            .riseIn(index: 8)
        }
        .padding(.horizontal, 20)
        .padding(.top, 12)
        .padding(.bottom, 32)
      }
      .appScreenBackground()
      .tint(AppTheme.accent)
      .navigationTitle(L10n.string("旧Muse連携（非推奨）"))
      .navigationBarTitleDisplayMode(.inline)
      .localizedRefresh()
      .toolbar {
        ToolbarItem(placement: .cancellationAction) {
          Button(L10n.string("閉じる")) { dismiss() }
        }
      }
      .alert(L10n.string("スナップショットを送信しますか？"), isPresented: $showSendConfirmation) {
        Button(L10n.string("キャンセル"), role: .cancel) {}
        Button(L10n.string("送信する")) {
          Task { await performSend() }
        }
      } message: {
        Text(
          L10n.format(
            "送信先: %@\n対象: %@件のアイテム",
            destination == .googleDrive
              ? "Google Drive（Stockpile/snapshot.json）" : endpointString,
            String(scopedItems.count)))
      }
      .alert("旧設定とトークンをすべて削除しますか？", isPresented: $showCleanupConfirmation) {
        Button("キャンセル", role: .cancel) {}
        Button("削除する", role: .destructive) {
          cleanupLegacySettings()
        }
      } message: {
        Text("旧Muse連携のスイッチをオフにし、送信先URL・Keychainの書き込みトークンを削除してGoogle Drive連携を解除します。")
      }
      .onChange(of: isEnabled) { _, newValue in
        SnapshotLinkSettings.isEnabled = newValue
      }
      .onChange(of: destination) { _, newValue in
        SnapshotLinkSettings.destination = newValue
        promptCopied = false
      }
      .onChange(of: autoUploadEnabled) { _, newValue in
        SnapshotLinkSettings.autoUploadEnabled = newValue
      }
      .onChange(of: endpointString) { _, newValue in
        SnapshotLinkSettings.endpointURLString = newValue
      }
    }
  }

  private var settingsCard: some View {
    VStack(alignment: .leading, spacing: 12) {
      Toggle(isOn: $isEnabled) {
        Text(L10n.string("Muse連携を使う"))
          .font(.headline)
      }

      if isEnabled {
        VStack(alignment: .leading, spacing: 6) {
          Text(L10n.string("送信先"))
            .font(.subheadline.weight(.semibold))
          Picker(L10n.string("送信先"), selection: $destination) {
            Text(L10n.string("カスタムURL")).tag(SnapshotDestination.customURL)
            Text("Google Drive").tag(SnapshotDestination.googleDrive)
          }
          .pickerStyle(.segmented)
          .labelsHidden()
        }

        if destination == .customURL {
          VStack(alignment: .leading, spacing: 6) {
            Text(L10n.string("送信先URL"))
            .font(.subheadline.weight(.semibold))
          TextField(
            "https://stockpile-snapshot.example.workers.dev/v1/snapshot", text: $endpointString
          )
          .textInputAutocapitalization(.never)
          .autocorrectionDisabled()
          .keyboardType(.URL)
          .font(.footnote.monospaced())
        }

        VStack(alignment: .leading, spacing: 6) {
          Text(L10n.string("書き込みトークン"))
            .font(.subheadline.weight(.semibold))
          SecureField(L10n.string("書き込みトークン"), text: Binding(
            get: { writeToken },
            set: { value in
              writeToken = value
              SnapshotLinkKeychain.saveWriteToken(value)
            }
          ))
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
            .font(.footnote.monospaced())
          Text(L10n.string("トークンはこの端末のKeychainにだけ保存されます。読み取りトークンはMuse側に別途渡してください。"))
            .font(.caption)
            .foregroundStyle(AppTheme.inkSecondary)
          }
        } else {
          googleDriveSection
        }

        Divider()

        Toggle(isOn: $autoUploadEnabled) {
          Text(L10n.string("自動送信"))
            .font(.subheadline.weight(.semibold))
        }
        Text(L10n.string("アイテムの追加・変更・削除を検知して自動で送信します。バックグラウンドでの定期送信はiOSの制約のためできません。対象は、アプリを開いた時と開いている間の変更です。"))
          .font(.caption)
          .foregroundStyle(AppTheme.inkSecondary)
      }
    }
    .padding(16)
    .frame(maxWidth: .infinity, alignment: .leading)
    .cardSurface(radius: 20)
  }

  /// Google Drive 選択時の連携セクション（G-02。Drive への実送信は G-03 / G-04）
  @ViewBuilder
  private var googleDriveSection: some View {
    if googleLink.isRestoring {
      HStack(spacing: 8) {
        ProgressView()
        Text(L10n.string("連携状態を確認しています…"))
          .font(.caption)
          .foregroundStyle(AppTheme.inkSecondary)
      }
    } else if googleLink.isSignedIn {
      HStack(spacing: 10) {
        Image(systemName: "checkmark.circle.fill")
          .foregroundStyle(AppTheme.accent)
        VStack(alignment: .leading, spacing: 2) {
          Text(L10n.string("Google Driveと連携中"))
            .font(.subheadline.weight(.semibold))
          if let email = googleLink.accountEmail {
            Text(email)
              .font(.caption)
              .foregroundStyle(AppTheme.inkSecondary)
          }
        }
        Spacer()
        Button(L10n.string("連携を解除")) {
          googleLink.signOut()
        }
        .font(.subheadline)
      }

      if !googleLink.hasDriveScope {
        Text(L10n.string("Driveへの保存権限が許可されていません。一度連携を解除して、連携し直してください。"))
          .font(.caption)
          .foregroundStyle(AppTheme.inkSecondary)
      }
    } else {
      Button {
        Task { await performGoogleSignIn() }
      } label: {
        Label(
          isGoogleSigningIn ? L10n.string("サインイン中…") : L10n.string("Google Driveと連携"),
          systemImage: "link"
        )
        .font(.subheadline.weight(.semibold))
      }
      .buttonStyle(.plain)
      .foregroundStyle(AppTheme.accent)
      .disabled(isGoogleSigningIn)

      if let googleError {
        Text(googleError)
          .font(.caption)
          .foregroundStyle(.red)
      }
    }

    Text(L10n.format("スナップショットは、あなたのGoogle Driveに「%@」フォルダを作って保存されます。このアプリが作ったファイルにだけアクセスします。", GoogleDriveSnapshotWriter.folderName))
      .font(.caption)
      .foregroundStyle(AppTheme.inkSecondary)
  }

  private func performGoogleSignIn() async {
    isGoogleSigningIn = true
    googleError = nil
    defer { isGoogleSigningIn = false }
    do {
      _ = try await googleLink.signIn()
    } catch {
      googleError = error.localizedDescription
    }
  }

  private var sendCard: some View {
    VStack(spacing: 10) {
      Button {
        showSendConfirmation = true
      } label: {
        Label(
          isSending ? L10n.string("送信中…") : L10n.string("今すぐ送信"),
          systemImage: "paperplane"
        )
        .font(.headline)
        .padding(.vertical, 6)
      }
      .buttonStyle(PrimaryActionButtonStyle())
      .disabled(!isEnabled || isSending || RelayPermissionStore.shared.killSwitchEnabled)

      if let lastSentText {
        Text(L10n.format("最終送信: %@", lastSentText))
          .font(.caption)
          .foregroundStyle(AppTheme.inkSecondary)
      }

      if isEnabled && hasUnsentChanges {
        Text(L10n.string("前回の送信から変更があります"))
          .font(.caption)
          .foregroundStyle(AppTheme.inkSecondary)
      }
    }
  }

  /// 送信先に応じたセットアップ依頼文（カスタムURLは v1、Google Driveは v2）
  private var setupPromptText: String {
    destination == .googleDrive
      ? SnapshotLinkPrompt.makeDrivePrompt()
      : SnapshotLinkPrompt.makePrompt(snapshotURLString: endpointString)
  }

  private var promptDescription: String {
    destination == .googleDrive
      ? L10n.string("下の文をコピーして、あなたのClaudeに貼ると連携設定が始まります。トークンやURLは不要です。")
      : L10n.string("下の文をコピーして、あなたのClaudeに貼ると連携設定が始まります。トークンはこの文に含まれていません。")
  }

  private var promptCard: some View {
    VStack(alignment: .leading, spacing: 10) {
      Text(L10n.string("Museへのセットアップ依頼"))
        .font(.headline)
      Text(promptDescription)
        .font(.caption)
        .foregroundStyle(AppTheme.inkSecondary)

      Text(setupPromptText)
        .font(.caption.monospaced())
        .textSelection(.enabled)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .background(AppTheme.accentSoft, in: RoundedRectangle(cornerRadius: 12, style: .continuous))

      Button {
        UIPasteboard.general.string = setupPromptText
        promptCopied = true
      } label: {
        Label(
          promptCopied ? L10n.string("コピーしました") : L10n.string("プロンプトをコピー"),
          systemImage: promptCopied ? "checkmark" : "doc.on.doc"
        )
        .font(.subheadline.weight(.semibold))
      }
      .buttonStyle(.plain)
      .foregroundStyle(AppTheme.accent)
    }
    .padding(16)
    .frame(maxWidth: .infinity, alignment: .leading)
    .cardSurface(radius: 20)
  }

  private var deprecationNoticeCard: some View {
    VStack(alignment: .leading, spacing: 8) {
      Label("非推奨", systemImage: "exclamationmark.triangle.fill")
        .font(.subheadline.weight(.bold))
        .foregroundStyle(.orange)

      Text("旧Muse連携は非推奨です。今後は設定画面の『AI連携（MCP）』をご利用ください。移行後は下のスイッチをオフにし、設定とトークンを削除できます。")
        .font(.footnote)
        .foregroundStyle(AppTheme.ink)
        .fixedSize(horizontal: false, vertical: true)
    }
    .padding(16)
    .frame(maxWidth: .infinity, alignment: .leading)
    .background(Color.orange.opacity(0.10), in: RoundedRectangle(cornerRadius: 20, style: .continuous))
    .overlay(
      RoundedRectangle(cornerRadius: 20, style: .continuous)
        .stroke(Color.orange.opacity(0.35), lineWidth: 1)
    )
  }

  private var cleanupCard: some View {
    VStack(alignment: .leading, spacing: 10) {
      Label("旧設定のクリーンアップ", systemImage: "trash.fill")
        .font(.headline)
        .foregroundStyle(.red)

      Text("移行が完了したら、旧設定・トークン・Google Drive連携をこの端末からまとめて削除できます。")
        .font(.caption)
        .foregroundStyle(AppTheme.inkSecondary)
        .fixedSize(horizontal: false, vertical: true)

      if let cleanupCompletedMessage {
        HStack(spacing: 8) {
          Image(systemName: "checkmark.circle.fill")
            .foregroundStyle(AppTheme.accent)
          Text(cleanupCompletedMessage)
            .font(.caption)
            .foregroundStyle(AppTheme.ink)
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(AppTheme.accentSoft, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
      }

      Button(role: .destructive) {
        showCleanupConfirmation = true
      } label: {
        Label("旧設定とトークンをすべて削除", systemImage: "trash")
          .font(.subheadline.weight(.semibold))
          .frame(maxWidth: .infinity)
          .padding(.vertical, 10)
      }
      .buttonStyle(.borderedProminent)
      .tint(.red)
    }
    .padding(16)
    .frame(maxWidth: .infinity, alignment: .leading)
    .background(AppTheme.card, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
    .overlay(
      RoundedRectangle(cornerRadius: 20, style: .continuous)
        .stroke(Color.red.opacity(0.28), lineWidth: 1)
    )
  }

  private func cleanupLegacySettings() {
    LegacySnapshotSendGate.cancelPendingRequests()
    isEnabled = false
    autoUploadEnabled = false
    endpointString = ""
    writeToken = ""
    SnapshotLinkSettings.isEnabled = false
    SnapshotLinkSettings.autoUploadEnabled = false
    SnapshotLinkSettings.endpointURLString = ""
    googleLink.signOut()
    guard SnapshotLinkKeychain.deleteWriteToken() else {
      cleanupCompletedMessage = nil
      sendResult = .error(L10n.string("旧Museへの送信は無効にしましたが、トークンの削除を確認できませんでした。"))
      return
    }
    let message = L10n.string("旧設定とトークンをこの端末から削除しました。")
    cleanupCompletedMessage = message
    sendResult = .success(message)
  }

  @ViewBuilder
  private func resultView(_ result: SendResult) -> some View {
    switch result {
    case .success(let message):
      BackupResultBanner(isSuccess: true, message: message)
    case .error(let message):
      BackupResultBanner(isSuccess: false, message: message)
    }
  }

  /// 選択中の送信先に応じて送信する（G-04）
  private func performSend() async {
    guard let permit = LegacySnapshotSendGate.begin() else {
      sendResult = .error(L10n.string("外部連携の緊急停止により送信を中止しました"))
      return
    }
    switch destination {
    case .customURL:
      await performSendToCustomURL(permit: permit)
    case .googleDrive:
      await performSendToDrive(permit: permit)
    }
  }

  private func performSendToCustomURL(permit: LegacySnapshotSendGate.Permit) async {
    guard let endpoint = SnapshotLinkSettings.validatedEndpoint(endpointString) else {
      sendResult = .error(SnapshotUploadError.invalidEndpoint.errorDescription ?? "")
      return
    }
    let token = writeToken.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !token.isEmpty else {
      sendResult = .error(SnapshotUploadError.notConfigured.errorDescription ?? "")
      return
    }

    isSending = true
    defer { isSending = false }

    do {
      let data = try SnapshotBuilder.makeJSONData(
        items: scopedItems,
        familyName: currentFamily?.name
      )
      let response = try await SnapshotUploader.upload(
        data: data, endpoint: endpoint, writeToken: token, permit: permit)
      try LegacySnapshotSendGate.require(permit)
      SnapshotLinkSettings.setLastSentAt(Date(), for: .customURL)
      SnapshotLinkSettings.setLastUploadedFingerprint(
        SnapshotFingerprint.compute(items: scopedItems, familyName: currentFamily?.name),
        for: .customURL)
      let count = (response["itemCount"] as? Int) ?? scopedItems.count
      sendResult = .success(L10n.format("%@件のアイテムを送信しました", String(count)))
    } catch let error as SnapshotUploadError {
      sendResult = .error(error.errorDescription ?? error.localizedDescription)
    } catch {
      sendResult = .error(error.localizedDescription)
    }
  }

  private func performSendToDrive(permit: LegacySnapshotSendGate.Permit) async {
    isSending = true
    defer { isSending = false }

    do {
      let data = try SnapshotBuilder.makeJSONData(
        items: scopedItems,
        familyName: currentFamily?.name
      )
      try await googleLink.uploadSnapshot(data: data, permit: permit)
      try LegacySnapshotSendGate.require(permit)
      SnapshotLinkSettings.setLastSentAt(Date(), for: .googleDrive)
      SnapshotLinkSettings.setLastUploadedFingerprint(
        SnapshotFingerprint.compute(items: scopedItems, familyName: currentFamily?.name),
        for: .googleDrive)
      sendResult = .success(
        L10n.format("%@件のアイテムを送信しました", String(scopedItems.count)))
    } catch let error as GoogleDriveUploadError {
      sendResult = .error(error.errorDescription ?? error.localizedDescription)
    } catch {
      sendResult = .error(error.localizedDescription)
    }
  }
}

#Preview("AILinkSettingsView") {
  AILinkSettingsView()
    .environment(GoogleDriveLinkManager.shared)
    .modelContainer(for: [Family.self, Item.self], inMemory: true)
}
