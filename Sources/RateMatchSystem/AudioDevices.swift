import CoreAudio
import Foundation
import RateMatchCore

public struct OutputDevice: Identifiable, Hashable, Sendable {
    public let id: AudioDeviceID
    public let uid: String
    public let name: String
    public let outputChannels: Int
    public let nominalRate: Double
    public let availableRates: [Double]
    public let transport: UInt32

    public init(id: AudioDeviceID, uid: String, name: String, outputChannels: Int, nominalRate: Double,
                availableRates: [Double], transport: UInt32) {
        self.id = id
        self.uid = uid
        self.name = name
        self.outputChannels = outputChannels
        self.nominalRate = nominalRate
        self.availableRates = availableRates
        self.transport = transport
    }

    public var isAirPlay: Bool { transport == kAudioDeviceTransportTypeAirPlay }
    public var isVirtual: Bool {
        transport == kAudioDeviceTransportTypeVirtual || transport == kAudioDeviceTransportTypeAggregate
    }
    /// A device whose rate RateMatch may change: real hardware with more than one rate.
    public var isSwitchable: Bool { !isAirPlay && !isVirtual && availableRates.count > 1 }

    public var transportName: String {
        switch transport {
        case kAudioDeviceTransportTypeUSB: return "USB"
        case kAudioDeviceTransportTypeBuiltIn: return "built-in"
        case kAudioDeviceTransportTypeHDMI: return "HDMI"
        case kAudioDeviceTransportTypeDisplayPort: return "DisplayPort"
        case kAudioDeviceTransportTypeBluetooth, kAudioDeviceTransportTypeBluetoothLE: return "Bluetooth"
        case kAudioDeviceTransportTypeAirPlay: return "AirPlay"
        case kAudioDeviceTransportTypeVirtual: return "virtual"
        case kAudioDeviceTransportTypeAggregate: return "aggregate"
        case kAudioDeviceTransportTypeThunderbolt: return "Thunderbolt"
        default: return "other"
        }
    }
}

/// CoreAudio queries and changes. Adapted from RoomEQ's `AudioDevices`, plus physical formats and listeners.
public enum AudioDevices {
    static func address(_ selector: AudioObjectPropertySelector,
                        _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
    }

    static let system = AudioObjectID(kAudioObjectSystemObject)

    public static func deviceIDs() -> [AudioDeviceID] {
        array(system, address(kAudioHardwarePropertyDevices), of: AudioDeviceID.self)
    }

    public static func defaultOutputDeviceID() -> AudioDeviceID? {
        var addr = address(kAudioHardwarePropertyDefaultOutputDevice)
        var id = AudioDeviceID(0)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(system, &addr, 0, nil, &size, &id) == noErr, id != 0 else { return nil }
        return id
    }

    public static func device(_ id: AudioDeviceID) -> OutputDevice? {
        let channels = channelCount(id, scope: kAudioObjectPropertyScopeOutput)
        guard channels > 0 else { return nil }
        return OutputDevice(id: id, uid: string(id, kAudioDevicePropertyDeviceUID),
                            name: string(id, kAudioObjectPropertyName).trimmingCharacters(in: .whitespacesAndNewlines),
                            outputChannels: channels,
                            nominalRate: nominalRate(id), availableRates: availableRates(id),
                            transport: transport(id))
    }

    public static func outputDevices() -> [OutputDevice] {
        deviceIDs().compactMap(device)
    }

    public static func device(uid: String) -> OutputDevice? {
        outputDevices().first { $0.uid == uid }
    }

    /// The outputs System Settings offers: devices that can be the default output and are not hidden.
    public static func selectableOutputs() -> [OutputDevice] {
        outputDevices().filter { d in
            (uint32(d.id, kAudioDevicePropertyDeviceCanBeDefaultDevice, kAudioObjectPropertyScopeOutput) ?? 0) != 0
                && (uint32(d.id, kAudioDevicePropertyIsHidden) ?? 0) == 0
        }
    }

    /// Makes `id` the system output, the device Music plays to.
    @discardableResult
    public static func setDefaultOutputDevice(_ id: AudioDeviceID) -> OSStatus {
        var addr = address(kAudioHardwarePropertyDefaultOutputDevice)
        var value = id
        return AudioObjectSetPropertyData(system, &addr, 0, nil, UInt32(MemoryLayout<AudioDeviceID>.size), &value)
    }

    // MARK: properties

