import SwiftUI
import SwiftData

private struct ReadinessSourceFooter: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Link("首相官邸「災害への備え」", destination: ReadinessWaterResult.guidanceURL)
            Text("飲料水は1人1日3Lが目安です。3日分から1週間分が案内されています。生活用水は別に確認してください。")
            Text("結果は選んだ人数・日数と登録内容の範囲だけの概算です。")
        }
        .font(.footnote)
        .foregroundStyle(.secondary)
    }
}

struct ReadinessIntroView: View {
    @Environment(\.readinessStore) private var readiness
    @Query(sort: \Family.createdAt, order: .reverse) private var families: [Family]
    @Query private var items: [Item]

    var body: some View {
        let family = CurrentFamilyResolver.currentFamily(from: families)
        let scope = ReadinessScope(familyID: family?.id)
        let visible = InventoryStore.scopedItems(items, family: family)
        let plan = readiness?.ledger?.plan(in: scope)
        List {
            Section {
                Text("登録した在庫を、設定した世帯人数と日数から計算した目安と比べます。登録していないものや確認できない量は「不明」と表示します。")
            }
            Section("点検の前提") {
                NavigationLink {
                    ReadinessPlanEditor(scope: scope, initial: plan ?? .init())
                } label: {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("世帯と日数")
                        Text(plan.map { "\($0.people)人・\($0.days)日分" } ?? "未設定")
                            .font(.subheadline).foregroundStyle(.secondary)
                    }
                }
                .accessibilityIdentifier("readiness.plan")
                Label("表示中の在庫 \(visible.count)品目", systemImage: "shippingbox")
                if visible.contains(where: { $0.family?.id != scope.familyID }) {
                    Text("所属がまだ設定されていない在庫は一覧で確認できますが、この世帯の計算には含めません。")
                        .foregroundStyle(.secondary)
                }
            }
            Section {
                Text("内容量の候補や確認項目は端末内で表示します。判定には、利用者が確定した量だけを使います。点検のために品名や家族情報を送信することはありません。")
                    .font(.subheadline)
            } header: {
                Text("候補と確定値")
            }
            if readiness?.ledger == nil {
                Section {
                    Label("点検データを読み込めません。在庫は変更していません。", systemImage: "exclamationmark.circle")
                }
            }
            Section {
                NavigationLink {
                    ReadinessResultView()
                } label: {
                    Label(plan == nil ? "人数を設定せずに点検する" : "点検する", systemImage: "checklist")
                }
                .accessibilityIdentifier("readiness.result")
            } footer: {
                ReadinessSourceFooter()
            }
        }
        .navigationTitle("備えの点検")
        .navigationBarTitleDisplayMode(.inline)
        .scrollContentBackground(.hidden)
        .background(RefreshPalette.canvas.ignoresSafeArea())
    }
}

struct ReadinessPlanEditor: View {
    @Environment(\.readinessStore) private var readiness
    @Environment(\.dismiss) private var dismiss
    @Query(sort: \Family.createdAt, order: .reverse) private var families: [Family]
    let scope: ReadinessScope
    @State private var draft: ReadinessPlan
    @State private var saveFailed = false

    init(scope: ReadinessScope, initial: ReadinessPlan) {
        self.scope = scope
        _draft = State(initialValue: initial)
    }

