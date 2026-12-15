import SwiftUI
import SwiftData
import UIKit
import UserNotifications
import GoogleSignIn

extension Notification.Name {
    static let didReceiveRelayForegroundNotification = Notification.Name("didReceiveRelayForegroundNotification")
}

/// 通知ペイロードが AI 連携の承認通知かを統一判定する（フォアグラウンド・タップ・サイレント通知の経路差を吸収するため）
enum RelayNotificationPayload {
    static func extractCommandId(from userInfo: [AnyHashable: Any]) -> String? {
        if let raw = userInfo["commandId"] as? String {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { return trimmed }
        }
        if let raw = userInfo["relayCommandId"] as? String {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { return trimmed }
        }
        if let rawDeepLink = userInfo["deepLink"] as? String,
           let url = URL(string: rawDeepLink),
           case .approve(let commandId) = RelayDeepLink.parse(url),
           let commandId {
            let trimmed = commandId.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { return trimmed }
        }
        return nil
    }

    static func isRelayNotification(_ userInfo: [AnyHashable: Any]) -> Bool {
        if extractCommandId(from: userInfo) != nil {
            return true
        }
        if (userInfo["source"] as? String) == "mcp-thin-relay" {
            return true
        }
        if let rawDeepLink = userInfo["deepLink"] as? String,
           let url = URL(string: rawDeepLink),
           case .approve = RelayDeepLink.parse(url) {
            return true
        }
        return false
    }
}

@MainActor
@Observable
final class ModelContainerStartup {
    private(set) var container: ModelContainer?
    private(set) var errorDescription: String?

    init() {
#if DEBUG
        if ScreenshotMode.isActive {
            container = ScreenshotFixtures.makeContainer()
            errorDescription = nil
            return
        }
#endif
        retry()
    }

    func retry() {
        StockpileApp.prepareProtectedApplicationSupportDirectory()
        let configuration = ModelConfiguration(cloudKitDatabase: .none)
        do {
            container = try ModelContainer(
                for: Family.self,
                User.self,
                Bag.self,
                Item.self,
                CustomCategory.self,
                CloudKitDeletionMarker.self,
                NotificationSettings.self,
                configurations: configuration
            )
            errorDescription = nil
        } catch {
            container = nil
            errorDescription = error.localizedDescription
        }
    }
}

final class AppDelegate: NSObject, UIApplicationDelegate, @preconcurrency UNUserNotificationCenterDelegate {
    func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil
    ) -> Bool {
        UNUserNotificationCenter.current().delegate = self
        application.registerForRemoteNotifications()
        return true
    }

    func application(
        _ application: UIApplication,
        didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data
    ) {
        let tokenHex = deviceToken.map { String(format: "%02x", $0) }.joined()
        Task { @MainActor in
            RelayConfigurationStore.shared.saveAPNsDeviceToken(tokenHex)
        }
    }

    func application(
        _ application: UIApplication,
        didReceiveRemoteNotification userInfo: [AnyHashable: Any],
        fetchCompletionHandler completionHandler: @escaping (UIBackgroundFetchResult) -> Void
    ) {
        let isRelayNotification = RelayNotificationPayload.isRelayNotification(userInfo)
        Task { @MainActor in
            // CloudKit 同期の遅延で承認キュー取得がブロックされないよう並列実行する
            async let cloudKitResult = CloudKitSyncRuntime.shared.handleRemoteNotification()
            async let relayHandled = isRelayNotification
                ? CloudKitSyncRuntime.shared.handleRelayRemoteNotification()
                : false
            let (ckResult, isRelayHandled) = await (cloudKitResult, relayHandled)
            if isRelayHandled || ckResult == .newData {
                completionHandler(.newData)
            } else {
                completionHandler(ckResult)
            }
        }
    }
    
    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        Task { @MainActor in
            NotificationTapRelay.storeAndPost(response.notification.request.content.userInfo)
        }
        completionHandler()
    }
    
    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification
    ) async -> UNNotificationPresentationOptions {
        let userInfo = notification.request.content.userInfo
        if RelayNotificationPayload.isRelayNotification(userInfo) {
            await MainActor.run {
                NotificationCenter.default.post(
                    name: .didReceiveRelayForegroundNotification,
                    object: nil,
                    userInfo: userInfo
                )
            }
        }
        return [.banner, .badge, .sound]
    }

    func application(
        _ application: UIApplication,
        configurationForConnecting connectingSceneSession: UISceneSession,
        options: UIScene.ConnectionOptions
    ) -> UISceneConfiguration {
        let configuration = UISceneConfiguration(
            name: nil,
            sessionRole: connectingSceneSession.role
        )
        configuration.delegateClass = CloudKitShareSceneDelegate.self
        return configuration
    }
}

enum AppAppearance: String, CaseIterable, Identifiable {
    case system
    case light
    case dark

    static let storageKey = "settings.appAppearance"
    var id: String { rawValue }

    var colorScheme: ColorScheme? {
        switch self {
        case .system: return nil
        case .light: return .light
        case .dark: return .dark
        }
    }

    var displayName: String {
        switch self {
        case .system: return L10n.string("システム")
        case .light: return L10n.string("ライトモード")
        case .dark: return L10n.string("ダークモード")
        }
    }
}

