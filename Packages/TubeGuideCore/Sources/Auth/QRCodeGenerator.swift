#if canImport(CoreGraphics)
import CoreGraphics
#endif
#if canImport(CoreImage)
import CoreImage
#endif
import Foundation

/// ISO/IEC 18004 QR error-correction levels supported by `CIQRCodeGenerator`.
public enum QRCorrectionLevel: String, Sendable, CaseIterable, Equatable {
    case low = "L"
    case medium = "M"
    case quartile = "Q"
    case high = "H"
}

/// Cross-platform (macOS + tvOS) crisp monochrome QR code generator with nearest-neighbor
/// integer upscaling and a pure-white quiet zone for living-room camera scanning.
public enum QRCodeGenerator: Sendable {
    /// Maximum UTF-8 byte length supported by QR Version 40-L.
    public static let maxPayloadByteCount: Int = 2953
    /// Additional quiet-zone modules added around `CIQRCodeGenerator`'s built-in 1-module border
    /// to form a full 4-module ISO quiet zone.
    public static let defaultQuietZoneModules: Int = 3

    // MARK: - Pure Payload & Metadata Validation

    /// Trims surrounding whitespace and verifies the string is non-empty and within QR byte limits.
    public static func normalizedPayload(from rawString: String) -> String? {
        let trimmed = rawString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.utf8.count <= maxPayloadByteCount else {
            return nil
        }
        return trimmed
    }

    /// Validates that `url` is a clean HTTPS activation URL suitable for QR code encoding.
    public static func isValidActivationURL(_ url: URL) -> Bool {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              components.scheme?.lowercased() == "https",
              components.user == nil,
              components.password == nil,
              let host = components.host,
              !host.isEmpty
        else {
            return false
        }
        return normalizedPayload(from: url.absoluteString) != nil
    }

    /// Parses and validates an activation URL string for QR code encoding.
    public static func isValidActivationURLString(_ rawString: String) -> Bool {
        guard let normalized = normalizedPayload(from: rawString),
              let url = URL(string: normalized)
        else {
            return false
        }
        return isValidActivationURL(url)
    }

    /// Validates that a requested integer upscaling factor is finite and strictly positive.
    public static func isValidScale(_ scale: Double) -> Bool {
        scale.isFinite && scale > 0
    }

    // MARK: - CoreImage Crisp Monochrome Rendering

    #if canImport(CoreImage)
    private struct ThreadSafeCIContext: @unchecked Sendable {
        let context: CIContext
    }

    // `CIContext` is documented by Apple as thread-safe for concurrent rendering;
    // wrapping avoids Swift 6.1 / macOS 15 SDK missing `Sendable` conformance on `CIContext`.
    private static let sharedCIContextBox = ThreadSafeCIContext(
        context: CIContext(
            options: [
                .workingColorSpace: NSNull(),
                .cacheIntermediates: false
            ]
        )
    )

    private static var sharedCIContext: CIContext {
        sharedCIContextBox.context
    }

    /// Generates a crisp monochrome `CGImage` for `string` using nearest-neighbor upscaling
    /// (`interpolationQuality = .none`) and a white quiet zone with zero blur.
    ///
    /// Returns `nil` for empty/whitespace-only payloads, payloads exceeding QR capacity,
    /// or non-positive / non-finite scale values.
    public static func generateCGImage(
        from string: String,
        scale: CGFloat = 10,
        correctionLevel: QRCorrectionLevel = .medium,
        quietZoneModules: Int = QRCodeGenerator.defaultQuietZoneModules
    ) -> CGImage? {
        guard let payload = normalizedPayload(from: string),
              isValidScale(Double(scale))
        else {
            return nil
        }

        guard let filter = CIFilter(name: "CIQRCodeGenerator") else {
            return nil
        }
        filter.setValue(Data(payload.utf8), forKey: "inputMessage")
        filter.setValue(correctionLevel.rawValue, forKey: "inputCorrectionLevel")

        guard let outputImage = filter.outputImage else {
            return nil
        }
        let extent = outputImage.extent.integral
        guard extent.width > 0, extent.height > 0 else {
            return nil
        }

        let graySpace = CGColorSpaceCreateDeviceGray()
        guard let rawCGImage = sharedCIContext.createCGImage(
            outputImage,
            from: extent,
            format: .L8,
            colorSpace: graySpace
        ) else {
            return nil
        }

        let rawWidth = rawCGImage.width
        let rawHeight = rawCGImage.height
        let clampedScale = min(64.0, max(1.0, Double(scale)))
        let pixelScale = max(1, Int(clampedScale.rounded(.toNearestOrAwayFromZero)))
        let paddingModules = min(64, max(0, quietZoneModules))

        let outputWidth = (rawWidth + (2 * paddingModules)) * pixelScale
        let outputHeight = (rawHeight + (2 * paddingModules)) * pixelScale
        guard outputWidth > 0, outputHeight > 0 else {
            return nil
        }

        guard let context = CGContext(
            data: nil,
            width: outputWidth,
            height: outputHeight,
            bitsPerComponent: 8,
            bytesPerRow: outputWidth,
            space: graySpace,
            bitmapInfo: CGImageAlphaInfo.none.rawValue
        ) else {
            return nil
        }

        context.interpolationQuality = .none
        context.setShouldAntialias(false)
        context.setFillColor(gray: 1.0, alpha: 1.0)
        context.fill(CGRect(x: 0, y: 0, width: outputWidth, height: outputHeight))

        let inset = CGFloat(paddingModules * pixelScale)
        let targetRect = CGRect(
            x: inset,
            y: inset,
            width: CGFloat(rawWidth * pixelScale),
            height: CGFloat(rawHeight * pixelScale)
        )
        context.draw(rawCGImage, in: targetRect)
        return context.makeImage()
    }

    /// Convenience overload generating a crisp monochrome `CGImage` directly from an activation `URL`.
    public static func generateCGImage(
        from url: URL,
        scale: CGFloat = 10,
        correctionLevel: QRCorrectionLevel = .medium,
        quietZoneModules: Int = QRCodeGenerator.defaultQuietZoneModules
    ) -> CGImage? {
        generateCGImage(
            from: url.absoluteString,
            scale: scale,
            correctionLevel: correctionLevel,
            quietZoneModules: quietZoneModules
        )
    }
    #endif
}
