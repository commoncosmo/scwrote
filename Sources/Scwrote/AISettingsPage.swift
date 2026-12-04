import ScwroteCore
import SwiftUI

/// The Settings window's AI page: which model the AI features use. Each
/// control writes its setting at once (the address and the key on Return or
/// when their field loses focus; the key into the Keychain, never the
/// settings file). The Keychain is only used off the main thread, so a
/// Keychain prompt never stalls the app. While the settings file can't be
/// read, a note says why and the controls are off.
struct AISettingsPage: View {
    let store: SettingsStore

    /// The address as it is being typed; written when committed.
    @State private var addressText = ""
    @FocusState private var addressHasFocus: Bool
    /// The key field, what the Keychain holds, and the Keychain account both
    /// belong to (nil until a key is read for the address).
    @State private var keyText = ""
    @State private var storedKey = ""
    @State private var keyAccount: String?
    @FocusState private var keyHasFocus: Bool
    @State private var keyProblem: String?
    /// The latest key save; each waits for the one before it.
    @State private var keySave: Task<Void, Never>?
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
                    addressRow
                    modelRow
                    VStack(alignment: .leading, spacing: 4) {
                        SecureField("Key", text: $keyText, prompt: Text("Optional"))
                            .focused($keyHasFocus)
                            .onSubmit { saveKey(alwaysRefresh: true) }
                            .disabled(isOff || address == nil || keyAccount != address?.keychainAccount)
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
        .onChange(of: keyHasFocus) { _, hasFocus in
            if !hasFocus { saveKey() }
        }
        .onDisappear {
            commitAddress()
            saveKey()
        }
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

    // MARK: The address row

    /// The address field, with Verify (Return does the same) to connect and
    /// list the server's models. The example sits under the field, not in it,
    /// so an empty field never looks filled in.
    @ViewBuilder private var addressRow: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                TextField("Server address", text: $addressText, prompt: Text("Enter an address"))
                    .focused($addressHasFocus)
                    .onSubmit(verifyAddress)
                    .disabled(isOff)
                Button("Verify", action: verifyAddress)
                    .help("Connect to the server and list its models")
                    .disabled(isOff || typedAddress.isEmpty || isLoading)
            }
            // Verbatim, so the example isn't turned into a link.
            Text(verbatim: "For example, http://localhost:11434. Leave off /v1; scwrote adds it.")
                .font(.callout)
                .foregroundStyle(.secondary)
        }
    }

    private var typedAddress: String {
        addressText.trimmingCharacters(in: .whitespacesAndNewlines)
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
        // Typed but not yet verified: say how to connect.
        if !typedAddress.isEmpty, typedAddress != ai.serverURL {
            return "Press Verify to connect and list the server's models."
        }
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
            return
        }
        listing = .loading
        let account = address.keychainAccount
        await keySave?.value // a key being saved is listed with
        let secret = KeychainSecret(account: account)
        let key = await Task.detached { secret.read() }.value ?? ""
        guard !Task.isCancelled, self.address == address else { return }
        // Edits not yet saved for this address stay in the field.
        if keyAccount != account || keyText == storedKey { keyText = key }
        keyAccount = account
        storedKey = key
        let server = ModelServerBackend(address: address, model: ai.model, key: key.isEmpty ? nil : key)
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

    /// Writes the change; setting up a server with no backend chosen
    /// chooses the server (`AISettings.changed`).
    private func write(_ change: (inout AISettings) -> Void) {
        let changed = ai.changed(change)
        guard changed != ai else { return }
        store.set(changed)
    }

    private func commitAddress() {
        let typed = typedAddress
        write { $0.serverURL = typed }
    }

    /// Verify and Return: commits the typed address, which lists the models
    /// for a new one; an unchanged address is listed again, so Verify always
    /// checks the server now.
    private func verifyAddress() {
        if typedAddress == ai.serverURL {
            refreshes += 1
        } else {
            commitAddress()
        }
    }

    /// Writes the key field to the Keychain for its address (an empty field
    /// deletes the key), then lists the models again with it. With nothing
    /// to save, lists them again only if `alwaysRefresh`.
    private func saveKey(alwaysRefresh: Bool = false) {
        guard let account = keyAccount, keyText != storedKey else {
            if alwaysRefresh { refreshes += 1 }
            return
        }
        let value = keyText
        let secret = KeychainSecret(account: account)
        let previous = keySave
        keySave = Task {
            await previous?.value
            let problem = await Task.detached { () -> String? in
                do {
                    if value.isEmpty { try secret.delete() } else { try secret.write(value) }
                    return nil
                } catch let error as KeychainError {
                    return "Couldn't save the key in the Keychain (error \(error.status))."
                } catch {
                    return "Couldn't save the key in the Keychain: \(error.localizedDescription)"
                }
            }.value
            guard keyAccount == account else { return }
            keyProblem = problem
            if problem == nil {
                storedKey = value
                refreshes += 1
            }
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
