import Foundation
import NIOConcurrencyHelpers
import NIOCore
import NIOFoundationCompat
import NIOPosix
import NIOSSH

/// Returns a connected channel after running the given pipeline initializer on it.
typealias Transport = @Sendable (_ initializer: @escaping @Sendable (Channel) -> EventLoopFuture<Void>) async throws
    -> Channel

struct SFTPError: LocalizedError {
    static let eof: UInt32 = 1, noSuchFile: UInt32 = 2, permissionDenied: UInt32 = 3
    var code: UInt32
    var message: String
    var errorDescription: String? { message.isEmpty ? "sftp error \(code)" : message }
}

struct SSHError: LocalizedError {
    var errorDescription: String?
    init(_ message: String) { errorDescription = message }
}

struct SFTPAttrs: Sendable, Equatable {
    var size: UInt64?
    var permissions: UInt32?
    var atime: UInt32?
    var mtime: UInt32?
    var isDir: Bool { (permissions ?? 0) & 0o170000 == 0o040000 }
    var isLink: Bool { (permissions ?? 0) & 0o170000 == 0o120000 }
    var modified: Date? { mtime.map { Date(timeIntervalSince1970: TimeInterval($0)) } }
}

struct SFTPEntry: Sendable {
    var name: String
    var attrs: SFTPAttrs
}

private enum Op: UInt8 {
    case open = 3, close, read, write, lstat, fstat, setstat, fsetstat, opendir, readdir, remove, mkdir, rmdir,
        realpath, stat, rename
    case extended = 200
}

private enum Reply: UInt8 {
    case version = 2, status = 101, handle, data, name, attrs
}

/// An sftp v3 client on an ssh session channel.
final class SFTPClient: Sendable {
    static let chunk = 32 * 1024
    static let inFlight = 64

    let hostKey: String
    private let connection: Channel
    private let channel: Channel
    private let handler: NIOLoopBound<SFTPHandler>
    private let extensions: [String: String]

    private init(
        hostKey: String, connection: Channel, channel: Channel, handler: NIOLoopBound<SFTPHandler>,
        extensions: [String: String]
    ) {
        self.hostKey = hostKey
        self.connection = connection
        self.channel = channel
        self.handler = handler
        self.extensions = extensions
    }

    var isActive: Bool { channel.isActive }

    /// Authenticates with `key`, requiring the server's host key to equal `hostKey` when given.
    static func connect(user: String, key: NIOSSHPrivateKey, hostKey: String?, transport: Transport) async throws
        -> SFTPClient
    {
        let failure = NIOLockedValueBox<String?>(nil)
        let hostKeys = HostKeys(expected: hostKey, failure: failure)
        let connection = try await transport { channel in
            channel.eventLoop.makeCompletedFuture {
                try channel.pipeline.syncOperations.addHandler(
                    NIOSSHHandler(
                        role: .client(
                            .init(userAuthDelegate: KeyAuth(user: user, key: key, failure: failure), serverAuthDelegate: hostKeys)),
                        allocator: channel.allocator,
                        inboundChildChannelInitializer: nil))
                try channel.pipeline.syncOperations.addHandler(CloseOnError())
            }
        }
        do {
            let loop = connection.eventLoop
            let (channel, handler) = try await loop.flatSubmit {
                let promise = loop.makePromise(of: Channel.self)
                let handler = SFTPHandler()
                let bound = NIOLoopBound(handler, eventLoop: loop)
                do {
                    try connection.pipeline.syncOperations.handler(type: NIOSSHHandler.self).createChannel(promise) {
                        child, _ in
                        child.eventLoop.makeCompletedFuture { try child.pipeline.syncOperations.addHandler(handler) }
                    }
                } catch {
                    promise.fail(error)
                }
                return promise.futureResult.map { ($0, bound) }
            }.get()
            try await channel.triggerUserOutboundEvent(
                SSHChannelRequestEvent.SubsystemRequest(subsystem: "sftp", wantReply: true)
            ).get()
            let extensions = try await loop.flatSubmit { handler.value.start() }.get()
            return SFTPClient(
                hostKey: hostKeys.seen.withLockedValue { $0 } ?? "", connection: connection, channel: channel,
                handler: handler, extensions: extensions)
        } catch {
            try? await connection.close()
            throw failure.withLockedValue { $0 }.map(SSHError.init) ?? error
        }
    }

    func close() async {
        try? await connection.close()
    }

    // MARK: operations

