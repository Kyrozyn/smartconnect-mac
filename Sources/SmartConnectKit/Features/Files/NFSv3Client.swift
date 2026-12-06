import CryptoKit
import Dispatch
import Foundation
import Network
import os
import Security

// MARK: - Public Types

public enum NFSFileType: UInt32, Sendable, Equatable {
    case regular = 1
    case directory = 2
    case block = 3
    case char = 4
    case symlink = 5
    case socket = 6
    case fifo = 7

    public var isDirectory: Bool { self == .directory }
}

public struct NFSAttr: Sendable, Equatable {
    public let type: NFSFileType
    public let mode: UInt32
    public let size: UInt64
    public let fileId: UInt64
    public let mtime: Date
    public let ctime: Date

    public init(type: NFSFileType, mode: UInt32, size: UInt64, fileId: UInt64, mtime: Date, ctime: Date) {
        self.type = type
        self.mode = mode
        self.size = size
        self.fileId = fileId
        self.mtime = mtime
        self.ctime = ctime
    }
}

public struct NFSDirEntry: Sendable, Equatable {
    public let name: String
    public let fileId: UInt64
    public let handle: Data?
    public let attr: NFSAttr?

    public init(name: String, fileId: UInt64, handle: Data?, attr: NFSAttr?) {
        self.name = name
        self.fileId = fileId
        self.handle = handle
        self.attr = attr
    }
}

public struct NFSFSStat: Sendable, Equatable {
    public let totalBytes: UInt64
    public let freeBytes: UInt64
    public let availableBytes: UInt64

    public init(totalBytes: UInt64, freeBytes: UInt64, availableBytes: UInt64) {
        self.totalBytes = totalBytes
        self.freeBytes = freeBytes
        self.availableBytes = availableBytes
    }
}

public enum NFSError: Error, Sendable, Equatable {
    case notConnected
    case invalidPath(String)
    case protocolError(String)
    case nfsStatus(UInt32)
    case mountStatus(UInt32)
    case tlsError(String)
}

// MARK: - XDR Encoding / Decoding (RFC 4506)

struct XDRWriter: Sendable {
    private(set) var data = Data()

    mutating func writeUInt32(_ value: UInt32) {
        var be = value.bigEndian
        withUnsafeBytes(of: &be) { data.append(contentsOf: $0) }
    }

    mutating func writeUInt64(_ value: UInt64) {
        var be = value.bigEndian
        withUnsafeBytes(of: &be) { data.append(contentsOf: $0) }
    }

    mutating func writeBool(_ value: Bool) {
        writeUInt32(value ? 1 : 0)
    }

    mutating func writeOpaque(_ bytes: Data) {
        writeUInt32(UInt32(bytes.count))
        data.append(bytes)
        let rem = bytes.count % 4
        if rem != 0 {
            data.append(contentsOf: repeatElement(UInt8(0), count: 4 - rem))
        }
    }

    mutating func writeString(_ text: String) {
        writeOpaque(Data(text.utf8))
    }

    mutating func writeFixedBytes(_ bytes: Data) {
        data.append(bytes)
    }
}

struct XDRReader: Sendable {
    private let data: Data
    private(set) var offset: Int

    init(data: Data) {
        self.data = data
        self.offset = data.startIndex
    }

    var remaining: Int { data.endIndex - offset }

    mutating func readUInt32() throws(NFSError) -> UInt32 {
        guard remaining >= 4 else { throw .protocolError("XDR truncated reading u32") }
        let b0 = UInt32(data[offset])
        let b1 = UInt32(data[offset + 1])
        let b2 = UInt32(data[offset + 2])
        let b3 = UInt32(data[offset + 3])
        offset += 4
        return (b0 << 24) | (b1 << 16) | (b2 << 8) | b3
    }

    mutating func readUInt64() throws(NFSError) -> UInt64 {
        let hi = UInt64(try readUInt32())
        let lo = UInt64(try readUInt32())
        return (hi << 32) | lo
    }

    mutating func readBool() throws(NFSError) -> Bool {
        try readUInt32() != 0
    }

    mutating func readFixed(_ count: Int) throws(NFSError) -> Data {
        guard count >= 0, remaining >= count else {
            throw .protocolError("XDR truncated reading \(count) bytes")
        }
        let slice = data[offset..<(offset + count)]
        offset += count
        return Data(slice)
    }

