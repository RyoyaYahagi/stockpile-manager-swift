import Foundation
import Observation

enum RelayNotificationTransport: String, Codable, CaseIterable, Identifiable, Sendable {
    case apns
    case ntfy

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .apns:
            return "個人利用 (APNs)"
        case .ntfy:
            return "配布・軽量通知 (ntfy + URL Scheme)"
        }
    }
}

enum RelayURLValidator {
    static func validate(_ rawValue: String) -> URL? {
        let trimmed = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let components = URLComponents(string: trimmed),
              let scheme = components.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = components.host,
              !host.isEmpty,
              components.user == nil,
              components.password == nil,
              components.percentEncodedUser == nil,
              components.percentEncodedPassword == nil,
              let url = components.url
        else {
            return nil
        }
        return url
    }
}

enum RelayDeepLink: Equatable, Sendable {
    case pair(relayURL: URL, token: String, tokenId: String?)
    case approve(commandId: String?)

    static func parse(_ url: URL) -> RelayDeepLink? {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              components.scheme?.lowercased() == "stockpile"
        else {
            return nil
        }

        let host = components.host?.lowercased() ?? ""
        let pathSegments = components.path
            .split(separator: "/")
            .map { String($0).lowercased() }

        let queryItems = components.queryItems ?? []
        func queryValue(_ name: String) -> String? {
            guard let raw = queryItems.first(where: { $0.name == name })?.value else {
                return nil
            }
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }

        if (host == "pair" && pathSegments.isEmpty) || (host.isEmpty && pathSegments == ["pair"]) {
            guard let rawRelay = queryValue("relay"),
                  let relayURL = RelayURLValidator.validate(rawRelay),
                  let token = queryValue("token")
            else {
                return nil
            }
            return .pair(relayURL: relayURL, token: token, tokenId: queryValue("tokenId"))
        }

        let isApproveRoute =
            (host == "relay" && pathSegments == ["approve"]) ||
            (host == "approve" && pathSegments.isEmpty) ||
            (host.isEmpty && (pathSegments == ["approve"] || pathSegments == ["relay", "approve"]))

        if isApproveRoute {
            return .approve(commandId: queryValue("commandId"))
        }

        return nil
    }
}

@MainActor
@Observable
final class RelayConfigurationStore {
    static let shared = RelayConfigurationStore()

    @ObservationIgnored private let userDefaults: UserDefaults
    @ObservationIgnored private let secrets: RelaySecretStorage
    @ObservationIgnored private let keyPrefix: String

    var relayBaseURLString: String {
        didSet { userDefaults.set(relayBaseURLString, forKey: storageKey("relayBaseURLString")) }
    }

    var isPaired: Bool {
        didSet { userDefaults.set(isPaired, forKey: storageKey("isPaired")) }
    }

    var pairedAt: Date? {
        didSet { persistDate(pairedAt, for: "pairedAt") }
    }

    var pairedTokenId: String? {
        didSet { persistOptionalString(pairedTokenId, for: "pairedTokenId") }
    }

    var notificationTransport: RelayNotificationTransport {
        didSet { userDefaults.set(notificationTransport.rawValue, forKey: storageKey("notificationTransport")) }
    }

    var ntfyBaseURLString: String {
        didSet { userDefaults.set(ntfyBaseURLString, forKey: storageKey("ntfyBaseURLString")) }
    }

    var ntfyTopic: String {
        didSet { userDefaults.set(ntfyTopic, forKey: storageKey("ntfyTopic")) }
    }

    var lastDiagnosticsAt: Date? {
        didSet { persistDate(lastDiagnosticsAt, for: "lastDiagnosticsAt") }
    }

    var lastSnapshotPushedAt: Date? {
        didSet { persistDate(lastSnapshotPushedAt, for: "lastSnapshotPushedAt") }
    }

    var lastSnapshotFingerprint: String? {
        didSet { persistOptionalString(lastSnapshotFingerprint, for: "lastSnapshotFingerprint") }
    }

    var validatedRelayBaseURL: URL? {
        RelayURLValidator.validate(relayBaseURLString)
    }

    init(
        userDefaults: UserDefaults = .standard,
        secrets: RelaySecretStorage = RelayKeychainStore.shared,
        keyPrefix: String = "relay.config.v1"
    ) {
        self.userDefaults = userDefaults
        self.secrets = secrets
        self.keyPrefix = keyPrefix

        let key = { (suffix: String) in "\(keyPrefix).\(suffix)" }

        self.relayBaseURLString = userDefaults.string(forKey: key("relayBaseURLString")) ?? ""
        self.isPaired = userDefaults.bool(forKey: key("isPaired"))
        self.pairedAt = userDefaults.object(forKey: key("pairedAt")) as? Date
        self.pairedTokenId = userDefaults.string(forKey: key("pairedTokenId"))

        if let rawTransport = userDefaults.string(forKey: key("notificationTransport")),
           let transport = RelayNotificationTransport(rawValue: rawTransport) {
            self.notificationTransport = transport
        } else {
            self.notificationTransport = .ntfy
        }

        self.ntfyBaseURLString = userDefaults.string(forKey: key("ntfyBaseURLString")) ?? "https://ntfy.sh"
        self.ntfyTopic = userDefaults.string(forKey: key("ntfyTopic")) ?? ""
        self.lastDiagnosticsAt = userDefaults.object(forKey: key("lastDiagnosticsAt")) as? Date
        self.lastSnapshotPushedAt = userDefaults.object(forKey: key("lastSnapshotPushedAt")) as? Date
        self.lastSnapshotFingerprint = userDefaults.string(forKey: key("lastSnapshotFingerprint"))
    }

    func saveAuthToken(_ token: String) {
        let trimmed = token.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            secrets.delete(for: .relayAuthToken)
        } else {
            secrets.save(trimmed, for: .relayAuthToken)
        }
    }

    func readAuthToken() -> String? {
        guard let raw = secrets.read(for: .relayAuthToken) else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    func saveAPNsDeviceToken(_ token: String) {
        let trimmed = token.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            secrets.delete(for: .apnsDeviceToken)
        } else {
            secrets.save(trimmed, for: .apnsDeviceToken)
        }
    }

    func readAPNsDeviceToken() -> String? {
        guard let raw = secrets.read(for: .apnsDeviceToken) else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    func markPaired(relayURL: URL, tokenId: String?, authToken: String?, at date: Date = Date()) {
        relayBaseURLString = relayURL.absoluteString
        isPaired = true
        pairedAt = date
        pairedTokenId = tokenId
        if let authToken {
            saveAuthToken(authToken)
        }
    }

    func clearPairingAndSecrets() {
        isPaired = false
        pairedAt = nil
        pairedTokenId = nil
        lastDiagnosticsAt = nil
        lastSnapshotPushedAt = nil
        lastSnapshotFingerprint = nil
        secrets.deleteAll()
    }

    private func storageKey(_ suffix: String) -> String {
        "\(keyPrefix).\(suffix)"
    }

    private func persistDate(_ value: Date?, for suffix: String) {
        let key = storageKey(suffix)
        if let value {
            userDefaults.set(value, forKey: key)
        } else {
            userDefaults.removeObject(forKey: key)
        }
    }

    private func persistOptionalString(_ value: String?, for suffix: String) {
        let key = storageKey(suffix)
        if let value {
            userDefaults.set(value, forKey: key)
        } else {
            userDefaults.removeObject(forKey: key)
        }
    }
}
