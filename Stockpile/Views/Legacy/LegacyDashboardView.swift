// Original layout from 7d8b85c; uses the current models and services.
import SwiftUI
import SwiftData

struct LegacyDashboardView: View {
    @Environment(\.modelContext) private var modelContext
    @Environment(Router.self) private var router
    
    @Query(sort: \Item.expiryDate) private var items: [Item]
    @Query private var bags: [Bag]
    @Query(sort: \Family.createdAt, order: .reverse) private var families: [Family]
    
    @State private var selectedBagId: UUID?
    @State private var selectedItems: Set<UUID> = []
    @State private var isSelectionMode = false
    @State private var searchText = ""
    @State private var showStorageLocationPicker = false
    @State private var showDeleteConfirmation = false
    @State private var showMoveSheet = false
    @State private var showCopySheet = false
    @State private var stockSaveError = false
    @State private var selectedExpiryFilter: ExpiryFilter = .all
    @State private var autoSyncedFamilyID: UUID?
    
    enum ExpiryFilter {
        case all
        case expired
        case imminent
    }
    
    private struct DashboardData {
        let filteredItems: [Item]
        let expiredCount: Int
        let imminentCount: Int
    }

    private var currentFamily: Family? {
        CurrentFamilyResolver.currentFamily(from: families)
    }

    private var scopedItems: [Item] {
        guard let family = currentFamily else {
            return deduplicatedItems(items.filter { $0.family == nil })
        }
        let familyItems = deduplicatedItems(items.filter { $0.family?.id == family.id })
        if !familyItems.isEmpty || family.prefersStrictCloudKitScoping {
            return familyItems
        }
        return deduplicatedItems(items.filter { $0.family == nil })
    }

    private var scopedBags: [Bag] {
        guard let family = currentFamily else {
            return deduplicatedBags(bags.filter { $0.family == nil })
        }
        let familyBags = deduplicatedBags(bags.filter { $0.family?.id == family.id })
        if !familyBags.isEmpty || family.prefersStrictCloudKitScoping {
            return familyBags
        }
        return deduplicatedBags(bags.filter { $0.family == nil })
    }

    private func deduplicatedItems(_ source: [Item]) -> [Item] {
        var seen = Set<UUID>()
        return source.filter { seen.insert($0.id).inserted }
    }

    private func deduplicatedBags(_ source: [Bag]) -> [Bag] {
        var seen = Set<UUID>()
        return source.filter { seen.insert($0.id).inserted }
    }
    
    private var dashboardData: DashboardData {
        let normalizedSearchText = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        let queryForms = SearchNormalizer.normalizedForms(for: normalizedSearchText)
        let hasSearchText = !queryForms.isEmpty
        
        var filtered: [Item] = []
        var expiredCount = 0
        var imminentCount = 0
        
        for item in scopedItems {
            let status = item.expiryStatus
            
            if status == .expired {
                expiredCount += 1
            }
            if status == .imminent {
                imminentCount += 1
            }
            
            if let bagId = selectedBagId, item.bag?.id != bagId {
                continue
            }
            
            if hasSearchText, !SearchNormalizer.matches(item.name, queryForms: queryForms) {
                continue
            }
            
            switch selectedExpiryFilter {
            case .expired:
                guard status == .expired else { continue }
            case .imminent:
                guard status == .expired || status == .imminent else { continue }
            case .all:
                break
            }
            
            filtered.append(item)
        }
        
        filtered.sort { item1, item2 in
            switch (item1.expiryDate, item2.expiryDate) {
            case (nil, nil): return false
            case (nil, _): return false
            case (_, nil): return true
            case let (date1?, date2?): return date1 < date2
            }
        }
        
        return DashboardData(
            filteredItems: filtered,
            expiredCount: expiredCount,
            imminentCount: imminentCount
        )
    }
    
    private var selectedBagName: String {
        guard let bagId = selectedBagId,
              let bag = scopedBags.first(where: { $0.id == bagId }) else {
            return L10n.string("すべて")
        }
        return bag.name
    }