    mutating func readOpaque() throws(NFSError) -> Data {
        let len = Int(try readUInt32())
        guard len >= 0, remaining >= len else {
            throw .protocolError("XDR invalid opaque length \(len)")
        }
        let slice = Data(data[offset..<(offset + len)])
        offset += len
        let rem = len % 4
        if rem != 0 {
            let pad = 4 - rem
            guard remaining >= pad else { throw .protocolError("XDR truncated padding") }
            offset += pad
        }
        return slice
    }

    mutating func readString() throws(NFSError) -> String {
        let raw = try readOpaque()
        return String(decoding: raw, as: UTF8.self)
    }

    mutating func skip(_ count: Int) throws(NFSError) {
        guard count >= 0, remaining >= count else { throw .protocolError("XDR truncated skip") }
        offset += count
    }
}

// MARK: - ONC-RPC Framing Helper (RFC 5531)

enum ONCRPCWire {
    static let mountProgram: UInt32 = 100_005
    static let mountVersion: UInt32 = 3
    static let nfsProgram: UInt32 = 100_003
    static let nfsVersion: UInt32 = 3

    static func encodeCall(xid: UInt32, program: UInt32, version: UInt32, procedure: UInt32, body: Data) -> Data {
        var writer = XDRWriter()
        writer.writeUInt32(xid)
        writer.writeUInt32(0) // CALL
        writer.writeUInt32(2) // RPC v2
        writer.writeUInt32(program)
        writer.writeUInt32(version)
        writer.writeUInt32(procedure)
        // cred = AUTH_NONE
        writer.writeUInt32(0)
        writer.writeUInt32(0)
        // verf = AUTH_NONE
        writer.writeUInt32(0)
        writer.writeUInt32(0)
        writer.writeFixedBytes(body)

        var framed = XDRWriter()
        framed.writeUInt32(0x8000_0000 | UInt32(writer.data.count))
        framed.writeFixedBytes(writer.data)
        return framed.data
    }

    static func parseReplyHeader(from data: Data, expectedXid: UInt32) throws(NFSError) -> XDRReader {
        var reader = XDRReader(data: data)
        let xid = try reader.readUInt32()
        guard xid == expectedXid else {
            throw .protocolError("RPC XID mismatch: got \(xid), expected \(expectedXid)")
        }
        let msgType = try reader.readUInt32()
        guard msgType == 1 else {
            throw .protocolError("RPC unexpected msgType \(msgType)")
        }
        let replyStat = try reader.readUInt32()
        guard replyStat == 0 else {
            throw .protocolError("RPC call denied (\(replyStat))")
        }
        _ = try reader.readUInt32() // verifier flavor
        _ = try reader.readOpaque() // verifier body
        let acceptStat = try reader.readUInt32()
        guard acceptStat == 0 else {
            throw .protocolError("RPC accept error (\(acceptStat))")
        }
        return reader
    }

    static func decodeFattr3(_ reader: inout XDRReader) throws(NFSError) -> NFSAttr {
        let rawType = try reader.readUInt32()
        let fileType = NFSFileType(rawValue: rawType) ?? .regular
        let mode = try reader.readUInt32()
        _ = try reader.readUInt32() // nlink
        _ = try reader.readUInt32() // uid
        _ = try reader.readUInt32() // gid
        let size = try reader.readUInt64()
        _ = try reader.readUInt64() // used
        _ = try reader.readUInt32() // rdev.specdata1
        _ = try reader.readUInt32() // rdev.specdata2
        _ = try reader.readUInt64() // fsid
        let fileId = try reader.readUInt64()
        _ = try reader.readUInt32() // atime sec
        _ = try reader.readUInt32() // atime nsec
        let mtime = try decodeTime(&reader)
        let ctime = try decodeTime(&reader)
        return NFSAttr(type: fileType, mode: mode, size: size, fileId: fileId, mtime: mtime, ctime: ctime)
    }

    static func decodePostOpAttr(_ reader: inout XDRReader) throws(NFSError) -> NFSAttr? {
        guard try reader.readBool() else { return nil }
        return try decodeFattr3(&reader)
    }

    static func decodePostOpFH(_ reader: inout XDRReader) throws(NFSError) -> Data? {
        guard try reader.readBool() else { return nil }
        return try reader.readOpaque()
    }

    static func skipWCCData(_ reader: inout XDRReader) throws(NFSError) {
        if try reader.readBool() {
            try reader.skip(24) // size (8) + mtime (8) + ctime (8)
        }
        _ = try decodePostOpAttr(&reader)
    }

