import CoreVideo
import Foundation

enum RoomPeerError: LocalizedError {
    case media(String)
    case offerTimedOut

    var errorDescription: String? {
        switch self {
        case .media(let message): message
        case .offerTimedOut: "Could not prepare the connection in time"
        }
    }
}

final class RoomPeer: @unchecked Sendable {
    enum Event {
        case connected
        case disconnected
        case failed(String)
    }

    private final class Callbacks: @unchecked Sendable {
        let lock = NSLock()
        var pendingOffer: ((Result<String, Error>) -> Void)?
        var onEvent: (Event) -> Void = { _ in }
        var onVideo: (CVPixelBuffer) -> Void = { _ in }
        var onAudio: (Data) -> Void = { _ in }
        var pixelBufferPool: CVPixelBufferPool?

        func resolveOffer(_ result: Result<String, Error>) {
            lock.lock()
            let pending = pendingOffer
            pendingOffer = nil
            lock.unlock()
            pending?(result)
        }

        func fail(_ message: String) {
            lock.lock()
            let hadPendingOffer = pendingOffer != nil
            lock.unlock()
            if hadPendingOffer {
                resolveOffer(.failure(RoomPeerError.media(message)))
            } else {
                onEvent(.failed(message))
            }
        }

        func receiveVideo(_ bgra: UnsafePointer<UInt8>, stride: Int, width: Int, height: Int) {
            if pixelBufferPool == nil {
                let attributes: [CFString: Any] = [
                    kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA,
                    kCVPixelBufferWidthKey: width,
                    kCVPixelBufferHeightKey: height,
                    kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary,
                ]
                CVPixelBufferPoolCreate(nil, nil, attributes as CFDictionary, &pixelBufferPool)
            }
            guard let pixelBufferPool else { return }
            var created: CVPixelBuffer?
            guard CVPixelBufferPoolCreatePixelBuffer(nil, pixelBufferPool, &created) == kCVReturnSuccess,
                  let pixelBuffer = created,
                  CVPixelBufferGetWidth(pixelBuffer) == width, CVPixelBufferGetHeight(pixelBuffer) == height
            else { return }
            CVPixelBufferLockBaseAddress(pixelBuffer, [])
            if let destination = CVPixelBufferGetBaseAddress(pixelBuffer) {
                let destinationStride = CVPixelBufferGetBytesPerRow(pixelBuffer)
                for row in 0..<height {
                    memcpy(destination + row * destinationStride, bgra + row * stride, width * 4)
                }
            }
            CVPixelBufferUnlockBaseAddress(pixelBuffer, [])
            onVideo(pixelBuffer)
        }
    }

    let width: Int
    let height: Int
    private let lock = NSLock()
    private var rtc: OpaquePointer?
    private let callbacks = Callbacks()
    private let retainedCallbacks: Unmanaged<Callbacks>

    static func initialize() throws {
        guard let plugins = Bundle.main.builtInPlugInsURL?.path else {
            throw RoomPeerError.media("The app is missing its media plug-ins. Reinstall OpenRooms.")
        }
        setenv("GST_PLUGIN_SYSTEM_PATH_1_0", plugins, 1)
        setenv("GST_PLUGIN_PATH_1_0", "", 1)
        setenv("GST_REGISTRY_FORK", "no", 1)
        setenv("GST_REGISTRY_1_0", URL.cachesDirectory.appending(path: "dk.stephenson.openrooms-gst.bin").path, 1)
        var error = [CChar](repeating: 0, count: 512)
        guard room_rtc_initialize(&error, error.count) else {
            throw RoomPeerError.media(String(cString: error))
        }
    }

