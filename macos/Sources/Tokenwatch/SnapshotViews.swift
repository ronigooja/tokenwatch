import SwiftUI
import TokenwatchCore

@MainActor
struct SnapshotsView: View {
    let client: APIClient
    @AppStorage(DisplayTimeZone.storageKey) private var displayOffset = DisplayTimeZone.defaultOffsetSeconds
    @State private var coins: [SnapshotCoin] = []
    @State private var sortOrder: [SnapshotCoinOrder] = [SnapshotCoinOrder(field: .symbol)]
    @State private var query = ""
    @State private var selection: String?
    @State private var indexAction = ActionState()
    @State private var initialAction = ActionState()
    @State private var curveAction = ActionState()
    @State private var refreshCount = 0
    @State private var selectedCoin: SnapshotCoin?
    @State private var granularity = CurveGranularity.snapshot

    private var coinSort: SnapshotSortState<SnapshotCoinSort> {
        guard let order = sortOrder.first else { return .init(field: .symbol) }
        return .init(field: order.field, ascending: order.order == .forward)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Metrics.gap) {
            ToolbarRow(leading: {
                if let coin = selectedCoin {
                    Button { selectedCoin = nil } label: { Label("Back", systemImage: "chevron.left") }
                        .keyboardShortcut(.cancelAction)
                    Text(coin.symbol).font(.headline).lineLimit(1)
                } else {
                    TextField("Search symbol", text: $query).textFieldStyle(.roundedBorder)
                        .frame(maxWidth: 260, alignment: .leading)
                }
            }, trailing: {
                RefreshButton(action: selectedCoin == nil ? indexAction : (initialAction.busy ? initialAction : curveAction)) { refreshCount += 1 }
            })
            .overlay {
                if selectedCoin != nil {
                    Picker("Granularity", selection: $granularity) {
                        ForEach(CurveGranularity.allCases) { item in Text(item.title).tag(item) }
                    }.pickerStyle(.segmented).labelsHidden().fixedSize()
                }
            }
            if let coin = selectedCoin {
                SnapshotCurvesView(client: client, coin: coin, granularity: $granularity, initialAction: initialAction, curveAction: $curveAction)
                    .id("\(coin.id)-\(refreshCount)")
            } else {
                indexContent
            }
        }
        .pageLayout()
        .navigationTitle("Snapshots")
        .task(id: refreshCount) { await indexAction.load { coins = try await client.snapshotCoins() } }
        .onChange(of: selection) { _, id in
            guard let id, let coin = coins.first(where: { $0.id == id }) else { return }
            selectedCoin = coin
            selection = nil
        }
    }

    private var indexContent: some View {
        let visible = SnapshotCoinIndex.matching(coins, query: query, sort: coinSort)
        return VStack(alignment: .leading, spacing: Metrics.gap) {
            SnapshotStatusLine(action: indexAction, showsProgress: false)
            Table(visible, selection: $selection, sortOrder: $sortOrder) {
                TableColumn("Coin", sortUsing: SnapshotCoinOrder(field: .symbol)) { (coin: SnapshotCoin) in
                    Text(coin.symbol).lineLimit(1)
                }.width(min: 80, ideal: 110, max: 160)
                TableColumn("Price", sortUsing: SnapshotCoinOrder(field: .price)) { (coin: SnapshotCoin) in
                    Text(coin.price.map { SnapshotPrice.format($0) } ?? "–")
                        .monospacedDigit().frame(maxWidth: .infinity, alignment: .trailing)
                }.width(min: 90, ideal: 120)
                TableColumn("24-hour (%)", sortUsing: SnapshotCoinOrder(field: .change24h)) { (coin: SnapshotCoin) in
                    SnapshotChangeCell(coin: coin)
                }.width(min: 90, ideal: 120)
                TableColumn("Holdings (units)", sortUsing: SnapshotCoinOrder(field: .holdings)) { (coin: SnapshotCoin) in
                    Text(coin.holdingsUnits.map { CompactNumber.format($0) } ?? "–")
                        .monospacedDigit().frame(maxWidth: .infinity, alignment: .trailing)
                }.width(min: 100, ideal: 130)
                TableColumn("1-day (%)", sortUsing: SnapshotCoinOrder(field: .change1d)) { (coin: SnapshotCoin) in
                    Text(coin.change1DPercent.map { CompactNumber.format($0, signed: true) } ?? "–")
                        .monospacedDigit().frame(maxWidth: .infinity, alignment: .trailing)
                }.width(min: 70, ideal: 90)
                TableColumn("3-day (%)", sortUsing: SnapshotCoinOrder(field: .change3d)) { (coin: SnapshotCoin) in
                    Text(coin.change3DPercent.map { CompactNumber.format($0, signed: true) } ?? "–")
                        .monospacedDigit().frame(maxWidth: .infinity, alignment: .trailing)
                }.width(min: 70, ideal: 90)
                TableColumn("7-day (%)", sortUsing: SnapshotCoinOrder(field: .change7d)) { (coin: SnapshotCoin) in
                    Text(coin.change7DPercent.map { CompactNumber.format($0, signed: true) } ?? "–")
                        .monospacedDigit().frame(maxWidth: .infinity, alignment: .trailing)
                }.width(min: 70, ideal: 90)
                TableColumn("Last Captured", sortUsing: SnapshotCoinOrder(field: .lastCaptured)) { (coin: SnapshotCoin) in
                    Group {
                        if let date = coin.lastCapturedAt {
                            Text(date, format: DisplayTimeZone.dateTimeStyle(offsetSeconds: displayOffset))
                        } else { Text("–").foregroundStyle(.secondary) }
                    }
                    .monospacedDigit().frame(maxWidth: .infinity, alignment: .trailing)
                }.width(min: 120, ideal: 170)
            }
            .rowHover()
            .frame(maxHeight: .infinity)
            .overlay {
                if visible.isEmpty && !indexAction.busy {
                    Text(coins.isEmpty ? "No eligible coins." : "No matches.")
                        .foregroundStyle(.secondary)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }
}

/// 24-hour percent with a subtle boost marker. The marker keeps its width while hidden so rows do not shift.
@MainActor
struct SnapshotChangeCell: View {
    let coin: SnapshotCoin
    @AppStorage(DisplayTimeZone.storageKey) private var displayOffset = DisplayTimeZone.defaultOffsetSeconds

    private var boostHelp: String? {
        guard let until = coin.boostUntil, let interval = coin.boostIntervalSeconds else { return nil }
        return SnapshotBoost.helpText(until: until, intervalSeconds: interval,
                                      timeZone: DisplayTimeZone.timeZone(offsetSeconds: displayOffset))
    }

    var body: some View {
        HStack(spacing: 4) {
            Spacer(minLength: 0)
            Text(coin.change24HPercent.map { CompactNumber.format($0, signed: true) } ?? "–")
                .monospacedDigit()
            Image(systemName: "arrow.up.right")
                .font(.caption2)
                .foregroundStyle(.secondary)
                .frame(width: 10)
                .opacity(boostHelp == nil ? 0 : 1)
                .help(boostHelp ?? "")
        }
        .frame(maxWidth: .infinity, alignment: .trailing)
    }
}

struct SnapshotCoinOrder: SortComparator {
    typealias Compared = SnapshotCoin

    let field: SnapshotCoinSort
    var order: SortOrder = .forward

    func compare(_ lhs: SnapshotCoin, _ rhs: SnapshotCoin) -> ComparisonResult {
        guard lhs.id != rhs.id else { return .orderedSame }
        let sort = SnapshotSortState(field: field, ascending: order == .forward)
        let first = SnapshotCoinIndex.matching([lhs, rhs], query: "", sort: sort).first
        return first?.id == lhs.id ? .orderedAscending : .orderedDescending
    }
}

@MainActor
struct SnapshotStatusLine: View {
    let action: ActionState
    var showsProgress = true

    var body: some View {
        if showsProgress || action.error != nil {
            HStack(spacing: Metrics.gap) {
                if showsProgress { ProgressView().controlSize(.small).opacity(action.busy ? 1 : 0) }
                if let error = action.error {
                    Text(error).foregroundStyle(.red).lineLimit(1).truncationMode(.tail)
                        .help(error).textSelection(.enabled)
                }
                Spacer(minLength: 0)
            }
            .frame(height: 20, alignment: .leading)
        }
    }
}
