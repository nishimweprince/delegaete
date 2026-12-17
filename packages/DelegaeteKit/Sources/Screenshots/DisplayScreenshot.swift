import CoreGraphics
import Foundation
import ImageIO
@preconcurrency import ScreenCaptureKit
import UniformTypeIdentifiers
import Vision

public struct ReviewedScreenshot: Sendable {
    public let upload: Data
    public let preview: Data
    public let ocr: String
    public let reducedForSize: Bool
}

public enum ScreenshotError: Error {
    case displayUnavailable
    case imageEncodingFailed
    case attachmentTooLarge
    case busy
}

public actor DisplayScreenshot {
    private var capturing = false

    public init() {}

    public func capture(displayID: CGDirectDisplayID) async throws -> ReviewedScreenshot {
        guard !capturing else { throw ScreenshotError.busy }
        capturing = true
        defer { capturing = false }
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
        guard let display = content.displays.first(where: { $0.displayID == displayID }) else {
            throw ScreenshotError.displayUnavailable
        }
        let filter = SCContentFilter(display: display, excludingWindows: [])
        let config = SCStreamConfiguration()
        let width = Double(filter.contentRect.width) * Double(filter.pointPixelScale)
        let height = Double(filter.contentRect.height) * Double(filter.pointPixelScale)
        let scale = min(1, 2048 / max(width, height))
        config.width = max(1, Int(width * scale))
        config.height = max(1, Int(height * scale))
        config.showsCursor = false
        config.colorSpaceName = CGColorSpace.sRGB
        let image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
        try Task.checkCancellation()
        return try Self.process(image)
    }

    private static func process(_ image: CGImage) throws -> ReviewedScreenshot {
        let request = VNRecognizeTextRequest()
        request.recognitionLanguages = ["en-US"]
        request.recognitionLevel = .accurate
        try VNImageRequestHandler(cgImage: image, orientation: .up).perform([request])
        let ocr = request.results?.compactMap { $0.topCandidates(1).first?.string }.joined(separator: "\n") ?? ""
        let preview = try encode(resized(image, longestEdge: 480), quality: 0.8)
        for quality in [0.9, 0.75, 0.6, 0.45] {
            let upload = try encode(image, quality: quality)
            if upload.count <= 2 * 1024 * 1024 {
                return ReviewedScreenshot(upload: upload, preview: preview, ocr: ocr,
                                          reducedForSize: quality < 0.9)
            }
        }
        throw ScreenshotError.attachmentTooLarge
    }

    private static func resized(_ image: CGImage, longestEdge: Int) throws -> CGImage {
        let ratio = min(1, Double(longestEdge) / Double(max(image.width, image.height)))
        let width = max(1, Int(Double(image.width) * ratio))
        let height = max(1, Int(Double(image.height) * ratio))
        guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
              let canvas = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                     bytesPerRow: 0, space: colorSpace,
                                     bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else {
            throw ScreenshotError.imageEncodingFailed
        }
        canvas.interpolationQuality = .high
        canvas.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        guard let result = canvas.makeImage() else { throw ScreenshotError.imageEncodingFailed }
        return result
    }

    private static func encode(_ image: CGImage, quality: Double) throws -> Data {
        let data = NSMutableData()
        guard let writer = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil)
        else { throw ScreenshotError.imageEncodingFailed }
        CGImageDestinationAddImage(writer, image, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
        guard CGImageDestinationFinalize(writer) else { throw ScreenshotError.imageEncodingFailed }
        return data as Data
    }
}
