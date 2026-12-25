import SwiftUI

@main
struct EasyDisplayApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    var body: some Scene {
        MenuBarExtra {
            TrayView(manager: appDelegate.manager, language: appDelegate.language, updater: appDelegate.updater) {
                SettingsWindow.shared.show()
            }
        } label: {
            MenuBarLabel(manager: appDelegate.manager)
        }
        .menuBarExtraStyle(.window)
    }
}

/// A sun, filled while the built-in display is boosted, and its brightness beside it.
private struct MenuBarLabel: View {
    let manager: DisplayManager

    var body: some View {
        let display = manager.builtInOnline ? manager.builtIn : nil
        HStack(spacing: 3) {
            Image(nsImage: display?.boost == .on ? MenuBarIcon.boosted : MenuBarIcon.normal)
            if let display {
                Text("\(display.nits.whole) nit").monospacedDigit()
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("EasyDisplay")
    }
}

/// The app icon's sun, in the menu bar's color.
@MainActor
enum MenuBarIcon {
    static let normal = load("MenuBar", fallback: "sun.max")
    static let boosted = load("MenuBarBoosted", fallback: "sun.max.fill")

    private static func load(_ name: String, fallback symbol: String) -> NSImage {
        let image = resources.url(forResource: name, withExtension: "svg").flatMap(NSImage.init(contentsOf:))
            ?? NSImage(systemSymbolName: symbol, accessibilityDescription: nil) ?? NSImage()
        image.isTemplate = true
        return image
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    let language = LanguageSettings()
    let settings = AppSettings()
    let updater = Updater()
    private(set) lazy var manager = DisplayManager(settings: settings, database: Self.openDatabase())
    private var terminationSignal: DispatchSourceSignal?
    private var quitting = false

    override init() {
        // Before anything else, so the log has the launch from its first line.
        Log.start(folder: MonitorDatabase.defaultURL.deletingLastPathComponent().appendingPathComponent("logs", isDirectory: true))
        let os = ProcessInfo.processInfo.operatingSystemVersion
        Log.info("app", "啟動 EasyDisplay \(BuildInfo.current.label)（macOS \(os.majorVersion).\(os.minorVersion).\(os.patchVersion) \(Self.sysctl("kern.osversion"))，\(Self.sysctl("hw.model"))）")
        Self.yieldToRunningCopy()
        super.init()
    }

    /// Only one copy may run. Two copies (say `build/` and `/Applications`; LaunchServices only stops a second launch
    /// of the same path) each take the other's backlight writes for foreign ones and revert them, so the screen
    /// flashes between their two levels hundreds of times a second. Each also takes the other's pinned slider for a
    /// key step and learns it, and the newcomer sees `boost.wasOn` and "restores" a boost that is still running.
    /// This runs before the display, keys or boost state are touched, so the copy already running is left alone and
    /// is asked to show Settings, as opening it again would. The updater's relaunch waits for the old pid to exit.
    private static func yieldToRunningCopy() {
        guard let id = Bundle.main.bundleIdentifier else { return }
        let me = ProcessInfo.processInfo.processIdentifier
        guard let other = NSRunningApplication.runningApplications(withBundleIdentifier: id)
            .first(where: { $0.processIdentifier != me && !$0.isTerminated }) else { return }
        Log.warn("app", "已有另一份 EasyDisplay 在執行（pid \(other.processIdentifier)，\(other.bundleURL?.path ?? "?")），這份（\(Bundle.main.bundlePath)）直接結束")
        Log.flush()
        if let url = other.bundleURL { NSWorkspace.shared.open(url) }
        exit(0)
    }

    /// A string from sysctl: `hw.model` is the Mac's model (Mac16,6), `kern.osversion` the macOS build (26A5416b).
    private static func sysctl(_ name: String) -> String {
        var size = 0
        sysctlbyname(name, nil, &size, nil, 0)
        var bytes = [CChar](repeating: 0, count: max(size, 1))
        sysctlbyname(name, &bytes, &size, nil, 0)
        return String(decoding: bytes.prefix { $0 != 0 }.map(UInt8.init), as: UTF8.self)
    }

    /// Without the database the monitor still shows live readings, just no history.
    private static func openDatabase() -> MonitorDatabase? {
        do {
            return try MonitorDatabase()
        } catch {
            Log.error("monitor", "無法開啟監測資料庫，只顯示即時數值：\(error)")
            return nil
        }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Menu bar only, also when started without the app bundle (e.g. `swift run`).
        NSApp.setActivationPolicy(.accessory)
        SettingsWindow.shared.configure(.init(manager: manager, settings: settings, language: language, updater: updater))
        manager.start()
        updater.start()

        // `kill` sends SIGTERM, which would otherwise end the app without restoring a boosted display.
        signal(SIGTERM, SIG_IGN)
        let source = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
        source.setEventHandler {
            MainActor.assumeIsolated { NSApp.quitOutsideMainQueue() }
        }
        source.resume()
        terminationSignal = source
    }

    /// Undoing a boost takes a few seconds of preset and slider changes; quitting waits for it.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard !quitting else { return .terminateLater }
        quitting = true
        Task {
            await manager.prepareToQuit()
            NSApp.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }

    /// Opening EasyDisplay again (Finder, Spotlight) shows Settings; that also helps when the menu bar icon is hidden.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        SettingsWindow.shared.show()
        return false
    }
}

extension NSApplication {
    /// Quits from code that runs as a main queue block: a Swift main actor task, or a GCD source like the SIGTERM one.
    /// `terminate` there would hang for good. `applicationShouldTerminate` answers `.terminateLater` and restores the
    /// display in a main actor task, and AppKit waits for that in a nested run loop; but a run loop nested in a main
    /// queue block never drains the main queue again, so the task never starts (SIGTERM hung the app on 2026-11-17,
    /// with no "結束" logged). Performed from the run loop instead, the nested loop drains it as usual. A button or menu
    /// action is already on the run loop and may call `terminate` directly.
    func quitOutsideMainQueue() {
        performSelector(onMainThread: #selector(terminate(_:)), with: nil, waitUntilDone: false)
    }
}