    var body: some View {
        let current = ReadinessScope(familyID: CurrentFamilyResolver.currentFamily(from: families)?.id)
        Form {
            Section {
                Stepper("大人：\(draft.adults)人", value: $draft.adults, in: 0...99)
                Stepper("子ども：\(draft.children)人", value: $draft.children, in: 0...99)
                Stepper("乳幼児：\(draft.infants)人", value: $draft.infants, in: 0...99)
                Stepper("高齢者：\(draft.olderAdults)人", value: $draft.olderAdults, in: 0...99)
                Stepper("ペット：\(draft.pets)匹", value: $draft.pets, in: 0...99)
                Text("合計 \(draft.people)人")
                    .font(.headline)
            } header: {
                Text("世帯")
            } footer: {
                Text("家族共有のメンバー数とは別です。ペットと個別の事情は別に確認してください。")
            }
            Section {
                Stepper("目標 \(draft.days)日分", value: $draft.days, in: 1...30)
                HStack {
                    Button("3日分") { draft.days = 3 }
                    Spacer()
                    Button("7日分") { draft.days = 7 }
                }
                .buttonStyle(.borderless)
            } header: {
                Text("目標日数")
            } footer: {
                ReadinessSourceFooter()
            }
            Section {
                Button("世帯と日数を保存") {
                    let latest = ReadinessScope(familyID: CurrentFamilyResolver.currentFamily(from: families)?.id)
                    guard latest == scope,
                          readiness?.edit({ $0.setPlan(draft, in: scope) }) == true else {
                        saveFailed = true
                        return
                    }
                    dismiss()
                }
                .disabled(!draft.valid || current != scope || readiness?.ledger == nil)
                .accessibilityIdentifier("readiness.plan.save")
            } footer: {
                if !draft.valid {
                    Text("人数の合計を1〜99人に設定してください。")
                }
                if current != scope {
                    Text("対象の世帯が変わりました。戻ってから設定し直してください。")
                }
            }
        }
        .navigationTitle("世帯と日数")
        .navigationBarTitleDisplayMode(.inline)
        .alert("点検の前提を保存できませんでした。", isPresented: $saveFailed) {
            Button("閉じる", role: .cancel) {}
        }
    }
}

struct ReadinessResultView: View {
    @Environment(\.readinessStore) private var readiness
    @Query(sort: \Family.createdAt, order: .reverse) private var families: [Family]
    @Query private var items: [Item]
    @State private var showSaveError = false
    @State private var checkedAt = Date.now
    @State private var recordedScope: ReadinessScope?

    var body: some View {
        let family = CurrentFamilyResolver.currentFamily(from: families)
        let scope = ReadinessScope(familyID: family?.id)
        let visible = InventoryStore.scopedItems(items, family: family)
        // Recompute from the current scoped inventory. The recorded visit is only provenance,
        // not a cached result used for future comparisons.
        let result = readiness?.ledger?.waterResult(in: scope, inputs: visible.map(\.readinessWaterInput), on: checkedAt)
        let rows = ReadinessChecklist.allCases.filter { $0 != .pets || result?.plan?.pets != 0 }

        List {
            Section {
                if let result {
                    Text(result.on, format: .dateTime.year().month().day().hour().minute())
                        .font(.subheadline).foregroundStyle(.secondary)
                    if let plan = result.plan {
                        Text("\(plan.people)人・\(plan.days)日分の目安")
                            .font(.headline)
                    } else {
                        NavigationLink {
                            ReadinessPlanEditor(scope: scope, initial: .init())
                        } label: { Text("世帯と日数が未設定です") }
                    }
                } else {
                    Label("点検データを読み込めないため不明です。", systemImage: "exclamationmark.circle")
                }
                Text("登録内容の範囲だけの概算です。未登録分は判定に含めません。")
                    .foregroundStyle(.secondary)
            }
            Section {
                NavigationLink {
                    ReadinessWaterDetailView()
                } label: {
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Label("飲料水", systemImage: "drop")
                            Spacer()
                            Text(result?.status.headline ?? "不明").font(.subheadline.weight(.semibold))
                        }
                        if let result {
                            ReadinessVolumeText(result: result)
                        }
                    }
                }
                .accessibilityIdentifier("readiness.water")
            } header: {
                Text("量を比べる")
            } footer: {
                Text("主食や用品は数量の目安を判定しません。")
            }
            Section {
                ForEach(rows) { row in
                    let answer = readiness?.ledger?.answer(row, in: scope) ?? .unknown
                    Menu {
                        ForEach(ReadinessChecklistAnswer.allCases) { value in
                            Button(value.label) {
                                guard readiness?.edit({
                                    $0.answer(row, with: value, in: scope, on: .now)
                                    return true
                                }) == true else { showSaveError = true; return }
                            }
                        }
                    } label: {
                        HStack {
                            Text(row.title).foregroundStyle(.primary)
                            Spacer(minLength: 12)
                            Text(answer.label).font(.subheadline)
                        }
                        .frame(minHeight: 38)
                    }
                    .disabled(readiness?.ledger == nil)
                    .accessibilityLabel(Text(row.title))
                    .accessibilityValue(Text(answer.label))
                }
            } header: {
                Text("品ぞろえを確認")
            } footer: {
                VStack(alignment: .leading, spacing: 6) {
                    Text("未回答は「不明」です。「持っていない」と答えた品だけ「買うもの」に追加します。")
                    if let plan = result?.plan, plan.infants > 0 {
                        Text("確認候補：乳幼児が使うミルクやおむつ。")
                    }
                    if let plan = result?.plan, plan.olderAdults > 0 {
                        Text("確認候補：普段使う介護用品や予備品。")
                    }
                    if let plan = result?.plan, plan.pets > 0 {
                        Text("確認候補：ペット用の水やフード。")
                    }
                }
            }
            Section {
                NavigationLink("買うものを見る") { ReadinessShoppingView() }
            } footer: {
                ReadinessSourceFooter()
            }
        }
        .navigationTitle("点検結果")
        .navigationBarTitleDisplayMode(.inline)
        .scrollContentBackground(.hidden)
        .background(RefreshPalette.canvas.ignoresSafeArea())
        .onAppear { recordVisit(to: scope) }
        .onChange(of: scope) { _, newScope in recordVisit(to: newScope) }
        .alert("点検の回答を保存できませんでした。", isPresented: $showSaveError) {
            Button("閉じる", role: .cancel) {}
        }
    }

    private func recordVisit(to scope: ReadinessScope) {
        checkedAt = .now
        guard recordedScope != scope else { return }
        let timestamp = checkedAt
        if readiness?.edit({
            $0.recordReview(in: scope, on: timestamp)
            return true
        }) == true {
            recordedScope = scope
        }
    }
}

