import Foundation
import TubeGuideDomain

/// Blocks HTTP 3xx redirects so thumbnail requests never leave allowlisted YouTube image CDN hosts.
private final class ThumbnailNoRedirectDelegate: NSObject, URLSessionTaskDelegate, Sendable {
    static let shared = ThumbnailNoRedirectDelegate()

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }
}

/// Fetches small YouTube JPEG/WebP video thumbnails (`mqdefault`, capped at 256 KB) strictly from
/// allowlisted YouTube image CDN hosts with redirects disabled and streaming byte-limit enforcement
/// for optional multimodal Gemini Decisions evaluation.
public struct YouTubeThumbnailFetcher: VideoThumbnailFetching, Sendable {
    public static let maxThumbnailBytes: Int = 256 * 1024
    public static let allowedHosts: Set<String> = [
        "i.ytimg.com",
        "i1.ytimg.com",
        "i2.ytimg.com",
        "i3.ytimg.com",
        "i4.ytimg.com",
        "img.youtube.com"
    ]

    public static let defaultURLSession: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        config.timeoutIntervalForRequest = 6.0
        config.timeoutIntervalForResource = 10.0
        return URLSession(configuration: config, delegate: ThumbnailNoRedirectDelegate.shared, delegateQueue: nil)
    }()

    private let session: URLSession

    public init(session: URLSession = YouTubeThumbnailFetcher.defaultURLSession) {
        self.session = session
    }

    public func fetchJPEGData(for thumbnailURL: String) async -> Data? {
        guard let fetched = await fetchThumbnail(for: thumbnailURL),
              fetched.mimeType == "image/jpeg" else {
            return nil
        }
        return fetched.data
    }

    public func fetchThumbnail(for thumbnailURL: String) async -> FetchedVideoThumbnail? {
        guard let url = URL(string: thumbnailURL.trimmingCharacters(in: .whitespacesAndNewlines)),
              url.scheme?.lowercased() == "https",
              let host = url.host?.lowercased(),
              Self.allowedHosts.contains(host) else {
            return nil
        }
        var request = URLRequest(url: url, timeoutInterval: 6.0)
        request.httpMethod = "GET"
        request.setValue("image/jpeg,image/webp;q=0.9", forHTTPHeaderField: "Accept")

        // Stream response bytes with a strict cap so oversized bodies are aborted before full buffering.
        do {
            let (asyncBytes, response) = try await session.bytes(for: request)
            guard let http = response as? HTTPURLResponse,
                  (200...299).contains(http.statusCode) else {
                return nil
            }
            if http.expectedContentLength > Int64(Self.maxThumbnailBytes) {
                return nil
            }

            var buffer = Data()
            if http.expectedContentLength > 0 {
                buffer.reserveCapacity(min(Int(http.expectedContentLength), Self.maxThumbnailBytes))
            }
            for try await byte in asyncBytes {
                if buffer.count >= Self.maxThumbnailBytes {
                    return nil
                }
                buffer.append(byte)
            }
            guard !buffer.isEmpty else { return nil }
            guard let mimeType = Self.detectSupportedImageMIME(buffer) else {
                return nil
            }
            return FetchedVideoThumbnail(data: buffer, mimeType: mimeType)
        } catch {
            return nil
        }
    }

    /// Detects true JPEG (`FF D8 FF`) or WebP (`RIFF....WEBP`) magic headers (both natively supported by Gemini Decisions API).
    internal static func detectSupportedImageMIME(_ data: Data) -> String? {
        if data.count >= 3, data[0] == 0xFF, data[1] == 0xD8, data[2] == 0xFF {
            return "image/jpeg"
        }
        if data.count >= 12,
           data[0] == 0x52, data[1] == 0x49, data[2] == 0x46, data[3] == 0x46, // "RIFF"
           data[8] == 0x57, data[9] == 0x45, data[10] == 0x42, data[11] == 0x50 // "WEBP"
        {
            return "image/webp"
        }
        return nil
    }
}
