import SwiftUI

/// The menu bar panel, laid out like macOS's own Display menu: each display with its slider and what it can switch on,
/// what the built-in one is doing, and the app's own items.
struct TrayView: View {
    let manager: DisplayManager
    let language: LanguageSettings
    let updater: Updater
    let openSettings: () -> Void
    @State private var chart: MonitorChartModel

    init(manager: DisplayManager, language: LanguageSettings, updater: Updater, openSettings: @escaping () -> Void, chart: MonitorChartModel? = nil) {
        self.manager = manager
        self.language = language
        self.updater = updater
        self.openSettings = openSettings
        _chart = State(initialValue: chart ?? MonitorChartModel(monitor: manager.sensors, place: "tray", ranges: [.fiveMinutes, .hour, .day]))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if manager.settings.handlesBrightnessKeys, !manager.keysAvailable {
                KeyAccessNotice()
                Divider()
            }
            if let builtIn = manager.builtIn, manager.builtInOnline {
                BuiltInSection(display: builtIn, settings: manager.settings)
                Divider()
            }
            ForEach(manager.externals) { display in
                ExternalSection(display: display)
                Divider()
            }
            if !manager.builtInOnline, manager.externals.isEmpty {
                Text(L("tray.no_displays")).foregroundStyle(.secondary)
                Divider()
            }
            MonitorSummary(monitor: manager.sensors, model: chart, metrics: [.brightness, .power, .temperature])
            Divider()
            Footer(updater: updater, openSettings: openSettings)
        }
        .padding(.horizontal, 14)
        .padding(.top, 12)
        .padding(.bottom, 8)
        .frame(width: 300)
        .environment(\.locale, language.language.locale)
        // Rebuilds every string when the language changes.
        .id(language.language)
        .onWindowVisibilityChange { visible in
            manager.trayVisible = visible
            if visible { Task { await manager.refreshAll() } }
        }
    }
}

// MARK: - Displays

private struct DisplayTitle: View {
    let name: String
    let value: String?

    var body: some View {
        HStack(alignment: .firstTextBaseline) {
            Text(name).font(.headline).lineLimit(1).truncationMode(.middle).help(name)
            Spacer(minLength: 8)
            if let value { Text(value).monospacedDigit().foregroundStyle(.secondary) }
        }
        .accessibilityElement(children: .combine)
    }
}

private struct BuiltInSection: View {
    let display: BuiltInDisplay
    let settings: AppSettings

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            DisplayTitle(name: display.name, value: "\(display.nits.whole) nit")
            BuiltInSlider(display: display)
            VStack(spacing: 0) {
                ToggleRow(
                    symbol: "sun.max.fill", title: L("tray.boost"), status: display.boostStatus,
                    warns: display.error != nil || display.thermalLimited, isOn: display.isBoosting, isBusy: display.isTransitioning
                ) {
                    Task { await display.setBoost(!display.isBoosting) }
                }
                if display.boost == .on {
                    ToggleRow(
                        symbol: "sun.horizon.fill", title: L("boost.auto"),
                        status: display.followsAmbient ? display.lux.map { LF("display.ambient", $0.whole) } : nil,
                        isOn: settings.boostAutoBrightness
                    ) {
                        settings.boostAutoBrightness.toggle()
                    }
                }
            }
        }
    }
}

/// The built-in display's brightness, with a tick at 600 nits while boosted.
struct BuiltInSlider: View {
    let display: BuiltInDisplay

    var body: some View {
        BrightnessSlider(
            name: display.name,
            value: Binding(get: { display.slider }, set: { display.setSlider($0) }),
            tick: display.boost == .on ? BuiltInDisplay.slider(forBoostNits: BuiltInDisplay.macOSMaxNits) : nil
        )
        .disabled(display.isTransitioning)
    }
}

private struct ExternalSection: View {
    let display: ExternalDisplay

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            DisplayTitle(name: display.name, value: display.brightness.map(percent))
                .help(display.control.label)
            if display.isControllable {
                BrightnessSlider(name: display.name, value: Binding(get: { display.brightness ?? 0 }, set: { display.setBrightness($0) }))
                    .disabled(display.brightness == nil)
            } else {
                Text(display.control.label).font(.caption).foregroundStyle(.secondary)
            }
        }
    }
}

private struct KeyAccessNotice: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Label(L("tray.keys_title"), systemImage: "exclamationmark.triangle.fill").font(.headline).symbolRenderingMode(.multicolor)
            Text(L("tray.keys_text")).font(.caption).foregroundStyle(.secondary)
            Button(L("settings.keys_allow"), action: BrightnessKeys.askForAccess).controlSize(.small)
        }
        .fixedSize(horizontal: false, vertical: true)
    }
}

// MARK: - Footer

private struct Footer: View {
    let updater: Updater
    let openSettings: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            // Only when a newer build is out.
            if let release = updater.available {
                MenuRow(action: updater.showAvailable) {
                    HStack {
                        Text(updateTitle(release))
                        Spacer()
                        updateProgress
                    }
                }
                .disabled(updater.isBusy)
            }
            item(L("action.settings"), key: ",", action: openSettings)
            item(L("action.quit"), key: "q") { NSApp.terminate(nil) }
            Text("\(LF("settings.version", updater.build.label)) · \(L(updater.build.isPrerelease ? "update.kind_prerelease" : "update.kind_release"))")
                .font(.caption)
                .foregroundStyle(.tertiary)
                .padding(.top, 4)
        }
        .padding(.top, -4)
    }

    /// A menu item with its keyboard shortcut on the right, as menus show them.
    private func item(_ title: String, key: Character, action: @escaping () -> Void) -> some View {
        MenuRow(shortcut: KeyboardShortcut(KeyEquivalent(key)), action: action) {
            HStack {
                Text(title)
                Spacer()
                Text("⌘\(key.uppercased())").foregroundStyle(.tertiary).accessibilityHidden(true)
            }
        }
    }

    @ViewBuilder private var updateProgress: some View {
        switch updater.phase {
        case .downloading(let percent):
            ProgressView(value: Double(percent), total: 100).progressViewStyle(.circular).controlSize(.small)
        case .installing:
            ProgressView().controlSize(.small)
        default:
            Image(systemName: "arrow.down.circle.fill").foregroundStyle(.tint)
        }
    }

    private func updateTitle(_ release: Release) -> String {
        switch updater.phase {
        case .downloading(let percent): LF("update.downloading", "\(percent)%")
        case .installing: L("update.installing")
        default: LF("update.tray", release.label)
        }
    }
}
