import Foundation
import CoreVideo
import CoreGraphics
import VideoToolbox
import ImageIO
import UniformTypeIdentifiers

public enum HEICEncoderError: Error, LocalizedError {
    case destinationCreationFailed
    case finalizeFailed

    public var errorDescription: String? {
        switch self {
        case .destinationCreationFailed: return "无法创建 HEIC 图像输出目标"
        case .finalizeFailed: return "HEIC 硬件编码写入失败"
        }
    }
}

/// 利用 Apple VideoToolbox + ImageIO 硬件编码管线将关键帧压缩为高压缩比 HEIC 文件
public final class HEICImageEncoder: @unchecked Sendable {
    private let storageRoot: URL
    private let quality: Float

    public init(storageRoot: URL, quality: Float = 0.55) throws {
        self.storageRoot = storageRoot
        self.quality = quality
        try FileManager.default.createDirectory(at: storageRoot, withIntermediateDirectories: true)
    }

    /// 将 CVPixelBuffer 通过 VideoToolbox 直接转为 CGImage 并编码落盘为 HEIC 文件
    public func saveKeyframe(pixelBuffer: CVPixelBuffer, recordID: String, date: Date = Date()) throws -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd"
        let dayFolder = storageRoot.appendingPathComponent(formatter.string(from: date), isDirectory: true)
        try FileManager.default.createDirectory(at: dayFolder, withIntermediateDirectories: true)

        guard let cgImage = Self.makeCGImage(from: pixelBuffer) else {
            throw HEICEncoderError.destinationCreationFailed
        }

        let options: [CFString: Any] = [
            kCGImageDestinationLossyCompressionQuality: quality,
            kCGImageDestinationOptimizeColorForSharing: true
        ]

        // 优先使用硬件 HEIC 编码；在受限无头沙箱中平滑回退为 JPEG
        let heicURL = dayFolder.appendingPathComponent("\(recordID).heic")
        if let destination = CGImageDestinationCreateWithURL(
            heicURL as CFURL,
            UTType.heic.identifier as CFString,
            1,
            nil
        ) {
            CGImageDestinationAddImage(destination, cgImage, options as CFDictionary)
            if CGImageDestinationFinalize(destination) {
                return heicURL.path
            }
        }

        let jpegURL = dayFolder.appendingPathComponent("\(recordID).jpg")
        guard let fallbackDest = CGImageDestinationCreateWithURL(
            jpegURL as CFURL,
            UTType.jpeg.identifier as CFString,
            1,
            nil
        ) else {
            throw HEICEncoderError.destinationCreationFailed
        }
        CGImageDestinationAddImage(fallbackDest, cgImage, options as CFDictionary)
        guard CGImageDestinationFinalize(fallbackDest) else {
            throw HEICEncoderError.finalizeFailed
        }
        return jpegURL.path
    }

    private static func makeCGImage(from pixelBuffer: CVPixelBuffer) -> CGImage? {
        var vtImage: CGImage?
        if VTCreateCGImageFromCVPixelBuffer(pixelBuffer, options: nil, imageOut: &vtImage) == noErr,
           let vtImage {
            return vtImage
        }

        CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(pixelBuffer) else { return nil }
        let width = CVPixelBufferGetWidth(pixelBuffer)
        let height = CVPixelBufferGetHeight(pixelBuffer)
        let bpr = CVPixelBufferGetBytesPerRow(pixelBuffer)
        guard let ctx = CGContext(
            data: base,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: bpr,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        ) else {
            return nil
        }
        return ctx.makeImage()
    }
}
