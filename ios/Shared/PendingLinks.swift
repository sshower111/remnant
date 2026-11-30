import Foundation
import Security

/// A link shared or pasted while the recipe server was out of reach (away from home), kept on
/// the phone until Remnant can send it.
nonisolated struct PendingLink: Codable, Hashable, Identifiable {
    /// The link, or the shared text containing one (the server finds the link in it).
    let url: String
    /// "Check again" on a post already stored, rather than a new one.
    let refresh: Bool
    let addedAt: Date

    var id: String { url }
}

/// The links waiting to be sent, shared by the app and the share sheet. A free Apple ID can't
/// use an App Group, so they live in one Keychain item both can read: the
/// `keychain-access-groups` entitlement of both targets names the same group, and an item
/// added without an explicit group goes to that (first) group.
nonisolated enum PendingLinks {
    private static let service = "com.sshower111.Cookbook.pendingLinks"
    private static let account = "links"

    /// Oldest first.
    static func all() -> [PendingLink] {
        var query = baseQuery
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess, let data = result as? Data else {
            return []
        }
        return (try? JSONDecoder().decode([PendingLink].self, from: data)) ?? []
    }

    /// Queues a link; a link already waiting isn't added twice. Returns false if it couldn't be saved.
    @discardableResult
    static func add(_ url: String, refresh: Bool = false) -> Bool {
        var links = all()
        guard !links.contains(where: { $0.url == url }) else { return true }
        links.append(PendingLink(url: url, refresh: refresh, addedAt: .now))
        return save(links)
    }

    static func remove(_ url: String) {
        save(all().filter { $0.url != url })
    }

    @discardableResult
    private static func save(_ links: [PendingLink]) -> Bool {
        guard !links.isEmpty else {
            let status = SecItemDelete(baseQuery as CFDictionary)
            return status == errSecSuccess || status == errSecItemNotFound
        }
        guard let data = try? JSONEncoder().encode(links) else { return false }
        let update = SecItemUpdate(baseQuery as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        if update == errSecSuccess { return true }
        guard update == errSecItemNotFound else { return false }
        var item = baseQuery
        item[kSecValueData as String] = data
        // Readable whenever the phone has been unlocked once since it started, so the app can
        // send the links even if it's woken while the screen is locked.
        item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        return SecItemAdd(item as CFDictionary, nil) == errSecSuccess
    }

    private static var baseQuery: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: service,
         kSecAttrAccount as String: account]
    }
}
