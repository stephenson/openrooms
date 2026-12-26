import CoreMedia
import CoreMediaIO
import CoreVideo
import Foundation
import SystemExtensions
import os

final class RoomCamera {
    enum Failure: Error {
        case deviceNotFound
        case sinkStreamNotFound
        case bufferQueueUnavailable(OSStatus)
        case startFailed(OSStatus)
    }

    static let extensionBundleIdentifier = "dk.stephenson.openrooms.camera"
    static let deviceUID = "9C6CB980-0CC3-44D9-9877-F8C1C3E728C1"
    static let width = 1920
    static let height = 1080
    static let pixelFormat = kCVPixelFormatType_32BGRA

    private static let logger = Logger(subsystem: "dk.stephenson.openrooms", category: "RoomCamera")
    private static let sinkDirection: UInt32 = 1

    private let activationDelegate = ActivationDelegate()
    private let lock = NSLock()
    private var deviceID = CMIOObjectID(kCMIOObjectUnknown)
    private var streamID = CMIOStreamID(kCMIOObjectUnknown)
    private var queue: CMSimpleQueue?
    private var formatDescription: CMVideoFormatDescription?
    private var surfacePool: CVPixelBufferPool?

    init() {}

    deinit {
        stop()
    }

    func activate() {
        let request = OSSystemExtensionRequest.activationRequest(
            forExtensionWithIdentifier: Self.extensionBundleIdentifier,
            queue: .main
        )
        request.delegate = activationDelegate
        OSSystemExtensionManager.shared.submitRequest(request)
    }

    func start() throws {
        lock.lock()
        defer { lock.unlock() }
        guard queue == nil else { return }

        guard let device = Self.objectIDs(CMIOObjectID(kCMIOObjectSystemObject), CMIOObjectPropertySelector(kCMIOHardwarePropertyDevices))
            .first(where: { Self.string($0, CMIOObjectPropertySelector(kCMIODevicePropertyDeviceUID)) == Self.deviceUID })
        else {
            throw Failure.deviceNotFound
        }
        guard let stream = Self.objectIDs(device, CMIOObjectPropertySelector(kCMIODevicePropertyStreams))
            .first(where: { Self.uint32($0, CMIOObjectPropertySelector(kCMIOStreamPropertyDirection)) == Self.sinkDirection })
        else {
            throw Failure.sinkStreamNotFound
        }

        var queueReference: Unmanaged<CMSimpleQueue>?
        let queueStatus = CMIOStreamCopyBufferQueue(stream, { _, _, _ in }, nil, &queueReference)
        guard queueStatus == noErr, let sinkQueue = queueReference?.takeRetainedValue() else {
            throw Failure.bufferQueueUnavailable(queueStatus)
        }

        let startStatus = CMIODeviceStartStream(device, stream)
        guard startStatus == noErr else {
            CMIOStreamCopyBufferQueue(stream, nil, nil, &queueReference)
            queueReference?.release()
            throw Failure.startFailed(startStatus)
        }

        deviceID = device
        streamID = stream
        queue = sinkQueue
        Self.logger.info("Room camera started")
    }

    func send(_ pixelBuffer: CVPixelBuffer) {
        lock.lock()
        defer { lock.unlock() }
        guard let queue else { return }
        guard CVPixelBufferGetWidth(pixelBuffer) == Self.width,
              CVPixelBufferGetHeight(pixelBuffer) == Self.height,
              CVPixelBufferGetPixelFormatType(pixelBuffer) == Self.pixelFormat
        else {
            Self.logger.error("Dropped a frame that is not 1920x1080 BGRA")
            return
        }
        guard CMSimpleQueueGetCount(queue) < CMSimpleQueueGetCapacity(queue) else { return }
        guard let surfaceBuffer = surfaceBacked(pixelBuffer),
              let sampleBuffer = sampleBuffer(for: surfaceBuffer)
        else { return }

        let element = Unmanaged.passRetained(sampleBuffer).toOpaque()
        if CMSimpleQueueEnqueue(queue, element: element) != noErr {
            Unmanaged<CMSampleBuffer>.fromOpaque(element).release()
        }
    }

    func stop() {
        lock.lock()
        defer { lock.unlock() }
        guard queue != nil else { return }
        CMIODeviceStopStream(deviceID, streamID)
        var queueReference: Unmanaged<CMSimpleQueue>?
        CMIOStreamCopyBufferQueue(streamID, nil, nil, &queueReference)
        queueReference?.release()
        queue = nil
        deviceID = CMIOObjectID(kCMIOObjectUnknown)
        streamID = CMIOStreamID(kCMIOObjectUnknown)
        Self.logger.info("Room camera stopped")
    }

    private func sampleBuffer(for pixelBuffer: CVPixelBuffer) -> CMSampleBuffer? {
        if formatDescription == nil {
            CMVideoFormatDescriptionCreateForImageBuffer(
                allocator: kCFAllocatorDefault,
                imageBuffer: pixelBuffer,
                formatDescriptionOut: &formatDescription
            )
        }
        guard let formatDescription else { return nil }
        var timing = CMSampleTimingInfo(
            duration: CMTime(value: 1, timescale: 30),
            presentationTimeStamp: CMClockGetTime(CMClockGetHostTimeClock()),
            decodeTimeStamp: .invalid
        )
        var sampleBuffer: CMSampleBuffer?
        CMSampleBufferCreateReadyWithImageBuffer(
            allocator: kCFAllocatorDefault,
            imageBuffer: pixelBuffer,
            formatDescription: formatDescription,
            sampleTiming: &timing,
            sampleBufferOut: &sampleBuffer
        )
        return sampleBuffer
    }

