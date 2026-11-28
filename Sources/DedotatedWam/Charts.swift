import SwiftUI

/// One line (or one layer of a stack) on a `TimeChart`. `values` lines up with the chart's dates;
/// nil is a gap, where the Mac had nothing to report.
struct ChartSeries: Identifiable {
    var id: String
    var name: String
    var color: Color
    var values: [Double?]
}

/// A stretch of time to shade behind the lines, such as a spell of throttling.
struct ChartBand: Identifiable {
    var id = UUID()
    var start: Date
    /// Nil means "still going": the band runs to the right edge.
    var end: Date?
    var color: Color
}

/// A chart of values over time, newest on the right, drawn by hand so the app needs no chart
/// framework. Lines by default; `stacked` piles the series on top of each other as filled layers.
struct TimeChart: View {
    var dates: [Date]
    var series: [ChartSeries]
    /// How much time the chart spans, ending at `end`.
    var window: TimeInterval
    var end: Date
    var stacked = false
    var bands: [ChartBand] = []
    /// Bottom of the scale. The top is the next round number above the data unless `top` is set.
    var floor: Double = 0
    var top: Double?
    /// Turns a value on the scale into its label, for example "40%" or "62°".
    var label: (Double) -> String

    /// Room on the left for the scale's labels.
    var leftInset: CGFloat = 38
    private static let bottomInset: CGFloat = 16

    var body: some View {
        Canvas { context, size in
            let plot = CGRect(
                x: leftInset, y: 5,
                width: max(1, size.width - leftInset - 6),
                height: max(1, size.height - Self.bottomInset - 5)
            )
            let ceiling = scaleTop
            let start = end.addingTimeInterval(-window)

            func x(_ date: Date) -> CGFloat {
                plot.minX + plot.width * CGFloat(min(1, max(0, date.timeIntervalSince(start) / max(1, window))))
            }
            func y(_ value: Double) -> CGFloat {
                plot.maxY - plot.height * CGFloat(min(1, max(0, (value - floor) / max(0.0001, ceiling - floor))))
            }

            // Shaded spells first, so everything else sits on top of them.
            for band in bands {
                let left = x(max(band.start, start)), right = x(band.end ?? end)
                guard right > left else { continue }
                context.fill(Path(CGRect(x: left, y: plot.minY, width: right - left, height: plot.height)), with: .color(band.color.opacity(0.16)))
            }

            // Scale lines and their labels.
            for step in 0...4 {
                let value = floor + (ceiling - floor) * Double(step) / 4
                var line = Path()
                line.move(to: CGPoint(x: plot.minX, y: y(value)))
                line.addLine(to: CGPoint(x: plot.maxX, y: y(value)))
                context.stroke(line, with: .color(.primary.opacity(step == 0 ? 0.18 : 0.07)), lineWidth: 1)
                context.draw(
                    Text(label(value)).font(.system(size: 9).monospacedDigit()).foregroundColor(.secondary),
                    at: CGPoint(x: plot.minX - 5, y: y(value)), anchor: .trailing
                )
            }
            for (fraction, anchor) in [(0.0, UnitPoint.topLeading), (0.5, .top), (1.0, .topTrailing)] {
                context.draw(
                    Text(Self.ago(window * (1 - fraction))).font(.system(size: 9)).foregroundColor(.secondary),
                    at: CGPoint(x: plot.minX + plot.width * CGFloat(fraction), y: plot.maxY + 3), anchor: anchor
                )
            }

            guard dates.count > 1 else { return }
            let visible = dates.indices.filter { dates[$0] >= start && dates[$0] <= end.addingTimeInterval(1) }
            guard visible.count > 1 else { return }

            if stacked {
                var base = [Double](repeating: 0, count: dates.count)
                for layer in series {
                    var top = base
                    for index in visible { top[index] += max(0, layer.values[safe: index].flatMap { $0 } ?? 0) }
                    var area = Path()
                    area.move(to: CGPoint(x: x(dates[visible[0]]), y: y(floor + base[visible[0]])))
                    for index in visible { area.addLine(to: CGPoint(x: x(dates[index]), y: y(floor + top[index]))) }
                    for index in visible.reversed() { area.addLine(to: CGPoint(x: x(dates[index]), y: y(floor + base[index]))) }
                    area.closeSubpath()
                    context.fill(area, with: .color(layer.color.opacity(0.72)))
                    base = top
                }
            } else {
                for line in series {
                    var path = Path()
                    var drawing = false
                    for index in visible {
                        guard let value = line.values[safe: index].flatMap({ $0 }) else { drawing = false; continue }
                        let point = CGPoint(x: x(dates[index]), y: y(value))
                        if drawing { path.addLine(to: point) } else { path.move(to: point); drawing = true }
                    }
                    context.stroke(path, with: .color(line.color), style: StrokeStyle(lineWidth: 1.6, lineCap: .round, lineJoin: .round))
                }
            }
        }
        .accessibilityHidden(true)
    }

    /// The next round number above the biggest value (or the tallest stack) on show.
    private var scaleTop: Double {
        if let top { return top }
        var highest = floor
        if stacked {
            for index in dates.indices {
                highest = max(highest, floor + series.reduce(0) { $0 + max(0, $1.values[safe: index].flatMap { $0 } ?? 0) })
            }
        } else {
            for line in series { for case let value? in line.values { highest = max(highest, value) } }
        }
        return Self.roundUp(max(highest, floor + 1), above: floor)
    }

    /// 37 becomes 40, 212 becomes 250, 1.3 becomes 2: a top that divides into four tidy steps.
    static func roundUp(_ value: Double, above floor: Double = 0) -> Double {
        let span = value - floor
        guard span > 0 else { return floor + 1 }
        let magnitude = pow(10, Foundation.floor(log10(span)))
        for multiple in [1.0, 2, 2.5, 4, 5, 8, 10] where span <= multiple * magnitude {
            return floor + multiple * magnitude
        }
        return floor + 10 * magnitude
    }

    private static func ago(_ seconds: TimeInterval) -> String {
        if seconds < 1 { return "now" }
        if seconds < 90 { return "\(Int(seconds.rounded())) s ago" }
        return "\(Int((seconds / 60).rounded())) min ago"
    }
}

/// The key under a chart: a dot, a name and the latest value for each series.
struct ChartLegend: View {
    var items: [(id: String, name: String, color: Color, value: String)]

    var body: some View {
        // Two columns keep long app names readable without making the key taller than the chart.
        let columns = [GridItem(.flexible(), spacing: 18, alignment: .leading), GridItem(.flexible(), alignment: .leading)]
        LazyVGrid(columns: columns, alignment: .leading, spacing: 4) {
            ForEach(items, id: \.id) { item in
                HStack(spacing: 6) {
                    RoundedRectangle(cornerRadius: 2).fill(item.color).frame(width: 8, height: 8)
                    Text(item.name).font(.system(size: 11)).lineLimit(1).truncationMode(.middle)
                    Spacer(minLength: 4)
                    Text(item.value).font(.system(size: 11, weight: .medium).monospacedDigit()).foregroundStyle(.secondary)
                }
            }
        }
    }
}

extension Array {
    subscript(safe index: Int) -> Element? { indices.contains(index) ? self[index] : nil }
}
