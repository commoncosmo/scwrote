import AppKit
import ScwroteCore

/// Opt-in hooks for checking the window without a keyboard or screen access.
///
///   SCWROTE_DEBUG_KEYS="jj<CR><D-1>"   keys to press after launch, 0.4 s apart:
///       plain characters go to the browser; <CR>, <Esc>, <Up>, <Down>,
///       <Left>, <Right>, <C-d>, <C-u> are browser keys. While an overlay
///       (search, quick open) is open, plain characters, <CR>, <Esc>, <Up>
///       and <Down> go to it instead; so they do while the proofreading
///       panel has the keyboard. <P-cancel>, <P-settings> and <P-done>
///       click the panel's Cancel, Open AI Settings and Done buttons.
///       <Sleep> waits 5 s more (for a model's reply); <Snap> saves a
///       picture now, at the snapshot path with -1, -2, … before .png.
///       While the Settings window is open,
///       plain characters, <Tab>, <CR> and the keys below without
///       modifiers (<BS>, <Del>, <Home>, <End>, <K-…>) are typed into it instead,
///       into whatever has its focus. With nothing focused there (the window
///       never became key), focus first moves to its first control, and a
///       <Tab> does only that. The window's own keys, <D-1> (Cmd+1),
///       <D-S-1>, <D-2>, <D-[>, <D-]>, <D-S-f> (search), <D-S-o> (quick
///       open), <D-S-p> (proofread) and <D-,> (Settings), are posted as real key events to
///       whichever window has the keyboard, so they take the path a
///       keyboard's would; so are <D-w> (close), <D-S-.> (quick open's hidden files
///       toggle), <C-q> (search's send to quickfix), <S-R> (Shift+R),
///       for the preview's `R` when it has the
///       keyboard, and the browser prompt's editing keys <BS>, <Del>
///       (forward delete), <Home>, <End>, <C-a>, <C-e>, <C-w>, <C-h> and
///       <D-v> (paste); <K-a>, <K-j> and <K-d> post plain `a`, `j` and `d`.
///       <R> repeats the last posted key as if held down: a posted key is
///       released only when the next key that isn't <R> comes. Text in
///       braces goes to nvim with nvim_input, in nvim's key notation:
///       {ohello<Esc>} opens a line, types "hello" and leaves insert mode.
///   SCWROTE_DEBUG_SNAPSHOT=/path.png   afterwards, save a picture of the
///       window, and log which view has the keyboard; with Settings open, a
///       picture of it too, at /path-settings.png.
///   SCWROTE_DEBUG_WIDTH=600            before the keys, set the window's
///       content width in points (for checking which panes give way).
///   SCWROTE_DEBUG_FULLSCREEN=1         before the keys, put the window in
///       full screen.
///   SCWROTE_DEBUG_SETTINGS=1           before the keys, open the Settings
///       window (as Cmd+, would), so keys and a snapshot find it open;
///       SCWROTE_DEBUG_SETTINGS=ai opens it at the AI page.
///   SCWROTE_DEBUG_NO_ON_DEVICE="reason" Settings' AI page treats Apple's
///       on-device model as unavailable, for that reason.
extension EditorWindowController {
    func runDebugHooks() {
        let environment = ProcessInfo.processInfo.environment
        let keys = environment["SCWROTE_DEBUG_KEYS"].map(Self.parseKeys) ?? []
        let snapshot = environment["SCWROTE_DEBUG_SNAPSHOT"]
        let width = environment["SCWROTE_DEBUG_WIDTH"].flatMap(Double.init)
        let fullScreen = environment["SCWROTE_DEBUG_FULLSCREEN"] != nil
        let settings = environment["SCWROTE_DEBUG_SETTINGS"]
        guard !keys.isEmpty || snapshot != nil || width != nil || fullScreen || settings != nil else { return }

        Task {
            if let width, let window {
                window.setContentSize(NSSize(width: width, height: window.contentLayoutRect.height))
            }
            if fullScreen { window?.toggleFullScreen(nil) }
            try? await Task.sleep(for: .seconds(1)) // let nvim start
            if settings == "ai" {
                (NSApp.delegate as? AppDelegate)?.showSettings(page: .ai)
            } else if settings != nil {
                NSApp.sendAction(#selector(AppDelegate.showSettings(_:)), to: nil, from: nil)
            }
            var held: (keyCode: UInt16, characters: String, modifiers: NSEvent.ModifierFlags)?
            var snaps = 0
            for key in keys {
                if case .repeatLast = key {
                    if let held { post(.keyDown, held.keyCode, held.characters, held.modifiers, isARepeat: true) }
                } else if let released = held {
                    post(.keyUp, released.keyCode, released.characters, released.modifiers)
                    held = nil
                }
                switch key {
                case let .browser(browserKey):
                    if let typed = Self.settingsKey(for: browserKey), let settings = Self.openSettingsWindow {
                        Self.typeKey(typed.keyCode, typed.characters, into: settings)
                    } else if let overlay = layoutView.overlay as? OverlayKeyTarget {
                        overlay.press(Self.searchKey(for: browserKey))
                    } else if let panel = proofreadView, window?.firstResponder === panel {
                        panel.press(browserKey)
                    } else {
                        browserView.press(browserKey)
                    }
                case let .keyboard(keyCode, characters, modifiers) where modifiers.isEmpty && Self.openSettingsWindow != nil:
                    Self.typeKey(keyCode, characters, into: Self.openSettingsWindow!)
                case let .keyboard(keyCode, characters, modifiers):
                    post(.keyDown, keyCode, characters, modifiers)
                    held = (keyCode, characters, modifiers)
                case let .nvim(text): _ = try? await nvimCall { try $0.request("nvim_input", [.string(text)]) }
                case let .proofreadButton(name): pressProofreadButton(name)
                case .sleep: try? await Task.sleep(for: .seconds(5))
                case .snap:
                    snaps += 1
                    if let snapshot {
                        await saveSnapshot(to: (snapshot as NSString).deletingPathExtension + "-\(snaps).png")
                    }
                case .repeatLast: break
                }
                try? await Task.sleep(for: .milliseconds(400))
            }
            if let held { post(.keyUp, held.keyCode, held.characters, held.modifiers) }
            if let snapshot {
                try? await Task.sleep(for: .milliseconds(600))
                await saveSnapshot(to: snapshot)
            }
        }
    }

    private enum DebugKey {
        case browser(BrowserKey)
        /// A key event for the app to deliver as if typed.
        case keyboard(UInt16, String, NSEvent.ModifierFlags)
        /// Keys for nvim, in its own notation.
        case nvim(String)
        /// The last posted key again, as a key repeat.
        case repeatLast
        /// A click on one of the proofreading panel's buttons.
        case proofreadButton(String)
        /// A longer wait; a picture saved now.
        case sleep, snap
    }

    /// Posts a key press or release to the app's event queue, for the window
    /// with the keyboard (this one or Settings): it goes through the same
    /// key-equivalent and first-responder handling as a keyboard's.
    /// If the app couldn't come to the front (started from a terminal that
    /// isn't), the queue would drop it for want of a key window, so a press
    /// goes to this window's key-equivalent handling directly, and if that
    /// doesn't take it, to the view with the keyboard (a release goes
    /// nowhere then).
    private func post(
        _ type: NSEvent.EventType, _ keyCode: UInt16, _ characters: String, _ modifiers: NSEvent.ModifierFlags,
        isARepeat: Bool = false
    ) {
        guard let window else { return }
        let keyWindow = NSApp.keyWindow ?? window
        guard let event = NSEvent.keyEvent(
            with: type, location: .zero, modifierFlags: modifiers,
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: keyWindow.windowNumber,
            context: nil, characters: characters, charactersIgnoringModifiers: characters,
            isARepeat: isARepeat, keyCode: keyCode
        ) else { return }
        if keyWindow.isKeyWindow {
            NSApp.postEvent(event, atStart: false)
        } else if type == .keyDown, !window.performKeyEquivalent(with: event) {
            window.firstResponder?.keyDown(with: event)
        }
    }

    /// A plain character, <Tab> or <CR> as a key event, for the Settings window's fields.
    private static func settingsKey(for key: BrowserKey) -> (keyCode: UInt16, characters: String)? {
        switch key {
        case .character("\t"): (48, "\t")
        case let .character(character): (0, String(character))
        case .enter: (36, "\r")
        default: nil
        }
    }

    private static var openSettingsWindow: NSWindow? {
        NSApp.windows.first { $0.windowController is SettingsWindowController && $0.isVisible }
    }

    /// Presses and releases a key in `window` directly, so it reaches the
    /// focused field even when the app couldn't come to the front. With
    /// nothing focused (the window never became key), focus first moves to
    /// the first control; that is all a <Tab> does then.
    private static func typeKey(_ keyCode: UInt16, _ characters: String, into window: NSWindow) {
        if window.firstResponder === window {
            window.selectNextKeyView(nil)
            if characters == "\t" { return }
        }
        for type in [NSEvent.EventType.keyDown, .keyUp] {
            guard let event = NSEvent.keyEvent(
                with: type, location: .zero, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                context: nil, characters: characters, charactersIgnoringModifiers: characters,
                isARepeat: false, keyCode: keyCode
            ) else { continue }
            window.sendEvent(event)
        }
    }

    /// A browser key as the search overlay would get it from the keyboard.
    private static func searchKey(for key: BrowserKey) -> SearchKey {
        switch key {
        case let .character(character): .character(character)
        case .enter: .enter
        case .escape: .escape
        case .up: .previous
        case .down: .next
        case .left: .edit(.left)
        case .right: .edit(.right)
        case .halfPageDown: .halfPageDown
        case .halfPageUp: .halfPageUp
        }
    }

    private static func parseKeys(_ script: String) -> [DebugKey] {
        let named: [String: DebugKey] = [
            "<CR>": .browser(.enter), "<Esc>": .browser(.escape),
            "<Up>": .browser(.up), "<Down>": .browser(.down),
            "<Left>": .browser(.left), "<Right>": .browser(.right),
            "<C-d>": .browser(.halfPageDown), "<C-u>": .browser(.halfPageUp),
            "<D-1>": .keyboard(18, "1", [.command]), "<D-S-1>": .keyboard(18, "!", [.command, .shift]),
            "<D-2>": .keyboard(19, "2", [.command]),
            "<D-[>": .keyboard(33, "[", [.command]), "<D-]>": .keyboard(30, "]", [.command]),
            "<D-S-f>": .keyboard(3, "F", [.command, .shift]),
            "<D-S-o>": .keyboard(31, "O", [.command, .shift]),
            "<D-S-p>": .keyboard(35, "P", [.command, .shift]),
            "<P-cancel>": .proofreadButton("cancel"), "<P-settings>": .proofreadButton("settings"),
            "<P-done>": .proofreadButton("done"), "<Sleep>": .sleep, "<Snap>": .snap,
            "<D-,>": .keyboard(43, ",", [.command]), "<D-w>": .keyboard(13, "w", [.command]),
            "<D-S-.>": .keyboard(47, ">", [.command, .shift]),
            "<S-R>": .keyboard(15, "R", [.shift]),
            "<BS>": .keyboard(51, "\u{7f}", []),
            "<C-a>": .keyboard(0, "a", [.control]), "<C-e>": .keyboard(14, "e", [.control]),
            "<C-w>": .keyboard(13, "w", [.control]), "<C-q>": .keyboard(12, "q", [.control]), "<C-h>": .keyboard(4, "h", [.control]),
            "<Del>": .keyboard(117, "\u{F728}", []), "<Home>": .keyboard(115, "\u{F729}", []),
            "<End>": .keyboard(119, "\u{F72B}", []), "<D-v>": .keyboard(9, "v", [.command]),
            "<Tab>": .browser(.character("\t")),
            "<K-a>": .keyboard(0, "a", []), "<K-d>": .keyboard(2, "d", []), "<K-j>": .keyboard(38, "j", []),
            "<R>": .repeatLast,
        ]
        var keys: [DebugKey] = []
        var rest = Substring(script)
        while let first = rest.first {
            if first == "{", let end = rest.firstIndex(of: "}") {
                keys.append(.nvim(String(rest[rest.index(after: rest.startIndex) ..< end])))
                rest = rest[rest.index(after: end)...]
            } else if first == "<", let end = rest.firstIndex(of: ">"), let key = named[String(rest[...end])] {
                keys.append(key)
                rest = rest[rest.index(after: end)...]
            } else {
                keys.append(.browser(.character(first)))
                rest = rest.dropFirst()
            }
        }
        return keys
    }

    /// The terminal draws with Metal, so it is captured through its own
    /// snapshot API, the preview through its own (for its web views) and the
    /// browser, the proofreading panel and search overlay through ordinary
    /// view caching.
    private func saveSnapshot(to path: String) async {
        let preview = previewView.isHidden ? nil : await previewView.snapshot()
        let size = layoutView.bounds.size
        let image = NSImage(size: size)
        image.lockFocus()
        browserView.theme.background.setFill()
        NSRect(origin: .zero, size: size).fill()
        if let terminal = terminalView.snapshotImage() {
            terminal.draw(in: layoutView.convert(terminalView.bounds, from: terminalView))
        }
        if editorContainer.isCovered { // while a session loads
            browserView.theme.background.setFill()
            layoutView.convert(editorContainer.bounds, from: editorContainer).fill()
        }
        if !browserView.isHidden, let rep = browserView.bitmapImageRepForCachingDisplay(in: browserView.bounds) {
            browserView.cacheDisplay(in: browserView.bounds, to: rep)
            rep.draw(in: layoutView.convert(browserView.bounds, from: browserView))
        }
        if let preview {
            preview.draw(in: layoutView.convert(previewView.bounds, from: previewView))
        }
        if let panel = proofreadView, !panel.isHidden, let rep = panel.bitmapImageRepForCachingDisplay(in: panel.bounds) {
            panel.cacheDisplay(in: panel.bounds, to: rep)
            rep.draw(in: layoutView.convert(panel.bounds, from: panel))
        }
        layoutView.dividerColor.setFill()
        for divider in layoutView.dividerRects { divider.fill() }
        if let overlay = layoutView.overlay, let rep = overlay.bitmapImageRepForCachingDisplay(in: overlay.bounds) {
            overlay.cacheDisplay(in: overlay.bounds, to: rep)
            // Clear outside its panel: drawn over the panes, not instead.
            rep.draw(
                in: layoutView.convert(overlay.bounds, from: overlay), from: .zero, operation: .sourceOver,
                fraction: 1, respectFlipped: true, hints: nil)
        }
        image.unlockFocus()

        guard let tiff = image.tiffRepresentation, let bitmap = NSBitmapImageRep(data: tiff),
              let png = bitmap.representation(using: .png, properties: [:])
        else { return }
        try? png.write(to: URL(fileURLWithPath: path))
        let keyboard = window?.firstResponder.map { String(describing: type(of: $0)) } ?? "none"
        FileHandle.standardError.write(Data("scwrote: snapshot saved to \(path) (keyboard: \(keyboard))\n".utf8))
        saveSettingsSnapshot(besides: path)
    }

    /// The Settings window, if it's open, title bar and toolbar included,
    /// through ordinary view caching.
    private func saveSettingsSnapshot(besides path: String) {
        guard let settings = NSApp.windows.first(where: { $0.windowController is SettingsWindowController && $0.isVisible }),
              let view = settings.contentView?.superview,
              let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds)
        else { return }
        view.cacheDisplay(in: view.bounds, to: rep)
        let settingsPath = (path as NSString).deletingPathExtension + "-settings.png"
        guard let png = rep.representation(using: .png, properties: [:]) else { return }
        try? png.write(to: URL(fileURLWithPath: settingsPath))
        let keyWindow = NSApp.keyWindow.map { $0 === settings ? "Settings" : "editor" } ?? "none"
        FileHandle.standardError.write(Data("scwrote: Settings snapshot saved to \(settingsPath) (key window: \(keyWindow))\n".utf8))
    }
}

/// Debug stand-ins read by views outside the editor window.
enum DebugOverrides {
    /// SCWROTE_DEBUG_NO_ON_DEVICE: the reason to give for Apple's on-device
    /// model being unavailable, whatever the Mac says.
    static var onDeviceUnavailable: String? {
        ProcessInfo.processInfo.environment["SCWROTE_DEBUG_NO_ON_DEVICE"]
    }
}
