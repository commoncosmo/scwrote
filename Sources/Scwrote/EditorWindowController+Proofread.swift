import AppKit
import ScwroteCore

/// Proofreading's side of the window: the run's events go into
/// `proofreadState`, what it says to do goes to nvim, and the panel draws it
/// in the preview pane's place.
extension EditorWindowController {
    /// Cmd+Shift+P (AI menu): proofread nvim's current buffer, or its visual
    /// selection. The preview pane shows with the panel in it and takes the
    /// keyboard; a run already going stops, and its suggestions go.
    @objc func proofread(_: Any?) {
        closePrompt()
        closeOverlay()
        proofreadTask?.cancel()
        proofreadGeneration += 1
        let generation = proofreadGeneration
        isApplyingProofread = false
        proofreadNote = nil
        proofreadState = nil
        showProofreadPanel()
        change { $0.focusPreview() }

        let ai = settingsStore.settings.ai
        proofreadTask = Task { [weak self] in
            await self?.runProofread(ai: ai, generation: generation)
        }
    }

    /// Reads the buffer, chooses the model, cuts the text into parts and
    /// streams the run's events into the state. Every step checks that this
    /// is still the latest run.
    private func runProofread(ai: AISettings, generation: Int) async {
        let source: ProofreadSource
        do {
            source = try await nvimCall { nvim in
                let source = try nvim.proofreadSource()
                // The selection is read: leave Visual mode, so moving the
                // cursor to a suggestion doesn't stretch the selection.
                if source.selection != nil { _ = try nvim.request("nvim_input", [.string("<Esc>")]) }
                return source
            }
        } catch {
            guard generation == proofreadGeneration else { return }
            showProofread(ProofreadState(
                fileName: "", destination: "",
                phase: .failed("Couldn't read the buffer: \(Self.nvimMessage(error))")))
            return
        }
        guard generation == proofreadGeneration, !Task.isCancelled else { return }
        proofreadBuffer = source.buffer
        let fileName = source.path.isEmpty ? "[No Name]" : (source.path as NSString).lastPathComponent
        // While the model is chosen (a server's key and model list are read).
        showProofread(ProofreadState(fileName: fileName, destination: "", phase: .thinking(part: 1, of: 1)))

        let choice = await Self.chooseModel(ai)
        guard generation == proofreadGeneration, !Task.isCancelled else { return }
        switch choice {
        case let .needsSetup(message):
            showProofread(ProofreadState(fileName: fileName, destination: "", phase: .needsSetup(message)))
        case let .failed(message):
            showProofread(ProofreadState(fileName: fileName, destination: "", phase: .failed(message)))
        case let .ready(backend, destination):
            let parts = ProofreadParts.cut(source, budget: backend.partBudget)
            guard !parts.isEmpty else {
                showProofread(ProofreadState(fileName: fileName, destination: destination.label, phase: .finished))
                return
            }
            showProofread(ProofreadState(
                fileName: fileName, destination: destination.label, phase: .thinking(part: 1, of: parts.count)))
            let runner = ProofreadRunner(backend: backend, allowsThinking: ai.allowsThinking)
            for await event in runner.run(parts: parts, source: source.text) {
                guard generation == proofreadGeneration else { return }
                sendProofread(event)
            }
        }
    }

    /// The model the settings call for. A server's key comes from the
    /// Keychain and whether its model runs in the cloud from its model list,
    /// both read off the main thread; a list that can't be read means not
    /// cloud, but a server that can't be reached ends the run there. Neither
    /// is read when the on-device model will be used.
    private static func chooseModel(_ ai: AISettings) async -> ModelChoice {
        #if canImport(FoundationModels)
        let onDevice: OnDeviceAvailability = DebugOverrides.onDeviceUnavailable
            .map { .unavailable(reason: $0) } ?? OnDeviceBackend.availability()
        let usesServer = ai.backend == .server || (ai.backend == nil && onDevice != .available)
        let model = ai.model.trimmingCharacters(in: .whitespacesAndNewlines)
        var key: String?
        var models: Result<[ModelInfo], any Error>?
        if usesServer, let address = ServerAddress(ai.serverURL), !model.isEmpty {
            let lookup = Task.detached { () -> (String?, Result<[ModelInfo], any Error>) in
                let key = KeychainSecret(account: address.keychainAccount).read()
                let server = ModelServerBackend(address: address, model: model, key: key)
                do {
                    return (key, .success(try await server.models()))
                } catch {
                    return (key, .failure(error))
                }
            }
            (key, models) = await withTaskCancellationHandler { await lookup.value } onCancel: { lookup.cancel() }
        }
        return ModelChoice.resolve(ai, onDevice: onDevice, key: { _ in key }, models: models)
        #else
        return .needsSetup("Proofreading needs macOS with Foundation Models.")
        #endif
    }

    // MARK: - State and effects

