import SwiftUI
import SwiftData

/// 「入れ替えた」: 新しく買った分の賞味期限を入れる
struct RenewExpirySheet: View {
    @Environment(\.modelContext) private var modelContext
    @Environment(\.dismiss) private var dismiss
    @Environment(PremiumAccessManager.self) private var premiumAccessManager
    @Query(sort: \Family.createdAt, order: .reverse) private var families: [Family]

    @Bindable var item: Item

    @State private var expiry = ItemExpiryDraft()
    @State private var stockSaveError = false
    @State private var quantity: Int
    @State private var showOCRCamera = false
    @State private var didReadFromPhoto = false

    init(item: Item) {
        self.item = item
        _quantity = State(initialValue: max(1, item.quantity))
    }

    private var currentFamily: Family? {
        CurrentFamilyResolver.currentFamily(from: families)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    VStack(alignment: .leading, spacing: 6) {
                        Text(item.name)
                            .font(.headline)
                            .foregroundStyle(AppTheme.ink)
                        Text("新しく用意した分の賞味期限を確認してください。日付を確定しない場合、入れ替え後は期限未設定になります。")
                            .font(.subheadline)
                            .foregroundStyle(AppTheme.inkSecondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(.vertical, 4)
                }
                .listRowBackground(AppTheme.card)

                Section {
                    HStack {
                        Text("数量")
                        Spacer()
                        QuantityStepper(quantity: quantity, minimum: 1) { quantity = $0 }
                    }
                }
                .listRowBackground(AppTheme.card)

                Section {
                    ItemExpiryEditor(draft: $expiry)
                    Button {
                        openOCRCamera()
                    } label: {
                        Label("撮影して読み取る", systemImage: "camera")
                    }
                    if didReadFromPhoto && expiry.isChoosing {
                        Label("読み取った候補を確認してください", systemImage: "camera")
                            .font(.footnote.weight(.semibold))
                            .foregroundStyle(AppTheme.accentInk)
                    }
                }
                .listRowBackground(AppTheme.card)
            }
            .appScreenBackground()
            .tint(AppTheme.accent)
            .navigationTitle("入れ替えた")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("キャンセル") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") { save() }
                        .fontWeight(.bold)
                        .disabled(expiry.isChoosing)
                }
            }
            .alert("在庫を保存できませんでした。入力を確認して再試行してください。", isPresented: $stockSaveError) {
                Button("閉じる", role: .cancel) {}
            }
            .sheet(isPresented: $showOCRCamera) {
                OCRCameraView { detectedDate in
                    if let detectedDate {
                        expiry.propose(detectedDate)
                        didReadFromPhoto = true
                    }
                }
            }
        }
        .localizedRefresh()
        .premiumPaywallSheet()
    }

    private func save() {
        guard !expiry.isChoosing else { return }
        guard InventoryStore.change(modelContext, family: currentFamily, changing: { journal in
            journal.remember(item)
            InventoryStore.renew(item, expiryDate: expiry.confirmedDate, quantity: quantity)
        }) else {
            stockSaveError = true
            return
        }
        dismiss()
    }

    private func openOCRCamera() {
        if premiumAccessManager.canUseOCR() {
            showOCRCamera = true
            return
        }
        premiumAccessManager.presentPaywall(for: .ocrQuota) {
            self.showOCRCamera = true
        }
    }
}


/// Shared by modern/refreshed registration, Legacy, and stock replacement.
struct ItemExpiryEditor: View {
    @Binding var draft: ItemExpiryDraft

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if draft.isChoosing {
                DatePicker("賞味期限", selection: $draft.candidate, displayedComponents: .date)
                    .datePickerStyle(.compact)
                HStack {
                    Button("この日付を確定") { draft.confirm() }
                        .buttonStyle(.bordered)
                    Button("日付入力を取り消す") { draft.cancelChoice() }
                        .buttonStyle(.borderless)
                }
            } else {
                if let confirmed = draft.confirmedDate {
                    Text(confirmed, format: .dateTime.year().month().day())
                } else {
                    Text("期限未設定").foregroundStyle(.secondary)
                }
                HStack {
                    Button(L10n.string(draft.confirmedDate == nil ? "日付を入力" : "日付を変更")) { draft.propose() }
                        .buttonStyle(.bordered)
                    if draft.confirmedDate != nil {
                        Button("未設定にする") { draft.clear() }
                            .buttonStyle(.borderless)
                    }
                }
            }
        }
    }
}
