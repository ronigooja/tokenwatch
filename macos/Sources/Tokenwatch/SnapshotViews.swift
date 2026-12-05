import Charts
import SwiftUI
import TokenwatchCore

/// Coin-first workspace for automatic snapshots. Opaque pricing IDs, chains, sources, and raw token JSON are never shown.
///
/// Home loads once per workspace and reloads only on Refresh. Opening a coin or snapshot shows its screen at once; that
/// screen owns its load, which is cancelled when Back removes it. Heading, status, and footer rows have fixed heights,
/// so loading and errors never move the list or the title.
@MainActor
struct SnapshotsView: View {
    private enum Route {
        case history(SnapshotCoin)
        case detail(SnapshotCoin, Snapshot)
        case compare(SnapshotCoin, [Snapshot])
    }

    let client: APIClient
    @State private var coins: [SnapshotCoin] = []
    @State private var coinSort = SnapshotSortState(field: SnapshotCoinSort.symbol)
    @State private var query = ""
    @State private var indexAction = ActionState()
    @State private var refreshCount = 0
    /// Navigation stack. Empty means the coin index.
    @State private var route: [Route] = []
    /// Snapshot selection for compare. Kept across history pages and detail visits; cleared when another coin opens.
    @State private var selected: [Int: Snapshot] = [:]
    @State private var selectedCoinID: String?
    @State private var tab = 0
    @State private var curvesOpened = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            heading
            content
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .navigationTitle("Snapshots")
        .task(id: refreshCount) { await indexAction.load { coins = try await client.snapshotCoins() } }
    }

    // MARK: Heading

    /// Fixed-height row. Back is always enabled while a destination is open, including while it loads.
    private var heading: some View {
        HStack(spacing: 8) {
            Button { goBack() } label: { Label("Back", systemImage: "chevron.left") }
                .keyboardShortcut(.cancelAction)
                .disabled(route.isEmpty)
                .frame(minWidth: 80, alignment: .leading)
            Text(headingText).font(.headline).lineLimit(1)
            Spacer(minLength: 8)
            trailingControls
        }
        .frame(height: 28)
    }

    private var headingText: String {
        switch route.last {
        case nil: return "Snapshots"
        case .history(let coin)?, .detail(let coin, _)?, .compare(let coin, _)?: return coin.symbol
        }
    }

    @ViewBuilder private var trailingControls: some View {
        switch route.last {
        case nil:
            Button { refreshCount += 1 } label: {
                ZStack {
                    Image(systemName: "arrow.clockwise").opacity(indexAction.busy ? 0 : 1)
                    if indexAction.busy { ProgressView().controlSize(.small) }
                }
                .frame(width: 16, height: 16)
            }
            .help("Refresh")
            .accessibilityLabel("Refresh")
            .disabled(indexAction.busy)
        case .history(let coin)?:
            if tab == 0 {
                Text("\(selected.count) selected").foregroundStyle(.secondary).monospacedDigit()
                Button("Compare") { startCompare(coin) }.disabled(selected.count < 2)
            }
        case .detail?, .compare?:
            EmptyView()
        }
    }

    // MARK: Content

    @ViewBuilder private var content: some View {
        switch route.last {
        case nil:
            indexContent
        case .history(let coin)?:
            VStack(alignment: .leading, spacing: 8) {
                Picker("View", selection: $tab) {
                    Text("Snapshots").tag(0)
                    Text("Curves").tag(1)
                }.pickerStyle(.segmented).fixedSize()
                    .onChange(of: tab) { _, value in if value == 1 { curvesOpened = true } }
                ZStack {
                    SnapshotHistoryView(client: client, coin: coin, selected: $selected) { snapshot in
                        route.append(.detail(coin, snapshot))
                    }.opacity(tab == 0 ? 1 : 0).allowsHitTesting(tab == 0)
                    if curvesOpened {
                        SnapshotCurvesView(client: client, coin: coin)
                            .opacity(tab == 1 ? 1 : 0).allowsHitTesting(tab == 1)
                    }
                }
            }
        case .detail(_, let snapshot)?:
            SnapshotDetailView(client: client, snapshot: snapshot)
        case .compare(_, let snapshots)?:
            SnapshotCompareView(client: client, snapshots: snapshots)
        }
    }

    // MARK: Coin index

    private var indexContent: some View {
        let visible = SnapshotCoinIndex.matching(coins, query: query, sort: coinSort)
        return VStack(alignment: .leading, spacing: 8) {
            TextField("Search symbol", text: $query).frame(maxWidth: 260, alignment: .leading)
            SnapshotStatusLine(action: indexAction, showsProgress: false)
            SnapshotGridHeader(columns: coinColumns, sort: $coinSort)
            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(visible) { coin in
                        CoinRow(coin: coin) { open(coin) }
                    }
                }
            }
            .overlay(alignment: .topLeading) {
                if visible.isEmpty && !indexAction.busy {
                    Text(coins.isEmpty ? "No eligible coins." : "No matches.")
                        .foregroundStyle(.secondary).padding(.horizontal, SnapshotGrid.inset).padding(.top, 6)
                }
            }
        }
    }

    private var coinColumns: [SnapshotColumn<SnapshotCoinSort>] {
        [
            SnapshotColumn(title: "Coin", field: .symbol, width: nil, alignment: .leading),
            SnapshotColumn(title: "Last Captured", field: .lastCaptured, width: SnapshotGrid.dateWidth, alignment: .leading),
            SnapshotColumn(title: "Snapshots", field: .snapshotCount, width: SnapshotGrid.countWidth, alignment: .trailing),
        ]
    }

    // MARK: Navigation

    private func open(_ coin: SnapshotCoin) {
        if selectedCoinID != coin.id {
            selected = [:]
            selectedCoinID = coin.id
        }
        tab = 0
        curvesOpened = false
        route.append(.history(coin))
    }

    private func startCompare(_ coin: SnapshotCoin) {
        let snapshots = selected.values.sorted { ($0.createdAt, $0.id) < ($1.createdAt, $1.id) }
        route.append(.compare(coin, snapshots))
    }

    private func goBack() {
        if !route.isEmpty { route.removeLast() }
    }
}

