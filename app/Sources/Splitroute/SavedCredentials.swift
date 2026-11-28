import Foundation
import Security

/// Saved tunnel credentials, one entry per tunnel row ID (stable across renames, never reused). The app reads them and
/// sends them to the service with the snapshot; the service keeps them in memory only.
///
/// For now they are 0600 files beside the tunnel's profile (`tunnels/<id>/credentials.json`), so removing a tunnel's files
/// removes them too. The Keychain code below is kept, off: an ad-hoc signed app has a new signature with every build, and
/// macOS then asks the user again for every item. It goes back on (`useKeychain`) when the app is signed with a developer
/// ID, the same step that turns the service into a Network Extension (see CLAUDE.md, "Planned").
///
/// Each item is read once per run and the answer kept in memory, a "not found" included: the snapshot, the rows and the
/// sheets ask often, and with the Keychain on every read of an item this build isn't allowed on is a prompt.
enum SavedCredentials {
    /// Flip when the app has a stable code signature. Moving saved files into the Keychain then is a one-time step.
    static let useKeychain = false
    private static let service = "io.github.aliraghebi.splitroute.tunnel"
    private static let lock = NSLock()
    /// Guarded by `lock`.
    nonisolated(unsafe) private static var cache: [Int64: TunnelSecrets?] = [:]

    private static func query(_ id: Int64) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service, kSecAttrAccount as String: String(id)]
    }

    static func file(_ id: Int64, in files: AppFiles = .standard) -> URL {
        files.root.appendingPathComponent("tunnels").appendingPathComponent(String(id)).appendingPathComponent("credentials.json")
    }

    static func load(_ id: Int64) -> TunnelSecrets? {
        lock.lock()
        defer { lock.unlock() }
        if let hit = cache[id] { return hit }
        let s = read(id)
        cache[id] = .some(s)
        return s
    }

    private static func read(_ id: Int64) -> TunnelSecrets? {
        if !useKeychain {
            guard let d = try? Data(contentsOf: file(id)) else { return nil }
            return try? JSONDecoder().decode(TunnelSecrets.self, from: d)
        }
        var q = query(id)
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var out: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess, let data = out as? Data else { return nil }
        return try? JSONDecoder().decode(TunnelSecrets.self, from: data)
    }

    @discardableResult
    static func save(_ id: Int64, _ s: TunnelSecrets) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard let data = try? JSONEncoder().encode(s) else { return false }
        if !useKeychain {
            let ok = (try? AppFiles.standard.writePrivate(data, to: file(id))) != nil
            if ok { cache[id] = .some(s) }
            return ok
        }
        let update = [kSecValueData as String: data]
        var ok = SecItemUpdate(query(id) as CFDictionary, update as CFDictionary) == errSecSuccess
        if !ok {
            var add = query(id)
            add[kSecValueData as String] = data
            add[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlocked
            ok = SecItemAdd(add as CFDictionary, nil) == errSecSuccess
        }
        if ok { cache[id] = .some(s) } // what the user just typed needs no read back
        return ok
    }

    /// Forgets a tunnel's credentials. Removing the tunnel's files does it on disk; this also clears the cache (and the
    /// Keychain item, when it is used).
    static func delete(_ id: Int64) {
        lock.lock()
        defer { lock.unlock() }
        if useKeychain { SecItemDelete(query(id) as CFDictionary) } else { try? FileManager.default.removeItem(at: file(id)) }
        cache[id] = .some(nil)
    }

    /// Versions before 0.11 kept credentials by tunnel name (`credentials/<sha256 of the name>.json`). Moves each to its
    /// tunnel's folder; a file whose tunnel is gone is deleted. Safe to run on every launch: it does nothing once the old
    /// folder is empty.
    static func migrateNamedFiles(_ tunnels: [StoreTunnel], files: AppFiles = .standard) {
        let fm = FileManager.default
        let old = files.root.appendingPathComponent("credentials")
        guard fm.fileExists(atPath: old.path) else { return }
        var failed = false
        for t in tunnels {
            let named = old.appendingPathComponent(AppFiles.sha256(Data(t.name.utf8)) + ".json")
            guard let data = try? Data(contentsOf: named) else { continue }
            let dest = file(t.id, in: files)
            if !fm.fileExists(atPath: dest.path) { try? files.writePrivate(data, to: dest) }
            if fm.fileExists(atPath: dest.path) { try? fm.removeItem(at: named) } else { failed = true }
        }
        // What is left belongs to no tunnel (removed, or renamed by an older build that didn't move it): it can't be used.
        // Kept while a move failed, so the next launch tries again instead of losing what the person saved.
        if !failed {
            for f in (try? fm.contentsOfDirectory(at: old, includingPropertiesForKeys: nil)) ?? [] { try? fm.removeItem(at: f) }
            try? fm.removeItem(at: old)
        }
        lock.lock()
        cache = [:]
        lock.unlock()
    }
}
