@preconcurrency import FileProvider
import UniformTypeIdentifiers

/// Serves one connection's files, always straight from the server: listings are never cached,
/// and file contents are downloaded when opened and uploaded when saved.
final class FileProviderExtension: NSFileProviderExtension, @unchecked Sendable {
    private let remote = Remote()

    private var storage: URL {
        let manager = domain.flatMap { NSFileProviderManager(for: $0) } ?? .default
        return manager.documentStorageURL.appending(path: domain?.pathRelativeToDocumentStorage ?? "")
            .resolvingSymlinksInPath()
    }

    private func run<T: Sendable>(_ body: @escaping @Sendable (SFTPClient, String) async throws -> T) async throws -> T {
        do {
            return try await remote.run(domain?.identifier.rawValue ?? "", body)
        } catch let error as SFTPError {
            throw switch error.code {
            case SFTPError.noSuchFile: NSFileProviderError(.noSuchItem)
            case SFTPError.permissionDenied: CocoaError(.fileWriteNoPermission)
            default: error
            }
        } catch is SSHError {
            throw NSFileProviderError(.serverUnreachable)
        }
    }

    private func path(_ id: NSFileProviderItemIdentifier) async throws -> String {
        id == .rootContainer ? try await run { $1 } : id.rawValue
    }

    private func item(_ id: NSFileProviderItemIdentifier) async throws -> Item {
        try await run { sftp, root in
            let path = id == .rootContainer ? root : id.rawValue
            return Item(path: path, root: root, attrs: try await sftp.stat(path))
        }
    }

    // MARK: items and urls

    override func item(for identifier: NSFileProviderItemIdentifier) throws -> NSFileProviderItem {
        try blocking { try await self.item(identifier) }
    }

    /// Downloaded files are kept at their server path under the domain's storage.
    override func urlForItem(withPersistentIdentifier identifier: NSFileProviderItemIdentifier) -> URL? {
        identifier == .rootContainer ? storage : storage.appending(path: String(identifier.rawValue.dropFirst()))
    }

    override func persistentIdentifierForItem(at url: URL) -> NSFileProviderItemIdentifier? {
        let base = storage.pathComponents
        let parts = url.resolvingSymlinksInPath().pathComponents
        guard parts.starts(with: base) else { return nil }
        let rest = parts.dropFirst(base.count)
        return rest.isEmpty ? .rootContainer : .init("/" + rest.joined(separator: "/"))
    }

    override func providePlaceholder(at url: URL) async throws {
        guard let id = persistentIdentifierForItem(at: url) else { throw NSFileProviderError(.noSuchItem) }
        let item = try await item(id)
        let placeholder = NSFileProviderManager.placeholderURL(for: url)
        try FileManager.default.createDirectory(
            at: placeholder.deletingLastPathComponent(), withIntermediateDirectories: true)
        try NSFileProviderManager.writePlaceholder(at: placeholder, withMetadata: item)
    }