// MARK: - Per-coin history

@MainActor
private struct SnapshotHistoryView: View {
    /// A new value starts a load. `serial` makes a retry of the same page a new request.
    private struct Request: Hashable {
        let offset: Int
        let serial: Int
    }

    let client: APIClient
    let coin: SnapshotCoin
    @Binding var selected: [Int: Snapshot]
    let onOpen: (Snapshot) -> Void

    @State private var rows: [Snapshot] = []
    /// Offset of the page currently shown. Differs from the requested page only while a page change is loading or failed.
    @State private var rowsOffset = 0
    @State private var request = Request(offset: 0, serial: 0)
    @State private var sort = SnapshotSortState(field: SnapshotHistorySort.captured, ascending: false)
    @State private var action = ActionState()

    var body: some View {
        let capped = SnapshotHistory.isCapped(count: rows.count)
        return VStack(alignment: .leading, spacing: 8) {
            SnapshotStatusLine(action: action)
            SnapshotGridHeader(columns: historyColumns, sort: $sort)
            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(SnapshotSort.history(rows, sort)) { snapshot in
                        HistoryRow(snapshot: snapshot, isSelected: selectionBinding(for: snapshot)) {
                            onOpen(snapshot)
                        }
                    }
                }
            }
            .overlay(alignment: .topLeading) {
                if rows.isEmpty && !action.busy {
                    Text("No snapshots.").foregroundStyle(.secondary)
                        .padding(.horizontal, SnapshotGrid.inset).padding(.top, 6)
                }
            }
            // Fixed height: the list never shifts when the pager or cap indicator appears.
            HStack(spacing: 12) {
                if rowsOffset > 0 || capped {
                    Button("Newer") { move(to: max(0, rowsOffset - SnapshotHistory.pageLimit)) }
                        .disabled(rowsOffset == 0 || action.busy)
                    Button("Older") { move(to: rowsOffset + SnapshotHistory.pageLimit) }
                        .disabled(!capped || action.busy)
                }
                if capped {
                    Text("\(rows.count) results · more may exist").foregroundStyle(.secondary).monospacedDigit()
                }
                Spacer(minLength: 0)
            }
            .frame(height: 24)
        }
        .task(id: request) {
            let client = client
            let coinID = coin.id
            let page = Page(limit: SnapshotHistory.pageLimit, offset: request.offset)
            await action.load {
                let loaded = try await client.snapshots(coinID: coinID, page: page)
                try Task.checkCancellation()
                rows = loaded
                rowsOffset = page.offset
            }
        }
    }

    private var historyColumns: [SnapshotColumn<SnapshotHistorySort>] {
        [
            SnapshotColumn(title: "", field: nil, width: SnapshotGrid.checkWidth, alignment: .leading),
            SnapshotColumn(title: "Captured", field: .captured, width: nil, alignment: .leading),
            SnapshotColumn(title: "Lookback", field: .lookback, width: SnapshotGrid.lookbackWidth, alignment: .leading),
            SnapshotColumn(title: "Coverage", field: .coverage, width: SnapshotGrid.coverageWidth, alignment: .leading),
        ]
    }

    private func move(to offset: Int) {
        request = Request(offset: offset, serial: request.serial + 1)
    }

    /// Selections live in the parent, so they survive page changes and detail visits.
    private func selectionBinding(for snapshot: Snapshot) -> Binding<Bool> {
        Binding(
            get: { selected[snapshot.id] != nil },
            set: { on in selected[snapshot.id] = on ? snapshot : nil }
        )
    }
}

