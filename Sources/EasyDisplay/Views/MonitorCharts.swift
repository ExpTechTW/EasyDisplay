import SwiftUI

/// What the monitor charts, one small multiple each: they have different units, so each gets its own y axis rather
/// than sharing one.
enum Metric: CaseIterable, Identifiable {
    case brightness, power, temperature, ambient, systemPower

    var id: Self { self }

    var title: String {
        switch self {
        case .brightness: L("monitor.brightness")
        case .power: L("monitor.power")
        case .temperature: L("monitor.temperature")
        case .ambient: L("monitor.ambient")
        case .systemPower: L("monitor.system_power")
        }
    }

    var unit: String {
        switch self {
        case .brightness: "nit"
        case .power, .systemPower: "W"
        case .temperature: "°C"
        case .ambient: "lux"
        }
    }

    /// The y axis spans at least this much, so a steady reading doesn't look like noise.
    var minimumSpan: Double {
        switch self {
        case .brightness: 50
        case .power: 1
        case .temperature: 2
        case .ambient: 10
        case .systemPower: 5
        }
    }

    /// Ambient light spans five orders of magnitude, from a dark room to daylight.
    var isLogarithmic: Bool { self == .ambient }

    func stat(_ point: SeriesPoint) -> SeriesPoint.Stat? {
        switch self {
        case .brightness: point.nits
        case .power: point.watts
        case .temperature: point.celsius
        case .ambient: point.lux
        case .systemPower: point.systemWatts
        }
    }

    func current(_ sample: SensorSample?) -> Double? {
        switch self {
        case .brightness: sample?.nits
        case .power: sample?.backlightWatts
        case .temperature: sample?.displayCelsius
        case .ambient: sample?.lux
        case .systemPower: sample?.systemWatts
        }
    }

    func format(_ value: Double) -> String {
        switch self {
        case .brightness: "\(value.whole)"
        case .ambient: value < 10 ? decimals(value) : "\(value.whole)"
        case .power, .systemPower, .temperature: decimals(value)
        }
    }
}

/// The chosen metrics over one range, one above the other on a shared time axis, with their scales. Pointing at any of
/// them moves one crosshair through all of them and reads out every value at that time.
///
/// Each part observes only what it shows: the plots redraw when the data does, while pointing only moves the crosshairs
/// and readouts, and a new second only changes the current values.
struct MonitorCharts: View {
    let monitor: SensorMonitor
    @Bindable var model: MonitorChartModel
    var metrics: [Metric] = Metric.allCases

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Picker(L("monitor.range"), selection: $model.range) {
                    ForEach(model.ranges) { Text($0.label).tag($0) }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .fixedSize()
                Spacer()
                PointedTime(model: model)
            }
            MonitorContent(monitor: monitor) {
                ForEach(metrics) { metric in
                    VStack(alignment: .leading, spacing: 6) {
                        HStack(alignment: .firstTextBaseline) {
                            Text(metric.title)
                            Statistics(metric: metric, model: model)
                            Spacer(minLength: 4)
                            Reading(metric: metric, monitor: monitor, model: model).fontWeight(.medium)
                        }
                        .accessibilityElement(children: .combine)
                        MetricPlot(metric: metric, model: model, axes: metric == metrics.last ? .valuesAndTime : .values)
                            .frame(height: metric == metrics.last ? 88 : 72)
                    }
                }
                BoostKey(model: model)
            }
        }
        .modifier(KeepsCurrent(monitor: monitor, model: model))
    }
}