    static func array<T>(_ object: AudioObjectID, _ addressValue: AudioObjectPropertyAddress, of: T.Type) -> [T] {
        var addr = addressValue
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(object, &addr, 0, nil, &size) == noErr, size > 0 else { return [] }
        let count = Int(size) / MemoryLayout<T>.stride
        let raw = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: MemoryLayout<T>.alignment)
        defer { raw.deallocate() }
        guard AudioObjectGetPropertyData(object, &addr, 0, nil, &size, raw) == noErr else { return [] }
        let typed = raw.bindMemory(to: T.self, capacity: count)
        return Array(UnsafeBufferPointer(start: typed, count: Int(size) / MemoryLayout<T>.stride))
    }

    static func string(_ id: AudioObjectID, _ selector: AudioObjectPropertySelector) -> String {
        var addr = address(selector)
        var value: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        let status = withUnsafeMutablePointer(to: &value) {
            AudioObjectGetPropertyData(id, &addr, 0, nil, &size, $0)
        }
        guard status == noErr, let v = value else { return "" }
        return v.takeRetainedValue() as String
    }

    static func uint32(_ id: AudioObjectID, _ selector: AudioObjectPropertySelector,
                       _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> UInt32? {
        var addr = address(selector, scope)
        var value: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        guard AudioObjectGetPropertyData(id, &addr, 0, nil, &size, &value) == noErr else { return nil }
        return value
    }

    static func channelCount(_ id: AudioDeviceID, scope: AudioObjectPropertyScope) -> Int {
        var addr = address(kAudioDevicePropertyStreamConfiguration, scope)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(id, &addr, 0, nil, &size) == noErr, size > 0 else { return 0 }
        let raw = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { raw.deallocate() }
        guard AudioObjectGetPropertyData(id, &addr, 0, nil, &size, raw) == noErr else { return 0 }
        let list = UnsafeMutableAudioBufferListPointer(raw.assumingMemoryBound(to: AudioBufferList.self))
        return list.reduce(0) { $0 + Int($1.mNumberChannels) }
    }

    public static func nominalRate(_ id: AudioDeviceID) -> Double {
        var addr = address(kAudioDevicePropertyNominalSampleRate)
        var rate: Float64 = 0
        var size = UInt32(MemoryLayout<Float64>.size)
        guard AudioObjectGetPropertyData(id, &addr, 0, nil, &size, &rate) == noErr else { return 0 }
        return rate
    }

    public static func availableRates(_ id: AudioDeviceID) -> [Double] {
        let ranges = array(id, address(kAudioDevicePropertyAvailableNominalSampleRates), of: AudioValueRange.self)
        return expandRateRanges(ranges.map { (min: $0.mMinimum, max: $0.mMaximum) })
    }

    static func transport(_ id: AudioDeviceID) -> UInt32 {
        uint32(id, kAudioDevicePropertyTransportType) ?? 0
    }

    public static func isRunningSomewhere(_ id: AudioDeviceID) -> Bool {
        (uint32(id, kAudioDevicePropertyDeviceIsRunningSomewhere) ?? 0) != 0
    }

    @discardableResult
    public static func setNominalRate(_ id: AudioDeviceID, _ rate: Double) -> OSStatus {
        var addr = address(kAudioDevicePropertyNominalSampleRate)
        var value: Float64 = rate
        return AudioObjectSetPropertyData(id, &addr, 0, nil, UInt32(MemoryLayout<Float64>.size), &value)
    }

    // MARK: physical formats (first output stream)

    public static func firstOutputStream(_ id: AudioDeviceID) -> AudioStreamID? {
        array(id, address(kAudioDevicePropertyStreams, kAudioObjectPropertyScopeOutput), of: AudioStreamID.self).first
    }

    public static func physicalFormat(_ stream: AudioStreamID) -> AudioStreamBasicDescription? {
        var addr = address(kAudioStreamPropertyPhysicalFormat)
        var asbd = AudioStreamBasicDescription()
        var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        guard AudioObjectGetPropertyData(stream, &addr, 0, nil, &size, &asbd) == noErr else { return nil }
        return asbd
    }

    public static func availablePhysicalFormats(_ stream: AudioStreamID) -> [AudioStreamRangedDescription] {
        array(stream, address(kAudioStreamPropertyAvailablePhysicalFormats), of: AudioStreamRangedDescription.self)
    }

    @discardableResult
    public static func setPhysicalFormat(_ stream: AudioStreamID, _ format: AudioStreamBasicDescription) -> OSStatus {
        var addr = address(kAudioStreamPropertyPhysicalFormat)
        var value = format
        return AudioObjectSetPropertyData(stream, &addr, 0, nil,
                                          UInt32(MemoryLayout<AudioStreamBasicDescription>.size), &value)
    }

    public static func deviceFormat(_ ranged: AudioStreamRangedDescription) -> DeviceFormat {
        let f = ranged.mFormat
        var minRate = ranged.mSampleRateRange.mMinimum
        var maxRate = ranged.mSampleRateRange.mMaximum
        if f.mSampleRate > 0, minRate == 0, maxRate == 0 { minRate = f.mSampleRate; maxRate = f.mSampleRate }
        return DeviceFormat(minRate: minRate, maxRate: maxRate, bitsPerChannel: Int(f.mBitsPerChannel),
                            channels: Int(f.mChannelsPerFrame),
                            isLinearPCM: f.mFormatID == kAudioFormatLinearPCM,
                            isFloat: f.mFormatFlags & kAudioFormatFlagIsFloat != 0,
                            isMixable: f.mFormatFlags & kAudioFormatFlagIsNonMixable == 0)
    }

    /// The physical formats the device's first output stream offers, and its current channel count.
    public static func formatChoices(_ id: AudioDeviceID) -> (formats: [DeviceFormat], channels: Int)? {
        guard let stream = firstOutputStream(id), let current = physicalFormat(stream) else { return nil }
        return (availablePhysicalFormats(stream).map(deviceFormat), Int(current.mChannelsPerFrame))
    }

    /// The current physical format as rate and bit depth.
    public static func currentFormat(_ id: AudioDeviceID) -> AudioFormat {
        let rate = nominalRate(id)
        let bits = firstOutputStream(id).flatMap(physicalFormat).map { Int($0.mBitsPerChannel) }
        return AudioFormat(sampleRate: rate, bitDepth: bits)
    }
}

