import AppKit
import Observation

/// What turning boost off puts back. Persisted, so a crash or force-quit while boosted is
/// undone at the next launch.
struct BoostRestoreState: Codable, Sendable {
    let presetIndex: Int
    let slider: Double
    let autoBrightness: Bool
    let caps: [String: Int]

    private static let defaultsKey = "BoostRestoreState"

    static func load() -> BoostRestoreState? {
        UserDefaults.standard.data(forKey: defaultsKey).flatMap { try? JSONDecoder().decode(Self.self, from: $0) }
    }

    func save() {
        UserDefaults.standard.set(try? JSONEncoder().encode(self), forKey: Self.defaultsKey)
    }

    static func clear() {
        UserDefaults.standard.removeObject(forKey: defaultsKey)
    }
}

/// The built-in XDR panel. Boost drives its backlight directly past the 600-nit SDR limit.
///
/// Boosting turns the system's auto-brightness off, because corebrightnessd would fight the direct writes. With
/// boosted auto-brightness on, EasyDisplay does its own from the ambient light sensor instead: an `AmbientFilter`
/// decides which light level to follow, and the `AutoBrightnessCurve` the slider and keys have taught gives the
/// brightness for it.
///
/// While boosted the system slider is pinned at its maximum. In the P3-600 preset that makes corebrightnessd's SDR
/// white 600 nits, the preset's HDR peak, so its EDR headroom stays at 1: an app asking for HDR headroom no longer
/// starts an EDR ramp, which rewrote the backlight every frame for about two seconds (and dimmed SDR pixels to make
/// room) while EasyDisplay kept writing it back, a visible flicker. Brightness keys reach EasyDisplay directly.
///
/// This decides where the backlight should be, once a second with the sensor sample and at once on the slider or a
/// key; the `BacklightDriver` holds it there.
@MainActor
@Observable
final class BuiltInDisplay: Identifiable {
    enum Boost {
        case off, enabling, on, disabling
    }

    /// The most macOS drives the backlight to for SDR, and what its linear brightness is a fraction of.
    nonisolated static let macOSMaxNits = 600.0
    /// Ceiling for boosted SDR white. Full-screen white on this panel is power-limited at about
    /// 1100 nits, so staying at 1000 keeps brightness independent of what is on screen.
    nonisolated static let maxBoostNits = 1000.0
    nonisolated static let minBoostNits = 2.0
    /// Direct backlight writes bypass corebrightnessd's thermal management, so EasyDisplay applies its own, well
    /// before the panel gets hot: over this range of the hottest display sensor (smoothed), the boost ceiling falls
    /// evenly from the full 1000 nits to macOS's own 600, and stays there.
    ///
    /// The temperature is the panel's own, away from the hinge (see `SMCSensors`): the sensors there read 46 to 51 °C
    /// under heavy processor load at any brightness, from the exhaust, and held boost back for no reason of its own.
    /// The panel's rows above read about 30 °C in use, so this only acts when the panel itself gets hot, in the sun or
    /// a hot room. 1000 nits is what Apple rates this panel for, sustained and full-screen, and its hardware limits its
    /// own power (at about 17.6 W) whatever is written.
    ///
    /// 600 nits is the panel's own SDR maximum, which macOS shows under any load: a limit below it would only dim the
    /// display further than macOS itself does.
    static let thermalRange = 45.0...50.0
    /// Where the system slider stays while boosted.
    nonisolated static let pinnedSlider = 1.0
    /// One press of a brightness key, as macOS steps its own slider.
    static let keyStep = 1.0 / 16
    /// A burst of key presses is one choice, as in Apple's patent on learning auto-brightness: the point is learned
    /// this long after the last adjustment.
    static let learnAfter: TimeInterval = 3
    /// The display's temperature sensors and the ambient light sensor stop updating while the backlight is off: they
    /// hold their last reading, or read 0 lux. Back on, they take a while to catch up (measured: about 7 seconds for
    /// the temperature, 11 for the light).
    static let sensorsCatchUp: TimeInterval = 15

