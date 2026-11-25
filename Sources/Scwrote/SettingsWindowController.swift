import AppKit
import Observation
import ScwroteCore
import SwiftUI

/// A page of the Settings window.
enum SettingsPage: Hashable {
    case general, ai
}

/// The page the Settings window shows, so it can be chosen from outside.
@MainActor @Observable
final class SettingsNavigation {
    var page: SettingsPage = .general
}

/// The Settings window's pages, as tabs.
struct SettingsView: View {
    let store: SettingsStore
    @Bindable var navigation: SettingsNavigation

    var body: some View {
        TabView(selection: $navigation.page) {
            SettingsForm(store: store)
                .tabItem { Text("General") }
                .tag(SettingsPage.general)
            AISettingsPage(store: store)
                .tabItem { Text("AI") }
                .tag(SettingsPage.ai)
        }
        .fixedSize()
    }
}

/// The Settings window (Cmd+,): one per process, sized to its page, kept when
/// closed so the next Cmd+, shows the same window at the same page.
@MainActor
final class SettingsWindowController: NSWindowController {
    private var hasBeenShown = false
    private let navigation: SettingsNavigation

    init(store: SettingsStore) {
        let navigation = SettingsNavigation()
        self.navigation = navigation
        let content = NSHostingController(rootView: SettingsView(store: store, navigation: navigation))
        // The window follows the page's size, as pages change and notes come and go.
        content.sizingOptions = [.preferredContentSize]
        let window = NSWindow(contentViewController: content)
        window.title = "Settings"
        window.styleMask = [.titled, .closable]
        window.isReleasedWhenClosed = false
        window.tabbingMode = .disallowed
        super.init(window: window)
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    /// Makes the window key and brings it to the front at `page`, or at the
    /// page it last showed; centered the first time.
    func show(page: SettingsPage? = nil) {
        guard let window else { return }
        if let page { navigation.page = page }
        if !hasBeenShown {
            window.center()
            hasBeenShown = true
        }
        window.makeKeyAndOrderFront(nil)
    }
}
