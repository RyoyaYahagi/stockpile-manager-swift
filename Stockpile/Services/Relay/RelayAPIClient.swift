import Foundation

struct RelayDiagnosticsResponse: Codable, Equatable, Sendable {
    let ok: Bool
    let version: String?
    let checkedAt: String?
    let snapshotCached: Bool
    let snapshotGeneratedAt: String?
    let snapshotAgeSeconds: Int?
    let pendingCommandsCount: Int
    let consentEnabled: Bool
    let killSwitch: Bool
    let notifierProvider: String?
    let notifierConfigured: Bool

    init(
        ok: Bool,
        version: String? = nil,
        checkedAt: String? = nil,
        snapshotCached: Bool = false,
        snapshotGeneratedAt: String? = nil,
        snapshotAgeSeconds: Int? = nil,
        pendingCommandsCount: Int = 0,
        consentEnabled: Bool = false,
        killSwitch: Bool = false,
        notifierProvider: String? = nil,
        notifierConfigured: Bool = false
    ) {
        self.ok = ok
        self.version = version
        self.checkedAt = checkedAt
        self.snapshotCached = snapshotCached
        self.snapshotGeneratedAt = snapshotGeneratedAt
        self.snapshotAgeSeconds = snapshotAgeSeconds
        self.pendingCommandsCount = pendingCommandsCount
        self.consentEnabled = consentEnabled
        self.killSwitch = killSwitch
        self.notifierProvider = notifierProvider
        self.notifierConfigured = notifierConfigured
    }

    private enum CodingKeys: String, CodingKey {
        case ok
        case version
        case checkedAt
        case snapshotCached
        case snapshotGeneratedAt
        case snapshotAgeSeconds
        case pendingCommandsCount
        case consentEnabled
        case killSwitch
        case notifierProvider
        case notifierConfigured
        case apps
        case notifier
    }

    private struct AppsContainer: Decodable {
        let stockpile: StockpileDiagnostics?
    }

    private struct StockpileDiagnostics: Decodable {
        let consentEnabled: Bool?
        let killSwitch: Bool?
        let snapshotCached: Bool?
        let snapshotGeneratedAt: String?
        let snapshotAgeSeconds: Int?
        let pendingCommandsCount: Int?
        let snapshot: SnapshotSection?
    }

    private struct SnapshotSection: Decodable {
        let cached: Bool?
        let generatedAt: String?
        let ageSeconds: Int?
    }

    private struct NotifierSection: Decodable {
        let provider: String?
        let configured: Bool?
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)

        self.ok = try container.decodeIfPresent(Bool.self, forKey: .ok) ?? false
        self.version = try container.decodeIfPresent(String.self, forKey: .version)
        self.checkedAt = try container.decodeIfPresent(String.self, forKey: .checkedAt)

        let apps = try container.decodeIfPresent(AppsContainer.self, forKey: .apps)
        let stockpile = apps?.stockpile
        let notifier = try container.decodeIfPresent(NotifierSection.self, forKey: .notifier)

        self.snapshotCached =
            try stockpile?.snapshotCached
            ?? stockpile?.snapshot?.cached
            ?? container.decodeIfPresent(Bool.self, forKey: .snapshotCached)
            ?? false

        self.snapshotGeneratedAt =
            try stockpile?.snapshotGeneratedAt
            ?? stockpile?.snapshot?.generatedAt
            ?? container.decodeIfPresent(String.self, forKey: .snapshotGeneratedAt)

        self.snapshotAgeSeconds =
            try stockpile?.snapshotAgeSeconds
            ?? stockpile?.snapshot?.ageSeconds
            ?? container.decodeIfPresent(Int.self, forKey: .snapshotAgeSeconds)

        self.pendingCommandsCount =
            try stockpile?.pendingCommandsCount
            ?? container.decodeIfPresent(Int.self, forKey: .pendingCommandsCount)
            ?? 0

        self.consentEnabled =
            try stockpile?.consentEnabled
            ?? container.decodeIfPresent(Bool.self, forKey: .consentEnabled)
            ?? false