    static func encodeUncheckedSattr3(size: UInt64? = nil, mode: UInt32? = nil) -> Data {
        var writer = XDRWriter()
        if let mode {
            writer.writeBool(true)
            writer.writeUInt32(mode)
        } else {
            writer.writeBool(false)
        }
        writer.writeBool(false) // uid
        writer.writeBool(false) // gid
        if let size {
            writer.writeBool(true)
            writer.writeUInt64(size)
        } else {
            writer.writeBool(false)
        }
        writer.writeUInt32(0) // atime: DONT_CHANGE
        writer.writeUInt32(0) // mtime: DONT_CHANGE
        return writer.data
    }

    private static func decodeTime(_ reader: inout XDRReader) throws(NFSError) -> Date {
        let sec = try reader.readUInt32()
        let nsec = try reader.readUInt32()
        return Date(timeIntervalSince1970: TimeInterval(sec) + TimeInterval(nsec) / 1_000_000_000.0)
    }
}

// MARK: - Mutual-TLS TCP RPC Transport

private actor TLSStreamTransport {
    private static let ioQueue = DispatchQueue(label: "com.smartconnectmac.nfs-tls", qos: .userInitiated)

    private var connection: NWConnection?
    private var readBuffer = Data()
    private var rpcBusy = false
    private var rpcWaiters: [CheckedContinuation<Void, Never>] = []

    func connect(host: String, port: UInt16, identity: DeviceIdentity, expectedFingerprint: String) async throws(NFSError) {
        disconnect()

        let tlsOptions = NWProtocolTLS.Options()
        guard let secIdentity = sec_identity_create(identity.tls.secIdentity) else {
            throw .tlsError("Failed to wrap client TLS SecIdentity")
        }
        sec_protocol_options_set_local_identity(tlsOptions.securityProtocolOptions, secIdentity)
        let targetHex = expectedFingerprint.replacingOccurrences(of: ":", with: "").uppercased()
        sec_protocol_options_set_verify_block(
            tlsOptions.securityProtocolOptions,
            { _, secTrust, complete in
                let trust = sec_trust_copy_ref(secTrust).takeRetainedValue()
                guard let chain = SecTrustCopyCertificateChain(trust) as? [SecCertificate],
                      let leaf = chain.first
                else {
                    complete(false)
                    return
                }
                let der = SecCertificateCopyData(leaf) as Data
                let hex = SHA256.hash(data: der).map { String(format: "%02X", $0) }.joined()
                complete(hex == targetHex)
            },
            Self.ioQueue
        )

        let params = NWParameters(tls: tlsOptions, tcp: .init())
        guard let nwPort = NWEndpoint.Port(rawValue: port) else {
            throw .protocolError("Invalid TCP port \(port)")
        }
        let conn = NWConnection(host: NWEndpoint.Host(host), port: nwPort, using: params)
        self.connection = conn

        try await waitReady(conn)
    }

    func disconnect() {
        connection?.cancel()
        connection = nil
        readBuffer.removeAll(keepingCapacity: false)
    }

    func call(xid: UInt32, program: UInt32, version: UInt32, procedure: UInt32, body: Data) async throws(NFSError) -> XDRReader {
        let replyData = try await callRaw(xid: xid, program: program, version: version, procedure: procedure, body: body)
        return try ONCRPCWire.parseReplyHeader(from: replyData, expectedXid: xid)
    }

    func callRaw(xid: UInt32, program: UInt32, version: UInt32, procedure: UInt32, body: Data) async throws(NFSError) -> Data {
        while rpcBusy {
            await withCheckedContinuation { continuation in
                rpcWaiters.append(continuation)
            }
        }
        rpcBusy = true
        defer {
            rpcBusy = false
            if !rpcWaiters.isEmpty {
                let next = rpcWaiters.removeFirst()
                next.resume()
            }
        }

        let payload = ONCRPCWire.encodeCall(xid: xid, program: program, version: version, procedure: procedure, body: body)
        let activeConnection = self.connection
        let timeoutTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(15))
            guard !Task.isCancelled else { return }
            activeConnection?.cancel()
            await self?.disconnectIfMatching(activeConnection)
        }
        defer { timeoutTask.cancel() }

        try await sendAll(payload)
        return try await readRPCRecord()
    }

    private func disconnectIfMatching(_ target: NWConnection?) {
        guard let target, let current = connection, ObjectIdentifier(current) == ObjectIdentifier(target) else { return }
        disconnect()
    }

    // MARK: Low-level NWConnection I/O

    private func waitReady(_ conn: NWConnection) async throws(NFSError) {
        let result: Result<Void, NFSError> = await withCheckedContinuation { continuation in
            let resumed = MutexBool()
            Self.ioQueue.asyncAfter(deadline: .now() + .seconds(10)) {
                if resumed.mark() {
                    conn.stateUpdateHandler = nil
                    conn.cancel()
                    continuation.resume(returning: .failure(.tlsError("NFS TLS connection timed out")))
                }
            }

            conn.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    if resumed.mark() {
                        conn.stateUpdateHandler = nil
                        continuation.resume(returning: .success(()))
                    }
                case .failed(let error):
                    if resumed.mark() {
                        conn.stateUpdateHandler = nil
                        continuation.resume(returning: .failure(.tlsError("\(error)")))
                    }
                case .cancelled:
                    if resumed.mark() {
                        conn.stateUpdateHandler = nil
                        continuation.resume(returning: .failure(.notConnected))
                    }
                default:
                    break
                }
            }
            conn.start(queue: Self.ioQueue)
        }
        try result.get()
    }

    private func sendAll(_ data: Data) async throws(NFSError) {
        guard let conn = connection else { throw .notConnected }
        let result: Result<Void, NFSError> = await withCheckedContinuation { continuation in
            conn.send(content: data, completion: .contentProcessed { error in
                if let error {
                    continuation.resume(returning: .failure(.protocolError("TCP send failed: \(error)")))
                } else {
                    continuation.resume(returning: .success(()))
                }
            })
        }
        try result.get()
    }

    private func readRPCRecord() async throws(NFSError) -> Data {
        var record = Data()
        while true {
            let headerData = try await readExact(4)
            let b0 = UInt32(headerData[0])
            let b1 = UInt32(headerData[1])
            let b2 = UInt32(headerData[2])
            let b3 = UInt32(headerData[3])
            let header = (b0 << 24) | (b1 << 16) | (b2 << 8) | b3
            let isLast = (header & 0x8000_0000) != 0
            let length = Int(header & 0x7FFF_FFFF)
            guard length <= 8 * 1024 * 1024 else {
                throw .protocolError("RPC record too large: \(length)")
            }
            if length > 0 {
                let fragment = try await readExact(length)
                record.append(fragment)
            }
            if isLast {
                return record
            }
        }
    }

    private func readExact(_ count: Int) async throws(NFSError) -> Data {
        while readBuffer.count < count {
            let chunk = try await receiveChunk()
            if chunk.isEmpty {
                throw .notConnected
            }
            readBuffer.append(chunk)
        }
        let prefix = Data(readBuffer.prefix(count))
        readBuffer.removeFirst(count)
        return prefix
    }

    private func receiveChunk() async throws(NFSError) -> Data {
        guard let conn = connection else { throw .notConnected }
        let result: Result<Data, NFSError> = await withCheckedContinuation { continuation in
            conn.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { content, _, isComplete, error in
                if let content, !content.isEmpty {
                    continuation.resume(returning: .success(content))
                } else if let error {
                    continuation.resume(returning: .failure(.protocolError("TCP receive failed: \(error)")))
                } else if isComplete {
                    continuation.resume(returning: .success(Data()))
                } else {
                    continuation.resume(returning: .success(Data()))
                }
            }
        }
        return try result.get()
    }
}

