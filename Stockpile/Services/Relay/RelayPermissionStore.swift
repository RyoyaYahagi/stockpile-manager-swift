import Foundation
import Observation

/// リレー連携の明示的同意・キルスイッチ・機能別個別権限を管理するストア（契約 §3.3 W-02 #15）
@MainActor
@Observable
final class RelayPermissionStore {
    static let shared = RelayPermissionStore(auditLog: .shared, onEmergencyStop: {
        LegacySnapshotSendGate.cancelPendingRequests()
    })

    private(set) var consentEnabled: Bool
    private(set) var consentGrantedAt: Date?
    private(set) var killSwitchEnabled: Bool
    private(set) var legacySendGeneration = UUID()
    private(set) var permissions: [RelayCapability: RelayPermissionLevel]

    @ObservationIgnored private let userDefaults: UserDefaults
    @ObservationIgnored private let keyPrefix: String
    @ObservationIgnored private let auditLog: RelayAuditLogStore?
    @ObservationIgnored private let onEmergencyStop: @MainActor () -> Void

    private var consentEnabledKey: String { "\(keyPrefix).consentEnabled" }
    private var consentGrantedAtKey: String { "\(keyPrefix).consentGrantedAt" }
    private var killSwitchEnabledKey: String { "\(keyPrefix).killSwitchEnabled" }
    private var capabilitiesKey: String { "\(keyPrefix).capabilities" }

    init(
        userDefaults: UserDefaults = .standard,
        keyPrefix: String = "relay.permissions.v1",
        auditLog: RelayAuditLogStore? = nil,
        onEmergencyStop: @escaping @MainActor () -> Void = {}
    ) {
        self.userDefaults = userDefaults
        self.keyPrefix = keyPrefix
        self.auditLog = auditLog
        self.onEmergencyStop = onEmergencyStop

        self.consentEnabled = userDefaults.bool(forKey: "\(keyPrefix).consentEnabled")
        if let timestamp = userDefaults.object(forKey: "\(keyPrefix).consentGrantedAt") as? Double {
            self.consentGrantedAt = Date(timeIntervalSince1970: timestamp)
        } else {
            self.consentGrantedAt = nil
        }
        self.killSwitchEnabled = userDefaults.bool(forKey: "\(keyPrefix).killSwitchEnabled")
        self.permissions = Self.loadPermissions(
            from: userDefaults,
            key: "\(keyPrefix).capabilities"
        )
    }

    /// ストアに保存されている個別権限レベル（クランプ済み）を返す
    func level(for capability: RelayCapability) -> RelayPermissionLevel {
        capability.clamped(permissions[capability] ?? capability.defaultLevel)
    }

    /// 明示的同意・キルスイッチ・契約上限（D1）を考慮した実効権限レベルを返す
    func effectiveLevel(for capability: RelayCapability) -> RelayPermissionLevel {
        guard consentEnabled, !killSwitchEnabled else {
            return .denied
        }
        return capability.clamped(permissions[capability] ?? .denied)
    }

    /// 個別能力の権限レベルを更新する（必ず契約上限でクランプし、監査ログを記録する）
    @discardableResult
    func setLevel(_ level: RelayPermissionLevel, for capability: RelayCapability) -> RelayPermissionLevel {
        let previous = self.level(for: capability)
        let clampedLevel = capability.clamped(level)
        permissions[capability] = clampedLevel
        persistPermissions()

        auditLog?.record(
            action: "permission.changed",
            commandType: capability.rawValue,
            status: clampedLevel.rawValue,
            summary: "\(capability.displayName) の権限を「\(previous.displayName)」から「\(clampedLevel.displayName)」に変更しました"
        )
        return clampedLevel
    }

    func grantConsent(at date: Date = Date()) {
        consentEnabled = true
        consentGrantedAt = date
        persistFlags()

        auditLog?.record(
            action: "consent.granted",
            status: "enabled",
            summary: "AI連携（MCP）への明示的同意を有効にしました"
        )
    }

    func revokeConsent() {
        consentEnabled = false
        consentGrantedAt = nil
        permissions = Self.defaultPermissions()
        persistFlags()
        persistPermissions()

        auditLog?.record(
            action: "consent.revoked",
            status: "revoked",
            summary: "AI連携（MCP）の同意を撤回し、全能力を「不可」にリセットしました"
        )
    }

    /// キルスイッチ（「外部連携をすべて停止」）を切り替える
    func setKillSwitch(_ enabled: Bool) {
        if enabled != killSwitchEnabled {
            legacySendGeneration = UUID()
        }
        killSwitchEnabled = enabled
        persistFlags()
        if enabled { onEmergencyStop() }

        auditLog?.record(
            action: "kill_switch.toggled",
            status: enabled ? "enabled" : "disabled",
            summary: enabled
                ? "キルスイッチをオンにし、外部連携をすべて停止しました"
                : "キルスイッチをオフにしました"
        )
    }

    /// 全15能力の権限を denied にリセットする
    func resetAllToDenied() {
        permissions = Self.defaultPermissions()
        persistPermissions()

        auditLog?.record(
            action: "permission.changed",
            status: RelayPermissionLevel.denied.rawValue,
            summary: "全能力の権限を「不可」にリセットしました"
        )
    }

    /// リレー同期用の権限マップ（capability.rawValue: effectiveLevel.rawValue）を返す
    func permissionsPayloadForRelay() -> [String: String] {
        var payload: [String: String] = [:]
        payload.reserveCapacity(RelayCapability.allCases.count)
        for capability in RelayCapability.allCases {
            payload[capability.rawValue] = effectiveLevel(for: capability).rawValue
        }
        return payload
    }

    /// 現在有効（実効権限が denied 以外）になっている能力数
    var enabledCapabilitiesCount: Int {
        RelayCapability.allCases.filter { effectiveLevel(for: $0) != .denied }.count
    }

    // MARK: - Persistence

    private func persistFlags() {
        userDefaults.set(consentEnabled, forKey: consentEnabledKey)
        if let consentGrantedAt {
            userDefaults.set(consentGrantedAt.timeIntervalSince1970, forKey: consentGrantedAtKey)
        } else {
            userDefaults.removeObject(forKey: consentGrantedAtKey)
        }
        userDefaults.set(killSwitchEnabled, forKey: killSwitchEnabledKey)
    }

    private func persistPermissions() {
        var rawMap: [String: String] = [:]
        rawMap.reserveCapacity(RelayCapability.allCases.count)
        for capability in RelayCapability.allCases {
            rawMap[capability.rawValue] = level(for: capability).rawValue
        }
        if let data = try? JSONEncoder().encode(rawMap) {
            userDefaults.set(data, forKey: capabilitiesKey)
        }
    }

    private static func defaultPermissions() -> [RelayCapability: RelayPermissionLevel] {
        Dictionary(
            uniqueKeysWithValues: RelayCapability.allCases.map { ($0, $0.defaultLevel) }
        )
    }

    private static func loadPermissions(
        from userDefaults: UserDefaults,
        key: String
    ) -> [RelayCapability: RelayPermissionLevel] {
        var result = defaultPermissions()
        guard let data = userDefaults.data(forKey: key),
              let rawMap = try? JSONDecoder().decode([String: String].self, from: data) else {
            return result
        }
        for (rawCapability, rawLevel) in rawMap {
            guard let capability = RelayCapability(rawValue: rawCapability),
                  let level = RelayPermissionLevel(rawValue: rawLevel) else {
                continue
            }
            result[capability] = capability.clamped(level)
        }
        return result
    }
}
