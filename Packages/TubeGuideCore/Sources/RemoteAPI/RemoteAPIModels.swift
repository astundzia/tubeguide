import Darwin
import Foundation
import os
import Security
import TubeGuideDomain

@_silgen_name("flock")
private func tgRemoteAPIFlock(_ fd: Int32, _ operation: Int32) -> Int32

// MARK: - Remote API Configuration

/// Local REST API server configuration persisted strictly on this device (`0600` file permissions,
/// never synced to iCloud) so each machine maintains an independent bearer token and bind policy.
public struct RemoteAPIConfiguration: Sendable, Codable, Equatable {
    public static let defaultPort: UInt16 = 17842

    public var isEnabled: Bool
    public var port: UInt16
    /// When `false` (default), binds strictly to `127.0.0.1` loopback.
    /// When `true`, binds to all interfaces (`0.0.0.0`) so trusted LAN controllers can reach the API.
    public var allowLAN: Bool
    public var bearerToken: String

    public init(
        isEnabled: Bool = true,
        port: UInt16 = RemoteAPIConfiguration.defaultPort,
        allowLAN: Bool = false,
        bearerToken: String = RemoteAPIConfiguration.generateBearerToken()
    ) {
        self.isEnabled = isEnabled
        self.port = port
        self.allowLAN = allowLAN
        self.bearerToken = bearerToken
    }

    /// Generates a cryptographically random 256-bit URL-safe bearer token.
    public static func generateBearerToken() -> String {
        var bytes = [UInt8](repeating: 0, count: 32)
        let status = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        if status == errSecSuccess {
            return Data(bytes)
                .base64EncodedString()
                .replacingOccurrences(of: "+", with: "-")
                .replacingOccurrences(of: "/", with: "_")
                .replacingOccurrences(of: "=", with: "")
        }
        // Cryptographic fallback using two UUIDs if SecRandomCopyBytes is unavailable.
        return UUID().uuidString.replacingOccurrences(of: "-", with: "")
            + UUID().uuidString.replacingOccurrences(of: "-", with: "")
    }

    public var bindHostLabel: String {
        allowLAN ? "0.0.0.0" : "127.0.0.1"
    }

    public var exampleBaseURL: String {
        let host = allowLAN ? "<mac-ip-or-hostname>" : "127.0.0.1"
        return "http://\(host):\(port)"
    }
}

// MARK: - Secure Local File Store (0600)

/// Persists `RemoteAPIConfiguration` to a local `0600` JSON file inside Application Support.
public struct RemoteAPIConfigurationStore: Sendable {
    public static let maxConfigFileBytes: Int = 64 * 1024
    private static let pathLocks = OSAllocatedUnfairLock<[String: NSLock]>(initialState: [:])

    public let fileURL: URL

    public init(fileURL: URL = RemoteAPIConfigurationStore.defaultFileURL()) {
        self.fileURL = fileURL
    }

    public static func defaultFileURL() -> URL {
        #if os(macOS)
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent("Library", isDirectory: true)
                .appendingPathComponent("Application Support", isDirectory: true)
        #else
        let appSupport = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent("Library", isDirectory: true)
                .appendingPathComponent("Caches", isDirectory: true)
        #endif
        return appSupport
            .appendingPathComponent("TubeGuide", isDirectory: true)
            .appendingPathComponent("remote-api-config.json", isDirectory: false)
    }

