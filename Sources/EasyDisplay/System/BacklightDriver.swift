import CoreGraphics
import Foundation

/// Holds the built-in backlight while boosted, on a queue of its own, so neither a busy main thread nor SwiftUI can
/// delay it, and makes every change to it an eased one.
///
/// Only one side may move the backlight at a time: two writers, each putting its own level back, are what a flicker is.
///
/// - **Holding**: EasyDisplay has it. The framebuffer sends a message whenever its properties change, so a level written
///   elsewhere (corebrightnessd reacting to the pinned slider, a preset switch, wake) is written back within about a
///   millisecond, before the panel shows it.
/// - **Following**: macOS has it, while it dims the display before sleep and brings it back when the user returns. It
///   writes only the level, about a hundred times a second, and the panel shows the lower of level and cap; so with the
///   cap left at EasyDisplay's level, macOS's own smooth ramps show, down and back up to where they left, and there's
///   nothing to write. EasyDisplay takes over again once macOS is done.
/// - **Off**: the system decides when the display is off (sleep, the lid, lock). It's left off until the system turns
///   it on, then goes back where it was.
///
/// The main thread only sets the goal, and hears back when the level has visibly changed (at most 10 times a second)
/// or something else wrote it.
final class BacklightDriver: @unchecked Sendable {
    /// How fast the level eases to its goal, as a time constant in seconds: 63% of the way, on a log scale so it looks
    /// even at any brightness. The slider and keys are quick; ambient light changes are slow, brightening faster than
    /// dimming, as macOS's own auto-brightness.
    enum Pace: Double, Sendable {
        /// The slider and keys, and coming back from the dimming before display sleep.
        case quick = 0.08
        /// Down to what macOS can show, before handing it the backlight: a short fade, as macOS changes brightness itself.
        case handOver = 0.15
        case brighten = 1
        case dim = 3
    }

    enum Event: Sendable {
        /// Something else wrote the level; it has been written back.
        case overwritten
        case off, on
        /// The system started dimming the display before it sleeps, or is done bringing it back.
        case dimming, undimmed
        /// Writes elsewhere over the last stretch, and how visible they were.
        case interference(Interference)
    }

    /// Writes from elsewhere that were written back, gathered over a stretch of time so a ramp of a hundred writes a
    /// second is one line in the log. Times are in seconds.
    struct Interference: Sendable {
        var writes = 0
        /// Writes the panel could show: the lower of level and cap more than 2% away from ours. A higher level under our
        /// own cap doesn't show; corebrightnessd writes the level alone after wake and while the slider is pinned.
        var visible = 0
        /// The level furthest from ours that showed, and ours at the time.
        var worst: (shown: Double, held: Double)?
        /// The longest a foreign level stayed on screen before it was written back.
        var longest = 0.0
        var first: Double
        var last: Double
        /// Whether the level was on its way to a goal, rather than holding still.
        let moving: Bool
    }

    private enum State {
        case stopped, holding, following, off
    }

    /// One step per refresh of the ProMotion panel, so an easing level is as smooth as macOS's own ramps.
    private static let frame = 1 / 120.0
    /// A step smaller than this can't be seen and waits for the next frame: a slow ramp costs only the writes it needs.
    private static let smallestStep = 0.003
    /// Holding still, a write that came without a message is still caught this often.
    private static let idleCheck = 0.5
    /// The same without the framebuffer's messages.
    private static let polling = 1 / 30.0
    /// Between two reads while watching closely.
    private static let closeCheck = 0.0001
    /// The main thread hears about a moving level, and about writes elsewhere, this often at most.
    private static let reportInterval = 0.1, overwriteReportInterval = 0.25
    /// A burst of writes elsewhere ends once none has come for this long.
    private static let interferenceGap = 1.0
    /// macOS's ramps write every 10 ms or so: this long without a write, and it's done.
    private static let rampGap = 0.25
    /// No keyboard or pointer input for this long, a falling level from elsewhere is the dimming before display sleep.
    static let idleBeforeDimming: TimeInterval = 10

