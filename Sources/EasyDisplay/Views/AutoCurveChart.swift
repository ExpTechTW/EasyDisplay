import Charts
import SwiftUI

/// Boosted auto-brightness on one chart: the default curve, the curve the user's choices have bent it into, the
/// choices themselves, and where the display is now.
struct AutoCurveChart: View {
    let curve: AutoBrightnessCurve
    let display: BuiltInDisplay?

    /// From a little under darkness, which leaves room for its label, to 20,000 lux.
    private static let range = 0.5...20_000.0
    /// log10(lux).
    private static let samples = Array(stride(from: log10(range.lowerBound), through: log10(range.upperBound), by: 0.05))

    var body: some View {
        let standard = L("curve.default"), learned = L("curve.learned")
        Chart {
            ForEach(Self.samples, id: \.self) { x in
                LineMark(x: .value("lux", pow(10, x)), y: .value("nit", AmbientLight.nits(atLog10Lux: x)), series: .value("curve", standard))
                    .foregroundStyle(by: .value("curve", standard))
                    .lineStyle(StrokeStyle(lineWidth: 1.5, dash: [4, 3]))
                LineMark(x: .value("lux", pow(10, x)), y: .value("nit", curve.nits(atLog10Lux: x)), series: .value("curve", learned))
                    .foregroundStyle(by: .value("curve", learned))
                    .lineStyle(StrokeStyle(lineWidth: 2, lineCap: .round, lineJoin: .round))
            }
            ForEach(curve.points, id: \.date) { point in
                PointMark(x: .value("lux", max(point.lux, AmbientLight.darkness)), y: .value("nit", point.nits)).foregroundStyle(.tint).symbolSize(36)
            }
        }
        .chartForegroundStyleScale([standard: Color.secondary.opacity(0.6), learned: Color.accentColor])
        .chartLegend(position: .top, alignment: .leading)
        .chartXScale(domain: Self.range, type: .log)
        .chartYScale(domain: 0...BuiltInDisplay.maxBoostNits)
        .chartXAxis {
            AxisMarks(values: [1, 10, 100, 1000, 10000]) { value in
                AxisGridLine(stroke: StrokeStyle(lineWidth: 0.5))
                AxisValueLabel(anchor: .top, collisionResolution: .disabled) { Text(verbatim: "\(value.as(Int.self) ?? 0) lux").fixedSize() }
            }
        }
        .chartYAxis {
            AxisMarks(position: .trailing, values: [0, 500, 1000]) { value in
                AxisGridLine(stroke: StrokeStyle(lineWidth: 0.5))
                AxisValueLabel { Text(verbatim: "\(value.as(Int.self) ?? 0) nit") }
            }
        }
        .chartOverlay { proxy in
            if let display { Now(display: display, proxy: proxy) }
        }
        .frame(height: 180)
        .accessibilityLabel(L("settings.boost_auto"))
    }
}

/// The light level followed now and the brightness it gives, over the chart, so it moves without redrawing it.
private struct Now: View {
    let display: BuiltInDisplay
    let proxy: ChartProxy

    var body: some View {
        if display.boost == .on, display.followsAmbient, let lux = display.lux {
            GeometryReader { geometry in
                if let plot = proxy.plotFrame.map({ geometry[$0] }), let x = proxy.position(forX: max(lux, AmbientLight.darkness)) {
                    Rectangle().fill(.secondary).frame(width: 1, height: plot.height).position(x: plot.minX + x, y: plot.midY)
                    Text(LF("curve.now", Metric.ambient.format(lux), display.nits.whole))
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .trailing)
                }
            }
            .allowsHitTesting(false)
        }
    }
}