/// A CoreAudio property listener that stays registered while this object lives.
public final class PropertyListener {
    private let object: AudioObjectID
    private var addr: AudioObjectPropertyAddress
    private let queue: DispatchQueue
    private let block: AudioObjectPropertyListenerBlock

    public init(object: AudioObjectID, selector: AudioObjectPropertySelector,
                scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal,
                queue: DispatchQueue = .main, handler: @escaping () -> Void) {
        self.object = object
        self.addr = AudioDevices.address(selector, scope)
        self.queue = queue
        self.block = { _, _ in handler() }
        AudioObjectAddPropertyListenerBlock(object, &addr, queue, block)
    }

    deinit {
        AudioObjectRemovePropertyListenerBlock(object, &addr, queue, block)
    }
}

// MARK: - Switching

public struct SwitchResult: Sendable {
    public var succeeded: Bool
    /// Seconds from the request to CoreAudio reporting the new rate.
    public var confirmTime: TimeInterval
    public var format: AudioFormat
    public var method: String
    public var status: OSStatus
}

public enum RateSwitcher {
    /// Sets `rate` with the most bits the device offers at that rate (or with `bits`, when the device offers
    /// that depth there), as one change of the physical format when possible (a rate change and a bit-depth
    /// change would otherwise reset the DAC twice). Falls back to the nominal rate. Does nothing when the
    /// device already has that format. Waits until CoreAudio reports the new rate, up to `timeout`.
    public static func switchDevice(_ id: AudioDeviceID, to rate: Double, bits: Int? = nil,
                                    timeout: TimeInterval = 3) async -> SwitchResult {
        let start = Date()
        var method = "nominal rate"
        var status: OSStatus = noErr

        if let stream = AudioDevices.firstOutputStream(id), let current = AudioDevices.physicalFormat(stream) {
            let ranged = AudioDevices.availablePhysicalFormats(stream)
            let candidates = ranged.map(AudioDevices.deviceFormat)
            if let chosen = RateChooser.format(at: rate, bits: bits, among: candidates,
                                               channels: Int(current.mChannelsPerFrame)),
               let index = candidates.firstIndex(of: chosen) {
                let isFloat = current.mFormatFlags & kAudioFormatFlagIsFloat != 0
                if abs(current.mSampleRate - rate) < 1, Int(current.mBitsPerChannel) == chosen.bitsPerChannel,
                   isFloat == chosen.isFloat, abs(AudioDevices.nominalRate(id) - rate) < 1 {
                    return SwitchResult(succeeded: true, confirmTime: 0, format: AudioDevices.currentFormat(id),
                                        method: "already set", status: noErr)
                }
                var asbd = ranged[index].mFormat
                asbd.mSampleRate = rate
                status = AudioDevices.setPhysicalFormat(stream, asbd)
                method = "physical format \(BitDepthChoice(bits: chosen.bitsPerChannel, isFloat: chosen.isFloat).label)"
            } else {
                status = -1
            }
        } else {
            status = -1
        }
        if status != noErr {
            method = "nominal rate"
            status = AudioDevices.setNominalRate(id, rate)
        }

        let confirmed = await waitForRate(id, rate, timeout: timeout)
        return SwitchResult(succeeded: confirmed, confirmTime: Date().timeIntervalSince(start),
                            format: AudioDevices.currentFormat(id), method: method, status: status)
    }

    /// Polls every 10 ms until the device reports `rate`.
    public static func waitForRate(_ id: AudioDeviceID, _ rate: Double, timeout: TimeInterval) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if abs(AudioDevices.nominalRate(id) - rate) < 1 { return true }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        return abs(AudioDevices.nominalRate(id) - rate) < 1
    }
}