    private var bulkDeleteConfirmationTitle: String {
        L10n.format("%@件のアイテムを削除しますか？", String(selectedItems.count))
    }

    private func filteredItemsSectionTitle(count: Int) -> String {
        L10n.format("備蓄品（%@）", String(count))
    }
    
    var body: some View {
        let data = dashboardData
        
        List(selection: isSelectionMode ? $selectedItems : nil) {
            // サマリーセクション
            if !scopedItems.isEmpty {
                Section {
                    HStack(spacing: 16) {
                        Button {
                            withAnimation {
                                selectedExpiryFilter = selectedExpiryFilter == .expired ? .all : .expired
                            }
                        } label: {
                            LegacySummaryCard(
                                title: "期限切れ",
                                count: data.expiredCount,
                                color: .red,
                                isSelected: selectedExpiryFilter == .expired
                            )
                        }
                        .buttonStyle(.plain)
                        
                        Button {
                            withAnimation {
                                selectedExpiryFilter = selectedExpiryFilter == .imminent ? .all : .imminent
                            }
                        } label: {
                            LegacySummaryCard(
                                title: "期限間近",
                                count: data.imminentCount,
                                color: .orange,
                                isSelected: selectedExpiryFilter == .imminent
                            )
                        }
                        .buttonStyle(.plain)
                        
                        Button {
                            withAnimation {
                                selectedExpiryFilter = .all
                            }
                        } label: {
                            LegacySummaryCard(
                                title: "合計",
                                count: scopedItems.count,
                                color: .blue,
                                isSelected: selectedExpiryFilter == .all
                            )
                        }
                        .buttonStyle(.plain)
                    }
                    .listRowInsets(EdgeInsets())
                    .listRowBackground(Color.clear)
                }
            }
            
            // 収納場所フィルタ
            if !scopedBags.isEmpty && !isSelectionMode {
                Section {
                    Button {
                        showStorageLocationPicker = true
                    } label: {
                        HStack {
                            Label("収納場所", systemImage: "folder")
                                .foregroundStyle(.primary)
                            Spacer()
                            Text(selectedBagName)
                                .foregroundStyle(.secondary)
                            Image(systemName: "chevron.right")
                                .font(.caption)
                                .foregroundStyle(.tertiary)
                        }
                    }
                    .buttonStyle(.plain)
                }
            }
            
            // アイテム一覧
            Section {
                if data.filteredItems.isEmpty {
                    ContentUnavailableView(
                        "備蓄品がありません",
                        systemImage: "tray",
                        description: Text("まずは右下の+から、1件登録してみましょう")
                    )
                } else {
                    ForEach(data.filteredItems) { item in
                        LegacyItemRow(item: item)
                            .contentShape(Rectangle())
                            .onTapGesture {
                                if isSelectionMode {
                                    // 選択モード時は選択/解除
                                    if selectedItems.contains(item.id) {
                                        selectedItems.remove(item.id)
                                        // 全て解除されたら選択モードを終了
                                        if selectedItems.isEmpty {
                                            withAnimation {
                                                isSelectionMode = false
                                            }
                                        }
                                    } else {
                                        selectedItems.insert(item.id)
                                    }
                                } else {
                                    router.push(.itemDetail(item))
                                }
                            }
                            .onLongPressGesture {
                                // 長押しで選択モードに入る
                                withAnimation {
                                    isSelectionMode = true
                                    selectedItems.insert(item.id)
                                }
                                // 触覚フィードバック
                                let generator = UIImpactFeedbackGenerator(style: .medium)
                                generator.impactOccurred()
                            }
                            .listRowBackground(
                                isSelectionMode && selectedItems.contains(item.id)
                                    ? Color.blue.opacity(0.15)
                                    : nil
                            )
                            .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                                Button(role: .destructive) {
                                    deleteItem(item)
                                } label: {
                                    Label("削除", systemImage: "trash")
                                }
                            }
                            .swipeActions(edge: .leading) {
                                Button {
                                    router.present(.editItem(item))
                                } label: {
                                    Label("編集", systemImage: "pencil")
                                }
                                .tint(.blue)
                            }
                    }
                }
            } header: {
                if !data.filteredItems.isEmpty {
                    Text(filteredItemsSectionTitle(count: data.filteredItems.count))
                }
            }
        }
        .listStyle(.insetGrouped)
        .contentShape(Rectangle())
        .onTapGesture {
            exitSelectionModeIfNeeded()
        }
        .navigationTitle("備蓄品管理")
        .navigationBarTitleDisplayMode(.inline)
        .localizedRefresh()
        .searchable(text: $searchText, prompt: "品名で検索")
        .toolbar {
            ToolbarItem(placement: .principal) {
                HStack(spacing: 8) {
                    Image("AppIcon")
                        .resizable()
                        .scaledToFit()
                        .frame(width: 28, height: 28)
                        .clipShape(RoundedRectangle(cornerRadius: 6))
                    Text("備蓄品管理")
                        .font(.headline)
                }
            }
            
            ToolbarItem(placement: .topBarLeading) {
                Button {
                    router.push(.settings)
                } label: {
                    Image(systemName: "gearshape")
                }
            }
            
            ToolbarItem(placement: .topBarTrailing) {
                if !scopedItems.isEmpty {
                    Button(isSelectionMode ? LocalizedStringKey("完了") : LocalizedStringKey("選択")) {
                        withAnimation {
                            isSelectionMode.toggle()
                            if !isSelectionMode {
                                selectedItems.removeAll()
                            }
                        }
                    }
                }
            }
            
            ToolbarItem(placement: .bottomBar) {
                if isSelectionMode && !selectedItems.isEmpty {
                    HStack {
                        Button {
                            showMoveSheet = true
                        } label: {
                            Label("移動", systemImage: "folder")
                        }
                        
                        Spacer()
                        
                        Button {
                            showCopySheet = true
                        } label: {
                            Label("コピー", systemImage: "doc.on.doc")
                        }
                        
                        Spacer()
                        
                        Button(role: .destructive) {
                            showDeleteConfirmation = true
                        } label: {
                            Label("削除", systemImage: "trash")
                        }
                    }
                }
            }
        }
        .task(id: currentFamily?.id) {
            await autoSyncFromCloudKitIfNeeded()
        }
        .overlay(alignment: .bottomTrailing) {
            if !isSelectionMode {
                Button {
                    router.present(.addItem(bagId: selectedBagId))
                } label: {
                    Image(systemName: "plus")
                        .font(.title2.weight(.semibold))
                        .foregroundStyle(.white)
                        .frame(width: 56, height: 56)
                        .background(.blue, in: Circle())
                        .shadow(color: .black.opacity(0.15), radius: 8, x: 0, y: 4)
                }
                .padding()
            }
        }
        .sheet(isPresented: $showStorageLocationPicker) {
            StorageLocationPicker(
                bags: scopedBags,
                selectedBagId: $selectedBagId
            )
        }
        .sheet(isPresented: $showMoveSheet) {
            LegacyBulkMoveSheet(
                bags: scopedBags,
                selectedItems: selectedItems,
                items: scopedItems,
                onMove: { bagId in
                    moveSelectedItems(to: bagId)
                }
            )
        }
        .sheet(isPresented: $showCopySheet) {
            LegacyBulkCopySheet(
                bags: scopedBags,
                selectedItems: selectedItems,
                items: scopedItems,
                onCopy: { bagId in
                    copySelectedItems(to: bagId)
                }
            )
        }
        .alert(
            bulkDeleteConfirmationTitle,
            isPresented: $showDeleteConfirmation
        ) {
            Button("削除", role: .destructive) {
                deleteSelectedItems()
            }
            Button("キャンセル", role: .cancel) {}
        }
        .alert("在庫を保存できませんでした。入力を確認して再試行してください。", isPresented: $stockSaveError) {
            Button("閉じる", role: .cancel) {}
        }
    }
    
    private func deleteItem(_ item: Item) {
        guard let snapshots = InventoryStore.deleteItems([item], in: modelContext, family: currentFamily) else {
            stockSaveError = true
            return
        }
        NotificationCenter.default.post(name: .didDeleteItems, object: snapshots)
    }

    private func exitSelectionModeIfNeeded() {
        if isSelectionMode {
            withAnimation {
                isSelectionMode = false
                selectedItems.removeAll()
            }
        }
    }
    
    private func deleteSelectedItems() {
        let selected = scopedItems.filter { selectedItems.contains($0.id) }
        guard let snapshots = InventoryStore.deleteItems(selected, in: modelContext, family: currentFamily) else {
            stockSaveError = true
            return
        }
        selectedItems.removeAll()
        isSelectionMode = false
        NotificationCenter.default.post(name: .didDeleteItems, object: snapshots)
    }

    private func moveSelectedItems(to bagId: UUID?) -> Bool {
        let targetBag = scopedBags.first { $0.id == bagId }
        guard bagId == nil || targetBag != nil else { return false }
        guard InventoryStore.change(modelContext, family: currentFamily, needsNotificationReschedule: false, changing: { journal in
            journal.rememberLinks(targetBag)
            for item in scopedItems where selectedItems.contains(item.id) {
                journal.remember(item)
                journal.rememberLinks(item.bag)
                item.bag = targetBag
                item.markUpdated()
            }
        }) else { return false }
        selectedItems.removeAll()
        isSelectionMode = false
        return true
    }

    private func copySelectedItems(to bagId: UUID?) -> Bool {
        let targetBag = scopedBags.first { $0.id == bagId }
        guard bagId == nil || targetBag != nil else { return false }
        guard InventoryStore.change(modelContext, family: currentFamily, changing: { journal in
            journal.rememberLinks(targetBag)
            for item in scopedItems where selectedItems.contains(item.id) {
                journal.rememberLinks(item.family)
                let newItem = Item(
                    name: item.name,
                    janCode: item.janCode,
                    quantity: item.quantity,
                    expiryDate: item.expiryDate,
                    locationNote: item.locationNote,
                    category: item.category,
                    customCategoryId: item.customCategoryId
                )
                newItem.bag = targetBag
                newItem.family = item.family
                modelContext.insert(newItem)
            }
        }) else { return false }
        selectedItems.removeAll()
        isSelectionMode = false
        return true
    }

    private func autoSyncFromCloudKitIfNeeded() async {
        guard !ScreenshotMode.isActive else { return }
        guard let family = currentFamily else { return }
        guard autoSyncedFamilyID != family.id else { return }
        autoSyncedFamilyID = family.id

        do {
            let sharingService = CloudKitFamilySharingService(modelContext: modelContext)
            try await sharingService.syncFamilyStateFromCloudKit(for: family)
        } catch {
            // 自動同期の失敗はUI操作を妨げない
        }
    }

}

