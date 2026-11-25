/// What a key does while the proofreading panel has focus.
public enum ProofreadCommand: Equatable, Sendable {
    case down, up, accept, skip, acceptAll
    /// Esc: cancel a run, or give the keyboard back to nvim when none is going.
    case leave
}

/// Turns keys into proofreading commands.
public struct ProofreadKeyReader: Sendable {
    public init() {}

    public mutating func read(_ key: BrowserKey) -> ProofreadCommand? {
        switch key {
        case .character("j"), .down: .down
        case .character("k"), .up: .up
        case .enter: .accept
        case .character("x"): .skip
        case .character("A"): .acceptAll
        case .escape: .leave
        case .character, .left, .right, .halfPageDown, .halfPageUp: nil
        }
    }
}