private struct ReadinessVolumeText: View {
    let result: ReadinessWaterResult

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            if let confirmed = result.confirmedML {
                Text("確認済み：\(ReadinessDisplay.liters(confirmed))")
            } else {
                Text("確認済みの量：不明")
            }
            if let guide = result.guideML {
                Text("設定した目安：\(ReadinessDisplay.liters(guide))")
                if let confirmed = result.confirmedML, guide > 0 {
                    ProgressView(value: Double(min(confirmed, guide)), total: Double(guide))
                        .accessibilityHidden(true)
                }
            }
            if let gap = result.gapML {
                Text("目安との差：\(ReadinessDisplay.liters(gap))")
            }
            if result.unknownCount > 0 {
                Text("内容量や期限などが未確認：\(result.unknownCount)件")
            }
            if result.expiredCount > 0 {
                Text("期限切れで算入していない品：\(result.expiredCount)件")
            }
        }
        .font(.subheadline).foregroundStyle(.secondary)
    }
}

enum ReadinessDisplay {
    static func liters(_ milliliters: Int) -> String {
        (Double(milliliters) / 1_000).formatted(.number.precision(.fractionLength(0...3))) + " L"
    }
}

private struct ReadinessWaterDetailView: View {
    @Environment(Router.self) private var router
    @Environment(\.readinessStore) private var readiness
    @Query(sort: \Family.createdAt, order: .reverse) private var families: [Family]
    @Query private var items: [Item]
    @State private var edited: Item?
    @State private var confirmation = false
    @State private var added = false
    @State private var saveFailed = false

