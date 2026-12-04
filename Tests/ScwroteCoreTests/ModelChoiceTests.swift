#if canImport(FoundationModels)
import Foundation
import Testing
@testable import ScwroteCore

struct ModelChoiceTests {
    private struct StubBackend: ModelBackend {
        let partBudget = 1
        func stream(_ request: ModelRequest) -> AsyncThrowingStream<ModelEvent, Error> {
            AsyncThrowingStream { $0.finish() }
        }
    }

    private func settings(
        _ backend: AIBackendChoice? = nil, url: String = "jethro", model: String = "m"
    ) -> AISettings {
        AISettings(backend: backend, serverURL: url, model: model, allowsThinking: true)
    }

    private func resolve(
        _ ai: AISettings, onDevice: OnDeviceAvailability = .available,
        models: Result<[ModelInfo], any Error>? = nil,
        key: @escaping (ServerAddress) -> String? = { _ in nil },
        makeServer: @escaping (ServerAddress, String, String?) -> any ModelBackend = { _, _, _ in StubBackend() }
    ) -> ModelChoice {
        ModelChoice.resolve(
            ai, onDevice: onDevice, key: key, models: models, makeServer: makeServer,
            makeOnDevice: { StubBackend() })
    }

    private func failure(_ choice: ModelChoice) -> String? {
        if case .failed(let message) = choice { message } else { nil }
    }

    private func label(_ choice: ModelChoice) -> String? {
        if case .ready(_, let destination) = choice { destination.label } else { nil }
    }

    private func setup(_ choice: ModelChoice) -> String? {
        if case .needsSetup(let message) = choice { message } else { nil }
    }

    @Test func unchosenPrefersOnDeviceWhenAvailable() {
        #expect(label(resolve(settings())) == "On-device")
    }

    @Test func unchosenFallsBackToServerWhenUnavailable() {
        let choice = resolve(settings(), onDevice: .unavailable(reason: "off"))
        #expect(label(choice) == "m on jethro")
    }

    @Test func serverDestinationMarksCloud() {
        let models = [ModelInfo(id: "glm-5.3:cloud", isCloud: true), ModelInfo(id: "m", isCloud: false)]
        let choice = resolve(settings(.server, model: "glm-5.3:cloud"), models: .success(models))
        #expect(label(choice) == "glm-5.3:cloud on jethro (cloud)")
        #expect(label(resolve(settings(.server, model: "m"), models: .success(models))) == "m on jethro")
    }

    /// The model list read before a run (for the cloud mark) found no
    /// server, or none that answered: the run stops there rather than send
    /// the chat after it.
    @Test func anUnreachableServerStopsTheRunBeforeTheChat() {
        let unreachable: [any Error] = [ModelError.timedOut, ModelError.cantReach(hostAndPort: "jethro:11434")]
        for error in unreachable {
            let choice = resolve(settings(.server, url: "jethro:11434"), models: .failure(error))
            #expect(failure(choice) == "Couldn't reach jethro:11434. Check the address in Settings, AI.")
        }
        // Other failures to list the models only leave the cloud mark off.
        for error: any Error in [ModelError.keyRejected, ModelError.malformedReply, URLError(.badServerResponse)] {
            #expect(label(resolve(settings(.server), models: .failure(error))) == "m on jethro")
        }
        // The on-device model doesn't care.
        #expect(label(resolve(settings(.onDevice), models: .failure(ModelError.timedOut))) == "On-device")
    }

    @Test func serverNeedsAnAddressAndAModel() {
        #expect(setup(resolve(settings(.server, url: ""))) == "Set a server address in Settings, AI.")
        #expect(setup(resolve(settings(.server, url: "http://"))) == "Set a server address in Settings, AI.")
        #expect(setup(resolve(settings(.server, model: ""))) == "Pick a model in Settings, AI.")
        #expect(
            setup(resolve(settings(url: ""), onDevice: .unavailable(reason: "x")))
                == "Set a server address in Settings, AI.")
    }

    @Test func onDeviceUnavailableNeedsSetup() {
        let choice = resolve(settings(.onDevice), onDevice: .unavailable(reason: "Apple Intelligence is turned off"))
        #expect(
            setup(choice)
                == "On-device model unavailable: Apple Intelligence is turned off. Choose a model server in Settings, AI.")
    }

    @Test func passesTheKeyForTheAddress() {
        var asked: String?
        var got: (String, String?)?
        _ = resolve(
            settings(.server, url: "jethro:11434"),
            key: { asked = $0.keychainAccount; return "secret" },
            makeServer: { _, model, key in got = (model, key); return StubBackend() })
        #expect(asked == "http://jethro:11434/v1")
        #expect(got?.0 == "m")
        #expect(got?.1 == "secret")
    }

    @Test func statusLines() throws {
        let address = try #require(ServerAddress("jethro"))
        let models = (0..<20).map { ModelInfo(id: "m\($0)", isCloud: false) }
        #expect(ModelChoice.statusLine(models: .success(models), address: address) == "Connected, 20 models")
        #expect(
            ModelChoice.statusLine(models: .failure(.cantReach(hostAndPort: "jethro:11434")), address: address)
                == "Couldn't reach jethro:11434")
        #expect(
            ModelChoice.statusLine(models: .failure(.keyRejected), address: address) == ModelError.keyRejected.message)
    }

    @Test func statusLineCountsOneModelInTheSingular() throws {
        let address = try #require(ServerAddress("jethro"))
        let one = [ModelInfo(id: "m", isCloud: false)]
        #expect(ModelChoice.statusLine(models: .success(one), address: address) == "Connected, 1 model")
        #expect(ModelChoice.statusLine(models: .success([]), address: address) == "Connected, 0 models")
    }
}
#endif
