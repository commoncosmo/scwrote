import AppKit
import ScwroteCore

/// The proofreading panel, in the preview pane's place: a header with the
/// file and where its text went, the run's status (with Cancel while it runs,
/// or a button to Settings when no model is set up), the suggestions, and a
/// footer with the count that couldn't be placed and Done. It only draws a
/// `ProofreadState`; keys and clicks go out as callbacks.
@MainActor
final class ProofreadPaneView: NSView {
    /// A key read while the panel has the keyboard.
    var onCommand: ((ProofreadCommand) -> Void)?
    /// A row was clicked (its index in the state's items), or double-clicked.
    var onSelect: ((Int) -> Void)?
    var onAcceptRow: ((Int) -> Void)?
    /// The user clicked into the panel.
    var onClick: (() -> Void)?
    var onCancel: (() -> Void)?
    var onDone: (() -> Void)?
    var onOpenSettings: (() -> Void)?

    var theme: Theme {
        didSet {
            guard theme != oldValue else { return }
            listView.theme = theme
            scrollView.backgroundColor = theme.background
            relayout()
        }
    }

    private(set) var state: ProofreadState?
    /// A problem outside the run (nvim refused an edit), shown under the status.
    private var note: String?
    private var keyReader = ProofreadKeyReader()

    private let scrollView = NSScrollView()
    private let listView: ProofreadListView
    private let cancelButton = NSButton(title: "Cancel", target: nil, action: nil)
    private let settingsButton = NSButton(title: "Open AI Settings", target: nil, action: nil)
    private let doneButton = NSButton(title: "Done", target: nil, action: nil)

    private let sidePadding: CGFloat = 8
    private let gap: CGFloat = 12