    var body: some View {
        let family = CurrentFamilyResolver.currentFamily(from: families)
        let scope = ReadinessScope(familyID: family?.id)
        let visible = InventoryStore.scopedItems(items, family: family)
        let inputs = visible.map(\.readinessWaterInput)
        let result = readiness?.ledger?.waterResult(in: scope, inputs: inputs, on: .now)
        let candidates = visible.filter {
            $0.family?.id == scope.familyID
                && ($0.resolvedCategory == .waterDrink || readiness?.ledger?.measure(for: $0.readinessIdentity)?.drinkingWater == true)
        }
        List {
            Section {
                Text(result?.status.headline ?? "不明").font(.headline)
                if let result { ReadinessVolumeText(result: result) }
            } footer: {
                Text("確定済みの内容量 × 在庫数で計算します。期限不明の飲料水は算入しません。")
            }
            Section("登録内容を確認") {
                if candidates.isEmpty {
                    Text("この世帯で確認できる飲料水の登録が見つかりません。未登録分の量は不明です。")
                        .foregroundStyle(.secondary)
                    Button("在庫に登録する") {
                        router.present(.addItem(prefill: .init(name: "飲料水", productCategory: "水・飲料",
                                                               message: "実際の内容量を確認してください")))
                    }
                } else {
                    ForEach(candidates) { item in
                        Button {
                            edited = item
                        } label: {
                            HStack {
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(item.name).foregroundStyle(.primary)
                                    Text(readiness?.ledger?.measure(for: item.readinessIdentity)?.display ?? "内容量：不明")
                                        .font(.subheadline).foregroundStyle(.secondary)
                                }
                                Spacer()
                                Text("内容量を確認")
                            }
                            .frame(minHeight: 42)
                        }
                        .disabled(readiness?.ledger == nil)
                    }
                }
            }
            if let gap = result?.gapML {
                Section {
                    Button("買うものに追加：\(ReadinessDisplay.liters(gap))") { confirmation = true }
                        .accessibilityIdentifier("readiness.water.shopping")
                } footer: {
                    Text("点検時点の目安との差を、この端末の買い物リストに記録します。購入や在庫変更は行いません。")
                }
            }
            Section { ReadinessSourceFooter() }
        }
        .navigationTitle("飲料水")
        .navigationBarTitleDisplayMode(.inline)
        .sheet(item: $edited) { item in
            ReadinessVolumeEditor(item: item,
                                  initial: readiness?.ledger?.measure(for: item.readinessIdentity))
        }
        .confirmationDialog("目安との差を買うものに追加しますか？", isPresented: $confirmation,
                            titleVisibility: .visible) {
            Button("買うものに追加") {
                // Re-evaluate live state rather than storing an amount from an earlier render.
                let latestFamily = CurrentFamilyResolver.currentFamily(from: families)
                let latestScope = ReadinessScope(familyID: latestFamily?.id)
                let latest = InventoryStore.scopedItems(items, family: latestFamily).map(\.readinessWaterInput)
                if latestScope == scope, readiness?.edit({
                    $0.addWaterGap(in: scope, inputs: latest, on: .now)
                }) == true {
                    added = true
                } else { saveFailed = true }
            }
            Button("キャンセル", role: .cancel) {}
        }
        .alert("買うものに追加しました。", isPresented: $added) {
            Button("閉じる", role: .cancel) {}
        }
        .alert("買うものを保存できませんでした。確認内容を見直してください。", isPresented: $saveFailed) {
            Button("閉じる", role: .cancel) {}
        }
    }
}

struct ReadinessMeasureFields: View {
    @Binding var draft: ReadinessMeasureDraft
    let hint: ReadinessCapacityHint?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                TextField("1点あたりの内容量", text: $draft.text).keyboardType(.decimalPad)
                    .accessibilityIdentifier("readiness.measure.amount")
                Picker("単位", selection: $draft.unit) {
                    ForEach(ReadinessUnit.allCases) { unit in Text(unit.label).tag(unit) }
                }
            }
            if draft.unit.isVolume {
                Toggle("飲料水として数えることを確認した", isOn: $draft.drinkingWater)
                    .accessibilityIdentifier("readiness.measure.drinking")
            }
            if let hint {
                Text("品名からの候補（未確定）：\(hint.text) \(hint.unit.label)")
                    .font(.footnote).foregroundStyle(.secondary)
                Button("候補を入力欄に入れる") {
                    draft.text = hint.text
                    draft.unit = hint.unit
                    draft.drinkingWater = false
                }
                .buttonStyle(.borderless)
            }
            if !draft.valid {
                Text("単位と正の量を確認してください。小数はLのみ使用できます。")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            Text("空欄は不明。容器1点あたりを確認し、確定した場合だけ保存してください。")
                .font(.footnote).foregroundStyle(.secondary)
        }
        .onChange(of: draft.unit) { _, unit in
            if !unit.isVolume { draft.drinkingWater = false }
        }
    }
}

