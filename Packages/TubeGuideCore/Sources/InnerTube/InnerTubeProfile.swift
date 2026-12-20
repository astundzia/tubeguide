import Foundation
import TubeGuideDomain

// MARK: - Key-Value Storage Abstraction

/// Minimal `Sendable` key-value storage abstraction backing hot-swappable InnerTube profile caching
/// (`NSUbiquitousKeyValueStore` in production, in-memory store in offline tests).
public protocol KeyValueStoring: Sendable {
    func data(forKey key: String) -> Data?
    func set(_ data: Data, forKey key: String)
    func removeObject(forKey key: String)
    func synchronize()
}

public extension KeyValueStoring {
    func synchronize() {}
}

/// Thread-safe adapter over `NSUbiquitousKeyValueStore.default` for macOS and tvOS.
public final class UbiquitousKeyValueStoreAdapter: KeyValueStoring, @unchecked Sendable {
    private let lock = NSLock()

    public init() {}

    public func data(forKey key: String) -> Data? {
        lock.lock()
        defer { lock.unlock() }
        return NSUbiquitousKeyValueStore.default.data(forKey: key)
    }

    public func set(_ data: Data, forKey key: String) {
        lock.lock()
        defer { lock.unlock() }
        NSUbiquitousKeyValueStore.default.set(data, forKey: key)
    }

    public func removeObject(forKey key: String) {
        lock.lock()
        defer { lock.unlock() }
        NSUbiquitousKeyValueStore.default.removeObject(forKey: key)
    }

    public func synchronize() {
        lock.lock()
        defer { lock.unlock() }
        _ = NSUbiquitousKeyValueStore.default.synchronize()
    }
}

/// Deterministic in-memory `KeyValueStoring` implementation for offline unit tests and previews.
public final class InMemoryKeyValueStore: KeyValueStoring, @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [String: Data] = [:]

    public init(initial: [String: Data] = [:]) {
        self.storage = initial
    }

    public func data(forKey key: String) -> Data? {
        lock.lock()
        defer { lock.unlock() }
        return storage[key]
    }

    public func set(_ data: Data, forKey key: String) {
        lock.lock()
        storage[key] = data
        lock.unlock()
    }

    public func removeObject(forKey key: String) {
        lock.lock()
        storage.removeValue(forKey: key)
        lock.unlock()
    }
}

// MARK: - InnerTube Client Profiles (Section 8.2)

/// Hot-swappable InnerTube client context header & payload profile used to request pre-signed
/// Apple HLS manifests (`.m3u8`) natively on tvOS without `WKWebView` or JS signature deciphering.
public struct InnerTubeClientProfile: Sendable, Codable, Equatable, Hashable {
    public var profileId: InnerTubeClientProfileID
    public var clientName: String
    public var clientVersion: String
    public var userAgent: String
    public var osName: String
    public var osVersion: String
    public var deviceModel: String
    public var clientNameHeaderId: String

    public init(
        profileId: InnerTubeClientProfileID,
        clientName: String,
        clientVersion: String,
        userAgent: String,
        osName: String,
        osVersion: String,
        deviceModel: String,
        clientNameHeaderId: String
    ) {
        self.profileId = profileId
        self.clientName = clientName
        self.clientVersion = clientVersion
        self.userAgent = userAgent
        self.osName = osName
        self.osVersion = osVersion
        self.deviceModel = deviceModel
        self.clientNameHeaderId = clientNameHeaderId
    }

    /// Compiled default primary Apple HLS client profile (`VISIONOS`).
    public static let defaultVisionOS = InnerTubeClientProfile(
        profileId: .visionOS,
        clientName: "VISIONOS",
        clientVersion: "20.10.4",
        userAgent: "com.google.ios.youtube/20.10.4 (RealityDevice14,1; U; CPU visionOS 2_3 like Mac OS X;)",
        osName: "visionOS",
        osVersion: "2.3",
        deviceModel: "RealityDevice14,1",
        clientNameHeaderId: "5"
    )

    /// Compiled default fallback Apple HLS client profile (`IOS`).
    public static let defaultIOS = InnerTubeClientProfile(
        profileId: .iOS,
        clientName: "IOS",
        clientVersion: "20.10.4",
        userAgent: "com.google.ios.youtube/20.10.4 (iPhone16,2; U; CPU iOS 18_3_2 like Mac OS X;)",
        osName: "iOS",
        osVersion: "18.3.2.22D82",
        deviceModel: "iPhone16,2",
        clientNameHeaderId: "5"
    )

