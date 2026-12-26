import CoreAudio
import Foundation
import Synchronization

nonisolated final class RoomAudio: @unchecked Sendable {
    enum Failure: Error, CustomStringConvertible {
        case alreadyStarted
        case bridgeNotInstalled
        case unexpectedSampleRate(Float64)
        case coreAudio(String, OSStatus)

        var description: String {
            switch self {
            case .alreadyStarted: "OpenRooms Audio is already started"
            case .bridgeNotInstalled: "OpenRooms Audio driver is not installed (no device with UID \(RoomAudio.bridgeUID))"
            case .unexpectedSampleRate(let rate): "OpenRooms Audio bridge runs at \(rate) Hz instead of 48000 Hz"
            case .coreAudio(let call, let status): "\(call) failed with OSStatus \(status)"
            }
        }
    }

    static let bridgeUID = "dk.stephenson.openrooms.bridge"
    static let sampleRate: Float64 = 48_000

    private static let deliveryInterval = DispatchTimeInterval.milliseconds(10)
    private static let ioBufferFrames: UInt32 = 480

    private let microphone = Ring(capacity: 48_000)
    private let speaker = Ring(capacity: 48_000)
    private let lock = NSLock()
    private let receiveLock = NSLock()
    private let running = Atomic<Bool>(false)
    private let deliveryQueue = DispatchQueue(label: "dk.stephenson.openrooms.audio.playback", qos: .userInitiated)
    private let deliveryQueueKey = DispatchSpecificKey<Void>()
    private var device = AudioObjectID(kAudioObjectUnknown)
    private var ioProcID: AudioDeviceIOProcID?
    private var timer: DispatchSourceTimer?
    private var onPlayback: (@Sendable (Data) -> Void)?

    init() {
        deliveryQueue.setSpecific(key: deliveryQueueKey, value: ())
    }

    deinit {
        stop()
    }

    func start(onPlayback: @escaping @Sendable (Data) -> Void) throws {
        lock.lock()
        defer { lock.unlock() }
        guard ioProcID == nil else { throw Failure.alreadyStarted }

        let device = try Self.bridgeDevice()
        let rate = try Self.nominalSampleRate(of: device)
        guard rate == Self.sampleRate else { throw Failure.unexpectedSampleRate(rate) }
        var frames = Self.ioBufferFrames
        var bufferSizeAddress = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyBufferFrameSize,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        _ = AudioObjectSetPropertyData(device, &bufferSizeAddress, 0, nil, UInt32(MemoryLayout<UInt32>.size), &frames)

        receiveLock.lock()
        microphone.reset()
        receiveLock.unlock()
        speaker.reset()

        let microphone = microphone
        let speaker = speaker
        var procID: AudioDeviceIOProcID?
        var status = AudioDeviceCreateIOProcIDWithBlock(&procID, device, nil) { _, input, _, output, _ in
            let inputBuffers = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: input))
            if let buffer = inputBuffers.first, let data = buffer.mData {
                speaker.write(data.assumingMemoryBound(to: Float32.self), count: Int(buffer.mDataByteSize) / 4)
            }
            let outputBuffers = UnsafeMutableAudioBufferListPointer(output)
            if let buffer = outputBuffers.first, let data = buffer.mData {
                microphone.play(into: data.assumingMemoryBound(to: Float32.self), count: Int(buffer.mDataByteSize) / 4)
            }
        }
        guard status == noErr, let procID else { throw Failure.coreAudio("AudioDeviceCreateIOProcIDWithBlock", status) }

        self.device = device
        self.ioProcID = procID
        self.onPlayback = onPlayback
        let timer = DispatchSource.makeTimerSource(queue: deliveryQueue)
        timer.schedule(deadline: .now() + Self.deliveryInterval, repeating: Self.deliveryInterval)
        timer.setEventHandler { [weak self] in self?.deliverPlayback() }
        self.timer = timer
        running.store(true, ordering: .releasing)
        timer.resume()

        status = AudioDeviceStart(device, procID)
        guard status == noErr else {
            tearDown()
            throw Failure.coreAudio("AudioDeviceStart", status)
        }
    }

    func receive(_ pcm: Data) {
        guard running.load(ordering: .acquiring) else { return }
        receiveLock.lock()
        defer { receiveLock.unlock() }
        pcm.withUnsafeBytes { bytes in
            guard let samples = bytes.bindMemory(to: Float32.self).baseAddress else { return }
            microphone.write(samples, count: bytes.count / MemoryLayout<Float32>.size)
        }
    }

    func stop() {
        lock.lock()
        defer { lock.unlock() }
        guard ioProcID != nil else { return }
        tearDown()
    }

    private func tearDown() {
        running.store(false, ordering: .releasing)
        if let ioProcID {
            AudioDeviceStop(device, ioProcID)
            AudioDeviceDestroyIOProcID(device, ioProcID)
        }
        ioProcID = nil
        device = AudioObjectID(kAudioObjectUnknown)
        timer?.cancel()
        timer = nil
        if DispatchQueue.getSpecific(key: deliveryQueueKey) == nil {
            deliveryQueue.sync { onPlayback = nil }
        } else {
            onPlayback = nil
        }
    }

    private func deliverPlayback() {
        guard running.load(ordering: .acquiring), let onPlayback else { return }
        let frames = speaker.available
        guard frames > 0 else { return }
        var pcm = Data(count: frames * MemoryLayout<Float32>.size)
        let read = pcm.withUnsafeMutableBytes { bytes in
            speaker.read(into: bytes.bindMemory(to: Float32.self).baseAddress!, count: frames)
        }
        pcm.count = read * MemoryLayout<Float32>.size
        onPlayback(pcm)
    }

    private static func bridgeDevice() throws -> AudioObjectID {
        var uid = bridgeUID as CFString
        var device = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyTranslateUIDToDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let status = withUnsafeMutablePointer(to: &uid) { uidPointer in
            AudioObjectGetPropertyData(
                AudioObjectID(kAudioObjectSystemObject), &address,
                UInt32(MemoryLayout<CFString>.size), uidPointer, &size, &device
            )
        }
        guard status == noErr else { throw Failure.coreAudio("TranslateUIDToDevice", status) }
        guard device != kAudioObjectUnknown else { throw Failure.bridgeNotInstalled }
        return device
    }

    private static func nominalSampleRate(of device: AudioObjectID) throws -> Float64 {
        var rate: Float64 = 0
        var size = UInt32(MemoryLayout<Float64>.size)
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyNominalSampleRate,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let status = AudioObjectGetPropertyData(device, &address, 0, nil, &size, &rate)
        guard status == noErr else { throw Failure.coreAudio("NominalSampleRate", status) }
        return rate
    }

    private final class Ring: @unchecked Sendable {
        private static let minimumPrebufferFrames = 1_920
        private static let maximumPrebufferFrames = 7_200
        private static let prebufferGrowthFrames = 960
        private static let prebufferShrinkFrames = 480
        private static let shrinkAfterCleanFrames = 480_000
        private static let excessFrames = 7_200

        private let capacity: Int
        private let samples: UnsafeMutablePointer<Float32>
        private let writeCount = Atomic<Int>(0)
        private let readCount = Atomic<Int>(0)
        private var prebufferFrames = Ring.minimumPrebufferFrames
        private var prebuffering = true
        private var cleanFrames = 0

        init(capacity: Int) {
            self.capacity = capacity
            samples = .allocate(capacity: capacity)
            samples.initialize(repeating: 0, count: capacity)
        }

        deinit {
            samples.deallocate()
        }

        var available: Int {
            writeCount.load(ordering: .acquiring) - readCount.load(ordering: .relaxed)
        }

        func reset() {
            readCount.store(writeCount.load(ordering: .acquiring), ordering: .releasing)
            prebufferFrames = Ring.minimumPrebufferFrames
            prebuffering = true
            cleanFrames = 0
        }

        func write(_ source: UnsafePointer<Float32>, count: Int) {
            let written = writeCount.load(ordering: .relaxed)
            let free = capacity - (written - readCount.load(ordering: .acquiring))
            let frames = min(count, free)
            guard frames > 0 else { return }
            let start = written % capacity
            let first = min(frames, capacity - start)
            (samples + start).update(from: source, count: first)
            if frames > first { samples.update(from: source + first, count: frames - first) }
            writeCount.store(written + frames, ordering: .releasing)
        }

        @discardableResult
        func read(into destination: UnsafeMutablePointer<Float32>, count: Int) -> Int {
            let consumed = readCount.load(ordering: .relaxed)
            let frames = min(count, writeCount.load(ordering: .acquiring) - consumed)
            guard frames > 0 else { return 0 }
            let start = consumed % capacity
            let first = min(frames, capacity - start)
            destination.update(from: samples + start, count: first)
            if frames > first { (destination + first).update(from: samples, count: frames - first) }
            readCount.store(consumed + frames, ordering: .releasing)
            return frames
        }

        func play(into destination: UnsafeMutablePointer<Float32>, count: Int) {
            let buffered = available
            if prebuffering {
                guard buffered >= prebufferFrames else {
                    destination.update(repeating: 0, count: count)
                    return
                }
                prebuffering = false
            }
            if buffered > prebufferFrames + Ring.excessFrames {
                readCount.add(buffered - prebufferFrames, ordering: .releasing)
            }
            let frames = read(into: destination, count: count)
            if frames < count {
                (destination + frames).update(repeating: 0, count: count - frames)
                prebuffering = true
                prebufferFrames = min(prebufferFrames + Ring.prebufferGrowthFrames, Ring.maximumPrebufferFrames)
                cleanFrames = 0
                return
            }
            cleanFrames += count
            if cleanFrames >= Ring.shrinkAfterCleanFrames {
                cleanFrames = 0
                prebufferFrames = max(prebufferFrames - Ring.prebufferShrinkFrames, Ring.minimumPrebufferFrames)
            }
        }
    }
}