/// The same in a few lines, for the menu bar panel: a small line for each metric and its value.
struct MonitorSummary: View {
    let monitor: SensorMonitor
    @Bindable var model: MonitorChartModel
    let metrics: [Metric]

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline) {
                Text(L("tray.monitor")).font(.headline)
                Spacer()
                // The time pointed at takes the place of the range, so nothing moves.
                ZStack(alignment: .trailing) {
                    PointedTime(model: model)
                    Picker(L("monitor.range"), selection: $model.range) {
                        ForEach(model.ranges) { Text($0.span).tag($0) }
                    }
                    .pickerStyle(.menu)
                    .buttonStyle(.borderless)
                    .labelsHidden()
                    .controlSize(.small)
                    .fixedSize()
                    .opacity(model.selection == nil ? 1 : 0)
                }
            }
            MonitorContent(monitor: monitor) {
                Grid(horizontalSpacing: 10, verticalSpacing: 4) {
                    ForEach(metrics) { metric in
                        GridRow {
                            Text(metric.title).foregroundStyle(.secondary).fixedSize().gridColumnAlignment(.leading)
                            MetricPlot(metric: metric, model: model, axes: .none).frame(height: 22)
                            Reading(metric: metric, monitor: monitor, model: model).gridColumnAlignment(.trailing)
                        }
                    }
                }
                .font(.callout)
            }
        }
        .modifier(KeepsCurrent(monitor: monitor, model: model))
    }
}

/// The charts, or why there are none.
private struct MonitorContent<Charts: View>: View {
    let monitor: SensorMonitor
    @ViewBuilder let charts: Charts

    var body: some View {
        switch monitor.status {
        case .starting: Text(L("monitor.starting")).foregroundStyle(.secondary)
        case .unavailable: Text(L("monitor.unavailable")).foregroundStyle(.secondary)
        case .running: charts
        }
    }
}

/// Refreshes the model with each new sample, while the window can be seen.
private struct KeepsCurrent: ViewModifier {
    let monitor: SensorMonitor
    let model: MonitorChartModel
    @State private var isVisible = false

    func body(content: Content) -> some View {
        content
            .background { if isVisible { Refresher(monitor: monitor, model: model) } }
            .onWindowVisibilityChange { isVisible = $0 }
    }

    private struct Refresher: View {
        let monitor: SensorMonitor
        let model: MonitorChartModel

        var body: some View {
            Color.clear
                .task(id: monitor.latest?.time) { await model.refreshIfDue() }
                .task(id: monitor.historyVersion) { await model.refreshIfDue() }
        }
    }
}

/// The time being pointed at.
private struct PointedTime: View {
    let model: MonitorChartModel
    @Environment(\.locale) private var locale

    var body: some View {
        if let pointed = model.pointed {
            let seconds = model.range.seconds
            Text(pointed.time, format: Date.FormatStyle(date: seconds > 86400 ? .abbreviated : .omitted, time: seconds > 3600 ? .shortened : .standard, locale: locale))
                .font(.callout.monospacedDigit())
                .foregroundStyle(.secondary)
        }
    }
}

/// The metric's value now, or where pointed.
private struct Reading: View {
    let metric: Metric
    let monitor: SensorMonitor
    let model: MonitorChartModel

    var body: some View {
        let shown = model.selection == nil ? metric.current(monitor.latest) : model.pointed.flatMap(metric.stat)?.average
        Text("\(shown.map(metric.format) ?? "—") \(metric.unit)").monospacedDigit()
    }
}

/// Its low, high and average over the range.
private struct Statistics: View {
    let metric: Metric
    let model: MonitorChartModel

    var body: some View {
        if let series = model.series[metric], !series.readings.isEmpty {
            Text(LF("monitor.stats", metric.format(series.low), metric.format(series.high), metric.format(series.average)))
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
        }
    }
}

/// Stretches where boost was on: a neutral wash behind the data, so it never reads as a series.
private let boostWash = Color.primary.opacity(0.06)

private struct BoostKey: View {
    let model: MonitorChartModel

    var body: some View {
        if !model.boostRuns.isEmpty {
            HStack(spacing: 6) {
                RoundedRectangle(cornerRadius: 2).fill(boostWash).stroke(.quaternary, lineWidth: 0.5).frame(width: 14, height: 10)
                Text(L("monitor.boosted_key")).font(.caption).foregroundStyle(.secondary)
            }
            .accessibilityElement(children: .combine)
        }
    }
}

/// One metric's line, drawn in a single pass: Swift Charts took six times the processor for the same picture, once
/// a second for as long as it was open.
private struct MetricPlot: View {
    enum Axes { case none, values, valuesAndTime }

