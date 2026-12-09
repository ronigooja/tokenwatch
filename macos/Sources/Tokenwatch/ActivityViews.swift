import SwiftUI
import TokenwatchCore

@MainActor
struct EventsView: View {
    let client: APIClient
    @ObservedObject var model: AppModel
    @AppStorage(DisplayTimeZone.storageKey) private var displayOffset = DisplayTimeZone.defaultOffsetSeconds
    @State private var draft = EventFilter()
    @State private var applied = EventFilter()
    @State private var coin = ""
    @State private var coinUnresolved = false
    @State private var kind = ""
    @State private var minUSD = ""
    @State private var maxUSD = ""
    @State private var rows: [Event] = []
    @State private var coins: [Coin] = []
    @State private var selection: Set<Int> = []
    @State private var confirming = false
    @State private var action = ActionState()
    @State private var filterTask: Task<Void, Never>?

    private var events: [Event] {
        guard !coinUnresolved else { return [] }
        var values: [Int: Event] = [:]
        if applied.page.offset == 0 {
            for event in model.live { values[event.id] = event }
            if let id = model.eventFocus?.id, let event = model.recent.first(where: { $0.id == id }) { values[id] = event }
        }
        for event in rows { values[event.id] = event }
        return values.values.map { model.changedEvents[$0.id] ?? $0 }
            .filter { applied.matches($0) }.sorted { $0.id > $1.id }
    }

    private var kinds: [String] {
        Array(Set(events.map(\.kind) + ["transfer", "balance_diff", "transfer_gap", "account_paused"])).sorted()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Metrics.gap) {
            FilterRow {
                CoinPicker(coins: coins, selection: $coin, unresolved: $coinUnresolved)
                Picker("Level", selection: $draft.level) {
                    Text("All").tag(nil as Level?)
                    ForEach(Level.allCases, id: \.self) { level in Text(level.rawValue).tag(Optional(level)) }
                }.fixedSize()
                SuggestionField(title: "Event type", candidates: kinds, text: $kind).frame(maxWidth: .infinity)
                TextField("Min USD", text: $minUSD).textFieldStyle(.roundedBorder).frame(maxWidth: .infinity)
                TextField("Max USD", text: $maxUSD).textFieldStyle(.roundedBorder).frame(maxWidth: .infinity)
            }
            ToolbarRow(leading: {
                DateBound(title: "From", date: $draft.start)
                DateBound(title: "Through", date: $draft.end)
            }, trailing: {
                RefreshButton(action: action) { action.run { try await load(applied) } }
            })
            .disabled(action.busy)
            ActionNotice(action: action, showsProgress: false)
            HSplitView {
                Table(events, selection: $selection) {
                    TableColumn("Time") { (event: Event) in
                        Text(event.createdAt, format: DisplayTimeZone.dateTimeStyle(offsetSeconds: displayOffset))
                    }
                    TableColumn("Coin") { (event: Event) in Text(event.coinId.map { model.coinLabel($0) } ?? "—") }
                    TableColumn("Event") { (event: Event) in Text(event.kind) }
                    TableColumn("Level") { (event: Event) in
                        Text(event.level.rawValue).foregroundStyle(event.level == .important ? Color.red : Color.primary)
                    }
                }
                .rowHover()
                .frame(minWidth: 460)
                if selection.count == 1, let event = events.first(where: { selection.contains($0.id) }) {
                    details(event).frame(minWidth: 220, idealWidth: 260)
                }
            }
            ToolbarRow(leading: {
                Pager(page: applied.page, count: rows.count, busy: action.busy) { offset in
                    action.run {
                        var filter = applied
                        filter.page = Page(offset: offset)
                        try await load(filter)
                        selection = []
                    }
                }
            }, trailing: {
                Button("Select All") { selection = Set(events.map(\.id)) }.disabled(events.isEmpty || action.busy)
                Button("Delete…", role: .destructive) { confirming = true }.disabled(selection.isEmpty || action.busy)
            })
        }.pageLayout()
        .onChange(of: coin) { _, _ in coinChanged() }
        .onChange(of: coinUnresolved) { _, _ in coinChanged() }
        .onChange(of: kind) { _, _ in scheduleApply(debounced: true) }
        .onChange(of: minUSD) { _, _ in scheduleApply(debounced: true) }
        .onChange(of: maxUSD) { _, _ in scheduleApply(debounced: true) }
        .onChange(of: draft.level) { _, _ in scheduleApply(debounced: false) }
        .onChange(of: draft.start) { _, _ in scheduleApply(debounced: false) }
        .onChange(of: draft.end) { _, _ in scheduleApply(debounced: false) }
        .onSubmit { scheduleApply(debounced: false) }
        .navigationTitle("Events")
        .confirmationDialog("Delete \(selection.count) selected event\(selection.count == 1 ? "" : "s")?", isPresented: $confirming) {
            Button("Delete Events", role: .destructive) {
                let ids = selection
                action.run {
                    _ = try await client.deleteEvents(ids: Array(ids))
                    model.removeEvents(ids: ids)
                    rows.removeAll { ids.contains($0.id) }
                    selection = []
                    try await load(applied)
                }
            }
        }
        .task { await action.load { try await load(applied) } }
        .task { coins = (try? await client.coins()) ?? [] }
        .onChange(of: model.streamState) { _, state in
            if state == .connected, applied.page.offset == 0 { action.run { try await load(applied) } }
        }
        .onChange(of: model.eventFocus, initial: true) { _, focus in
            guard let focus else { return }
            selection = [focus.id]
            if applied != EventFilter() {
                applied = EventFilter()
                rows = []
                draft = EventFilter()
                coin = ""; kind = ""; minUSD = ""; maxUSD = ""
                action.run { try await load(applied) }
            }
        }
    }

    private func scheduleApply(debounced: Bool) {
        filterTask = restartFilter(after: filterTask, action: action, debounced: debounced) { try await applyIfChanged() }
    }

    /// Resolution is a discrete change, so it applies immediately; unresolved text shows nothing and sends no request.
    private func coinChanged() {
        if coinUnresolved {
            rows = []
            selection = []
        } else {
            scheduleApply(debounced: false)
        }
    }

    private func applyIfChanged() async throws {
        var current = applied
        current.page = Page()
        guard try makeFilter(offset: 0) != current else { return }
        try await apply(offset: 0)
    }

    private func makeFilter(offset: Int) throws -> EventFilter {
        var filter = draft
        filter.coinId = coin.nonblank
        filter.kind = kind.nonblank
        filter.minUsd = try minUSD.nonnegative("Min USD")
        filter.maxUsd = try maxUSD.nonnegative("Max USD")
        try validateBounds(filter.minUsd, filter.maxUsd, "USD")
        try validateBounds(filter.start, filter.end, "Time")
        filter.page = Page(offset: offset)
        return filter
    }

    private func apply(offset: Int) async throws {
        try await load(try makeFilter(offset: offset))
        selection = []
    }

    private func load(_ filter: EventFilter) async throws {
        guard !coinUnresolved else { rows = []; selection = []; return }
        let fetched = try await client.events(filter)
        try Task.checkCancellation()
        guard !coinUnresolved else { rows = []; selection = []; return }
        rows = fetched
        applied = filter
        await model.resolveCoins(rows.map(\.coinId))
    }

    private func details(_ event: Event) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 4) {
                Text(event.kind).font(.headline)
                LabeledContent("Event ID", value: String(event.id))
                LabeledContent("Coin", value: event.coinId.map { model.coinLabel($0) } ?? "—")
                LabeledContent("Rule", value: event.ruleId.map { String($0) } ?? "—")
                LabeledContent("Level", value: event.level.rawValue)
                LabeledContent("Last seen", value: event.lastAt.formatted(DisplayTimeZone.dateTimeStyle(offsetSeconds: displayOffset)))
                LabeledContent("Count", value: String(event.count))
                LabeledContent("USD", value: usd(event.usd))
                Divider()
                Text(jsonText(event.data)).font(.system(.caption, design: .monospaced)).textSelection(.enabled)
            }.padding(Metrics.gap)
        }
    }
}

