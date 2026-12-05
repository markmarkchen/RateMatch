import Foundation

/// One physical format a device offers (from CoreAudio's available physical formats).
public struct DeviceFormat: Equatable, Hashable, Sendable {
    public var minRate: Double
    public var maxRate: Double
    public var bitsPerChannel: Int
    public var channels: Int
    public var isLinearPCM: Bool
    public var isFloat: Bool
    public var isMixable: Bool

    public init(minRate: Double, maxRate: Double, bitsPerChannel: Int, channels: Int,
                isLinearPCM: Bool = true, isFloat: Bool = false, isMixable: Bool = true) {
        self.minRate = minRate
        self.maxRate = maxRate
        self.bitsPerChannel = bitsPerChannel
        self.channels = channels
        self.isLinearPCM = isLinearPCM
        self.isFloat = isFloat
        self.isMixable = isMixable
    }

    public func supports(rate: Double) -> Bool { rate >= minRate - 0.5 && rate <= maxRate + 0.5 }
}

public enum RateChooser {
    /// 44.1 kHz family (multiples of 11025) or 48 kHz family (multiples of 8000).
    static func family(of rate: Double) -> Double? {
        let r = rate.rounded()
        if r.truncatingRemainder(dividingBy: 11025) == 0 { return 11025 }
        if r.truncatingRemainder(dividingBy: 8000) == 0 { return 8000 }
        return nil
    }

    /// The device rate for a track rate:
    /// 1. the same rate, if the device has it;
    /// 2. else the highest rate of the same family below it (192k → 96k, 352.8k → 176.4k);
    /// 3. else the lowest rate of the same family above it (22.05k → 44.1k);
    /// 4. else the nearest rate.
    public static func deviceRate(forTrackRate rate: Double, supported: [Double]) -> Double? {
        guard !supported.isEmpty else { return nil }
        if let exact = supported.first(where: { abs($0 - rate) < 1 }) { return exact }
        if let fam = family(of: rate) {
            let same = supported.filter { family(of: $0) == fam }
            if let below = same.filter({ $0 < rate }).max() { return below }
            if let above = same.filter({ $0 > rate }).min() { return above }
        }
        return supported.min(by: { abs($0 - rate) < abs($1 - rate) })
    }

    /// The format to set at `rate`: linear PCM, mixable, the device's channel count, the most bits.
    /// Integer formats win over float at the same bit depth.
    public static func bestFormat(at rate: Double, among formats: [DeviceFormat], channels: Int) -> DeviceFormat? {
        usable(at: rate, among: formats, channels: channels).max(by: fewerBits)
    }

    /// The format with `bits` at `rate` (integer before float). Without `bits`, or when the device does not
    /// offer that depth at that rate, the format with the most bits.
    public static func format(at rate: Double, bits: Int?, among formats: [DeviceFormat],
                              channels: Int) -> DeviceFormat? {
        let candidates = usable(at: rate, among: formats, channels: channels)
        if let bits, let exact = candidates.filter({ $0.bitsPerChannel == bits }).max(by: fewerBits) {
            return exact
        }
        return candidates.max(by: fewerBits)
    }

    /// The bit depths a device offers at `rate`, most bits first. A depth offered as integer and as float
    /// is listed once, as integer.
    public static func bitDepths(at rate: Double, among formats: [DeviceFormat], channels: Int) -> [BitDepthChoice] {
        var byBits: [Int: BitDepthChoice] = [:]
        for f in usable(at: rate, among: formats, channels: channels) {
            if let known = byBits[f.bitsPerChannel], !known.isFloat { continue }
            byBits[f.bitsPerChannel] = BitDepthChoice(bits: f.bitsPerChannel, isFloat: f.isFloat)
        }
        return byBits.values.sorted { $0.bits > $1.bits }
    }

    /// The bits to ask the device for under `setting` (nil: the most it offers). Matching the track takes
    /// the fewest bits that hold the track's depth (a 24-bit track gets 32 bits on a device without 24), or
    /// the most when the track's depth is not known.
    public static func bits(for setting: BitDepthSetting, trackBits: Int?, at rate: Double,
                            among formats: [DeviceFormat], channels: Int) -> Int? {
        switch setting {
        case .highest:
            return nil
        case let .fixed(bits):
            return bits
        case .matchTrack:
            guard let track = trackBits, track > 0 else { return nil }
            let offered = bitDepths(at: rate, among: formats, channels: channels).map(\.bits)
            return offered.filter { $0 >= track }.min() ?? offered.max()
        }
    }