    /// Returns `true` when every required client header and context field is non-empty
    /// and free of CR/LF control characters that could inject HTTP headers.
    public var isValid: Bool {
        let fields = [
            clientName,
            clientVersion,
            userAgent,
            osName,
            osVersion,
            deviceModel,
            clientNameHeaderId
        ]
        return fields.allSatisfy { field in
            !field.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                && !field.utf8.contains(0x0D)
                && !field.utf8.contains(0x0A)
        }
    }
}

/// Versioned pair of primary (`VISIONOS`) and fallback (`IOS`) InnerTube client profiles
/// loaded from remote JSON, iCloud Key-Value Store, or compiled defaults.
public struct InnerTubeProfileBundle: Sendable, Codable, Equatable, Hashable {
    public static let currentSchemaVersion: Int = 1

    public var schemaVersion: Int
    public var updatedAt: Int
    public var primary: InnerTubeClientProfile
    public var fallback: InnerTubeClientProfile

    public init(
        schemaVersion: Int = InnerTubeProfileBundle.currentSchemaVersion,
        updatedAt: Int = 0,
        primary: InnerTubeClientProfile,
        fallback: InnerTubeClientProfile
    ) {
        self.schemaVersion = schemaVersion
        self.updatedAt = updatedAt
        self.primary = primary
        self.fallback = fallback
    }

    public static let compiledDefault = InnerTubeProfileBundle(
        schemaVersion: currentSchemaVersion,
        updatedAt: 0,
        primary: .defaultVisionOS,
        fallback: .defaultIOS
    )

    public var isValid: Bool {
        schemaVersion >= 1 && primary.isValid && fallback.isValid
    }
}

// MARK: - Hot-Swappable Profile Store