    override func startProvidingItem(at url: URL) async throws {
        guard let id = persistentIdentifierForItem(at: url) else { throw NSFileProviderError(.noSuchItem) }
        let path = id.rawValue
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try await run { sftp, _ in
            let attrs = try await sftp.stat(path)
            if attrs.isDir {
                return try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            }
            let local = try? FileManager.default.attributesOfItem(atPath: url.path)
            if let local, (local[.size] as? NSNumber)?.uint64Value == attrs.size,
                (local[.modificationDate] as? Date) == attrs.modified
            {
                return
            }
            let temp = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: temp) }
            try await sftp.download(path, to: temp)
            if let modified = attrs.modified {
                try FileManager.default.setAttributes([.modificationDate: modified], ofItemAtPath: temp.path)
            }
            _ = try FileManager.default.replaceItemAt(url, withItemAt: temp)
        }
    }

    override func itemChanged(at url: URL) {
        guard let id = persistentIdentifierForItem(at: url) else { return }
        Task {
            try? await run { sftp, _ in
                try await sftp.upload(url, to: id.rawValue)
                if let modified = try await sftp.stat(id.rawValue).modified {
                    try? FileManager.default.setAttributes([.modificationDate: modified], ofItemAtPath: url.path)
                }
            }
        }
    }

    override func stopProvidingItem(at url: URL) {
        try? FileManager.default.removeItem(at: url)
        Task { try? await providePlaceholder(at: url) }
    }

    // MARK: actions

    override func createDirectory(
        withName directoryName: String, inParentItemIdentifier parentItemIdentifier: NSFileProviderItemIdentifier
    ) async throws -> NSFileProviderItem {
        let path = join(try await path(parentItemIdentifier), directoryName)
        try await run { sftp, _ in try await sftp.mkdir(path) }
        return try await item(.init(path))
    }

    override func importDocument(
        at fileURL: URL, toParentItemIdentifier parentItemIdentifier: NSFileProviderItemIdentifier
    ) async throws -> NSFileProviderItem {
        let path = join(try await path(parentItemIdentifier), fileURL.lastPathComponent)
        let scoped = fileURL.startAccessingSecurityScopedResource()
        defer { if scoped { fileURL.stopAccessingSecurityScopedResource() } }
        try await run { sftp, _ in try await sftp.upload(fileURL, to: path) }
        return try await item(.init(path))
    }

    override func renameItem(
        withIdentifier itemIdentifier: NSFileProviderItemIdentifier, toName itemName: String
    ) async throws -> NSFileProviderItem {
        let from = itemIdentifier.rawValue
        return try await move(from, to: join((from as NSString).deletingLastPathComponent, itemName))
    }

    override func reparentItem(
        withIdentifier itemIdentifier: NSFileProviderItemIdentifier,
        toParentItemWithIdentifier parentItemIdentifier: NSFileProviderItemIdentifier, newName: String?
    ) async throws -> NSFileProviderItem {
        let from = itemIdentifier.rawValue
        let name = newName ?? (from as NSString).lastPathComponent
        return try await move(from, to: join(try await path(parentItemIdentifier), name))
    }

    override func deleteItem(withIdentifier itemIdentifier: NSFileProviderItemIdentifier) async throws {
        let path = itemIdentifier.rawValue
        try await run { sftp, _ in try await sftp.removeAll(path) }
        if let url = urlForItem(withPersistentIdentifier: itemIdentifier) { try? FileManager.default.removeItem(at: url) }
    }

    /// Items are identified by path, so a move gives the item a new identifier.
    private func move(_ from: String, to: String) async throws -> NSFileProviderItem {
        try await run { sftp, _ in try await sftp.rename(from, to: to) }
        if let old = urlForItem(withPersistentIdentifier: .init(from)),
            let new = urlForItem(withPersistentIdentifier: .init(to)),
            FileManager.default.fileExists(atPath: old.path)
        {
            try? FileManager.default.createDirectory(
                at: new.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? FileManager.default.moveItem(at: old, to: new)
        }
        return try await item(.init(to))
    }

    // MARK: enumeration

    override func enumerator(for containerItemIdentifier: NSFileProviderItemIdentifier) throws
        -> NSFileProviderEnumerator
    {
        Enumerator(container: containerItemIdentifier, ext: self)
    }

    fileprivate func list(_ container: NSFileProviderItemIdentifier) async throws -> [Item] {
        try await run { sftp, root in
            let dir = container == .rootContainer ? root : container.rawValue
            return try await sftp.list(dir).map { Item(path: join(dir, $0.name), root: root, attrs: $0.attrs) }
        }
    }
}

/// Lists a directory afresh every time, and asks for that again whenever changes are requested.
final class Enumerator: NSObject, NSFileProviderEnumerator, @unchecked Sendable {
    let container: NSFileProviderItemIdentifier
    let ext: FileProviderExtension

