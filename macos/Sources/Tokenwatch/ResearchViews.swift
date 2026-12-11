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

private struct LegendHeightKey: PreferenceKey {
    static let defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = max(value, nextValue()) }
}

private struct CurveLegendItem: View {
    let name: String
    let color: Color
    let visible: Bool
    let toggle: () -> Void
    let addRule: () -> Void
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
        .contextMenu {
            Button("Add rule for this entity…", action: addRule)
        }
        .accessibilityLabel("\(name), \(visible ? "shown" : "hidden")")
    }
}

extension CurveGranularity {
    var title: String {
        switch self {
        case .snapshot: "Snapshot"
        case .day: "Day"
        case .week: "Week"
        case .month: "Month"
        }
    }
}

private func snapshotStamp(_ date: Date, offsetSeconds: Int) -> String {
    date.formatted(DisplayTimeZone.dateTimeStyle(offsetSeconds: offsetSeconds))
}

@MainActor
struct SnapshotCurvesView: View {
    private struct ChartPoint: Identifiable {
        let entityId: String
        let date: Date
        let value: Double
        let label: String
        let segment: String
        var id: String { "\(entityId):\(date.timeIntervalSince1970)" }
    }

    /// Identifies one curve request. Changing any field refetches.
    private struct CurveRequest: Equatable {
        let granularity: CurveGranularity
        let utcOffsetSeconds: Int
        let loaded: Bool
    }