    /// The panel, made on first use (or after Done), in the preview pane's
    /// place. Remembers whether the preview pane was shown, for Done.
    private func showProofreadPanel() {
        guard proofreadView == nil else { return }
        previewShownBeforeProofread = panes.isPreviewShown
        let view = ProofreadPaneView(theme: theme)
        view.onCommand = { [weak self] in self?.proofreadCommand($0) }
        view.onSelect = { [weak self] in self?.sendProofread(.select($0)) }
        view.onAcceptRow = { [weak self] in
            self?.sendProofread(.select($0))
            self?.sendProofread(.accept)
        }
        view.onClick = { [weak self] in self?.change { $0.clicked(.preview) } }
        view.onCancel = { [weak self] in self?.sendProofread(.cancel) }
        view.onDone = { [weak self] in self?.endProofreading() }
        view.onOpenSettings = { (NSApp.delegate as? AppDelegate)?.showSettings(page: .ai) }
        setProofreadView(view)
    }

    /// Puts the panel in the preview pane's place, or takes it out. The
    /// preview under it counts as hidden: it stops following nvim and
    /// catches up when it shows again.
    private func setProofreadView(_ view: ProofreadPaneView?) {
        let wasPreviewVisible = isPreviewVisible
        proofreadView = view
        layoutView.proofreadView = view
        applyPanes()
        if !wasPreviewVisible, isPreviewVisible { previewAppeared() }
        if wasPreviewVisible, !isPreviewVisible { previewDisappeared() }
    }

    /// Done: the run stops, the suggestions go, and the pane shows the
    /// preview again (or hides, if it was hidden before the panel came). The
    /// keyboard goes back to the editor.
    private func endProofreading() {
        proofreadTask?.cancel()
        proofreadTask = nil
        proofreadGeneration += 1
        isApplyingProofread = false
        proofreadState = nil
        proofreadNote = nil
        if previewShownBeforeProofread {
            setProofreadView(nil)
            change { $0.leavePreview() }
        } else {
            change { $0.hidePreview() }
            setProofreadView(nil)
        }
    }

    private func proofreadCommand(_ command: ProofreadCommand) {
        switch command {
        case .down: sendProofread(.moveDown)
        case .up: sendProofread(.moveUp)
        case .accept: sendProofread(.accept)
        case .skip: sendProofread(.skip)
        case .acceptAll: sendProofread(.acceptAll)
        case .leave:
            // Esc cancels a run; with none going, the keyboard goes back to nvim.
            guard let state = proofreadState, state.phase.isRunning else {
                change { $0.leavePreview() }
                return
            }
            sendProofread(.cancel)
        }
    }

    /// Replaces the state (a new run, or one that ended before its model
    /// was asked) and draws it.
    private func showProofread(_ state: ProofreadState) {
        proofreadState = state
        proofreadView?.show(state, note: proofreadNote)
    }

    /// One event into the state; what it says to do goes to nvim.
    private func sendProofread(_ event: ProofreadEvent) {
        guard var state = proofreadState else { return }
        let effect = state.apply(event)
        proofreadState = state
        performProofread(effect)
        proofreadView?.show(state, note: proofreadNote)
    }

    private func performProofread(_ effect: ProofreadEffect) {
        let buffer = proofreadBuffer
        let generation = proofreadGeneration
        switch effect {
        case .none:
            break
        case let .showSuggestion(suggestion):
            Task {
                do {
                    try await nvimCall { try $0.showSuggestion(suggestion, buffer: buffer) }
                } catch {
                    proofreadFailedInNvim(error, generation: generation)
                }
            }
        case let .applyEdits(suggestions):
            // One accept at a time, so nothing is applied twice.
            guard !isApplyingProofread else { return }
            isApplyingProofread = true
            Task {
                do {
                    let result = try await nvimCall { try $0.applySuggestions(suggestions, buffer: buffer) }
                    guard generation == proofreadGeneration else { return }
                    isApplyingProofread = false
                    proofreadNote = nil
                    if !result.applied.isEmpty { sendProofread(.accepted(ids: result.applied)) }
                    if !result.outOfDate.isEmpty { sendProofread(.outOfDate(ids: result.outOfDate)) }
                    proofreadView?.show(proofreadState, note: proofreadNote)
                } catch {
                    guard generation == proofreadGeneration else { return }
                    isApplyingProofread = false
                    proofreadFailedInNvim(error, generation: generation)
                }
            }
        case .cancelRun:
            proofreadTask?.cancel()
            proofreadTask = nil
        }
    }

    /// nvim refused a cursor move or an edit (`'winfixbuf'`, E37): said in
    /// the panel, under the status.
    private func proofreadFailedInNvim(_ error: any Error, generation: Int) {
        guard generation == proofreadGeneration else { return }
        proofreadNote = Self.nvimMessage(error)
        proofreadView?.show(proofreadState, note: proofreadNote)
    }

    private static func nvimMessage(_ error: any Error) -> String {
        switch error as? NvimClient.Failure {
        case let .nvim(message)?: "nvim: \(message)"
        case .connectionLost?: "Lost the connection to nvim."
        case .cannotConnect?: "Couldn't connect to nvim."
        case nil: String(describing: error)
        }
    }

    /// Clicks one of the panel's buttons, for the debug hooks.
    func pressProofreadButton(_ name: String) {
        proofreadView?.pressButton(name)
    }
}