        self.killSwitch =
            try stockpile?.killSwitch
            ?? container.decodeIfPresent(Bool.self, forKey: .killSwitch)
            ?? false

        self.notifierProvider =
            try notifier?.provider
            ?? container.decodeIfPresent(String.self, forKey: .notifierProvider)

        self.notifierConfigured =
            try notifier?.configured
            ?? container.decodeIfPresent(Bool.self, forKey: .notifierConfigured)
            ?? false
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(ok, forKey: .ok)
        try container.encodeIfPresent(version, forKey: .version)
        try container.encodeIfPresent(checkedAt, forKey: .checkedAt)
        try container.encode(snapshotCached, forKey: .snapshotCached)
        try container.encodeIfPresent(snapshotGeneratedAt, forKey: .snapshotGeneratedAt)
        try container.encodeIfPresent(snapshotAgeSeconds, forKey: .snapshotAgeSeconds)
        try container.encode(pendingCommandsCount, forKey: .pendingCommandsCount)
        try container.encode(consentEnabled, forKey: .consentEnabled)
        try container.encode(killSwitch, forKey: .killSwitch)
        try container.encodeIfPresent(notifierProvider, forKey: .notifierProvider)
        try container.encode(notifierConfigured, forKey: .notifierConfigured)
    }
}

struct RelayPairingRedeemResponse: Codable, Equatable, Sendable {
    let ok: Bool
    let app: String
    let tokenId: String
    let relayUrl: String
    let redeemedAt: String
    let consentEnabled: Bool
}

enum RelayAPIError: Error, LocalizedError, Equatable {
    case notConfigured
    case invalidURL
    case unauthorized
    case httpError(statusCode: Int, code: String?, message: String)
    case decodingFailed
    case network(String)

    var errorDescription: String? {
        switch self {
        case .notConfigured:
            return "AI連携（MCP）の接続が設定されていません。"
        case .invalidURL:
            return "連携サーバーの URL 形式が正しくありません。"
        case .unauthorized:
            return "連携サーバーの認証に失敗しました。トークンを確認してください。"
        case .httpError(let statusCode, let code, let message):
            if let code, !code.isEmpty {
                return "連携サーバーエラー (\(statusCode) / \(code)): \(message)"
            }
            return "連携サーバーエラー (\(statusCode)): \(message)"
        case .decodingFailed:
            return "連携サーバーからの応答の解析に失敗しました。"
        case .network(let detail):
            return "通信エラーが発生しました: \(detail)"
        }
    }
}

protocol RelayAPIClientProtocol: Sendable {
    func checkDiagnostics(baseURL: URL, authToken: String?) async throws -> RelayDiagnosticsResponse
    func redeemPairing(
        baseURL: URL,
        token: String,
        enableConsent: Bool,
        authToken: String?
    ) async throws -> RelayPairingRedeemResponse
    func syncPermissions(
        baseURL: URL,
        authToken: String?,
        consentEnabled: Bool,
        killSwitch: Bool,
        permissions: [String: String]
    ) async throws
    func pushSnapshot(baseURL: URL, authToken: String?, data: Data) async throws
    func fetchPendingCommands(baseURL: URL, authToken: String?) async throws -> [RelayPendingItem]
    func submitCommandResult(baseURL: URL, authToken: String?, result: RelayCommandResult) async throws
    func submitBatchResults(baseURL: URL, authToken: String?, results: [RelayCommandResult]) async throws
    func deleteRelayData(baseURL: URL, authToken: String?) async throws
}

final class RelayAPIClient: RelayAPIClientProtocol, @unchecked Sendable {
    static let shared = RelayAPIClient()
    static let defaultTimeoutInterval: TimeInterval = 10
    static let pendingFetchTimeoutInterval: TimeInterval = 8

    private let session: URLSession
    private let timeoutInterval: TimeInterval