    init(
        mode: RoomRTCMode,
        width: Int,
        height: Int,
        hevc: Bool,
        onEvent: @escaping (Event) -> Void,
        onVideo: @escaping (CVPixelBuffer) -> Void = { _ in },
        onAudio: @escaping (Data) -> Void = { _ in }
    ) throws {
        self.width = width
        self.height = height
        callbacks.onEvent = onEvent
        callbacks.onVideo = onVideo
        callbacks.onAudio = onAudio
        retainedCallbacks = Unmanaged.passRetained(callbacks)

        var table = RoomRTCCallbacks()
        table.context = retainedCallbacks.toOpaque()
        table.on_offer = { context, sdp in
            guard let context, let sdp else { return }
            Unmanaged<Callbacks>.fromOpaque(context).takeUnretainedValue().resolveOffer(.success(String(cString: sdp)))
        }
        table.on_state = { context, state in
            guard let context else { return }
            let callbacks = Unmanaged<Callbacks>.fromOpaque(context).takeUnretainedValue()
            switch state {
            case RoomRTCStateConnected: callbacks.onEvent(.connected)
            case RoomRTCStateDisconnected: callbacks.onEvent(.disconnected)
            case RoomRTCStateFailed: callbacks.onEvent(.failed("The connection to the room failed"))
            default: break
            }
        }
        table.on_error = { context, message in
            guard let context else { return }
            Unmanaged<Callbacks>.fromOpaque(context).takeUnretainedValue()
                .fail(message.map { String(cString: $0) } ?? "Media error")
        }
        table.on_video = { context, bgra, stride, width, height in
            guard let context, let bgra else { return }
            Unmanaged<Callbacks>.fromOpaque(context).takeUnretainedValue()
                .receiveVideo(bgra, stride: stride, width: Int(width), height: Int(height))
        }
        table.on_audio = { context, samples, count in
            guard let context, let samples else { return }
            Unmanaged<Callbacks>.fromOpaque(context).takeUnretainedValue()
                .onAudio(Data(bytes: samples, count: count * MemoryLayout<Float>.size))
        }

        var error = [CChar](repeating: 0, count: 512)
        guard let rtc = room_rtc_new(mode, Int32(width), Int32(height), hevc, table, &error, error.count) else {
            retainedCallbacks.release()
            throw RoomPeerError.media(String(cString: error))
        }
        self.rtc = rtc
    }

    deinit {
        close()
    }

    func makeOffer(timeout: TimeInterval = 10) async throws -> String {
        try await withCheckedThrowingContinuation { continuation in
            callbacks.lock.lock()
            callbacks.pendingOffer = { continuation.resume(with: $0) }
            callbacks.lock.unlock()
            DispatchQueue.global().asyncAfter(deadline: .now() + timeout) { [callbacks] in
                callbacks.resolveOffer(.failure(RoomPeerError.offerTimedOut))
            }
            lock.lock()
            if let rtc { room_rtc_create_offer(rtc) }
            lock.unlock()
        }
    }

    func setAnswer(_ sdp: String) throws {
        lock.lock()
        defer { lock.unlock() }
        guard let rtc else { return }
        var error = [CChar](repeating: 0, count: 512)
        guard room_rtc_set_answer(rtc, sdp, &error, error.count) else {
            throw RoomPeerError.media(String(cString: error))
        }
    }

    func setVideoLevel(_ level: Int32) {
        lock.withLock {
            if let rtc { room_rtc_video_level(rtc, level) }
        }
    }

    func send(_ pixelBuffer: CVPixelBuffer) {
        guard CVPixelBufferGetPixelFormatType(pixelBuffer) == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
              CVPixelBufferGetWidth(pixelBuffer) == width, CVPixelBufferGetHeight(pixelBuffer) == height
        else { return }
        CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }
        guard let y = CVPixelBufferGetBaseAddressOfPlane(pixelBuffer, 0),
              let uv = CVPixelBufferGetBaseAddressOfPlane(pixelBuffer, 1)
        else { return }
        lock.lock()
        defer { lock.unlock() }
        guard let rtc else { return }
        room_rtc_push_nv12(
            rtc,
            y.assumingMemoryBound(to: UInt8.self), CVPixelBufferGetBytesPerRowOfPlane(pixelBuffer, 0),
            uv.assumingMemoryBound(to: UInt8.self), CVPixelBufferGetBytesPerRowOfPlane(pixelBuffer, 1)
        )
    }

    func send(audio pcm: Data) {
        lock.lock()
        defer { lock.unlock() }
        guard let rtc else { return }
        pcm.withUnsafeBytes { bytes in
            guard let samples = bytes.bindMemory(to: Float.self).baseAddress else { return }
            room_rtc_push_audio(rtc, samples, pcm.count / MemoryLayout<Float>.size)
        }
    }

    func close() {
        lock.lock()
        let closing = rtc
        rtc = nil
        lock.unlock()
        guard let closing else { return }
        room_rtc_free(closing)
        callbacks.resolveOffer(.failure(CancellationError()))
        retainedCallbacks.release()
    }
}
