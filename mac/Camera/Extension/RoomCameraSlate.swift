import CoreGraphics
import CoreText
import CoreVideo
import Foundation

enum RoomCameraSlate {
    static let title = "Room camera idle"
    static let subtitle = "Waiting for the room to connect"

    static func makePixelBuffer() -> CVPixelBuffer {
        let width = Int(RoomCameraConfiguration.width)
        let height = Int(RoomCameraConfiguration.height)
        let attributes: [CFString: Any] = [
            kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary,
            kCVPixelBufferCGBitmapContextCompatibilityKey: true,
        ]
        var pixelBuffer: CVPixelBuffer?
        let status = CVPixelBufferCreate(
            kCFAllocatorDefault,
            width,
            height,
            RoomCameraConfiguration.pixelFormat,
            attributes as CFDictionary,
            &pixelBuffer
        )
        guard status == kCVReturnSuccess, let pixelBuffer else {
            fatalError("Room camera could not create its slate: \(status)")
        }

        CVPixelBufferLockBaseAddress(pixelBuffer, [])
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, []) }

        guard let context = CGContext(
            data: CVPixelBufferGetBaseAddress(pixelBuffer),
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: CVPixelBufferGetBytesPerRow(pixelBuffer),
            space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        ) else {
            fatalError("Room camera could not draw its slate")
        }

        context.setFillColor(CGColor(srgbRed: 0.07, green: 0.08, blue: 0.10, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))

        drawCentered(title, size: 56, weight: 0.4, gray: 0.95, baseline: CGFloat(height) / 2 + 8, in: context, width: width)
        drawCentered(subtitle, size: 28, weight: 0, gray: 0.6, baseline: CGFloat(height) / 2 - 48, in: context, width: width)

        return pixelBuffer
    }

    private static func drawCentered(
        _ text: String,
        size: CGFloat,
        weight: CGFloat,
        gray: CGFloat,
        baseline: CGFloat,
        in context: CGContext,
        width: Int
    ) {
        let descriptor = CTFontDescriptorCreateWithAttributes([
            kCTFontFamilyNameAttribute: "Helvetica Neue",
            kCTFontTraitsAttribute: [kCTFontWeightTrait: weight] as CFDictionary,
        ] as CFDictionary)
        let font = CTFontCreateWithFontDescriptor(descriptor, size, nil)
        let attributed = NSAttributedString(string: text, attributes: [
            NSAttributedString.Key(kCTFontAttributeName as String): font,
            NSAttributedString.Key(kCTForegroundColorAttributeName as String): CGColor(gray: gray, alpha: 1),
        ])
        let line = CTLineCreateWithAttributedString(attributed)
        let lineWidth = CTLineGetTypographicBounds(line, nil, nil, nil)
        context.textPosition = CGPoint(x: (CGFloat(width) - CGFloat(lineWidth)) / 2, y: baseline)
        CTLineDraw(line, context)
    }
}