// MARK: - Supporting Views

struct LegacySummaryCard: View {
    let title: LocalizedStringKey
    let count: Int
    let color: Color
    var isSelected: Bool = false
    
    var body: some View {
        VStack(spacing: 4) {
            Text("\(count)")
                .font(.title.bold())
                .foregroundStyle(color)
            Text(title)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 12)
        .background(color.opacity(isSelected ? 0.2 : 0.1), in: RoundedRectangle(cornerRadius: 12))
        .overlay(
            RoundedRectangle(cornerRadius: 12)
                .stroke(isSelected ? color : Color.clear, lineWidth: 2)
        )
    }
}

struct LegacyFilterChip: View {
    let title: LocalizedStringKey
    let isSelected: Bool
    let action: () -> Void
    
    var body: some View {
        Button(action: action) {
            Text(title)
                .font(.subheadline)
                .padding(.horizontal, 16)
                .padding(.vertical, 8)
                .background(isSelected ? Color.blue : Color(.systemGray5), in: Capsule())
                .foregroundStyle(isSelected ? .white : .primary)
        }
        .buttonStyle(.plain)
    }
}

// MARK: - Bulk Action Sheets

struct LegacyBulkMoveSheet: View {
    @Environment(\.dismiss) private var dismiss
    @State private var stockSaveError = false
    let bags: [Bag]
    let selectedItems: Set<UUID>
    let items: [Item]
    let onMove: (UUID?) -> Bool

