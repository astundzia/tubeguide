import Foundation

// MARK: - Shared Wire Helpers

internal struct YouTubeThumbnailDTO: Decodable, Sendable {
    let url: String?
}

internal struct YouTubeThumbnailsDTO: Decodable, Sendable {
    let defaultThumbnail: YouTubeThumbnailDTO?
    let medium: YouTubeThumbnailDTO?
    let high: YouTubeThumbnailDTO?
    let standard: YouTubeThumbnailDTO?
    let maxres: YouTubeThumbnailDTO?

    enum CodingKeys: String, CodingKey {
        case defaultThumbnail = "default"
        case medium
        case high
        case standard
        case maxres
    }

    /// Selects the preferred thumbnail URL (`high` -> `medium` -> `default` -> `standard` -> `maxres`).
    var preferredURL: String? {
        let candidates = [
            high?.url,
            medium?.url,
            defaultThumbnail?.url,
            standard?.url,
            maxres?.url
        ]
        for candidate in candidates {
            if let trimmed = candidate?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty {
                return trimmed
            }
        }
        return nil
    }
}

/// Lossy array element wrapper so one malformed item in a 50-video paid API batch never discards the other 49 items.
internal struct YouTubeLossyElement<Element: Decodable & Sendable>: Decodable, Sendable {
    let value: Element?

    init(from decoder: Decoder) throws {
        self.value = try? Element(from: decoder)
    }
}

/// Decodes YouTube statistics counters which are serialized as JSON strings in production API responses
/// (e.g. `"123456"`) while also accepting JSON integers for resilience.
internal struct YouTubeFlexibleInt: Decodable, Sendable {
    let value: Int

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if let stringValue = try? container.decode(String.self) {
            let trimmed = stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty {
                self.value = 0
                return
            }
            if let parsed = Int(trimmed) {
                self.value = parsed
                return
            }
        }
        if let intValue = try? container.decode(Int.self) {
            self.value = intValue
            return
        }
        throw DecodingError.dataCorruptedError(
            in: container,
            debugDescription: "Expected integer or numeric string for YouTube counter."
        )
    }
}

// MARK: - subscriptions.list

internal struct YouTubeSubscriptionListResponse: Decodable, Sendable {
    let nextPageToken: String?
    let items: [YouTubeSubscriptionItem]

    enum CodingKeys: String, CodingKey {
        case nextPageToken
        case items
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.nextPageToken = try container.decodeIfPresent(String.self, forKey: .nextPageToken)
        self.items = try container.decodeIfPresent([YouTubeSubscriptionItem].self, forKey: .items) ?? []
    }
}

internal struct YouTubeSubscriptionItem: Decodable, Sendable {
    struct ResourceId: Decodable, Sendable {
        let kind: String?
        let channelId: String?
    }

    struct Snippet: Decodable, Sendable {
        let title: String?
        let resourceId: ResourceId?
        let thumbnails: YouTubeThumbnailsDTO?
    }

    let snippet: Snippet?
}

// MARK: - videos.list

internal struct YouTubeVideoListResponse: Decodable, Sendable {
    let items: [YouTubeVideoItem]

    enum CodingKeys: String, CodingKey {
        case items
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let lossy = try container.decodeIfPresent([YouTubeLossyElement<YouTubeVideoItem>].self, forKey: .items) ?? []
        self.items = lossy.compactMap(\.value)
    }
}

internal struct YouTubeVideoItem: Decodable, Sendable {
    struct Snippet: Decodable, Sendable {
        let publishedAt: String?
        let channelId: String?
        let channelTitle: String?
        let title: String?
        let description: String?
        let thumbnails: YouTubeThumbnailsDTO?
        let tags: [String]?
        let categoryId: String?
        let liveBroadcastContent: String?
        let defaultLanguage: String?
        let defaultAudioLanguage: String?
    }

    struct ContentDetails: Decodable, Sendable {
        let duration: String?
    }

    struct Statistics: Decodable, Sendable {
        let viewCount: YouTubeFlexibleInt?
        let likeCount: YouTubeFlexibleInt?
    }

    struct LiveStreamingDetails: Decodable, Sendable {
        let actualStartTime: String?
        let actualEndTime: String?
        let scheduledStartTime: String?
        let concurrentViewers: YouTubeFlexibleInt?
    }

    let id: String
    let snippet: Snippet?
    let contentDetails: ContentDetails?
    let statistics: Statistics?
    let liveStreamingDetails: LiveStreamingDetails?
}

// MARK: - playlistItems.list

internal struct YouTubePlaylistItemListResponse: Decodable, Sendable {
    let nextPageToken: String?
    let items: [YouTubePlaylistItem]

    enum CodingKeys: String, CodingKey {
        case nextPageToken
        case items
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.nextPageToken = try container.decodeIfPresent(String.self, forKey: .nextPageToken)
        self.items = try container.decodeIfPresent([YouTubePlaylistItem].self, forKey: .items) ?? []
    }
}

internal struct YouTubePlaylistItem: Decodable, Sendable {
    struct ContentDetails: Decodable, Sendable {
        let videoId: String?
    }

    let contentDetails: ContentDetails?
}

// MARK: - search.list

internal struct YouTubeSearchListResponse: Decodable, Sendable {
    let nextPageToken: String?
    let items: [YouTubeSearchItem]

    enum CodingKeys: String, CodingKey {
        case nextPageToken
        case items
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.nextPageToken = try container.decodeIfPresent(String.self, forKey: .nextPageToken)
        self.items = try container.decodeIfPresent([YouTubeSearchItem].self, forKey: .items) ?? []
    }
}

internal struct YouTubeSearchItem: Decodable, Sendable {
    struct ResourceId: Decodable, Sendable {
        let kind: String?
        let videoId: String?
    }

    struct Snippet: Decodable, Sendable {
        let channelId: String?
        let channelTitle: String?
        let title: String?
    }

    let id: ResourceId?
    let snippet: Snippet?
}

// MARK: - Google API Error Envelope

internal struct YouTubeAPIErrorResponse: Decodable, Sendable {
    struct ErrorDetail: Decodable, Sendable {
        let reason: String?
        let domain: String?
        let message: String?
    }

    struct ErrorBody: Decodable, Sendable {
        let code: Int?
        let message: String?
        let errors: [ErrorDetail]?
    }

    let error: ErrorBody?
}