    private let backlight: any Backlight
    private let userIdle: @Sendable () -> TimeInterval
    private let queue = DispatchQueue(label: "EasyDisplay.backlight", qos: .userInteractive)
    private let onLevel: @MainActor @Sendable (Double) -> Void
    private let onEvent: @MainActor @Sendable (Event) -> Void

    // Only touched on `queue`.
    private var state = State.stopped
    private var timer: DispatchSourceTimer?
    private var timerInterval = 0.0
    private var observer: AnyObject?
    /// The level on screen, and where it's easing to.
    private var current = 0.0
    private var goal = 0.0
    private var pace = Pace.quick
    /// When the last step was taken; how far the next one goes depends on the time since.
    private var steppedAt = 0.0
    /// Following: the cap that macOS's ramps run under, whether someone is at the Mac, and since when neither that nor the
    /// level has changed.
    private var ceiling = 0.0
    private var userIsHere = false
    private var quietSince = 0.0
    /// The last cap written elsewhere, which is what corebrightnessd wants it to be.
    private var foreignCap: Double?
    /// The last level written elsewhere while holding, and when.
    private var foreignLevel: (nits: Double, at: Double)?
    /// Waiting for the level to reach its goal, until the deadline.
    private var easing: (continuation: CheckedContinuation<Void, Never>, deadline: Double)?
    private var reported = 0.0
    private var reportedAt = 0.0
    private var overwriteReportedAt = 0.0
    private var interference: Interference?
    /// Until then, the backlight is read every `closeCheck` instead of waiting for the framebuffer's messages.
    private var closeWatchUntil = 0.0
    /// When the backlight was last seen as ours, while watching closely: a write elsewhere found now showed since then.
    private var lastSeenOurs = 0.0

    init(
        backlight: any Backlight,
        userIdle: @escaping @Sendable () -> TimeInterval = { BacklightDriver.userIdleSeconds },
        onLevel: @escaping @MainActor @Sendable (Double) -> Void,
        onEvent: @escaping @MainActor @Sendable (Event) -> Void
    ) {
        self.backlight = backlight
        self.userIdle = userIdle
        self.onLevel = onLevel
        self.onEvent = onEvent
    }

