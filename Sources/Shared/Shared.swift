import CryptoKit
import FileProvider
import Foundation
import IrohLib
import NIOConcurrencyHelpers
import NIOCore
import NIOFoundationCompat
import NIOPosix
import NIOSSH
import Security

enum KeyType: String, Codable, CaseIterable, Sendable {
    case p384, secureEnclave, ed25519

    var label: String {
        switch self {
        case .p384: "P-384"
        case .secureEnclave: "Secure Enclave P-256"
        case .ed25519: "Ed25519"
        }
    }
}

/// A key kept in the keychain under its id, shared by any number of connections.
struct SSHKey: Codable, Identifiable, Hashable, Sendable {
    var id = UUID()
    var name: String
    var type: KeyType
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

    /// Returns the iroh connection too, to see how the server is reached.
    func connect(_ key: SSHKey) async throws -> (sftp: SFTPClient, iroh: IrohLib.Connection) {
        let iroh = NIOLockedValueBox<IrohLib.Connection?>(nil)
        let sftp = try await SFTPClient.connect(
            user: user, key: Keys.privateKey(key), hostKey: hostKey,
            transport: irohTransport { conn in iroh.withLockedValue { $0 = conn } })
        return (sftp, iroh.withLockedValue { $0 }!)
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
        guard let key = keys.first(where: { $0.id == c.keyID }) else { throw SSHError("no key selected") }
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

/// Private keys live in the keychain shared through the app group.
enum Keys {
    static func generate(_ name: String, _ type: KeyType) throws -> SSHKey {
        let key = SSHKey(name: name, type: type)
        let data: Data =
            switch type {
            case .p384: P384.Signing.PrivateKey().rawRepresentation
            case .ed25519: Curve25519.Signing.PrivateKey().rawRepresentation
            case .secureEnclave:
                try SecureEnclave.P256.Signing.PrivateKey(
                    accessControl: SecAccessControlCreateWithFlags(
                        nil, kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly, .privateKeyUsage, nil)!
                ).dataRepresentation
            }
        var query = query(key.id)
        query[kSecValueData] = data
        query[kSecAttrAccessible] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        try check(SecItemAdd(query as CFDictionary, nil))
        return key
    }

    static func privateKey(_ key: SSHKey) throws -> NIOSSHPrivateKey {
        var query = query(key.id)
        query[kSecReturnData] = true
        var result: CFTypeRef?
        try check(SecItemCopyMatching(query as CFDictionary, &result))
        let data = result as! Data
        return switch key.type {
        case .p384: try NIOSSHPrivateKey(p384Key: .init(rawRepresentation: data))
        case .ed25519: try NIOSSHPrivateKey(ed25519Key: .init(rawRepresentation: data))
        case .secureEnclave: try NIOSSHPrivateKey(secureEnclaveP256Key: .init(dataRepresentation: data))
        }
    }

    /// The public key in authorized_keys format, commented with the key's name.
    static func publicKey(_ key: SSHKey) -> String? {
        guard let privateKey = try? privateKey(key) else { return nil }
        let comment = key.name.filter { !$0.isWhitespace }
        return String(openSSHPublicKey: privateKey.publicKey) + " " + (comment.isEmpty ? "iroh-sftp" : comment)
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
            throw SSHError(SecCopyErrorMessageString(status, nil) as String? ?? "keychain error \(status)")
        }
    }
}

// MARK: iroh

extension Connection {
    static let alpn = Data("/iroh/ssh".utf8)

    /// Reaches the server through iroh-ssh, handing NIO one end of a socket pair and
    /// copying the other end to and from an iroh stream.
    func irohTransport(onConnect: @escaping @Sendable (IrohLib.Connection) -> Void) -> Transport {
        let c = self
        return { initializer in
            let relays = c.relays.map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
            var relayMode: RelayMode?
            if !relays.isEmpty {
                let map = RelayMap.empty()
                for url in relays {
                    try map.insert(config: RelayConfig(url: url, authToken: c.relayToken.isEmpty ? nil : c.relayToken))
                }
                relayMode = RelayMode.custom(map: map)
            }
            let endpoint = try await Endpoint.bind(options: EndpointOptions(preset: presetN0(), relayMode: relayMode))
            do {
                let id = try EndpointId.fromString(s: c.endpointID.trimmingCharacters(in: .whitespaces))
                let conn = try await endpoint.connect(
                    addr: EndpointAddr(id: id, relayUrl: nil, addresses: []), alpn: Self.alpn)
                onConnect(conn)
                let stream = try await conn.openBi()

                var fds: [Int32] = [0, 0]
                guard socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0 else { throw SSHError("socketpair failed") }
                let bootstrap = ClientBootstrap(group: MultiThreadedEventLoopGroup.singleton)
                let pipe = try await bootstrap.withConnectedSocket(fds[1]) { ch in
                    ch.eventLoop.makeCompletedFuture {
                        try NIOAsyncChannel<ByteBuffer, ByteBuffer>(wrappingChannelSynchronously: ch)
                    }
                }
                Task {
                    try? await pipe.executeThenClose { inbound, outbound in
                        await withTaskGroup { group in
                            group.addTask {
                                let recv = stream.recv()
                                while let data = try? await recv.read(sizeLimit: 64 * 1024), !data.isEmpty {
                                    guard (try? await outbound.write(ByteBuffer(data: data))) != nil else { break }
                                }
                                outbound.finish()
                            }
                            group.addTask {
                                let send = stream.send()
                                do {
                                    for try await buf in inbound { try await send.writeAll(buf: Data(buffer: buf)) }
                                } catch {}
                                try? await send.finish()
                            }
                        }
                    }
                    try? conn.close(errorCode: 0, reason: Data("done".utf8))
                    try? await endpoint.close()
                }
                do {
                    return try await bootstrap.channelInitializer(initializer).withConnectedSocket(fds[0]).get()
                } catch {
                    close(fds[0])  // ends the copying task above
                    throw error
                }
            } catch {
                try? await endpoint.close()
                throw error
            }
        }
    }
}

extension IrohLib.Connection {
    /// Whether the selected path goes straight to the server rather than through a relay.
    var isDirect: Bool { paths().contains { $0.isSelected && $0.isIp } }

    /// One line per network path, the selected one first.
    var pathSummary: [String] {
        paths().sorted { $0.isSelected && !$1.isSelected }.map {
            "\($0.isSelected ? "●" : "○") \($0.isRelay ? "relay" : "direct") \($0.remoteAddr), \($0.rttMs) ms"
        }
    }
}
