import SwiftUI
import TokenwatchCore

@MainActor
struct SnapshotsView: View {
    let client: APIClient
    @State private var coins: [SnapshotCoin] = []
    @State private var coinSort = SnapshotSortState(field: SnapshotCoinSort.symbol)
    @State private var query = ""
    @State private var indexAction = ActionState()
    @State private var refreshCount = 0
    @State private var selectedCoin: SnapshotCoin?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                if let coin = selectedCoin {
                    Button { selectedCoin = nil } label: { Label("Back", systemImage: "chevron.left") }
                        .keyboardShortcut(.cancelAction)
                    Text(coin.symbol).font(.headline).lineLimit(1)
                } else {
                    TextField("Search symbol", text: $query).frame(maxWidth: 260, alignment: .leading)
                }
                Spacer()
                Button { refreshCount += 1 } label: {
                    ZStack {
                        Image(systemName: "arrow.clockwise").opacity(indexAction.busy ? 0 : 1)
                        if indexAction.busy { ProgressView().controlSize(.small) }
                    }.frame(width: 16, height: 16)
                }.help("Refresh").accessibilityLabel("Refresh").disabled(indexAction.busy)
            }.frame(height: 28)
            if let coin = selectedCoin {
                SnapshotCurvesView(client: client, coin: coin).id("\(coin.id)-\(refreshCount)")
            } else {
                indexContent
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .navigationTitle("Snapshots")
        .task(id: refreshCount) { await indexAction.load { coins = try await client.snapshotCoins() } }
    }

    private var indexContent: some View {
        let visible = SnapshotCoinIndex.matching(coins, query: query, sort: coinSort)
        let holdingsScale = SnapshotColumnScale.select(coins.map(\.holdingsUnits))
        let dayScale = SnapshotColumnScale.select(coins.map(\.change1DUnits))
        let threeDayScale = SnapshotColumnScale.select(coins.map(\.change3DUnits))
        let sevenDayScale = SnapshotColumnScale.select(coins.map(\.change7DUnits))
        return VStack(alignment: .leading, spacing: 8) {
            SnapshotStatusLine(action: indexAction, showsProgress: false)
            SnapshotGridHeader(columns: [
                SnapshotColumn(title: "Coin", field: .symbol, width: nil, alignment: .leading),
                SnapshotColumn(title: "Holdings (\(holdingsScale.unitLabel))", field: .holdings, width: SnapshotGrid.holdingsWidth, alignment: .trailing),
                SnapshotColumn(title: "1-day (\(dayScale.unitLabel), %)", field: .change1d, width: SnapshotGrid.changeWidth, alignment: .trailing),
                SnapshotColumn(title: "3-day (\(threeDayScale.unitLabel), %)", field: .change3d, width: SnapshotGrid.changeWidth, alignment: .trailing),
                SnapshotColumn(title: "7-day (\(sevenDayScale.unitLabel), %)", field: .change7d, width: SnapshotGrid.changeWidth, alignment: .trailing),
                SnapshotColumn(title: "Last Captured", field: .lastCaptured, width: SnapshotGrid.dateWidth, alignment: .trailing),
            ], sort: $coinSort)
            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(visible) { coin in
                        CoinRow(coin: coin, holdingsScale: holdingsScale, dayScale: dayScale,
                                threeDayScale: threeDayScale, sevenDayScale: sevenDayScale) { selectedCoin = coin }
                    }
                }
            }.overlay(alignment: .topLeading) {
                if visible.isEmpty && !indexAction.busy {
                    Text(coins.isEmpty ? "No eligible coins." : "No matches.")
                        .foregroundStyle(.secondary).padding(.horizontal, SnapshotGrid.inset).padding(.top, 6)
                }
            }
        }
    }
}

private struct ChangeCell: View {
    let units: Double?
    let percent: Double?
    let scale: SnapshotColumnScale

    var body: some View {
        VStack(alignment: .trailing, spacing: 0) {
            Text(scale.format(units, signed: true))
            Text(SnapshotColumnScale.raw.format(percent, signed: true))
                .font(.caption).foregroundStyle(.secondary)
        }.monospacedDigit().snapshotColumn(width: SnapshotGrid.changeWidth, alignment: .trailing)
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
    static let dateWidth: CGFloat = 260
    static let holdingsWidth: CGFloat = 130
    static let changeWidth: CGFloat = 130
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
    let holdingsScale: SnapshotColumnScale
    let dayScale: SnapshotColumnScale
    let threeDayScale: SnapshotColumnScale
    let sevenDayScale: SnapshotColumnScale
    let open: () -> Void

    var body: some View {
        Button(action: open) {
            HStack(spacing: 0) {
                Text(coin.symbol).snapshotColumn(width: nil, alignment: .leading)
                Text(holdingsScale.format(coin.holdingsUnits)).monospacedDigit()
                    .snapshotColumn(width: SnapshotGrid.holdingsWidth, alignment: .trailing)
                ChangeCell(units: coin.change1DUnits, percent: coin.change1DPercent, scale: dayScale)
                ChangeCell(units: coin.change3DUnits, percent: coin.change3DPercent, scale: threeDayScale)
                ChangeCell(units: coin.change7DUnits, percent: coin.change7DPercent, scale: sevenDayScale)
                Group {
                    if let date = coin.lastCapturedAt {
                        Text(date, format: .dateTime)
                    } else { Text("–").foregroundStyle(.secondary) }
                }.snapshotColumn(width: SnapshotGrid.dateWidth, alignment: .trailing)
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
