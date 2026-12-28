import Foundation

/// Splits a child process's output into lines at the byte level, so a UTF-8
/// character cut across two pipe reads is decoded whole, and a final line
/// without a newline is still delivered.
struct LineSplitter {
    private var buffer = Data()

    /// Complete lines contained in `data` plus whatever was buffered before.
    mutating func append(_ data: Data) -> [String] {
        buffer.append(data)
        var lines: [String] = []
        while let newline = buffer.firstIndex(of: 0x0A) {
            lines.append(Self.decode(buffer[buffer.startIndex..<newline]))
            buffer.removeSubrange(buffer.startIndex...newline)
        }
        return lines
    }

    /// The trailing partial line, if any; empties the buffer.
    mutating func flush() -> String? {
        defer { buffer.removeAll() }
        return buffer.isEmpty ? nil : Self.decode(buffer[...])
    }

    private static func decode(_ bytes: Data.SubSequence) -> String {
        var line = String(decoding: bytes, as: UTF8.self)
        if line.hasSuffix("\r") { line.removeLast() }
        return line
    }
}

/// Reads a pipe on its own thread until EOF and hands each chunk to `onData`.
/// `waitForEnd` lets the owner finish once the output is drained, without
/// hanging forever when a leftover grandchild keeps the pipe open.
final class EngineOutputStream: @unchecked Sendable {
    private let drained = DispatchGroup()

    init(_ pipe: Pipe, onData: @escaping @Sendable (Data) -> Void) {
        let handle = pipe.fileHandleForReading
        drained.enter()
        Thread.detachNewThread { [drained] in
            while true {
                let chunk = handle.availableData
                if chunk.isEmpty { break }
                onData(chunk)
            }
            drained.leave()
        }
    }

    /// Blocks until EOF or `timeout`; returns false on timeout.
    @discardableResult
    func waitForEnd(timeout: TimeInterval) -> Bool {
        drained.wait(timeout: .now() + timeout) == .success
    }
}