/// One history row. The checkbox is its own control; the rest of the row, including its padding, opens the snapshot.
@MainActor
private struct HistoryRow: View {
    let snapshot: Snapshot
    @Binding var isSelected: Bool
    let open: () -> Void

    var body: some View {
        let captured = snapshot.createdAt.formatted(date: .abbreviated, time: .shortened)
        return HStack(spacing: 0) {
            Toggle(isOn: $isSelected) { Text("Compare \(captured)") }
                .toggleStyle(.checkbox)
                .labelsHidden()
                .snapshotColumn(width: SnapshotGrid.checkWidth, alignment: .leading)
            Button(action: open) {
                HStack(spacing: 0) {
                    Text(captured).snapshotColumn(width: nil, alignment: .leading)
                    Text(snapshot.lookback.rawValue).snapshotColumn(width: SnapshotGrid.lookbackWidth, alignment: .leading)
                    Text(snapshot.truncated ? "Possibly truncated" : "Not flagged")
                        .foregroundStyle(snapshot.truncated ? .orange : .secondary)
                        .snapshotColumn(width: SnapshotGrid.coverageWidth, alignment: .leading)
                }
                .padding(.vertical, 6)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
        .modifier(RowHover())
    }
}

// MARK: - Snapshot detail

@MainActor
private struct SnapshotDetailView: View {
    let client: APIClient
    let snapshot: Snapshot

    @State private var rows: [SnapshotRow] = []
    @State private var sort = SnapshotSortState(field: SnapshotRowSort.usd, ascending: false)
    @State private var action = ActionState()

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            // Known from the list entry, so it renders before the entity rows load.
            HStack(spacing: 12) {
                Text(snapshot.createdAt.formatted(date: .abbreviated, time: .shortened)).monospacedDigit()
                Text(snapshot.lookback.rawValue).foregroundStyle(.secondary)
                if snapshot.truncated {
                    Label("Possibly truncated", systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
                }
                Spacer(minLength: 0)
            }
            .frame(height: 20)
            SnapshotStatusLine(action: action)
            SnapshotGridHeader(columns: detailColumns, sort: $sort)
            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(SnapshotSort.rows(rows, sort)) { row in
                        DetailRow(row: row)
                    }
                }
            }
            .overlay(alignment: .topLeading) {
                if rows.isEmpty && !action.busy {
                    Text("No entities.").foregroundStyle(.secondary)
                        .padding(.horizontal, SnapshotGrid.inset).padding(.top, 6)
                }
            }
        }
        .task(id: snapshot.id) {
            let client = client
            let id = snapshot.id
            await action.load {
                let loaded = try await client.snapshot(id).rows
                try Task.checkCancellation()
                rows = loaded
            }
        }
    }

    private var detailColumns: [SnapshotColumn<SnapshotRowSort>] {
        [
            SnapshotColumn(title: "Entity", field: .entity, width: nil, alignment: .leading),
            SnapshotColumn(title: "Units", field: .units, width: SnapshotGrid.valueWidth, alignment: .trailing),
            SnapshotColumn(title: "USD", field: .usd, width: SnapshotGrid.valueWidth, alignment: .trailing),
            SnapshotColumn(title: "Change USD", field: .changeUSD, width: SnapshotGrid.valueWidth, alignment: .trailing),
        ]
    }
}

@MainActor
private struct DetailRow: View {
    let row: SnapshotRow

