import Foundation
import TubeGuideDomain

/// Fetches small YouTube JPEG video thumbnails (`mqdefault`, capped at 256 KB) strictly from
/// allowlisted YouTube image CDN hosts for optional multimodal Gemini Decisions evaluation.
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
        return URLSession(configuration: config)
    }()

    private let session: URLSession

    public init(session: URLSession = YouTubeThumbnailFetcher.defaultURLSession) {
        self.session = session
    }

    public func fetchJPEGData(for thumbnailURL: String) async -> Data? {
        guard let url = URL(string: thumbnailURL.trimmingCharacters(in: .whitespacesAndNewlines)),
              url.scheme?.lowercased() == "https",
              let host = url.host?.lowercased(),
              Self.allowedHosts.contains(host) else {
            return nil
        }
        var request = URLRequest(url: url, timeoutInterval: 6.0)
        request.httpMethod = "GET"
        request.setValue("image/jpeg,image/webp;q=0.5", forHTTPHeaderField: "Accept")
        guard let (data, response) = try? await session.data(for: request),
              let http = response as? HTTPURLResponse,
              (200...299).contains(http.statusCode),
              !data.isEmpty,
              data.count <= Self.maxThumbnailBytes else {
            return nil
        }
        // Verify JPEG magic header (`FF D8 FF`) so we only label true JPEG bytes as `image/jpeg`.
        guard data.count >= 3, data[0] == 0xFF, data[1] == 0xD8, data[2] == 0xFF else {
            return nil
        }
        return data
    }
}