    init(
        session: URLSession? = nil,
        timeoutInterval: TimeInterval = RelayAPIClient.defaultTimeoutInterval
    ) {
        self.timeoutInterval = timeoutInterval
        if let session {
            self.session = session
        } else {
            let config = URLSessionConfiguration.ephemeral
            config.timeoutIntervalForRequest = timeoutInterval
            config.timeoutIntervalForResource = max(timeoutInterval, 15)
            config.requestCachePolicy = .reloadIgnoringLocalCacheData
            self.session = URLSession(configuration: config)
        }
    }

    func checkHealth(baseURL: URL) async throws -> Bool {
        let request = try buildRequest(
            baseURL: baseURL,
            path: "/healthz",
            method: "GET",
            authToken: nil,
            body: nil
        )
        let data = try await perform(request)
        guard let decoded = try? JSONDecoder().decode(HealthzWireResponse.self, from: data) else {
            throw RelayAPIError.decodingFailed
        }
        return decoded.ok
    }

    func checkDiagnostics(baseURL: URL, authToken: String?) async throws -> RelayDiagnosticsResponse {
        let request = try buildRequest(
            baseURL: baseURL,
            path: "/v1/diagnostics",
            method: "GET",
            authToken: authToken,
            body: nil
        )
        let data = try await perform(request)
        do {
            return try JSONDecoder().decode(RelayDiagnosticsResponse.self, from: data)
        } catch {
            throw RelayAPIError.decodingFailed
        }
    }

    func redeemPairing(
        baseURL: URL,
        token: String,
        enableConsent: Bool,
        authToken: String?
    ) async throws -> RelayPairingRedeemResponse {
        let payload = PairingRedeemRequest(
            app: "stockpile",
            token: token,
            enableConsent: enableConsent
        )
        let body = try encodeJSON(payload)
        let request = try buildRequest(
            baseURL: baseURL,
            path: "/v1/pairing/redeem",
            method: "POST",
            authToken: authToken,
            body: body
        )
        let data = try await perform(request)
        do {
            return try JSONDecoder().decode(RelayPairingRedeemResponse.self, from: data)
        } catch {
            throw RelayAPIError.decodingFailed
        }
    }

    func fetchPermissions(baseURL: URL, authToken: String?) async throws -> Data {
        let request = try buildRequest(
            baseURL: baseURL,
            path: "/v1/apps/stockpile/permissions",
            method: "GET",
            authToken: authToken,
            body: nil
        )
        return try await perform(request)
    }

    func syncPermissions(
        baseURL: URL,
        authToken: String?,
        consentEnabled: Bool,
        killSwitch: Bool,
        permissions: [String: String]
    ) async throws {
        let payload = PermissionsSyncRequest(
            consentEnabled: consentEnabled,
            killSwitch: killSwitch,
            permissions: permissions
        )
        let body = try encodeJSON(payload)
        let request = try buildRequest(
            baseURL: baseURL,
            path: "/v1/apps/stockpile/permissions",
            method: "PUT",
            authToken: authToken,
            body: body
        )
        _ = try await perform(request)
    }

    func setKillSwitch(baseURL: URL, authToken: String?, enabled: Bool) async throws {
        let payload = KillSwitchRequest(killSwitch: enabled)
        let body = try encodeJSON(payload)
        let request = try buildRequest(
            baseURL: baseURL,
            path: "/v1/apps/stockpile/kill-switch",
            method: "POST",
            authToken: authToken,
            body: body
        )
        _ = try await perform(request)
    }

    func pushSnapshot(baseURL: URL, authToken: String?, data: Data) async throws {
        let request = try buildRequest(
            baseURL: baseURL,
            path: "/v1/apps/stockpile/snapshot",
            method: "PUT",
            authToken: authToken,
            body: data
        )
        _ = try await perform(request)
    }