    private func withFileLock<T>(exclusive: Bool, _ body: () throws -> T) throws -> T {
        let canonicalPath = fileURL.standardizedFileURL.path
        let processLock = Self.pathLocks.withLock { table -> NSLock in
            if let existing = table[canonicalPath] {
                return existing
            }
            let created = NSLock()
            table[canonicalPath] = created
            return created
        }
        processLock.lock()
        defer { processLock.unlock() }

        let dirPath = fileURL.deletingLastPathComponent().path
        let dirFD = Darwin.open(dirPath, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        if dirFD >= 0 {
            let flockOp = exclusive ? LOCK_EX : LOCK_SH
            while tgRemoteAPIFlock(dirFD, flockOp) != 0 && errno == EINTR {}
        }
        defer {
            if dirFD >= 0 {
                _ = tgRemoteAPIFlock(dirFD, LOCK_UN)
                _ = Darwin.close(dirFD)
            }
        }
        return try body()
    }

    public func load() -> RemoteAPIConfiguration? {
        (try? withFileLock(exclusive: false) { loadLocked() }) ?? nil
    }

    private func loadLocked() -> RemoteAPIConfiguration? {
        let fd = Darwin.open(fileURL.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else {
            return nil
        }
        defer { _ = Darwin.close(fd) }

        var st = stat()
        guard Darwin.fstat(fd, &st) == 0,
              (st.st_mode & S_IFMT) == S_IFREG,
              st.st_uid == Darwin.getuid(),
              (st.st_mode & 0o077) == 0,
              st.st_size > 0,
              st.st_size <= Int64(Self.maxConfigFileBytes)
        else {
            return nil
        }

        var data = Data()
        data.reserveCapacity(Int(st.st_size))
        var buffer = [UInt8](repeating: 0, count: 4096)
        while true {
            let n = Darwin.read(fd, &buffer, buffer.count)
            if n > 0 {
                if data.count + n > Self.maxConfigFileBytes {
                    return nil
                }
                data.append(contentsOf: buffer[0..<n])
            } else if n == 0 {
                break
            } else if errno == EINTR {
                continue
            } else {
                return nil
            }
        }

        guard let config = try? JSONDecoder().decode(RemoteAPIConfiguration.self, from: data),
              !config.bearerToken.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return nil
        }
        return config
    }

    public func loadOrCreateDefault() -> RemoteAPIConfiguration {
        if let existing = load() {
            return existing
        }
        let created = RemoteAPIConfiguration()
        try? save(created)
        return created
    }

    public func save(_ configuration: RemoteAPIConfiguration) throws {
        try withFileLock(exclusive: true) {
            try saveLocked(configuration)
        }
    }

    private func saveLocked(_ configuration: RemoteAPIConfiguration) throws {
        let fm = FileManager.default
        let directory = fileURL.deletingLastPathComponent()
        try fm.createDirectory(
            at: directory,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        guard Darwin.chmod(directory.path, mode_t(0o700)) == 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }

        var existingStat = Darwin.stat()
        if Darwin.lstat(fileURL.path, &existingStat) == 0,
           (existingStat.st_mode & S_IFMT) == S_IFLNK {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(ELOOP))
        }

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let payload = try encoder.encode(configuration)

        let tempURL = directory.appendingPathComponent(".\(fileURL.lastPathComponent).\(UUID().uuidString).tmp")
        let fd = Darwin.open(
            tempURL.path,
            O_CREAT | O_EXCL | O_WRONLY | O_NOFOLLOW | O_CLOEXEC,
            mode_t(0o600)
        )
        guard fd >= 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }

        var writeErrorCode: Int32 = 0
        let written = payload.withUnsafeBytes { rawBuffer -> Int in
            guard let base = rawBuffer.baseAddress, rawBuffer.count > 0 else { return 0 }
            var total = 0
            while total < rawBuffer.count {
                let n = Darwin.write(fd, base.advanced(by: total), rawBuffer.count - total)
                if n <= 0 {
                    if n < 0 && errno == EINTR { continue }
                    writeErrorCode = n < 0 ? errno : EIO
                    return -1
                }
                total += n
            }
            return total
        }
        guard written == payload.count else {
            let err = Int(writeErrorCode != 0 ? writeErrorCode : EIO)
            _ = Darwin.close(fd)
            _ = Darwin.unlink(tempURL.path)
            throw NSError(domain: NSPOSIXErrorDomain, code: err)
        }
        if Darwin.fchmod(fd, mode_t(0o600)) != 0 {
            let err = Int(errno)
            _ = Darwin.close(fd)
            _ = Darwin.unlink(tempURL.path)
            throw NSError(domain: NSPOSIXErrorDomain, code: err)
        }
        if Darwin.fsync(fd) != 0 {
            let err = Int(errno)
            _ = Darwin.close(fd)
            _ = Darwin.unlink(tempURL.path)
            throw NSError(domain: NSPOSIXErrorDomain, code: err)
        }
        if Darwin.close(fd) != 0 {
            let err = Int(errno)
            _ = Darwin.unlink(tempURL.path)
            throw NSError(domain: NSPOSIXErrorDomain, code: err)
        }

        var backupExclusion = URLResourceValues()
        backupExclusion.isExcludedFromBackup = true
        var mutableTempURL = tempURL
        do {
            try mutableTempURL.setResourceValues(backupExclusion)
        } catch {
            _ = Darwin.unlink(tempURL.path)
            throw error
        }

