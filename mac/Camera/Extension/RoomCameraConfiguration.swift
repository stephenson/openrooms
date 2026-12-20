import CoreMedia
import CoreVideo
import Foundation

enum RoomCameraConfiguration {
    static let manufacturer = "Phone.inc"
    static let deviceName = "Phone.inc Room Camera"
    static let deviceID = UUID(uuidString: "9C6CB980-0CC3-44D9-9877-F8C1C3E728C1")!
    static let sourceStreamID = UUID(uuidString: "0ECF00D6-22A6-48CD-96E0-A69ACFFD65FB")!
    static let sinkStreamID = UUID(uuidString: "360737AE-F1CD-4435-81B6-1076C3E64738")!
    static let width: Int32 = 1920
    static let height: Int32 = 1080
    static let pixelFormat = kCVPixelFormatType_32BGRA
    static let framesPerSecond: Int32 = 30
    static let frameDuration = CMTime(value: 1, timescale: framesPerSecond)
    static let staleAfterNanoseconds: UInt64 = 1_000_000_000
    static let sinkBufferQueueSize = 4
}
