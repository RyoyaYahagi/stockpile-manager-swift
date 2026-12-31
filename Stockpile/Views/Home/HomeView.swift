import SwiftUI
import SwiftData

/// ホーム: 登録した備蓄の期限と品ぞろえ
struct HomeView: View {
    /// このタブが表示されているか。非表示の間は重い派生データを作り直さない
    let isActive: Bool

    @Environment(\.modelContext) private var modelContext
    @Environment(Router.self) private var router

    @Query(sort: \Item.expiryDate) private var items: [Item]
    @Query(sort: \Family.createdAt, order: .reverse) private var families: [Family]

    @State private var stockSaveError = false
    @State private var toastMessage: String?
    @State private var toastToken = UUID()
    @State private var derivedCache = HomeDerivedCache()

    private var currentFamily: Family? {
        CurrentFamilyResolver.currentFamily(from: families)
    }

    private var scopedItems: [Item] {
        InventoryStore.scopedItems(items, family: currentFamily)
    }

    var body: some View {
        let derived = derivedCache.derived(for: scopedItems, isActive: isActive)
        let items = derived.items
        let attention = derived.attention

        TutorialScrollReader {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                header

                if items.isEmpty {
                    emptyState
                        .padding(.top, 20)
                } else {
                    readinessCard(readiness: derived.readiness, attentionCount: attention.count)
                        .tutorialTarget(.homeReadiness)
                        .padding(.top, 20)
                        .riseIn()

                    SectionHeading(title: "いま対応が必要", count: attention.count)
                        .tutorialTarget(.homeAttention, isEnabled: !attention.isEmpty, scrollID: true)
                        .padding(.top, 28)
                        .padding(.bottom, 12)

                    if attention.isEmpty {
                        allClearCard
                            .riseIn(index: 1)
                    } else {
                        LazyVStack(spacing: 12) {
                            ForEach(Array(attention.enumerated()), id: \.element.id) { index, item in
                                AttentionCard(
                                    item: item,
                                    onOpen: { router.push(.itemDetail(item)) },
                                    onUseOne: { useOne(item) },
                                    onRenew: { router.present(.renewItem(item)) }
                                )
                                .tutorialTarget(.homeAttention, isEnabled: index == 0)
                                .riseIn(index: index + 1)
                            }
                        }
                    }
                }

                if !items.isEmpty {
                    SectionHeading(title: "ジャンル")
                        .padding(.top, 28)
                        .padding(.bottom, 12)
                    categoryGrid(entries: derived.categoryEntries)
                }
            }
            .padding(.horizontal, 20)
            .padding(.top, 8)
            .padding(.bottom, 24)
        }
        }
        .appScreenBackground()
        .toolbar(.hidden, for: .navigationBar)
        .overlay(alignment: .bottom) {
            if let toastMessage {
                ToastView(message: toastMessage)
                    .padding(.bottom, 100)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .task(id: toastToken) {
            guard toastMessage != nil else { return }
            do { try await Task.sleep(for: .seconds(2.4)) } catch { return }
            guard !Task.isCancelled else { return }
            withAnimation(AppTheme.popAnimation) { toastMessage = nil }
        }
        .alert("在庫を保存できませんでした。入力を確認して再試行してください。", isPresented: $stockSaveError) {
            Button("閉じる", role: .cancel) {}
        }
    }

    // MARK: - Sections

    private var header: some View {
        HStack(alignment: .bottom) {
            VStack(alignment: .leading, spacing: 4) {
                Text(Date.now, format: .dateTime.month().day().weekday(.abbreviated))
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(AppTheme.inkSecondary)
                Text("わが家の備え")
                    .font(.system(.largeTitle, design: .rounded, weight: .bold))
                    .foregroundStyle(AppTheme.ink)
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
            }
            Spacer(minLength: 12)
            if currentFamily != nil {
                Button {
                    router.select(.family)
                } label: {
                    Image(systemName: "person.2.fill")
                        .font(.system(size: 17, weight: .semibold))
                        .foregroundStyle(AppTheme.accentInk)
                        .frame(width: 48, height: 48)
                        .contentShape(Circle())
                }
                .buttonStyle(PressableButtonStyle(scale: 0.92))
                .glassSurface(in: Circle(), interactive: true)
                .accessibilityLabel(Text("家族"))
            }
        }
        .padding(.top, 12)
    }

    private func readinessCard(readiness: InventoryStore.Readiness, attentionCount: Int) -> some View {
        let essentialCount = InventoryStore.essentialCategories.count
        return VStack(alignment: .leading, spacing: 8) {
            Text("期限と品ぞろえ")
                .font(.headline)
                .foregroundStyle(AppTheme.ink)
            readinessRow(
                title: "期限まで30日超の備蓄（在庫あり）",
                value: L10n.format("%@品目のうち %@品目", String(readiness.itemCount), String(readiness.datedReadyCount))
            )
            readinessRow(
                title: "在庫がある主なジャンル",
                value: L10n.format(
                    "%@種類のうち %@種類",
                    String(essentialCount),
                    String(readiness.coveredCategories.count)
                )
            )
            if let hint = readinessHint(readiness, attentionCount: attentionCount) {
                Text(hint)
                    .font(.footnote)
                    .foregroundStyle(AppTheme.inkSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Text("飲料水などの必要量は、この表示では確認できません。")
                .font(.footnote)
                .foregroundStyle(AppTheme.inkSecondary)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, 4)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(20)
        .cardSurface()
        .accessibilityElement(children: .combine)
    }

    private func readinessRow(title: LocalizedStringKey, value: String) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(title)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(AppTheme.ink)
            Text(value)
                .font(.subheadline)
                .foregroundStyle(AppTheme.inkSecondary)
        }
    }

    /// 足りないジャンルを先に伝え、次に期限の近い品を伝える
    private func readinessHint(_ readiness: InventoryStore.Readiness, attentionCount: Int) -> String? {
        if !readiness.missingCategories.isEmpty {
            let names = readiness.missingCategories
                .map(\.displayName)
                .joined(separator: L10n.string("、"))
            return L10n.format("%@がまだありません。", names)
        }
        if attentionCount > 0 {
            return L10n.format("期限が近いか、期限切れの品が%@件あります。", String(attentionCount))
        }
        return nil
    }

    private var allClearCard: some View {
        HStack(spacing: 14) {
            Image(systemName: "checkmark")
                .font(.system(size: 18, weight: .bold))
                .foregroundStyle(AppTheme.accentInk)
                .frame(width: 44, height: 44)
                .background(AppTheme.accentSoft, in: Circle())
            Text("期限が近い品・期限切れの品はありません（期限未設定は対象外）。")
                .font(.subheadline)
                .foregroundStyle(AppTheme.ink)
            Spacer(minLength: 0)
        }
        .padding(20)
        .cardSurface()
    }

    private var emptyState: some View {
        VStack(alignment: .leading, spacing: 12) {
            Image(systemName: "shippingbox")
                .font(.system(size: 28, weight: .semibold))
                .foregroundStyle(AppTheme.accentInk)
                .frame(width: 56, height: 56)
                .background(AppTheme.accentSoft, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
            Text("備蓄品がありません")
                .font(.headline)
                .foregroundStyle(AppTheme.ink)
            Text("右下の＋から、1件登録してみましょう")
                .font(.subheadline)
                .foregroundStyle(AppTheme.inkSecondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(20)
        .cardSurface()
    }

    /// ジャンルのタイル。「その他」以外は 0 品目でも出し、足りないジャンルに気づけるようにする
    private func categoryGrid(entries: [(category: ItemCategory, items: [Item])]) -> some View {
        let columns = [GridItem(.adaptive(minimum: 100), spacing: 10)]

        return LazyVGrid(columns: columns, spacing: 10) {
            ForEach(Array(entries.enumerated()), id: \.element.category) { index, entry in
                Button {
                    router.showStock(focusing: entry.category)
                } label: {
                    CategoryTile(category: entry.category, items: entry.items)
                }
                .buttonStyle(PressableButtonStyle())
                .riseIn(index: index + 2)
            }
        }
    }

    // MARK: - Actions

    private func useOne(_ item: Item) {
        guard item.quantity > 0 else { return }
        guard InventoryStore.change(modelContext, family: currentFamily, changing: { journal in
            journal.remember(item)
            InventoryStore.useOne(of: item)
        }) else {
            toastMessage = nil
            toastToken = UUID()
            stockSaveError = true
            return
        }
        showToast(L10n.format("「%@」を1つ減らしました", item.name))
    }

    private func showToast(_ message: String) {
        withAnimation(AppTheme.popAnimation) {
            toastMessage = message
        }
        toastToken = UUID()
    }

}

// MARK: - Components

/// いま対応が必要な備蓄のカード
private struct AttentionCard: View {
    let item: Item
    let onOpen: () -> Void
    let onUseOne: () -> Void
    let onRenew: () -> Void

    @State private var bounceTrigger = false

    var body: some View {
        let status = item.expiryStatus
        VStack(spacing: 14) {
            Button(action: onOpen) {
                HStack(alignment: .top, spacing: 12) {
                    Image(systemName: AppTheme.symbol(for: status))
                        .font(.system(size: 18, weight: .semibold))
                        .foregroundStyle(AppTheme.color(for: status))
                        .frame(width: 44, height: 44)
                        .background(AppTheme.softColor(for: status), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                        .symbolEffect(.bounce, value: bounceTrigger)

                    VStack(alignment: .leading, spacing: 3) {
                        HStack(spacing: 4) {
                            Text(item.name)
                                .font(.body.weight(.bold))
                                .foregroundStyle(AppTheme.ink)
                                .lineLimit(1)
                            Text(L10n.format("×%@", String(item.quantity)))
                                .font(.subheadline)
                                .foregroundStyle(AppTheme.inkSecondary)
                        }
                        Text(subtitle)
                            .font(.caption)
                            .foregroundStyle(AppTheme.inkSecondary)
                            .lineLimit(1)
                    }
                    Spacer(minLength: 8)
                    StatusPill(text: item.expiryDisplayText, status: status)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(PressableButtonStyle(scale: 0.98))

            HStack(spacing: 8) {
                Button("1つ使った", action: onUseOne)
                    .buttonStyle(SecondaryActionButtonStyle())
                    .disabled(item.quantity == 0)
                Button(action: onRenew) {
                    Label("入れ替えた", systemImage: "arrow.triangle.2.circlepath")
                }
                .buttonStyle(PrimaryActionButtonStyle())
            }
        }
        .padding(16)
        .cardSurface()
        .onAppear {
            if status == .expired {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.9) {
                    bounceTrigger.toggle()
                }
            }
        }
    }

    private var subtitle: String {
        let place = item.bag?.name ?? L10n.string("未分類")
        guard let date = item.expiryDate else { return place }
        return "\(place) ・ \(date.formatted(date: .abbreviated, time: .omitted))"
    }
}

/// ジャンルのタイル
private struct CategoryTile: View {
    let category: ItemCategory
    let items: [Item]

    var body: some View {
        let worst = items.map(\.expiryStatus).min()
        VStack(alignment: .leading, spacing: 10) {
            Image(systemName: category.systemImage)
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(items.isEmpty ? AppTheme.inkSecondary : AppTheme.ink)
                .frame(width: 34, height: 34)
                .background(AppTheme.softFill, in: RoundedRectangle(cornerRadius: 11, style: .continuous))
            Spacer(minLength: 0)
            Text(category.displayName)
                .font(.footnote.weight(.bold))
                .foregroundStyle(AppTheme.ink)
                .lineLimit(2)
                .multilineTextAlignment(.leading)
            HStack(spacing: 5) {
                Circle()
                    .fill(worst.map { AppTheme.color(for: $0) } ?? AppTheme.inkSecondary.opacity(0.5))
                    .frame(width: 8, height: 8)
                Text(L10n.format("%@品目", String(items.count)))
                    .font(.caption)
                    .foregroundStyle(AppTheme.inkSecondary)
            }
        }
        .frame(maxWidth: .infinity, minHeight: 112, alignment: .leading)
        .padding(14)
        .cardSurface(radius: 20)
        .accessibilityElement(children: .combine)
    }
}

// MARK: - 派生データ

/// ホームの表示に使う派生データ。品目が変わったときだけ作り直す
private struct HomeDerived {
    var items: [Item] = []
    var attention: [Item] = []
    var readiness = InventoryStore.Readiness(
        readyCount: 0,
        itemCount: 0,
        coveredCategories: [],
        missingCategories: InventoryStore.essentialCategories
    )
    var categoryEntries: [(category: ItemCategory, items: [Item])] = []

    static func make(items: [Item]) -> HomeDerived {
        let grouped = InventoryStore.groupedByCategory(items)
        let entries: [(category: ItemCategory, items: [Item])] = ItemCategory.allCases.compactMap { category in
            let categoryItems = grouped[category] ?? []
            if category == .other && categoryItems.isEmpty { return nil }
            return (category, categoryItems)
        }
        return HomeDerived(
            items: items,
            attention: InventoryStore.attentionItems(in: items),
            readiness: InventoryStore.readiness(of: items),
            categoryEntries: entries
        )
    }
}

/// 派生データのキャッシュ。非表示のタブでは作り直さず、表示に戻ったときに更新する
@MainActor
private final class HomeDerivedCache {
    private var signature: Int?
    private var value = HomeDerived()

    func derived(for items: [Item], isActive: Bool) -> HomeDerived {
        let current = HomeView.itemSignature(items)
        if isActive, signature != current {
            signature = current
            value = HomeDerived.make(items: items)
        }
        return value
    }
}

private extension HomeView {
    /// 品目の内容が変わったかを見るための軽い署名
    static func itemSignature(_ items: [Item]) -> Int {
        var hasher = Hasher()
        // 日付が変わると期限状態が変わるため、その日も署名に含める
        hasher.combine(Calendar.current.startOfDay(for: Date()))
        for item in items {
            hasher.combine(item.id)
            hasher.combine(item.updatedAt)
            hasher.combine(item.quantity)
            hasher.combine(item.expiryDate)
            hasher.combine(item.category)
            hasher.combine(item.name)
            hasher.combine(item.bag?.id)
        }
        return hasher.finalize()
    }
}