@MainActor
struct TransfersView: View {
    let client: APIClient
    @AppStorage(DisplayTimeZone.storageKey) private var displayOffset = DisplayTimeZone.defaultOffsetSeconds
    @State private var action = ActionState()
    @State private var draft = TransferFilter()
    @State private var applied = TransferFilter()
    @State private var coin = ""
    @State private var coinUnresolved = false
    @State private var entity = ""
    @State private var address = ""
    @State private var chain = ""
    @State private var hash = ""
    @State private var minUSD = ""
    @State private var maxUSD = ""
    @State private var rows: [Transfer] = []
    @State private var count: Int?
    @State private var coins: [Coin] = []
    @State private var selection: String?
    @State private var confirmingDelete = false
    @State private var filterTask: Task<Void, Never>?

    var body: some View {
        VStack(alignment: .leading, spacing: Metrics.gap) {
            ActionNotice(action: action, showsProgress: false)
            FilterRow {
                CoinPicker(coins: coins, selection: $coin, unresolved: $coinUnresolved)
                TextField("Min USD", text: $minUSD).textFieldStyle(.roundedBorder).frame(maxWidth: .infinity)
                TextField("Max USD", text: $maxUSD).textFieldStyle(.roundedBorder).frame(maxWidth: .infinity)
                Picker("Direction", selection: $draft.direction) {
                    Text("All").tag(nil as Direction?)
                    ForEach(Direction.allCases, id: \.self) { direction in
                        Text(direction.rawValue).tag(Optional(direction))
                    }
                }.fixedSize()
            }
            FilterRow {
                SuggestionField(title: "Entity", candidates: rows.flatMap { [$0.fromEntity, $0.toEntity].compactMap { $0 } }, text: $entity).frame(maxWidth: .infinity)
                TextField("Address", text: $address).textFieldStyle(.roundedBorder).frame(maxWidth: .infinity)
                SuggestionField(title: "Chain", candidates: rows.compactMap(\.chain), text: $chain).frame(maxWidth: .infinity)
                TextField("Transaction hash", text: $hash).textFieldStyle(.roundedBorder).frame(maxWidth: .infinity)
            }
            ToolbarRow(leading: {
                DateBound(title: "From", date: $draft.start)
                DateBound(title: "Through", date: $draft.end)
            }, trailing: {
                RefreshButton(action: action) { action.run { try await load(applied) } }
            })
            .disabled(action.busy)
            transferTable
            Text(rows.first(where: { $0.id == selection }).map { $0.txhash ?? "No transaction hash" } ?? " ")
                .font(.caption.monospaced()).lineLimit(1).textSelection(.enabled)
            ToolbarRow(leading: {
                Pager(page: applied.page, count: rows.count, busy: action.busy) { offset in
                    action.run {
                        var filter = applied
                        filter.page = Page(offset: offset)
                        try await load(filter)
                    }
                }
                Text(count.map { "\($0.formatted()) results" } ?? " ").monospacedDigit().foregroundStyle(.secondary)
            }, trailing: {
                Button("Delete Results…", role: .destructive) { confirmingDelete = true }
                    .disabled((count ?? 0) == 0 || action.busy)
            })
        }.pageLayout().navigationTitle("Transfer History")
            .confirmationDialog(deleteTitle, isPresented: $confirmingDelete, titleVisibility: .visible) {
                Button("Delete Transfers", role: .destructive) { deleteMatching() }
            } message: {
                Text(deleteMessage)
            }
            .task { await action.load { try await load(applied) } }
            .task { coins = (try? await client.coins()) ?? [] }
            .onChange(of: coin) { _, _ in coinChanged() }
            .onChange(of: coinUnresolved) { _, _ in coinChanged() }
            .onChange(of: minUSD) { _, _ in scheduleApply(debounced: true) }
            .onChange(of: maxUSD) { _, _ in scheduleApply(debounced: true) }
            .onChange(of: draft.direction) { _, _ in scheduleApply(debounced: false) }
            .onChange(of: entity) { _, _ in scheduleApply(debounced: true) }
            .onChange(of: address) { _, _ in scheduleApply(debounced: true) }
            .onChange(of: chain) { _, _ in scheduleApply(debounced: true) }
            .onChange(of: hash) { _, _ in scheduleApply(debounced: true) }
            .onChange(of: draft.start) { _, _ in scheduleApply(debounced: false) }
            .onChange(of: draft.end) { _, _ in scheduleApply(debounced: false) }
            .onSubmit { scheduleApply(debounced: false) }
    }

