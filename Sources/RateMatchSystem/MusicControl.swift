import AppKit
import Foundation
import RateMatchCore

/// Listens for Music's `com.apple.Music.playerInfo` notifications.
public final class PlayerInfoObserver {
    public static let notificationName = Notification.Name("com.apple.Music.playerInfo")
    private var token: NSObjectProtocol?

    public init(handler: @escaping (PlayerInfo, [AnyHashable: Any]) -> Void) {
        token = DistributedNotificationCenter.default().addObserver(
            forName: Self.notificationName, object: nil, queue: .main
        ) { note in
            let info = note.userInfo ?? [:]
            handler(PlayerInfo(userInfo: info), info)
        }
    }

    deinit {
        if let token { DistributedNotificationCenter.default().removeObserver(token) }
    }
}

/// Watches Music launching and quitting.
public final class MusicAppObserver {
    public static let bundleID = "com.apple.Music"
    private var tokens: [NSObjectProtocol] = []

    public static var isRunning: Bool {
        !NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).isEmpty
    }

    public init(handler: @escaping (_ running: Bool) -> Void) {
        let center = NSWorkspace.shared.notificationCenter
        for (name, running) in [(NSWorkspace.didLaunchApplicationNotification, true),
                                (NSWorkspace.didTerminateApplicationNotification, false)] {
            tokens.append(center.addObserver(forName: name, object: nil, queue: .main) { note in
                let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
                if app?.bundleIdentifier == Self.bundleID { handler(running) }
            })
        }
    }

    deinit {
        tokens.forEach { NSWorkspace.shared.notificationCenter.removeObserver($0) }
    }
}

/// Controls Music with AppleScript. Use from the main thread only (NSAppleScript's rule). Every command
/// first checks that Music is running, so a command never launches it.
public final class MusicScripting {
    public enum ScriptError: Error, CustomStringConvertible {
        case notRunning
        /// The user has not allowed RateMatch to control Music (-1743).
        case notPermitted
        case failed(code: Int, message: String)

        public var description: String {
            switch self {
            case .notRunning: return "Music is not running"
            case .notPermitted: return "not allowed to control Music (System Settings → Privacy & Security → Automation)"
            case let .failed(code, message): return "AppleScript error \(code): \(message)"
            }
        }
    }

    public struct TrackDetails: Sendable {
        public var trackClass: String
        /// Nil when Music reports none (streamed tracks).
        public var sampleRate: Double?
    }

    private var compiled: [String: NSAppleScript] = [:]

    public init() {}

    private func run(_ body: String) throws -> NSAppleEventDescriptor {
        guard MusicAppObserver.isRunning else { throw ScriptError.notRunning }
        let source = "with timeout of 3 seconds\ntell application \"Music\"\n\(body)\nend tell\nend timeout"
        let script: NSAppleScript
        if let cached = compiled[body] {
            script = cached
        } else {
            guard let s = NSAppleScript(source: source) else { throw ScriptError.failed(code: 0, message: "bad script") }
            var error: NSDictionary?
            s.compileAndReturnError(&error)
            if let error { throw Self.error(from: error) }
            compiled[body] = s
            script = s
        }
        var error: NSDictionary?
        let result = script.executeAndReturnError(&error)
        if let error { throw Self.error(from: error) }
        return result
    }

    private static func error(from dict: NSDictionary) -> ScriptError {
        let code = (dict[NSAppleScript.errorNumber] as? Int) ?? 0
        if code == -1743 { return .notPermitted }
        if code == -600 { return .notRunning }
        return .failed(code: code, message: dict[NSAppleScript.errorMessage] as? String ?? "")
    }

    public func pause() throws { _ = try run("pause") }
    public func play() throws { _ = try run("play") }
    public func setPosition(_ seconds: Double) throws {
        _ = try run("set player position to \(String(format: "%.3f", seconds))")
    }

    public func playerState() throws -> String {
        try run("get player state as text").stringValue ?? ""
    }

    public func playerPosition() throws -> Double {
        let d = try run("get player position")
        return d.doubleValue
    }

    /// The current track's name, artist and album, for the panel when RateMatch starts while Music plays.
    public func currentTrackTitle() throws -> (name: String, artist: String, album: String) {
        let d = try run("get {name, artist, album} of current track")
        return (d.atIndex(1)?.stringValue ?? "", d.atIndex(2)?.stringValue ?? "", d.atIndex(3)?.stringValue ?? "")
    }

    /// What Music is playing, for a reload: nil when it has no track.
    public struct NowPlaying: Sendable {
        /// The persistent ID in the form of the change notification's `trackID`.
        public var trackID: String
        public var name: String
        public var artist: String
        public var album: String
        /// Seconds; nil for radio and live streams.
        public var duration: Double?
        public var position: Double
        public var state: PlayerInfo.State

        public var info: PlayerInfo {
            PlayerInfo(state: state, trackID: trackID, name: name, artist: artist, album: album, totalTime: duration)
        }
    }

    public func nowPlaying() throws -> NowPlaying? {
        let d = try run("""
            if player state is stopped then return missing value
            set t to current track
            return {persistent ID of t, name of t, artist of t, album of t, duration of t, player position, player state as text}
            """)
        guard d.numberOfItems == 7 else { return nil }  // missing value
        func number(_ i: Int) -> Double? {
            guard let item = d.atIndex(i), item.descriptorType != typeType, item.descriptorType != typeNull,
                  let value = item.coerce(toDescriptorType: typeIEEE64BitFloatingPoint)?.doubleValue
            else { return nil }
            return value
        }
        let name = d.atIndex(2)?.stringValue ?? ""
        let artist = d.atIndex(3)?.stringValue ?? ""
        // The notification gives the persistent ID as a number; print it the same way (no leading zeros).
        let hex = d.atIndex(1)?.stringValue ?? ""
        let id = UInt64(hex, radix: 16).map { String($0, radix: 16, uppercase: true) } ?? "\(name)\u{1F}\(artist)"
        let state: PlayerInfo.State
        switch d.atIndex(7)?.stringValue {
        case "playing": state = .playing
        case "paused": state = .paused
        case "stopped": state = .stopped
        default: state = .unknown
        }
        return NowPlaying(trackID: id, name: name, artist: artist, album: d.atIndex(4)?.stringValue ?? "",
                          duration: number(5).flatMap { $0 > 0 ? $0 : nil }, position: number(6) ?? 0, state: state)
    }

    /// The current track's artwork in its original format (JPEG or PNG), or nil when it has none yet.
    /// Streamed tracks may get theirs a moment after they start.
    public func currentArtwork() throws -> Data? {
        let d = try run("""
            if (count of artworks of current track) is 0 then return missing value
            return raw data of artwork 1 of current track
            """)
        if d.descriptorType == typeType || d.descriptorType == typeNull { return nil }  // missing value
        let data = d.data
        return data.isEmpty ? nil : data
    }

    /// The current track's class and sample rate. Music fills `sample rate` for library files; for
    /// streamed tracks it is missing or 0.
    public func currentTrackDetails() throws -> TrackDetails {
        let d = try run("get {class of current track as text, sample rate of current track}")
        let cls = d.atIndex(1)?.stringValue ?? ""
        var rate: Double?
        if let item = d.atIndex(2), item.descriptorType != typeType {
            let value = Double(item.int32Value)
            if value > 0 { rate = value }
        }
        return TrackDetails(trackClass: cls, sampleRate: rate)
    }
}
