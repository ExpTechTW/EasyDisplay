import AppKit
import SwiftUI

/// A brightness slider between a dim and a bright sun, as macOS draws its own.
struct BrightnessSlider: View {
    let name: String
    @Binding var value: Double
    /// Where boost goes past what the panel normally shows.
    var tick: Double?

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "sun.min.fill")
            Group {
                if let tick {
                    Slider(value: $value, in: 0...1) { label } ticks: { SliderTick(tick) }.help(L("boost.tick_help"))
                } else {
                    Slider(value: $value, in: 0...1) { label }
                }
            }
            .labelsHidden()
            Image(systemName: "sun.max.fill")
        }
        .font(.callout)
        .foregroundStyle(.secondary)
    }

    private var label: some View { Text(LF("a11y.brightness", name)) }
}

/// Something that can be switched on, as in macOS's Display and Wi-Fi menus: its round icon is filled while it's on, and
/// the whole row is the button.
struct ToggleRow: View {
    let symbol: String
    let title: String
    var status: String?
    var warns = false
    let isOn: Bool
    var isBusy = false
    let toggle: () -> Void

    var body: some View {
        MenuRow(action: toggle) {
            HStack(spacing: 8) {
                Image(systemName: symbol)
                    .font(.callout.weight(.medium))
                    .foregroundStyle(isOn ? AnyShapeStyle(.white) : AnyShapeStyle(.primary))
                    .frame(width: 26, height: 26)
                    .background(isOn ? AnyShapeStyle(.tint) : AnyShapeStyle(.fill.secondary), in: .circle)
                VStack(alignment: .leading, spacing: 0) {
                    Text(title)
                    if let status {
                        Text(status).font(.caption).foregroundStyle(warns ? AnyShapeStyle(.orange) : AnyShapeStyle(.secondary)).lineLimit(2)
                    }
                }
                Spacer(minLength: 0)
                if isBusy { ProgressView().controlSize(.small) }
            }
        }
        .disabled(isBusy)
        .accessibilityAddTraits(isOn ? [.isToggle, .isSelected] : .isToggle)
    }
}

/// A full-width row like an item in a system menu: highlighted under the pointer, and clickable all across.
struct MenuRow<Label: View>: View {
    var shortcut: KeyboardShortcut?
    let action: () -> Void
    @ViewBuilder let label: Label
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            label
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 6)
                .padding(.vertical, 4)
                .background(hovering ? AnyShapeStyle(.fill.tertiary) : AnyShapeStyle(.clear), in: .rect(cornerRadius: 6))
                .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .keyboardShortcut(shortcut)
        .onHover { hovering = $0 }
        // The panel hides without an exit event; don't come back highlighted.
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didResignKeyNotification)) { _ in hovering = false }
        // The highlight reaches past the text, which stays in line with everything else.
        .padding(.horizontal, -6)
    }
}

/// Release or pre-release, in the colors GitHub gives them.
struct ReleaseBadge: View {
    let prerelease: Bool

    var body: some View {
        let color: Color = prerelease ? .orange : .green
        Text(L(prerelease ? "update.kind_prerelease" : "update.kind_release"))
            .font(.caption.weight(.medium))
            .foregroundStyle(color)
            .padding(.horizontal, 6)
            .padding(.vertical, 1)
            .background(color.opacity(0.14), in: .capsule)
    }
}

extension View {
    /// Tells whether the window this is in can be seen: open, and not minimized, covered or on another Space. SwiftUI's
    /// `onAppear` doesn't know, and a menu bar panel keeps its views while it's closed.
    func onWindowVisibilityChange(_ changed: @escaping (Bool) -> Void) -> some View {
        background(VisibilityReader(changed: changed))
    }
}

private struct VisibilityReader: NSViewRepresentable {
    let changed: (Bool) -> Void

    final class Reader: NSView {
        var changed: (Bool) -> Void = { _ in }
        private var isVisible = false

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            let center = NotificationCenter.default
            center.removeObserver(self)
            if let window {
                center.addObserver(self, selector: #selector(update), name: NSWindow.didChangeOcclusionStateNotification, object: window)
            }
            update()
        }

        @objc private func update() {
            let visible = window?.occlusionState.contains(.visible) ?? false
            guard visible != isVisible else { return }
            isVisible = visible
            // Not while SwiftUI is updating the views.
            Task { changed(visible) }
        }
    }

    func makeNSView(context: Context) -> Reader { Reader() }
    func updateNSView(_ reader: Reader, context: Context) { reader.changed = changed }
}
