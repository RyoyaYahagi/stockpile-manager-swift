import SwiftUI
import SwiftData

/// 収納場所一覧画面
struct BagListView: View {
    @Environment(\.modelContext) private var modelContext
    @Environment(Router.self) private var router
    @Environment(PremiumAccessManager.self) private var premiumAccessManager
    
    @Query private var bags: [Bag]
    @Query private var items: [Item]
    @Query(sort: \Family.createdAt, order: .reverse) private var families: [Family]
    
    @State private var showAddSheet = false
    @State private var stockSaveError = false
    @State private var deletedBagInfo: DeletedBagInfo?
    @State private var showUndoSnackbar = false
    @State private var undoWorkItem: DispatchWorkItem?

    private var currentFamily: Family? {
        CurrentFamilyResolver.currentFamily(from: families)
    }

    private var scopedBags: [Bag] {
        guard let family = currentFamily else {
            return bags.filter { $0.family == nil }
        }
        let familyBags = bags.filter { $0.family?.id == family.id }
        if !familyBags.isEmpty || family.prefersStrictCloudKitScoping {
            return familyBags
        }
        return bags.filter { $0.family == nil }
    }
    
    /// アイテム数が多い順にソート（よく使う収納場所を上に）
    private var sortedBags: [Bag] {
        scopedBags.sorted { $0.resolvedItems.count > $1.resolvedItems.count }
    }
    
    var body: some View {
        List {
            if scopedBags.isEmpty {
                ContentUnavailableView(
                    "収納場所がありません",
                    systemImage: "bag",
                    description: Text("右上の+ボタンで収納場所を追加しましょう")
                )
                .listRowBackground(Color.clear)
            } else {
                ForEach(sortedBags) { bag in
                    BagRow(bag: bag)
                        .listRowBackground(AppTheme.card)
                        .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                            Button(role: .destructive) {
                                deleteBag(bag)
                            } label: {
                                Label("削除", systemImage: "trash")
                            }
                        }
                }
            }
        }
        .appScreenBackground()
        .tint(AppTheme.accent)
        .navigationTitle("収納場所")
        .localizedRefresh()
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button {
                    presentAddBagFlow()
                } label: {
                    Image(systemName: "plus")
                }
            }
        }
        .alert("変更を保存できませんでした。もう一度お試しください。", isPresented: $stockSaveError) {
            Button("閉じる", role: .cancel) {}
        }
        .sheet(isPresented: $showAddSheet) {
            BagFormSheet()
        }
        .overlay(alignment: .bottom) {
            if showUndoSnackbar, let info = deletedBagInfo {
                BagUndoSnackbar(
                    message: L10n.format("「%@」を削除しました", info.name),
                    onUndo: {
                        undoDelete(info)
                    },
                    onDismiss: {
                        dismissUndoSnackbar()
                    }
                )
                .padding(.horizontal)
                .padding(.bottom, 20)
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
    }
    
    private func deleteBag(_ bag: Bag) {
        guard let info = InventoryStore.deleteBag(bag, in: modelContext, family: currentFamily) else {
            stockSaveError = true
            return
        }
        deletedBagInfo = info
        showUndoSnackbarWithTimeout()
    }

    private func showUndoSnackbarWithTimeout() {
        undoWorkItem?.cancel()
        
        withAnimation {
            showUndoSnackbar = true
        }
        
        let workItem = DispatchWorkItem { [self] in
            dismissUndoSnackbar()
        }
        undoWorkItem = workItem
        DispatchQueue.main.asyncAfter(deadline: .now() + 5, execute: workItem)
    }
    
    private func undoDelete(_ info: DeletedBagInfo) {
        guard InventoryStore.undoBagDeletion(info, in: modelContext) else {
            undoWorkItem?.cancel()
            stockSaveError = true
            return
        }
        dismissUndoSnackbar()
    }

    private func dismissUndoSnackbar() {
        undoWorkItem?.cancel()
        undoWorkItem = nil
        withAnimation {
            showUndoSnackbar = false
        }
        deletedBagInfo = nil
    }

    private func presentAddBagFlow() {
        if premiumAccessManager.canAddBag(currentCount: scopedBags.count) {
            showAddSheet = true
            return
        }

        premiumAccessManager.presentPaywall(for: .bagLimit) {
            self.showAddSheet = true
        }
    }
}