/// Loads hot-swappable InnerTube client profiles in priority order:
/// 1. Optional remote HTTPS JSON URL (e.g. raw GitHub URL in `astundzia/tubeguide`, 10s timeout)
/// 2. `NSUbiquitousKeyValueStore` (`"tubeguide_innertube_profiles_v1"`, updated whenever remote succeeds)
/// 3. Compiled defaults (`InnerTubeProfileBundle.compiledDefault`)
public actor InnerTubeProfileStore {
    public enum ProfileSource: String, Sendable, Equatable {
        case remote
        case keyValueStore
        case compiledDefault
    }

    public static let kvsStorageKey = "tubeguide_innertube_profiles_v1"
    public static let remoteTimeoutInterval: TimeInterval = 10
    public static let defaultGitHubProfileURL = URL(
        string: "https://raw.githubusercontent.com/astundzia/tubeguide/main/Resources/innertube-profiles.json"
    )!

    public static let defaultURLSession: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = remoteTimeoutInterval
        config.timeoutIntervalForResource = remoteTimeoutInterval
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.urlCache = nil
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        return URLSession(configuration: config)
    }()

    private let remoteURL: URL?
    private let keyValueStore: any KeyValueStoring
    private let session: URLSession
    private let decoder: JSONDecoder
    private let encoder: JSONEncoder

    private var cachedBundle: InnerTubeProfileBundle?
    private var lastSource: ProfileSource = .compiledDefault
    private var lastRemoteError: String?
    private var overrideGeneration: UInt64 = 0
    private var inFlightRemoteFetch: Task<InnerTubeProfileBundle?, Never>?

    public init(
        remoteURL: URL? = nil,
        keyValueStore: any KeyValueStoring = UbiquitousKeyValueStoreAdapter(),
        session: URLSession = InnerTubeProfileStore.defaultURLSession
    ) {
        self.remoteURL = remoteURL
        self.keyValueStore = keyValueStore
        self.session = session
        self.decoder = JSONDecoder()
        self.encoder = JSONEncoder()
    }

    public var lastLoadedSource: ProfileSource {
        lastSource
    }

    public var lastError: String? {
        lastRemoteError
    }

    /// Resolves the active profile bundle using priority: newest of (remote HTTPS JSON vs KVS cache) -> compiled defaults.
    /// Coalesces concurrent remote fetches and protects manual overrides saved mid-flight.
    public func loadProfiles(forceRefresh: Bool = false) async -> InnerTubeProfileBundle {
        if !forceRefresh, let cachedBundle {
            return cachedBundle
        }

        let startGeneration = overrideGeneration

        // 1. Optional remote JSON URL (single-flight coalesced, strict HTTPS + 10s timeout).
        if let remoteURL {
            let fetchTask: Task<InnerTubeProfileBundle?, Never>
            if let existing = inFlightRemoteFetch {
                fetchTask = existing
            } else {
                let created = Task<InnerTubeProfileBundle?, Never> {
                    await self.fetchRemoteBundle(from: remoteURL)
                }
                inFlightRemoteFetch = created
                fetchTask = created
            }
            let remoteBundle = await fetchTask.value
            if inFlightRemoteFetch == fetchTask {
                inFlightRemoteFetch = nil
            }

            // If an explicit override was saved/cleared while the remote fetch was suspended,
            // never clobber it with the stale network result.
            if overrideGeneration != startGeneration {
                if let cachedBundle {
                    return cachedBundle
                }
            } else if let remoteBundle {
                // Respect newer manual/synced KVS overrides via `updatedAt` comparison.
                if let kvsData = keyValueStore.data(forKey: Self.kvsStorageKey),
                   let kvsBundle = decodeValidatedBundle(from: kvsData),
                   kvsBundle.updatedAt > remoteBundle.updatedAt {
                    cachedBundle = kvsBundle
                    lastSource = .keyValueStore
                    lastRemoteError = nil
                    return kvsBundle
                }
                if let encoded = try? encoder.encode(remoteBundle) {
                    keyValueStore.set(encoded, forKey: Self.kvsStorageKey)
                    keyValueStore.synchronize()
                }
                cachedBundle = remoteBundle
                lastSource = .remote
                lastRemoteError = nil
                return remoteBundle
            }
        }

        // 2. iCloud / injected Key-Value Store fallback.
        if let kvsData = keyValueStore.data(forKey: Self.kvsStorageKey),
           let kvsBundle = decodeValidatedBundle(from: kvsData)
        {
            cachedBundle = kvsBundle
            lastSource = .keyValueStore
            return kvsBundle
        }

        // 3. Compiled defaults guarantee playback never requires an Xcode rebuild.
        let fallback = InnerTubeProfileBundle.compiledDefault
        cachedBundle = fallback
        lastSource = .compiledDefault
        return fallback
    }

    /// Saves a validated manual or synced profile bundle into Key-Value Store and activates it immediately.
    public func saveOverrideBundle(_ bundle: InnerTubeProfileBundle) throws {
        guard bundle.isValid else {
            throw DomainError.invalidInput("InnerTube profile bundle contains empty or invalid fields.")
        }
        let encoded: Data
        do {
            encoded = try encoder.encode(bundle)
        } catch {
            throw DomainError.decodingError("Failed to encode InnerTube profile bundle: \(error.localizedDescription)")
        }
        overrideGeneration &+= 1
        keyValueStore.set(encoded, forKey: Self.kvsStorageKey)
        keyValueStore.synchronize()
        cachedBundle = bundle
        lastSource = .keyValueStore
    }

    /// Clears the in-memory cached bundle so the next `loadProfiles()` re-evaluates remote/KVS sources.
    public func invalidateCache() {
        cachedBundle = nil
    }

    /// Removes any persisted KVS profile override and clears the in-memory cache.
    public func clearPersistedOverride() {
        overrideGeneration &+= 1
        keyValueStore.removeObject(forKey: Self.kvsStorageKey)
        keyValueStore.synchronize()
        cachedBundle = nil
    }

    // MARK: - Private Helpers

    private func fetchRemoteBundle(from url: URL) async -> InnerTubeProfileBundle? {
        guard Self.isValidHTTPSURL(url) else {
            lastRemoteError = "Rejected non-HTTPS remote InnerTube profile URL: \(url.absoluteString)"
            return nil
        }

        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.timeoutInterval = Self.remoteTimeoutInterval
        request.setValue("application/json", forHTTPHeaderField: "Accept")

        do {
            let (data, response) = try await session.data(for: request)
            guard let httpResponse = response as? HTTPURLResponse else {
                lastRemoteError = "Remote profile endpoint returned a non-HTTP response."
                return nil
            }
            guard (200...299).contains(httpResponse.statusCode) else {
                lastRemoteError = "Remote profile endpoint returned HTTP \(httpResponse.statusCode)."
                return nil
            }
            guard let bundle = decodeValidatedBundle(from: data) else {
                lastRemoteError = "Remote profile JSON failed schema or field validation."
                return nil
            }
            return bundle
        } catch {
            lastRemoteError = "Remote profile fetch failed: \(error.localizedDescription)"
            return nil
        }
    }

    private func decodeValidatedBundle(from data: Data) -> InnerTubeProfileBundle? {
        guard !data.isEmpty,
              let bundle = try? decoder.decode(InnerTubeProfileBundle.self, from: data),
              bundle.isValid
        else {
            return nil
        }
        return bundle
    }

    public static func isValidHTTPSURL(_ url: URL) -> Bool {
        guard url.scheme?.lowercased() == "https",
              url.user == nil,
              url.password == nil,
              let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              components.user == nil,
              components.password == nil,
              let host = url.host?.trimmingCharacters(in: .whitespacesAndNewlines),
              !host.isEmpty
        else {
            return false
        }
        return true
    }
}
