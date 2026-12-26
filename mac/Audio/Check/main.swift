import CoreAudio
import Foundation
import Synchronization

let sampleRate = 48_000.0
let remoteToneHz = 440.0
let meetingToneHz = 1_000.0
let amplitude: Float32 = 0.5
var failures = 0

@MainActor func check(_ passed: Bool, _ label: String, _ detail: String) {
    print("\(passed ? "PASS" : "FAIL")  \(label): \(detail)")
    if !passed { failures += 1 }
}

func toneAmplitude(_ samples: ArraySlice<Float32>, hz: Double) -> Double {
    var real = 0.0
    var imaginary = 0.0
    for (offset, sample) in samples.enumerated() {
        let angle = 2 * Double.pi * hz * Double(offset) / sampleRate
        real += Double(sample) * cos(angle)
        imaginary -= Double(sample) * sin(angle)
    }
    return 2 * (real * real + imaginary * imaginary).squareRoot() / Double(max(samples.count, 1))
}

func rms(_ samples: ArraySlice<Float32>) -> Double {
    (samples.reduce(0.0) { $0 + Double($1) * Double($1) } / Double(max(samples.count, 1))).squareRoot()
}

func dropoutRuns(_ samples: ArraySlice<Float32>) -> [Int] {
    var runs: [Int] = []
    var run = 0
    for sample in samples {
        if abs(sample) < 1e-6 {
            run += 1
        } else {
            if run >= 8 { runs.append(run) }
            run = 0
        }
    }
    if run >= 8 { runs.append(run) }
    return runs
}

func dropouts(_ samples: ArraySlice<Float32>) -> Int {
    dropoutRuns(samples).count
}

func peak(_ samples: ArraySlice<Float32>) -> Float32 {
    samples.reduce(0) { max($0, abs($1)) }
}

func describe(_ samples: ArraySlice<Float32>) -> String {
    String(
        format: "440 Hz %.3f, 1000 Hz %.4f, rms %.3f, ",
        toneAmplitude(samples, hz: remoteToneHz), toneAmplitude(samples, hz: meetingToneHz), rms(samples)
    ) + "dropout lengths \(dropoutRuns(samples))"
}

func wait(_ seconds: Double) {
    Thread.sleep(forTimeInterval: seconds)
}

func device(uid: String) -> AudioObjectID {
    var uid = uid as CFString
    var device = AudioObjectID(kAudioObjectUnknown)
    var size = UInt32(MemoryLayout<AudioObjectID>.size)
    var address = AudioObjectPropertyAddress(
        mSelector: kAudioHardwarePropertyTranslateUIDToDevice,
        mScope: kAudioObjectPropertyScopeGlobal,
        mElement: kAudioObjectPropertyElementMain
    )
    _ = withUnsafeMutablePointer(to: &uid) {
        AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject), &address, UInt32(MemoryLayout<CFString>.size), $0, &size, &device
        )
    }
    return device
}

func isListed(_ target: AudioObjectID) -> Bool {
    var address = AudioObjectPropertyAddress(
        mSelector: kAudioHardwarePropertyDevices,
        mScope: kAudioObjectPropertyScopeGlobal,
        mElement: kAudioObjectPropertyElementMain
    )
    var size: UInt32 = 0
    AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size)
    var devices = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
    AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &devices)
    return devices.contains(target)
}

final class Capture: @unchecked Sendable {
    let capacity = 48_000 * 60
    let samples: UnsafeMutablePointer<Float32>
    let count = Atomic<Int>(0)
    let discontinuities = Atomic<Int>(0)
    var expectedSampleTime = -1

    init() {
        samples = .allocate(capacity: capacity)
    }

    func append(_ source: UnsafePointer<Float32>, frames: Int, sampleTime: Int) {
        if expectedSampleTime >= 0, sampleTime != expectedSampleTime { discontinuities.add(1, ordering: .relaxed) }
        expectedSampleTime = sampleTime + frames
        let start = count.load(ordering: .relaxed)
        let frames = min(frames, capacity - start)
        (samples + start).update(from: source, count: frames)
        count.store(start + frames, ordering: .releasing)
    }

    func slice(_ range: Range<Int>) -> ArraySlice<Float32> {
        let upper = min(range.upperBound, count.load(ordering: .acquiring))
        let lower = min(range.lowerBound, upper)
        return Array(UnsafeBufferPointer(start: samples + lower, count: upper - lower))[...]
    }

    func last(_ seconds: Double) -> ArraySlice<Float32> {
        let end = count.load(ordering: .acquiring)
        return slice(max(0, end - Int(seconds * sampleRate))..<end)
    }
}

enum MeetingOutput: Int { case silence, tone, burst }

