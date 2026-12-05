import Charts
import SwiftUI
import TokenwatchCore

private struct LegendFlow: Layout {
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        arrange(subviews, width: proposal.width ?? .infinity).size
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let result = arrange(subviews, width: bounds.width)
        for (index, origin) in result.origins.enumerated() {
            subviews[index].place(at: CGPoint(x: bounds.minX + origin.x, y: bounds.minY + origin.y), proposal: .unspecified)
        }
    }

    private func arrange(_ subviews: Subviews, width: CGFloat) -> (size: CGSize, origins: [CGPoint]) {
        var x: CGFloat = 0, y: CGFloat = 0, rowHeight: CGFloat = 0, usedWidth: CGFloat = 0
        var origins: [CGPoint] = []
        for view in subviews {
            let size = view.sizeThatFits(.unspecified)
            if x > 0 && x + size.width > width {
                x = 0
                y += rowHeight + 4
                rowHeight = 0
            }
            origins.append(CGPoint(x: x, y: y))
            usedWidth = max(usedWidth, x + size.width)
            x += size.width + 8
            rowHeight = max(rowHeight, size.height)
        }
        return (CGSize(width: usedWidth, height: y + rowHeight), origins)
    }
}

private struct CurveLegendItem: View {
    let name: String
    let color: Color
    let visible: Bool
    let toggle: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: toggle) {
            HStack(spacing: 5) {
                Circle().fill(color).frame(width: 8, height: 8)
                Text(name).lineLimit(1)
            }
            .opacity(visible ? 1 : 0.4)
            .padding(.horizontal, 6).padding(.vertical, 4)
            .background(hovering ? Color.primary.opacity(0.1) : .clear, in: RoundedRectangle(cornerRadius: 5))
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .accessibilityLabel("\(name), \(visible ? "shown" : "hidden")")
    }
}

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
    @State private var hidden: Set<String> = []
    @State private var curve: SnapshotCurve?
    @State private var hasSnapshot = false
    @State private var loaded = false
    @State private var initialAction = ActionState()
    @State private var curveAction = ActionState()
    private let utc = TimeZone(secondsFromGMT: 0) ?? .current
    private let colors: [Color] = [.blue, .orange, .green, .purple, .pink, .teal, .red, .indigo, .brown, .cyan]

    private func axisNumber(_ value: Double) -> String { CompactNumber.format(value) }

    /// Entity IDs by latest holding, largest first. The ID breaks ties, so the order and the colors stay stable.
    private func legendOrder(_ points: [SnapshotCurvePoint]) -> [String] {
        var latest: [String: (day: String, units: Double)] = [:]
        for point in points where point.day >= (latest[point.entityId]?.day ?? "") {
            latest[point.entityId] = (point.day, point.balanceUnit)
        }
        return latest.keys.sorted { left, right in
            let (a, b) = (latest[left]?.units ?? 0, latest[right]?.units ?? 0)
            return a == b ? left < right : a > b
        }
    }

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
                VStack(alignment: .leading, spacing: 8) {
                    SnapshotStatusLine(action: curveAction)
                    if let curve, points.isEmpty && !curveAction.busy {
                        Text("No data in range.").foregroundStyle(.secondary)
                    } else if curve != nil {
                        let allPoints = points
                        let ids = legendOrder(allPoints.map(\.point))
                        let names = Dictionary(allPoints.map { ($0.point.entityId, $0.label) }, uniquingKeysWith: { first, _ in first })
                        let range = ids.indices.map { colors[$0 % colors.count] }
                        ScrollView(.vertical) {
                            LegendFlow {
                                ForEach(Array(ids.enumerated()), id: \.element) { index, id in
                                    CurveLegendItem(name: names[id] ?? id, color: range[index], visible: !hidden.contains(id)) {
                                        if hidden.contains(id) { hidden.remove(id) } else { hidden.insert(id) }
                                    }
                                }
                            }.frame(maxWidth: .infinity, alignment: .leading)
                        }.frame(maxHeight: 100)
                        if ids.allSatisfy({ hidden.contains($0) }) {
                            Text("No entities shown.").foregroundStyle(.secondary)
                        }
                        Chart(allPoints.filter { !hidden.contains($0.point.entityId) }) { entry in
                            LineMark(x: .value("Day", entry.date), y: .value("Units", entry.point.balanceUnit),
                                     series: .value("Segment", entry.segment))
                                .foregroundStyle(by: .value("Entity", entry.point.entityId))
                                .lineStyle(StrokeStyle(lineWidth: 1.25))
                            PointMark(x: .value("Day", entry.date), y: .value("Units", entry.point.balanceUnit))
                                .foregroundStyle(by: .value("Entity", entry.point.entityId))
                                .symbolSize(14)
                        }
                        .chartForegroundStyleScale(domain: ids, range: range)
                        .chartLegend(.hidden)
                        .chartYAxisLabel("Units")
                        .chartYAxis {
                            AxisMarks { value in
                                AxisGridLine()
                                AxisValueLabel {
                                    if let amount = value.as(Double.self) { Text(axisNumber(amount)) }
                                }
                            }
                        }
                        .chartXAxis {
                            AxisMarks(values: .automatic) { value in
                                AxisGridLine()
                                AxisValueLabel {
                                    if let date = value.as(Date.self) {
                                        Text(date.formatted(.dateTime.locale(Locale(identifier: "en_US")).month(.abbreviated).day()))
                                    }
                                }
                            }
                        }
                        .environment(\.timeZone, utc)
                        if let curve {
                            let days = curve.days.filter(\.truncated).map(\.day)
                            if !days.isEmpty {
                                Text("Possibly truncated: \(days.joined(separator: ", "))")
                                    .font(.caption).foregroundStyle(.orange)
                            }
                        }
                    }
                }.padding(.bottom, 16).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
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
                    selected = Set(SnapshotSort.rows(rows, .init(field: .units, ascending: false)).prefix(10).map(\.entityId))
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