        if Darwin.rename(tempURL.path, fileURL.path) != 0 {
            let err = Int(errno)
            _ = Darwin.unlink(tempURL.path)
            throw NSError(domain: NSPOSIXErrorDomain, code: err)
        }
    }

    public func regenerateToken() throws -> RemoteAPIConfiguration {
        try withFileLock(exclusive: true) {
            var config = loadLocked() ?? RemoteAPIConfiguration()
            config.bearerToken = RemoteAPIConfiguration.generateBearerToken()
            try saveLocked(config)
            return config
        }
    }
}

// MARK: - REST Request & Response DTOs

public enum RemoteAPIBlockScope: String, Sendable, Codable, Equatable {
    case theme
    case global
}

public struct RemoteAPISkipRequest: Sendable, Codable, Equatable {
    public var scope: String?
    public var themeId: String?
    public var videoId: String?

    public init(scope: String? = nil, themeId: String? = nil, videoId: String? = nil) {
        self.scope = scope
        self.themeId = themeId
        self.videoId = videoId
    }
}

public struct RemoteAPIBlockRequest: Sendable, Codable, Equatable {
    public var scope: String?
    public var channelId: String?
    public var themeId: String?

    public init(scope: String? = nil, channelId: String? = nil, themeId: String? = nil) {
        self.scope = scope
        self.channelId = channelId
        self.themeId = themeId
    }
}

public struct RemoteAPIChannelChangeRequest: Sendable, Codable, Equatable {
    public var themeId: String?
    public var channelNumber: Int?
    public var delta: Int?
    public var untune: Bool?

    public init(
        themeId: String? = nil,
        channelNumber: Int? = nil,
        delta: Int? = nil,
        untune: Bool? = nil
    ) {
        self.themeId = themeId
        self.channelNumber = channelNumber
        self.delta = delta
        self.untune = untune
    }
}

public struct RemoteAPIMuteRequest: Sendable, Codable, Equatable {
    public var muted: Bool?

    public init(muted: Bool? = nil) {
        self.muted = muted
    }
}

public struct RemoteAPIVolumeRequest: Sendable, Codable, Equatable {
    public var volume: Double?
    public var percent: Int?

    public init(volume: Double? = nil, percent: Int? = nil) {
        self.volume = volume
        self.percent = percent
    }
}

public struct RemoteAPIAudioNormRequest: Sendable, Codable, Equatable {
    public var mode: String?

    public init(mode: String? = nil) {
        self.mode = mode
    }
}

public struct RemoteAPICaptionsRequest: Sendable, Codable, Equatable {
    public var enabled: Bool?

    public init(enabled: Bool? = nil) {
        self.enabled = enabled
    }
}

public struct RemoteAPIVoiceEnhanceRequest: Sendable, Codable, Equatable {
    public var mode: String?

    public init(mode: String? = nil) {
        self.mode = mode
    }
}

public struct RemoteAPISubscribeRequest: Sendable, Codable, Equatable {
    public var subscribed: Bool?
    public var channelId: String?

    public init(subscribed: Bool? = nil, channelId: String? = nil) {
        self.subscribed = subscribed
        self.channelId = channelId
    }
}

public struct RemoteAPIRecordHistoryRequest: Sendable, Codable, Equatable {
    public var enabled: Bool?

    public init(enabled: Bool? = nil) {
        self.enabled = enabled
    }
}

public struct RemoteAPIMarkWatchedRequest: Sendable, Codable, Equatable {
    public var videoId: String?

    public init(videoId: String? = nil) {
        self.videoId = videoId
    }
}

public struct RemoteAPIRegenerateGuideRequest: Sendable, Codable, Equatable {
    public var themeId: String?
    public var channelNumber: Int?
    public var fetchFresh: Bool?

    public init(themeId: String? = nil, channelNumber: Int? = nil, fetchFresh: Bool? = nil) {
        self.themeId = themeId
        self.channelNumber = channelNumber
        self.fetchFresh = fetchFresh
    }
}

public struct RemoteAPIChannelSummary: Sendable, Codable, Equatable {
    public var themeId: String
    public var channelNumber: Int
    public var formattedChannelNumber: String
    public var name: String
    public var slotCount: Int
    public var nowAiringTitle: String?

