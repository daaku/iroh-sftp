import SwiftUI
import UniformTypeIdentifiers

@main
struct IrohSFTPApp: App {
    var body: some Scene {
        WindowGroup { Root() }
    }
}

@MainActor @Observable
final class Model {
    var config = Store.load()
    var error: String?

    init() {
        // First launch: create the default key and drop any Files locations left from older versions.
        if config.keys.isEmpty {
            _ = newKey("Default", .p384)
            save()
        }
    }

    /// Saves and updates the Files locations, for changes that affect them.
    func save() {
        let config = config
        Task {
            do { try await Store.save(config) } catch { self.error = error.localizedDescription }
        }
    }

    private func write() {
        do { try Store.write(config) } catch { self.error = error.localizedDescription }
    }

    func update(_ c: Connection) {
        guard let i = config.connections.firstIndex(where: { $0.id == c.id }), config.connections[i] != c else { return }
        config.connections[i] = c
        write()
    }

    func update(_ k: SSHKey) {
        guard let i = config.keys.firstIndex(where: { $0.id == k.id }), config.keys[i] != k else { return }
        config.keys[i] = k
        write()
    }

    /// The key new and imported connections use.
    var defaultKey: SSHKey? { config.keys.first { $0.name == "Default" } ?? config.keys.first }

    func addConnection() -> Connection {
        var c = Connection()
        c.keyID = defaultKey?.id
        config.connections.append(c)
        save()
        return c
    }

    /// The connections as JSON, without their keys.
    func exportJSON() -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return (try? encoder.encode(config.connections.map { var c = $0; c.keyID = nil; return c })) ?? Data()
    }

    /// Adds the connections in a JSON export, using the default key. Ones already here are skipped.
    func importJSON(_ url: URL) {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        do {
            let existing = Set(config.connections.map(\.id))
            for var c in try JSONDecoder().decode([Connection].self, from: Data(contentsOf: url))
            where !existing.contains(c.id) {
                c.keyID = defaultKey?.id
                config.connections.append(c)
            }
            save()
        } catch {
            self.error = "Import failed: \(error.localizedDescription)"
        }
    }

    func newKey(_ name: String, _ type: KeyType) -> SSHKey? {
        do {
            let key = try Keys.generate(name, type)
            config.keys.append(key)
            write()
            return key
        } catch {
            self.error = error.localizedDescription
            return nil
        }
    }

    func users(of key: SSHKey) -> [Connection] {
        config.connections.filter { $0.keyID == key.id }
    }

    func delete(_ key: SSHKey) {
        Keys.delete(key)
        config.keys.removeAll { $0.id == key.id }
        write()
    }
}

enum Route: Hashable {
    case connection(UUID), keys, key(UUID)
}

struct Root: View {
    @State private var model = Model()
    @State private var path: [Route] = []
    @State private var importing = false

    var body: some View {
        NavigationStack(path: $path) {
            List {
                Section("Connections") {
                    ForEach(model.config.connections) { c in
                        NavigationLink(value: Route.connection(c.id)) {
                            VStack(alignment: .leading) {
                                Text(c.title)
                                Text(c.user.isEmpty ? c.endpointID : "\(c.user)@\(c.endpointID)")
                                    .font(.caption.monospaced()).foregroundStyle(.secondary).lineLimit(1)
                            }
                        }
                    }
                    .onDelete { model.config.connections.remove(atOffsets: $0); model.save() }
                    if model.config.connections.isEmpty {
                        Text("Add an iroh-ssh server to browse it in the Files app.").foregroundStyle(.secondary)
                    }
                }
                Section {
                    NavigationLink(value: Route.keys) { Label("Keys", systemImage: "key") }
                }
            }
            .navigationTitle("iroh sftp")
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Menu("More", systemImage: "ellipsis.circle") {
                        Button("Import Connections…", systemImage: "square.and.arrow.down") { importing = true }
                        ShareLink(
                            item: ConnectionsFile(data: model.exportJSON()),
                            preview: SharePreview("iroh sftp connections")
                        ) {
                            Label("Export Connections…", systemImage: "square.and.arrow.up")
                        }
                    }
                }
                ToolbarItem {
                    Button("Add", systemImage: "plus") { path.append(.connection(model.addConnection().id)) }
                }
            }
            .fileImporter(isPresented: $importing, allowedContentTypes: [.json]) { result in
                switch result {
                case .success(let url): model.importJSON(url)
                case .failure(let error): model.error = error.localizedDescription
                }
            }
            .navigationDestination(for: Route.self) { route in
                switch route {
                case .connection(let id):
                    if let c = model.config.connections.first(where: { $0.id == id }) {
                        ConnectionEditor(model: model, c: c)
                    }
                case .keys:
                    KeyList(model: model, path: $path)
                case .key(let id):
                    if let k = model.config.keys.first(where: { $0.id == id }) { KeyEditor(model: model, k: k) }
                }
            }
            .alert(
                "Error", isPresented: .init(get: { model.error != nil }, set: { if !$0 { model.error = nil } })
            ) {} message: {
                Text(model.error ?? "")
            }
        }
    }
}

/// An export of the connections, shared as a JSON file.
struct ConnectionsFile: Transferable {
    let data: Data

    static var transferRepresentation: some TransferRepresentation {
        DataRepresentation(exportedContentType: .json) { $0.data }.suggestedFileName("iroh-sftp.json")
    }
}

struct ConnectionEditor: View {
    let model: Model
    @State var c: Connection
    @State private var status: String?
    @State private var testing = false
    @State private var paths: [String] = []
    @State private var direct: Bool?
    @State private var watch: Task<Void, Never>?

