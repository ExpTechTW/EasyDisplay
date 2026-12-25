import AppKit
import Observation
import SwiftUI

enum SettingsPage: String, CaseIterable, Identifiable {
    case general, boost, monitor, updates, about

    /// The sidebar's groups: how EasyDisplay behaves, what it has measured, and EasyDisplay itself.
    static let groups: [[SettingsPage]] = [[.general, .boost], [.monitor], [.updates, .about]]

    var id: Self { self }
    var title: String { L("settings.page.\(rawValue)") }

    var symbol: String {
        switch self {
        case .general: "gearshape"
        case .boost: "sun.max"
        case .monitor: "chart.xyaxis.line"
        case .updates: "arrow.down.circle"
        case .about: "info.circle"
        }
    }
}

/// Which page the Settings window shows, remembered for next time.
@MainActor
@Observable
final class SettingsNavigation {
    var page: SettingsPage {
        didSet { UserDefaults.standard.set(page.rawValue, forKey: "settings.page") }
    }

    init() {
        page = UserDefaults.standard.string(forKey: "settings.page").flatMap(SettingsPage.init(rawValue:)) ?? .general
    }
}

/// The Settings window, managed directly: SwiftUI's Settings scene doesn't reliably open, or come to the front,
/// from a menu bar app.
@MainActor
final class SettingsWindow {
    struct Models {
        let manager: DisplayManager
        let settings: AppSettings
        let language: LanguageSettings
        let updater: Updater
    }

    static let shared = SettingsWindow()

    private var window: NSWindow?
    private var closing: NSObjectProtocol?
    private var models: Models?
    private let navigation = SettingsNavigation()

    /// Hands over what the window shows; done once at launch.
    func configure(_ models: Models) {
        self.models = models
    }

    func show() {
        guard let models else { return }
        let window = self.window ?? makeWindow(models)
        self.window = window
        if !window.isVisible { window.center() }
        NSApp.activate()
        window.makeKeyAndOrderFront(nil)
        // Visible even when macOS doesn't hand EasyDisplay the focus.
        window.orderFrontRegardless()
    }

    private func makeWindow(_ models: Models) -> NSWindow {
        let root = SettingsRoot(navigation: navigation, language: models.language) { [weak self] title in
            self?.window?.title = title
        }
        .environment(models.manager)
        .environment(models.settings)
        .environment(models.language)
        .environment(models.updater)
        let controller = NSHostingController(rootView: root)
        controller.sizingOptions = []
        let window = NSWindow(contentViewController: controller)
        window.styleMask = [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView]
        window.isReleasedWhenClosed = false
        window.title = navigation.page.title
        window.setContentSize(NSSize(width: 740, height: 600))
        window.contentMinSize = NSSize(width: 660, height: 440)
        window.setFrameAutosaveName("EasyDisplay.settings")
        // A closed window is let go, so its live charts don't keep redrawing behind the scenes.
        closing = NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: window, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.window = nil
                if let closing = self?.closing { NotificationCenter.default.removeObserver(closing) }
                self?.closing = nil
            }
        }
        return window
    }
}

private struct SettingsRoot: View {
    @Bindable var navigation: SettingsNavigation
    let language: LanguageSettings
    /// The window's title isn't SwiftUI's: NSHostingController doesn't pass `navigationTitle` on.
    let setTitle: (String) -> Void
    @FocusState private var sidebarFocused: Bool

    var body: some View {
        NavigationSplitView {
            List(selection: Binding(get: { navigation.page }, set: { if let page = $0 { navigation.page = page } })) {
                ForEach(SettingsPage.groups, id: \.self) { group in
                    Section {
                        ForEach(group) { Label($0.title, systemImage: $0.symbol).tag($0) }
                    }
                }
            }
            .navigationSplitViewColumnWidth(min: 170, ideal: 180, max: 220)
            .focused($sidebarFocused)
        } detail: {
            Group {
                switch navigation.page {
                case .general: GeneralPage()
                case .boost: BoostPage()
                case .monitor: MonitorPage()
                case .updates: UpdatesPage()
                case .about: AboutPage()
                }
            }
            .formStyle(.grouped)
        }
        // The sidebar has the keyboard, as in System Settings, rather than whatever control comes first.
        .defaultFocus($sidebarFocused, true)
        .environment(\.locale, language.language.locale)
        // Rebuilds every string when the language changes.
        .id(language.language)
        .onAppear { setTitle(navigation.page.title) }
        .onChange(of: navigation.page) { setTitle(navigation.page.title) }
        .onChange(of: language.language) { setTitle(navigation.page.title) }
    }
}