final class MeetingApp: @unchecked Sendable {
    let device: AudioObjectID
    let microphone = Capture()
    let output = Atomic<Int>(MeetingOutput.silence.rawValue)
    let burstSampleTime = Atomic<Int>(-1)
    let burstInputSampleTime = Atomic<Int>(-1)
    let burstCaptureIndex = Atomic<Int>(-1)
    var phase = 0.0
    var procID: AudioDeviceIOProcID?

    init(device: AudioObjectID) {
        self.device = device
    }

    func start() {
        let status = AudioDeviceCreateIOProcIDWithBlock(&procID, device, nil) { [self] _, input, inputTime, output, outputTime in
            let captured = microphone.count.load(ordering: .relaxed)
            let inputBuffers = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: input))
            if let buffer = inputBuffers.first, let data = buffer.mData {
                microphone.append(
                    data.assumingMemoryBound(to: Float32.self), frames: Int(buffer.mDataByteSize) / 4,
                    sampleTime: Int(inputTime.pointee.mSampleTime)
                )
            }
            let outputBuffers = UnsafeMutableAudioBufferListPointer(output)
            guard let buffer = outputBuffers.first, let data = buffer.mData else { return }
            let samples = data.assumingMemoryBound(to: Float32.self)
            let frames = Int(buffer.mDataByteSize) / 4
            switch MeetingOutput(rawValue: self.output.load(ordering: .relaxed)) {
            case .tone:
                for i in 0..<frames {
                    samples[i] = amplitude * Float32(sin(phase))
                    phase += 2 * Double.pi * meetingToneHz / sampleRate
                }
            case .burst:
                if burstSampleTime.load(ordering: .relaxed) < 0 {
                    burstInputSampleTime.store(Int(inputTime.pointee.mSampleTime), ordering: .relaxed)
                    burstCaptureIndex.store(captured, ordering: .relaxed)
                    burstSampleTime.store(Int(outputTime.pointee.mSampleTime), ordering: .relaxed)
                    phase = 0
                }
                for i in 0..<frames {
                    samples[i] = amplitude * Float32(cos(phase))
                    phase += 2 * Double.pi * meetingToneHz / sampleRate
                }
            default:
                samples.update(repeating: 0, count: frames)
            }
        }
        precondition(status == noErr, "AudioDeviceCreateIOProcIDWithBlock \(status)")
        precondition(AudioDeviceStart(device, procID) == noErr, "AudioDeviceStart")
    }

    func stop() {
        AudioDeviceStop(device, procID)
        AudioDeviceDestroyIOProcID(device, procID!)
        procID = nil
    }
}

final class Playback: @unchecked Sendable {
    private let lock = NSLock()
    private var samples: [Float32] = []
    private var echo: RoomAudio?

    func append(_ pcm: Data) {
        lock.lock()
        pcm.withUnsafeBytes { samples.append(contentsOf: $0.bindMemory(to: Float32.self)) }
        let echo = echo
        lock.unlock()
        echo?.receive(pcm)
    }

    func echo(into roomAudio: RoomAudio?) {
        lock.lock()
        echo = roomAudio
        lock.unlock()
    }

    var count: Int {
        lock.lock()
        defer { lock.unlock() }
        return samples.count
    }

    func last(_ seconds: Double) -> ArraySlice<Float32> {
        lock.lock()
        defer { lock.unlock() }
        return samples.suffix(Int(seconds * sampleRate))
    }
}

final class RemoteSender: @unchecked Sendable {
    private let queue = DispatchQueue(label: "remote-sender")
    private var timer: DispatchSourceTimer?
    private var start = Date()
    private var sent = 0
    private var phase = 0.0

    func start(into roomAudio: RoomAudio) {
        start = Date()
        sent = 0
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now(), repeating: .milliseconds(20), leeway: .milliseconds(2))
        timer.setEventHandler { [self] in
            let due = Int(Date().timeIntervalSince(start) * sampleRate) - sent
            guard due > 0 else { return }
            var samples = [Float32](repeating: 0, count: due)
            for i in 0..<due {
                samples[i] = amplitude * Float32(sin(phase))
                phase += 2 * Double.pi * remoteToneHz / sampleRate
            }
            sent += due
            roomAudio.receive(samples.withUnsafeBufferPointer { Data(buffer: $0) })
        }
        self.timer = timer
        timer.resume()
    }

    func stop() {
        timer?.cancel()
        queue.sync {}
        timer = nil
    }
}

let roomDevice = device(uid: "dk.stephenson.openrooms.audio")
let bridgeDevice = device(uid: RoomAudio.bridgeUID)
check(roomDevice != kAudioObjectUnknown && isListed(roomDevice), "OpenRooms Audio is public", "device \(roomDevice)")
check(bridgeDevice != kAudioObjectUnknown && !isListed(bridgeDevice), "Bridge is hidden", "device \(bridgeDevice)")
guard roomDevice != kAudioObjectUnknown, bridgeDevice != kAudioObjectUnknown else { exit(1) }

