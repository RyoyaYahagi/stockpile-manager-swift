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

/// Use the same active household slice for explanations, editing links, and actual comparisons.
private struct ReadinessInventory {
    let scope: ReadinessScope
    let items: [Item]
    let fallbackCount: Int

    init(family: Family?, allItems: [Item]) {
        let scope = ReadinessScope(familyID: family?.id)
        self.scope = scope
        items = allItems.filter { $0.isActive && $0.family?.id == scope.familyID }.sorted {
            let nameOrder = $0.name.localizedStandardCompare($1.name)
            return nameOrder == .orderedSame ? $0.createdAt < $1.createdAt : nameOrder == .orderedAscending
        }
        fallbackCount = InventoryStore.scopedItems(allItems, family: family)
            .count(where: { $0.family?.id != scope.familyID })
    }

    var water: [ReadinessWaterInput] { items.map(\.readinessWaterInput) }

    var links: ReadinessAssortmentLinks {
        .init(in: scope, inputs: items.map(\.readinessLinkInput))
    }

    func models(for ids: [UUID]) -> [Item] {
        let wanted = Set(ids)
        return items.filter { wanted.contains($0.id) }
    }
}

struct ReadinessResultView: View {
    @Environment(\.readinessStore) private var readiness
    @Query(sort: \Family.createdAt, order: .reverse) private var families: [Family]
    @Query private var items: [Item]
    @State private var checkedAt = Date.now
    @State private var recordedScope: ReadinessScope?

