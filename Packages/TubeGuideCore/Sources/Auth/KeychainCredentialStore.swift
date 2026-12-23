import Foundation
import Security
import TubeGuideDomain

/// macOS Keychain-backed credential store conforming to `CredentialStoring`.
public struct KeychainCredentialStore: CredentialStoring, Sendable {
    public static let defaultService = "com.astundzia.tubeguide.auth"

    public let service: String
    public let accessGroup: String?

    public init(
        service: String = KeychainCredentialStore.defaultService,
        accessGroup: String? = nil
    ) {
        self.service = service
        self.accessGroup = accessGroup
    }

    public func saveData(_ data: Data, forKey key: String) throws {
        var addQuery = baseQuery(forKey: key)
        addQuery[kSecValueData as String] = data
        addQuery[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly

        let addStatus = SecItemAdd(addQuery as CFDictionary, nil)
        if addStatus == errSecSuccess {
            return
        }

        if addStatus == errSecDuplicateItem {
            let matchQuery = baseQuery(forKey: key)
            let updateAttributes: [String: Any] = [
                kSecValueData as String: data,
                kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            ]
            let updateStatus = SecItemUpdate(matchQuery as CFDictionary, updateAttributes as CFDictionary)
            guard updateStatus == errSecSuccess else {
                throw DomainError.persistenceError(
                    "Keychain update failed for key '\(key)': \(Self.errorMessage(for: updateStatus))"
                )
            }
            return
        }

        throw DomainError.persistenceError(
            "Keychain save failed for key '\(key)': \(Self.errorMessage(for: addStatus))"
        )
    }

    public func loadData(forKey key: String) throws -> Data? {
        var query = baseQuery(forKey: key)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne

        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)

        if status == errSecItemNotFound {
            return nil
        }

        guard status == errSecSuccess else {
            throw DomainError.persistenceError(
                "Keychain load failed for key '\(key)': \(Self.errorMessage(for: status))"
            )
        }

        guard let data = result as? Data else {
            throw DomainError.persistenceError(
                "Keychain item for key '\(key)' returned unexpected payload type."
            )
        }

        return data
    }

    public func deleteData(forKey key: String) throws {
        let query = baseQuery(forKey: key)
        let status = SecItemDelete(query as CFDictionary)

        if status == errSecSuccess || status == errSecItemNotFound {
            return
        }

        throw DomainError.persistenceError(
            "Keychain delete failed for key '\(key)': \(Self.errorMessage(for: status))"
        )
    }

    private func baseQuery(forKey key: String) -> [String: Any] {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: key,
            kSecAttrSynchronizable as String: kCFBooleanFalse!
        ]
        if let accessGroup {
            query[kSecAttrAccessGroup as String] = accessGroup
        }
        return query
    }

    private static func errorMessage(for status: OSStatus) -> String {
        if let cfMessage = SecCopyErrorMessageString(status, nil) {
            return "\(cfMessage as String) (OSStatus \(status))"
        }
        return "OSStatus \(status)"
    }
}
