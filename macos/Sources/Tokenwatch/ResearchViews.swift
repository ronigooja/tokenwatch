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

private struct HoverCard: View {
    struct Line: Identifiable {
        let id: String
        let name: String
        let color: Color
        let value: String
    }

    let timestamp: String
    let lines: [Line]

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(timestamp).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
            ForEach(lines) { line in
                HStack(spacing: 6) {
                    Circle().fill(line.color).frame(width: 7, height: 7)
                    Text(line.name).lineLimit(1).frame(maxWidth: 140, alignment: .leading)
                    Spacer(minLength: 8)
                    Text(line.value).monospacedDigit()
                }.font(.caption)
            }
        }
        .padding(Metrics.gap)
        .frame(minWidth: 180)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 6))
        .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color.primary.opacity(0.15)))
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

private func snapshotStamp(_ date: Date, offsetSeconds: Int) -> String {
    date.formatted(DisplayTimeZone.dateTimeStyle(offsetSeconds: offsetSeconds))
}

@MainActor
struct SnapshotCurvesView: View {
    private struct ChartPoint: Identifiable {
        let date: Date
        let point: SnapshotCurvePoint
        let label: String
        let segment: String
        var id: String { "\(point.entityId):\(date.timeIntervalSince1970)" }
    }

    let client: APIClient
    let coin: SnapshotCoin
    @State private var rows: [SnapshotRow] = []
    @State private var selected: Set<String> = []
    @State private var hidden: Set<String> = []
    @State private var curve: SnapshotCurve?
    @State private var hasSnapshot = false
    @State private var loaded = false
    let initialAction: ActionState
    @Binding var curveAction: ActionState
    @AppStorage(DisplayTimeZone.storageKey) private var displayOffset = DisplayTimeZone.defaultOffsetSeconds
    private let colors: [Color] = [.blue, .orange, .green, .purple, .pink, .teal, .red, .indigo, .brown, .cyan]

    @State private var hoverAt: Date?
    @State private var hoverX: CGFloat = 0

    private func axisNumber(_ value: Double) -> String { CompactNumber.format(value) }

    private var snapshotTimes: [Date] { curve?.snapshots.map(\.at).sorted() ?? [] }

    private var showsHours: Bool {
        guard let first = snapshotTimes.first, let last = snapshotTimes.last else { return false }
        return last.timeIntervalSince(first) < 3 * 86400
    }

    private var axisStyle: Date.FormatStyle {
        var style = DisplayTimeZone.dateTimeStyle(offsetSeconds: displayOffset)
            .locale(Locale(identifier: "en_US")).month(.abbreviated).day()
        if showsHours { style = style.hour() }
        return style
    }

    private func nearestSnapshot(_ date: Date?, among times: [Date]) -> Date? {
        guard let date else { return nil }
        return times.min { abs($0.timeIntervalSince(date)) < abs($1.timeIntervalSince(date)) }
    }

    private func hoverLines(at date: Date, shown: [ChartPoint], ids: [String], range: [Color]) -> [HoverCard.Line] {
        let values = Dictionary(shown.filter { $0.date == date }.map { ($0.point.entityId, $0) },
                                uniquingKeysWith: { first, _ in first })
        return ids.enumerated().compactMap { index, id in
            values[id].map { HoverCard.Line(id: id, name: $0.label, color: range[index],
                                            value: CompactNumber.format($0.point.balanceUnit)) }
        }
    }

    private func legendOrder(_ points: [SnapshotCurvePoint]) -> [String] {
        var latest: [String: (at: Date, units: Double)] = [:]
        for point in points where point.at >= (latest[point.entityId]?.at ?? .distantPast) {
            latest[point.entityId] = (point.at, point.balanceUnit)
        }
        return latest.keys.sorted { left, right in
            let (a, b) = (latest[left]?.units ?? 0, latest[right]?.units ?? 0)
            return a == b ? left < right : a > b
        }
    }

