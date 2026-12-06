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
                RefreshButton(action: indexAction) { refreshCount += 1 }
            }.frame(minHeight: 28)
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
        return VStack(alignment: .leading, spacing: 8) {
            SnapshotStatusLine(action: indexAction, showsProgress: false)
            SnapshotGridHeader(columns: [
                SnapshotColumn(title: "Coin", field: .symbol, width: SnapshotGrid.coinWidth, alignment: .leading),
                SnapshotColumn(title: "Holdings (units)", field: .holdings, width: SnapshotGrid.holdingsWidth, alignment: .trailing),
                SnapshotColumn(title: "1-day (%)", field: .change1d, width: SnapshotGrid.changeWidth, alignment: .trailing),
                SnapshotColumn(title: "3-day (%)", field: .change3d, width: SnapshotGrid.changeWidth, alignment: .trailing),
                SnapshotColumn(title: "7-day (%)", field: .change7d, width: SnapshotGrid.changeWidth, alignment: .trailing),
                SnapshotColumn(title: "Last Captured", field: .lastCaptured, width: SnapshotGrid.dateWidth, alignment: .trailing),
            ], sort: $coinSort)
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(visible) { coin in
                        CoinRow(coin: coin) { selectedCoin = coin }
                    }
                }.frame(maxWidth: .infinity, alignment: .leading)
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
    let percent: Double?

    var body: some View {
        Text(percent.map { CompactNumber.format($0, signed: true) } ?? "–")
            .monospacedDigit().snapshotColumn(width: SnapshotGrid.changeWidth, alignment: .trailing, sortSlot: true)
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
    /// Sort arrow (8 pt) plus its 4 pt gap.
    static let sortSlot: CGFloat = 12
    static let coinWidth: CGFloat = 120
    static let holdingsWidth: CGFloat = 130
    static let changeWidth: CGFloat = 90
    static let dateWidth: CGFloat = 170
}

private extension View {
    /// `sortSlot` reserves the width of the header's sort arrow inside the column, so right-aligned values end
    /// exactly where the header text ends. Rows pass it; headers draw the arrow in that slot.
    func snapshotColumn(width: CGFloat?, alignment: Alignment, sortSlot: Bool = false) -> some View {
        padding(.trailing, sortSlot ? SnapshotGrid.sortSlot : 0)
            .frame(minWidth: width ?? 0, maxWidth: width ?? .infinity, alignment: alignment)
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
                        .frame(width: SnapshotGrid.sortSlot - 4)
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
                Text(coin.symbol).lineLimit(1).snapshotColumn(width: SnapshotGrid.coinWidth, alignment: .leading)
                Text(coin.holdingsUnits.map { CompactNumber.format($0) } ?? "–").monospacedDigit()
                    .snapshotColumn(width: SnapshotGrid.holdingsWidth, alignment: .trailing, sortSlot: true)
                ChangeCell(percent: coin.change1DPercent)
                ChangeCell(percent: coin.change3DPercent)
                ChangeCell(percent: coin.change7DPercent)
                Group {
                    if let date = coin.lastCapturedAt {
                        Text(date, format: .dateTime)
                    } else { Text("–").foregroundStyle(.secondary) }
                }.snapshotColumn(width: SnapshotGrid.dateWidth, alignment: .trailing, sortSlot: true)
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
