import Foundation
import TubeGuideDomain
import TubeGuideTVLogic

#if os(tvOS) && canImport(TVServices)
import TVServices

/// Apple TV Home Screen Top Shelf content provider (`com.apple.tv-top-shelf`).
///
/// Reads the lightweight atomic JSON snapshot written by `TubeGuideTV` into the shared App Group
/// (`group.com.astundzia.tubeguide`) so Home Screen `ON NOW` cards render immediately with zero
/// SQLite locking contention and deep-link straight into full-screen playback (`tubeguide://tune/ch/XX`).
@objc(ContentProvider)
final class ContentProvider: TVTopShelfContentProvider {
    private let cacheBridge = TopShelfCacheBridge()

    override func loadTopShelfContent() async -> (any TVTopShelfContent)? {
        guard let snapshot = cacheBridge.loadSnapshot() else {
            return nil
        }
        let now = Int(Date().timeIntervalSince1970)
        let liveCards = TopShelfCacheBridge.activeCards(in: snapshot, at: now)
        guard !liveCards.isEmpty else {
            return nil
        }

        let items: [TVTopShelfSectionedItem] = liveCards.map { card in
            let item = TVTopShelfSectionedItem(identifier: card.id)
            item.title = "\(card.formattedChannelNumber) • \(card.themeName) — \(card.videoTitle)"
            item.imageShape = .hdtv

            if let thumbString = card.thumbnailURL,
               let thumbURL = URL(string: thumbString),
               thumbURL.scheme?.lowercased() == "https" {
                item.setImageURL(thumbURL, for: .screenScale1x)
                item.setImageURL(thumbURL, for: .screenScale2x)
            }

            if let deepLinkURL = card.deepLinkURL {
                let action = TVTopShelfAction(url: deepLinkURL)
                item.playAction = action
                item.displayAction = action
            }

            return item
        }

        let onNowSection = TVTopShelfItemCollection(items: items)
        onNowSection.title = "ON NOW"

        return TVTopShelfSectionedContent(sections: [onNowSection])
    }
}
#endif
