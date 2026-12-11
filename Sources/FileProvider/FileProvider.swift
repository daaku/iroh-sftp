import CryptoKit
@preconcurrency import FileProvider
import UniformTypeIdentifiers
import os

private let log = Logger(subsystem: "iroh-sftp", category: "FileProvider")

/// Serves one connection's files, always straight from the server: listings are never cached,
/// and file contents are downloaded when opened and uploaded when saved.
final class FileProviderExtension: NSFileProviderExtension, @unchecked Sendable {
    private let remote = Remote()
    private let downloads = Downloads()
    private let lock = NSLock()
    private var queue: Uploads?

    override init() {
        _ = clearTemporary
        super.init()
    }

    private var uploads: Uploads {
        lock.withLock {
            if let queue { return queue }
            let id = domain?.identifier.rawValue ?? "default"
            let queue = Uploads(list: Cache.uploads(id))
            self.queue = queue
            return queue
        }
    }

    /// Sends the local copy of `path`, if there still is one.
    private func upload(_ path: String) async throws {
        guard let url = urlForItem(withPersistentIdentifier: .init(path)),
            FileManager.default.fileExists(atPath: url.path)
        else { return }
        try await run { sftp, _ in
            try await sftp.upload(local: url.path, path: path)
            if let modified = try await sftp.stat(path: path).modified {
                try? FileManager.default.setAttributes([.modificationDate: modified], ofItemAtPath: url.path)
            }
        }
    }

    private func flushUploads() {
        let uploads = uploads
        Task { await uploads.flush { [self] in try await self.upload($0) } }
    }

    private var storage: URL {
        let manager = domain.flatMap { NSFileProviderManager(for: $0) } ?? .default
        return manager.documentStorageURL.appending(path: domain?.pathRelativeToDocumentStorage ?? "")
            .resolvingSymlinksInPath()
    }

    private func run<T: Sendable>(_ body: @escaping @Sendable (Session, String) async throws -> T) async throws -> T {
        do {
            return try await remote.run(domain?.identifier.rawValue ?? "", body)
        } catch let error as SftpError {
            throw switch error {
            case .NoSuchFile: NSFileProviderError(.noSuchItem)
            case .PermissionDenied: CocoaError(.fileWriteNoPermission)
            case .Connection: NSFileProviderError(.serverUnreachable)
            case .Failure: error
            }
        }
    }

    private func path(_ id: NSFileProviderItemIdentifier) async throws -> String {
        id == .rootContainer ? try await run { $1 } : id.rawValue
    }

    private func item(_ id: NSFileProviderItemIdentifier) async throws -> Item {
        try await run { sftp, root in
            let path = id == .rootContainer ? root : id.rawValue
            return Item(path: path, root: root, attrs: try await sftp.stat(path: path))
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
        let base = components(storage)
        let parts = components(url)
        guard parts.starts(with: base) else {
            log.error("\(url.path, privacy: .public) is outside \(self.storage.path, privacy: .public)")
            return nil
        }
        let rest = parts.dropFirst(base.count)
        return rest.isEmpty ? .rootContainer : .init("/" + rest.joined(separator: "/"))
    }

    /// Path components without a leading /private: resolving symlinks drops it only from paths that
    /// exist, so a file not yet downloaded came through as /private/var/… and matched nothing.
    private func components(_ url: URL) -> [String] {
        let parts = url.standardizedFileURL.pathComponents
        return parts.count > 1 && parts[1] == "private" ? [parts[0]] + parts.dropFirst(2) : parts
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
        // The local copy has changes the server doesn't have yet.
        if await uploads.isPending(path) { return }
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let start = Date.now
        do {
            try await provide(path, at: url)
            log.notice("provided \(path, privacy: .public) in \(Date.now.timeIntervalSince(start))s")
        } catch {
            log.error("providing \(path, privacy: .public) failed after \(Date.now.timeIntervalSince(start))s: \(String(describing: error), privacy: .public)")
            throw error
        }
    }

    private func provide(_ path: String, at url: URL) async throws {
        let attrs = try await run { sftp, _ in try await sftp.stat(path: path) }
        if attrs.isDir { return try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true) }
        let local = try? FileManager.default.attributesOfItem(atPath: url.path)
        if let local, (local[.size] as? NSNumber)?.uint64Value == attrs.size,
            (local[.modificationDate] as? Date) == attrs.modified
        {
            return
        }
        // Kept when a download fails, so the next try resumes it; named for the server's version
        // of the file, so a changed file starts afresh.
        let version = Data("\(path)\n\(attrs.size ?? 0)\n\(attrs.mtime ?? 0)".utf8)
        let partial = Cache.partials.appending(
            path: SHA256.hash(data: version).map { String(format: "%02x", $0) }.joined())
        // Asked for again while downloading: wait for the same download rather than start another.
        try await downloads.once(partial.path) { [self] in
            try FileManager.default.createDirectory(at: Cache.partials, withIntermediateDirectories: true)
            let have = (try? FileManager.default.attributesOfItem(atPath: partial.path)[.size] as? NSNumber)?.uint64Value
            log.notice("providing \(path, privacy: .public), \(attrs.size ?? 0) bytes, from \(have ?? 0)")
            try await run { sftp, _ in try await sftp.download(path: path, local: partial.path) }
            if let modified = attrs.modified {
                try FileManager.default.setAttributes([.modificationDate: modified], ofItemAtPath: partial.path)
            }
            _ = try FileManager.default.replaceItemAt(url, withItemAt: partial)
        }
    }