    private func surfaceBacked(_ pixelBuffer: CVPixelBuffer) -> CVPixelBuffer? {
        if CVPixelBufferGetIOSurface(pixelBuffer) != nil {
            return pixelBuffer
        }
        if surfacePool == nil {
            let attributes: [CFString: Any] = [
                kCVPixelBufferWidthKey: Self.width,
                kCVPixelBufferHeightKey: Self.height,
                kCVPixelBufferPixelFormatTypeKey: Self.pixelFormat,
                kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary,
            ]
            CVPixelBufferPoolCreate(kCFAllocatorDefault, nil, attributes as CFDictionary, &surfacePool)
        }
        guard let surfacePool else { return nil }
        var copy: CVPixelBuffer?
        guard CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, surfacePool, &copy) == kCVReturnSuccess,
              let copy
        else { return nil }

        CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly)
        CVPixelBufferLockBaseAddress(copy, [])
        defer {
            CVPixelBufferUnlockBaseAddress(copy, [])
            CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly)
        }
        guard let source = CVPixelBufferGetBaseAddress(pixelBuffer),
              let destination = CVPixelBufferGetBaseAddress(copy)
        else { return nil }
        let sourceStride = CVPixelBufferGetBytesPerRow(pixelBuffer)
        let destinationStride = CVPixelBufferGetBytesPerRow(copy)
        let rowLength = min(Self.width * 4, sourceStride, destinationStride)
        for row in 0..<Self.height {
            memcpy(destination + row * destinationStride, source + row * sourceStride, rowLength)
        }
        return copy
    }

    private static func address(_ selector: CMIOObjectPropertySelector) -> CMIOObjectPropertyAddress {
        CMIOObjectPropertyAddress(
            mSelector: selector,
            mScope: CMIOObjectPropertyScope(kCMIOObjectPropertyScopeGlobal),
            mElement: CMIOObjectPropertyElement(kCMIOObjectPropertyElementMain)
        )
    }

    private static func objectIDs(_ object: CMIOObjectID, _ selector: CMIOObjectPropertySelector) -> [CMIOObjectID] {
        var address = address(selector)
        var size: UInt32 = 0
        guard CMIOObjectGetPropertyDataSize(object, &address, 0, nil, &size) == noErr, size > 0 else { return [] }
        var ids = [CMIOObjectID](repeating: 0, count: Int(size) / MemoryLayout<CMIOObjectID>.size)
        var used: UInt32 = 0
        guard CMIOObjectGetPropertyData(object, &address, 0, nil, size, &used, &ids) == noErr else { return [] }
        return Array(ids.prefix(Int(used) / MemoryLayout<CMIOObjectID>.size))
    }

    private static func uint32(_ object: CMIOObjectID, _ selector: CMIOObjectPropertySelector) -> UInt32? {
        var address = address(selector)
        var value: UInt32 = 0
        var used: UInt32 = 0
        let status = CMIOObjectGetPropertyData(object, &address, 0, nil, UInt32(MemoryLayout<UInt32>.size), &used, &value)
        return status == noErr ? value : nil
    }

    private static func string(_ object: CMIOObjectID, _ selector: CMIOObjectPropertySelector) -> String? {
        var address = address(selector)
        var value: Unmanaged<CFString>?
        var used: UInt32 = 0
        let status = CMIOObjectGetPropertyData(
            object, &address, 0, nil, UInt32(MemoryLayout<Unmanaged<CFString>?>.size), &used, &value
        )
        guard status == noErr, let value else { return nil }
        return value.takeRetainedValue() as String
    }
}

private final class ActivationDelegate: NSObject, OSSystemExtensionRequestDelegate {
    private let logger = Logger(subsystem: "dk.stephenson.openrooms", category: "RoomCamera")

    func request(
        _ request: OSSystemExtensionRequest,
        actionForReplacingExtension existing: OSSystemExtensionProperties,
        withExtension ext: OSSystemExtensionProperties
    ) -> OSSystemExtensionRequest.ReplacementAction {
        logger.info("Replacing room camera \(existing.bundleShortVersion) (\(existing.bundleVersion)) with \(ext.bundleShortVersion) (\(ext.bundleVersion))")
        return .replace
    }

    func requestNeedsUserApproval(_ request: OSSystemExtensionRequest) {
        logger.notice("Room camera needs approval in System Settings > General > Login Items & Extensions > Camera Extensions")
    }

    func request(_ request: OSSystemExtensionRequest, didFinishWithResult result: OSSystemExtensionRequest.Result) {
        logger.info("Room camera activation finished: \(result.rawValue)")
    }

    func request(_ request: OSSystemExtensionRequest, didFailWithError error: Error) {
        Diagnostics.report("Activate camera extension", error)
        logger.error("Room camera activation failed: \(error.localizedDescription)")
    }
}