    let id: CGDirectDisplayID
    let name: String
    @ObservationIgnored let settings: AppSettings

    /// Slider position, 0…1. Unboosted, the system slider. Boosted, the target as `boostNits(forSlider:)`.
    private(set) var slider = 0.0
    private(set) var autoBrightness = false
    private(set) var boost = Boost.off
    /// The most boost may drive now, from the display's temperature.
    private(set) var thermalCeiling = maxBoostNits
    private(set) var presetName = ""
    private(set) var error: String?
    /// SDR white while not boosted: the backlight level divided by the EDR headroom.
    private(set) var measuredNits = 0.0
    /// While boosted: the backlight level, as the driver last reported it.
    private(set) var drivenNits = 0.0
    /// The backlight is on. Off (display sleep, the lid closed), there's no brightness to record.
    private(set) var isLit = true
    @ObservationIgnored private var litSince = Date.distantPast
    /// The ambient light level followed, while boosted.
    private(set) var lux: Double?
    /// A brightness just chosen with the slider or keys, shown at once and learned once it has settled.
    private(set) var manualNits: Double?
    /// Smoothed hottest display temperature.
    private(set) var celsius: Double?

    /// Set while something shows the slider (the tray): only then is macOS's slider worth polling unboosted.
    @ObservationIgnored var observesSlider = false

    @ObservationIgnored private let framebuffer: BuiltInFramebuffer
    @ObservationIgnored private let sliderWriter: LatestValueWriter<Double>
    @ObservationIgnored private lazy var driver = BacklightDriver(backlight: framebuffer) { [weak self] level in
        self?.drivenNits = level
    } onEvent: { [weak self] event in
        self?.driverReported(event)
    }
    @ObservationIgnored private var ambient = AmbientFilter()
    /// The goal and pace last handed to the driver, so it's only told about changes.
    @ObservationIgnored private var steered: (nits: Double, pace: BacklightDriver.Pace)?
    /// The last slider or key change, which eases in quickly even while following the ambient light.
    @ObservationIgnored private var lastManualChange = Date.distantPast
    /// When the display last came back on, or the Mac woke. For a while after, macOS's own state is settling: its
    /// slider reads 0.5 after a system sleep, which is its reset, not the user.
    @ObservationIgnored private var wokeAt = Date.distantPast
    /// macOS resets its slider and more for this long after a wake.
    static let wakeSettling: TimeInterval = 10
    @ObservationIgnored private var wakeCheck: Task<Void, Never>?
    /// Waiting for macOS's slider to read back pinned; until then a lower reading is the old one, not a new key.
    @ObservationIgnored private var pinPending: Date?
    /// A hung corebrightnessd would otherwise pile up one blocked thread per poll.
    @ObservationIgnored private var sliderRead: Task<Void, Never>?
    @ObservationIgnored private var measuring: Task<Void, Never>?
    @ObservationIgnored private var wasLimited = false
    @ObservationIgnored private var targetLog: Task<Void, Never>?
    @ObservationIgnored private var loggedTarget: Int?
    @ObservationIgnored private var lastAutoMode: Bool?
    /// Set by layout snapshots; never touches the display.
    @ObservationIgnored private var isPreview = false

    init?(id: CGDirectDisplayID, name: String, settings: AppSettings) {
        guard let framebuffer = BuiltInFramebuffer.find() else { return nil }
        self.id = id
        self.name = name
        self.settings = settings
        self.framebuffer = framebuffer
        sliderWriter = LatestValueWriter { [id] value in
            _ = await withTimeout { DisplayServices.setBrightness(id, value) }
        }
    }

    // MARK: - Mappings

    /// Quadratic so the slider feels even; slider 0.775 is about 600 nits.
    static func boostNits(forSlider slider: Double) -> Double {
        max(minBoostNits, maxBoostNits * slider * slider)
    }

    static func slider(forBoostNits nits: Double) -> Double {
        min(1, max(0, nits / maxBoostNits).squareRoot())
    }