    var body: some View {
        Form {
            Section("Server") {
                TextField("Name", text: $c.name)
                TextField("Endpoint ID", text: $c.endpointID, axis: .vertical).font(.body.monospaced())
                TextField("User", text: $c.user)
                TextField("Directory", text: $c.directory, prompt: Text("Home directory"))
            }
            .textInputAutocapitalization(.never).autocorrectionDisabled()

            Section {
                TextField(
                    "https://relay.example.com",
                    text: .init(
                        get: { c.relays.joined(separator: "\n") },
                        set: { c.relays = $0.split(separator: "\n", omittingEmptySubsequences: false).map(String.init) }),
                    axis: .vertical)
                SecureField("Relay Token", text: $c.relayToken)
            } header: {
                Text("Relays")
            } footer: {
                Text("One URL per line. Leave empty for the default relays.")
            }
            .textInputAutocapitalization(.never).autocorrectionDisabled()

            Section {
                Picker("Key", selection: $c.keyID) {
                    if c.keyID == nil { Text("None").tag(UUID?.none) }
                    ForEach(model.config.keys) { Text($0.name).tag(Optional($0.id)) }
                }
                if let key = try? model.config.key(for: c) { PublicKeyRows(key: key) }
                Menu("Generate Key for This Connection", systemImage: "key") {
                    ForEach(KeyType.allCases, id: \.self) { type in
                        Button(type.label) { if let key = model.newKey(c.title, type) { c.keyID = key.id } }
                    }
                }
            } header: {
                Text("Key")
            } footer: {
                Text("Add the public key to ~/.ssh/authorized_keys on the server.")
            }

            Section("Host Key") {
                if let hostKey = c.hostKey {
                    Text(hostKey).font(.caption.monospaced()).textSelection(.enabled)
                    Button("Forget Host Key", role: .destructive) { c.hostKey = nil }
                } else {
                    Text("Trusted on the first successful test.").foregroundStyle(.secondary)
                }
            }

            Section {
                Button(testing ? "Testing…" : "Test Connection") { test() }.disabled(testing)
                if let status { Text(status).textSelection(.enabled) }
            }

            if let direct {
                Section {
                    LabeledContent("Connection", value: direct ? "Direct" : "Relayed")
                    ForEach(paths, id: \.self) { Text($0).font(.caption.monospaced()) }
                } header: {
                    Text("iroh")
                } footer: {
                    Text("Watched for 30 seconds after a test, as a direct path can take a few seconds to set up.")
                }
            }
        }
        .navigationTitle(c.title)
        .navigationBarTitleDisplayMode(.inline)
        .onChange(of: c) { model.update(c) }
        .onDisappear {
            watch?.cancel()
            model.save()
        }
    }

    private func test() {
        watch?.cancel()
        testing = true
        status = nil
        direct = nil
        let c = c
        let key = try? model.config.key(for: c)
        watch = Task {
            defer { testing = false }
            do {
                guard let key else { throw SSHError("no key selected") }
                let start = ContinuousClock.now
                let (sftp, iroh) = try await c.connect(key)
                do {
                    let dir = try await sftp.realpath(c.directory)
                    let count = try await sftp.list(dir).count
                    self.c.hostKey = sftp.hostKey
                    let time = (ContinuousClock.now - start).formatted(.units(allowed: [.seconds, .milliseconds]))
                    status = "Connected in \(time). \(dir) has \(count) items."
                } catch {
                    status = "Failed: \(error.localizedDescription)"
                }
                testing = false
                for _ in 0..<30 where !Task.isCancelled {
                    paths = iroh.pathSummary
                    direct = iroh.isDirect
                    try? await Task.sleep(for: .seconds(1))
                }
                await sftp.close()
            } catch {
                status = "Failed: \(error.localizedDescription)"
            }
        }
    }
}

struct KeyList: View {
    let model: Model
    @Binding var path: [Route]

    var body: some View {
        List {
            Section {
                ForEach(model.config.keys) { key in
                    let users = model.users(of: key).count
                    NavigationLink(value: Route.key(key.id)) {
                        VStack(alignment: .leading) {
                            Text(key.name)
                            Text("\(key.type.label), used by \(users) connection\(users == 1 ? "" : "s")")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    .deleteDisabled(users > 0)
                }
                .onDelete { offsets in
                    for key in offsets.map({ model.config.keys[$0] }) { model.delete(key) }
                }
            } footer: {
                Text("Keys in use by a connection can't be deleted.")
            }
        }
        .navigationTitle("Keys")
        .toolbar {
            Menu("Add", systemImage: "plus") {
                ForEach(KeyType.allCases, id: \.self) { type in
                    Button(type.label) {
                        if let key = model.newKey("Key \(model.config.keys.count + 1)", type) {
                            path.append(.key(key.id))
                        }
                    }
                }
            }
        }
    }
}

struct KeyEditor: View {
    let model: Model
    @State var k: SSHKey

    var body: some View {
        Form {
            Section {
                TextField("Name", text: $k.name)
                LabeledContent("Type", value: k.type.label)
            }
            Section("Public Key") { PublicKeyRows(key: k) }
            let users = model.users(of: k)
            if !users.isEmpty {
                Section("Used By") { ForEach(users) { Text($0.title) } }
            }
        }
        .navigationTitle(k.name.isEmpty ? "Key" : k.name)
        .navigationBarTitleDisplayMode(.inline)
        .onChange(of: k) { model.update(k) }
    }
}

struct PublicKeyRows: View {
    let key: SSHKey

    var body: some View {
        if let publicKey = Keys.publicKey(key) {
            Text(publicKey).font(.caption.monospaced()).textSelection(.enabled)
            ShareLink(item: publicKey)
            Button("Copy Public Key", systemImage: "doc.on.doc") { UIPasteboard.general.string = publicKey }
        } else {
            Text("Missing from the keychain.").foregroundStyle(.secondary)
        }
    }
}