    let metric: Metric
    let model: MonitorChartModel
    let axes: Axes

    var body: some View {
        let series = model.series[metric], range = model.range, runs = model.boostRuns, start = model.start
        Canvas { context, size in
            let scale = PlotScale(metric: metric, series: series, start: start, seconds: range.seconds, plot: plot(size))
            for run in runs {
                let left = max(scale.x(run.lowerBound), scale.plot.minX), right = min(scale.x(run.upperBound), scale.plot.maxX)
                context.fill(Path(CGRect(x: left, y: scale.plot.minY, width: max(right - left, 0), height: scale.plot.height)), with: .color(boostWash))
            }
            if axes != .none { drawAxes(context, scale, range) }
            guard let series else { return }
            context.clip(to: Path(scale.plot.insetBy(dx: 0, dy: -2)))
            draw(series, context, scale, spread: axes != .none && range.bucket > 1)
        }
        .overlay {
            if series?.readings.isEmpty ?? true { Text(L("monitor.no_data")).font(.caption).foregroundStyle(.tertiary) }
        }
        .overlay { GeometryReader { Crosshair(metric: metric, model: model, plot: plot($0.size)) } }
        .accessibilityElement()
        .accessibilityLabel(metric.title)
    }

    /// Room for the value labels at the right and the times below.
    private func plot(_ size: CGSize) -> CGRect {
        CGRect(x: 0, y: 1, width: max(size.width - (axes == .none ? 0 : 34), 1), height: max(size.height - (axes == .valuesAndTime ? 18 : 2), 1))
    }

    private func draw(_ series: MetricSeries, _ context: GraphicsContext, _ scale: PlotScale, spread: Bool) {
        var line = Path(), low: [CGPoint] = [], area = Path(), dots = Path(), segment = -1
        /// The lowest and highest readings of each bucket: along the highs, and back along the lows.
        func closeArea() {
            low.reversed().forEach { area.addLine(to: $0) }
            if !low.isEmpty { area.closeSubpath() }
            low.removeAll(keepingCapacity: true)
        }
        for reading in series.readings {
            let x = scale.x(reading.time), point = CGPoint(x: x, y: scale.y(reading.stat.average))
            let starts = reading.segment != segment
            segment = reading.segment
            if starts { line.move(to: point) } else { line.addLine(to: point) }
            if reading.isolated { dots.addEllipse(in: CGRect(x: x - 1.5, y: point.y - 1.5, width: 3, height: 3)) }
            guard spread else { continue }
            if starts { closeArea() }
            let high = CGPoint(x: x, y: scale.y(reading.stat.maximum))
            if starts { area.move(to: high) } else { area.addLine(to: high) }
            low.append(CGPoint(x: x, y: scale.y(reading.stat.minimum)))
        }
        closeArea()
        context.fill(area, with: .color(.accentColor.opacity(0.15)))
        context.stroke(line, with: .color(.accentColor), style: StrokeStyle(lineWidth: 1.5, lineCap: .round, lineJoin: .round))
        context.fill(dots, with: .color(.accentColor))
    }

    private func drawAxes(_ context: GraphicsContext, _ scale: PlotScale, _ range: MonitorRange) {
        let plot = scale.plot
        var grid = Path()
        for value in scale.ticks {
            let y = scale.y(value)
            grid.move(to: CGPoint(x: plot.minX, y: y))
            grid.addLine(to: CGPoint(x: plot.maxX, y: y))
            let label = value == value.rounded() ? "\(Int(value))" : decimals(value)
            context.draw(Text(label).font(.caption2).foregroundStyle(.secondary), at: CGPoint(x: plot.maxX + 6, y: y), anchor: .leading)
        }
        context.stroke(grid, with: .style(.quaternary), lineWidth: 0.5)
        guard axes == .valuesAndTime else { return }
        let step = range.tick, offset = Double(TimeZone.current.secondsFromGMT())
        var tick = ((scale.start + offset) / step).rounded(.up) * step - offset
        while tick <= scale.start + range.seconds {
            let date = Date(timeIntervalSince1970: tick), x = scale.x(date)
            // Whole labels only.
            if x > 16, x < plot.maxX - 16 {
                context.draw(Text(date, format: range.tickFormat).font(.caption2).foregroundStyle(.secondary), at: CGPoint(x: x, y: plot.maxY + 4), anchor: .top)
            }
            tick += step
        }
    }
}