    init(theme: Theme) {
        self.theme = theme
        listView = ProofreadListView(theme: theme)
        super.init(frame: .zero)

        scrollView.documentView = listView
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.drawsBackground = true
        scrollView.backgroundColor = theme.background
        scrollView.borderType = .noBorder
        addSubview(scrollView)
        listView.onSelect = { [weak self] in self?.onSelect?($0) }
        listView.onAccept = { [weak self] in self?.onAcceptRow?($0) }
        listView.onClick = { [weak self] in self?.onClick?() }

        for (button, action) in [
            (cancelButton, #selector(cancelClicked)), (settingsButton, #selector(settingsClicked)),
            (doneButton, #selector(doneClicked)),
        ] {
            button.target = self
            button.action = action
            button.bezelStyle = .push
            button.controlSize = .small
            button.refusesFirstResponder = true
            button.sizeToFit()
            addSubview(button)
        }
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }

    /// Draws `state`, with `note` under its status line.
    func show(_ state: ProofreadState?, note: String?) {
        self.state = state
        self.note = note
        listView.items = state?.items ?? []
        listView.selected = state?.selected
        relayout()
        listView.scrollSelectedToVisible()
    }

    // MARK: - Layout

    private var font: NSFont { theme.font }
    private var lineHeight: CGFloat { ceil(font.ascender - font.descender + font.leading) }
    /// The header's text sits where the preview header's does.
    private var textTop: CGFloat { max(theme.topPadding, 4) }
    private var headerHeight: CGFloat { textTop * 2 + lineHeight + 1 }
    private var footerHeight: CGFloat { max(lineHeight, doneButton.frame.height) + 13 }

    private var isRunning: Bool { state?.phase.isRunning ?? false }

    private var needsSetup: Bool {
        if case .needsSetup = state?.phase { return true }
        return false
    }

    private var isFailure: Bool {
        if case .failed = state?.phase { return true }
        return false
    }

    /// The status line and the note under it, wrapped.
    private func statusText() -> NSAttributedString {
        let text = NSMutableAttributedString()
        if let state {
            let color = isFailure ? theme.warning : theme.foreground
            text.append(wrapped((isFailure ? "⚠ " : "") + state.statusLine, color: color))
        }
        if let note {
            if text.length > 0 { text.append(wrapped("\n", color: theme.dim)) }
            text.append(wrapped("⚠ " + note, color: theme.warning))
        }
        return text
    }

    /// The button beside the status: Cancel while running, the way to
    /// Settings when no model is set up.
    private var statusButton: NSButton? {
        isRunning ? cancelButton : needsSetup ? settingsButton : nil
    }

    private var statusRect: NSRect = .zero

    private func relayout() {
        needsLayout = true
        needsDisplay = true
    }

    override func layout() {
        super.layout()
        let button = statusButton
        cancelButton.isHidden = button !== cancelButton
        settingsButton.isHidden = button !== settingsButton
        doneButton.isHidden = state == nil

        let top = headerHeight + 8
        let buttonWidth = button.map { $0.frame.width + gap } ?? 0
        let textWidth = max(bounds.width - sidePadding * 2 - buttonWidth, 20)
        let status = statusText()
        let textHeight = ceil(status.boundingRect(
            with: NSSize(width: textWidth, height: .greatestFiniteMagnitude),
            options: [.usesLineFragmentOrigin, .usesFontLeading]).height)
        let rowHeight = max(textHeight, button?.frame.height ?? 0, lineHeight)
        statusRect = NSRect(x: sidePadding, y: top, width: textWidth, height: textHeight)
        if let button {
            button.setFrameOrigin(NSPoint(x: bounds.width - sidePadding - button.frame.width, y: top - 2))
        }

        let listTop = top + rowHeight + 8
        let listBottom = bounds.height - footerHeight
        scrollView.frame = NSRect(x: 0, y: listTop, width: bounds.width, height: max(listBottom - listTop, 0))
        listView.width = scrollView.contentSize.width

        doneButton.setFrameOrigin(NSPoint(
            x: bounds.width - sidePadding - doneButton.frame.width,
            y: listBottom + (footerHeight - doneButton.frame.height) / 2))
    }

    override func draw(_: NSRect) {
        theme.background.setFill()
        bounds.fill()
        theme.divider.setFill()
        NSRect(x: 0, y: headerHeight - 1, width: bounds.width, height: 1).fill()
        NSRect(x: 0, y: bounds.height - footerHeight, width: bounds.width, height: 1).fill()
        guard let state else { return }

        // Header: the file on the left, where its text went on the right.
        let available = bounds.width - sidePadding * 2
        let destination = line(state.destination, color: theme.dim)
        let destinationWidth = min(ceil(destination.size().width), available * 0.6)
        let destinationX = bounds.width - sidePadding - destinationWidth
        draw(destination, x: destinationX, y: textTop, width: destinationWidth)
        let nameWidth = available - (destinationWidth > 0 ? destinationWidth + gap : 0)
        draw(line(state.fileName, color: theme.foreground), x: sidePadding, y: textTop, width: nameWidth)

        statusText().draw(with: statusRect, options: [.usesLineFragmentOrigin, .usesFontLeading])

        if let dropped = state.droppedLine {
            let footerTop = bounds.height - footerHeight
            let width = doneButton.frame.minX - gap - sidePadding
            draw(line(dropped, color: theme.dim), x: sidePadding, y: footerTop + (footerHeight - lineHeight) / 2, width: width)
        }
    }

    private func line(_ string: String, color: NSColor) -> NSAttributedString {
        let style = NSMutableParagraphStyle()
        style.lineBreakMode = .byTruncatingTail
        return NSAttributedString(string: string, attributes: [
            .font: font, .foregroundColor: color, .paragraphStyle: style,
        ])
    }

    private func wrapped(_ string: String, color: NSColor) -> NSAttributedString {
        NSAttributedString(string: string, attributes: [.font: font, .foregroundColor: color])
    }

    private func draw(_ text: NSAttributedString, x: CGFloat, y: CGFloat, width: CGFloat) {
        guard width > 0 else { return }
        // Taller than the glyphs: text that doesn't fit its rect isn't drawn.
        text.draw(in: NSRect(x: x, y: y, width: width, height: lineHeight + 2))
    }

    // MARK: - Keyboard and mouse

    override func keyDown(with event: NSEvent) {
        guard let key = FileBrowserView.browserKey(for: event) else {
            super.keyDown(with: event)
            return
        }
        press(key)
    }

    /// A key as the panel reads it (also the debug hooks' way in).
    func press(_ key: BrowserKey) {
        if let command = keyReader.read(key) { onCommand?(command) }
    }

    override func becomeFirstResponder() -> Bool {
        listView.hasKeyboard = true
        return true
    }

    override func resignFirstResponder() -> Bool {
        listView.hasKeyboard = false
        return true
    }

    override func mouseDown(with event: NSEvent) {
        onClick?()
        super.mouseDown(with: event)
    }

    @objc private func cancelClicked() { onCancel?() }
    @objc private func settingsClicked() { onOpenSettings?() }
    @objc private func doneClicked() { onDone?() }

    /// Presses a button as a click would, for the debug hooks.
    func pressButton(_ name: String) {
        switch name {
        case "cancel": if !cancelButton.isHidden { cancelButton.performClick(nil) }
        case "settings": if !settingsButton.isHidden { settingsButton.performClick(nil) }
        case "done": if !doneButton.isHidden { doneButton.performClick(nil) }
        default: break
        }
    }
}

/// The suggestions, one block each: the quoted text struck through, the
/// replacement, and the reason with what became of the suggestion.
@MainActor
private final class ProofreadListView: NSView {
    var onSelect: ((Int) -> Void)?
    var onAccept: ((Int) -> Void)?
    var onClick: (() -> Void)?

    var theme: Theme { didSet { if theme != oldValue { invalidate() } } }
    var items: [ProofreadState.Item] = [] { didSet { if items != oldValue { invalidate() } } }
    var selected: Int? { didSet { if selected != oldValue { needsDisplay = true } } }
    var hasKeyboard = false { didSet { if hasKeyboard != oldValue { needsDisplay = true } } }
    var width: CGFloat = 0 { didSet { if width != oldValue { invalidate() } } }

    /// Each block's frame and text, for the current width.
    private var blocks: [(frame: NSRect, text: NSAttributedString)] = []
    private let padding: CGFloat = 8
    private let rowGap: CGFloat = 4

    init(theme: Theme) {
        self.theme = theme
        super.init(frame: .zero)
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override var isFlipped: Bool { true }

    private func invalidate() {
        let textWidth = max(width - padding * 2, 20)
        var y: CGFloat = 0
        blocks = items.map { item in
            let text = Self.text(for: item, theme: theme)
            let height = ceil(text.boundingRect(
                with: NSSize(width: textWidth, height: .greatestFiniteMagnitude),
                options: [.usesLineFragmentOrigin, .usesFontLeading]).height) + padding
            defer { y += height + rowGap }
            return (NSRect(x: 0, y: y, width: width, height: height), text)
        }
        let height = max(y, superview?.bounds.height ?? 0)
        setFrameSize(NSSize(width: width, height: height))
        needsDisplay = true
    }

    func scrollSelectedToVisible() {
        guard let selected, blocks.indices.contains(selected) else { return }
        scrollToVisible(blocks[selected].frame.insetBy(dx: 0, dy: -rowGap))
    }

    /// Whitespace runs (hard wraps included) show as one space.
    private static func flattened(_ string: String) -> String {
        string.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    private static func text(for item: ProofreadState.Item, theme: Theme) -> NSAttributedString {
        let s = item.suggestion
        let isPending = item.status == .pending
        let text = NSMutableAttributedString()
        func add(_ string: String, _ color: NSColor, struck: Bool = false) {
            var attributes: [NSAttributedString.Key: Any] = [.font: theme.font, .foregroundColor: color]
            if struck {
                attributes[.strikethroughStyle] = NSUnderlineStyle.single.rawValue
                attributes[.strikethroughColor] = color
            }
            text.append(NSAttributedString(string: string, attributes: attributes))
        }
        add(flattened(s.original), theme.dim, struck: true)
        add("\n", theme.dim)
        add(flattened(s.replacement), isPending ? theme.foreground : theme.dim)
        add("\n", theme.dim)
        add(s.reason, theme.dim)
        switch item.status {
        case .pending: break
        case .accepted: add("  · accepted", theme.folder)
        case .skipped: add("  · skipped", theme.dim)
        case .outOfDate: add("  · out of date", theme.warning)
        }
        return text
    }

    override func draw(_ dirty: NSRect) {
        theme.background.setFill()
        dirty.fill()
        for (index, block) in blocks.enumerated() where block.frame.intersects(dirty) {
            var text = block.text
            if index == selected {
                (hasKeyboard ? theme.visual : theme.selectionInactive).setFill()
                block.frame.fill()
                if hasKeyboard { text = Self.recolored(text, theme: theme) }
            }
            text.draw(
                with: block.frame.insetBy(dx: padding, dy: padding / 2),
                options: [.usesLineFragmentOrigin, .usesFontLeading])
        }
    }

    /// The selected block's text on `visual`: plain text in `visualText`,
    /// secondary text in `selectedDim`, the status tags as they are.
    private static func recolored(_ text: NSAttributedString, theme: Theme) -> NSAttributedString {
        let copy = NSMutableAttributedString(attributedString: text)
        copy.enumerateAttribute(.foregroundColor, in: NSRange(location: 0, length: copy.length)) { value, range, _ in
            guard let color = value as? NSColor else { return }
            let new: NSColor? = color == theme.foreground ? theme.visualText : color == theme.dim ? theme.selectedDim : nil
            if let new {
                copy.addAttribute(.foregroundColor, value: new, range: range)
                if copy.attribute(.strikethroughStyle, at: range.location, effectiveRange: nil) != nil {
                    copy.addAttribute(.strikethroughColor, value: new, range: range)
                }
            }
        }
        return copy
    }

    private func index(at point: NSPoint) -> Int? {
        blocks.firstIndex { $0.frame.contains(point) }
    }

    override func mouseDown(with event: NSEvent) {
        onClick?()
        guard let index = index(at: convert(event.locationInWindow, from: nil)) else { return }
        onSelect?(index)
        if event.clickCount == 2 { onAccept?(index) }
    }
}
