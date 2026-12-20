import SwiftUI
import SwiftData
import UIKit

enum RefreshPalette {
    static let accent = Color(uiColor: UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(red: 0.53, green: 0.80, blue: 0.65, alpha: 1)
            : UIColor(red: 0.13, green: 0.38, blue: 0.29, alpha: 1)
    })
    static let canvas = Color(uiColor: UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(red: 0.11, green: 0.11, blue: 0.10, alpha: 1)
            : UIColor(red: 0.965, green: 0.957, blue: 0.937, alpha: 1)
    })
    static let surface = Color(uiColor: UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(red: 0.17, green: 0.17, blue: 0.15, alpha: 1)
            : .white
    })
}

extension View {
    func readinessCard() -> some View {
        self.padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RefreshPalette.surface, in: RoundedRectangle(cornerRadius: 16))
            .overlay(RoundedRectangle(cornerRadius: 16).strokeBorder(Color.primary.opacity(0.11)))
    }
}

struct RefreshMainView: View {
    @Environment(Router.self) private var router
    var body: some View {
        @Bindable var router = router
        ZStack {
            RefreshPalette.canvas.ignoresSafeArea()
            stack(.home, path: $router.homePath) { _ in RefreshHomeView() }
            stack(.stock, path: $router.stockPath) { active in
                DashboardView(isActive: active, refreshed: true)
            }
            stack(.shopping, path: $router.shoppingPath) { _ in ReadinessShoppingView() }
            stack(.settings, path: $router.settingsPath) { _ in RefreshSettingsView() }
        }
        .tint(RefreshPalette.accent)
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if router.path.isEmpty && !router.isTabBarHidden {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 2) {
                        tab(.home)
                        tab(.stock)
                        add
                        tab(.shopping)
                        tab(.settings)
                    }
                    HStack(spacing: 3) {
                        tab(.home, iconOnly: true)
                        tab(.stock, iconOnly: true)
                        addButton(iconOnly: true)
                        tab(.shopping, iconOnly: true)
                        tab(.settings, iconOnly: true)
                    }
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(RefreshPalette.surface)
                .overlay(alignment: .top) { Divider().accessibilityHidden(true) }
                .accessibilityIdentifier("refresh.tabbar")
            }
        }
    }

    private func stack<Content: View>(_ tab: AppTab, path: Binding<NavigationPath>,
                                     @ViewBuilder content: (Bool) -> Content) -> some View {
        let selected = router.selectedTab == tab
        return NavigationStack(path: path) {
            content(selected).navigationDestination(for: Destination.self) { destination in
                switch destination {
                case .itemDetail(let item): ItemDetailView(item: item)
                case .bagList: BagListView()
                case .settings: RefreshSettingsView()
                case .familySetup: FamilySetupView()
                case .familySettings(let family): FamilySettingsView(family: family)
                case .notificationSettings: NotificationSettingsView()
                }
            }
        }
        .opacity(selected ? 1 : 0)
        .allowsHitTesting(selected)
        .accessibilityHidden(!selected)
    }

    private func tab(_ tab: AppTab, iconOnly: Bool = false) -> some View {
        let selected = router.selectedTab == tab
        return Button {
            router.select(tab)
        } label: {
            VStack(spacing: 4) {
                Image(systemName: tab.symbol)
                    .font(.body.weight(selected ? .bold : .regular))
                if !iconOnly {
                    Text(tab.title).font(.caption2.weight(.medium)).fixedSize()
                }
            }
            .frame(maxWidth: .infinity, minHeight: 48)
            .foregroundStyle(selected ? RefreshPalette.accent : Color.secondary)
            .background {
                if selected { RoundedRectangle(cornerRadius: 12).fill(RefreshPalette.accent.opacity(0.12)) }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text(tab.title))
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private var add: some View { addButton(iconOnly: false) }

    private func addButton(iconOnly: Bool) -> some View {
        Button {
            router.present(.addItem())
        } label: {
            VStack(spacing: 2) {
                Image(systemName: "plus.circle.fill").font(.title2)
                if !iconOnly { Text("追加").font(.caption2.weight(.medium)).fixedSize() }
            }
            .frame(maxWidth: .infinity, minHeight: 48)
            .foregroundStyle(RefreshPalette.accent)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("備蓄品を追加")
        .accessibilityIdentifier("refresh.add")
    }
}

private struct RefreshHomeView: View {
    @Environment(Router.self) private var router
    @Environment(\.readinessStore) private var readiness
    @Query private var items: [Item]
    @Query(sort: \Family.createdAt, order: .reverse) private var families: [Family]
    private var family: Family? { CurrentFamilyResolver.currentFamily(from: families) }

    var body: some View {
        let scoped = InventoryStore.scopedItems(items, family: family)
        let attention = InventoryStore.attentionItems(in: scoped)
        let scope = ReadinessScope(familyID: family?.id)
        let shopping = (readiness?.ledger?.shopping(in: scope) ?? []).filter { !$0.isBought }
        let lastReview = readiness?.ledger?.lastReview(in: scope)
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                HStack(alignment: .bottom) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(Date.now, format: .dateTime.month().day().weekday())
                            .font(.subheadline).foregroundStyle(.secondary)
                        Text("わが家の備え").font(.largeTitle.bold()).accessibilityAddTraits(.isHeader)
                    }
                    Spacer()
                    if let family {
                        NavigationLink(value: Destination.familySettings(family)) {
                            Label(family.shareState == .shared ? "共有中" : "家族と共有", systemImage: "person.2")
                        }
                        .font(.footnote.weight(.semibold))
                    }
                }

                VStack(alignment: .leading, spacing: 10) {
                    Label(lastReview == nil ? "何が足りないか点検する" : "備えの点検", systemImage: "checklist")
                        .font(.headline)
                    if let lastReview {
                        Text("前回の点検：\(lastReview.formatted(date: .abbreviated, time: .shortened))")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    if let plan = readiness?.ledger?.plan(in: scope) {
                        Text("\(plan.people)人・\(plan.days)日分の目安と、登録済みの在庫を比べます。")
                            .foregroundStyle(.secondary)
                    } else {
                        Text("世帯の人数と日数を設定し、登録した在庫と比べます。")
                            .foregroundStyle(.secondary)
                    }
                    if lastReview != nil {
                        NavigationLink {
                            ReadinessResultView()
                        } label: {
                            Text("結果と次の行動を見る").frame(maxWidth: .infinity, minHeight: 32)
                        }
                        .buttonStyle(.borderedProminent)
                        .accessibilityIdentifier("refresh.readiness.last")
                    }
                    NavigationLink {
                        ReadinessIntroView()
                    } label: {
                        Text(lastReview == nil ? "点検を始める" : "前提を確認して点検する")
                            .frame(maxWidth: .infinity, minHeight: 32)
                    }
                    .buttonStyle(.bordered)
                    .accessibilityIdentifier("refresh.readiness.start")
                    Text("食料・飲料の備蓄は3日分から1週間分が目安です。")
                        .font(.caption).foregroundStyle(.secondary)
                }
                .readinessCard()

                HStack {
                    Text("期限の対応").font(.title3.bold()).accessibilityAddTraits(.isHeader)
                    Text("\(attention.count)件").font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    Button("すべて") { router.showExpiryAttention() }
                        .font(.subheadline.weight(.semibold))
                }
                VStack(alignment: .leading, spacing: 0) {
                    if attention.isEmpty {
                        Text("30日以内に期限を迎える登録品はありません。")
                            .font(.subheadline).foregroundStyle(.secondary)
                    } else {
                        ForEach(Array(attention.prefix(4))) { item in
                            NavigationLink(value: Destination.itemDetail(item)) {
                                ItemRow(item: item, showsBag: true, showsReadiness: true)
                                    .frame(minHeight: 44)
                            }
                            .buttonStyle(.plain)
                            if item.id != attention.prefix(4).last?.id {
                                Divider().accessibilityHidden(true)
                            }
                        }
                    }
                }
                .readinessCard()

                if !shopping.isEmpty {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            Text("買うもの").font(.headline).accessibilityAddTraits(.isHeader)
                            Spacer()
                            Button("開く") { router.select(.shopping) }
                        }
                        ForEach(Array(shopping.prefix(3))) { row in Text(row.title) }
                    }
                    .readinessCard()
                }
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 12)
        }
        .background(RefreshPalette.canvas.ignoresSafeArea())
        .toolbar(.hidden, for: .navigationBar)
    }
}