    private var points: [ChartPoint] {
        guard let curve else { return [] }
        let names = Dictionary(rows.map { ($0.entityId, $0.entityName ?? $0.entityId) }, uniquingKeysWith: { first, _ in first })
        let positions = Dictionary(snapshotTimes.enumerated().map { ($0.element, $0.offset) }, uniquingKeysWith: { first, _ in first })
        return curve.series.keys.sorted().flatMap { id -> [ChartPoint] in
            var previous: Int?
            var segment = 0
            return (curve.series[id] ?? []).sorted { $0.at < $1.at }.compactMap { point in
                guard let index = positions[point.at] else { return nil }
                if let previous, index != previous + 1 { segment += 1 }
                previous = index
                return ChartPoint(date: point.at, point: point, label: names[id] ?? point.entityName ?? id,
                                  segment: "\(id):\(segment)")
            }
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Metrics.gap) {
            SnapshotStatusLine(action: initialAction, showsProgress: false)
            if loaded && !hasSnapshot {
                Text("No snapshots.").foregroundStyle(.secondary)
            } else if loaded {
                VStack(alignment: .leading, spacing: Metrics.gap) {
                    SnapshotStatusLine(action: curveAction, showsProgress: false)
                    if let curve, points.isEmpty && !curveAction.busy {
                        Text("No data in range.").foregroundStyle(.secondary)
                    } else if curve != nil {
                        let allPoints = points
                        let ids = legendOrder(allPoints.map(\.point))
                        let names = Dictionary(allPoints.map { ($0.point.entityId, $0.label) }, uniquingKeysWith: { first, _ in first })
                        let range = ids.indices.map { colors[$0 % colors.count] }
                        LegendFlow {
                            ForEach(Array(ids.enumerated()), id: \.element) { index, id in
                                CurveLegendItem(name: names[id] ?? id, color: range[index], visible: !hidden.contains(id)) {
                                    if hidden.contains(id) { hidden.remove(id) } else { hidden.insert(id) }
                                }
                            }
                        }.frame(maxWidth: .infinity, alignment: .leading).fixedSize(horizontal: false, vertical: true)
                        if ids.allSatisfy({ hidden.contains($0) }) {
                            Text("No entities shown.").foregroundStyle(.secondary)
                        }
                        let shown = allPoints.filter { !hidden.contains($0.point.entityId) }
                        Chart {
                            ForEach(shown) { entry in
                                LineMark(x: .value("Time", entry.date), y: .value("Units", entry.point.balanceUnit),
                                         series: .value("Segment", entry.segment))
                                    .foregroundStyle(by: .value("Entity", entry.point.entityId))
                                    .lineStyle(StrokeStyle(lineWidth: 1.25))
                                PointMark(x: .value("Time", entry.date), y: .value("Units", entry.point.balanceUnit))
                                    .foregroundStyle(by: .value("Entity", entry.point.entityId))
                                    .symbolSize(hoverAt == entry.date ? 40 : 14)
                            }
                            if let hoverAt {
                                RuleMark(x: .value("Time", hoverAt))
                                    .foregroundStyle(.secondary.opacity(0.5))
                                    .lineStyle(StrokeStyle(lineWidth: 1, dash: [3, 3]))
                            }
                        }
                        .chartForegroundStyleScale(domain: ids, range: range)
                        .chartOverlay { proxy in
                            GeometryReader { geometry in
                                Rectangle().fill(.clear).contentShape(Rectangle())
                                    .onContinuousHover { phase in
                                        switch phase {
                                        case .active(let location):
                                            let origin = geometry[proxy.plotFrame!].origin
                                            hoverAt = nearestSnapshot(proxy.value(atX: location.x - origin.x, as: Date.self),
                                                                      among: snapshotTimes)
                                            hoverX = location.x
                                        case .ended:
                                            hoverAt = nil
                                        }
                                    }
                                if let hoverAt {
                                    HoverCard(timestamp: snapshotStamp(hoverAt, offsetSeconds: displayOffset),
                                              lines: hoverLines(at: hoverAt, shown: shown, ids: ids, range: range))
                                        .fixedSize()
                                        .offset(x: min(max(hoverX + 12, 0), max(geometry.size.width - 240, 0)), y: 4)
                                        .allowsHitTesting(false)
                                }
                            }
                        }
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
                                        Text(date.formatted(axisStyle))
                                    }
                                }
                            }
                        }
                        .environment(\.timeZone, DisplayTimeZone.timeZone(offsetSeconds: displayOffset))
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                        if let curve {
                            let truncated = curve.snapshots.filter(\.truncated).map { snapshotStamp($0.at, offsetSeconds: displayOffset) }
                            if !truncated.isEmpty {
                                Text("Possibly truncated: \(truncated.joined(separator: ", "))")
                                    .font(.caption).foregroundStyle(.orange)
                            }
                        }
                    }
                }.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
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
