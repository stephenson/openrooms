import CoreMedia
import CoreVideo
import Foundation
import ScreenCaptureKit

final class ScreenCapture: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    let width: Int
    let height: Int
    private var stream: SCStream!
    private let queue = DispatchQueue(label: "dk.stephenson.openrooms.capture")
    private let lock = NSLock()
    private var onFrame: ((CVPixelBuffer) -> Void)?
    private var onStop: ((Error?) -> Void)?
    private var lastFrame: CVPixelBuffer?
    private var lastFrameTime = DispatchTime.now()
    private var repeatTimer: DispatchSourceTimer?

    init(filter: SCContentFilter, share4K: Bool) {
        let pixels = CGSize(
            width: filter.contentRect.width * CGFloat(filter.pointPixelScale),
            height: filter.contentRect.height * CGFloat(filter.pointPixelScale)
        )
        let maximum = share4K
            ? CGSize(width: 3840, height: 2160) : CGSize(width: 1920, height: 1080)
        let scale = min(1, maximum.width / pixels.width, maximum.height / pixels.height)
        width = max(2, Int(pixels.width * scale) & ~1)
        height = max(2, Int(pixels.height * scale) & ~1)

        let configuration = SCStreamConfiguration()
        configuration.width = width
        configuration.height = height
        configuration.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        configuration.colorMatrix = CGDisplayStream.yCbCrMatrix_ITU_R_709_2
        configuration.minimumFrameInterval = CMTime(value: 1, timescale: 30)
        configuration.queueDepth = 5
        configuration.showsCursor = true
        configuration.scalesToFit = true
        configuration.preservesAspectRatio = true
        super.init()
        stream = SCStream(filter: filter, configuration: configuration, delegate: self)
    }

    func start(onFrame: @escaping (CVPixelBuffer) -> Void, onStop: @escaping (Error?) -> Void) async throws {
        lock.withLock {
            self.onFrame = onFrame
            self.onStop = onStop
        }
        try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
        try await stream.startCapture()
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + .milliseconds(500), repeating: .milliseconds(500))
        timer.setEventHandler { [weak self] in self?.repeatIdleFrame() }
        timer.resume()
        repeatTimer = timer
    }

    func stop() async {
        lock.withLock {
            onFrame = nil
            onStop = nil
        }
        repeatTimer?.cancel()
        repeatTimer = nil
        try? await stream.stopCapture()
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen,
              let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false)
                as? [[SCStreamFrameInfo: Any]],
              let rawStatus = attachments.first?[.status] as? Int,
              SCFrameStatus(rawValue: rawStatus) == .complete,
              let pixelBuffer = sampleBuffer.imageBuffer
        else { return }
        lastFrame = pixelBuffer
        lastFrameTime = .now()
        deliver(pixelBuffer)
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        lock.withLock { onStop }?(error)
    }

    private func repeatIdleFrame() {
        guard let lastFrame, DispatchTime.now().uptimeNanoseconds - lastFrameTime.uptimeNanoseconds > 400_000_000
        else { return }
        deliver(lastFrame)
    }

    private func deliver(_ pixelBuffer: CVPixelBuffer) {
        lock.withLock { onFrame }?(pixelBuffer)
    }
}