    private var titleText: String {
        L10n.format("%@件を移動", String(selectedItems.count))
    }
    
    var body: some View {
        NavigationStack {
            List {
                Section {
                    Button {
                        if onMove(nil) { dismiss() } else { stockSaveError = true }
                    } label: {
                        Label("未分類に移動", systemImage: "tray")
                    }
                }
                
                Section("収納場所を選択") {
                    ForEach(bags) { bag in
                        Button {
                            if onMove(bag.id) { dismiss() } else { stockSaveError = true }
                        } label: {
                            Label(bag.name, systemImage: "folder")
                        }
                    }
                }
            }
            .navigationTitle(titleText)
            .navigationBarTitleDisplayMode(.inline)
            .localizedRefresh()
            .alert("在庫を保存できませんでした。入力を確認して再試行してください。", isPresented: $stockSaveError) {
                Button("閉じる", role: .cancel) {}
            }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("キャンセル") {
                        dismiss()
                    }
                }
            }
        }
        .presentationDetents([.medium])
    }
}

struct LegacyBulkCopySheet: View {
    @Environment(\.dismiss) private var dismiss
    @State private var stockSaveError = false
    let bags: [Bag]
    let selectedItems: Set<UUID>
    let items: [Item]
    let onCopy: (UUID?) -> Bool