    override func itemChanged(at url: URL) {
        guard let id = persistentIdentifierForItem(at: url) else { return }
        let uploads = uploads
        Task {
            await uploads.add(id.rawValue)
            flushUploads()
        }
    }

    override func stopProvidingItem(at url: URL) {
        guard let id = persistentIdentifierForItem(at: url) else { return }
        let uploads = uploads
        Task {
            if await uploads.isPending(id.rawValue) { return }
            log.notice("stopped providing \(id.rawValue, privacy: .public)")
            try? FileManager.default.removeItem(at: url)
            try? await providePlaceholder(at: url)
        }
    }

    // MARK: actions

    override func createDirectory(
        withName directoryName: String, inParentItemIdentifier parentItemIdentifier: NSFileProviderItemIdentifier
    ) async throws -> NSFileProviderItem {
        let path = join(try await path(parentItemIdentifier), directoryName)
        try await run { sftp, _ in try await sftp.mkdir(path: path) }
        return try await item(.init(path))
    }

    override func importDocument(
        at fileURL: URL, toParentItemIdentifier parentItemIdentifier: NSFileProviderItemIdentifier
    ) async throws -> NSFileProviderItem {
        let path = join(try await path(parentItemIdentifier), fileURL.lastPathComponent)
        let scoped = fileURL.startAccessingSecurityScopedResource()
        defer { if scoped { fileURL.stopAccessingSecurityScopedResource() } }
        try await run { sftp, _ in try await sftp.upload(local: fileURL.path, path: path) }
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
        await uploads.drop(path)
        try await run { sftp, _ in try await sftp.removeAll(path: path) }
        if let url = urlForItem(withPersistentIdentifier: itemIdentifier) { try? FileManager.default.removeItem(at: url) }
    }

    /// Items are identified by path, so a move gives the item a new identifier.
    private func move(_ from: String, to: String) async throws -> NSFileProviderItem {
        try await run { sftp, _ in try await sftp.rename(from: from, to: to) }
        await uploads.move(from, to: to)
        flushUploads()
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
        flushUploads()
        return Enumerator(container: containerItemIdentifier, ext: self)
    }

