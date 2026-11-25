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
        _ ai: AISettings, onDevice: OnDeviceAvailability = .available, isCloud: Bool = false,
        key: @escaping (ServerAddress) -> String? = { _ in nil },
        makeServer: @escaping (ServerAddress, String, String?) -> any ModelBackend = { _, _, _ in StubBackend() }
    ) -> ModelChoice {
        ModelChoice.resolve(
            ai, onDevice: onDevice, key: key, isCloud: isCloud, makeServer: makeServer,
            makeOnDevice: { StubBackend() })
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
        let choice = resolve(settings(.server, model: "glm-5.3:cloud"), isCloud: true)
        #expect(label(choice) == "glm-5.3:cloud on jethro (cloud)")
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