struct ReadinessVolumeEditor: View {
    @Environment(\.readinessStore) private var readiness
    @Environment(\.dismiss) private var dismiss
    let item: Item
    let identity: ReadinessItemIdentity
    @State private var draft: ReadinessMeasureDraft
    @State private var saveFailed = false

    init(item: Item, initial: ReadinessMeasure?) {
        self.item = item
        self.identity = item.readinessIdentity
        _draft = State(initialValue: ReadinessMeasureDraft(initial))
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Text(item.name).font(.headline)
                    ReadinessMeasureFields(draft: $draft, hint: ReadinessLabelHints().capacityHint(label: item.name))
                }
                Section {
                    Button("内容量を確定して保存") {
                        guard item.isActive, item.readinessIdentity == identity, draft.valid,
                              readiness?.edit({ $0.setMeasure(draft.result, for: identity) }) == true else {
                            saveFailed = true
                            return
                        }
                        dismiss()
                    }
                    .disabled(!draft.valid || readiness?.ledger == nil)
                    .accessibilityIdentifier("readiness.measure.save")
                } footer: {
                    Text("この内容量は端末内の点検だけで使用され、家族共有には送られません。")
                }
            }
            .navigationTitle("内容量")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("キャンセル") { dismiss() } }
            }
            .alert("内容量を保存できませんでした。品目の変更がないか確認してください。", isPresented: $saveFailed) {
                Button("閉じる", role: .cancel) {}
            }
        }
    }
}

struct ReadinessShoppingView: View {
    @Environment(Router.self) private var router
    @Environment(\.readinessStore) private var readiness
    @Query(sort: \Family.createdAt, order: .reverse) private var families: [Family]
    @State private var saveFailed = false

    var body: some View {
        let scope = ReadinessScope(familyID: CurrentFamilyResolver.currentFamily(from: families)?.id)
        let rows = readiness?.ledger?.shopping(in: scope) ?? []
        List {
            if readiness?.ledger == nil {
                Text("買うものを読み込めませんでした。")
            } else if rows.isEmpty {
                Section {
                    Text("まだありません。点検結果から追加できます。")
                    NavigationLink("点検を始める") { ReadinessIntroView() }
                }
            } else {
                Section {
                    ForEach(rows) { row in
                        VStack(alignment: .leading, spacing: 8) {
                            Text(row.title).font(.headline)
                            if let gap = row.gapML, let plan = row.plan {
                                Text("\(plan.people)人・\(plan.days)日分の点検時点の目安との差：\(ReadinessDisplay.liters(gap))")
                                    .font(.subheadline)
                            } else {
                                Text("「持っていない」と回答した品です。数量はご家庭で確認してください。")
                                    .font(.subheadline)
                            }
                            Text(row.referenceDate, format: .dateTime.year().month().day().hour().minute())
                                .font(.caption).foregroundStyle(.secondary)
                            Button(row.isBought ? "未購入に戻す" : "購入済みにする") {
                                let latest = ReadinessScope(familyID: CurrentFamilyResolver.currentFamily(from: families)?.id)
                                guard latest == scope,
                                      readiness?.edit({ $0.setBought(!row.isBought, id: row.id, in: scope) }) == true
                                else { saveFailed = true; return }
                            }
                            .buttonStyle(.borderless)
                            if row.isBought {
                                Button("在庫に登録する") {
                                    router.present(.addItem(prefill: .init(name: row.title,
                                                                           message: "買うものから品名を入れました")))
                                }
                                .buttonStyle(.borderless)
                            }
                        }
                        .padding(.vertical, 4)
                    }
                } footer: {
                    Text("このリストは端末内のメモです。購入済みの印を付けても、在庫は変わりません。")
                }
            }
        }
        .navigationTitle("買うもの")
        .scrollContentBackground(.hidden)
        .background(RefreshPalette.canvas.ignoresSafeArea())
        .alert("買うものを保存できませんでした。", isPresented: $saveFailed) {
            Button("閉じる", role: .cancel) {}
        }
    }
}
