import SwiftUI

@main
struct IrohSFTPApp: App {
    var body: some Scene {
        WindowGroup { ConnectionList() }
    }
}

@MainActor @Observable
final class Model {
    var connections = Store.load()
    var error: String?

    func save() {
        let connections = connections
        Task {
            do { try await Store.save(connections) } catch { self.error = error.localizedDescription }
        }
    }

    func update(_ c: Connection) {
        guard let i = connections.firstIndex(where: { $0.id == c.id }), connections[i] != c else { return }
        connections[i] = c
        do { try Store.write(connections) } catch { self.error = error.localizedDescription }
    }

    func add() -> Connection {
        let c = Connection()
        do { try Keys.generate(c.id, c.keyType) } catch { self.error = error.localizedDescription }
        connections.append(c)
        save()
        return c
    }
}

struct ConnectionList: View {
    @State private var model = Model()
    @State private var path: [Connection.ID] = []

    var body: some View {
        NavigationStack(path: $path) {
            List {
                ForEach(model.connections) { c in
                    NavigationLink(value: c.id) {
                        VStack(alignment: .leading) {
                            Text(c.title)
                            Text(c.user.isEmpty ? c.endpointID : "\(c.user)@\(c.endpointID)")
                                .font(.caption.monospaced()).foregroundStyle(.secondary).lineLimit(1)
                        }
                    }
                }
                .onDelete { model.connections.remove(atOffsets: $0); model.save() }
            }
            .overlay {
                if model.connections.isEmpty {
                    ContentUnavailableView(
                        "No Connections", systemImage: "externaldrive.connected.to.line.below",
                        description: Text("Add an iroh-ssh server to browse it in the Files app."))
                }
            }
            .navigationTitle("iroh sftp")
            .toolbar {
                Button("Add", systemImage: "plus") { path.append(model.add().id) }
            }
            .navigationDestination(for: Connection.ID.self) { id in
                if let c = model.connections.first(where: { $0.id == id }) { ConnectionEditor(model: model, c: c) }
            }
            .alert(
                "Error", isPresented: .init(get: { model.error != nil }, set: { if !$0 { model.error = nil } })
            ) {} message: {
                Text(model.error ?? "")
            }
        }
    }
}

struct ConnectionEditor: View {
    let model: Model
    @State var c: Connection
    @State private var publicKey: String?
    @State private var status: String?
    @State private var testing = false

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
                Picker("Type", selection: $c.keyType) {
                    ForEach(KeyType.allCases, id: \.self) { Text($0.label) }
                }
                .onChange(of: c.keyType) { generateKey() }
                if let publicKey {
                    Text(publicKey).font(.caption.monospaced()).textSelection(.enabled)
                    ShareLink(item: publicKey)
                    Button("Copy Public Key", systemImage: "doc.on.doc") { UIPasteboard.general.string = publicKey }
                }
                Button("Generate New Key", systemImage: "key", role: .destructive) { generateKey() }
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
        }
        .navigationTitle(c.title)
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { publicKey = Keys.publicKey(c) }
        .onChange(of: c) { model.update(c) }
        .onDisappear { model.save() }
    }

    private func generateKey() {
        do {
            try Keys.generate(c.id, c.keyType)
            publicKey = Keys.publicKey(c)
        } catch {
            status = error.localizedDescription
        }
    }

    private func test() {
        testing = true
        status = nil
        let c = c
        Task {
            do {
                let start = ContinuousClock.now
                let sftp = try await c.connect()
                defer { Task { await sftp.close() } }
                let dir = try await sftp.realpath(c.directory)
                let count = try await sftp.list(dir).count
                self.c.hostKey = sftp.hostKey
                status = "Connected in \((ContinuousClock.now - start).formatted(.units(allowed: [.seconds, .milliseconds]))). \(dir) has \(count) items."
            } catch {
                status = "Failed: \(error.localizedDescription)"
            }
            testing = false
        }
    }
}