    func realpath(_ path: String) async throws -> String {
        let names = try await names(call(.realpath) { $0.writeSFTPString(path.isEmpty ? "." : path) })
        guard let name = names?.first else { throw SSHError("realpath returned nothing") }
        return name.name
    }

    func stat(_ path: String) async throws -> SFTPAttrs {
        try attrs(await call(.stat) { $0.writeSFTPString(path) })
    }

    func lstat(_ path: String) async throws -> SFTPAttrs {
        try attrs(await call(.lstat) { $0.writeSFTPString(path) })
    }

    /// Lists a directory without "." and "..", following symlinks to their target's attributes.
    func list(_ path: String) async throws -> [SFTPEntry] {
        let handle = try await open(dir: path)
        var entries: [SFTPEntry] = []
        do {
            while let batch = try await names(call(.readdir) { $0.writeSFTPString(handle) }) {
                entries += batch.filter { $0.name != "." && $0.name != ".." }
            }
        } catch {
            try? await close(handle)
            throw error
        }
        try await close(handle)
        for i in entries.indices where entries[i].attrs.isLink {
            entries[i].attrs = (try? await stat(join(path, entries[i].name))) ?? entries[i].attrs
        }
        return entries
    }

    func mkdir(_ path: String) async throws {
        try status(await call(.mkdir) { $0.writeSFTPString(path); $0.writeAttrs(SFTPAttrs()) })
    }

    func remove(_ path: String) async throws {
        try status(await call(.remove) { $0.writeSFTPString(path) })
    }

    func rmdir(_ path: String) async throws {
        try status(await call(.rmdir) { $0.writeSFTPString(path) })
    }

    /// Removes a file, or a directory with everything in it.
    func removeAll(_ path: String) async throws {
        guard try await lstat(path).isDir else { return try await remove(path) }
        let handle = try await open(dir: path)
        var entries: [SFTPEntry] = []
        while let batch = try await names(call(.readdir) { $0.writeSFTPString(handle) }) {
            entries += batch.filter { $0.name != "." && $0.name != ".." }
        }
        try await close(handle)
        for entry in entries {
            let child = join(path, entry.name)
            try await entry.attrs.isDir ? removeAll(child) : remove(child)
        }
        try await rmdir(path)
    }

    /// Renames, replacing the destination if the server supports posix-rename.
    func rename(_ from: String, to: String) async throws {
        if extensions["posix-rename@openssh.com"] != nil {
            try status(
                await call(.extended) {
                    $0.writeSFTPString("posix-rename@openssh.com")
                    $0.writeSFTPString(from)
                    $0.writeSFTPString(to)
                })
        } else {
            try status(await call(.rename) { $0.writeSFTPString(from); $0.writeSFTPString(to) })
        }
    }

    func setTimes(_ path: String, modified: Date) async throws {
        let t = UInt32(clamping: Int(modified.timeIntervalSince1970))
        try status(await call(.setstat) { $0.writeSFTPString(path); $0.writeAttrs(SFTPAttrs(atime: t, mtime: t)) })
    }

    /// Downloads `path` into the local file `url`, keeping several reads in flight.
    func download(_ path: String, to url: URL) async throws {
        let handle = try await open(file: path, flags: 1)  // READ
        do {
            guard FileManager.default.createFile(atPath: url.path, contents: nil) else {
                throw CocoaError(.fileWriteUnknown, userInfo: [NSFilePathErrorKey: url.path])
            }
            let out = try FileHandle(forWritingTo: url)
            defer { try? out.close() }
            var queue: [(offset: UInt64, reply: EventLoopFuture<(UInt8, ByteBuffer)>)] = []
            var next: UInt64 = 0
            var eof = false
            while true {
                while !eof && queue.count < Self.inFlight {
                    queue.append((next, read(handle, next, Self.chunk)))
                    next += UInt64(Self.chunk)
                }
                if queue.isEmpty { break }
                let (offset, reply) = queue.removeFirst()
                guard !eof, var buf = try data(await reply.get()) else {
                    eof = true
                    continue
                }
                var got = buf.readableBytes
                try out.write(contentsOf: buf.readData(length: got)!)
                // Servers may return short reads before EOF, so fill the rest of the chunk.
                while got < Self.chunk {
                    guard var more = try data(await read(handle, offset + UInt64(got), Self.chunk - got).get()) else {
                        eof = true
                        break
                    }
                    got += more.readableBytes
                    try out.write(contentsOf: more.readData(length: more.readableBytes)!)
                }
            }
        } catch {
            try? await close(handle)
            throw error
        }
        try await close(handle)
    }