    let client: APIClient
    let coin: SnapshotCoin
    @Binding var granularity: CurveGranularity
    /// Entities more than this many times the next-largest maximum start hidden.
    private static let outlierRatio = 10.0
    /// Height cap for the legend, about three rows; longer legends scroll.
    private static let legendMaxHeight: CGFloat = 84
    @State private var legendHeight: CGFloat = 0
    @State private var hidden: Set<String> = []
    @State private var autoHidden: Set<String> = []
    @State private var curve: SnapshotCurve?
    @State private var plot: [ChartPoint] = []
    @State private var hoverTimes: [Date] = []
    @State private var scrollX = Date()
    @State private var visibleSeconds: TimeInterval?
    @State private var hasSnapshot = false
    @State private var loaded = false
    @State private var ruleAction = ActionState()
    @State private var rulePreset: RulePresetRequest?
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
            .locale(Locale(identifier: "en_US"))
        switch granularity {
        case .snapshot:
            style = style.month(.abbreviated).day()
            if showsHours { style = style.hour() }
        case .day, .week:
            style = style.month(.abbreviated).day()
        case .month:
            style = style.month(.abbreviated).year()
        }
        return style
    }

    private func nearestTime(_ date: Date?, among times: [Date]) -> Date? {
        guard let date else { return nil }
        return times.min { abs($0.timeIntervalSince(date)) < abs($1.timeIntervalSince(date)) }
    }

    private func hoverLines(at date: Date, shown: [ChartPoint], ids: [String], range: [Color]) -> [HoverCard.Line] {
        let values = Dictionary(shown.filter { $0.date == date }.map { ($0.entityId, $0) },
                                uniquingKeysWith: { first, _ in first })
        return ids.enumerated().compactMap { index, id in
            values[id].map { HoverCard.Line(id: id, name: $0.label, color: range[index],
                                            value: CompactNumber.format($0.value)) }
        }
    }

    private func legendOrder(_ series: [String: [SnapshotCurvePoint]]) -> [String] {
        let latest = series.mapValues { points in points.max { $0.at < $1.at }?.balanceUnit }
        return series.keys.sorted { left, right in
            switch (latest[left] ?? nil, latest[right] ?? nil) {
            case let (a?, b?): return a == b ? left < right : a > b
            case (_?, nil): return true
            case (nil, _?): return false
            case (nil, nil): return left < right
            }
        }
    }

    private func buildPlot(_ result: SnapshotCurve, granularity: CurveGranularity, utcOffsetSeconds: Int) -> [ChartPoint] {
        let times = result.snapshots.map(\.at).sorted()
        return result.series.keys.sorted().flatMap { id -> [ChartPoint] in
            let label = result.series[id]?.compactMap(\.entityName).first ?? id
            let sorted = (result.series[id] ?? []).sorted { $0.at < $1.at }
            let segments = CurveSegments.segments(for: sorted.map(\.at), granularity: granularity, snapshotTimes: times,
                                                  utcOffsetSeconds: utcOffsetSeconds)
            return zip(sorted, segments).compactMap { point, segment in
                guard let segment else { return nil }
                return ChartPoint(entityId: id, date: point.at, value: point.balanceUnit, label: label,
                                  segment: "\(id):\(segment)")
            }
        }
    }

    /// Resolves this snapshot coin's pricing ID to rule coin IDs by fetching `/coins`; shows an error when none match.
    private func addRule(entityId: String, entityName: String?) {
        ruleAction.run {
            let coins = try await client.coins()
            let coinIds = CoinResolution.coinIds(pricingId: coin.id, coins: coins)
            guard let preset = RulePreset.balanceDiff(coinIds: coinIds, entityId: entityId, coinSymbol: coin.symbol,
                                                      entityName: entityName) else {
                throw InputError("No coin matches this snapshot coin.")
            }
            rulePreset = RulePresetRequest(preset: preset)
        }
    }

    private func loadCurve(_ request: CurveRequest) async {
        let action = ActionState()
        curveAction = action
        await action.load {
            let start = request.granularity == .snapshot ? CurveQuery.snapshotStart(now: Date()) : nil
            let result = try await client.snapshotCurve(coinID: coin.id, start: start, granularity: request.granularity,
                                                        utcOffsetSeconds: request.utcOffsetSeconds)
            try Task.checkCancellation()
            let points = buildPlot(result, granularity: request.granularity, utcOffsetSeconds: request.utcOffsetSeconds)
            var maxByEntity: [String: Double] = [:]
            for point in points {
                maxByEntity[point.entityId] = max(maxByEntity[point.entityId] ?? 0, point.value)
            }
            autoHidden = CurveOutliers.hiddenIds(maxByEntity: maxByEntity, ratio: Self.outlierRatio)
            hidden = autoHidden.union(legendOrder(result.series).dropFirst(10))
            curve = result
            plot = points
            hoverTimes = Set(plot.map(\.date)).sorted()
            hoverAt = nil
            let window = CurveWindow.make(granularity: request.granularity, times: hoverTimes, now: Date())
            visibleSeconds = window.length
            scrollX = window.scrollStart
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
                    SnapshotStatusLine(action: ruleAction, showsProgress: false)
                    if let curve {
                        if plot.isEmpty && !curveAction.busy {
                            Text("No data in range.").foregroundStyle(.secondary)
                        } else {
                            let ids = legendOrder(curve.series)
                            let names = curve.series.compactMapValues { $0.compactMap(\.entityName).first }
                            let range = ids.indices.map { colors[$0 % colors.count] }
                            let hiddenIds = hidden.intersection(ids)
                            let hiddenOutliers = autoHidden.intersection(hiddenIds).count
                            if !hiddenIds.isEmpty {
                                Text(hiddenOutliers > 0
                                     ? "\(hiddenIds.count) hidden: \(hiddenOutliers) far above the others, \(hiddenIds.count - hiddenOutliers) others"
                                     : "\(hiddenIds.count) hidden")
                                .font(.caption).foregroundStyle(.secondary)
                            }
                            ScrollView(.vertical) {
                                LegendFlow {
                                    ForEach(Array(ids.enumerated()), id: \.element) { index, id in
                                        CurveLegendItem(name: names[id] ?? id, color: range[index], visible: !hidden.contains(id), toggle: {
                                            if hidden.contains(id) { hidden.remove(id) } else { hidden.insert(id) }
                                        }, addRule: { addRule(entityId: id, entityName: names[id]) })
                                    }
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .background(GeometryReader { proxy in
                                    Color.clear.preference(key: LegendHeightKey.self, value: proxy.size.height)
                                })
                            }
                            .onPreferenceChange(LegendHeightKey.self) { legendHeight = $0 }
                            .frame(maxWidth: .infinity, alignment: .topLeading)
                            .frame(height: min(legendHeight, Self.legendMaxHeight))
                            if ids.allSatisfy({ hidden.contains($0) }) {
                                Text("No entities shown.").foregroundStyle(.secondary)
                            }
                            let shown = plot.filter { !hidden.contains($0.entityId) }
                            Chart {
                                ForEach(shown) { entry in
                                    LineMark(x: .value("Time", entry.date), y: .value("Units", entry.value),
                                             series: .value("Segment", entry.segment))
                                        .foregroundStyle(by: .value("Entity", entry.entityId))
                                        .lineStyle(StrokeStyle(lineWidth: 1.25))
                                    PointMark(x: .value("Time", entry.date), y: .value("Units", entry.value))
                                        .foregroundStyle(by: .value("Entity", entry.entityId))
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
                                                hoverAt = nearestTime(proxy.value(atX: location.x - origin.x, as: Date.self),
                                                                      among: hoverTimes)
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
                            .chartScrollableAxes(.horizontal)
                            .chartXVisibleDomain(length: visibleSeconds ?? granularity.visibleSeconds)
                            .chartScrollPosition(x: $scrollX)
                            .environment(\.timeZone, DisplayTimeZone.timeZone(offsetSeconds: displayOffset))
                            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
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
                try Task.checkCancellation()
                hasSnapshot = !snapshots.isEmpty
                loaded = true
            }
        }
        .task(id: CurveRequest(granularity: granularity, utcOffsetSeconds: displayOffset, loaded: loaded)) {
            guard loaded, hasSnapshot else { return }
            await loadCurve(CurveRequest(granularity: granularity, utcOffsetSeconds: displayOffset, loaded: loaded))
        }
        .sheet(item: $rulePreset) { request in
            RuleForm(client: client, rule: nil, preset: request.preset) { _ in rulePreset = nil }
        }
    }
}