    private func scheduleApply(debounced: Bool) {
        filterTask = restartFilter(after: filterTask, action: action, debounced: debounced) { try await applyIfChanged() }
    }

    /// Resolution is a discrete change, so it applies immediately; unresolved text shows nothing and sends no request.
    private func coinChanged() {
        if coinUnresolved {
            rows = []
            count = 0
            selection = nil
        } else {
            scheduleApply(debounced: false)
        }
    }

    private func applyIfChanged() async throws {
        var current = applied
        current.page = Page()
        guard try makeFilter() != current else { return }
        try await apply()
    }

    private var transferTable: some View {
        Table(rows, selection: $selection) {
            TableColumn("Time") { (row: Transfer) in
                Text(row.time, format: DisplayTimeZone.dateTimeStyle(offsetSeconds: displayOffset))
            }.width(min: 110, ideal: 125)
            TableColumn("Coin") { (row: Transfer) in Text(row.coinIds.map { coinLabel($0, coins) }.joined(separator: ", ")) }
            TableColumn("Sender") { (row: Transfer) in party(row.fromEntity, row.fromAddress) }
            TableColumn("Recipient") { (row: Transfer) in party(row.toEntity, row.toAddress) }
            TableColumn("Direction") { (row: Transfer) in Text(row.direction.rawValue) }
            TableColumn("USD") { (row: Transfer) in Text(usd(row.usd)) }
            TableColumn("Chain") { (row: Transfer) in Text(row.chain ?? "—") }
            TableColumn("Tx Hash") { (row: Transfer) in Text(row.txhash ?? "—").truncationMode(.middle) }
            TableColumn("Gap") { (row: Transfer) in
                if row.gap { Label("Gap", systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange) }
            }.width(55)
        }
        .rowHover()
    }

