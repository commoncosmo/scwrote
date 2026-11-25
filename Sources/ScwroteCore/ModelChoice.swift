import Foundation

/// Where proofread text goes, in words for the panel: `<model> on <host>`,
/// `<model> on <host> (cloud)`, or `On-device`.
public struct ModelDestination: Equatable, Sendable {
    public let label: String

    public init(label: String) {
        self.label = label
    }
}

/// The outcome of turning AI settings into a model: a backend ready to use, or
/// a message telling the user what to set up.
public enum ModelChoice {
    case ready(any ModelBackend, ModelDestination)
    case needsSetup(String)

    /// The line under the server settings after listing its models.
    public static func statusLine(models: Result<[ModelInfo], ModelError>, address: ServerAddress) -> String {
        switch models {
        case .success(let models):
            "Connected, \(models.count) model\(models.count == 1 ? "" : "s")"
        case .failure(.cantReach(let hostAndPort)):
            "Couldn't reach \(hostAndPort)"
        case .failure(let error):
            error.message
        }
    }
}

#if canImport(FoundationModels)
extension ModelChoice {
    /// Picks the backend the settings call for. With no choice made, the
    /// on-device model is used when available, else the server.
    /// - Parameters:
    ///   - key: Looks up the server's key (from the Keychain) for an address.
    ///   - isCloud: Whether the chosen server model runs in the cloud, for the label.
    public static func resolve(
        _ ai: AISettings,
        onDevice: OnDeviceAvailability,
        key: (ServerAddress) -> String?,
        isCloud: Bool,
        makeServer: (ServerAddress, String, String?) -> any ModelBackend = {
            ModelServerBackend(address: $0, model: $1, key: $2)
        },
        makeOnDevice: () -> any ModelBackend = { OnDeviceBackend() }
    ) -> ModelChoice {
        let useOnDevice: Bool
        switch ai.backend {
        case .onDevice: useOnDevice = true
        case .server: useOnDevice = false
        case nil: useOnDevice = onDevice == .available
        }

        if useOnDevice {
            if case .unavailable(let reason) = onDevice {
                return .needsSetup(
                    "On-device model unavailable: \(reason). Choose a model server in Settings, AI.")
            }
            return .ready(makeOnDevice(), ModelDestination(label: "On-device"))
        }

        guard let address = ServerAddress(ai.serverURL) else {
            return .needsSetup("Set a server address in Settings, AI.")
        }
        let model = ai.model.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !model.isEmpty else {
            return .needsSetup("Pick a model in Settings, AI.")
        }
        let label = "\(model) on \(address.host)" + (isCloud ? " (cloud)" : "")
        return .ready(makeServer(address, model, key(address)), ModelDestination(label: label))
    }
}
#endif
