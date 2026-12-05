import Foundation

/// Collects bytes from a pipe and hands back complete lines. A pipe read can end in the middle of a line or
/// hold several lines, so each read must not be treated as one line.
public struct LineBuffer {
    private var pending = Data()
    /// A line longer than this without a newline is dropped, so a stuck stream cannot grow memory forever.
    public var maxLineBytes = 1 << 20

    public init() {}

    public mutating func append(_ data: Data) -> [String] {
        pending.append(data)
        var lines: [String] = []
        while let newline = pending.firstIndex(of: 0x0A) {
            var lineData = Data(pending[pending.startIndex..<newline])
            pending = Data(pending[pending.index(after: newline)...])
            if lineData.last == 0x0D { lineData.removeLast() }
            if let line = String(data: lineData, encoding: .utf8) { lines.append(line) }
        }
        if pending.count > maxLineBytes { pending.removeAll() }
        return lines
    }

    /// The unfinished line at the end of the stream, if any.
    public mutating func flush() -> String? {
        defer { pending.removeAll() }
        guard !pending.isEmpty else { return nil }
        return String(data: pending, encoding: .utf8)
    }
}