    init(container: NSFileProviderItemIdentifier, ext: FileProviderExtension) {
        self.container = container
        self.ext = ext
    }

    func invalidate() {}

    func enumerateItems(for observer: NSFileProviderEnumerationObserver, startingAt page: NSFileProviderPage) {
        guard container != .workingSet else { return observer.finishEnumerating(upTo: nil) }
        nonisolated(unsafe) let observer = observer
        Task {
            do {
                observer.didEnumerate(try await ext.list(container))
                observer.finishEnumerating(upTo: nil)
            } catch {
                observer.finishEnumeratingWithError(error)
            }
        }
    }

    func enumerateChanges(for observer: NSFileProviderChangeObserver, from anchor: NSFileProviderSyncAnchor) {
        observer.finishEnumeratingWithError(NSFileProviderError(.syncAnchorExpired))
    }

    func currentSyncAnchor() async -> NSFileProviderSyncAnchor? {
        NSFileProviderSyncAnchor(Data(Date.now.ISO8601Format().utf8))
    }
}

final class Item: NSObject, NSFileProviderItem, @unchecked Sendable {
    let itemIdentifier: NSFileProviderItemIdentifier
    let parentItemIdentifier: NSFileProviderItemIdentifier
    let filename: String
    let attrs: SFTPAttrs

    init(path: String, root: String, attrs: SFTPAttrs) {
        let parent = (path as NSString).deletingLastPathComponent
        itemIdentifier = path == root ? .rootContainer : .init(path)
        parentItemIdentifier = parent == root || path == root ? .rootContainer : .init(parent)
        filename = (path as NSString).lastPathComponent
        self.attrs = attrs
    }

    var contentType: UTType {
        attrs.isDir ? .folder : UTType(filenameExtension: (filename as NSString).pathExtension) ?? .data
    }
    var documentSize: NSNumber? { attrs.isDir ? nil : attrs.size.map { NSNumber(value: $0) } }
    var contentModificationDate: Date? { attrs.modified }
    var capabilities: NSFileProviderItemCapabilities {
        attrs.isDir
            ? [.allowsContentEnumerating, .allowsAddingSubItems, .allowsRenaming, .allowsReparenting, .allowsDeleting]
            : [.allowsReading, .allowsWriting, .allowsRenaming, .allowsReparenting, .allowsDeleting]
    }
}

/// One sftp session per domain, opened on first use and reopened once it drops.
actor Remote {
    private var session: Task<(SFTPClient, String), Error>?

    func run<T: Sendable>(_ id: String, _ body: @Sendable (SFTPClient, String) async throws -> T) async throws -> T {
        let (sftp, root) = try await connect(id)
        do {
            return try await body(sftp, root)
        } catch where !sftp.isActive {
            let (sftp, root) = try await connect(id)
            return try await body(sftp, root)
        }
    }

    private func connect(_ id: String) async throws -> (SFTPClient, String) {
        if let session, let result = try? await session.value, result.0.isActive { return result }
        let task = Task {
            let config = Store.load()
            guard let c = config.connections.first(where: { $0.id.uuidString == id }) else {
                throw NSFileProviderError(.noSuchItem)
            }
            let sftp = try await c.connect(config.key(for: c)).sftp
            return (sftp, try await sftp.realpath(c.directory))
        }
        session = task
        return try await task.value
    }
}

/// For the few synchronous File Provider methods that need the server.
private func blocking<T: Sendable>(_ body: @escaping @Sendable () async throws -> T) throws -> T {
    let box = Box<T>()
    let done = DispatchSemaphore(value: 0)
    Task {
        do { box.result = .success(try await body()) } catch { box.result = .failure(error) }
        done.signal()
    }
    done.wait()
    return try box.result!.get()
}

private final class Box<T>: @unchecked Sendable { var result: Result<T, Error>? }
