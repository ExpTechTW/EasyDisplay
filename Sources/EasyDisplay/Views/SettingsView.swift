import ServiceManagement
import SwiftUI

struct GeneralPage: View {
    @Environment(LanguageSettings.self) private var language
    @Environment(DisplayManager.self) private var manager
    @Environment(AppSettings.self) private var settings
    @State private var launchAtLogin = false
    @State private var loginMessage: String?

    var body: some View {
        @Bindable var language = language
        @Bindable var settings = settings
        Form {
            Section {
                Toggle(isOn: Binding(get: { launchAtLogin }, set: { setLaunchAtLogin($0) })) {
                    Text(L("settings.launch_at_login"))
                    Text(loginMessage ?? L("settings.launch_at_login_hint"))
                        .foregroundStyle(loginMessage == nil ? AnyShapeStyle(.secondary) : AnyShapeStyle(.orange))
                }
                Picker(L("language.title"), selection: $language.language) {
                    ForEach(AppLanguage.allCases) { Text($0.displayName).tag($0) }
                }
            }

            Section(L("settings.keys")) {
                Toggle(isOn: $settings.handlesBrightnessKeys) {
                    Text(L("settings.keys_handle"))
                    Text(L("settings.keys_hint"))
                }
                if settings.handlesBrightnessKeys, !manager.keysAvailable {
                    LabeledContent {
                        Button(L("settings.keys_allow"), action: BrightnessKeys.askForAccess)
                    } label: {
                        Text(L("settings.keys_access"))
                        Text(L("settings.keys_needed"))
                    }
                }
            }

            Section {
                LabeledContent {
                    Button(L("settings.logs_open")) { openLogs() }
                        .disabled(Log.folder == nil)
                } label: {
                    Text(L("settings.logs"))
                    Text(LF("settings.logs_hint", Log.keptDays))
                }
            }
        }
        .onAppear(perform: refreshLoginState)
    }

    private func openLogs() {
        guard let folder = Log.folder else { return }
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        NSWorkspace.shared.open(folder)
    }

    private func setLaunchAtLogin(_ enabled: Bool) {
        do {
            if enabled {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
            loginMessage = nil
        } catch {
            loginMessage = error.localizedDescription
        }
        refreshLoginState()
    }

    private func refreshLoginState() {
        let status = SMAppService.mainApp.status
        launchAtLogin = status == .enabled || status == .requiresApproval
        if status == .requiresApproval { loginMessage = L("settings.login_needs_approval") }
    }
}

struct BoostPage: View {
    @Environment(DisplayManager.self) private var manager
    @Environment(AppSettings.self) private var settings

    var body: some View {
        @Bindable var settings = settings
        let display = manager.builtInOnline ? manager.builtIn : nil
        Form {
            if let display {
                Section {
                    Toggle(isOn: Binding(get: { display.isBoosting }, set: { enabled in Task { await display.setBoost(enabled) } })) {
                        Text(L("tray.boost"))
                        Text(display.boostStatus ?? LF("boost.hint_off", Int(BuiltInDisplay.maxBoostNits)))
                            .foregroundStyle(display.error == nil && !display.thermalLimited ? AnyShapeStyle(.secondary) : AnyShapeStyle(.orange))
                    }
                    .disabled(display.isTransitioning)
                    HStack(spacing: 12) {
                        Text(L("monitor.brightness"))
                        Spacer()
                        BuiltInSlider(display: display).frame(maxWidth: 260)
                        Text("\(display.nits.whole) nit").monospacedDigit().foregroundStyle(.secondary).frame(width: 64, alignment: .trailing)
                    }
                    Toggle(isOn: $settings.restoreBoostAtLaunch) {
                        Text(L("settings.boost_at_launch"))
                        Text(L("settings.boost_at_launch_hint"))
                    }
                } footer: {
                    Footnote(L("settings.boost_footer"))
                }
            } else {
                Section {
                    Text(L("settings.no_builtin")).foregroundStyle(.secondary)
                }
            }

            Section {
                Toggle(isOn: $settings.boostAutoBrightness) {
                    Text(L("settings.boost_auto"))
                    Text(L("settings.boost_auto_hint"))
                }
                if settings.boostAutoBrightness {
                    AutoCurveChart(curve: settings.autoCurve, display: display).padding(.vertical, 6)
                    LabeledContent {
                        Button(L("curve.reset")) { manager.builtIn?.resetLearning() ?? settings.autoCurve.reset() }
                            .disabled(settings.autoCurve.points.isEmpty)
                    } label: {
                        Text(LF("curve.points", settings.autoCurve.points.count))
                    }
                }
            } footer: {
                if settings.boostAutoBrightness {
                    Footnote(L(display?.followsDarkness == true ? "curve.dark" : "curve.footer"))
                }
            }

            if let display {
                Section {
                    LabeledContent(L("settings.current_preset"), value: display.presetName)
                    if display.boost == .on, let lux = display.lux {
                        LabeledContent(L("settings.ambient_light"), value: Metric.ambient.format(lux) + " lux")
                    }
                    if let celsius = display.celsius {
                        LabeledContent(L("settings.thermal_now"), value: decimals(celsius) + " °C")
                    }
                    LabeledContent {
                        Text("\(display.thermalCeiling.whole) nit")
                    } label: {
                        let hot = BuiltInDisplay.thermalRange
                        Text(L("settings.thermal"))
                        Text(LF("settings.thermal_hint", Int(hot.lowerBound), Int(hot.upperBound), Int(BuiltInDisplay.macOSMaxNits)))
                    }
                } header: {
                    Text(L("settings.boost_now"))
                }
                .monospacedDigit()
            }
        }
    }
}

/// Small print under a section.
private struct Footnote: View {
    let text: String

    init(_ text: String) {
        self.text = text
    }

