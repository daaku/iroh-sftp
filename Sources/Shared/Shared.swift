import FileProvider
import Foundation
import Security

/// An ssh-mldsa44-ed25519 key kept in the keychain under its id, shared by any number of connections.
struct SSHKey: Codable, Identifiable, Hashable, Sendable {
    var id = UUID()
    var name: String
}

struct Connection: Codable, Identifiable, Hashable, Sendable {
    var id = UUID()
    var name = ""
    var endpointID = ""
    var user = ""
    var directory = ""
    var relays: [String] = []
    var relayToken = ""
    var keyID: UUID?
    var hostKey: String?

    var title: String { name.isEmpty ? (endpointID.isEmpty ? "New Connection" : String(endpointID.prefix(10))) : name }

    var domain: NSFileProviderDomain {
        NSFileProviderDomain(
            identifier: .init(id.uuidString), displayName: title, pathRelativeToDocumentStorage: id.uuidString)
    }

    func connect(_ key: SSHKey) async throws -> Session {
        try await Session.connect(
            config: SessionConfig(
                endpointId: endpointID, relays: relays, relayToken: relayToken, user: user,
                privateKey: Keys.privateKey(key), hostKey: hostKey))
    }
}

extension Connection {
    /// Missing fields take their defaults, so hand-written or older exports still import.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = Connection()
        id = try c.decodeIfPresent(UUID.self, forKey: .id) ?? d.id
        name = try c.decodeIfPresent(String.self, forKey: .name) ?? d.name
        endpointID = try c.decodeIfPresent(String.self, forKey: .endpointID) ?? d.endpointID
        user = try c.decodeIfPresent(String.self, forKey: .user) ?? d.user
        directory = try c.decodeIfPresent(String.self, forKey: .directory) ?? d.directory
        relays = try c.decodeIfPresent([String].self, forKey: .relays) ?? d.relays
        relayToken = try c.decodeIfPresent(String.self, forKey: .relayToken) ?? d.relayToken
        keyID = try c.decodeIfPresent(UUID.self, forKey: .keyID)
        hostKey = try c.decodeIfPresent(String.self, forKey: .hostKey)
    }
}

struct Config: Codable, Sendable {
    var keys: [SSHKey] = []
    var connections: [Connection] = []

    func key(for c: Connection) throws -> SSHKey {
        guard let key = keys.first(where: { $0.id == c.keyID }) else { throw SftpError.Failure(message: "no key selected") }
        return key
    }
}

enum Store {
    static let group = Bundle.main.object(forInfoDictionaryKey: "AppGroup") as! String
    static var url: URL {
        FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: group)!.appending(path: "config.json")
    }

    static func load() -> Config {
        (try? JSONDecoder().decode(Config.self, from: Data(contentsOf: url))) ?? Config()
    }

    static func write(_ config: Config) throws {
        try JSONEncoder().encode(config).write(to: url, options: .atomic)
    }

    /// Saves the config and makes the Files app show exactly its connections as locations.
    static func save(_ config: Config) async throws {
        try write(config)
        let wanted = Dictionary(uniqueKeysWithValues: config.connections.map { ($0.id.uuidString, $0.domain) })
        var existing: Set<String> = []
        for domain in try await NSFileProviderManager.domains() {
            let id = domain.identifier.rawValue
            if let want = wanted[id], want.displayName == domain.displayName {
                existing.insert(id)
                continue
            }
            // Adding a domain again keeps its old name, so a renamed one is removed first.
            try await NSFileProviderManager.remove(domain)
        }
        for (id, domain) in wanted where !existing.contains(id) { try await NSFileProviderManager.add(domain) }
    }
}

/// Files the extension keeps on the device: downloads, at their server path under each domain's
/// storage, and interrupted downloads waiting to resume. Saved files not yet uploaded are kept apart.
enum Cache {
    static var group: URL { Store.url.deletingLastPathComponent() }
    static var storage: URL { NSFileProviderManager.default.documentStorageURL }
    static var partials: URL { group.appending(path: "Partial") }

    static func uploads(_ domain: String) -> URL { group.appending(path: "uploads-\(domain).json") }