    func fetchPendingCommands(baseURL: URL, authToken: String?) async throws -> [RelayPendingItem] {
        let request = try buildRequest(
            baseURL: baseURL,
            path: "/v1/apps/stockpile/commands/pending",
            method: "GET",
            authToken: authToken,
            body: nil,
            timeoutInterval: Self.pendingFetchTimeoutInterval
        )
        let data = try await perform(request)
        do {
            let decoded = try JSONDecoder().decode(PendingCommandsWireResponse.self, from: data)
            return decoded.resolvedItems
        } catch {
            throw RelayAPIError.decodingFailed
        }
    }

    func submitCommandResult(baseURL: URL, authToken: String?, result: RelayCommandResult) async throws {
        let allowed = CharacterSet.urlPathAllowed.subtracting(CharacterSet(charactersIn: "/"))
        guard let encodedCommandId = result.commandId.addingPercentEncoding(withAllowedCharacters: allowed),
              !encodedCommandId.isEmpty
        else {
            throw RelayAPIError.invalidURL
        }
        let body = try encodeJSON(result)
        let request = try buildRequest(
            baseURL: baseURL,
            path: "/v1/apps/stockpile/commands/\(encodedCommandId)/result",
            method: "POST",
            authToken: authToken,
            body: body
        )
        _ = try await perform(request)
    }

    func submitBatchResults(baseURL: URL, authToken: String?, results: [RelayCommandResult]) async throws {
        let payload = BatchCommandResultsRequest(results: results)
        let body = try encodeJSON(payload)
        let request = try buildRequest(
            baseURL: baseURL,
            path: "/v1/apps/stockpile/commands/results",
            method: "POST",
            authToken: authToken,
            body: body
        )
        _ = try await perform(request)
    }

    func deleteRelayData(baseURL: URL, authToken: String?) async throws {
        let request = try buildRequest(
            baseURL: baseURL,
            path: "/v1/apps/stockpile/relay-data",
            method: "DELETE",
            authToken: authToken,
            body: nil
        )
        _ = try await perform(request)
    }

    // MARK: - Private Helpers

    private func buildRequest(
        baseURL: URL,
        path: String,
        method: String,
        authToken: String?,
        body: Data?,
        timeoutInterval overrideTimeout: TimeInterval? = nil
    ) throws -> URLRequest {
        guard let endpointURL = resolveEndpointURL(baseURL: baseURL, path: path) else {
            throw RelayAPIError.invalidURL
        }

        var request = URLRequest(
            url: endpointURL,
            timeoutInterval: overrideTimeout ?? timeoutInterval
        )
        request.httpMethod = method
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.setValue("application/json", forHTTPHeaderField: "Accept")

        if let rawToken = authToken?.trimmingCharacters(in: .whitespacesAndNewlines),
           !rawToken.isEmpty {
            request.setValue(rawToken, forHTTPHeaderField: "X-Internal-Auth")
            request.setValue("Bearer \(rawToken)", forHTTPHeaderField: "Authorization")
        }

        if let body {
            request.httpBody = body
            request.setValue("application/json; charset=utf-8", forHTTPHeaderField: "Content-Type")
        }

        return request
    }

    private func resolveEndpointURL(baseURL: URL, path: String) -> URL? {
        guard let validated = RelayURLValidator.validate(baseURL.absoluteString),
              var components = URLComponents(url: validated, resolvingAgainstBaseURL: false)
        else {
            return nil
        }

        let trimmedBasePath = components.percentEncodedPath.hasSuffix("/")
            ? String(components.percentEncodedPath.dropLast())
            : components.percentEncodedPath
        let normalizedSuffix = path.hasPrefix("/") ? path : "/\(path)"
        components.percentEncodedPath = trimmedBasePath + normalizedSuffix
        components.query = nil
        components.fragment = nil
        return components.url
    }

    private func encodeJSON<T: Encodable>(_ value: T) throws -> Data {
        do {
            return try JSONEncoder().encode(value)
        } catch {
            throw RelayAPIError.decodingFailed
        }
    }

    private func perform(_ request: URLRequest) async throws -> Data {
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
        } catch {
            throw RelayAPIError.network(error.localizedDescription)
        }

