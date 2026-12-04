import AppKit
import ScwroteCore
import SwiftUI

/// A page of the Settings window, in toolbar order.
enum SettingsPage: Int, CaseIterable {
    case general, ai

    var label: String {
        switch self {
        case .general: "General"
        case .ai: "AI"
        }
    }

    var symbol: String {
        switch self {
        case .general: "gearshape"
        case .ai: "sparkles"
        }
    }
}

/// The Settings window (Cmd+,): one per process, its pages in a toolbar. The
/// tab controller sizes the window to the page shown (keeping its top edge)
/// and titles it with the page's name. Kept when closed, so the next Cmd+,
/// shows the same window at the same page.
@MainActor
final class SettingsWindowController: NSWindowController {
    private var hasBeenShown = false
    private let tabs: NSTabViewController

    init(store: SettingsStore) {
        tabs = NSTabViewController()
        tabs.tabStyle = .toolbar
        for page in SettingsPage.allCases {
            let content: NSViewController = switch page {
            case .general: Self.host(SettingsForm(store: store), page: page)
            case .ai: Self.host(AISettingsPage(store: store), page: page)
            }
            let item = NSTabViewItem(viewController: content)
            item.label = page.label
            item.image = NSImage(systemSymbolName: page.symbol, accessibilityDescription: page.label)
            tabs.addTabViewItem(item)
        }
        let window = NSWindow(contentViewController: tabs)
        window.styleMask = [.titled, .closable]
        window.toolbarStyle = .preference
        window.isReleasedWhenClosed = false
        window.tabbingMode = .disallowed
        super.init(window: window)
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    /// A page's view, sized to its content; its title becomes the window's.
    private static func host(_ view: some View, page: SettingsPage) -> NSViewController {
        let content = NSHostingController(rootView: view)
        content.sizingOptions = [.preferredContentSize]
        content.title = page.label
        return content
    }

    /// Makes the window key and brings it to the front at `page`, or at the
    /// page it last showed; centered the first time.
    func show(page: SettingsPage? = nil) {
        guard let window else { return }
        if let page { tabs.selectedTabViewItemIndex = page.rawValue }
        if !hasBeenShown {
            window.center()
            hasBeenShown = true
        }
        window.makeKeyAndOrderFront(nil)
    }
}