private extension MonitorRange {
    /// Seconds between the time axis's labels.
    var tick: Double {
        switch self {
        case .fiveMinutes: 60
        case .hour: 900
        case .day: 6 * 3600
        case .week: 86400
        case .month: 7 * 86400
        }
    }

    var tickFormat: Date.FormatStyle {
        switch self {
        case .fiveMinutes, .hour: .dateTime.hour().minute()
        case .day: .dateTime.hour()
        case .week: .dateTime.weekday(.abbreviated)
        case .month: .dateTime.month(.defaultDigits).day()
        }
    }
}

/// Where a time and a reading are in a plot.
struct PlotScale {
    let plot: CGRect
    let start: Double
    let seconds: Double
    /// The values at the bottom and the top.
    let low: Double, high: Double
    private let isLogarithmic: Bool

    init(metric: Metric, series: MetricSeries?, start: Date, seconds: Double, plot: CGRect) {
        self.plot = plot
        self.start = start.timeIntervalSince1970
        self.seconds = seconds
        isLogarithmic = metric.isLogarithmic
        guard let series, !series.readings.isEmpty else {
            (low, high) = isLogarithmic ? (1, 1000) : (0, metric.minimumSpan)
            return
        }
        if isLogarithmic {
            // At least a decade, with room above and below.
            low = max(0.1, series.low / 1.6)
            high = max(series.high * 1.6, low * 10)
        } else {
            let span = series.high - series.low, padding = max(span * 0.12, (metric.minimumSpan - span) / 2)
            // Brightness and power never go below zero.
            low = metric == .temperature ? series.low - padding : max(0, series.low - padding)
            high = series.high + padding
        }
    }

    func x(_ time: Date) -> CGFloat {
        plot.minX + plot.width * (time.timeIntervalSince1970 - start) / seconds
    }

    func y(_ value: Double) -> CGFloat {
        plot.maxY - plot.height * (isLogarithmic ? log(max(value, low) / low) / log(high / low) : (value - low) / (high - low))
    }

    /// Two to five round values between the bottom and the top.
    var ticks: [Double] {
        if isLogarithmic {
            return (Int(log10(low).rounded(.up))...max(Int(log10(high)), Int(log10(low).rounded(.up)))).map { pow(10, Double($0)) }.filter { $0 <= high }
        }
        let rough = (high - low) / 3, power = pow(10, log10(rough).rounded(.down))
        let step = power * ([1, 2, 5].first { $0 * power >= rough } ?? 10)
        return Array(stride(from: (low / step).rounded(.up) * step, through: high, by: step))
    }
}

/// Takes the pointer over a plot, and shows the time pointed at with a marker on the line. Drawn over the plot, so pointing
/// never redraws it.
private struct Crosshair: View {
    let metric: Metric
    let model: MonitorChartModel
    let plot: CGRect

    var body: some View {
        ZStack {
            Color.clear.contentShape(.rect)
            if let pointed = model.pointed {
                let scale = PlotScale(metric: metric, series: model.series[metric], start: model.start, seconds: model.range.seconds, plot: plot)
                let x = scale.x(pointed.time)
                Rectangle().fill(.secondary).frame(width: 1, height: plot.height).position(x: x, y: plot.midY)
                if let stat = metric.stat(pointed) {
                    Circle().fill(Color.accentColor).stroke(.background, lineWidth: 1.5).frame(width: 7, height: 7).position(x: x, y: scale.y(stat.average))
                }
            }
        }
        .onContinuousHover { phase in
            guard case .active(let point) = phase, point.x <= plot.maxX else { return model.selection = nil }
            model.selection = model.start.addingTimeInterval(model.range.seconds * point.x / plot.width)
        }
    }
}
