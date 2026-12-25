import Foundation

/// One second of readings.
struct SensorSample: Sendable, Equatable {
    var time: Date
    /// SDR white of the built-in display.
    var nits: Double?
    /// Built-in display backlight power (SMC PDBR).
    var backlightWatts: Double?
    /// Whole-system power (SMC PSTR).
    var systemWatts: Double?
    /// Hottest display temperature sensor (SMC TD*).
    var displayCelsius: Double?
    /// Ambient light, as corebrightnessd aggregates it.
    var lux: Double?
    /// EDR headroom of the built-in display: above 1 while HDR content is on screen.
    var headroom: Double?
    var boosted = false
    /// Boost was held below its target by the thermal limit.
    var thermalLimited = false
    var autoBrightness = false
    var onBattery = false
}

/// Five minutes of samples as one compact binary block.
///
/// Each reading is a Float16: 3 significant digits, far finer than the sensors are accurate, at a quarter of a
/// Double's size. A field's 300 values are stored as zigzag deltas of their bit patterns, split into a low-byte plane
/// and a high-byte plane, so steady and slowly drifting readings turn into long runs of zeros; then the whole block is
/// LZMA-compressed (7% smaller than zlib on a day of noisy readings; the extra CPU is about 0.3 ms per write).
/// A missing reading is a NaN, a missing second has no `present` flag.
///
///     [version 1] lzma( for each field: 300 low bytes, 300 high bytes · then 300 flag bytes )
enum SampleCodec {
    static let slots = 300
    private static let version: UInt8 = 1
    private static let fieldCount = 6
    /// Two byte planes for each field, then the flags.
    private static let flagPlane = slots * fieldCount * 2
    private static let payloadSize = flagPlane + slots

    private struct Flags: OptionSet {
        let rawValue: UInt8
        static let present = Self(rawValue: 1 << 0)
        static let boosted = Self(rawValue: 1 << 1)
        static let thermalLimited = Self(rawValue: 1 << 2)
        static let autoBrightness = Self(rawValue: 1 << 3)
        static let onBattery = Self(rawValue: 1 << 4)
    }

    enum Failure: Error {
        case unknownVersion, damaged
    }

    /// `slots` has one entry per second of the period, nil where nothing was recorded.
    static func encode(_ slots: [SensorSample?]) throws -> Data {
        precondition(slots.count == Self.slots)
        var payload = [UInt8](repeating: 0, count: payloadSize)
        func store(_ field: Int, _ value: (SensorSample) -> Double?) {
            let low = field * 2 * Self.slots, high = low + Self.slots
            var previous: UInt16 = 0
            for index in 0..<Self.slots {
                let bits = half(slots[index].flatMap(value)).bitPattern
                let delta = Int16(bitPattern: bits &- previous)
                previous = bits
                let zigzag = UInt16(bitPattern: (delta &<< 1) ^ (delta >> 15))
                payload[low + index] = UInt8(truncatingIfNeeded: zigzag)
                payload[high + index] = UInt8(truncatingIfNeeded: zigzag >> 8)
            }
        }
        store(0) { $0.nits }
        store(1) { $0.backlightWatts }
        store(2) { $0.systemWatts }
        store(3) { $0.displayCelsius }
        store(4) { $0.lux }
        store(5) { $0.headroom }
        for case let (index, slot?) in slots.enumerated() {
            var flags = Flags.present
            if slot.boosted { flags.insert(.boosted) }
            if slot.thermalLimited { flags.insert(.thermalLimited) }
            if slot.autoBrightness { flags.insert(.autoBrightness) }
            if slot.onBattery { flags.insert(.onBattery) }
            payload[flagPlane + index] = flags.rawValue
        }
        return Data([version]) + (try (Data(payload) as NSData).compressed(using: .lzma) as Data)
    }

    /// The period's seconds, nil where nothing was recorded. `start` is the period's first second.
    static func decodeSlots(_ data: Data, start: Date) throws -> [SensorSample?] {
        guard data.first == version else { throw Failure.unknownVersion }
        let payload = [UInt8](try (Data(data.dropFirst()) as NSData).decompressed(using: .lzma) as Data)
        guard payload.count == payloadSize else { throw Failure.damaged }

        let fields = (0..<fieldCount).map { field -> [Double?] in
            let low = field * 2 * Self.slots, high = low + Self.slots
            var previous: UInt16 = 0
            return (0..<Self.slots).map { index in
                let zigzag = UInt16(payload[low + index]) | UInt16(payload[high + index]) << 8
                previous &+= (zigzag >> 1) ^ (0 &- (zigzag & 1))
                let value = Float16(bitPattern: previous)
                return value.isNaN ? nil : Double(value)
            }
        }
        return (0..<Self.slots).map { index in
            let flags = Flags(rawValue: payload[flagPlane + index])
            guard flags.contains(.present) else { return nil }
            return SensorSample(
                time: start.addingTimeInterval(TimeInterval(index)),
                nits: fields[0][index], backlightWatts: fields[1][index], systemWatts: fields[2][index],
                displayCelsius: fields[3][index], lux: fields[4][index], headroom: fields[5][index],
                boosted: flags.contains(.boosted), thermalLimited: flags.contains(.thermalLimited),
                autoBrightness: flags.contains(.autoBrightness), onBattery: flags.contains(.onBattery)
            )
        }
    }

    private static func half(_ value: Double?) -> Float16 {
        guard let value, value.isFinite else { return .nan }
        return Float16(min(max(value, -65504), 65504))
    }
}

/// Folds readings in one at a time, without collecting them.
struct Accumulator {
    private(set) var count = 0
    private(set) var sum = 0.0
    private var low = Double.infinity
    private var high = -Double.infinity

    mutating func add(_ value: Double?) {
        guard let value, value.isFinite else { return }
        count += 1
        sum += value
        low = min(low, value)
        high = max(high, value)
    }

    var total: Double? { count > 0 ? sum : nil }
    var average: Double? { count > 0 ? sum / Double(count) : nil }
    var minimum: Double? { count > 0 ? low : nil }
    var maximum: Double? { count > 0 ? high : nil }
}

/// A period's totals, kept after its seconds are pruned: what the long-range charts and the analysis read.
struct PeriodRollup {
    var seconds = 0
    var boostedSeconds = 0
    var limitedSeconds = 0
    var autoSeconds = 0
    var batterySeconds = 0
    var nits = Accumulator()
    /// Watts, one reading a second, so their sum is the energy in joules.
    var backlight = Accumulator()
    var system = Accumulator()
    var celsius = Accumulator()
    var lux = Accumulator()
    var headroom = Accumulator()
    /// Backlight energy while boosted, in joules.
    var boostEnergy = 0.0

    init(_ slots: [SensorSample?] = []) {
        for case let sample? in slots { add(sample) }
    }

    mutating func add(_ sample: SensorSample) {
        seconds += 1
        if sample.boosted {
            boostedSeconds += 1
            boostEnergy += sample.backlightWatts ?? 0
        }
        if sample.thermalLimited { limitedSeconds += 1 }
        if sample.autoBrightness { autoSeconds += 1 }
        if sample.onBattery { batterySeconds += 1 }
        nits.add(sample.nits)
        backlight.add(sample.backlightWatts)
        system.add(sample.systemWatts)
        celsius.add(sample.displayCelsius)
        lux.add(sample.lux)
        headroom.add(sample.headroom)
    }
}