let meeting = MeetingApp(device: roomDevice)
let playback = Playback()
let sender = RemoteSender()
var roomAudio = RoomAudio()

try roomAudio.start(onPlayback: playback.append)
sender.start(into: roomAudio)
meeting.output.store(MeetingOutput.tone.rawValue, ordering: .relaxed)
meeting.start()
wait(1)
let micStart = meeting.microphone.count.load(ordering: .acquiring)
let playbackStart = playback.count
let clockStart = Date()
wait(8)
let elapsed = Date().timeIntervalSince(clockStart)
let micFrames = meeting.microphone.count.load(ordering: .acquiring) - micStart
let playbackFrames = playback.count - playbackStart

let microphone = meeting.microphone.last(4)
let speaker = playback.last(4)
check(
    abs(toneAmplitude(microphone, hz: remoteToneHz) - 0.5) < 0.01 && rms(microphone) > 0.35 && dropouts(microphone) == 0,
    "receive() reaches the OpenRooms Audio microphone", describe(microphone)
)
check(
    toneAmplitude(microphone, hz: meetingToneHz) < 0.001, "OpenRooms Audio speaker does not leak into its microphone",
    describe(microphone)
)
check(
    abs(toneAmplitude(speaker, hz: meetingToneHz) - 0.5) < 0.01 && rms(speaker) > 0.35 && dropouts(speaker) == 0,
    "OpenRooms Audio speaker reaches onPlayback", describe(speaker)
)
check(
    toneAmplitude(speaker, hz: remoteToneHz) < 0.001, "receive() does not leak into onPlayback", describe(speaker)
)
check(
    abs(Double(micFrames) / elapsed - sampleRate) < sampleRate * 0.005,
    "Microphone clock", String(format: "%.1f frames/s", Double(micFrames) / elapsed)
)
check(
    abs(Double(playbackFrames) / elapsed - sampleRate) < sampleRate * 0.01,
    "onPlayback clock", String(format: "%.1f frames/s", Double(playbackFrames) / elapsed)
)
check(
    meeting.microphone.discontinuities.load(ordering: .relaxed) == 0, "Microphone timeline is continuous",
    "\(meeting.microphone.discontinuities.load(ordering: .relaxed)) sample time jumps"
)

sender.stop()
wait(1)
check(peak(meeting.microphone.last(0.5)) == 0, "Microphone is silent when receive() stops", "peak \(peak(meeting.microphone.last(0.5)))")

sender.start(into: roomAudio)
wait(1)
roomAudio.stop()
wait(0.5)
check(peak(meeting.microphone.last(0.3)) == 0, "Microphone is silent after RoomAudio.stop()", "peak \(peak(meeting.microphone.last(0.3)))")
sender.stop()

roomAudio = RoomAudio()
try roomAudio.start(onPlayback: playback.append)
wait(0.5)
meeting.stop()
let idleStart = playback.count
let idleClock = Date()
wait(5)
let idleFrames = playback.count - idleStart
let idleRate = Double(idleFrames) / Date().timeIntervalSince(idleClock)
check(peak(playback.last(1)) == 0, "onPlayback is silent when nothing plays to OpenRooms Audio", "peak \(peak(playback.last(1)))")
check(
    abs(idleRate - sampleRate) < sampleRate * 0.01, "onPlayback keeps its clock while idle",
    String(format: "%.1f frames/s", idleRate)
)

meeting.output.store(MeetingOutput.silence.rawValue, ordering: .relaxed)
meeting.start()
playback.echo(into: roomAudio)
wait(1)
meeting.output.store(MeetingOutput.burst.rawValue, ordering: .relaxed)
wait(1)
let burst = meeting.burstSampleTime.load(ordering: .relaxed)
let burstInput = meeting.burstInputSampleTime.load(ordering: .relaxed)
let burstIndex = meeting.burstCaptureIndex.load(ordering: .relaxed)
let heard = meeting.microphone.slice(burstIndex..<Int.max).firstIndex { abs($0) > 0.1 }
if burst >= 0, let heard {
    let milliseconds = Double(burstInput + heard - burst) / sampleRate * 1000
    check(milliseconds > 0 && milliseconds < 150, "Round trip through RoomAudio", String(format: "%.1f ms", milliseconds))
} else {
    check(false, "Round trip through RoomAudio", "burst never came back")
}
playback.echo(into: nil)
meeting.stop()
roomAudio.stop()

print(failures == 0 ? "All checks passed" : "\(failures) checks failed")
exit(failures == 0 ? 0 : 1)
