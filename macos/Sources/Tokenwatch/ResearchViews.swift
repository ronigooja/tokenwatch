import Charts
import SwiftUI
import TokenwatchCore

@MainActor
struct SnapshotCurvesView: View {
    private struct ChartPoint: Identifiable {
        let date: Date
        let point: SnapshotCurvePoint
        let label: String
        let segment: String
        var id: String { "\(point.entityId):\(point.day)" }
    }

    let client: APIClient
    let coin: SnapshotCoin
    @State private var rows: [SnapshotRow] = []
    @State private var selected: Set<String> = []
    @State private var curve: SnapshotCurve?
    @State private var hasSnapshot = false
    @State private var loaded = false
    @State private var initialAction = ActionState()
    @State private var curveAction = ActionState()
    private let utc = TimeZone(secondsFromGMT: 0) ?? .current

    private var points: [ChartPoint] {
        guard let curve else { return [] }
        let names = Dictionary(rows.map { ($0.entityId, $0.entityName ?? $0.entityId) }, uniquingKeysWith: { first, _ in first })
        let days = curve.days.map(\.day).sorted()
        let positions = Dictionary(days.enumerated().map { ($0.element, $0.offset) }, uniquingKeysWith: { first, _ in first })
        return curve.series.keys.sorted().flatMap { id -> [ChartPoint] in
            var previous: Int?
            var previousDate: Date?
            var segment = 0
            return (curve.series[id] ?? []).sorted { $0.day < $1.day }.compactMap { point in
                guard let date = WireDate.parse(point.day + "T00:00:00Z"), let index = positions[point.day] else { return nil }
                if let previous, let previousDate, index != previous + 1 || date.timeIntervalSince(previousDate) > 86400 { segment += 1 }
                previous = index
                previousDate = date
                return ChartPoint(date: date, point: point, label: names[id] ?? point.entityName ?? id,
                                  segment: "\(id):\(segment)")
            }
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            SnapshotStatusLine(action: initialAction)
            if loaded && !hasSnapshot {
                Text("No snapshots.").foregroundStyle(.secondary)
            } else if loaded {
                HStack(alignment: .top, spacing: 12) {
                    ScrollView {
                        LazyVStack(alignment: .leading) {
                            ForEach(SnapshotSort.rows(rows, .init(field: .usd, ascending: false))) { row in
                                Toggle(isOn: Binding(get: { selected.contains(row.entityId) }, set: { on in
                                    if on { if selected.count < 100 { selected.insert(row.entityId) } }
                                    else { selected.remove(row.entityId) }
                                })) {
                                    VStack(alignment: .leading) {
                                        Text(row.entityName ?? row.entityId)
                                        if let type = row.entityType { Text(type).font(.caption).foregroundStyle(.secondary) }
                                    }
                                }.toggleStyle(.checkbox).disabled(!selected.contains(row.entityId) && selected.count >= 100)
                            }
                        }
                    }.frame(width: 220)
                    VStack(alignment: .leading) {
                        SnapshotStatusLine(action: curveAction)
                        if selected.isEmpty {
                            Text("No entities selected.").foregroundStyle(.secondary)
                        } else if let curve, points.isEmpty && !curveAction.busy {
                            Text("No data in range.").foregroundStyle(.secondary)
                        } else if curve != nil {
                            Chart(points) { entry in
                                LineMark(x: .value("Day", entry.date), y: .value("Balance", entry.point.balanceUnit),
                                         series: .value("Segment", entry.segment))
                                    .foregroundStyle(by: .value("Entity", entry.label))
                                PointMark(x: .value("Day", entry.date), y: .value("Balance", entry.point.balanceUnit))
                                    .foregroundStyle(by: .value("Entity", entry.label))
                            }.environment(\.timeZone, utc)
                            if let curve {
                                let days = curve.days.filter(\.truncated).map(\.day)
                                if !days.isEmpty {
                                    Text("Possibly truncated: \(days.joined(separator: ", "))")
                                        .font(.caption).foregroundStyle(.orange)
                                }
                            }
                        }
                        Spacer(minLength: 0)
                    }.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                }
            }
        }
        .task {
            guard !loaded else { return }
            await initialAction.load {
                let snapshots = try await client.snapshots(coinID: coin.id, page: Page(limit: 1, offset: 0))
                if let snapshot = snapshots.first {
                    let detail = try await client.snapshot(snapshot.id)
                    try Task.checkCancellation()
                    rows = detail.rows
                    selected = Set(SnapshotSort.rows(rows, .init(field: .usd, ascending: false)).prefix(5).map(\.entityId))
                    hasSnapshot = true
                }
                loaded = true
            }
        }
        .task(id: selected.sorted()) {
            let ids = selected.sorted()
            curve = nil
            guard !ids.isEmpty else { return }
            let action = ActionState()
            curveAction = action
            await action.load {
                let result = try await client.snapshotCurve(coinID: coin.id, entityIDs: ids)
                try Task.checkCancellation()
                curve = result
            }
        }
    }
}