    private static func usable(at rate: Double, among formats: [DeviceFormat], channels: Int) -> [DeviceFormat] {
        formats.filter { $0.isLinearPCM && $0.isMixable && $0.channels == channels && $0.supports(rate: rate) }
    }

    /// Orders by bits, then integer above float.
    private static func fewerBits(_ a: DeviceFormat, _ b: DeviceFormat) -> Bool {
        if a.bitsPerChannel != b.bitsPerChannel { return a.bitsPerChannel < b.bitsPerChannel }
        return a.isFloat && !b.isFloat
    }
}

/// How a device's bit depth is chosen.
public enum BitDepthSetting: Equatable, Hashable, Sendable {
    /// The most bits the device offers: carries every track unchanged, and needs no switch of its own.
    case highest
    /// The fewest bits that hold the track's depth, switched at the track boundary.
    case matchTrack
    case fixed(Int)

    /// As kept in settings: nil = highest, 0 = match the track, otherwise the bits.
    public init(stored: Int?) {
        switch stored {
        case nil: self = .highest
        case 0?: self = .matchTrack
        case let bits?: self = .fixed(bits)
        }
    }

    public var stored: Int? {
        switch self {
        case .highest: return nil
        case .matchTrack: return 0
        case let .fixed(bits): return bits
        }
    }
}

/// A bit depth a device offers, for the bit-depth menu.
public struct BitDepthChoice: Hashable, Identifiable, Sendable {
    public var bits: Int
    public var isFloat: Bool
    public var id: Int { bits }
    public var label: String { "\(bits)-bit" + (isFloat ? " float" : "") }

    public init(bits: Int, isFloat: Bool) {
        self.bits = bits
        self.isFloat = isFloat
    }
}

// MARK: - Switch planning

public enum SwitchMode: String, CaseIterable, Identifiable, Sendable {
    /// Pause, switch, play the track from 0:00.
    case restart
    /// Pause, switch, continue where it paused.
    case resume
    /// Switch without pausing.
    case immediate

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .restart: return "Restart"
        case .resume: return "Resume"
        case .immediate: return "Immediate"
        }
    }

    public var explanation: String {
        switch self {
        case .restart:
            return "Pause, switch, then play the song from its first note. A short silence; nothing missed."
        case .resume:
            return "Pause, switch, then continue where it paused."
        case .immediate:
            return "Switch without pausing. The DAC's short mute lands in the song's first second."
        }
    }
}

public enum AfterSwitch: String, Equatable, Sendable {
    case restartTrack, resumeTrack
}

public enum SwitchAction: Equatable, Sendable {
    case none
    case switchOnly(rate: Double)
    case pauseAndSwitch(rate: Double, then: AfterSwitch)
}

public enum SwitchPlanner {
    /// What to do once a track's format is known.
    /// - Parameter isPlaying: Music is playing, or RateMatch paused it and will resume it.
    /// - Parameter targetBits: when the bit depth follows the track, the depth wanted; a different
    ///   `deviceBits` then needs a switch even at the same rate.
    public static func plan(mode: SwitchMode, isPlaying: Bool, canRewind: Bool,
                            deviceRate: Double, targetRate: Double,
                            deviceBits: Int? = nil, targetBits: Int? = nil) -> SwitchAction {
        if abs(deviceRate - targetRate) < 1, sameBits(deviceBits, targetBits) { return .none }
        if !isPlaying || mode == .immediate { return .switchOnly(rate: targetRate) }
        if mode == .restart, canRewind { return .pauseAndSwitch(rate: targetRate, then: .restartTrack) }
        return .pauseAndSwitch(rate: targetRate, then: .resumeTrack)
    }

    /// At a track change with a provisional (preloaded) format: pause at once if a switch looks likely, so
    /// less of the new track plays at the old rate.
    public static func shouldPauseEarly(mode: SwitchMode, isPlaying: Bool,
                                        deviceRate: Double, provisionalTargetRate: Double?,
                                        deviceBits: Int? = nil, targetBits: Int? = nil) -> Bool {
        guard mode != .immediate, isPlaying, let target = provisionalTargetRate else { return false }
        return abs(deviceRate - target) >= 1 || !sameBits(deviceBits, targetBits)
    }

    private static func sameBits(_ device: Int?, _ target: Int?) -> Bool {
        guard let device, let target else { return true }
        return device == target
    }

    /// After an early pause whose switch turned out unnecessary (or impossible): how to continue.
    public static func afterEarlyPause(mode: SwitchMode, canRewind: Bool) -> AfterSwitch {
        mode == .restart && canRewind ? .restartTrack : .resumeTrack
    }
}