        guard let httpResponse = response as? HTTPURLResponse else {
            throw RelayAPIError.network("HTTP レスポンスを取得できませんでした。")
        }

        let statusCode = httpResponse.statusCode
        if (200..<300).contains(statusCode) {
            return data
        }

        let parsedError = try? JSONDecoder().decode(RelayErrorWireEnvelope.self, from: data)
        let errorCode = parsedError?.error?.code
        let errorMessage = parsedError?.error?.message
            ?? HTTPURLResponse.localizedString(forStatusCode: statusCode)

        if statusCode == 401 || errorCode == "UNAUTHORIZED" {
            throw RelayAPIError.unauthorized
        }

        throw RelayAPIError.httpError(
            statusCode: statusCode,
            code: errorCode,
            message: errorMessage
        )
    }
}

// MARK: - Wire DTOs

private struct HealthzWireResponse: Decodable {
    let ok: Bool
}

private struct PairingRedeemRequest: Encodable {
    let app: String
    let token: String
    let enableConsent: Bool
}

private struct PermissionsSyncRequest: Encodable {
    let consentEnabled: Bool
    let killSwitch: Bool
    let permissions: [String: String]
}

private struct KillSwitchRequest: Encodable {
    let killSwitch: Bool
}

private struct BatchCommandResultsRequest: Encodable {
    let results: [RelayCommandResult]
}

private struct RelayErrorWireEnvelope: Decodable {
    struct Body: Decodable {
        let code: String?
        let message: String?
    }

    let ok: Bool?
    let error: Body?
}

private struct PendingCommandsWireResponse: Decodable {
    let items: [PendingCommandWireItem]?

    var resolvedItems: [RelayPendingItem] {
        items?.map(\.pendingItem) ?? []
    }
}

private struct PendingCommandWireItem: Decodable {
    let pendingItem: RelayPendingItem

    private enum CodingKeys: String, CodingKey {
        case envelope
        case commandId
        case idempotencyKey
        case issuedAt
        case origin
        case type
        case payload
        case baseUpdatedAt
        case expiresAt
        case state
        case status
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)

        if let envelope = try container.decodeIfPresent(RelayCommandEnvelope.self, forKey: .envelope) {
            let expiresAt = try container.decodeIfPresent(String.self, forKey: .expiresAt) ?? ""
            let state =
                try container.decodeIfPresent(RelayCommandStatus.self, forKey: .state)
                ?? container.decodeIfPresent(RelayCommandStatus.self, forKey: .status)
                ?? .pendingApproval
            self.pendingItem = RelayPendingItem(envelope: envelope, expiresAt: expiresAt, state: state)
            return
        }

        let commandId = try container.decode(String.self, forKey: .commandId)
        let type = try container.decode(String.self, forKey: .type)
        let issuedAt = try container.decodeIfPresent(String.self, forKey: .issuedAt) ?? ""
        let origin = try container.decodeIfPresent(String.self, forKey: .origin) ?? ""
        let payload = try container.decodeIfPresent([String: RelayJSONValue].self, forKey: .payload) ?? [:]
        let baseUpdatedAt = try container.decodeIfPresent(String.self, forKey: .baseUpdatedAt)
        let idempotencyKey = try container.decodeIfPresent(String.self, forKey: .idempotencyKey)
        let expiresAt = try container.decodeIfPresent(String.self, forKey: .expiresAt) ?? ""
        let state =
            try container.decodeIfPresent(RelayCommandStatus.self, forKey: .state)
            ?? container.decodeIfPresent(RelayCommandStatus.self, forKey: .status)
            ?? .pendingApproval

        let envelope = RelayCommandEnvelope(
            commandId: commandId,
            issuedAt: issuedAt,
            origin: origin,
            type: type,
            payload: payload,
            baseUpdatedAt: baseUpdatedAt,
            idempotencyKey: idempotencyKey
        )
        self.pendingItem = RelayPendingItem(envelope: envelope, expiresAt: expiresAt, state: state)
    }
}