    static func thermalCeiling(forCelsius celsius: Double) -> Double {
        let low = thermalRange.lowerBound, high = thermalRange.upperBound
        return maxBoostNits + (macOSMaxNits - maxBoostNits) * (min(max(celsius, low), high) - low) / (high - low)
    }

    // MARK: - State

    var followsAmbient: Bool {
        settings.boostAutoBrightness && lux != nil
    }

    /// Following the ambient light, but there's none to follow: a dark room, or something covers the sensor.
    var followsDarkness: Bool {
        boost == .on && followsAmbient && (lux ?? 0) < AmbientLight.darkness
    }

    /// Auto-brightness as it affects the display now: EasyDisplay's own while boosted, the system's otherwise.
    var autoBrightnessActive: Bool {
        boost == .on ? followsAmbient : autoBrightness
    }

    var headroom: Double {
        Double(NSScreen.screens.first { $0.displayID == id }?.maximumExtendedDynamicRangeColorComponentValue ?? 1)
    }

    /// Where boost is headed before the thermal limit.
    private var desiredNits: Double {
        if followsAmbient, let lux { return manualNits ?? settings.autoCurve.nits(forLux: lux) }
        return Self.boostNits(forSlider: slider)
    }

    var targetNits: Double {
        min(desiredNits, thermalCeiling)
    }

    /// Boost is being held below where it would be because of the temperature.
    var thermalLimited: Bool {
        boost == .on && thermalCeiling < desiredNits - 0.5
    }

    var nits: Double {
        boost == .on ? drivenNits : measuredNits
    }

    var isTransitioning: Bool {
        boost == .enabling || boost == .disabling
    }

    /// Boost is on, or on its way.
    var isBoosting: Bool {
        boost == .on || boost == .enabling
    }

    /// What there is to say about boost: what it's busy with, what holds it back, or why it didn't start.
    var boostStatus: String? {
        switch boost {
        case .off: error
        case .enabling: L("display.enabling")
        case .on: thermalLimited ? LF("display.thermal", thermalCeiling.whole) : nil
        case .disabling: L("display.disabling")
        }
    }

    // MARK: - Reading

    func refresh() async {
        guard !isPreview else { return }
        if boost == .off, let value = await readSlider() { slider = value }
        if boost == .off, let value = await readAutoBrightness() { autoBrightness = value }
        presetName = DisplayPresets.active(for: id)?.name ?? ""
        updateMeasuredNits()
    }

    private func readSlider() async -> Double? {
        await withTimeout { [id] in DisplayServices.brightness(id) } ?? nil
    }

    private func readAutoBrightness() async -> Bool? {
        await withTimeout { [id] in DisplayServices.autoBrightness(id) } ?? nil
    }

    private func setSystemSlider(_ value: Double) async {
        _ = await withTimeout { [id] in DisplayServices.setBrightness(id, value) }
    }

    private func setSystemAutoBrightness(_ on: Bool) async {
        _ = await withTimeout { [id] in DisplayServices.setAutoBrightness(id, on) }
    }

    private func updateMeasuredNits() {
        let level = framebuffer.nits(.level) ?? 0
        let nits = level / max(headroom, 1)
        if nits != measuredNits { measuredNits = nits }
        // The same threshold as the driver's: EasyDisplay's own lowest is 2 nits.
        setLit(level >= 0.5)
    }

    private func setLit(_ lit: Bool) {
        guard lit != isLit else { return }
        isLit = lit
        if lit { litSince = .now }
    }

    /// The display's temperature and the ambient light are being measured, rather than held from before it went off.
    var sensorsAreCurrent: Bool {
        isLit && Date.now.timeIntervalSince(litSince) >= Self.sensorsCatchUp
    }

    /// Follows macOS's own brightness ramp for a moment, ten times a second, so an indicator shows it settle.
    private func measureForAMoment() {
        measuring?.cancel()
        measuring = Task {
            for _ in 0..<15 {
                try? await Task.sleep(for: .milliseconds(100))
                guard !Task.isCancelled else { return }
                updateMeasuredNits()
            }
        }
    }

