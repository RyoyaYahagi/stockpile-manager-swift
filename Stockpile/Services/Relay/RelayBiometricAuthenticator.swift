import Foundation
import LocalAuthentication

/// リレーコマンド承認時の端末生体認証／パスコード認証プロトコル
protocol RelayBiometricAuthenticating: Sendable {
    func authenticate(reason: String) async -> Bool
}

/// LocalAuthentication（Face ID / Touch ID / デバイスパスコード）を用いた標準認証実装
final class RelayBiometricAuthenticator: RelayBiometricAuthenticating, @unchecked Sendable {
    init() {}

    func authenticate(reason: String) async -> Bool {
        let context = LAContext()
        var error: NSError?
        guard context.canEvaluatePolicy(.deviceOwnerAuthentication, error: &error) else {
            return false
        }
        do {
            return try await context.evaluatePolicy(
                .deviceOwnerAuthentication,
                localizedReason: reason
            )
        } catch {
            return false
        }
    }
}

/// テスト・プレビュー用の認証スタブ
struct StubBiometricAuthenticator: RelayBiometricAuthenticating {
    var shouldSucceed: Bool

    init(shouldSucceed: Bool = true) {
        self.shouldSucceed = shouldSucceed
    }

    func authenticate(reason: String) async -> Bool {
        shouldSucceed
    }
}