    public init(
        themeId: String,
        channelNumber: Int,
        formattedChannelNumber: String,
        name: String,
        slotCount: Int,
        nowAiringTitle: String? = nil
    ) {
        self.themeId = themeId
        self.channelNumber = channelNumber
        self.formattedChannelNumber = formattedChannelNumber
        self.name = name
        self.slotCount = slotCount
        self.nowAiringTitle = nowAiringTitle
    }
}

public struct RemoteAPIVideoSummary: Sendable, Codable, Equatable {
    public var videoId: String
    public var title: String
    public var channelId: String
    public var channelTitle: String
    public var isSubscribed: Bool?
    public var elapsedSec: Int
    public var durationSec: Int

    public init(
        videoId: String,
        title: String,
        channelId: String,
        channelTitle: String,
        isSubscribed: Bool? = nil,
        elapsedSec: Int,
        durationSec: Int
    ) {
        self.videoId = videoId
        self.title = title
        self.channelId = channelId
        self.channelTitle = channelTitle
        self.isSubscribed = isSubscribed
        self.elapsedSec = elapsedSec
        self.durationSec = durationSec
    }
}

public struct RemoteAPIStatusResponse: Sendable, Codable, Equatable {
    public var status: String
    public var isPlaying: Bool
    public var isMuted: Bool
    public var isCaptionsEnabled: Bool
    public var volume: Double
    public var volumePercent: Int
    public var isFullScreen: Bool
    public var recordWatchHistory: Bool
    public var audioNormalizationMode: String
    public var speechEnhancementMode: String
    public var activeChannel: RemoteAPIChannelSummary?
    public var nowAiring: RemoteAPIVideoSummary?
    public var nextUp: RemoteAPIVideoSummary?

    public init(
        status: String = "ok",
        isPlaying: Bool,
        isMuted: Bool,
        isCaptionsEnabled: Bool = false,
        volume: Double,
        isFullScreen: Bool,
        recordWatchHistory: Bool = true,
        audioNormalizationMode: String,
        speechEnhancementMode: String = SpeechEnhancementMode.off.rawValue,
        activeChannel: RemoteAPIChannelSummary?,
        nowAiring: RemoteAPIVideoSummary?,
        nextUp: RemoteAPIVideoSummary?
    ) {
        let clamped = volume.isFinite ? min(1.0, max(0.0, volume)) : 1.0
        self.status = status
        self.isPlaying = isPlaying
        self.isMuted = isMuted
        self.isCaptionsEnabled = isCaptionsEnabled
        self.volume = (clamped * 1000.0).rounded() / 1000.0
        self.volumePercent = Int((clamped * 100.0).rounded())
        self.isFullScreen = isFullScreen
        self.recordWatchHistory = recordWatchHistory
        self.audioNormalizationMode = audioNormalizationMode
        self.speechEnhancementMode = speechEnhancementMode
        self.activeChannel = activeChannel
        self.nowAiring = nowAiring
        self.nextUp = nextUp
    }
}

public struct RemoteAPIChannelsResponse: Sendable, Codable, Equatable {
    public var channels: [RemoteAPIChannelSummary]

    public init(channels: [RemoteAPIChannelSummary]) {
        self.channels = channels
    }
}

public struct RemoteAPICommandResult: Sendable, Codable, Equatable {
    public var ok: Bool
    public var action: String
    public var message: String
    public var status: RemoteAPIStatusResponse?

    public init(
        ok: Bool = true,
        action: String,
        message: String,
        status: RemoteAPIStatusResponse? = nil
    ) {
        self.ok = ok
        self.action = action
        self.message = message
        self.status = status
    }
}

public struct RemoteAPIErrorResponse: Sendable, Codable, Equatable {
    public var error: String
    public var message: String

    public init(error: String, message: String) {
        self.error = error
        self.message = message
    }
}

public enum RemoteAPIActionError: Error, LocalizedError, Sendable, Equatable {
    case badRequest(String)
    case notFound(String)
    case conflict(String)

    public var errorDescription: String? {
        switch self {
        case .badRequest(let msg), .notFound(let msg), .conflict(let msg):
            return msg
        }
    }

    public var httpStatusCode: Int {
        switch self {
        case .badRequest: return 400
        case .notFound: return 404
        case .conflict: return 409
        }
    }

    public var errorCode: String {
        switch self {
        case .badRequest: return "bad_request"
        case .notFound: return "not_found"
        case .conflict: return "conflict"
        }
    }
}
