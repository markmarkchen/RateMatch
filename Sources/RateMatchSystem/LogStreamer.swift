import Foundation
import RateMatchCore

/// Runs `/usr/bin/log stream --style ndjson` with a predicate and delivers each event as it is logged.
/// Needs an admin user.
public final class LogStreamer {
    public let predicate: String
    public let level: String
    /// Called on `callbackQueue` for every event line.
    public var onLine: ((LogLine) -> Void)?
    /// Called on `callbackQueue` for every raw output line (for recording).
    public var onRawLine: ((String) -> Void)?
    /// Called on `callbackQueue` when the `log` process ends.
    public var onExit: ((Int32) -> Void)?

    private let callbackQueue: DispatchQueue
    private let readQueue = DispatchQueue(label: "RateMatch.LogStreamer.read")
    private var process: Process?
    private var buffer = LineBuffer()
    private var stopping = false

    public init(predicate: String, level: String = "info", callbackQueue: DispatchQueue = .main) {
        self.predicate = predicate
        self.level = level
        self.callbackQueue = callbackQueue
    }

    public var isRunning: Bool { process?.isRunning ?? false }
    public var pid: Int32? { process.map { $0.processIdentifier } }

    public func start() throws {
        guard process == nil else { return }
        stopping = false
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/log")
        p.arguments = ["stream", "--style", "ndjson", "--no-backtrace", "--level", level, "--predicate", predicate]
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = FileHandle.nullDevice

        pipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            guard let self else { return }
            if data.isEmpty {
                handle.readabilityHandler = nil
                return
            }
            self.readQueue.async { self.consume(data) }
        }
        p.terminationHandler = { [weak self] proc in
            guard let self else { return }
            let status = proc.terminationStatus
            self.readQueue.async {
                if let rest = self.buffer.flush() { self.deliver([rest]) }
                self.callbackQueue.async {
                    self.process = nil
                    if !self.stopping { self.onExit?(status) }
                }
            }
        }
        try p.run()
        process = p
    }

    public func stop() {
        stopping = true
        process?.terminate()
        process = nil
    }

    deinit {
        process?.terminate()
    }

    /// The command-line start every stream of this class shares.
    static let commandPrefix = "/usr/bin/log stream --style ndjson --no-backtrace"

    /// Ends streams left behind by an earlier run that was killed or crashed. They belong to no parent any
    /// more (ppid 1) and would otherwise live until Music next logs a matching line.
    @discardableResult
    public static func killOrphans() -> [Int32] {
        let ps = Process()
        ps.executableURL = URL(fileURLWithPath: "/bin/ps")
        ps.arguments = ["-ax", "-o", "pid=,ppid=,command="]
        let pipe = Pipe()
        ps.standardOutput = pipe
        guard (try? ps.run()) != nil else { return [] }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        ps.waitUntilExit()
        var killed: [Int32] = []
        for line in String(decoding: data, as: UTF8.self).split(separator: "\n") {
            let fields = line.split(separator: " ", maxSplits: 2, omittingEmptySubsequences: true)
            guard fields.count == 3, let pid = Int32(fields[0]), fields[1] == "1",
                  fields[2].hasPrefix(commandPrefix) else { continue }
            if kill(pid, SIGTERM) == 0 { killed.append(pid) }
        }
        return killed
    }

    private func consume(_ data: Data) {
        deliver(buffer.append(data))
    }

    private func deliver(_ lines: [String]) {
        guard !lines.isEmpty else { return }
        let parsed = lines.map { ($0, FormatLogParser.parseJSONLine($0)) }
        callbackQueue.async { [weak self] in
            guard let self else { return }
            for (raw, line) in parsed {
                self.onRawLine?(raw)
                if let line { self.onLine?(line) }
            }
        }
    }
}