    /// Takes in a new second of sensor readings; the display's only regular work on the main thread.
    func update(_ sample: SensorSample) {
        guard !isPreview else { return }
        absorb(sample)
        guard boost == .on else {
            updateMeasuredNits()
            if observesSlider, sliderRead == nil, !sliderWriter.isBusy {
                sliderRead = Task {
                    if let value = await readSlider(), !sliderWriter.isBusy, boost == .off, value != slider { slider = value }
                    sliderRead = nil
                }
            }
            return
        }
        switchModeIfNeeded()
        learnIfSettled()
        // Following the light, the slider shows the brightness it's at, as Android's does since Pie.
        if followsAmbient, manualNits == nil {
            let position = Self.slider(forBoostNits: desiredNits)
            if abs(position - slider) > 0.0005 { slider = position }
        }
        steer()
    }

    private func absorb(_ sample: SensorSample) {
        if let reading = sample.displayCelsius {
            // Smoothed over about ten seconds, so sensor noise doesn't wobble the ceiling.
            let smoothed = celsius.map { $0 + (reading - $0) * 0.1 } ?? reading
            celsius = smoothed
            let ceiling = Self.thermalCeiling(forCelsius: smoothed).rounded()
            if ceiling != thermalCeiling { thermalCeiling = ceiling }
        }
        if thermalLimited != wasLimited {
            wasLimited = thermalLimited
            let shown = decimals(celsius ?? 0)
            Log.info("thermal", thermalLimited
                ? "螢幕 \(shown) °C，增亮上限降到 \(thermalCeiling.whole) nit"
                : "螢幕 \(shown) °C，上限 \(thermalCeiling.whole) nit，不再限制亮度")
        }
        guard boost == .on, let reading = sample.lux else { return }
        let first = lux == nil
        if ambient.add(reading, at: sample.time), let followed = ambient.ambient {
            lux = followed
            Log.info("auto", "環境光改為 \(decimals(followed)) lux")
        }
        // Nothing learned yet: the brightness on screen when boost started is the first choice, so turning boost on
        // never dims the display towards a default the user never picked. Once the user has chosen anywhere, the curve
        // is theirs: the brightness macOS happened to be at must not become the newest point, which the curve would
        // bend every other choice to.
        if first, let lux, settings.boostAutoBrightness, settings.autoCurve.points.isEmpty {
            let nits = max(drivenNits, Self.minBoostNits)
            settings.autoCurve.learn(lux: lux, nits: nits)
            Log.info("auto", "還沒有學過亮度，把開啟增亮時的 \(nits.whole) nit 當成 \(decimals(lux)) lux 的起點")
        }
    }

    // MARK: - Control

    func setSlider(_ value: Double) {
        guard !isPreview else {
            slider = value
            return
        }
        guard boost == .on else {
            slider = value
            sliderWriter.submit(value)
            measureForAMoment()
            return
        }
        lastManualChange = .now
        adjust(toPosition: value)
    }

    /// A brightness key: `step` is a fraction of the slider, negative to dim. Boosted, it moves the boosted
    /// brightness and leaves the system slider pinned; otherwise it moves the system slider, as macOS would.
    func brightnessKey(step: Double) {
        guard !isTransitioning else { return }
        if boost == .on, !isPreview {
            lastManualChange = .now
            adjust(toPosition: Self.slider(forBoostNits: desiredNits) + step)
        } else {
            setSlider(min(1, max(0, slider + step)))
        }
    }

    /// Sets the boosted brightness to a slider position. Following the ambient light, it's shown at once and becomes
    /// a learned point for this lighting once the adjustments stop.
    private func adjust(toPosition position: Double) {
        let position = min(1, max(0, position))
        slider = position
        if followsAmbient { manualNits = Self.boostNits(forSlider: position) }
        steer()
    }

    /// Learns the brightness the user settled on, then lets the curve (which now passes through it) take over.
    private func learnIfSettled() {
        guard let manual = manualNits, Date.now.timeIntervalSince(lastManualChange) >= Self.learnAfter else { return }
        if followsAmbient, let lux {
            settings.autoCurve.learn(lux: lux, nits: manual)
            Log.info("auto", "記住 \(decimals(lux)) lux 時選的亮度 \(manual.whole) nit")
        }
        manualNits = nil
    }