    fileprivate func list(_ container: NSFileProviderItemIdentifier) async throws -> [Item] {
        try await run { sftp, root in
            let dir = container == .rootContainer ? root : container.rawValue
            return try await sftp.list(path: dir).map { Item(path: join(dir, $0.name), root: root, attrs: $0.attrs) }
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

    /// Files asks for changes about twice a second while it shows a folder with a download in
    /// progress: a listing younger than a few seconds is taken as current, saving the server the work.
    func enumerateChanges(for observer: NSFileProviderChangeObserver, from anchor: NSFileProviderSyncAnchor) {
        if let listed = try? Date(String(decoding: anchor.rawValue, as: UTF8.self), strategy: .iso8601),
            Date.now.timeIntervalSince(listed) < 5
        {
            return observer.finishEnumeratingChanges(upTo: anchor, moreComing: false)
        }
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
    let attrs: Attrs

    init(path: String, root: String, attrs: Attrs) {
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

/// Saved files waiting to reach the server, kept on disk so they survive the extension being
/// stopped. Each is retried with backoff until it's uploaded or its local copy is gone.
actor Uploads {
    private let list: URL
    private var pending: Set<String>
    private var active: Set<String> = []
    private var changedAgain: Set<String> = []

    init(list: URL) {
        self.list = list
        pending = (try? JSONDecoder().decode(Set<String>.self, from: Data(contentsOf: list))) ?? []
    }

    func isPending(_ path: String) -> Bool { pending.contains(path) }

    func add(_ path: String) {
        pending.insert(path)
        if active.contains(path) { changedAgain.insert(path) }
        persist()
    }

    /// Follows a rename of a pending file, or of a folder holding some.
    func move(_ from: String, to: String) {
        for path in pending where path == from || path.hasPrefix(from + "/") {
            pending.remove(path)
            pending.insert(to + path.dropFirst(from.count))
        }
        persist()
    }

    /// Forgets a deleted file, or a deleted folder's files.
    func drop(_ path: String) {
        pending = pending.filter { $0 != path && !$0.hasPrefix(path + "/") }
        persist()
    }

    func flush(_ upload: @escaping @Sendable (String) async throws -> Void) {
        for path in pending where !active.contains(path) {
            active.insert(path)
            Task { await run(path, upload) }
        }
    }

    private func run(_ path: String, _ upload: @Sendable (String) async throws -> Void) async {
        var delay = 1.0
        while pending.contains(path) {
            changedAgain.remove(path)
            do {
                try await upload(path)
                if !changedAgain.contains(path) {
                    pending.remove(path)
                    persist()
                }
            } catch {
                try? await Task.sleep(for: .seconds(delay))
                delay = min(delay * 2, 300)
            }
        }
        active.remove(path)
    }

    private func persist() {
        try? JSONEncoder().encode(pending).write(to: list, options: .atomic)
    }
}

/// One download at a time per key, with later callers waiting on the one under way.
actor Downloads {
    private var running: [String: Task<Void, Error>] = [:]

    func once(_ key: String, _ body: @escaping @Sendable () async throws -> Void) async throws {
        if let task = running[key] { return try await task.value }
        let task = Task { try await body() }
        running[key] = task
        defer { running[key] = nil }
        try await task.value
    }
}

/// Downloads went to the extension's temporary folder before they resumed: any left there by an
/// extension stopped mid-download are removed, once per process.
private let clearTemporary: Void = {
    let tmp = FileManager.default.temporaryDirectory
    for url in (try? FileManager.default.contentsOfDirectory(at: tmp, includingPropertiesForKeys: nil)) ?? [] {
        try? FileManager.default.removeItem(at: url)
    }
}()

/// One sftp session per domain, opened on first use and reopened once it drops.
actor Remote {
    private var session: Task<(Session, String), Error>?

    func run<T: Sendable>(_ id: String, _ body: @Sendable (Session, String) async throws -> T) async throws -> T {
        let (sftp, root) = try await connect(id)
        do {
            return try await body(sftp, root)
        } catch where !sftp.isActive() {
            let (sftp, root) = try await connect(id)
            return try await body(sftp, root)
        }
    }

    private func connect(_ id: String) async throws -> (Session, String) {
        if let session, let result = try? await session.value, result.0.isActive() { return result }
        let task = Task {
            let config = Store.load()
            guard let c = config.connections.first(where: { $0.id.uuidString == id }) else {
                throw NSFileProviderError(.noSuchItem)
            }
            let sftp = try await c.connect(config.key(for: c))
            return (sftp, try await sftp.realpath(path: c.directory))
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