private final class MutexBool: @unchecked Sendable {
    private let lock = NSLock()
    private var done = false

    func mark() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if done { return false }
        done = true
        return true
    }
}

// MARK: - Pure-Swift NFSv3 Client Actor

/// Pure-Swift RFC 1813 NFSv3 client communicating over Smart Connect's mutual-TLS TCP (`SOCKET_SSL`).
public actor NFSv3Client {
    private static let logger = Logger(subsystem: "com.smartconnectmac.app", category: "NFSv3")

    private let identity: DeviceIdentity
    private var nfsTransport = TLSStreamTransport()
    private var rootFH: Data?
    private var exportPath: String = "/sdcard"
    private var mountHost: String?
    private var mountPort: UInt16 = 0
    private var nfsPort: UInt16 = 0
    private var serverFingerprint: String?
    private var nextXid: UInt32 = 1
    private var handleCache: [String: (fh: Data, attr: NFSAttr?)] = [:]

    public init(identity: DeviceIdentity) {
        self.identity = identity
    }

    public func isConnected() -> Bool {
        rootFH != nil
    }

    public func currentExportPath() -> String {
        exportPath
    }

    public func currentRootHandle() -> Data? {
        rootFH
    }

    public func connect(
        host: String,
        mountPort: UInt16,
        nfsPort: UInt16,
        exportPath: String,
        serverFingerprint: String
    ) async throws(NFSError) {
        await disconnect()

        self.mountHost = host
        self.mountPort = mountPort
        self.nfsPort = nfsPort
        self.exportPath = exportPath.isEmpty ? "/sdcard" : exportPath
        self.serverFingerprint = serverFingerprint

        let mountedFH: Data
        if mountPort > 0 {
            let mountTransport = TLSStreamTransport()
            try await mountTransport.connect(
                host: host,
                port: mountPort,
                identity: identity,
                expectedFingerprint: serverFingerprint
            )
            defer { Task { await mountTransport.disconnect() } }

            var arg = XDRWriter()
            arg.writeString(self.exportPath)
            var reply = try await mountTransport.call(
                xid: takeXid(),
                program: ONCRPCWire.mountProgram,
                version: ONCRPCWire.mountVersion,
                procedure: 1, // MNT
                body: arg.data
            )
            let status = try reply.readUInt32()
            guard status == 0 else {
                throw .mountStatus(status)
            }
            mountedFH = try reply.readOpaque()
        } else {
            mountedFH = Data(repeating: 0, count: 64)
        }

        try await nfsTransport.connect(
            host: host,
            port: nfsPort,
            identity: identity,
            expectedFingerprint: serverFingerprint
        )

        self.rootFH = mountedFH
        self.handleCache["/"] = (mountedFH, nil)
        Self.logger.notice("Connected NFSv3 over mutual TLS to \(host, privacy: .public):\(nfsPort, privacy: .public) (\(self.exportPath, privacy: .public))")
    }

    public func disconnect() async {
        if let rootFH, let host = mountHost, mountPort > 0, let fp = serverFingerprint {
            _ = rootFH
            let mountTransport = TLSStreamTransport()
            if (try? await mountTransport.connect(host: host, port: mountPort, identity: identity, expectedFingerprint: fp)) != nil {
                var arg = XDRWriter()
                arg.writeString(exportPath)
                _ = try? await mountTransport.call(
                    xid: takeXid(),
                    program: ONCRPCWire.mountProgram,
                    version: ONCRPCWire.mountVersion,
                    procedure: 3, // UMNT
                    body: arg.data
                )
                await mountTransport.disconnect()
            }
        }
        await nfsTransport.disconnect()
        rootFH = nil
        nfsPort = 0
        handleCache.removeAll()
    }

    /// Forwards a raw ONC-RPC call over the verified mutual-TLS channel (reusing the persistent NFS
    /// connection or opening a short-lived mutual-TLS connection to `mountPort` when MOUNT runs on a
    /// distinct port) and returns the raw unframed ONC-RPC reply payload.
    public func forwardRawRPC(
        program: UInt32,
        version: UInt32,
        procedure: UInt32,
        args: Data
    ) async throws(NFSError) -> Data {
        let xid = takeXid()
        if program == ONCRPCWire.mountProgram && mountPort > 0 && mountPort != nfsPort {
            guard let host = mountHost, let fp = serverFingerprint else {
                throw .notConnected
            }
            let tempTransport = TLSStreamTransport()
            try await tempTransport.connect(
                host: host,
                port: mountPort,
                identity: identity,
                expectedFingerprint: fp
            )
            defer { Task { await tempTransport.disconnect() } }
            return try await tempTransport.callRaw(
                xid: xid,
                program: program,
                version: version,
                procedure: procedure,
                body: args
            )
        }
        guard rootFH != nil else { throw .notConnected }
        return try await nfsTransport.callRaw(
            xid: xid,
            program: program,
            version: version,
            procedure: procedure,
            body: args
        )
    }

    // MARK: - Path-level Convenience API

    public func stat(path rawPath: String) async throws(NFSError) -> NFSAttr {
        let norm = try normalizePath(rawPath)
        let fh = try await resolveHandle(norm)
        return try await getattr(fh)
    }

    public func listDirectory(path rawPath: String) async throws(NFSError) -> [NFSDirEntry] {
        let norm = try normalizePath(rawPath)
        let dirFH = try await resolveHandle(norm)
        let entries = try await readdirplus(dir: dirFH)
        for entry in entries {
            if let handle = entry.handle {
                let childPath = norm == "/" ? "/\(entry.name)" : "\(norm)/\(entry.name)"
                handleCache[childPath] = (handle, entry.attr)
            }
        }
        return entries
    }

    public func readFile(path rawPath: String, offset: UInt64 = 0, length: Int) async throws(NFSError) -> Data {
        let norm = try normalizePath(rawPath)
        let fh = try await resolveHandle(norm)
        return try await read(fh, offset: offset, length: length)
    }

    public func writeFile(path rawPath: String, data: Data) async throws(NFSError) {
        let norm = try normalizePath(rawPath)
        guard norm != "/" else { throw .invalidPath(rawPath) }
        let (parentPath, name) = splitParentAndName(norm)
        let dirFH = try await resolveHandle(parentPath)
        let fileFH = try await create(dir: dirFH, name: name)
        _ = try? await setattrSize(fileFH, size: 0)
        if !data.isEmpty {
            _ = try await write(fileFH, offset: 0, data: data)
        }
        handleCache[norm] = (fileFH, nil)
    }

    public func createDirectory(path rawPath: String) async throws(NFSError) {
        let norm = try normalizePath(rawPath)
        guard norm != "/" else { throw .invalidPath(rawPath) }
        let (parentPath, name) = splitParentAndName(norm)
        let dirFH = try await resolveHandle(parentPath)
        let createdFH = try await mkdir(dir: dirFH, name: name)
        handleCache[norm] = (createdFH, nil)
    }

    public func delete(path rawPath: String) async throws(NFSError) {
        let norm = try normalizePath(rawPath)
        guard norm != "/" else { throw .invalidPath(rawPath) }
        let (parentPath, name) = splitParentAndName(norm)
        let parentFH = try await resolveHandle(parentPath)
        let attr = try await stat(path: norm)
        if attr.type.isDirectory {
            let children = try await listDirectory(path: norm)
            for child in children {
                let childPath = "\(norm)/\(child.name)"
                try await delete(path: childPath)
            }
            try await rmdir(dir: parentFH, name: name)
        } else {
            try await remove(dir: parentFH, name: name)
        }
        invalidatePrefix(norm)
    }

    public func move(from fromRaw: String, to toRaw: String) async throws(NFSError) {
        let fromNorm = try normalizePath(fromRaw)
        let toNorm = try normalizePath(toRaw)
        guard fromNorm != "/", toNorm != "/" else { throw .invalidPath(fromRaw) }
        let (fromParent, fromName) = splitParentAndName(fromNorm)
        let (toParent, toName) = splitParentAndName(toNorm)
        let fromDirFH = try await resolveHandle(fromParent)
        let toDirFH = try await resolveHandle(toParent)
        try await rename(fromDir: fromDirFH, fromName: fromName, toDir: toDirFH, toName: toName)
        invalidatePrefix(fromNorm)
        invalidatePrefix(toNorm)
    }

    public func fsstat() async throws(NFSError) -> NFSFSStat {
        guard let rootFH else { throw .notConnected }
        var arg = XDRWriter()
        arg.writeOpaque(rootFH)
        var reply = try await callNFS(procedure: 18, body: arg.data)
        let status = try reply.readUInt32()
        guard status == 0 else { throw .nfsStatus(status) }
        _ = try ONCRPCWire.decodePostOpAttr(&reply)
        let tbytes = try reply.readUInt64()
        let fbytes = try reply.readUInt64()
        let abytes = try reply.readUInt64()
        _ = try reply.readUInt64() // tfiles
        _ = try reply.readUInt64() // ffiles
        _ = try reply.readUInt64() // afiles
        _ = try reply.readUInt32() // invarsec
        return NFSFSStat(totalBytes: tbytes, freeBytes: fbytes, availableBytes: abytes)
    }

    // MARK: - Raw NFSv3 Procedures

    public func getattr(_ fh: Data) async throws(NFSError) -> NFSAttr {
        var arg = XDRWriter()
        arg.writeOpaque(fh)
        var reply = try await callNFS(procedure: 1, body: arg.data)
        let status = try reply.readUInt32()
        guard status == 0 else { throw .nfsStatus(status) }
        return try ONCRPCWire.decodeFattr3(&reply)
    }

    public func setattrSize(_ fh: Data, size: UInt64) async throws(NFSError) -> NFSAttr? {
        var arg = XDRWriter()
        arg.writeOpaque(fh)
        arg.writeFixedBytes(ONCRPCWire.encodeUncheckedSattr3(size: size))
        arg.writeBool(false) // guard check false
        var reply = try await callNFS(procedure: 2, body: arg.data)
        let status = try reply.readUInt32()
        guard status == 0 else { throw .nfsStatus(status) }
        _ = try? ONCRPCWire.skipWCCData(&reply)
        return nil
    }

    public func lookup(dir: Data, name: String) async throws(NFSError) -> (fh: Data, attr: NFSAttr?) {
        var arg = XDRWriter()
        arg.writeOpaque(dir)
        arg.writeString(name)
        var reply = try await callNFS(procedure: 3, body: arg.data)
        let status = try reply.readUInt32()
        guard status == 0 else { throw .nfsStatus(status) }
        let fh = try reply.readOpaque()
        let attr = try ONCRPCWire.decodePostOpAttr(&reply)
        _ = try? ONCRPCWire.decodePostOpAttr(&reply)
        return (fh, attr)
    }

    public func read(_ fh: Data, offset: UInt64, length: Int) async throws(NFSError) -> Data {
        guard length > 0 else { return Data() }
        var result = Data()
        var currentOffset = offset
        var remaining = length
        let maxChunk = 65_536

        while remaining > 0 {
            let chunkReq = min(remaining, maxChunk)
            var arg = XDRWriter()
            arg.writeOpaque(fh)
            arg.writeUInt64(currentOffset)
            arg.writeUInt32(UInt32(chunkReq))

            var reply = try await callNFS(procedure: 6, body: arg.data)
            let status = try reply.readUInt32()
            guard status == 0 else { throw .nfsStatus(status) }
            _ = try ONCRPCWire.decodePostOpAttr(&reply)
            let count = Int(try reply.readUInt32())
            let eof = try reply.readBool()
            let chunk = try reply.readOpaque()
            let actual = chunk.prefix(count)
            result.append(actual)
            currentOffset += UInt64(actual.count)
            remaining -= actual.count
            if eof || actual.isEmpty {
                break
            }
        }
        return result
    }

    @discardableResult
    public func write(_ fh: Data, offset: UInt64, data: Data) async throws(NFSError) -> UInt64 {
        var writtenTotal: UInt64 = 0
        var idx = data.startIndex
        let chunkLimit = 65_536

        while idx < data.endIndex {
            let end = data.index(idx, offsetBy: min(chunkLimit, data.distance(from: idx, to: data.endIndex)))
            let slice = Data(data[idx..<end])

            var arg = XDRWriter()
            arg.writeOpaque(fh)
            arg.writeUInt64(offset + writtenTotal)
            arg.writeUInt32(UInt32(slice.count))
            arg.writeUInt32(2) // FILE_SYNC
            arg.writeOpaque(slice)

            var reply = try await callNFS(procedure: 7, body: arg.data)
            let status = try reply.readUInt32()
            guard status == 0 else { throw .nfsStatus(status) }
            try ONCRPCWire.skipWCCData(&reply)
            let written = UInt64(try reply.readUInt32())
            writtenTotal += written
            idx = end
        }
        return writtenTotal
    }

    public func create(dir: Data, name: String) async throws(NFSError) -> Data {
        var arg = XDRWriter()
        arg.writeOpaque(dir)
        arg.writeString(name)
        arg.writeUInt32(0) // UNCHECKED
        arg.writeFixedBytes(ONCRPCWire.encodeUncheckedSattr3(mode: 0o644))
        var reply = try await callNFS(procedure: 8, body: arg.data)
        let status = try reply.readUInt32()
        guard status == 0 else { throw .nfsStatus(status) }
        guard let fh = try ONCRPCWire.decodePostOpFH(&reply) else {
            throw .protocolError("CREATE returned no file handle")
        }
        return fh
    }

    public func mkdir(dir: Data, name: String) async throws(NFSError) -> Data {
        var arg = XDRWriter()
        arg.writeOpaque(dir)
        arg.writeString(name)
        arg.writeFixedBytes(ONCRPCWire.encodeUncheckedSattr3(mode: 0o755))
        var reply = try await callNFS(procedure: 9, body: arg.data)
        let status = try reply.readUInt32()
        guard status == 0 else { throw .nfsStatus(status) }
        guard let fh = try ONCRPCWire.decodePostOpFH(&reply) else {
            throw .protocolError("MKDIR returned no file handle")
        }
        return fh
    }

    public func remove(dir: Data, name: String) async throws(NFSError) {
        var arg = XDRWriter()
        arg.writeOpaque(dir)
        arg.writeString(name)
        var reply = try await callNFS(procedure: 12, body: arg.data)
        let status = try reply.readUInt32()
        guard status == 0 else { throw .nfsStatus(status) }
    }

    public func rmdir(dir: Data, name: String) async throws(NFSError) {
        var arg = XDRWriter()
        arg.writeOpaque(dir)
        arg.writeString(name)
        var reply = try await callNFS(procedure: 13, body: arg.data)
        let status = try reply.readUInt32()
        guard status == 0 else { throw .nfsStatus(status) }
    }

    public func rename(fromDir: Data, fromName: String, toDir: Data, toName: String) async throws(NFSError) {
        var arg = XDRWriter()
        arg.writeOpaque(fromDir)
        arg.writeString(fromName)
        arg.writeOpaque(toDir)
        arg.writeString(toName)
        var reply = try await callNFS(procedure: 14, body: arg.data)
        let status = try reply.readUInt32()
        guard status == 0 else { throw .nfsStatus(status) }
    }

    public func readdirplus(dir: Data) async throws(NFSError) -> [NFSDirEntry] {
        var entries: [NFSDirEntry] = []
        var cookie: UInt64 = 0
        var cookieVerf = Data(repeating: 0, count: 8)

        while true {
            var arg = XDRWriter()
            arg.writeOpaque(dir)
            arg.writeUInt64(cookie)
            arg.writeFixedBytes(cookieVerf)
            arg.writeUInt32(8192)
            arg.writeUInt32(65_536)

            var reply = try await callNFS(procedure: 17, body: arg.data)
            let status = try reply.readUInt32()
            guard status == 0 else { throw .nfsStatus(status) }
            _ = try ONCRPCWire.decodePostOpAttr(&reply)
            cookieVerf = try reply.readFixed(8)

            var batchCount = 0
            while try reply.readBool() {
                let fileId = try reply.readUInt64()
                let name = try reply.readString()
                let entryCookie = try reply.readUInt64()
                let attr = try ONCRPCWire.decodePostOpAttr(&reply)
                let fh = try ONCRPCWire.decodePostOpFH(&reply)
                cookie = entryCookie
                batchCount += 1
                if name != "." && name != ".." {
                    entries.append(NFSDirEntry(name: name, fileId: fileId, handle: fh, attr: attr))
                }
            }
            let eof = try reply.readBool()
            if eof || batchCount == 0 {
                break
            }
        }
        return entries
    }

    // MARK: - Internal Helpers

    private func takeXid() -> UInt32 {
        let val = nextXid
        nextXid &+= 1
        if nextXid == 0 { nextXid = 1 }
        return val
    }

    private func callNFS(procedure: UInt32, body: Data) async throws(NFSError) -> XDRReader {
        guard rootFH != nil else { throw .notConnected }
        return try await nfsTransport.call(
            xid: takeXid(),
            program: ONCRPCWire.nfsProgram,
            version: ONCRPCWire.nfsVersion,
            procedure: procedure,
            body: body
        )
    }

    private func resolveHandle(_ normalizedPath: String) async throws(NFSError) -> Data {
        if let cached = handleCache[normalizedPath] {
            return cached.fh
        }
        guard let rootFH else { throw .notConnected }
        if normalizedPath == "/" {
            return rootFH
        }

        let parts = normalizedPath.split(separator: "/").map(String.init)
        var currentFH = rootFH
        var currentPath = ""
        for part in parts {
            currentPath += "/\(part)"
            if let cached = handleCache[currentPath] {
                currentFH = cached.fh
                continue
            }
            do {
                let res = try await lookup(dir: currentFH, name: part)
                handleCache[currentPath] = res
                currentFH = res.fh
            } catch {
                // Invalidate parent path if stale handle caused lookup failure.
                if case .nfsStatus(let code) = error, code == 70 { // NFS3ERR_STALE
                    handleCache.removeAll()
                }
                throw error
            }
        }
        return currentFH
    }

    private func normalizePath(_ raw: String) throws(NFSError) -> String {
        let components = raw.split(separator: "/").map(String.init)
        var stack: [String] = []
        for comp in components {
            if comp.isEmpty || comp == "." { continue }
            if comp == ".." {
                throw .invalidPath(raw)
            }
            stack.append(comp)
        }
        return "/" + stack.joined(separator: "/")
    }

    private func splitParentAndName(_ normalizedPath: String) -> (String, String) {
        let parts = normalizedPath.split(separator: "/").map(String.init)
        let name = parts.last ?? ""
        let parent = "/" + parts.dropLast().joined(separator: "/")
        return (parent.isEmpty ? "/" : parent, name)
    }

    private func invalidatePrefix(_ normalizedPath: String) {
        let prefix = normalizedPath + "/"
        handleCache = handleCache.filter { key, _ in
            key != normalizedPath && !key.hasPrefix(prefix)
        }
    }
}