    var body: some View {
        let inventory = ReadinessInventory(family: CurrentFamilyResolver.currentFamily(from: families), allItems: items)
        let ledger = readiness?.ledger
        let result = ledger?.waterResult(in: inventory.scope, inputs: inventory.water, on: checkedAt)

        List {
            overview(result, inventory: inventory)
            waterSection(result, scope: inventory.scope)
            assortmentSection(inventory: inventory, plan: result?.plan, ledger: ledger)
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
        .onAppear { recordVisit(to: inventory.scope) }
        .onChange(of: inventory.scope) { _, newScope in recordVisit(to: newScope) }
    }

    private func overview(_ result: ReadinessWaterResult?, inventory: ReadinessInventory) -> some View {
        Section {
            if let result {
                Text(result.on, format: .dateTime.year().month().day().hour().minute())
                    .font(.subheadline).foregroundStyle(.secondary)
                if let plan = result.plan {
                    Text("\(plan.people)人・\(plan.days)日分の目安")
                        .font(.headline)
                } else {
                    NavigationLink {
                        ReadinessPlanEditor(scope: inventory.scope, initial: .init())
                    } label: { Text("世帯と日数を設定する") }
                }
            } else {
                Label("点検データを読み込めないため不明です。在庫は変更していません。", systemImage: "exclamationmark.circle")
            }
            Text("登録内容の範囲だけの概算です。未登録分は判定に含めません。")
                .foregroundStyle(.secondary)
            if inventory.fallbackCount > 0 {
                Text("所属が未確認の在庫が\(inventory.fallbackCount)件あります。この世帯の計算には入れず、通常の在庫画面で確認できます。")
                    .font(.footnote).foregroundStyle(.secondary)
            }
        }
    }

    private func waterSection(_ result: ReadinessWaterResult?, scope: ReadinessScope) -> some View {
        Section {
            NavigationLink {
                ReadinessWaterDetailView(expectedScope: scope)
            } label: {
                VStack(alignment: .leading, spacing: 7) {
                    HStack(alignment: .firstTextBaseline) {
                        Label("飲料水", systemImage: "drop")
                        Spacer()
                        Text(result?.status.headline ?? "不明").font(.subheadline.weight(.semibold))
                    }
                    if let result {
                        ReadinessVolumeText(result: result)
                    }
                    Text("飲料水の登録や入力を確認する")
                        .font(.subheadline.weight(.semibold)).foregroundStyle(RefreshPalette.accent)
                }
                .padding(.vertical, 3)
            }
            .accessibilityIdentifier("readiness.water")
        } header: {
            Text("量を比べる")
        } footer: {
            Text("主食や用品は数量の目安を判定しません。")
        }
    }

    private func assortmentSection(inventory: ReadinessInventory, plan: ReadinessPlan?,
                                   ledger: ReadinessLedger?) -> some View {
        let links = inventory.links
        let rows = ReadinessChecklist.allCases.filter {
            $0 != .pets || plan?.pets != 0 || (ledger?.answer($0, in: inventory.scope) ?? .unknown) != .unknown
        }
        return Section {
            if !links.unlinkedIDs.isEmpty {
                NavigationLink {
                    ReadinessUnlinkedView(expectedScope: inventory.scope)
                } label: {
                    Label("項目と紐付け未確認：\(links.unlinkedIDs.count)件", systemImage: "questionmark.folder")
                }
                .accessibilityIdentifier("readiness.assortment.unlinked")
            }
            ForEach(rows) { row in
                let summary = ReadinessChecklistSummary(
                    row: row,
                    answer: ledger?.answer(row, in: inventory.scope) ?? .unknown,
                    registered: links.linkedIDs(for: row).count,
                    possible: links.possibleIDs(for: row).count
                )
                NavigationLink {
                    ReadinessChecklistDetailView(row: row, expectedScope: inventory.scope)
                } label: {
                    summary
                }
                .accessibilityIdentifier("readiness.assortment.\(row.rawValue)")
            }
        } header: {
            Text("品ぞろえを確認")
        } footer: {
            VStack(alignment: .leading, spacing: 6) {
                Text("「登録あり」はジャンルが対応する品の記録です。量・保存状態を判定したり、回答を書き換えたりはしません。")
                Text("未回答や未登録は「持っていない」とみなしません。そう回答した項目だけ「買うもの」に追加します。")
                if let plan, plan.infants > 0 { Text("確認候補：乳幼児が使うミルクやおむつ。") }
                if let plan, plan.olderAdults > 0 { Text("確認候補：普段使う介護用品や予備品。") }
                if let plan, plan.pets > 0 { Text("確認候補：ペット用の水やフード。") }
            }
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

private struct ReadinessChecklistSummary: View {
    let row: ReadinessChecklist
    let answer: ReadinessChecklistAnswer
    let registered: Int
    let possible: Int

    private var headline: String {
        if answer != .unknown { return answer.label }
        return registered == 0 ? "不明" : "登録あり"
    }

    private var detail: String {
        if registered > 0 {
            if answer == .absent || answer == .notApplicable {
                return "回答はそのまま。在庫に対応する登録が\(registered)件あります。"
            }
            return "ジャンルから\(registered)件を関連づけ。量・保存状態は未判定。"
        }
        if answer != .unknown { return "自分の回答を確認できます。" }
        if possible > 0 { return "候補\(possible)件は項目への紐付け未確認。" }
        return "対応する登録や回答が未確認。持っていないとは限りません。"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(alignment: .firstTextBaseline, spacing: 12) {
                Text(row.title).foregroundStyle(.primary)
                Spacer(minLength: 6)
                Text(headline).font(.subheadline.weight(.semibold)).foregroundStyle(.secondary)
            }
            Text(detail).font(.footnote).foregroundStyle(.secondary)
        }
        .padding(.vertical, 4)
        .accessibilityElement(children: .combine)
    }
}

private struct ReadinessChecklistDetailView: View {
    @Environment(Router.self) private var router
    @Environment(\.readinessStore) private var readiness
    @Query(sort: \Family.createdAt, order: .reverse) private var families: [Family]
    @Query private var items: [Item]
    @State private var saveFailed = false
    let row: ReadinessChecklist
    let expectedScope: ReadinessScope

    var body: some View {
        let inventory = ReadinessInventory(family: CurrentFamilyResolver.currentFamily(from: families), allItems: items)
        let links = inventory.links
        let registered = inventory.models(for: links.linkedIDs(for: row))
        let possible = inventory.models(for: links.possibleIDs(for: row))
        List {
            if inventory.scope != expectedScope {
                Text("対象の世帯が変わりました。点検結果から開き直してください。")
            } else {
                answerSection
                Section("ジャンルで関連づけた在庫") {
                    if registered.isEmpty {
                        Text("対応する登録は確認できません。未登録分や別ジャンルの品がある場合は、下の在庫や実物を確認してください。")
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(registered, id: \.persistentModelID) { item in
                            ReadinessItemCheckLink(item: item, scope: expectedScope,
                                                  detail: "在庫への登録あり。量・期限は品目で確認。",
                                                  action: "登録内容を確認")
                        }
                    }
                }
                if !possible.isEmpty {
                    Section {
                        ForEach(possible, id: \.persistentModelID) { item in
                            ReadinessItemCheckLink(item: item, scope: expectedScope,
                                                  detail: "このジャンルだけでは項目を確定できません。",
                                                  action: "ジャンルを確認")
                        }
                    } header: {
                        Text("紐付けを確認する候補")
                    } footer: {
                        Text("ジャンルを見ても区別できないときは、実物を確認して上の「自分の回答」で選んでください。")
                    }
                }
                Section {
                    if !links.unlinkedIDs.isEmpty {
                        NavigationLink("紐付け未確認の在庫をすべて見る") {
                            ReadinessUnlinkedView(expectedScope: expectedScope)
                        }
                    }
                    Button("在庫を登録する") { router.present(.addItem()) }
                }
            }
        }
        .navigationTitle(row.title)
        .navigationBarTitleDisplayMode(.inline)
        .alert("点検の回答を保存できませんでした。", isPresented: $saveFailed) {
            Button("閉じる", role: .cancel) {}
        }
    }

    private var answerSection: some View {
        Section {
            let answer = readiness?.ledger?.answer(row, in: expectedScope) ?? .unknown
            Menu {
                ForEach(ReadinessChecklistAnswer.allCases) { value in
                    Button(value.label) { save(value) }
                }
            } label: {
                VStack(alignment: .leading, spacing: 5) {
                    Text("回答する：\(answer.label)").font(.headline)
                    Text("実物を確認して選んでください。").font(.footnote).foregroundStyle(.secondary)
                }
                .frame(minHeight: 44)
            }
            .accessibilityIdentifier("readiness.assortment.answer.\(row.rawValue)")
            .disabled(readiness?.ledger == nil)
        } header: {
            Text("自分の回答")
        } footer: {
            Text("在庫の紐付けは回答に保存しません。「持っていない」を選ぶと、この端末の買い物メモに追加します。")
        }
    }

    private func save(_ value: ReadinessChecklistAnswer) {
        let latest = ReadinessScope(familyID: CurrentFamilyResolver.currentFamily(from: families)?.id)
        guard latest == expectedScope,
              readiness?.edit({
                  $0.answer(row, with: value, in: expectedScope, on: .now)
                  return true
              }) == true else { saveFailed = true; return }
    }
}

private struct ReadinessUnlinkedView: View {
    @Query(sort: \Family.createdAt, order: .reverse) private var families: [Family]
    @Query private var items: [Item]
    let expectedScope: ReadinessScope

    var body: some View {
        let inventory = ReadinessInventory(family: CurrentFamilyResolver.currentFamily(from: families), allItems: items)
        let pending = inventory.models(for: inventory.links.unlinkedIDs)
        List {
            if inventory.scope != expectedScope {
                Text("対象の世帯が変わりました。点検結果から開き直してください。")
            } else {
                Section {
                    if pending.isEmpty {
                        Text("この一覧で確認する登録はありません。未登録分の有無は未確認です。")
                    } else {
                        ForEach(pending, id: \.persistentModelID) { item in
                            ReadinessItemCheckLink(item: item, scope: expectedScope,
                                                  detail: "点検項目との対応は未確認です。",
                                                  action: "ジャンルを確認")
                        }
                    }
                } footer: {
                    Text("未設定のジャンルや、複数の用途があり得るジャンルは自動で紐付けません。設定を見直すか、該当する点検項目で回答してください。")
                }
            }
        }
        .navigationTitle("紐付け未確認の在庫")
        .navigationBarTitleDisplayMode(.inline)
    }
}

private struct ReadinessItemCheckLink: View {
    @Environment(Router.self) private var router
    @Query(sort: \Family.createdAt, order: .reverse) private var families: [Family]
    let item: Item
    let scope: ReadinessScope
    let detail: String
    let action: String

    var body: some View {
        Button {
            let latest = ReadinessScope(familyID: CurrentFamilyResolver.currentFamily(from: families)?.id)
            guard latest == scope, item.family?.id == scope.familyID, item.isActive else { return }
            router.push(.itemDetail(item))
        } label: {
            HStack(alignment: .top, spacing: 12) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(item.name).font(.body.weight(.semibold)).foregroundStyle(.primary)
                    Text(detail).font(.footnote).foregroundStyle(.secondary)
                    Text(action).font(.subheadline).foregroundStyle(RefreshPalette.accent)
                }
                Spacer(minLength: 2)
                Image(systemName: "chevron.right").font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary).accessibilityHidden(true)
            }
            .frame(minHeight: 44)
        }
        .buttonStyle(.borderless)
        .accessibilityIdentifier("readiness.confirm.item.\(item.id.uuidString)")
    }
}