    private var titleText: String {
        L10n.format("%@件をコピー", String(selectedItems.count))
    }
    
    var body: some View {
        NavigationStack {
            List {
                Section {
                    Button {
                        if onCopy(nil) { dismiss() } else { stockSaveError = true }
                    } label: {
                        Label("未分類にコピー", systemImage: "tray")
                    }
                }
                
                Section("収納場所を選択") {
                    ForEach(bags) { bag in
                        Button {
                            if onCopy(bag.id) { dismiss() } else { stockSaveError = true }
                        } label: {
                            Label(bag.name, systemImage: "folder")
                        }
                    }
                }
            }
            .navigationTitle(titleText)
            .navigationBarTitleDisplayMode(.inline)
            .localizedRefresh()
            .alert("在庫を保存できませんでした。入力を確認して再試行してください。", isPresented: $stockSaveError) {
                Button("閉じる", role: .cancel) {}
            }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("キャンセル") {
                        dismiss()
                    }
                }
            }
        }
        .presentationDetents([.medium])
    }
}

// MARK: - Undo Snackbar

struct LegacyUndoSnackbar: View {
    let message: String
    let onUndo: () -> Void
    let onDismiss: () -> Void
    
    var body: some View {
        HStack(spacing: 12) {
            Text(message)
                .font(.subheadline)
                .foregroundStyle(.white)
            
            Spacer()
            
            Button("元に戻す") {
                onUndo()
            }
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(.yellow)
            
            Button {
                onDismiss()
            } label: {
                Image(systemName: "xmark")
                    .font(.caption.weight(.bold))
                    .foregroundStyle(.white.opacity(0.7))
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .background(.black.opacity(0.85), in: RoundedRectangle(cornerRadius: 12))
    }
}

#Preview {
    NavigationStack {
        LegacyDashboardView()
    }
    .environment(Router())
    .modelContainer(for: [Family.self, User.self, Bag.self, Item.self], inMemory: true)
}