    var body: some View {
        HStack(spacing: 0) {
            EntityLabel(name: row.entityName, type: row.entityType, entityId: row.entityId, showID: row.entityName == nil)
                .snapshotColumn(width: nil, alignment: .leading)
            Text(number(row.balanceUnit)).monospacedDigit()
                .snapshotColumn(width: SnapshotGrid.valueWidth, alignment: .trailing)
            Text(usd(row.balanceUsd)).monospacedDigit()
                .snapshotColumn(width: SnapshotGrid.valueWidth, alignment: .trailing)
            Text(signedUSD(row.changeUSD)).monospacedDigit()
                .snapshotColumn(width: SnapshotGrid.valueWidth, alignment: .trailing)
        }
        .padding(.vertical, 6)
    }
}

// MARK: - Compare

@MainActor
private struct SnapshotCompareView: View {
    let client: APIClient
    let snapshots: [Snapshot]

    @State private var comparison: SnapshotComparison?
    @State private var action = ActionState()

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            SnapshotStatusLine(action: action)
            if let comparison {
                comparisonGrid(comparison)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .task(id: snapshots.map(\.id)) {
            let client = client
            let ids = snapshots.map(\.id)
            await action.load {
                // Details are the only comparison source. At most four requests run at once.
                let details = try await BoundedConcurrency.map(ids, limit: 4) { id in try await client.snapshot(id) }
                try Task.checkCancellation()
                comparison = SnapshotComparison(details)
            }
        }
    }

    @ViewBuilder private func comparisonGrid(_ comparison: SnapshotComparison) -> some View {
        if comparison.rows.isEmpty {
            Text("No entities.").foregroundStyle(.secondary)
        } else {
            // Names used by more than one entity also show their entity ID so those rows stay distinguishable.
            let names = comparison.rows.compactMap(\.name)
            let ambiguous = Set(names.filter { name in names.lazy.filter { $0 == name }.count > 1 })
            ScrollView([.horizontal, .vertical]) {
                Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 8) {
                    GridRow {
                        Text("Entity").bold()
                        ForEach(comparison.columns) { column in
                            Text(column.createdAt.formatted(date: .abbreviated, time: .shortened)).bold()
                                .frame(maxWidth: .infinity, alignment: .trailing)
                        }
                    }
                    GridRow {
                        Text("Lookback").foregroundStyle(.secondary)
                        ForEach(comparison.columns) { column in
                            Text(column.lookback.rawValue).frame(maxWidth: .infinity, alignment: .trailing)
                        }
                    }
                    GridRow {
                        Text("Coverage").foregroundStyle(.secondary)
                        ForEach(comparison.columns) { column in
                            Text(column.truncated ? "Possibly truncated" : "Not flagged")
                                .foregroundStyle(column.truncated ? .orange : .secondary)
                                .frame(maxWidth: .infinity, alignment: .trailing)
                        }
                    }
                    ForEach(comparison.rows) { row in
                        GridRow {
                            EntityLabel(name: row.name, type: row.type, entityId: row.entityId,
                                        showID: row.name == nil || ambiguous.contains(row.name ?? ""))
                            ForEach(Array(row.cells.enumerated()), id: \.offset) { _, cell in
                                CompareCell(cell: cell).frame(maxWidth: .infinity, alignment: .trailing)
                            }
                        }
                    }
                }
                .monospacedDigit()
                .padding(.trailing)
            }
        }
    }
}

// MARK: - Shared pieces

/// Entity label. Unnamed entities show their ID so they remain distinguishable.
@MainActor
private struct EntityLabel: View {
    let name: String?
    let type: String?
    let entityId: String
    let showID: Bool

    var body: some View {
        VStack(alignment: .leading) {
            Text(name ?? "Unnamed entity").foregroundStyle(name == nil ? .secondary : .primary)
            if let type { Text(type).font(.caption).foregroundStyle(.secondary) }
            if showID {
                Text(entityId).font(.caption.monospaced()).foregroundStyle(.secondary)
                    .lineLimit(1).truncationMode(.middle).textSelection(.enabled)
            }
        }
    }
}

@MainActor
private struct CompareCell: View {
    let cell: SnapshotComparison.Cell

    var body: some View {
        switch cell {
        case .notReturned:
            Text("Not in snapshot").foregroundStyle(.secondary)
        case .returned(let units, let dollars):
            VStack(alignment: .trailing) {
                Text(number(units))
                Text(usd(dollars)).font(.caption).foregroundStyle(.secondary)
            }
        }
    }
}

