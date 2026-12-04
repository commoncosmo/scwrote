import Foundation

/// Splits a server-sent-events byte stream into events. Feed it bytes as they
/// arrive; each call returns the `data` payload of every event the bytes
/// completed (several `data:` lines joined by `\n`). Comments and other
/// fields are ignored.
public struct ServerSentEventParser: Sendable {
    private var line: [UInt8] = []
    private var data: [String] = []

    public init() {}

    public mutating func feed(_ bytes: some Sequence<UInt8>) -> [String] {
        var events: [String] = []
        for byte in bytes {
            guard byte == UInt8(ascii: "\n") else {
                line.append(byte)
                continue
            }
            if line.last == UInt8(ascii: "\r") { line.removeLast() }
            let text = String(decoding: line, as: UTF8.self)
            line.removeAll(keepingCapacity: true)
            if text.isEmpty {
                let payload = data.joined(separator: "\n")
                if !payload.isEmpty { events.append(payload) }
                data.removeAll()
            } else if text == "data" {
                data.append("")
            } else if text.hasPrefix("data:") {
                var value = text.dropFirst("data:".count)
                if value.hasPrefix(" ") { value = value.dropFirst() }
                data.append(String(value))
            }
        }
        return events
    }
}
