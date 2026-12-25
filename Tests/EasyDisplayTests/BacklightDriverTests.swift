import Foundation
import Testing
@testable import EasyDisplay

/// A panel that shows the lower of level and cap, as the built-in one does, and remembers everything it showed.
private final class SimulatedPanel: Backlight, @unchecked Sendable {
    private let lock = NSLock()
    private var values: [BacklightProperty: Double] = [.indicatorCap: 1600, .physicalLimit: 1600]
    private var history: [Double] = []
    private var listener: (queue: DispatchQueue, changed: @Sendable () -> Void)?
    private var idle: TimeInterval = 0

    init(nits: Double) {
        values[.level] = nits
        values[.cap] = nits
        history = [nits]
    }

    /// Seconds since the user touched anything.
    var userIdle: TimeInterval {
        get { lock.withLock { idle } }
        set { lock.withLock { idle = newValue } }
    }

    var shown: Double { lock.withLock { history.last! } }

    /// Everything shown since the last call.
    func takeHistory() -> [Double] {
        lock.withLock {
            defer { history = [history.last!] }
            return history
        }
    }

    func nits(_ property: BacklightProperty) -> Double? { lock.withLock { values[property] } }

    func setNits(_ property: BacklightProperty, _ nits: Double) -> Bool {
        // What a write takes on the real one.
        usleep(280)
        let listener = lock.withLock {
            values[property] = nits
            history.append(min(values[.level]!, values[.cap]!))
            return self.listener
        }
        if let listener { listener.queue.async(execute: listener.changed) }
        return true
    }

    func observe(on queue: DispatchQueue, _ changed: @escaping @Sendable () -> Void) -> AnyObject? {
        lock.withLock { listener = (queue, changed) }
        return self
    }

    /// corebrightnessd moving the level by itself: the level alone, a hundred times a second.
    func ramp(from: Double, to: Double, seconds: Double) async {
        let steps = Int(seconds * 100)
        for step in 1...steps {
            _ = setNits(.level, from + (to - from) * Double(step) / Double(steps))
            try? await Task.sleep(for: .milliseconds(10))
        }
    }
}

struct BacklightDriverTests {
    /// How often the brightness turned round, by more than 2%: once for a dip, twice for a dip on the way up.
    private func turns(_ history: [Double]) -> Int {
        var turns = 0, rising: Bool?, extreme = history[0]
        for nits in history {
            if let up = rising {
                if up ? nits > extreme : nits < extreme { extreme = nits }
                guard up ? nits < extreme * 0.98 : nits > extreme * 1.02 else { continue }
                turns += 1
                rising = !up
                extreme = nits
            } else if abs(nits / extreme - 1) > 0.02 {
                rising = nits > extreme
                extreme = nits
            }
        }
        return turns
    }

    private func driver(_ panel: SimulatedPanel) -> BacklightDriver {
        BacklightDriver(backlight: panel, userIdle: { panel.userIdle }, onLevel: { _ in }, onEvent: { _ in })
    }

    /// macOS dims from its own 600 nits before the display sleeps, and the user comes back. Writing back what macOS
    /// writes meanwhile showed as a flicker on nearly every return.
    @Test(arguments: [92.0, 316, 800]) func theDimmingBeforeSleepAndTheReturnAreSmooth(held: Double) async throws {
        let panel = SimulatedPanel(nits: held), driver = driver(panel)
        #expect(driver.holdCurrent() == held)
        panel.userIdle = 180
        await panel.ramp(from: 600, to: 40, seconds: 0.3)
        try await Task.sleep(for: .milliseconds(700))
        #expect(abs(panel.shown - 40) < 1)
        panel.userIdle = 0
        await panel.ramp(from: 40, to: 600, seconds: 0.3)
        try await Task.sleep(for: .milliseconds(1200))
        #expect(abs(panel.shown - held) < 1)
        // Down, and up again. Above 600 nits macOS's first write already shows, and can't be told from a stray one yet:
        // it's undone once, for about a millisecond.
        #expect(turns(panel.takeHistory()) == (held > 600 ? 3 : 1))
        await driver.release(fallbackCap: 1600)
    }

    @Test func aReturnHalfwayThroughTheDimmingIsSmooth() async throws {
        let panel = SimulatedPanel(nits: 92), driver = driver(panel)
        _ = driver.holdCurrent()
        panel.userIdle = 180
        await panel.ramp(from: 600, to: 70, seconds: 0.3)
        panel.userIdle = 0
        await panel.ramp(from: 70, to: 600, seconds: 0.3)
        try await Task.sleep(for: .milliseconds(600))
        #expect(abs(panel.shown - 92) < 1)
        #expect(turns(panel.takeHistory()) == 1)
        await driver.release(fallbackCap: 1600)
    }