    func resetLearning() {
        Log.info("auto", "忘記所有學到的亮度（\(settings.autoCurve.points.count) 個）")
        settings.autoCurve.reset()
        manualNits = nil
        steer()
    }

    /// Hands the driver where to go, and how fast, when that changed.
    private func steer() {
        guard boost == .on, !isPreview else { return }
        let target = targetNits
        let manual = !followsAmbient || Date.now.timeIntervalSince(lastManualChange) < 1
        let pace: BacklightDriver.Pace = manual ? .quick : target > drivenNits ? .brighten : .dim
        if let steered, steered.nits == target, steered.pace == pace { return }
        steered = (target, pace)
        driver.steer(to: target, pace: pace)
        logTarget(target, manual: manual)
    }

    /// Where the brightness is headed and why, once a change has settled: a dragged slider or held key is one line,
    /// not one per step.
    private func logTarget(_ target: Double, manual: Bool) {
        let reason = thermalLimited ? "溫度限制"
            : manual ? (followsAmbient ? "手動調整（會學習）" : "手動調整")
            : "自動亮度（\(decimals(lux ?? 0)) lux）"
        targetLog?.cancel()
        targetLog = Task { [drivenNits] in
            try? await Task.sleep(for: .milliseconds(manual ? 600 : 0))
            guard !Task.isCancelled, target.whole != loggedTarget else { return }
            loggedTarget = target.whole
            Log.info("brightness", "目標亮度 \(drivenNits.whole) → \(target.whole) nit：\(reason)")
        }
    }

    /// Keeps the brightness on screen when boosted auto-brightness is switched on or off.
    private func switchModeIfNeeded() {
        let auto = followsAmbient
        defer { lastAutoMode = auto }
        guard let last = lastAutoMode, last != auto else { return }
        manualNits = nil
        if !auto { slider = Self.slider(forBoostNits: drivenNits) }
    }

    private func driverReported(_ event: BacklightDriver.Event) {
        switch event {
        case .off:
            setLit(false)
            Log.info("backlight", "背光關閉（螢幕休眠、闔上或鎖定），等系統重新點亮")
        case .on:
            setLit(true)
            Log.info("backlight", "背光重新點亮，回到原本的亮度")
            settleAfterWake()
        case .dimming: Log.info("backlight", "系統在螢幕休眠前調暗，跟著變暗")
        case .undimmed: Log.info("backlight", "使用者回來了，從調暗的亮度調回")
        case .overwritten: overwritten()
        case .interference(let burst): logInterference(burst)
        }
    }

    /// One line per burst of writes elsewhere: a warning when any of it could be seen, which is what a flicker is.
    private func logInterference(_ burst: BacklightDriver.Interference) {
        let seconds = decimals(burst.last - burst.first)
        let during = burst.moving ? "漸變中" : "維持亮度"
        guard let worst = burst.worst, burst.visible > 0 else {
            Log.info("backlight", "其他程式在 \(seconds) 秒內改寫背光 \(burst.writes) 次（\(during)），都在畫面顯示前寫回")
            return
        }
        Log.warn("backlight", "可能閃爍：其他程式在 \(seconds) 秒內改寫背光 \(burst.writes) 次（\(during)），"
            + "其中 \(burst.visible) 次會顯示；最大 \(worst.shown.whole) nit（當時維持 \(worst.held.whole) nit），"
            + "最長顯示 \(decimals(burst.longest * 1000)) ms")
    }

