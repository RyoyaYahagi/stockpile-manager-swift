import Foundation

/// リレーへの最小化スナップショット送信可否を判定するポリシー（fail-closed）
enum RelaySnapshotPushPolicy {
    /// 明示的同意オフ・キルスイッチオン・未ペアリング・URL未設定のいずれかに該当する場合は
    /// `force == true` であっても必ず `false` を返す。
    static func shouldPush(
        consentEnabled: Bool,
        killSwitchEnabled: Bool,
        isPaired: Bool,
        baseURL: URL?,
        fingerprint: String,
        lastPushedFingerprint: String?,
        force: Bool = false
    ) -> Bool {
        guard consentEnabled, !killSwitchEnabled, isPaired, baseURL != nil else {
            return false
        }
        if force {
            return true
        }
        return fingerprint != lastPushedFingerprint
    }
}

/// リレーへのスナップショット送信結果
enum RelaySnapshotPushResult: Equatable, Sendable {
    case pushed(itemCount: Int, revision: String)
    case skipped
    case failed(String)
}

/// 最小化スナップショット v2 をリレーへ自動プッシュするサービス
@MainActor
final class RelaySnapshotPusher {
    static let shared = RelaySnapshotPusher()

    private let apiClient: RelayAPIClientProtocol
    private let permissionStore: RelayPermissionStore
    private let configStore: RelayConfigurationStore

    init(
        apiClient: RelayAPIClientProtocol = RelayAPIClient(),
        permissionStore: RelayPermissionStore = .shared,
        configStore: RelayConfigurationStore = .shared
    ) {
        self.apiClient = apiClient
        self.permissionStore = permissionStore
        self.configStore = configStore
    }

    func pushIfNeeded(
        items: [Item],
        bags: [Bag],
        categories: [CustomCategory],
        familyName: String?,
        force: Bool = false
    ) async -> RelaySnapshotPushResult {
        guard permissionStore.consentEnabled,
              !permissionStore.killSwitchEnabled,
              configStore.isPaired,
              let baseURL = configStore.validatedRelayBaseURL
        else {
            return .skipped
        }

        let fingerprint = RelaySnapshotBuilder.computeFingerprint(
            items: items,
            bags: bags,
            categories: categories,
            familyName: familyName
        )

        guard RelaySnapshotPushPolicy.shouldPush(
            consentEnabled: permissionStore.consentEnabled,
            killSwitchEnabled: permissionStore.killSwitchEnabled,
            isPaired: configStore.isPaired,
            baseURL: baseURL,
            fingerprint: fingerprint,
            lastPushedFingerprint: configStore.lastSnapshotFingerprint,
            force: force
        ) else {
            return .skipped
        }

        let now = Date()
        let snapshot: RelaySnapshotDocument
        let data: Data
        do {
            snapshot = try RelaySnapshotBuilder.makeSnapshot(
                items: items,
                bags: bags,
                categories: categories,
                familyName: familyName,
                generatedAt: now
            )
            data = try RelaySnapshotBuilder.encodeJSONData(snapshot)
        } catch {
            return .failed(error.localizedDescription)
        }

        do {
            try await apiClient.pushSnapshot(
                baseURL: baseURL,
                authToken: configStore.readAuthToken(),
                data: data
            )
            configStore.lastSnapshotPushedAt = now
            configStore.lastSnapshotFingerprint = fingerprint
            return .pushed(itemCount: snapshot.items.count, revision: snapshot.revision)
        } catch {
            return .failed(error.localizedDescription)
        }
    }
}