private struct ReadinessVolumeText: View {
    let result: ReadinessWaterResult

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            if let confirmed = result.confirmedML {
                Text("算入できた量：\(ReadinessDisplay.liters(confirmed))")
            } else {
                Text("算入できる量：不明")
            }
            if let guide = result.guideML {
                Text("設定した目安：\(ReadinessDisplay.liters(guide))")
                if let confirmed = result.confirmedML, guide > 0, result.status != .unknown {
                    ProgressView(value: Double(min(confirmed, guide)), total: Double(guide))
                        .accessibilityHidden(true)
                }
            } else {
                Text("世帯と日数が未設定のため、目安と比べられません。")
            }
            if let gap = result.gapML {
                Text("目安との差：\(ReadinessDisplay.liters(gap))")
            }
            waterReasons
            if result.expiredCount > 0 {
                Text("期限切れで算入していない品：\(result.expiredCount)件")
            }
        }
        .font(.subheadline).foregroundStyle(.secondary)
    }

    @ViewBuilder private var waterReasons: some View {
        if !result.questions.isEmpty {
            Text("未確認の品目：\(result.unknownCount)件").fontWeight(.semibold)
            ForEach(ReadinessWaterQuestion.Reason.allCases, id: \.rawValue) { reason in
                let count = result.count(for: reason)
                if count > 0 { Text("\(reason.title)：\(count)件") }
            }
            if result.questions.contains(where: { $0.reasons.count > 1 }) {
                Text("同じ品目が複数の理由に該当することがあります。").font(.caption)
            }
        } else if result.confirmedML == nil {
            Text("飲料水として確認できる登録がなく、未登録分の量は不明です。")
        }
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
    @State private var measuring: Item?
    @State private var confirmation = false
    @State private var added = false
    @State private var saveFailed = false
    let expectedScope: ReadinessScope

    private var inventory: ReadinessInventory {
        .init(family: CurrentFamilyResolver.currentFamily(from: families), allItems: items)
    }

    var body: some View {
        let inventory = self.inventory
        let ledger = readiness?.ledger
        let result = ledger?.waterResult(in: expectedScope, inputs: inventory.water, on: .now)
        List {
            if inventory.scope != expectedScope {
                Text("対象の世帯が変わりました。点検結果から開き直してください。")
            } else {
                summarySection(result)
                recordsSections(inventory: inventory, ledger: ledger, result: result)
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
        }
        .navigationTitle("飲料水")
        .navigationBarTitleDisplayMode(.inline)
        .sheet(item: $measuring) { item in
            ReadinessVolumeEditor(item: item,
                                  initial: readiness?.ledger?.measure(for: item.readinessIdentity),
                                  expectedScope: expectedScope)
        }
        .confirmationDialog("目安との差を買うものに追加しますか？", isPresented: $confirmation,
                            titleVisibility: .visible) {
            Button("買うものに追加", action: addWaterGap)
            Button("キャンセル", role: .cancel) {}
        }
        .alert("買うものに追加しました。", isPresented: $added) {
            Button("閉じる", role: .cancel) {}
        }
        .alert("買うものを保存できませんでした。確認内容を見直してください。", isPresented: $saveFailed) {
            Button("閉じる", role: .cancel) {}
        }
    }

    private func summarySection(_ result: ReadinessWaterResult?) -> some View {
        Section {
            Text(result?.status.headline ?? "不明").font(.headline)
            if let result {
                ReadinessVolumeText(result: result)
                if result.plan == nil {
                    NavigationLink("世帯と日数を設定する") {
                        ReadinessPlanEditor(scope: expectedScope, initial: .init())
                    }
                }
            } else {
                Text("点検データを読み込めません。入力済みの在庫はそのままです。")
            }
        } footer: {
            Text("1点あたりの確定した内容量と在庫数で計算します。飲料水かどうかと、パッケージの期限を確認してください。")
        }
    }

    @ViewBuilder
    private func recordsSections(inventory: ReadinessInventory, ledger: ReadinessLedger?,
                                 result: ReadinessWaterResult?) -> some View {
        let questions = Dictionary(uniqueKeysWithValues: (result?.questions ?? []).map { ($0.id, $0.reasons) })
        let pending = inventory.models(for: Array(questions.keys))
        let other = inventory.items.filter {
            questions[$0.id] == nil
                && ($0.readinessWaterInput.mayBeWater || ledger?.measure(for: $0.readinessIdentity)?.drinkingWater == true)
        }

        if !pending.isEmpty {
            Section {
                ForEach(pending, id: \.persistentModelID) { item in
                    let reasons = questions[item.id, default: []]
                    VStack(alignment: .leading, spacing: 6) {
                        ReadinessItemCheckLink(item: item, scope: expectedScope,
                                              detail: reasons.map(\.title).joined(separator: "・"),
                                              action: "品目を開いて期限・数量を確認")
                        if reasons.contains(.volume) {
                            Button("内容量だけ入力する") {
                                let latest = self.inventory
                                guard latest.scope == expectedScope,
                                      item.family?.id == latest.scope.familyID, item.isActive else { return }
                                measuring = item
                            }
                            .buttonStyle(.borderless)
                            .frame(minHeight: 44)
                            .accessibilityIdentifier("readiness.confirm.volume.\(item.id.uuidString)")
                        }
                    }
                }
            } header: {
                Text("未確認の品目")
            } footer: {
                Text("期限や数量は品目の詳細から確認・編集できます。内容量だけの保存は在庫を変更しません。")
            }
        }
        Section("ほかの登録・新規追加") {
            if other.isEmpty && pending.isEmpty {
                Text("該当する登録が見つからない場合も、飲料水の有無は不明です。")
                    .foregroundStyle(.secondary)
            }
            ForEach(other, id: \.persistentModelID) { item in
                ReadinessItemCheckLink(item: item, scope: expectedScope,
                                      detail: ledger?.measure(for: item.readinessIdentity)?.display ?? "内容量未確認",
                                      action: "登録内容を確認")
            }
            Button("飲料水を在庫に登録する") {
                router.present(.addItem(prefill: .init(name: "飲料水", productCategory: "水・飲料",
                                                       message: "実際の内容量と期限を確認してください")))
            }
        }
    }

    private func addWaterGap() {
        let latest = inventory
        if latest.scope == expectedScope, readiness?.edit({
            $0.addWaterGap(in: latest.scope, inputs: latest.water, on: .now)
        }) == true {
            added = true
        } else { saveFailed = true }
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
    let expectedScope: ReadinessScope?
    @Query(sort: \Family.createdAt, order: .reverse) private var families: [Family]
    @State private var draft: ReadinessMeasureDraft
    @State private var saveFailed = false

    init(item: Item, initial: ReadinessMeasure?, expectedScope: ReadinessScope? = nil) {
        self.item = item
        self.expectedScope = expectedScope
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
                        let current = ReadinessScope(familyID: CurrentFamilyResolver.currentFamily(from: families)?.id)
                        guard expectedScope.map({ $0 == current && item.family?.id == $0.familyID }) ?? true,
                              item.isActive, item.readinessIdentity == identity, draft.valid,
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