    /// Something else wrote the backlight (the driver has written it back, and logs it): wake, a preset change, a True
    /// Tone adjustment, or macOS moving its slider (Control Center, or a brightness key EasyDisplay couldn't take). If
    /// the slider moved, that is one step of brightness, up or down, and the slider is pinned again. Right after a
    /// wake, a slider off its maximum is macOS's own reset, not the user: it's pinned again and nothing else changes.
    private func overwritten() {
        guard boost == .on, sliderRead == nil, !sliderWriter.isBusy else { return }
        sliderRead = Task {
            defer { sliderRead = nil }
            guard let value = await readSlider(), boost == .on else { return }
            if value >= Self.pinnedSlider - 0.001 {
                pinPending = nil
                return
            }
            // Until the pin lands, corebrightnessd's ramp keeps reporting the old, lower slider: counting it again
            // is how one key press once ran the brightness down to the minimum.
            if let pinned = pinPending, Date.now.timeIntervalSince(pinned) < 2 { return }
            if Date.now.timeIntervalSince(wokeAt) < Self.wakeSettling {
                Log.info("wake", "喚醒後 macOS 把亮度滑桿重設為 \(decimals(value, 3))，固定回最大，亮度不變")
                pin()
                return
            }
            let step = value < Self.pinnedSlider ? -Self.keyStep : Self.keyStep
            Log.info("keys", "macOS 的亮度滑桿被移到 \(decimals(value, 3))（控制中心，或沒接手到的亮度鍵），當成\(step < 0 ? "調暗" : "調亮")一格後固定回最大")
            lastManualChange = .now
            adjust(toPosition: Self.slider(forBoostNits: desiredNits) + step)
            pin()
        }
    }

    private func pin() {
        pinPending = .now
        sliderWriter.submit(Self.pinnedSlider)
    }

    /// After the Mac or the display wakes, while boosted: puts back what macOS may have reset (its slider, which it
    /// resets to 0.5 after a system sleep, auto-brightness, the preset), at once rather than when macOS next writes the
    /// backlight. Until the slider is pinned again, macOS's EDR headroom is above 1 and it dims every SDR pixel by as
    /// much, so meanwhile the backlight follows the headroom to keep white where it was.
    func settleAfterWake() {
        guard boost == .on, !isPreview else { return }
        wokeAt = .now
        driver.watchClosely(for: 6)
        wakeCheck?.cancel()
        wakeCheck = Task {
            let white = targetNits
            let holding = holdWhite(white)
            defer {
                holding.cancel()
                // Settled, usually within a tenth of a second: only macOS's ramp to the pinned slider is left to undo.
                if !Task.isCancelled { driver.watchClosely(for: 2) }
                // Back to wherever boost is headed now, from the level the white was held at.
                steered = nil
                steer()
            }
            let start = Date.now
            var reset = false
            while !Task.isCancelled, boost == .on, Date.now.timeIntervalSince(start) < Self.wakeSettling {
                if let value = await readSlider() {
                    if value < Self.pinnedSlider - 0.001 {
                        if !reset { Log.info("wake", "喚醒後 macOS 把亮度滑桿重設為 \(decimals(value, 3))，固定回最大，亮度不變") }
                        reset = true
                        // Once a second at most: each pin restarts macOS's ramp to it.
                        if pinPending.map({ Date.now.timeIntervalSince($0) >= 1 }) ?? true { pin() }
                    } else if headroom <= 1.005 {
                        if reset {
                            Log.info("wake", "喚醒後已恢復（\(decimals(Date.now.timeIntervalSince(start))) 秒）：滑桿在最大、EDR headroom 1")
                        }
                        return
                    }
                }
                if await readAutoBrightness() == true {
                    Log.warn("wake", "喚醒後 macOS 打開了自動亮度，關掉")
                    await setSystemAutoBrightness(false)
                }
                try? await Task.sleep(for: .milliseconds(100))
            }
        }
    }

    // MARK: - Boost

    func setBoost(_ enabled: Bool) async {
        switch (enabled, boost) {
        case (true, .off): await enableBoost()
        case (false, .on):
            Log.info("boost", "關閉增亮")
            settings.boostWasOn = false
            await disableBoost()
        default: break
        }
    }