@main
struct StockpileApp: App {
    @AppStorage(AppAppearance.storageKey) private var appearance: AppAppearance = .system
    @AppStorage(AppDesign.storageKey) private var design: AppDesign = .modern
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @State private var localizationController = LocalizationController()
    @State private var premiumAccessManager = PremiumAccessManager.shared
    @State private var googleDriveLinkManager = GoogleDriveLinkManager.shared
    @State private var modelStartup = ModelContainerStartup()

    var body: some Scene {
        WindowGroup {
            Group {
            if let container = modelStartup.container {
                ContentView()
                    .environment(localizationController)
                    .environment(premiumAccessManager)
                    .environment(googleDriveLinkManager)
                    .environment(\.locale, localizationController.locale)
                    .modelContainer(container)
                    .preferredColorScheme(design == .modern ? appearance.colorScheme : nil)
                    .task {
                        CloudKitSyncRuntime.shared.configure(container: container)
                    }
            } else {
                ModelContainerRecoveryView(
                    diagnostics: modelStartup.errorDescription,
                    retry: modelStartup.retry
                )
            }
            }
            .onOpenURL { url in
                if GIDSignIn.sharedInstance.handle(url) {
                    return
                }
                if let deepLink = RelayDeepLink.parse(url) {
                    RelayDeepLinkRelay.storeAndPost(deepLink)
                }
            }
        }
    }

    static func prepareProtectedApplicationSupportDirectory() {
        guard let appSupportURL = FileManager.default.urls(
            for: .applicationSupportDirectory,
            in: .userDomainMask
        ).first else {
            return
        }

        do {
            try FileManager.default.createDirectory(
                at: appSupportURL,
                withIntermediateDirectories: true
            )
            try FileManager.default.setAttributes(
                [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
                ofItemAtPath: appSupportURL.path
            )
        } catch {
            #if DEBUG
            print("⚠️ Application Support directory preparation failed: \(error)")
            #endif
        }
    }
}

private struct ModelContainerRecoveryView: View {
    let diagnostics: String?
    let retry: @MainActor () -> Void

    var body: some View {
        NavigationStack {
            ContentUnavailableView {
                Label("データを開けませんでした", systemImage: "externaldrive.badge.exclamationmark")
            } description: {
                Text("端末の空き容量とiOSの状態を確認して再試行してください。アプリを削除すると端末内データも失われるため、削除せずサポートへご連絡ください。")
            } actions: {
                Button("再試行", action: retry)
                    .buttonStyle(.borderedProminent)
                if let supportURL = APIConfig.supportURL {
                    Link("サポートを開く", destination: supportURL)
                }
                if let diagnostics, !diagnostics.isEmpty {
                    Text("診断情報: \(diagnostics)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                }
            }
            .padding()
        }
    }
}

/// Bridges CloudKit background notifications to the SwiftData-backed sync service.
/// CloudKit may coalesce or delay silent pushes, so ContentView still performs the
/// normal launch/foreground reconciliation as a fallback.
@MainActor
final class CloudKitSyncRuntime {
    static let shared = CloudKitSyncRuntime()

    private var container: ModelContainer?
    private var isSyncing = false
    private var shouldSyncAgain = false

    private init() {}

    func configure(container: ModelContainer) {
        self.container = container
    }

    func handleRemoteNotification(_ userInfo: [AnyHashable: Any] = [:]) async -> UIBackgroundFetchResult {
        guard container != nil else { return .noData }
        if isSyncing {
            shouldSyncAgain = true
            return .noData
        }

        isSyncing = true
        defer {
            isSyncing = false
        }

        var didSync = false
        repeat {
            shouldSyncAgain = false
            guard let container else { break }
            let context = container.mainContext
            let families = (try? context.fetch(FetchDescriptor<Family>())) ?? []
                .filter { $0.isCloudKitSharedFamily }
            guard !families.isEmpty else { break }

            do {
                let service = CloudKitFamilySharingService(modelContext: context)
                try await service.ensureAutomaticSyncSubscriptions(for: families)
                for family in families {
                    try await service.syncFamilyStateFromCloudKit(for: family)
                }
                didSync = true
            } catch {
                CloudKitSharingDiagnostics.logError(
                    context: "リモート通知からの共有同期",
                    error: error
                )
            }
        } while shouldSyncAgain

        return didSync ? .newData : .failed
    }

    func handleRelayRemoteNotification(_ userInfo: [AnyHashable: Any]) async -> Bool {
        guard RelayNotificationPayload.isRelayNotification(userInfo) else { return false }
        return await handleRelayRemoteNotification()
    }

    func handleRelayRemoteNotification() async -> Bool {
        guard let container else { return false }
        guard RelayPermissionStore.shared.consentEnabled,
              RelayConfigurationStore.shared.isPaired else {
            return false
        }
        let context = container.mainContext
        let families = (try? context.fetch(FetchDescriptor<Family>())) ?? []
        let currentFamily = CurrentFamilyResolver.currentFamily(from: families)
        await RelayApprovalCoordinator.shared.refreshPendingCommands(
            modelContext: context,
            family: currentFamily,
            trigger: .remoteNotification
        )
        return true
    }
}