/// Column model shared by the header and every row, so each cell's width is defined once.
private struct SnapshotColumn<Field: Hashable> {
    let title: String
    /// Nil marks a column that cannot be sorted.
    let field: Field?
    /// Nil means the column takes the remaining width.
    let width: CGFloat?
    let alignment: Alignment
}

private enum SnapshotGrid {
    static let inset: CGFloat = 8
    static let checkWidth: CGFloat = 36
    static let dateWidth: CGFloat = 170
    static let countWidth: CGFloat = 90
    static let lookbackWidth: CGFloat = 80
    static let coverageWidth: CGFloat = 150
    static let valueWidth: CGFloat = 130
}

private extension View {
    func snapshotColumn(width: CGFloat?, alignment: Alignment) -> some View {
        frame(minWidth: width ?? 0, maxWidth: width ?? .infinity, alignment: alignment)
            .padding(.horizontal, SnapshotGrid.inset)
    }
}

/// Sortable header. The sort indicator keeps its width when hidden, so headers never shift.
@MainActor
private struct SnapshotGridHeader<Field: Hashable>: View {
    let columns: [SnapshotColumn<Field>]
    @Binding var sort: SnapshotSortState<Field>

    var body: some View {
        HStack(spacing: 0) {
            ForEach(Array(columns.enumerated()), id: \.offset) { _, column in
                cell(column)
            }
        }
        .font(.caption.weight(.semibold))
        .foregroundStyle(.secondary)
        .frame(height: 24)
    }

    @ViewBuilder private func cell(_ column: SnapshotColumn<Field>) -> some View {
        if let field = column.field {
            let current = sort
            let active = current.field == field
            Button { sort = current.selecting(field) } label: {
                HStack(spacing: 4) {
                    Text(column.title)
                    Image(systemName: current.ascending ? "chevron.up" : "chevron.down")
                        .font(.caption2)
                        .opacity(active ? 1 : 0)
                }
                .frame(maxWidth: .infinity, alignment: column.alignment)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .snapshotColumn(width: column.width, alignment: column.alignment)
            .accessibilityLabel(column.title)
            .accessibilityValue(active ? (current.ascending ? "Sorted ascending" : "Sorted descending") : "Not sorted")
            .help("Sort by \(column.title)")
        } else {
            Text(column.title)
                .snapshotColumn(width: column.width, alignment: column.alignment)
        }
    }
}

/// Coin row. The whole row, including its padding, is one button.
@MainActor
private struct CoinRow: View {
    let coin: SnapshotCoin
    let open: () -> Void

    var body: some View {
        Button(action: open) {
            HStack(spacing: 0) {
                Text(coin.symbol).snapshotColumn(width: nil, alignment: .leading)
                Group {
                    if let date = coin.lastCapturedAt {
                        Text(date.formatted(date: .abbreviated, time: .shortened))
                    } else {
                        Text("—").foregroundStyle(.secondary)
                    }
                }
                .snapshotColumn(width: SnapshotGrid.dateWidth, alignment: .leading)
                Text(coin.snapshotCount, format: .number).monospacedDigit()
                    .snapshotColumn(width: SnapshotGrid.countWidth, alignment: .trailing)
            }
            .padding(.vertical, 6)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .modifier(RowHover())
    }
}

/// Row hover highlight. Applied to the whole row, so the highlight covers its padding too.
private struct RowHover: ViewModifier {
    @State private var hovering = false

    func body(content: Content) -> some View {
        content
            .background(RoundedRectangle(cornerRadius: 4).fill(hovering ? Color.primary.opacity(0.08) : Color.clear))
            .onHover { hovering = $0 }
    }
}

/// Fixed-height status slot. The spinner and the error keep their places whether or not they are shown.
/// Home passes `showsProgress: false` because its spinner lives in the Refresh icon slot.
@MainActor
struct SnapshotStatusLine: View {
    let action: ActionState
    var showsProgress = true

    var body: some View {
        HStack(spacing: 6) {
            ProgressView().controlSize(.small).opacity(action.busy && showsProgress ? 1 : 0)
            if let error = action.error {
                Text(error).foregroundStyle(.red).lineLimit(1).truncationMode(.tail)
                    .help(error).textSelection(.enabled)
            }
            Spacer(minLength: 0)
        }
        .frame(height: 20, alignment: .leading)
    }
}

/// Explicit sign for a change. Zero keeps the plain format so it reads as "no change", not "+$0.00".
private func signedUSD(_ value: Double?) -> String {
    guard let value else { return "—" }
    let text = usd(value)
    return value > 0 ? "+" + text : text
}