    /// macOS brings the display back without anyone there, e.g. for a film.
    @Test func comingBackByItselfIsFollowedToo() async throws {
        let panel = SimulatedPanel(nits: 800), driver = driver(panel)
        _ = driver.holdCurrent()
        panel.userIdle = 180
        await panel.ramp(from: 600, to: 40, seconds: 0.2)
        await panel.ramp(from: 40, to: 600, seconds: 0.2)
        try await Task.sleep(for: .milliseconds(1800))
        #expect(abs(panel.shown - 800) < 2)
        await driver.release(fallbackCap: 1600)
    }

    /// Also with nobody touching the Mac, as while watching a film: one lower write isn't the dimming before sleep.
    @Test(arguments: [0.0, 180]) func aWriteFromElsewhereIsUndone(userIdle: TimeInterval) async throws {
        let panel = SimulatedPanel(nits: 300), driver = driver(panel)
        _ = driver.holdCurrent()
        panel.userIdle = userIdle
        for nits in [600.0, 150] {
            _ = panel.setNits(.level, nits)
            try await Task.sleep(for: .milliseconds(100))
            #expect(panel.nits(.level) == 300 && panel.nits(.cap) == 300)
            // A ramp's writes come much closer together.
            try await Task.sleep(for: .milliseconds(200))
        }
        await driver.release(fallbackCap: 1600)
        // Let go, it stays as it was, under a cap that no longer holds macOS back.
        #expect(panel.nits(.level) == 300 && panel.nits(.cap) == 300)
    }

    @Test func theDisplayIsLeftOffAndComesBackWhereItWas() async throws {
        let panel = SimulatedPanel(nits: 300), driver = driver(panel)
        _ = driver.holdCurrent()
        _ = panel.setNits(.level, 0)
        try await Task.sleep(for: .milliseconds(700))
        #expect(panel.nits(.level) == 0)
        _ = panel.setNits(.level, 120)
        try await Task.sleep(for: .milliseconds(100))
        #expect(panel.nits(.level) == 300)
        await driver.release(fallbackCap: 1600)
    }

    @Test func steeringEasesThereAndArrives() async throws {
        let panel = SimulatedPanel(nits: 100), driver = driver(panel)
        _ = driver.holdCurrent()
        driver.steer(to: 200, pace: .quick)
        try await Task.sleep(for: .milliseconds(900))
        let history = panel.takeHistory()
        #expect(history.last == 200 && turns(history) == 0)
        await driver.ease(to: 150)
        #expect(panel.nits(.level) == 150)
        await driver.release(fallbackCap: 1600)
    }

    @Test func rampsEaseEvenlyAndArrive() {
        func ramp(_ from: Double, _ to: Double, pace: BacklightDriver.Pace, seconds: Double) -> [Double] {
            var levels = [from]
            for _ in 0..<Int(seconds * 120) {
                levels.append(BacklightDriver.step(from: levels.last!, toward: to, after: 1 / 120, pace: pace))
            }
            return levels
        }
        // Dimming with the ambient light: after one time constant, 63% of the way on a log scale.
        let dim = ramp(800, 200, pace: .dim, seconds: BacklightDriver.Pace.dim.rawValue)
        #expect(abs(log(dim.last! / 800) / log(200.0 / 800) - (1 - exp(-1))) < 0.01)
        // No step anywhere is a visible jump, also from a dark room's brightness to daylight's.
        for levels in [dim, ramp(50, 1000, pace: .brighten, seconds: 1)] {
            #expect(zip(levels, levels.dropFirst()).allSatisfy { abs($1 / $0 - 1) < 0.03 })
        }
        #expect(zip(dim, dim.dropFirst()).allSatisfy { $1 <= $0 })
        // A key press arrives in well under half a second.
        #expect(ramp(400, 460, pace: .quick, seconds: 0.4).last == 460)
        // A late step goes as far as the ones it stands in for.
        let two = ramp(100, 200, pace: .brighten, seconds: 2.0 / 120).last!
        #expect(abs(BacklightDriver.step(from: 100, toward: 200, after: 2.0 / 120, pace: .brighten) - two) < 0.001)
    }
}