    private func enableBoost() async {
        boost = .enabling
        error = nil
        // Boost starts from the brightness on screen, so it waits for someone to be looking at it. Off, or dimmed before
        // display sleep, the display has nothing to start from: boost would start near the minimum, and learn that as
        // the choice for this light. Restored at launch, that's until the user is back.
        updateMeasuredNits()
        var waited = false
        while !isLit || BacklightDriver.userIdleSeconds >= BacklightDriver.idleBeforeDimming {
            if !waited { Log.info("boost", "螢幕沒亮或沒有人在用，等使用者回來再開啟增亮") }
            waited = true
            try? await Task.sleep(for: .seconds(1))
            updateMeasuredNits()
        }
        guard let sdr600 = DisplayPresets.sdr600(for: id), let current = DisplayPresets.active(for: id) else {
            return await failEnabling(L("boost.error_preset"))
        }
        guard let startSlider = await readSlider(),
              let startAuto = await readAutoBrightness()
        else {
            return await failEnabling(L("boost.error_unresponsive"))
        }
        // Still in the boost preset with a saved state, the display is as a crash left it: that state is what to go back to.
        let leftover = current.index == sdr600.index ? BoostRestoreState.load() : nil
        let caps = Dictionary(uniqueKeysWithValues: BacklightProperty.caps.compactMap { cap in framebuffer.raw(cap).map { (cap.rawValue, $0) } })
        // Held where it is from here on. Turning auto-brightness off, switching the preset and pinning the slider each
        // make corebrightnessd rewrite the backlight (pinned, towards 600 nits); every rewrite is put back before it
        // shows. The white on screen stays as it is while the preset changes the headroom.
        guard let level = driver.holdCurrent() else {
            // Off again in the meantime: back to waiting.
            boost = .off
            return await enableBoost()
        }
        driver.watchClosely(for: 5)
        let startNits = max(level / max(headroom, 1), Self.minBoostNits)
        (leftover ?? BoostRestoreState(presetIndex: current.index, slider: startSlider, autoBrightness: startAuto, caps: caps)).save()
        drivenNits = level
        let holding = holdWhite(startNits)
        await setSystemAutoBrightness(false)
        if current.index != sdr600.index {
            DisplayPresets.activate(index: sdr600.index, on: id)
            // Pinned at once, so the preset's own slider shows as briefly as it can, and again once the switch, which
            // resets the slider, is over.
            await setSystemSlider(Self.pinnedSlider)
            try? await Task.sleep(for: .seconds(2))
        }
        await setSystemSlider(Self.pinnedSlider)
        try? await Task.sleep(for: .milliseconds(800))
        holding.cancel()
        slider = Self.slider(forBoostNits: startNits)
        resetFollowing()
        autoBrightness = false
        presetName = sdr600.name
        boost = .on
        settings.boostWasOn = true
        // From the brightness on screen to where boost wants it (the learned curve, the thermal limit), eased as
        // auto-brightness would.
        let target = targetNits
        let pace: BacklightDriver.Pace = target > startNits ? .brighten : .dim
        steered = (target, pace)
        driver.steer(to: target, pace: pace)
        Log.info("boost", "開啟增亮：\(current.name) → \(sdr600.name)，從 \(startNits.whole) nit 到 \(target.whole) nit")
    }

    private func failEnabling(_ message: String) async {
        Log.error("boost", "無法開啟增亮：\(message)")
        error = message
        boost = .off
        await restoreLeftoverBoost()
    }

    /// After a crash, whether boost can carry on from the display as it was left, instead of undoing it all and starting
    /// over a few seconds later: two preset switches, each a flash. Only when the learned curve says how bright to be; the
    /// 600 nits macOS went to when EasyDisplay was gone aren't anyone's choice.
    var canCarryOnBoost: Bool {
        settings.boostAutoBrightness && !settings.autoCurve.points.isEmpty
    }

    private func disableBoost() async {
        boost = .disabling
        if let state = BoostRestoreState.load() { await restore(state) }
        boost = .off
        resetFollowing()
        await refresh()
    }

    private func resetFollowing() {
        lux = nil
        ambient = AmbientFilter()
        manualNits = nil
        lastAutoMode = nil
    }

