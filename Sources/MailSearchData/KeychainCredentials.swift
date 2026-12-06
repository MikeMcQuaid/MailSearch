import Foundation
import LocalAuthentication
import MailSearchDomain
import Security

@safe
public actor KeychainCredentials: CredentialStore {
    // MARK: Lifecycle

    public init() {
        unsafe self.init(
            copyMatching: { unsafe SecItemCopyMatching($0, $1) },
            update: { SecItemUpdate($0, $1) },
            add: { unsafe SecItemAdd($0, $1) },
            delete: { SecItemDelete($0) },
        )
    }

    init(
        copyMatching: @escaping Lookup,
        update: @escaping Update = { _, _ in errSecUnimplemented },
        add: @escaping Lookup = { _, _ in errSecUnimplemented },
        delete: @escaping @Sendable (CFDictionary) -> OSStatus = { _ in errSecUnimplemented },
    ) {
        unsafe self.copyMatching = copyMatching
        self.update = update
        unsafe self.add = add
        self.delete = delete
    }

    // MARK: Public

    @discardableResult
    public func retain(keys: Set<String>) throws -> Set<String> {
        try Task.checkCancellation()
        if legacyCleanupComplete == false {
            let status = delete([
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: "com.mikemcquaid.MailSearch.imap",
                kSecAttrSynchronizable as String: false,
                kSecMatchLimit as String: kSecMatchLimitAll,
                kSecUseAuthenticationContext as String: cleanupContext,
            ] as CFDictionary)
            legacyCleanupComplete = status == errSecSuccess || status == errSecItemNotFound
        }
        retainedKeys = keys
        let stored = try storedKeys()
        try prune(stored, keeping: keys)
        return stored.intersection(keys)
    }

    public func password(for key: String) throws -> String? {
        let passwords = try passwords()
        if let retainedKeys {
            // An unavailable cleanup write must not prevent using a current password.
            try? prune(Set(passwords.keys), keeping: retainedKeys)
            guard retainedKeys.contains(key) else {
                return nil
            }
        }
        return passwords[key]
    }

    public func authorise() throws {
        try Task.checkCancellation()
        if case .failure = cached {
            cached = nil
        }
        _ = try passwords()
    }

    public func save(password: String, for key: String) throws {
        var passwords = try passwords()
        passwords[key] = password
        try Task.checkCancellation()
        let values = try Self.values(for: passwords)
        let status = update(attributes as CFDictionary, values as CFDictionary)
        if status == errSecItemNotFound {
            var query = attributes.merging(values) { _, new in new }
            query[kSecAttrLabel as String] = "MailSearch Saved Passwords"
            let added = add(query as CFDictionary, nil)
            guard added == errSecSuccess else {
                throw Self.failure(added)
            }
        } else if status != errSecSuccess {
            throw Self.failure(status)
        }
        cached = .success(passwords)
        retainedKeys?.insert(key)
    }

    public func storedKeys() throws -> Set<String> {
        try Task.checkCancellation()
        if case let .success(passwords) = cached {
            return Set(passwords.keys)
        }
        var query = attributes
        query[kSecReturnAttributes as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        query[kSecUseAuthenticationUI as String] = kSecUseAuthenticationUISkip
        var result: CFTypeRef?
        let status = unsafe copyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound {
            return []
        }
        guard status == errSecSuccess else {
            throw Self.failure(status)
        }
        guard let metadata = result as? [String: Any],
              let data = metadata[kSecAttrGeneric as String] as? Data,
              let keys = try? PropertyListDecoder().decode([String].self, from: data)
        else {
            throw SearchFailure.keychain
        }

        return Set(keys)
    }

    // MARK: Internal

    typealias Lookup = @Sendable (CFDictionary, UnsafeMutablePointer<CFTypeRef?>?) -> OSStatus
    typealias Update = @Sendable (CFDictionary, CFDictionary) -> OSStatus

    // MARK: Private

    private let copyMatching: Lookup
    private let update: Update
    private let add: Lookup
    private let delete: @Sendable (CFDictionary) -> OSStatus
    // swiftlint:disable:next discouraged_optional_collection - No discovery yet differs from an empty account list.
    private var retainedKeys: Set<String>?
    private var cached: Result<[String: String], SearchFailure>?
    private var legacyCleanupComplete = false

    private var cleanupContext: LAContext {
        let context = LAContext()
        context.interactionNotAllowed = true
        return context
    }

    private var attributes: [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "com.mikemcquaid.MailSearch.credentials",
            kSecAttrAccount as String: "imap-passwords-v1",
            kSecAttrSynchronizable as String: false,
        ]
    }

    private static func values(for passwords: [String: String]) throws -> [String: Data] {
        try [
            kSecValueData as String: PropertyListEncoder().encode(passwords),
            kSecAttrGeneric as String: PropertyListEncoder().encode(passwords.keys.sorted()),
        ]
    }

    private static func failure(_ status: OSStatus) -> SearchFailure {
        if [errSecAuthFailed, errSecInteractionNotAllowed, errSecUserCanceled].contains(status) {
            .keychainAccess
        } else {
            .keychain
        }
    }

    private func prune(_ stored: Set<String>, keeping keys: Set<String>) throws {
        guard stored.isSubset(of: keys) == false else {
            return
        }

        var query = attributes
        query[kSecUseAuthenticationContext as String] = cleanupContext
        // Match the original index so a newly added account cannot be deleted using older metadata.
        query[kSecAttrGeneric as String] = try PropertyListEncoder().encode(stored.sorted())
        if stored.isDisjoint(with: keys) {
            let status = delete(query as CFDictionary)
            if status == errSecItemNotFound {
                cached = nil
                return
            }
            guard status == errSecSuccess else {
                throw Self.failure(status)
            }

            cached = .success([:])
        } else if case let .success(passwords) = cached {
            let retained = passwords.filter { keys.contains($0.key) }
            let status = try update(query as CFDictionary, Self.values(for: retained) as CFDictionary)
            if status == errSecItemNotFound {
                cached = nil
            }
            guard status == errSecSuccess else {
                throw Self.failure(status)
            }

            cached = .success(retained)
        }
        // A mixed, unopened item is pruned on the next authorised password read.
    }

    private func passwords() throws -> [String: String] {
        try Task.checkCancellation()
        if let cached {
            return try cached.get()
        }
        var query = attributes
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = unsafe copyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound {
            cached = .success([:])
            return [:]
        }
        guard status == errSecSuccess else {
            let failure = Self.failure(status)
            cached = .failure(failure)
            throw failure
        }
        guard let data = result as? Data,
              let passwords = try? PropertyListDecoder().decode([String: String].self, from: data)
        else {
            cached = .failure(.keychain)
            throw SearchFailure.keychain
        }

        cached = .success(passwords)
        return passwords
    }
}