struct BagRow: View {
    let bag: Bag
    
    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: "bag")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(AppTheme.accentInk)
                .frame(width: 36, height: 36)
                .background(AppTheme.accentSoft, in: RoundedRectangle(cornerRadius: 11, style: .continuous))
            
            VStack(alignment: .leading, spacing: 2) {
                Text(bag.name)
                    .font(.body)
                    .foregroundStyle(AppTheme.ink)
                    .lineLimit(2)
                    .minimumScaleFactor(0.85)
                
                Text(L10n.format("%@個のアイテム", String(bag.resolvedItems.count)))
                    .font(.caption)
                    .foregroundStyle(AppTheme.inkSecondary)
            }
            Spacer(minLength: 0)
        }
        .frame(minHeight: 44)
        .padding(.vertical, 4)
    }
}

/// 収納場所追加シート
struct BagFormSheet: View {
    @Environment(\.modelContext) private var modelContext
    @Environment(\.dismiss) private var dismiss
    @Environment(PremiumAccessManager.self) private var premiumAccessManager
    @Query private var bags: [Bag]
    @Query(sort: \Family.createdAt, order: .reverse) private var families: [Family]
    
    @State private var name = ""
    @State private var isSaving = false
    @State private var stockSaveError = false
    
    private var isValid: Bool {
        !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var currentFamily: Family? {
        CurrentFamilyResolver.currentFamily(from: families)
    }

    private var scopedBags: [Bag] {
        guard let family = currentFamily else {
            return bags.filter { $0.family == nil }
        }
        let familyBags = bags.filter { $0.family?.id == family.id }
        if !familyBags.isEmpty || family.prefersStrictCloudKitScoping {
            return familyBags
        }
        return bags.filter { $0.family == nil }
    }
    
    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("収納場所名", text: $name)
                        .foregroundStyle(AppTheme.ink)
                        .frame(minHeight: 44)
                        .listRowBackground(AppTheme.card)
                } header: {
                    Text("収納場所名")
                } footer: {
                    Text("例: 玄関用、車載用、寝室")
                }
            }
            .appScreenBackground()
            .tint(AppTheme.accent)
            .navigationTitle("収納場所を追加")
            .navigationBarTitleDisplayMode(.inline)
            .localizedRefresh()
            .alert("変更を保存できませんでした。もう一度お試しください。", isPresented: $stockSaveError) {
                Button("閉じる", role: .cancel) {}
            }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("キャンセル") {
                        dismiss()
                    }
                }
                
                ToolbarItem(placement: .confirmationAction) {
                    Button {
                        addBag()
                    } label: {
                        if isSaving {
                            ProgressView()
                        } else {
                            Text("追加")
                        }
                    }
                    .disabled(!isValid || isSaving)
                }
            }
        }
        .premiumPaywallSheet()
        .presentationDetents([.medium])
    }

    private func addBag() {
        guard !isSaving else { return }

        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedName.isEmpty else { return }

        guard premiumAccessManager.canAddBag(currentCount: scopedBags.count) else {
            premiumAccessManager.presentPaywall(for: .bagLimit) {
                self.addBag()
            }
            return
        }

        isSaving = true

        let family = currentFamily
        guard InventoryStore.change(modelContext, family: family, needsNotificationReschedule: false, changing: { journal in
            let bag = Bag(name: trimmedName)
            let targetFamily = try InventoryStore.familyForAddingBag(in: modelContext, selectedFamily: family)
            journal.rememberLinks(targetFamily)
            bag.family = targetFamily
            modelContext.insert(bag)
        }) else {
            isSaving = false
            stockSaveError = true
            return
        }

        dismiss()
    }
}

// MARK: - Undo Snackbar

struct BagUndoSnackbar: View {
    let message: String
    let onUndo: () -> Void
    let onDismiss: () -> Void
    
    var body: some View {
        HStack(spacing: 12) {
            Text(message)
                .font(.subheadline)
                .foregroundStyle(AppTheme.ink)
                .lineLimit(2)
                .minimumScaleFactor(0.85)
            
            Spacer(minLength: 8)
            
            Button("元に戻す") {
                onUndo()
            }
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(AppTheme.accentInk)
            
            Button {
                onDismiss()
            } label: {
                Image(systemName: "xmark")
                    .font(.caption.weight(.bold))
                    .foregroundStyle(AppTheme.inkSecondary)
                    .frame(minWidth: 44, minHeight: 44)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .glassSurface(in: RoundedRectangle(cornerRadius: 20, style: .continuous))
    }
}

#Preview {
    NavigationStack {
        BagListView()
    }
    .environment(Router())
    .environment(PremiumAccessManager.shared)
    .modelContainer(for: [Family.self, Bag.self, Item.self], inMemory: true)
}
