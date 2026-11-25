import ScwroteCore
import SwiftUI

/// The Settings window's AI page: which model the AI features use. Each
/// control writes its setting at once (the address on Return or when the field
/// loses focus; the key into the Keychain, never the settings file). While the
/// settings file can't be read, a note says why and the controls are off.
struct AISettingsPage: View {
    let store: SettingsStore

    /// The address as it is being typed; written when committed.
    @State private var addressText = ""
    @FocusState private var addressHasFocus: Bool
    /// The key field, and what the Keychain holds for the address.
    @State private var keyText = ""
    @State private var storedKey = ""
    @State private var keyProblem: String?
    /// Why the on-device model can't be used, or nil if it can; checked again
    /// each time the page appears.
    @State private var onDeviceProblem = AISettingsPage.onDeviceProblem()
    @State private var listing = Listing.none
    /// Bumped by the refresh button, to list the models again.
    @State private var refreshes = 0

    /// The server's model list, for one address.
    private enum Listing {
        case none
        case loading
        case loaded([ModelInfo], status: String)
        case failed(status: String)
    }

    private var ai: AISettings { store.settings.ai }
    private var isOff: Bool { store.problem != nil }
    private var address: ServerAddress? { ServerAddress(ai.serverURL) }

    /// With no choice made, on-device when it can be used, else the server;
    /// shown selected without being written.
    private var backend: AIBackendChoice {
        ai.backend ?? (onDeviceProblem == nil ? .onDevice : .server)
    }

