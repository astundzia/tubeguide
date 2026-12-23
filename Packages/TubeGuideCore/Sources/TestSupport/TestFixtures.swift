import Foundation
import TubeGuideDomain

public final class FixedClock: ClockProviding, @unchecked Sendable {
    private let lock = NSLock()
    private var _nowUnix: Int

    public init(nowUnix: Int = 1_765_900_000) {
        self._nowUnix = nowUnix
    }

    public var nowUnix: Int {
        lock.lock()
        defer { lock.unlock() }
        return _nowUnix
    }

    public var nowDate: Date {
        Date(timeIntervalSince1970: TimeInterval(nowUnix))
    }

    public func advance(by seconds: Int) {
        lock.lock()
        _nowUnix += seconds
        lock.unlock()
    }

    public func set(nowUnix: Int) {
        lock.lock()
        _nowUnix = nowUnix
        lock.unlock()
    }
}

public final class InMemoryCredentialStore: CredentialStoring, @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [String: Data] = [:]

    public init() {}

    public func saveData(_ data: Data, forKey key: String) throws {
        lock.lock()
        storage[key] = data
        lock.unlock()
    }

    public func loadData(forKey key: String) throws -> Data? {
        lock.lock()
        defer { lock.unlock() }
        return storage[key]
    }

    public func deleteData(forKey key: String) throws {
        lock.lock()
        storage.removeValue(forKey: key)
        lock.unlock()
    }
}

public enum TestFixtures {
    public static func channel(
        id: String = "UC_TEST_01",
        title: String = "Test Creator",
        isSubscribed: Bool = true,
        isBlocked: Bool = false,
        medianViews: Int = 100_000
    ) -> Channel {
        Channel(
            channelId: id,
            title: title,
            handle: "@\(id.lowercased())",
            thumbnailURL: "https://example.com/\(id).jpg",
            isSubscribed: isSubscribed,
            isBlocked: isBlocked,
            medianViews: medianViews
        )
    }

    public static func theme(
        id: String = "theme-tech",
        channelNumber: Int = 2,
        name: String = "Tech & Hardware",
        colorHex: String = "#3B82F6",
        minDurationSec: Int = 180,
        maxDurationSec: Int = 7200,
        allowShorts: Bool = false,
        discoveryQueries: [String] = []
    ) -> Theme {
        Theme(
            themeId: id,
            channelNumber: channelNumber,
            name: name,
            colorHex: colorHex,
            iconName: "cpu",
            isActive: true,
            minDurationSec: minDurationSec,
            maxDurationSec: maxDurationSec,
            allowShorts: allowShorts,
            discoveryQueries: discoveryQueries,
            sortOrder: channelNumber
        )
    }

    public static func video(
        id: String = "vid_0000001",
        channelId: String = "UC_TEST_01",
        title: String = "Deep Dive Engineering Essay",
        publishedAt: Int = 1_765_800_000,
        rawDurationSec: Int = 900,
        effectiveDurationSec: Int? = nil,
        viewCount: Int = 120_000,
        likeCount: Int = 6_000,
        tags: [String] = ["tech", "engineering"],
        isShort: Bool = false,
        isLiveOrUpcoming: Bool = false,
        isRecordedLivestream: Bool = false,
        isUnavailable: Bool = false,
        isDismissed: Bool = false,
        discoveryThemeId: String? = nil,
        fetchedAt: Int = 1_765_890_000
    ) -> Video {
        Video(
            videoId: id,
            channelId: channelId,
            title: title,
            description: "Fixture description for \(title)",
            publishedAt: publishedAt,
            rawDurationSec: rawDurationSec,
            effectiveDurationSec: effectiveDurationSec ?? rawDurationSec,
            viewCount: viewCount,
            likeCount: likeCount,
            thumbnailURL: "https://i.ytimg.com/vi/\(id)/hqdefault.jpg",
            tags: tags,
            categoryId: "28",
            isShort: isShort,
            isLiveOrUpcoming: isLiveOrUpcoming,
            isRecordedLivestream: isRecordedLivestream,
            isUnavailable: isUnavailable,
            isDismissed: isDismissed,
            discoveryThemeId: discoveryThemeId,
            fetchedAt: fetchedAt
        )
    }
}
