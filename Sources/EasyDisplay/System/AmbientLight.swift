import Foundation
import os

/// Ambient light in lux, from the sensor's own HID events, which macOS works from too.
///
/// Not from corebrightnessd's `AggregatedLux`: under a lux or two, that stands still while the light moves on. It was
/// seen holding 1.65 lux while the sensor read 0.65, and the same 0.514 for eleven hours. In more light the two agree.
/// It's only the fallback, for a Mac whose sensor can't be read this way.
enum AmbientLight {
    static func lux() async -> Double? {
        await withTimeout { sensor.withLockUnchecked { $0.lux() } ?? aggregatedLux() } ?? nil
    }

    private static let sensor = OSAllocatedUnfairLock(uncheckedState: Sensor())

    /// The ambient light sensor among the HID services.
    private struct Sensor {
        private typealias Create = @convention(c) (CFAllocator?) -> Unmanaged<CFTypeRef>?
        private typealias SetMatching = @convention(c) (CFTypeRef, CFDictionary) -> Void
        private typealias CopyServices = @convention(c) (CFTypeRef) -> Unmanaged<CFArray>?
        private typealias CopyEvent = @convention(c) (CFTypeRef, Int64, Int32, Int64) -> Unmanaged<CFTypeRef>?
        private typealias FloatValue = @convention(c) (CFTypeRef, Int32) -> Double

        private static let path = "/System/Library/Frameworks/IOKit.framework/IOKit"
        private static let create = systemSymbol(path, "IOHIDEventSystemClientCreate", as: Create.self)
        private static let setMatching = systemSymbol(path, "IOHIDEventSystemClientSetMatching", as: SetMatching.self)
        private static let copyServices = systemSymbol(path, "IOHIDEventSystemClientCopyServices", as: CopyServices.self)
        private static let copyEvent = systemSymbol(path, "IOHIDServiceClientCopyEvent", as: CopyEvent.self)
        private static let floatValue = systemSymbol(path, "IOHIDEventGetFloatValue", as: FloatValue.self)

        /// kIOHIDEventTypeAmbientLightSensor, and two of its fields: whole lux, and lux with its fraction.
        private static let eventType: Int64 = 12
        private static let level = Int32(eventType << 16), illuminance = level + 11

        /// The services belong to the client, so it's kept with them.
        private var client: CFTypeRef?
        private var service: CFTypeRef?

        mutating func lux() -> Double? {
            guard let copyEvent = Self.copyEvent, let floatValue = Self.floatValue else { return nil }
            if service == nil { connect() }
            guard let service, let event = copyEvent(service, Self.eventType, 0, 0)?.takeRetainedValue() else {
                // Gone, as after a system sleep: found again at the next reading.
                self.service = nil
                return nil
            }
            return max(floatValue(event, Self.illuminance), floatValue(event, Self.level))
        }

        private mutating func connect() {
            guard let client = client ?? Self.create?(nil)?.takeRetainedValue() else { return }
            self.client = client
            Self.setMatching?(client, ["PrimaryUsagePage": 0xFF00, "PrimaryUsage": 4] as CFDictionary)
            service = (Self.copyServices?(client)?.takeRetainedValue() as? [CFTypeRef])?.first
        }
    }

    nonisolated(unsafe) private static let coreBrightness: NSObject? = {
        dlopen("/System/Library/PrivateFrameworks/CoreBrightness.framework/CoreBrightness", RTLD_NOW)
        return (NSClassFromString("BrightnessSystemClient") as? NSObject.Type)?.init()
    }()

    private static func aggregatedLux() -> Double? {
        let selector = NSSelectorFromString("copyPropertyForKey:")
        guard let coreBrightness, coreBrightness.responds(to: selector) else { return nil }
        typealias Copy = @convention(c) (NSObject, Selector, NSString) -> Unmanaged<AnyObject>?
        let copy = unsafeBitCast(coreBrightness.method(for: selector), to: Copy.self)
        return (copy(coreBrightness, selector, "AggregatedLux")?.takeRetainedValue() as? NSNumber)?.doubleValue
    }

    /// Below this, every level is the same darkness: moonlight at most, or a covered sensor, which reads 0.1 to 0.7 lux
    /// in a lit room.
    static let darkness = 1.0

    /// Boosted SDR white for an ambient light level, before the user's preference: dim rooms stay comfortable,
    /// daylight reaches the 1000-nit ceiling (the M4 panel's own outdoor mode saturates at 8000 lux).
    /// Interpolated in log(lux) between these points.
    static let curve: [(lux: Double, nits: Double)] = [
        (darkness, 45), (10, 90), (50, 160), (200, 260), (500, 360),
        (1000, 450), (3000, 650), (6000, 850), (10000, 1000),
    ]

    private static let logCurve = curve.map { (x: log10($0.lux), y: $0.nits) }

    static func nits(forLux lux: Double) -> Double {
        nits(atLog10Lux: log10(max(lux, darkness)))
    }

    /// The same, from log10(lux), which is what the curve is interpolated in.
    static func nits(atLog10Lux x: Double) -> Double {
        interpolate(x, logCurve)
    }
}
