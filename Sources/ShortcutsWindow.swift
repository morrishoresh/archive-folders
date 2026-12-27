import AppKit
import SwiftUI

/// Shortcuts that work in the same place, under one heading.
struct ShortcutSection: Identifiable {
    struct Shortcut: Identifiable {
        let id = UUID()
        /// Alternatives, each shown as its own key cap.
        let keys: [String]
        let action: String

        init(_ keys: String..., action: String) {
            self.keys = keys
            self.action = action
        }
    }

    let id = UUID()
    let title: String
    let shortcuts: [Shortcut]

    init(_ title: String, _ shortcuts: [Shortcut]) {
        self.title = title
        self.shortcuts = shortcuts
    }
}

/// Lists the app's shortcuts and what they do. Esc or ⌘W closes it.
final class ShortcutsWindow: NSPanel {
    private static var shared: ShortcutsWindow?

    /// Opens the window, or brings it to the front when it is open already.
    @MainActor
    static func show(_ sections: [ShortcutSection]) {
        let window = shared ?? ShortcutsWindow(sections)
        shared = window
        if !window.isVisible { window.center() }
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
    }

    @MainActor
    private init(_ sections: [ShortcutSection]) {
        super.init(contentRect: .zero, styleMask: [.titled, .closable], backing: .buffered, defer: false)
        title = "Keyboard Shortcuts"
        isReleasedWhenClosed = false
        hidesOnDeactivate = false
        collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
        let content = NSHostingView(rootView: ShortcutsView(sections: sections))
        let screenHeight = NSScreen.main?.visibleFrame.height ?? 800
        let size = NSSize(width: ShortcutsView.width, height: min(content.fittingSize.height, screenHeight * 0.8))
        let scroll = NSHostingView(rootView: ScrollView { ShortcutsView(sections: sections) }
            .frame(width: size.width, height: size.height))
        contentView = scroll
        setContentSize(size)
    }

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    override func cancelOperation(_ sender: Any?) { close() }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if event.modifierFlags.intersection([.command, .option, .control, .shift]) == .command,
           event.charactersIgnoringModifiers?.lowercased() == "w" {
            close()
            return true
        }
        return super.performKeyEquivalent(with: event)
    }
}

private struct ShortcutsView: View {
    static let width: CGFloat = 540
    private static let keysWidth: CGFloat = 180

    let sections: [ShortcutSection]

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            ForEach(sections) { section in
                VStack(alignment: .leading, spacing: 7) {
                    Text(section.title).font(.headline)
                    ForEach(section.shortcuts) { shortcut in
                        HStack(alignment: .firstTextBaseline, spacing: 14) {
                            HStack(spacing: 5) {
                                ForEach(shortcut.keys, id: \.self, content: keyCap)
                            }
                            .frame(width: Self.keysWidth, alignment: .trailing)
                            Text(shortcut.action)
                                .fixedSize(horizontal: false, vertical: true)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .accessibilityElement(children: .combine)
                    }
                }
            }
        }
        .padding(20)
        .frame(width: Self.width, alignment: .leading)
    }

    private func keyCap(_ key: String) -> some View {
        Text(key)
            .font(.system(size: 12, weight: .medium))
            .lineLimit(1)
            .fixedSize()
            .padding(.horizontal, 7)
            .padding(.vertical, 2)
            .background(RoundedRectangle(cornerRadius: 5).fill(Color.primary.opacity(0.08)))
            .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(Color.primary.opacity(0.15)))
    }
}