    /// Uploads the local file `url` to `path`, replacing it, keeping several writes in flight.
    func upload(_ url: URL, to path: String) async throws {
        let input = try FileHandle(forReadingFrom: url)
        defer { try? input.close() }
        let handle = try await open(file: path, flags: 0x02 | 0x08 | 0x10)  // WRITE | CREAT | TRUNC
        do {
            var queue: [EventLoopFuture<(UInt8, ByteBuffer)>] = []
            var offset: UInt64 = 0
            while let data = try input.read(upToCount: Self.chunk), !data.isEmpty {
                if queue.count >= Self.inFlight { try status(await queue.removeFirst().get()) }
                queue.append(
                    request(.write) {
                        $0.writeSFTPString(handle)
                        $0.writeInteger(offset)
                        $0.writeInteger(UInt32(data.count))
                        $0.writeData(data)
                    })
                offset += UInt64(data.count)
            }
            for reply in queue { try status(await reply.get()) }
        } catch {
            try? await close(handle)
            throw error
        }
        try await close(handle)
    }

    // MARK: protocol

    private func open(file path: String, flags: UInt32) async throws -> ByteBuffer {
        try handle(
            await call(.open) {
                $0.writeSFTPString(path)
                $0.writeInteger(flags)
                $0.writeAttrs(SFTPAttrs())
            })
    }

    private func open(dir path: String) async throws -> ByteBuffer {
        try handle(await call(.opendir) { $0.writeSFTPString(path) })
    }

    private func close(_ handle: ByteBuffer) async throws {
        try status(await call(.close) { $0.writeSFTPString(handle) })
    }

    private func read(_ handle: ByteBuffer, _ offset: UInt64, _ length: Int) -> EventLoopFuture<(UInt8, ByteBuffer)> {
        request(.read) {
            $0.writeSFTPString(handle)
            $0.writeInteger(offset)
            $0.writeInteger(UInt32(length))
        }
    }

    private func request(_ op: Op, _ body: (inout ByteBuffer) -> Void) -> EventLoopFuture<(UInt8, ByteBuffer)> {
        var buf = channel.allocator.buffer(capacity: 64)
        body(&buf)
        let handler = handler
        return channel.eventLoop.flatSubmit { [buf] in handler.value.send(op.rawValue, buf) }
    }

    private func call(_ op: Op, _ body: (inout ByteBuffer) -> Void) async throws -> (UInt8, ByteBuffer) {
        try await request(op, body).get()
    }

    /// Throws the status in a reply, or returns nil for EOF when allowed.
    @discardableResult
    private func check(_ reply: (UInt8, ByteBuffer), _ expected: Reply, eofOK: Bool = false) throws -> ByteBuffer? {
        var (type, buf) = reply
        if type == expected.rawValue { return buf }
        guard type == Reply.status.rawValue, let code = buf.readInteger(as: UInt32.self) else {
            throw SSHError("unexpected sftp reply \(type)")
        }
        if code == SFTPError.eof && eofOK { return nil }
        throw SFTPError(code: code, message: (try? buf.readSFTPString()) ?? "")
    }

    private func status(_ reply: (UInt8, ByteBuffer)) throws {
        var (type, buf) = reply
        guard type == Reply.status.rawValue, let code = buf.readInteger(as: UInt32.self) else {
            throw SSHError("unexpected sftp reply \(type)")
        }
        if code != 0 { throw SFTPError(code: code, message: (try? buf.readSFTPString()) ?? "") }
    }

    private func handle(_ reply: (UInt8, ByteBuffer)) throws -> ByteBuffer {
        var buf = try check(reply, .handle)!
        return try buf.readSFTPBlob()
    }

    private func data(_ reply: (UInt8, ByteBuffer)) throws -> ByteBuffer? {
        guard var buf = try check(reply, .data, eofOK: true) else { return nil }
        let data = try buf.readSFTPBlob()
        return data.readableBytes == 0 ? nil : data
    }

    private func attrs(_ reply: (UInt8, ByteBuffer)) throws -> SFTPAttrs {
        var buf = try check(reply, .attrs)!
        return try buf.readAttrs()
    }

