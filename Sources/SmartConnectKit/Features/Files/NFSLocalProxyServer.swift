import Dispatch
import Foundation
import Network
import os

public protocol NFSRPCUpstream: Sendable {
    func currentExportPath() async -> String
    func cachedRootHandle() async -> Data?
    func forwardRPC(program: UInt32, version: UInt32, procedure: UInt32, args: Data) async throws -> Data
}

extension NFSRPCUpstream {
    public func cachedRootHandle() async -> Data? { nil }
}

/// Plain-TCP ONC-RPC proxy listening on `127.0.0.1` so macOS's native kernel `nfs.kext`
/// client (`/sbin/mount_nfs` / `NetFSMountURLSync`) can mount the phone's mutual-TLS NFSv3 export
/// directly under `/Volumes/Phone - <DeviceName>` with zero third-party kernel/FUSE extensions.
public actor NFSLocalProxyServer {
    private static let logger = Logger(subsystem: "com.smartconnectmac.app", category: "NFSProxy")
    private static let ioQueue = DispatchQueue(label: "com.smartconnectmac.nfs-proxy", qos: .userInitiated)

    private let upstream: any NFSRPCUpstream
    private let exportAlias: String
    private var listener: NWListener?
    private var activeConnections: [UUID: NFSProxyClientConnection] = [:]

    public private(set) var port: UInt16 = 0

    public init(upstream: any NFSRPCUpstream, exportAlias: String) {
        self.upstream = upstream
        self.exportAlias = Self.normalizeExportPath(exportAlias)
    }

    public func start() async throws -> UInt16 {
        if listener != nil, port > 0 {
            return port
        }

        let params = NWParameters.tcp
        params.allowLocalEndpointReuse = true
        params.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)

        let newListener = try NWListener(using: params)
        self.listener = newListener

        let assignedPort: UInt16 = try await withCheckedThrowingContinuation { continuation in
            let guardOnce = NFSProxyOnceFlag()
            newListener.stateUpdateHandler = { [weak self] state in
                switch state {
                case .ready:
                    if guardOnce.mark(), let p = newListener.port?.rawValue {
                        continuation.resume(returning: p)
                    }
                case .failed(let error):
                    if guardOnce.mark() {
                        continuation.resume(throwing: error)
                    }
                    Task { await self?.stop() }
                case .cancelled:
                    if guardOnce.mark() {
                        continuation.resume(throwing: NFSError.notConnected)
                    }
                default:
                    break
                }
            }
            newListener.newConnectionHandler = { [weak self] conn in
                guard let self else {
                    conn.cancel()
                    return
                }
                Task { await self.accept(conn) }
            }
            newListener.start(queue: Self.ioQueue)
        }

        self.port = assignedPort
        Self.logger.notice("NFS local proxy listening on 127.0.0.1:\(assignedPort, privacy: .public) for \(self.exportAlias, privacy: .public)")
        return assignedPort
    }

    public func stop() {
        listener?.cancel()
        listener = nil
        port = 0
        for (_, conn) in activeConnections {
            conn.cancel()
        }
        activeConnections.removeAll()
    }

    // MARK: - Connection Loop

    private func accept(_ nwConn: NWConnection) {
        let id = UUID()
        let client = NFSProxyClientConnection(connection: nwConn, queue: Self.ioQueue)
        activeConnections[id] = client
        Task { [weak self] in
            await client.start()
            await self?.serveLoop(on: client)
            await self?.removeConnection(id)
        }
    }

    private func removeConnection(_ id: UUID) {
        activeConnections.removeValue(forKey: id)
    }

    private func serveLoop(on client: NFSProxyClientConnection) async {
        while let rawCall = await client.readRPCRecord() {
            guard let reply = await handleRawCall(rawCall) else {
                break
            }
            let framed = Self.frameRPCRecord(reply)
            let ok = await client.sendRaw(framed)
            if !ok {
                break
            }
        }
        client.cancel()
    }

    // MARK: - ONC-RPC Dispatch (Internal for Unit Testing)

    func handleRawCall(_ rawCall: Data) async -> Data? {
        guard let call = Self.parseRPCCall(rawCall) else {
            return nil
        }

        switch call.program {
        case ONCRPCWire.mountProgram:
            return await handleMountCall(call)
        case ONCRPCWire.nfsProgram:
            return await handleNFSCall(call)
        default:
            return Self.encodeAcceptedReply(xid: call.xid, acceptStat: 1) // PROG_UNAVAIL
        }
    }

    private func handleMountCall(_ call: RPCCallHeader) async -> Data {
        guard call.version == ONCRPCWire.mountVersion else {
            return Self.encodeProgMismatchReply(xid: call.xid, low: ONCRPCWire.mountVersion, high: ONCRPCWire.mountVersion)
        }

        switch call.procedure {
        case 0: // MOUNTPROC3_NULL
            return Self.encodeAcceptedReply(xid: call.xid, acceptStat: 0)

        case 1: // MOUNTPROC3_MNT
            if let fh = await upstream.cachedRootHandle() {
                var body = XDRWriter()
                body.writeUInt32(0) // MNT3_OK
                body.writeOpaque(fh)
                body.writeUInt32(2) // 2 auth flavors
                body.writeUInt32(1) // AUTH_SYS
                body.writeUInt32(0) // AUTH_NONE
                return Self.encodeAcceptedReply(xid: call.xid, acceptStat: 0, body: body.data)
            }
            let remoteExport = await upstream.currentExportPath()
            var rewrittenArg = XDRWriter()
            rewrittenArg.writeString(remoteExport)
            do {
                let upstreamReply = try await upstream.forwardRPC(
                    program: ONCRPCWire.mountProgram,
                    version: ONCRPCWire.mountVersion,
                    procedure: 1,
                    args: rewrittenArg.data
                )
                return Self.normalizeMountReply(upstreamReply, clientXID: call.xid)
            } catch {
                Self.logger.error("Upstream MOUNT MNT failed: \(String(describing: error), privacy: .public)")
                return Self.encodeAcceptedReply(xid: call.xid, acceptStat: 5) // SYSTEM_ERR
            }

        case 3, 4: // MOUNTPROC3_UMNT / MOUNTPROC3_UMNTALL (never block local unmount)
            return Self.encodeAcceptedReply(xid: call.xid, acceptStat: 0)

        case 5: // MOUNTPROC3_EXPORT
            var body = XDRWriter()
            body.writeBool(true) // exportnode value follows
            body.writeString(exportAlias)
            body.writeBool(false) // groups list empty (world-export to localhost)
            body.writeBool(false) // next exportnode = null
            return Self.encodeAcceptedReply(xid: call.xid, acceptStat: 0, body: body.data)

        default:
            return Self.encodeAcceptedReply(xid: call.xid, acceptStat: 3) // PROC_UNAVAIL
        }
    }

    private func handleNFSCall(_ call: RPCCallHeader) async -> Data {
        guard call.version == ONCRPCWire.nfsVersion else {
            return Self.encodeProgMismatchReply(xid: call.xid, low: ONCRPCWire.nfsVersion, high: ONCRPCWire.nfsVersion)
        }

        if call.procedure == 0 { // NFSPROC3_NULL
            return Self.encodeAcceptedReply(xid: call.xid, acceptStat: 0)
        }

        do {
            let upstreamReply = try await upstream.forwardRPC(
                program: ONCRPCWire.nfsProgram,
                version: ONCRPCWire.nfsVersion,
                procedure: call.procedure,
                args: call.args
            )
            if Self.shouldSynthesizeFallback(upstreamReply: upstreamReply),
               let synthetic = Self.synthesizeNFSFallback(xid: call.xid, procedure: call.procedure, args: call.args)
            {
                return synthetic
            }
            return Self.patchReplyXID(upstreamReply, xid: call.xid)
        } catch {
            Self.logger.error("Upstream NFS proc \(call.procedure, privacy: .public) failed: \(String(describing: error), privacy: .public)")
            return Self.encodeAcceptedReply(xid: call.xid, acceptStat: 5) // SYSTEM_ERR
        }
    }

    // MARK: - XDR / ONC-RPC Packet Helpers

    struct RPCCallHeader: Sendable {
        let xid: UInt32
        let program: UInt32
        let version: UInt32
        let procedure: UInt32
        let args: Data
    }

    static func parseRPCCall(_ data: Data) -> RPCCallHeader? {
        var reader = XDRReader(data: data)
        guard let xid = try? reader.readUInt32(),
              let msgType = try? reader.readUInt32(), msgType == 0,
              let rpcVers = try? reader.readUInt32(), rpcVers == 2,
              let program = try? reader.readUInt32(),
              let version = try? reader.readUInt32(),
              let procedure = try? reader.readUInt32(),
              (try? reader.readUInt32()) != nil, // cred flavor
              (try? reader.readOpaque()) != nil, // cred body
              (try? reader.readUInt32()) != nil, // verf flavor
              (try? reader.readOpaque()) != nil // verf body
        else {
            return nil
        }
        let args = reader.remaining > 0 ? Data(data[reader.offset...]) : Data()
        return RPCCallHeader(xid: xid, program: program, version: version, procedure: procedure, args: args)
    }

    static func frameRPCRecord(_ payload: Data) -> Data {
        var out = XDRWriter()
        out.writeUInt32(0x8000_0000 | UInt32(payload.count))
        out.writeFixedBytes(payload)
        return out.data
    }

    static func encodeAcceptedReply(xid: UInt32, acceptStat: UInt32, body: Data = Data()) -> Data {
        var w = XDRWriter()
        w.writeUInt32(xid)
        w.writeUInt32(1) // REPLY
        w.writeUInt32(0) // MSG_ACCEPTED
        w.writeUInt32(0) // verf AUTH_NONE
        w.writeUInt32(0) // verf len 0
        w.writeUInt32(acceptStat)
        if !body.isEmpty {
            w.writeFixedBytes(body)
        }
        return w.data
    }

    static func encodeProgMismatchReply(xid: UInt32, low: UInt32, high: UInt32) -> Data {
        var body = XDRWriter()
        body.writeUInt32(low)
        body.writeUInt32(high)
        return encodeAcceptedReply(xid: xid, acceptStat: 2, body: body.data) // PROG_MISMATCH
    }

    static func patchReplyXID(_ reply: Data, xid: UInt32) -> Data {
        guard reply.count >= 4 else { return reply }
        var copy = Data(reply)
        var be = xid.bigEndian
        withUnsafeBytes(of: &be) { bytes in
            copy.replaceSubrange(0..<4, with: bytes)
        }
        return copy
    }

    /// Ensures MNT3_OK advertises both AUTH_SYS (1) and AUTH_NONE (0) so macOS `mount_nfs` accepts it.
    static func normalizeMountReply(_ reply: Data, clientXID: UInt32) -> Data {
        let patched = patchReplyXID(reply, xid: clientXID)
        var reader = XDRReader(data: patched)
        guard (try? reader.readUInt32()) != nil, // xid
              let msgType = try? reader.readUInt32(), msgType == 1,
              let replyStat = try? reader.readUInt32(), replyStat == 0,
              (try? reader.readUInt32()) != nil, // verf flavor
              (try? reader.readOpaque()) != nil, // verf body
              let acceptStat = try? reader.readUInt32(), acceptStat == 0
        else {
            return patched
        }

        guard let mntStatus = try? reader.readUInt32(), mntStatus == 0,
              let fhandle = try? reader.readOpaque()
        else {
            return patched
        }

        let count = Int((try? reader.readUInt32()) ?? 0)
        var flavors: [UInt32] = []
        flavors.reserveCapacity(count)
        for _ in 0..<count {
            if let f = try? reader.readUInt32() {
                flavors.append(f)
            }
        }
        if flavors.contains(1) && flavors.contains(0) {
            return patched
        }
        var updatedFlavors = flavors
        if !updatedFlavors.contains(1) { updatedFlavors.insert(1, at: 0) }
        if !updatedFlavors.contains(0) { updatedFlavors.append(0) }

        var body = XDRWriter()
        body.writeUInt32(0) // MNT3_OK
        body.writeOpaque(fhandle)
        body.writeUInt32(UInt32(updatedFlavors.count))
        for flavor in updatedFlavors {
            body.writeUInt32(flavor)
        }
        return encodeAcceptedReply(xid: clientXID, acceptStat: 0, body: body.data)
    }

    static func shouldSynthesizeFallback(upstreamReply: Data) -> Bool {
        var reader = XDRReader(data: upstreamReply)
        guard (try? reader.readUInt32()) != nil, // xid
              let msgType = try? reader.readUInt32(), msgType == 1,
              let replyStat = try? reader.readUInt32(), replyStat == 0,
              (try? reader.readUInt32()) != nil, // verf flavor
              (try? reader.readOpaque()) != nil, // verf body
              let acceptStat = try? reader.readUInt32()
        else {
            return false
        }
        if acceptStat == 3 { // PROC_UNAVAIL
            return true
        }
        if acceptStat == 0, let nfsStatus = try? reader.readUInt32(), nfsStatus == 10_004 { // NFS3ERR_NOTSUPP
            return true
        }
        return false
    }

    static func synthesizeNFSFallback(xid: UInt32, procedure: UInt32, args: Data) -> Data? {
        var body = XDRWriter()
        switch procedure {
        case 4: // NFSPROC3_ACCESS
            var r = XDRReader(data: args)
            guard (try? r.readOpaque()) != nil, // nfs_fh3
                  let requested = try? r.readUInt32()
            else {
                return nil
            }
            body.writeUInt32(0) // NFS3_OK
            body.writeBool(false) // post_op_attr
            body.writeUInt32(requested)
            return encodeAcceptedReply(xid: xid, acceptStat: 0, body: body.data)

        case 19: // NFSPROC3_FSINFO
            body.writeUInt32(0) // NFS3_OK
            body.writeBool(false) // obj_attributes (post_op_attr)
            body.writeUInt32(65_536) // rtmax
            body.writeUInt32(65_536) // rtpref
            body.writeUInt32(4_096)  // rtmult
            body.writeUInt32(65_536) // wtmax
            body.writeUInt32(65_536) // wtpref
            body.writeUInt32(4_096)  // wtmult
            body.writeUInt32(32_768) // dtpref
            body.writeUInt64(UInt64.max) // maxfilesize
            body.writeUInt32(1) // time_delta.seconds
            body.writeUInt32(0) // time_delta.nseconds
            body.writeUInt32(0x0018) // FSF3_HOMOGENEOUS | FSF3_CANSETTIME
            return encodeAcceptedReply(xid: xid, acceptStat: 0, body: body.data)

        case 20: // NFSPROC3_PATHCONF
            body.writeUInt32(0) // NFS3_OK
            body.writeBool(false) // obj_attributes (post_op_attr)
            body.writeUInt32(1) // linkmax
            body.writeUInt32(255) // name_max
            body.writeBool(true) // no_trunc
            body.writeBool(true) // chown_restricted
            body.writeBool(true) // case_insensitive
            body.writeBool(true) // case_preserving
            return encodeAcceptedReply(xid: xid, acceptStat: 0, body: body.data)

        case 21: // NFSPROC3_COMMIT
            body.writeUInt32(0) // NFS3_OK
            body.writeBool(false) // pre_op_attr
            body.writeBool(false) // post_op_attr
            body.writeFixedBytes(Data(repeating: 0, count: 8)) // writeverf3
            return encodeAcceptedReply(xid: xid, acceptStat: 0, body: body.data)

        default:
            return nil
        }
    }

    static func normalizeExportPath(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: CharacterSet(charactersIn: "/ \t\r\n"))
        return trimmed.isEmpty ? "/Phone" : "/\(trimmed)"
    }
}