    var body: some View {
        Text(text)
            .font(.caption)
            .foregroundStyle(.secondary)
            .multilineTextAlignment(.leading)
            .frame(maxWidth: .infinity, alignment: .leading)
            .fixedSize(horizontal: false, vertical: true)
            // In line with the section's own text.
            .padding(.horizontal, 10)
    }
}

struct MonitorPage: View {
    @Environment(DisplayManager.self) private var manager
    @Environment(AppSettings.self) private var settings
    @State var chart: MonitorChartModel?
    @State private var confirmingClear = false

    var body: some View {
        @Bindable var settings = settings
        let monitor = manager.sensors
        Form {
            Section {
                if let chart {
                    MonitorCharts(monitor: monitor, model: chart).padding(.vertical, 6)
                }
            }

            MonitorAnalysisSection(monitor: monitor)

            Section {
                Picker(selection: $settings.monitorRetentionDays) {
                    ForEach(AppSettings.retentionChoices, id: \.self) { Text(LF("monitor.retention_days", $0)).tag($0) }
                } label: {
                    Text(L("monitor.retention"))
                    Text(L("monitor.retention_hint"))
                }
                Button(L("monitor.clear"), role: .destructive) { confirmingClear = true }
                    .disabled(monitor.database == nil)
            } header: {
                Text(L("monitor.data"))
            } footer: {
                Footnote(L("monitor.data_hint"))
            }
        }
        .confirmationDialog(L("monitor.clear_confirm"), isPresented: $confirmingClear) {
            Button(L("monitor.clear_action"), role: .destructive) {
                Task { await monitor.clearHistory() }
            }
        }
        .onAppear {
            if chart == nil { chart = MonitorChartModel(monitor: monitor, place: "settings") }
        }
        .onChange(of: settings.monitorRetentionDays) {
            Task { await monitor.prune() }
        }
    }
}

struct UpdatesPage: View {
    @Environment(Updater.self) private var updater
    @Environment(LanguageSettings.self) private var language

    var body: some View {
        Form {
            Section {
                LabeledContent(L("update.current")) {
                    HStack(spacing: 8) {
                        Text(updater.build.label).monospacedDigit().textSelection(.enabled)
                        ReleaseBadge(prerelease: updater.build.isPrerelease)
                    }
                }
                HStack(spacing: 8) {
                    status
                    Spacer(minLength: 8)
                    if updater.available != nil, !updater.isBusy {
                        Button(L("update.view_changes")) { updater.openReleasePage() }
                        Button(L("update.install")) { updater.install() }
                            .buttonStyle(.borderedProminent)
                    } else {
                        Button(L("update.check_now")) { updater.check() }
                            .disabled(updater.isBusy || updater.unavailableReason != nil)
                    }
                }
            } footer: {
                if let last = updater.preferences.lastCheck, updater.unavailableReason == nil {
                    Footnote(LF("update.last_checked", last.formatted(.dateTime.month().day().hour().minute().locale(language.language.locale))))
                }
            }

            if updater.unavailableReason == nil {
                Section {
                    Toggle(isOn: Binding(get: { updater.preferences.checksAutomatically }, set: { updater.setChecksAutomatically($0) })) {
                        Text(L("update.automatic"))
                        Text(L("update.automatic_hint"))
                    }
                    Toggle(isOn: Binding(get: { updater.channel == .prerelease }, set: { updater.setReceivesPrereleases($0) })) {
                        Text(L("update.prerelease"))
                        Text(L("update.prerelease_hint"))
                    }
                }
            }
        }
    }

    @ViewBuilder private var status: some View {
        if let reason = updater.unavailableReason {
            Text(reason).foregroundStyle(.secondary)
        } else {
            switch updater.phase {
            case .idle:
                if let release = updater.available { Text(LF("update.available", release.label)) }
            case .checking:
                HStack(spacing: 6) {
                    ProgressView().controlSize(.small)
                    Text(L("update.checking")).foregroundStyle(.secondary)
                }
            case .upToDate:
                Label(L("update.up_to_date"), systemImage: "checkmark.circle.fill")
                    .foregroundStyle(.secondary)
            case .downloading(let percent):
                VStack(alignment: .leading, spacing: 4) {
                    Text(LF("update.downloading", "\(percent)%")).foregroundStyle(.secondary)
                    ProgressView(value: Double(percent), total: 100)
                }
            case .installing:
                HStack(spacing: 6) {
                    ProgressView().controlSize(.small)
                    Text(L("update.installing")).foregroundStyle(.secondary)
                }
            case .failed(let failure):
                Text(failure.message)
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

struct AboutPage: View {
    @Environment(Updater.self) private var updater

    var body: some View {
        Form {
            Section {
                HStack(spacing: 16) {
                    Image(nsImage: NSApp.applicationIconImage)
                        .resizable()
                        .frame(width: 72, height: 72)
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 4) {
                        Text("EasyDisplay").font(.title.bold())
                        Text(L("app.tagline")).foregroundStyle(.secondary)
                        HStack(spacing: 6) {
                            Text(LF("settings.version", updater.build.label)).monospacedDigit().textSelection(.enabled)
                            ReleaseBadge(prerelease: updater.build.isPrerelease)
                        }
                        .font(.callout)
                    }
                }
                .padding(.vertical, 6)
            }

            Section {
                link(L("about.github"), path: "")
                link(L("about.changelog"), path: "/releases")
                link(L("about.issues"), path: "/issues")
            }
        }
    }

    private func link(_ title: String, path: String) -> some View {
        let repository = updater.build.repository ?? "ExpTechTW/EasyDisplay"
        return Link(destination: URL(string: "https://github.com/\(repository)\(path)")!) {
            LabeledContent(title) { Image(systemName: "arrow.up.forward") }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}