private struct RefreshSettingsView: View {
    @Environment(Router.self) private var router
    @Environment(\.readinessStore) private var readiness
    @Query(sort: \Family.createdAt, order: .reverse) private var families: [Family]
    @AppStorage(AppAppearance.storageKey) private var appearance: AppAppearance = .system
    @AppStorage(AppDesign.storageKey) private var design: AppDesign = .modern
    @AppStorage("app.tutorial.replayRequestToken") private var tutorialReplayRequestToken = 0

    private var family: Family? { CurrentFamilyResolver.currentFamily(from: families) }

    var body: some View {
        let scope = ReadinessScope(familyID: family?.id)
        List {
            Section("備え") {
                NavigationLink {
                    ReadinessPlanEditor(scope: scope,
                                        initial: readiness?.ledger?.plan(in: scope) ?? .init())
                } label: {
                    Label("世帯と日数", systemImage: "person.2")
                }
            }
            Section("家族") {
                if let family {
                    NavigationLink(value: Destination.familySettings(family)) {
                        Label("家族と共有", systemImage: "person.2")
                    }
                } else {
                    NavigationLink(value: Destination.familySetup) {
                        Label("家族と共有", systemImage: "person.2")
                    }
                }
            }
            Section("お知らせ") {
                NotificationReminderCard()
            }
            Section("表示") {
                Picker("デザイン", selection: $design) {
                    Text("新デザイン").tag(AppDesign.refreshed)
                    Text("旧デザイン").tag(AppDesign.modern)
                }
                .pickerStyle(.segmented)
                .accessibilityIdentifier("settings.design")
                Picker("外観", selection: $appearance) {
                    ForEach(AppAppearance.allCases) { option in
                        Text(option.displayName).tag(option)
                    }
                }
                NavigationLink("言語") { LanguageSettingsView() }
            }
            Section("管理") {
                NavigationLink(value: Destination.bagList) {
                    Label("収納場所", systemImage: "tray")
                }
            }
            Section("データと連携") {
                NavigationLink {
                    List {
                        Button("書き出す") { router.present(.exportJSON) }
                        Button("復元する") { router.present(.importJSON) }
                        Text("点検の設定・内容量・買うものはこの端末に保存され、在庫バックアップには含まれません。")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                    .navigationTitle("バックアップ")
                } label: {
                    Label("バックアップ", systemImage: "doc")
                }
                NavigationLink("AI連携（MCP）") { RelayHubView() }
            }
            Section("その他") {
                NavigationLink("詳細設定") { AdvancedSettingsView() }
                NavigationLink("ヘルプとお問い合わせ") {
                    RefreshHelpView(replay: { tutorialReplayRequestToken += 1 })
                }
            }
        }
        .navigationTitle("設定")
        .scrollContentBackground(.hidden)
        .background(RefreshPalette.canvas.ignoresSafeArea())
    }
}

private struct RefreshHelpView: View {
    let replay: () -> Void
    var body: some View {
        List {
            Button("はじめての使い方を見る", action: replay)
            Link("備蓄の目安（首相官邸）", destination: ReadinessWaterResult.guidanceURL)
            if let url = APIConfig.privacyPolicyURL { Link("プライバシーポリシー", destination: url) }
            if let url = APIConfig.supportURL { Link("お問い合わせ", destination: url) }
        }
        .navigationTitle("ヘルプ")
    }
}

struct RefreshDesignGuide: View {
    let onFinish: () -> Void

    var body: some View {
        NavigationStack {
            List {
                Section("ホーム") { Text("世帯と日数を設定すると備えを点検できます。") }
                Section("在庫と追加") { Text("追加から品名・数量を登録できます。内容量は任意です。") }
                Section("設定") { Text("「表示」からデザインをいつでも切り替えられます。") }
            }
            .navigationTitle("はじめての使い方を見る")
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("完了", action: onFinish) }
            }
        }
    }
}
