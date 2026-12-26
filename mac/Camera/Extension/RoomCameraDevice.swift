import CoreMedia
import CoreMediaIO
import CoreVideo
import Foundation
import IOKit.audio
import os

final class RoomCameraDeviceSource: NSObject, CMIOExtensionDeviceSource, @unchecked Sendable {
    private(set) var device: CMIOExtensionDevice!
    private var sourceStreamSource: RoomCameraStreamSource!
    private var sinkStreamSource: RoomCameraStreamSource!

    private let logger = Logger(subsystem: "dk.stephenson.openrooms.camera", category: "device")
    private let queue = DispatchQueue(label: "dk.stephenson.openrooms.camera.frames", qos: .userInteractive)
    private let formatDescription: CMVideoFormatDescription
    private let slate: CVPixelBuffer
    private var timer: DispatchSourceTimer?
    private var isSourceStreaming = false
    private var sinkClient: CMIOExtensionClient?
    private var isConsuming = false
    private var latestFrameHostTime: UInt64?

    override init() {
        formatDescription = Self.makeFormatDescription()
        slate = RoomCameraSlate.makePixelBuffer()
        super.init()

        device = CMIOExtensionDevice(
            localizedName: RoomCameraConfiguration.deviceName,
            deviceID: RoomCameraConfiguration.deviceID,
            legacyDeviceID: RoomCameraConfiguration.deviceID.uuidString,
            source: self
        )

        let format = CMIOExtensionStreamFormat(
            formatDescription: formatDescription,
            maxFrameDuration: RoomCameraConfiguration.frameDuration,
            minFrameDuration: RoomCameraConfiguration.frameDuration,
            validFrameDurations: nil
        )

        sourceStreamSource = RoomCameraStreamSource(
            localizedName: RoomCameraConfiguration.deviceName,
            streamID: RoomCameraConfiguration.sourceStreamID,
            direction: .source,
            format: format,
            device: self
        )
        sinkStreamSource = RoomCameraStreamSource(
            localizedName: "\(RoomCameraConfiguration.deviceName) Input",
            streamID: RoomCameraConfiguration.sinkStreamID,
            direction: .sink,
            format: format,
            device: self
        )

        do {
            try device.addStream(sourceStreamSource.stream)
            try device.addStream(sinkStreamSource.stream)
        } catch {
            fatalError("Room camera could not add its streams: \(error)")
        }
    }

    var availableProperties: Set<CMIOExtensionProperty> {
        [.deviceTransportType, .deviceModel]
    }

    func deviceProperties(forProperties properties: Set<CMIOExtensionProperty>) throws -> CMIOExtensionDeviceProperties {
        let deviceProperties = CMIOExtensionDeviceProperties(dictionary: [:])
        if properties.contains(.deviceTransportType) {
            deviceProperties.transportType = kIOAudioDeviceTransportTypeVirtual
        }
        if properties.contains(.deviceModel) {
            deviceProperties.model = RoomCameraConfiguration.deviceName
        }
        return deviceProperties
    }

    func setDeviceProperties(_ deviceProperties: CMIOExtensionDeviceProperties) throws {}

    func authorizeSink(for client: CMIOExtensionClient) -> Bool {
        queue.sync {
            guard sinkClient == nil || sinkClient?.clientID == client.clientID else {
                logger.error("Rejected a second room host, pid \(client.pid)")
                return false
            }
            sinkClient = client
            return true
        }
    }

    func startSourceStream() {
        queue.async { [self] in
            isSourceStreaming = true
            updateTimer()
        }
    }

    func stopSourceStream() {
        queue.async { [self] in
            isSourceStreaming = false
            updateTimer()
        }
    }

    func startSinkStream() {
        queue.async { [self] in
            logger.info("Room host connected")
            updateTimer()
            consumeNextFrame()
        }
    }

    func stopSinkStream() {
        queue.async { [self] in
            disconnectSink()
        }
    }

    func clientDisconnected(_ client: CMIOExtensionClient) {
        let clientID = client.clientID
        queue.async { [self] in
            if sinkClient?.clientID == clientID {
                disconnectSink()
            }
        }
    }

    private func disconnectSink() {
        guard sinkClient != nil else { return }
        logger.info("Room host disconnected")
        sinkClient = nil
        latestFrameHostTime = nil
        updateTimer()
        sendSlateIfNeeded(now: Self.hostTimeNanoseconds())
    }

    private func updateTimer() {
        let needsTimer = isSourceStreaming || sinkClient != nil
        if needsTimer, timer == nil {
            let timer = DispatchSource.makeTimerSource(flags: .strict, queue: queue)
            let interval = UInt64(1_000_000_000 / Int64(RoomCameraConfiguration.framesPerSecond))
            timer.schedule(deadline: .now(), repeating: .nanoseconds(Int(interval)), leeway: .milliseconds(1))
            timer.setEventHandler { [weak self] in self?.tick() }
            timer.resume()
            self.timer = timer
        } else if !needsTimer, let timer {
            timer.cancel()
            self.timer = nil
        }
    }

    private func tick() {
        if sinkClient != nil, !isConsuming {
            consumeNextFrame()
        }
        sendSlateIfNeeded(now: Self.hostTimeNanoseconds())
    }

    private func consumeNextFrame() {
        guard let client = sinkClient, !isConsuming else { return }
        isConsuming = true
        let clientID = client.clientID
        sinkStreamSource.stream.consumeSampleBuffer(from: client) { [weak self] sampleBuffer, sequenceNumber, _, _, _ in
            guard let self else { return }
            nonisolated(unsafe) let sampleBuffer = sampleBuffer
            queue.async {
                self.isConsuming = false
                guard let sampleBuffer, self.sinkClient?.clientID == clientID else { return }
                self.receive(sampleBuffer, sequenceNumber: sequenceNumber)
                self.consumeNextFrame()
            }
        }
    }

