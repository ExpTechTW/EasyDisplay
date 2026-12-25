import Foundation
import IOKit

/// The backlight's properties, in 16.16 fixed-point nits. The panel shows the level, or the lowest cap when that's lower.
enum BacklightProperty: String, Sendable {
    case indicatorCap = "IOMFBIndicatorNitsCap"
    case cap = "BLNitsCap"
    case physicalLimit = "limit_max_physical_brightness"
    case level = "IOMFBBrightnessLevel"

    /// Written before the level, in this order, as BetterDisplay does.
    static let caps: [Self] = [.indicatorCap, .cap, .physicalLimit]
}

/// What `BacklightDriver` drives: the built-in panel, or a simulated one in tests.
protocol Backlight: Sendable {
    func nits(_ property: BacklightProperty) -> Double?
    @discardableResult func setNits(_ property: BacklightProperty, _ nits: Double) -> Bool
    /// Calls `changed` on `queue` after any property changes, for as long as the result is kept. Nil if it can't.
    func observe(on queue: DispatchQueue, _ changed: @escaping @Sendable () -> Void) -> AnyObject?
}

extension Backlight {
    /// Raises the two outer caps to `nits` where they're lower. They normally sit at the panel's 1600 nits, so this is
    /// only needed once, and again after something else rewrote the backlight.
    func raiseOuterCaps(to nits: Double) {
        for cap in [BacklightProperty.indicatorCap, .physicalLimit] where (self.nits(cap) ?? 0) < nits { setNits(cap, nits) }
    }

    /// Drives the backlight to `nits`, under outer caps already raised. The cap goes first: with it back, a higher level
    /// written elsewhere no longer shows.
    func drive(_ nits: Double) {
        setNits(.cap, nits)
        setNits(.level, nits)
    }
}

/// The built-in panel's IOMobileFramebufferShim.
///
/// Writing its properties drives the backlight directly and bypasses corebrightnessd. This is the same technique as
/// BetterDisplay's "direct upscaling". Pixels are untouched, so colors stay exact.
struct BuiltInFramebuffer: Backlight {
    /// Kept for the lifetime of the app.
    private let service: io_service_t

    /// The built-in panel's shim is the only one without an "external" property.
    static func find() -> BuiltInFramebuffer? {
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOMobileFramebufferShim"), &iterator) == KERN_SUCCESS
        else { return nil }
        defer { IOObjectRelease(iterator) }
        while case let service = IOIteratorNext(iterator), service != 0 {
            let external = IORegistryEntryCreateCFProperty(service, "external" as CFString, kCFAllocatorDefault, 0)?
                .takeRetainedValue() as? Bool ?? false
            if !external { return BuiltInFramebuffer(service: service) }
            IOObjectRelease(service)
        }
        return nil
    }

    func raw(_ property: BacklightProperty) -> Int? {
        (IORegistryEntryCreateCFProperty(service, property.rawValue as CFString, kCFAllocatorDefault, 0)?
            .takeRetainedValue() as? NSNumber)?.intValue
    }

    @discardableResult
    func setRaw(_ property: BacklightProperty, _ value: Int) -> Bool {
        IORegistryEntrySetCFProperty(service, property.rawValue as CFString, NSNumber(value: value)) == KERN_SUCCESS
    }

    func nits(_ property: BacklightProperty) -> Double? {
        raw(property).map { Double($0) / 65536 }
    }

    @discardableResult
    func setNits(_ property: BacklightProperty, _ nits: Double) -> Bool {
        setRaw(property, Int((nits * 65536).rounded()))
    }

    func observe(on queue: DispatchQueue, _ changed: @escaping @Sendable () -> Void) -> AnyObject? {
        FramebufferObserver(service, queue, changed)
    }
}

/// Hears the framebuffer's messages, one for each change to its properties. Released on the queue it calls on, so no
/// message is on its way when it goes.
private final class FramebufferObserver {
    private let port: IONotificationPortRef
    private var notification: io_object_t = 0
    private let changed: () -> Void

    init?(_ service: io_service_t, _ queue: DispatchQueue, _ changed: @escaping () -> Void) {
        guard let port = IONotificationPortCreate(kIOMainPortDefault) else { return nil }
        self.port = port
        self.changed = changed
        IONotificationPortSetDispatchQueue(port, queue)
        let result = IOServiceAddInterestNotification(port, service, kIOGeneralInterest, { context, _, _, _ in
            guard let context else { return }
            Unmanaged<FramebufferObserver>.fromOpaque(context).takeUnretainedValue().changed()
        }, Unmanaged.passUnretained(self).toOpaque(), &notification)
        guard result == KERN_SUCCESS else {
            Log.warn("backlight", "收不到 framebuffer 的亮度通知（\(result)），改成定時檢查")
            return nil
        }
    }

    deinit {
        if notification != 0 { IOObjectRelease(notification) }
        IONotificationPortDestroy(port)
    }
}