// MARK: - Plain-TCP Record-Marked Client Connection

private actor NFSProxyClientConnection {
    private static let maxRecordBytes = 4 * 1024 * 1024

    private let connection: NWConnection
    private let queue: DispatchQueue
    private var buffer = Data()

    init(connection: NWConnection, queue: DispatchQueue) {
        self.connection = connection
        self.queue = queue
    }

    func start() async {
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            let once = NFSProxyOnceFlag()
            connection.stateUpdateHandler = { state in
                switch state {
                case .ready, .failed, .cancelled:
                    if once.mark() {
                        cont.resume()
                    }
                default:
                    break
                }
            }
            connection.start(queue: queue)
        }
    }

    nonisolated func cancel() {
        connection.cancel()
    }

    func readRPCRecord() async -> Data? {
        var record = Data()
        while true {
            guard let headerData = await readExact(4) else { return nil }
            let b0 = UInt32(headerData[0])
            let b1 = UInt32(headerData[1])
            let b2 = UInt32(headerData[2])
            let b3 = UInt32(headerData[3])
            let header = (b0 << 24) | (b1 << 16) | (b2 << 8) | b3
            let isLast = (header & 0x8000_0000) != 0
            let length = Int(header & 0x7FFF_FFFF)
            guard length >= 0, record.count + length <= Self.maxRecordBytes else {
                return nil
            }
            if length > 0 {
                guard let fragment = await readExact(length) else { return nil }
                record.append(fragment)
            }
            if isLast {
                return record
            }
        }
    }

    func sendRaw(_ data: Data) async -> Bool {
        await withCheckedContinuation { continuation in
            connection.send(content: data, completion: .contentProcessed { error in
                continuation.resume(returning: error == nil)
            })
        }
    }

    private func readExact(_ count: Int) async -> Data? {
        while buffer.count < count {
            guard let chunk = await receiveMore(), !chunk.isEmpty else {
                return nil
            }
            buffer.append(chunk)
        }
        let prefix = Data(buffer.prefix(count))
        buffer.removeFirst(count)
        return prefix
    }

    private func receiveMore() async -> Data? {
        await withCheckedContinuation { continuation in
            connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { content, _, _, error in
                if let content, !content.isEmpty {
                    continuation.resume(returning: content)
                } else if error != nil {
                    continuation.resume(returning: nil)
                } else {
                    continuation.resume(returning: nil)
                }
            }
        }
    }
}

private final class NFSProxyOnceFlag: @unchecked Sendable {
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