    /// Bytes on disk, apart from saved files not yet uploaded.
    static func size() -> Int64 {
        let keep = pending()
        return files().reduce(0) { total, url in
            guard !keep.contains(url.resolvingSymlinksInPath().path),
                let size = try? url.resourceValues(forKeys: [.totalFileAllocatedSizeKey]).totalFileAllocatedSize
            else { return total }
            return total + Int64(size)
        }
    }

    /// Removes everything but saved files not yet uploaded: they download again when next opened.
    static func clear() {
        let keep = pending()
        for url in files() where !keep.contains(url.resolvingSymlinksInPath().path) {
            try? FileManager.default.removeItem(at: url)
        }
        try? FileManager.default.removeItem(at: partials)
    }

    private static func files() -> [URL] {
        [storage, partials].flatMap { dir in
            (FileManager.default.enumerator(at: dir, includingPropertiesForKeys: [.isRegularFileKey])?.allObjects
                as? [URL] ?? []).filter { (try? $0.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true }
        }
    }

    private static func pending() -> Set<String> {
        let lists = (try? FileManager.default.contentsOfDirectory(at: group, includingPropertiesForKeys: nil)) ?? []
        return Set(
            lists.filter { $0.lastPathComponent.hasPrefix("uploads-") }.flatMap { list in
                let domain = list.deletingPathExtension().lastPathComponent.dropFirst("uploads-".count)
                let paths = (try? JSONDecoder().decode([String].self, from: Data(contentsOf: list))) ?? []
                return paths.map {
                    storage.appending(path: String(domain)).appending(path: String($0.dropFirst()))
                        .resolvingSymlinksInPath().path
                }
            })
    }
}

/// Private keys live in the keychain shared through the app group, in OpenSSH format.
enum Keys {
    static func generate(_ name: String) throws -> SSHKey {
        let key = SSHKey(name: name)
        var query = query(key.id)
        query[kSecValueData] = Data(try generateSshKey().utf8)
        query[kSecAttrAccessible] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        try check(SecItemAdd(query as CFDictionary, nil))
        return key
    }

    static func privateKey(_ key: SSHKey) throws -> String {
        var query = query(key.id)
        query[kSecReturnData] = true
        var result: CFTypeRef?
        try check(SecItemCopyMatching(query as CFDictionary, &result))
        return String(decoding: result as! Data, as: UTF8.self)
    }

    /// The public key in authorized_keys format, commented with the key's name.
    static func publicKey(_ key: SSHKey) -> String? {
        let comment = key.name.filter { !$0.isWhitespace }
        return try? sshPublicKey(privateKey: privateKey(key), comment: comment.isEmpty ? "iroh-sftp" : comment)
    }

    static func delete(_ key: SSHKey) {
        SecItemDelete(query(key.id) as CFDictionary)
    }

    private static func query(_ id: UUID) -> [CFString: Any] {
        [
            kSecClass: kSecClassGenericPassword, kSecAttrService: "ssh-key", kSecAttrAccount: id.uuidString,
            kSecAttrAccessGroup: Store.group, kSecUseDataProtectionKeychain: true,
        ]
    }

    private static func check(_ status: OSStatus) throws {
        guard status == errSecSuccess else {
            throw SftpError.Failure(message: SecCopyErrorMessageString(status, nil) as String? ?? "keychain error \(status)")
        }
    }
}

extension SftpError: LocalizedError {
    public var errorDescription: String? {
        switch self {
        case .NoSuchFile(let m), .PermissionDenied(let m), .Failure(let m), .Connection(let m): m
        }
    }
}

extension Attrs {
    var modified: Date? { mtime.map { Date(timeIntervalSince1970: TimeInterval($0)) } }
}

extension Session {
    /// Whether the selected path goes straight to the server rather than through a relay.
    var isDirect: Bool { paths().contains { $0.selected && $0.direct } }

    /// One line per network path, the selected one first.
    var pathSummary: [String] {
        paths().map { "\($0.selected ? "●" : "○") \($0.direct ? "direct" : "relay") \($0.addr), \($0.rttMs) ms" }
    }
}

func join(_ dir: String, _ name: String) -> String {
    dir.hasSuffix("/") ? dir + name : dir + "/" + name
}