    /// Seconds since the last keyboard, pointer or trackpad input.
    static var userIdleSeconds: TimeInterval {
        CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: CGEventType(rawValue: ~0)!)
    }

    /// Takes the backlight where it is now and holds it there, before anything else can write it; returns the level
    /// held. Nil when the display is off: there's nothing to hold, and the backlight isn't taken.
    func holdCurrent() -> Double? {
        queue.sync {
            guard let level = backlight.nits(.level), level >= 0.5 else { return nil }
            current = level
            goal = level
            // Only what corebrightnessd writes from now on says where it wants the backlight.
            foreignCap = nil
            foreignLevel = nil
            state = .holding
            retake()
            if observer == nil { observer = backlight.observe(on: queue) { [weak self] in self?.check() } }
            schedule()
            return level
        }
    }

    /// Watches the backlight closely for the next `seconds`, or stops doing so by then. While boost starts, turning the
    /// system's auto-brightness off and switching the preset make corebrightnessd write the backlight about a hundred
    /// times a second, and the framebuffer's messages about it can come many milliseconds late. Read every 0.1 ms
    /// instead, a write elsewhere is undone before its paired cap or level write lands, so it doesn't show, or shows for a
    /// fraction of a millisecond. It costs a tenth of a core while it lasts.
    func watchClosely(for seconds: Double) {
        queue.async { [self] in
            closeWatchUntil = Self.now + seconds
            lastSeenOurs = Self.now
            schedule()
        }
    }

    func steer(to nits: Double, pace: Pace) {
        queue.async { [self] in move(to: nits, pace) }
    }

    /// Fades to `nits` with the hand-over pace; returns once it's there, or after a second and a half at most.
    func ease(to nits: Double) async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            queue.async { [self] in
                easing?.continuation.resume()
                easing = (continuation, Self.now + 1.5)
                move(to: nits, .handOver)
                finishEasingIfDue()
            }
        }
    }

    /// Lets go of the backlight, leaving the level as it is: macOS has been made to want this level already, so there's
    /// nothing left to hold. Puts back the cap macOS last wrote (ours would clamp its next ramps), or `fallbackCap`.
    func release(fallbackCap: Double) async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            queue.async { [self] in
                if state != .stopped {
                    backlight.setNits(.cap, max(foreignCap ?? fallbackCap, current))
                    closeInterference()
                    state = .stopped
                }
                finishEasingIfDue()
                timer?.cancel()
                timer = nil
                timerInterval = 0
                observer = nil
                continuation.resume()
            }
        }
    }

    /// Where the level is after easing from `nits` toward `goal` for `seconds`: the distance left shrinks by
    /// e^(−seconds ⁄ pace) on a log scale. The last 0.2% is invisible; it arrives instead of creeping.
    static func step(from nits: Double, toward goal: Double, after seconds: Double, pace: Pace) -> Double {
        let next = goal * pow(nits / goal, exp(-seconds / pace.rawValue))
        return abs(next - goal) < max(0.2, goal * 0.002) ? goal : next
    }

    // MARK: - On the queue

    /// Seconds of uptime.
    private static var now: Double { Double(DispatchTime.now().uptimeNanoseconds) * 1e-9 }

    private func move(to nits: Double, _ pace: Pace) {
        // Setting off from a standstill, the first step is one frame's.
        if current == goal { steppedAt = Self.now }
        goal = nits
        self.pace = pace
        schedule()
    }

    private func tick() {
        check()
        if let last = interference?.last, Self.now - last > Self.interferenceGap { closeInterference() }
        if state == .holding, current != goal { step() }
        finishEasingIfDue()
        schedule()
    }

    private func step() {
        let now = Self.now
        // Watching closely, ticks come far more often than frames.
        guard now - steppedAt > Self.frame / 2 else { return }
        let next = Self.step(from: current, toward: goal, after: now - steppedAt, pace: pace)
        guard next == goal || abs(next / current - 1) >= Self.smallestStep else { return }
        current = next
        steppedAt = now
        backlight.drive(next)
        if next == goal || now - reportedAt >= Self.reportInterval { report() }
    }

    private func finishEasingIfDue() {
        guard let easing, state != .holding || current == goal || Self.now >= easing.deadline else { return }
        self.easing = nil
        easing.continuation.resume()
    }

    /// Reads the backlight; anything written elsewhere is written back, and the system's own changes followed.
    private func check() {
        guard state != .stopped, let level = backlight.nits(.level) else { return }
        // Off is the system's call; EasyDisplay's own lowest is 2 nits.
        if level < 0.5 {
            guard state != .off else { return }
            closeInterference()
            state = .off
            send(.off)
            return
        }
        if state == .off {
            // Back on, where it was before the display dimmed and slept, as macOS itself wakes a display.
            state = .holding
            current = goal
            retake()
            report()
            send(.on)
            closeWatchUntil = max(closeWatchUntil, Self.now + 2)
            lastSeenOurs = Self.now
            schedule()
            return
        }
        let cap = backlight.nits(.cap) ?? level
        let shown = min(level, cap)
        if state == .following { return follow(shown) }

        let now = Self.now
        guard abs(level - current) > 0.5 || abs(cap - current) > 0.5 else {
            lastSeenOurs = now
            return
        }
        foreignCap = cap
        let previous = foreignLevel
        foreignLevel = (level, now)
        // A ramp down, not a stray write: below the write before it, which was just now, and with nobody at the Mac.
        if shown < current - 0.5, let previous, now - previous.at < Self.rampGap, level < previous.nits * 0.99,
           userIdle() >= Self.idleBeforeDimming {
            state = .following
            foreignLevel = nil
            ceiling = current
            userIsHere = false
            send(.dimming)
            return follow(shown)
        }
        retake()
        // Watching closely, it showed at most since the last read that found it ours; otherwise, from when it was seen.
        record(shown, since: timerInterval == Self.closeCheck ? lastSeenOurs : now)
        lastSeenOurs = Self.now
        if now - overwriteReportedAt >= Self.overwriteReportInterval {
            overwriteReportedAt = now
            send(.overwritten)
        }
    }

    /// macOS is dimming the display or bringing it back, and `shown` is what its ramp has got to. Its writes are left
    /// alone until the ramp is over and either someone is back or macOS has brought it all the way back by itself (a film
    /// started playing). macOS goes no higher than 600 nits; anything above that is eased to from there.
    private func follow(_ shown: Double) {
        let now = Self.now, here = userIdle() < Self.idleBeforeDimming
        if shown != current || here != userIsHere { quietSince = now }
        current = shown
        userIsHere = here
        if shown != reported, now - reportedAt >= Self.reportInterval { report() }
        let isBack = shown >= min(ceiling, BuiltInDisplay.macOSMaxNits) - 0.5
        if here || isBack, now - quietSince > Self.rampGap {
            state = .holding
            pace = .quick
            steppedAt = now
            retake()
            report()
            send(.undimmed)
        }
        schedule()
    }

    /// Adds a write from elsewhere, just written back, to the current burst. `landed` is when it was seen; the time until
    /// ours was back is how long it could have shown.
    private func record(_ shown: Double, since landed: Double) {
        let now = Self.now
        if let last = interference?.last, now - last > Self.interferenceGap { closeInterference() }
        var burst = interference ?? Interference(first: now, last: now, moving: current != goal)
        burst.writes += 1
        burst.last = now
        let difference = abs(shown - current)
        if difference > max(1, current * 0.02) {
            burst.visible += 1
            burst.longest = max(burst.longest, now - landed)
            if difference > burst.worst.map({ abs($0.shown - $0.held) }) ?? 0 { burst.worst = (shown, current) }
        }
        interference = burst
    }

    /// Sends the burst of writes elsewhere to the main thread, which logs it.
    private func closeInterference() {
        guard let burst = interference else { return }
        interference = nil
        send(.interference(burst))
    }

    /// Tells the main thread the level now.
    private func report() {
        reportedAt = Self.now
        reported = current
        let level = current
        DispatchQueue.main.async { [onLevel] in MainActor.assumeIsolated { onLevel(level) } }
    }

    /// Writes the level back, then the outer caps, which a preset switch or wake may have lowered.
    private func retake() {
        backlight.drive(current)
        backlight.raiseOuterCaps(to: BuiltInDisplay.maxBoostNits)
    }

    /// One timer does it all; how often depends on what there is to do.
    private func schedule() {
        guard state != .stopped else { return }
        let interval = state != .off && Self.now < closeWatchUntil ? Self.closeCheck
            : state == .holding && current != goal || state == .following && userIsHere ? Self.frame
            : observer == nil ? Self.polling
            : Self.idleCheck
        guard interval != timerInterval else { return }
        timerInterval = interval
        let timer = self.timer ?? {
            let timer = DispatchSource.makeTimerSource(flags: .strict, queue: queue)
            timer.setEventHandler { [weak self] in self?.tick() }
            timer.activate()
            return timer
        }()
        self.timer = timer
        timer.schedule(deadline: .now() + interval, repeating: interval, leeway: interval == Self.idleCheck ? .milliseconds(100) : .nanoseconds(0))
    }

    private func send(_ event: Event) {
        DispatchQueue.main.async { [onEvent] in MainActor.assumeIsolated { onEvent(event) } }
    }
}