    var body: some View {
        Form {
            if let problem = store.problem {
                Text(SettingsForm.note(path: store.file.path, problem: problem)).foregroundStyle(.red)
            }
            Section {
                Picker("Model", selection: backendBinding) {
                    Text("On-device (Apple)").tag(AIBackendChoice.onDevice)
                        .selectionDisabled(onDeviceProblem != nil)
                    Text("Model server").tag(AIBackendChoice.server)
                }
                .pickerStyle(.radioGroup)
                .disabled(isOff)
                if let onDeviceProblem {
                    Text("On-device isn't available: \(onDeviceProblem).")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
            }
            if backend == .server {
                Section("Model server") {
                    TextField("Server address", text: $addressText, prompt: Text("http://jethro:11434"))
                        .focused($addressHasFocus)
                        .onSubmit(commitAddress)
                        .disabled(isOff)
                    modelRow
                    VStack(alignment: .leading, spacing: 4) {
                        SecureField("Key", text: $keyText, prompt: Text("Optional"))
                            .onSubmit { refreshes += 1 }
                            .disabled(isOff || address == nil)
                        if let keyProblem {
                            Text(keyProblem).font(.callout).foregroundStyle(.red)
                        } else if !keyText.isEmpty, address?.sendsKeyInTheClear == true {
                            Text("This key is sent unencrypted over http.")
                                .font(.callout)
                                .foregroundStyle(.secondary)
                        }
                    }
                    Toggle(isOn: thinkingBinding) {
                        Text("Let the model think first")
                        Text("Slower, and usually better with small models.")
                    }
                    .disabled(isOff)
                }
            }
        }
        .formStyle(.grouped)
        .scrollDisabled(true)
        .frame(width: 420)
        .fixedSize(horizontal: false, vertical: true)
        .onAppear {
            onDeviceProblem = Self.onDeviceProblem()
            addressText = ai.serverURL
        }
        // The committed address changed (here, or in the file): follow it.
        .onChange(of: ai.serverURL) { _, committed in
            if !addressHasFocus { addressText = committed }
        }
        .onChange(of: addressHasFocus) { _, hasFocus in
            if !hasFocus { commitAddress() }
        }
        .onChange(of: keyText) { _, _ in saveKey() }
        // Lists the models on appearing, for each committed address, and on
        // refresh; a reply for an address no longer set is dropped.
        .task(id: ListingRequest(serverURL: ai.serverURL, refreshes: refreshes, isServer: backend == .server)) {
            await listModels()
        }
    }

    private struct ListingRequest: Equatable {
        let serverURL: String
        let refreshes: Int
        let isServer: Bool
    }

    // MARK: The model row

    @ViewBuilder private var modelRow: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Picker("Model", selection: modelBinding) {
                    ForEach(modelChoices, id: \.id) { choice in
                        Text(choice.label).tag(choice.id)
                    }
                }
                .disabled(isOff || address == nil)
                Button("Refresh", systemImage: "arrow.clockwise") { refreshes += 1 }
                    .labelStyle(.iconOnly)
                    .help("List the server's models again")
                    .disabled(isOff || address == nil || isLoading)
            }
            if let status = statusLine {
                HStack(spacing: 6) {
                    if isLoading { ProgressView().controlSize(.small) }
                    Text(status)
                }
                .font(.callout)
                .foregroundStyle(.secondary)
            }
        }
    }

    private var isLoading: Bool {
        if case .loading = listing { true } else { false }
    }

    private var statusLine: String? {
        if ai.serverURL.trimmingCharacters(in: .whitespaces).isEmpty { return nil }
        if address == nil { return "That isn't an http or https address." }
        switch listing {
        case .none: return nil
        case .loading: return "Loading…"
        case .loaded(_, let status), .failed(let status): return status
        }
    }

    /// The server's models, cloud ones marked; the saved model stays listed
    /// (and selected) even when the server doesn't offer it.
    private var modelChoices: [(id: String, label: String)] {
        var models: [ModelInfo] = []
        if case .loaded(let listed, _) = listing { models = listed }
        var choices = models.map { (id: $0.id, label: $0.isCloud ? "\($0.id) (cloud)" : $0.id) }
        let saved = ai.model
        if saved.isEmpty {
            choices.insert((id: "", label: "Choose a model"), at: 0)
        } else if !models.contains(where: { $0.id == saved }) {
            let isListed = if case .loaded = listing { true } else { false }
            choices.insert((id: saved, label: isListed ? "\(saved) (not on server)" : saved), at: 0)
        }
        return choices
    }

    private func listModels() async {
        guard backend == .server, let address else {
            listing = .none
            loadKey(for: address)
            return
        }
        loadKey(for: address)
        listing = .loading
        let server = ModelServerBackend(address: address, model: ai.model, key: storedKey.isEmpty ? nil : storedKey)
        let result: Listing
        do {
            let models = try await server.models()
            result = .loaded(models, status: ModelChoice.statusLine(models: .success(models), address: address))
        } catch let error as ModelError {
            result = .failed(status: ModelChoice.statusLine(models: .failure(error), address: address))
        } catch {
            result = .failed(status: error.localizedDescription)
        }
        // A newer address or refresh has started its own listing.
        guard !Task.isCancelled, self.address == address else { return }
        listing = result
    }

    // MARK: Writing

    private func write(_ change: (inout AISettings) -> Void) {
        var changed = ai
        change(&changed)
        guard changed != ai else { return }
        store.set(changed)
    }

    private func commitAddress() {
        let typed = addressText.trimmingCharacters(in: .whitespacesAndNewlines)
        write { $0.serverURL = typed }
    }

    /// Shows the key the Keychain holds for `address` (none without one).
    private func loadKey(for address: ServerAddress?) {
        let key = address.flatMap { KeychainSecret(account: $0.keychainAccount).read() } ?? ""
        keyProblem = nil
        storedKey = key
        keyText = key
    }

    /// Writes the key field to the Keychain for the address; an empty field deletes it.
    private func saveKey() {
        guard keyText != storedKey, let address else { return }
        let secret = KeychainSecret(account: address.keychainAccount)
        do {
            if keyText.isEmpty { try secret.delete() } else { try secret.write(keyText) }
            storedKey = keyText
            keyProblem = nil
        } catch let error as KeychainError {
            keyProblem = "Couldn't save the key in the Keychain (error \(error.status))."
        } catch {
            keyProblem = "Couldn't save the key in the Keychain: \(error.localizedDescription)"
        }
    }

    private var backendBinding: Binding<AIBackendChoice> {
        Binding(get: { backend }, set: { choice in write { $0.backend = choice } })
    }

    private var modelBinding: Binding<String> {
        Binding(get: { ai.model }, set: { model in write { $0.model = model } })
    }

    private var thinkingBinding: Binding<Bool> {
        Binding(get: { ai.allowsThinking }, set: { on in write { $0.allowsThinking = on } })
    }

    /// Why Apple's on-device model can't be used, or nil if it can.
    private static func onDeviceProblem() -> String? {
        if let forced = DebugOverrides.onDeviceUnavailable { return forced }
        #if canImport(FoundationModels)
        if case .unavailable(let reason) = OnDeviceBackend.availability() { return reason }
        return nil
        #else
        return "this build has no on-device model"
        #endif
    }
}