    private func receive(_ sampleBuffer: CMSampleBuffer, sequenceNumber: UInt64) {
        let now = Self.hostTimeNanoseconds()
        sinkStreamSource.stream.notifyScheduledOutputChanged(
            CMIOExtensionScheduledOutput(sequenceNumber: sequenceNumber, hostTimeInNanoseconds: now)
        )
        guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer), Self.matchesFormat(pixelBuffer) else {
            logger.error("Dropped a room frame that is not 1920x1080 BGRA")
            return
        }
        latestFrameHostTime = now
        send(pixelBuffer, now: now)
    }

    private func sendSlateIfNeeded(now: UInt64) {
        if let latestFrameHostTime, now &- latestFrameHostTime < RoomCameraConfiguration.staleAfterNanoseconds {
            return
        }
        send(slate, now: now)
    }

    private func send(_ pixelBuffer: CVPixelBuffer, now: UInt64) {
        guard isSourceStreaming else { return }
        var timing = CMSampleTimingInfo(
            duration: RoomCameraConfiguration.frameDuration,
            presentationTimeStamp: CMTime(value: CMTimeValue(now), timescale: 1_000_000_000),
            decodeTimeStamp: .invalid
        )
        var sampleBuffer: CMSampleBuffer?
        let status = CMSampleBufferCreateReadyWithImageBuffer(
            allocator: kCFAllocatorDefault,
            imageBuffer: pixelBuffer,
            formatDescription: formatDescription,
            sampleTiming: &timing,
            sampleBufferOut: &sampleBuffer
        )
        guard status == noErr, let sampleBuffer else {
            logger.error("Could not wrap a room frame: \(status)")
            return
        }
        sourceStreamSource.stream.send(sampleBuffer, discontinuity: [], hostTimeInNanoseconds: now)
    }

    private static func matchesFormat(_ pixelBuffer: CVPixelBuffer) -> Bool {
        CVPixelBufferGetWidth(pixelBuffer) == Int(RoomCameraConfiguration.width)
            && CVPixelBufferGetHeight(pixelBuffer) == Int(RoomCameraConfiguration.height)
            && CVPixelBufferGetPixelFormatType(pixelBuffer) == RoomCameraConfiguration.pixelFormat
    }

    private static func makeFormatDescription() -> CMVideoFormatDescription {
        var formatDescription: CMVideoFormatDescription?
        let status = CMVideoFormatDescriptionCreate(
            allocator: kCFAllocatorDefault,
            codecType: RoomCameraConfiguration.pixelFormat,
            width: RoomCameraConfiguration.width,
            height: RoomCameraConfiguration.height,
            extensions: nil,
            formatDescriptionOut: &formatDescription
        )
        guard status == noErr, let formatDescription else {
            fatalError("Room camera could not create its format description: \(status)")
        }
        return formatDescription
    }

    private static func hostTimeNanoseconds() -> UInt64 {
        let now = CMClockGetTime(CMClockGetHostTimeClock())
        return UInt64(CMTimeConvertScale(now, timescale: 1_000_000_000, method: .default).value)
    }
}

final class RoomCameraStreamSource: NSObject, CMIOExtensionStreamSource, @unchecked Sendable {
    private(set) var stream: CMIOExtensionStream!
    let formats: [CMIOExtensionStreamFormat]
    private unowned let device: RoomCameraDeviceSource
    private let direction: CMIOExtensionStream.Direction

    init(
        localizedName: String,
        streamID: UUID,
        direction: CMIOExtensionStream.Direction,
        format: CMIOExtensionStreamFormat,
        device: RoomCameraDeviceSource
    ) {
        formats = [format]
        self.device = device
        self.direction = direction
        super.init()
        stream = CMIOExtensionStream(
            localizedName: localizedName,
            streamID: streamID,
            direction: direction,
            clockType: .hostTime,
            source: self
        )
    }

    var activeFormatIndex: Int = 0

    var availableProperties: Set<CMIOExtensionProperty> {
        switch direction {
        case .sink:
            [.streamActiveFormatIndex, .streamFrameDuration, .streamSinkBufferQueueSize, .streamSinkBuffersRequiredForStartup]
        default:
            [.streamActiveFormatIndex, .streamFrameDuration]
        }
    }

    func streamProperties(forProperties properties: Set<CMIOExtensionProperty>) throws -> CMIOExtensionStreamProperties {
        let streamProperties = CMIOExtensionStreamProperties(dictionary: [:])
        if properties.contains(.streamActiveFormatIndex) {
            streamProperties.activeFormatIndex = activeFormatIndex
        }
        if properties.contains(.streamFrameDuration) {
            streamProperties.frameDuration = RoomCameraConfiguration.frameDuration
        }
        if properties.contains(.streamSinkBufferQueueSize) {
            streamProperties.sinkBufferQueueSize = RoomCameraConfiguration.sinkBufferQueueSize
        }
        if properties.contains(.streamSinkBuffersRequiredForStartup) {
            streamProperties.sinkBuffersRequiredForStartup = 1
        }
        return streamProperties
    }

    func setStreamProperties(_ streamProperties: CMIOExtensionStreamProperties) throws {
        if let index = streamProperties.activeFormatIndex, formats.indices.contains(index) {
            activeFormatIndex = index
        }
    }

    func authorizedToStartStream(for client: CMIOExtensionClient) -> Bool {
        direction == .sink ? device.authorizeSink(for: client) : true
    }

    func startStream() throws {
        direction == .sink ? device.startSinkStream() : device.startSourceStream()
    }

    func stopStream() throws {
        direction == .sink ? device.stopSinkStream() : device.stopSourceStream()
    }
}