    private func party(_ entity: String?, _ address: String?) -> some View {
        Text(entity ?? address ?? "—").truncationMode(.middle).help([entity, address].compactMap { $0 }.joined(separator: " · "))
    }

    private func makeFilter() throws -> TransferFilter {
        var filter = draft
        filter.coinId = coin.nonblank
        filter.entity = entity.nonblank
        filter.address = address.nonblank
        filter.chain = chain.nonblank
        filter.txhash = hash.nonblank
        filter.minUsd = try minUSD.nonnegative("Min USD")
        filter.maxUsd = try maxUSD.nonnegative("Max USD")
        try validateBounds(filter.minUsd, filter.maxUsd, "USD")
        try validateBounds(filter.start, filter.end, "Time")
        return filter
    }

    private func apply() async throws {
        try await load(try makeFilter())
    }

    private func load(_ filter: TransferFilter) async throws {
        guard !coinUnresolved else { rows = []; count = 0; selection = nil; return }
        async let fetched = client.transfers(filter)
        async let total = client.transferCount(filter)
        let (page, matching) = try await (fetched, total)
        try Task.checkCancellation()
        guard !coinUnresolved else { rows = []; count = 0; selection = nil; return }
        rows = page
        count = matching
        applied = filter
        selection = nil
    }

    private var deleteTitle: String {
        let total = (count ?? 0).formatted()
        return applied.hasFilters ? "Delete \(total) transfers matching the current filters?" : "Delete all \(total) stored transfers?"
    }

    private var deleteMessage: String {
        guard applied.hasFilters else { return "No filter is applied, so this deletes every stored transfer. This cannot be undone." }
        return "Filters: \(appliedDescriptions.joined(separator: ", ")). This cannot be undone."
    }

    private var appliedDescriptions: [String] {
        var parts: [String] = []
        if let coinId = applied.coinId { parts.append("coin \(coinLabel(coinId, coins))") }
        if let start = applied.start { parts.append("from \(start.formatted(DisplayTimeZone.dateTimeStyle(offsetSeconds: displayOffset)))") }
        if let end = applied.end { parts.append("through \(end.formatted(DisplayTimeZone.dateTimeStyle(offsetSeconds: displayOffset)))") }
        if let minUsd = applied.minUsd { parts.append("USD at least \(usd(minUsd))") }
        if let maxUsd = applied.maxUsd { parts.append("USD at most \(usd(maxUsd))") }
        if let direction = applied.direction { parts.append("direction \(direction.rawValue)") }
        if let entity = applied.entity { parts.append("entity \"\(entity)\"") }
        if let address = applied.address { parts.append("address \"\(address)\"") }
        if let chain = applied.chain { parts.append("chain \(chain)") }
        if let txhash = applied.txhash { parts.append("transaction hash \"\(txhash)\"") }
        return parts
    }

    private func deleteMatching() {
        guard !coinUnresolved, let expected = count else { return }
        let filter = applied
        action.run {
            do {
                _ = try await client.deleteTransfers(filter, expectedCount: expected)
            } catch let error as APIError {
                if case .http(409, _) = error { await reloadCount(filter) }
                throw error
            }
            try await load(applied)
        }
    }

    private func reloadCount(_ filter: TransferFilter) async {
        if let total = try? await client.transferCount(filter) { count = total }
    }
}

@MainActor
private func restartFilter(after previous: Task<Void, Never>?, action: ActionState, debounced: Bool,
                           _ work: @escaping @MainActor () async throws -> Void) -> Task<Void, Never> {
    previous?.cancel()
    return Task {
        if debounced { try? await Task.sleep(for: .milliseconds(500)) }
        await previous?.value
        while action.busy, !Task.isCancelled { try? await Task.sleep(for: .milliseconds(50)) }
        guard !Task.isCancelled else { return }
        await action.load(work)
    }
}

private struct SuggestionField: View {
    let title: String
    let candidates: [String]
    @Binding var text: String
    @State private var suggesting = false
    @FocusState private var focused: Bool

    private var matches: [String] {
        let query = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return [] }
        return Array(Set(candidates.filter { $0.localizedCaseInsensitiveContains(query) })).sorted().prefix(8).map { $0 }
    }

    var body: some View {
        TextField(title, text: $text)
            .textFieldStyle(.roundedBorder)
            .focused($focused)
            .onChange(of: text) { _, _ in suggesting = focused && !matches.isEmpty }
            .onChange(of: focused) { _, value in suggesting = value && !matches.isEmpty }
            .popover(isPresented: $suggesting, arrowEdge: .bottom) {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(matches, id: \.self) { match in
                        Button(match) { text = match; suggesting = false }
                            .buttonStyle(.plain).padding(.horizontal, 10).padding(.vertical, 4)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }.padding(.vertical, 4).frame(minWidth: 260)
            }
    }
}