    private func names(_ reply: (UInt8, ByteBuffer)) throws -> [SFTPEntry]? {
        guard var buf = try check(reply, .name, eofOK: true) else { return nil }
        guard let count = buf.readInteger(as: UInt32.self) else { throw SSHError("short sftp reply") }
        return try (0..<count).map { _ in
            let name = try buf.readSFTPString()
            _ = try buf.readSFTPBlob()  // longname
            return SFTPEntry(name: name, attrs: try buf.readAttrs())
        }
    }
}

func join(_ dir: String, _ name: String) -> String {
    dir.hasSuffix("/") ? dir + name : dir + "/" + name
}

// MARK: channel handlers

/// Frames sftp packets on an ssh session channel and matches replies to requests.
private final class SFTPHandler: ChannelInboundHandler {
    typealias InboundIn = SSHChannelData

    private var context: ChannelHandlerContext?
    private var buffer = ByteBuffer()
    private var nextID: UInt32 = 0
    private var pending: [UInt32: EventLoopPromise<(UInt8, ByteBuffer)>] = [:]
    private var subsystem: EventLoopPromise<Void>?
    private var version: EventLoopPromise<[String: String]>?

    func handlerAdded(context: ChannelHandlerContext) {
        self.context = context
        subsystem = context.eventLoop.makePromise()
    }

    /// Waits for the subsystem to start, then exchanges versions, returning the server's extensions.
    func start() -> EventLoopFuture<[String: String]> {
        let context = context!
        let promise = context.eventLoop.makePromise(of: [String: String].self)
        version = promise
        return subsystem!.futureResult.assumeIsolated().flatMap {
            var buf = context.channel.allocator.buffer(capacity: 9)
            buf.writeInteger(UInt32(5))
            buf.writeInteger(UInt8(1))  // INIT
            buf.writeInteger(UInt32(3))
            context.writeAndFlush(NIOAny(SSHChannelData(type: .channel, data: .byteBuffer(buf))), promise: nil)
            return promise.futureResult
        }.nonisolated()
    }

    func send(_ type: UInt8, _ body: ByteBuffer) -> EventLoopFuture<(UInt8, ByteBuffer)> {
        guard let context, context.channel.isActive else {
            return (context?.eventLoop ?? MultiThreadedEventLoopGroup.singleton.any()).makeFailedFuture(
                SSHError("sftp session closed"))
        }
        nextID &+= 1
        let promise = context.eventLoop.makePromise(of: (UInt8, ByteBuffer).self)
        pending[nextID] = promise
        var buf = context.channel.allocator.buffer(capacity: 9 + body.readableBytes)
        buf.writeInteger(UInt32(5 + body.readableBytes))
        buf.writeInteger(type)
        buf.writeInteger(nextID)
        buf.writeImmutableBuffer(body)
        context.writeAndFlush(NIOAny(SSHChannelData(type: .channel, data: .byteBuffer(buf))), promise: nil)
        return promise.futureResult
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        let data = unwrapInboundIn(data)
        guard case .channel = data.type, case .byteBuffer(var bytes) = data.data else { return }
        buffer.writeBuffer(&bytes)
        while let length = buffer.getInteger(at: buffer.readerIndex, as: UInt32.self),
            buffer.readableBytes >= 4 + Int(length)
        {
            buffer.moveReaderIndex(forwardBy: 4)
            var packet = buffer.readSlice(length: Int(length))!
            guard let type = packet.readInteger(as: UInt8.self) else { continue }
            if type == Reply.version.rawValue {
                _ = packet.readInteger(as: UInt32.self)
                var extensions: [String: String] = [:]
                while let name = try? packet.readSFTPString(), let value = try? packet.readSFTPString() {
                    extensions[name] = value
                }
                version?.succeed(extensions)
                version = nil
            } else if let id = packet.readInteger(as: UInt32.self), let promise = pending.removeValue(forKey: id) {
                promise.succeed((type, packet))
            }
        }
        buffer.discardReadBytes()
    }

    func userInboundEventTriggered(context: ChannelHandlerContext, event: Any) {
        switch event {
        case is ChannelSuccessEvent: subsystem?.succeed()
        case is ChannelFailureEvent: subsystem?.fail(SSHError("server refused the sftp subsystem"))
        default: context.fireUserInboundEventTriggered(event)
        }
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        fail(error)
        context.close(promise: nil)
    }

    func channelInactive(context: ChannelHandlerContext) {
        fail(SSHError("sftp session closed"))
        context.fireChannelInactive()
    }

