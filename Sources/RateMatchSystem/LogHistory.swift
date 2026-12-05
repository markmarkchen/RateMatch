import Foundation
import RateMatchCore

/// Reads back what the system log kept: `/usr/bin/log show --style ndjson`. It takes about half a second
/// per minute of history, so call it off the main thread. Needs an admin user, like `log stream`.
public enum LogHistory {
    public enum ReadError: Error, CustomStringConvertible {
        case failed(status: Int32)

        public var description: String {
            switch self {
            case let .failed(status): return "log show ended with status \(status)"
            }
        }
    }

    /// The lines matching `predicate` logged from `start` (to the second) until now, or until `end`.
    public static func read(predicate: String, from start: Date, to end: Date? = nil) throws -> [LogLine] {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/log")
        process.arguments = ["show", "--style", "ndjson", "--info", "--no-backtrace", "--start", stamp(start),
                             "--predicate", predicate] + (end.map { ["--end", stamp($0.addingTimeInterval(1))] } ?? [])
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        try process.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { throw ReadError.failed(status: process.terminationStatus) }
        return String(decoding: data, as: UTF8.self).split(separator: "\n").compactMap {
            FormatLogParser.parseJSONLine(String($0))
        }.filter { line in end.map { line.date <= $0 } ?? true }
    }

    /// `log show` takes local time to the second.
    private static func stamp(_ date: Date) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return f.string(from: date)
    }
}