    /// Keeps the white on screen at `white` nits while macOS changes the display's EDR headroom, until cancelled.
    /// Pixels are scaled by 1 / headroom, so the backlight follows it: switching from a preset with headroom 1.2 to
    /// one without would otherwise brighten the screen by as much at once.
    private func holdWhite(_ white: Double) -> Task<Void, Never> {
        Task {
            var last = 0.0
            while !Task.isCancelled {
                let headroom = max(headroom, 1)
                if abs(headroom - last) > 0.005 {
                    last = headroom
                    driver.steer(to: white * headroom, pace: .quick)
                }
                try? await Task.sleep(for: .milliseconds(50))
            }
        }
    }

    /// Undoes a boost, or one left behind by a crash or force-quit: at launch, when boost is turned off, and at quit.
    func restoreLeftoverBoost() async {
        guard boost != .disabling, let state = BoostRestoreState.load() else { return }
        boost = .disabling
        await restore(state)
        boost = .off
    }

    /// Gives the display back to macOS without a flicker. Holding the backlight while macOS changes its brightness
    /// means undoing every step of its ramps, a hundred a second, and each one shows for a moment. So the other way
    /// round: macOS is first made to want exactly the level on screen, which it can then take over without a change,
    /// and every change after that (the preset, auto-brightness ramping to its level) is macOS's own, smooth, with
    /// nothing in its way.
    private func restore(_ state: BoostRestoreState) async {
        Log.info("boost", "還原：預設模式 #\(state.presetIndex)、亮度滑桿 \(decimals(state.slider, 3))、自動亮度\(state.autoBrightness ? "開" : "關")")
        let savedCap = state.caps[BacklightProperty.cap.rawValue].map { Double($0) / 65536 } ?? Self.macOSMaxNits
        // A boost left behind by a crash is taken from where it is.
        if let held = driver.holdCurrent() {
            driver.watchClosely(for: 3)
            // macOS goes no higher than 600 nits.
            if held > Self.macOSMaxNits { await driver.ease(to: Self.macOSMaxNits) }
            let level = min(held, Self.macOSMaxNits)
            _ = await withTimeout { [id] in DisplayServices.setLinearBrightness(id, level / Self.macOSMaxNits) }
            try? await Task.sleep(for: .milliseconds(150))
            await driver.release(fallbackCap: savedCap)
            Log.info("boost", "背光在 \(decimals(level)) nit 交給 macOS")
        } else {
            // Off: nothing to see. Its old cap back, or it would hold macOS's backlight down once the display wakes.
            await driver.release(fallbackCap: savedCap)
            if let raw = state.caps[BacklightProperty.cap.rawValue] { framebuffer.setRaw(.cap, raw) }
        }
        DisplayPresets.activate(index: state.presetIndex, on: id)
        try? await Task.sleep(for: .seconds(1))
        if state.autoBrightness {
            // macOS eases from here to its own level for the light, over a few seconds.
            await setSystemAutoBrightness(true)
        } else if let from = await readSlider() {
            await fadeSlider(from: from, to: state.slider)
        } else {
            await setSystemSlider(state.slider)
        }
        for cap in [BacklightProperty.physicalLimit, .indicatorCap] {
            if let raw = state.caps[cap.rawValue], raw != framebuffer.raw(cap) { framebuffer.setRaw(cap, raw) }
        }
        BoostRestoreState.clear()
    }

    /// Moves macOS's slider to `to` in 0.75 s, in 45 small steps, each one a single write by macOS. At once, the
    /// slider would jump the brightness in one go.
    private func fadeSlider(from: Double, to: Double) async {
        guard abs(to - from) > 0.001 else { return }
        let steps = 45
        for step in 1...steps {
            await setSystemSlider(from + (to - from) * Double(step) / Double(steps))
            try? await Task.sleep(for: .milliseconds(16))
        }
    }
}

#if DEBUG
extension BuiltInDisplay {
    /// Shows the boosted state in layout snapshots without touching the display.
    func previewBoost(nits: Double, lux: Double? = nil) {
        isPreview = true
        slider = Self.slider(forBoostNits: nits)
        drivenNits = nits
        self.lux = lux
        boost = .on
    }
}
#endif

extension NSScreen {
    var displayID: CGDirectDisplayID? {
        (deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value
    }
}
