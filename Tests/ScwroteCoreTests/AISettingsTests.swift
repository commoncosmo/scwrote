import Testing
@testable import ScwroteCore

struct AISettingsTests {
    private let unchosen = AISettings(backend: nil, serverURL: "", model: "", allowsThinking: true)

    /// Setting up a server with no backend chosen chooses the server, so it
    /// doesn't give way to the on-device model when Apple Intelligence comes
    /// on later.
    @Test func settingUpAServerChoosesIt() {
        #expect(unchosen.changed { $0.serverURL = "jethro:11434" }.backend == .server)
        #expect(unchosen.changed { $0.model = "granite4.2:8b" }.backend == .server)
        let changed = unchosen.changed { $0.serverURL = "jethro:11434" }
        #expect(changed.serverURL == "jethro:11434")
    }

    @Test func otherChangesLeaveTheChoiceOpen() {
        #expect(unchosen.changed { $0.allowsThinking = false }.backend == nil)
        // Committing the address it already has changes nothing.
        let set = AISettings(backend: nil, serverURL: "jethro", model: "m", allowsThinking: true)
        #expect(set.changed { $0.serverURL = "jethro" } == set)
    }

    @Test func aChosenBackendStays() {
        let onDevice = AISettings(backend: .onDevice, serverURL: "", model: "", allowsThinking: true)
        #expect(onDevice.changed { $0.serverURL = "jethro" }.backend == .onDevice)
        #expect(unchosen.changed { $0.backend = .onDevice; $0.model = "m" }.backend == .onDevice)
    }
}