    private func fail(_ error: Error) {
        subsystem?.fail(error)
        version?.fail(error)
        for promise in pending.values { promise.fail(error) }
        pending = [:]
    }
}

private final class CloseOnError: ChannelInboundHandler {
    typealias InboundIn = Any
    func errorCaught(context: ChannelHandlerContext, error: Error) {
        context.close(promise: nil)
    }
}

private final class KeyAuth: NIOSSHClientUserAuthenticationDelegate {
    let user: String
    var key: NIOSSHPrivateKey?
    let failure: NIOLockedValueBox<String?>

    init(user: String, key: NIOSSHPrivateKey, failure: NIOLockedValueBox<String?>) {
        self.user = user
        self.key = key
        self.failure = failure
    }

    func nextAuthenticationType(
        availableMethods: NIOSSHAvailableUserAuthenticationMethods,
        nextChallengePromise: EventLoopPromise<NIOSSHUserAuthenticationOffer?>
    ) {
        guard let key, availableMethods.contains(.publicKey) else {
            failure.withLockedValue { $0 = "the server did not accept the key for \(user)" }
            return nextChallengePromise.fail(SSHError("the server did not accept the key for \(user)"))
        }
        self.key = nil
        nextChallengePromise.succeed(.init(username: user, serviceName: "", offer: .privateKey(.init(privateKey: key))))
    }
}

/// Accepts any host key when none is expected, recording the one seen.
private final class HostKeys: NIOSSHClientServerAuthenticationDelegate, Sendable {
    let expected: String?
    let seen = NIOLockedValueBox<String?>(nil)
    let failure: NIOLockedValueBox<String?>

    init(expected: String?, failure: NIOLockedValueBox<String?>) {
        self.expected = expected
        self.failure = failure
    }

    func validateHostKey(hostKey: NIOSSHPublicKey, validationCompletePromise: EventLoopPromise<Void>) {
        let key = String(openSSHPublicKey: hostKey)
        seen.withLockedValue { $0 = key }
        if expected == nil || expected == key {
            validationCompletePromise.succeed()
        } else {
            failure.withLockedValue { $0 = "host key changed to \(key)" }
            validationCompletePromise.fail(SSHError("host key changed to \(key)"))
        }
    }
}

// MARK: wire format

extension ByteBuffer {
    fileprivate mutating func writeSFTPString(_ s: String) {
        writeInteger(UInt32(s.utf8.count))
        writeString(s)
    }

    fileprivate mutating func writeSFTPString(_ b: ByteBuffer) {
        writeInteger(UInt32(b.readableBytes))
        writeImmutableBuffer(b)
    }

    fileprivate mutating func readSFTPBlob() throws -> ByteBuffer {
        guard let length = getInteger(at: readerIndex, as: UInt32.self),
            readableBytes >= 4 + Int(length)
        else { throw SSHError("short sftp reply") }
        moveReaderIndex(forwardBy: 4)
        return readSlice(length: Int(length))!
    }

    fileprivate mutating func readSFTPString() throws -> String {
        var blob = try readSFTPBlob()
        return blob.readString(length: blob.readableBytes)!
    }

    fileprivate mutating func writeAttrs(_ a: SFTPAttrs) {
        var flags: UInt32 = 0
        if a.size != nil { flags |= 0x1 }
        if a.permissions != nil { flags |= 0x4 }
        if a.atime != nil, a.mtime != nil { flags |= 0x8 }
        writeInteger(flags)
        if let size = a.size { writeInteger(size) }
        if let p = a.permissions { writeInteger(p) }
        if let at = a.atime, let mt = a.mtime {
            writeInteger(at)
            writeInteger(mt)
        }
    }

    fileprivate mutating func readAttrs() throws -> SFTPAttrs {
        func int<T: FixedWidthInteger>(_: T.Type = T.self) throws -> T {
            guard let v = readInteger(as: T.self) else { throw SSHError("short sftp attrs") }
            return v
        }
        var a = SFTPAttrs()
        let flags: UInt32 = try int()
        if flags & 0x1 != 0 { a.size = try int() }
        if flags & 0x2 != 0 { _ = try (int() as UInt32, int() as UInt32) }
        if flags & 0x4 != 0 { a.permissions = try int() }
        if flags & 0x8 != 0 { (a.atime, a.mtime) = try (int(), int()) }
        if flags & 0x8000_0000 != 0 {
            for _ in 0..<(try int() as UInt32) { _ = try (readSFTPBlob(), readSFTPBlob()) }
        }
        return a
    }
}
