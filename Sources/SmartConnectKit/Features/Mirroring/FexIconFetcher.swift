import Compression
import CryptoKit
import Foundation
import Network
import os
import Security

// MARK: - Local app icon cache

public enum AppIconCache {
    public static let cacheDirectory: URL = {
        let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
        return base
            .appendingPathComponent("SmartConnectMac", isDirectory: true)
            .appendingPathComponent("app-icons", isDirectory: true)
    }()

    public static func iconFileName(for app: PhoneApp) -> String {
        if let name = app.iconName, isSafeIconName(name) {
            return name
        }
        let cmp = app.cmp ?? ""
        if app.userId != 0 {
            return "\(app.userId)_\(app.pkg)_\(cmp).png"
        }
        return "\(app.pkg)_\(cmp).png"
    }

    public static func iconURL(for app: PhoneApp) -> URL? {
        let name = iconFileName(for: app)
        guard isSafeIconName(name) else { return nil }
        let url = cacheDirectory.appendingPathComponent(name, isDirectory: false)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    public static func iconURL(forPackage packageName: String) -> URL? {
        guard !packageName.isEmpty,
              !packageName.contains("/"),
              !packageName.contains("\\"),
              !packageName.contains("\0"),
              let files = try? FileManager.default.contentsOfDirectory(
                  at: cacheDirectory,
                  includingPropertiesForKeys: nil,
                  options: [.skipsHiddenFiles]
              )
        else { return nil }

        let direct = "\(packageName).png"
        let prefixMain = "\(packageName)_"
        let prefixUserZero = "0_\(packageName)_"
        return files.first { url in
            let name = url.lastPathComponent
            guard name.lowercased().hasSuffix(".png") else { return false }
            return name == direct || name.hasPrefix(prefixMain) || name.hasPrefix(prefixUserZero)
        }
    }

    public static func isSafeIconName(_ name: String) -> Bool {
        !name.isEmpty
            && name.count <= 255
            && !name.hasPrefix(".")
            && !name.contains("/")
            && !name.contains("\\")
            && !name.contains("\0")
            && name.lowercased().hasSuffix(".png")
    }
}

// MARK: - Fex WebSocket text frame

/// `<kind>:<id>:<name>[?<json>]` as used on the phone's `/websocket` fex server.
public struct FexFrame: Equatable, Sendable {
    public enum Kind: String, Sendable { case action, ack }
    public enum Name: String, Sendable { case versionNegotiation, sendRequest, status, message }

    public let kind: Kind
    public let id: String
    public let name: Name
    public let payload: String?

    public init(kind: Kind, id: String, name: Name, payload: String? = nil) {
        self.kind = kind
        self.id = id
        self.name = name
        self.payload = payload
    }

    public static func parse(_ text: String) -> FexFrame? {
        let parts = text.split(separator: ":", maxSplits: 2, omittingEmptySubsequences: false)
        guard parts.count == 3,
              let kind = Kind(rawValue: String(parts[0])),
              !parts[1].isEmpty
        else { return nil }
        let id = String(parts[1])
        let rest = String(parts[2])
        let namePart: String
        let payloadPart: String?
        if let q = rest.firstIndex(of: "?") {
            namePart = String(rest[..<q])
            let rawJSON = String(rest[rest.index(after: q)...])
            payloadPart = (rawJSON.hasPrefix("{") && rawJSON.hasSuffix("}")) ? rawJSON : nil
        } else {
            namePart = rest
            payloadPart = nil
        }
        guard let name = Name(rawValue: namePart) else { return nil }
        return FexFrame(kind: kind, id: id, name: name, payload: payloadPart)
    }

    public var encoded: String {
        if let payload {
            return "\(kind.rawValue):\(id):\(name.rawValue)?\(payload)"
        }
        return "\(kind.rawValue):\(id):\(name.rawValue)"
    }
}

private struct FexVersionNegotiation: Codable, Sendable {
    let version: Int
}

private struct FexSendRequest: Decodable, Sendable {
    let id: String
    let totalSize: Int?
    let fileCount: Int?
}

private struct FexStatus: Encodable, Sendable {
    let taskId: String
    let type: Int
    let reason: String
}

// MARK: - Fex icon fetcher

/// Pulls the zipped app-icon bundle offered alongside Service 17 `cmd 1`
/// (`docs/protocol/app-streaming.md#service-17-app-list` and `fex/src/client.rs`).
public actor FexIconFetcher {
    private static let logger = Logger(subsystem: "com.smartconnectmac.app", category: "Fex")
    private static let maxArchiveBytes = 64 * 1024 * 1024
    private static let pngMagic: [UInt8] = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]

    private var inFlight = false

    public init() {}

    /// Downloads and extracts app icons into `AppIconCache.cacheDirectory`. Returns count of new/updated files.
    @discardableResult
    public func fetchIcons(host: String, port: UInt16, fingerprintHex: String,
                           token: String) async throws(TransportError) -> Int
    {
        guard !inFlight else { return 0 }
        inFlight = true
        defer { inFlight = false }

        let expectedHex = fingerprintHex.lowercased()
        let formattedHost = host.contains(":") ? "[\(host)]" : host
        guard let wsURL = URL(string: "wss://\(formattedHost):\(port)/websocket") else {
            throw .connectionFailed("invalid fex WebSocket URL")
        }

        let tlsOptions = NWProtocolTLS.Options()
        sec_protocol_options_set_verify_block(
            tlsOptions.securityProtocolOptions,
            { _, trust, complete in
                let secTrust = sec_trust_copy_ref(trust).takeRetainedValue()
                complete(Self.verifyCertificateChain(secTrust, expectedSHA256Hex: expectedHex))
            },
            NetworkExecutor.queue
        )

        let wsOptions = NWProtocolWebSocket.Options()
        wsOptions.autoReplyPing = true
        wsOptions.maximumMessageSize = 4 * 1024 * 1024

        let params = NWParameters(tls: tlsOptions, tcp: .init())
        params.defaultProtocolStack.applicationProtocols.insert(wsOptions, at: 0)

        let ws = WebSocketConnection(connection: NWConnection(to: .url(wsURL), using: params))
        do {
            try await ws.waitUntilReady(timeout: .seconds(10))
            let req = try await negotiateAndAwaitOffer(on: ws)
            if let total = req.totalSize, total > Self.maxArchiveBytes {
                throw TransportError.receiveFailed("fex archive too large (\(total) bytes)")
            }

            let archive = try await downloadArchive(host: formattedHost, port: port,
                                                    taskId: req.id, token: token,
                                                    expectedHex: expectedHex)

            // Report status type 1 so the phone fires onComplete and sends cmd 10 (recent apps).
            if let statusData = try? JSONEncoder().encode(FexStatus(taskId: req.id, type: 1, reason: "")) {
                let statusStr = String(decoding: statusData, as: UTF8.self)
                let frame = FexFrame(kind: .action, id: "Client1001", name: .status, payload: statusStr)
                try? await ws.sendText(Data(frame.encoded.utf8))
                // Wait briefly for status ack.
                let ackTask = Task {
                    while !Task.isCancelled {
                        guard case .text(let d) = try await ws.receive() else { break }
                        let s = String(decoding: d, as: UTF8.self)
                        if let f = FexFrame.parse(s), f.kind == .ack, f.name == .status {
                            break
                        }
                    }
                }
                try? await Task.sleep(for: .milliseconds(300))
                ackTask.cancel()
            }
            await ws.close()

            let written = try Self.extractIcons(fromZip: archive)
            Self.logger.notice("fex: extracted \(written, privacy: .public) icon files from \(archive.count, privacy: .public)-byte zip")
            return written
        } catch let err as TransportError {
            await ws.cancel()
            throw err
        } catch {
            await ws.cancel()
            throw .receiveFailed("fex failed: \(error)")
        }
    }

    private func negotiateAndAwaitOffer(on ws: WebSocketConnection) async throws(TransportError) -> FexSendRequest {
        let timer = Task {
            try? await Task.sleep(for: .seconds(15))
            if !Task.isCancelled { await ws.cancel() }
        }
        defer { timer.cancel() }

        while true {
            let msg = try await ws.receive()
            switch msg {
            case .text(let data):
                let text = String(decoding: data, as: UTF8.self)
                guard let frame = FexFrame.parse(text), frame.kind == .action else { continue }
                switch frame.name {
                case .versionNegotiation:
                    let reply = FexFrame(kind: .ack, id: frame.id, name: .versionNegotiation,
                                         payload: #"{"version":1}"#)
                    try await ws.sendText(Data(reply.encoded.utf8))
                case .sendRequest:
                    guard let payload = frame.payload,
                          let req = try? JSONDecoder().decode(FexSendRequest.self, from: Data(payload.utf8))
                    else {
                        throw .receiveFailed("malformed fex sendRequest")
                    }
                    let reply = FexFrame(kind: .ack, id: frame.id, name: .sendRequest, payload: "{}")
                    try await ws.sendText(Data(reply.encoded.utf8))
                    return req
                default:
                    continue
                }
            case .close:
                throw .closed
            case .binary:
                continue
            }
        }
    }

    private func downloadArchive(host: String, port: UInt16, taskId: String,
                                 token: String, expectedHex: String) async throws(TransportError) -> Data
    {
        var components = URLComponents()
        components.scheme = "https"
        components.host = host.trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        components.port = Int(port)
        components.path = "/download"
        var queryItems = [URLQueryItem(name: "taskId", value: taskId)]
        if !token.isEmpty {
            queryItems.append(URLQueryItem(name: "token", value: token))
        }
        components.queryItems = queryItems
        guard let url = components.url else {
            throw .connectionFailed("invalid fex download URL")
        }

        let delegate = PinnedURLSessionDelegate(expectedSHA256Hex: expectedHex)
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 30
        config.timeoutIntervalForResource = 60
        let session = URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }

        let (data, response): (Data, URLResponse)
        do {
            (data, response) = try await session.data(from: url)
        } catch {
            throw .receiveFailed("fex HTTP download failed: \(error)")
        }

        if let http = response as? HTTPURLResponse, http.statusCode != 200 {
            throw .receiveFailed("fex HTTP \(http.statusCode)")
        }
        guard data.starts(with: [0x50, 0x4B]) else { // "PK"
            throw .receiveFailed("fex /download did not return a zip archive")
        }
        return data
    }

    // MARK: TLS Pinning

    static func verifyCertificateChain(_ trust: SecTrust, expectedSHA256Hex: String) -> Bool {
        guard let chain = SecTrustCopyCertificateChain(trust) as? [SecCertificate],
              let leaf = chain.first
        else { return false }
        let der = SecCertificateCopyData(leaf) as Data
        let hex = SHA256.hash(data: der).map { String(format: "%02x", $0) }.joined()
        return hex == expectedSHA256Hex.lowercased()
    }

    // MARK: ZIP extraction

    static func extractIcons(fromZip data: Data,
                             to directory: URL = AppIconCache.cacheDirectory) throws(TransportError) -> Int
    {
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        } catch {
            throw .receiveFailed("creating icon cache dir failed: \(error)")
        }

        let entries = try ZIPReader.entries(in: data)
        var updated = 0
        for entry in entries {
            guard AppIconCache.isSafeIconName(entry.name),
                  entry.data.starts(with: Self.pngMagic)
            else { continue }

            let target = directory.appendingPathComponent(entry.name, isDirectory: false)
            if let existing = try? Data(contentsOf: target), existing == entry.data {
                continue
            }
            do {
                try entry.data.write(to: target, options: .atomic)
                updated += 1
            } catch {
                Self.logger.error("Failed writing icon \(entry.name, privacy: .public): \(error, privacy: .public)")
            }
        }
        return updated
    }
}

// MARK: - URLSession Pinning Delegate

private final class PinnedURLSessionDelegate: NSObject, URLSessionDelegate, Sendable {
    private let expectedSHA256Hex: String

    init(expectedSHA256Hex: String) {
        self.expectedSHA256Hex = expectedSHA256Hex
    }

    func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge)
        async -> (URLSession.AuthChallengeDisposition, URLCredential?)
    {
        guard challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
              let trust = challenge.protectionSpace.serverTrust,
              FexIconFetcher.verifyCertificateChain(trust, expectedSHA256Hex: expectedSHA256Hex)
        else {
            return (.cancelAuthenticationChallenge, nil)
        }
        return (.useCredential, URLCredential(trust: trust))
    }
}

// MARK: - Minimal Pure-Swift ZIP Reader

public enum ZIPReader {
    public struct Entry: Sendable {
        public let name: String
        public let data: Data
    }

    public static func entries(in archive: Data) throws(TransportError) -> [Entry] {
        let bytes = [UInt8](archive)
        guard bytes.count >= 22 else { throw .receiveFailed("zip too small") }

        let searchStart = max(0, bytes.count - 65_557)
        var eocdOffset: Int?
        var idx = bytes.count - 22
        while idx >= searchStart {
            if bytes[idx] == 0x50 && bytes[idx + 1] == 0x4B && bytes[idx + 2] == 0x05 && bytes[idx + 3] == 0x06 {
                eocdOffset = idx
                break
            }
            idx -= 1
        }
        guard let eocd = eocdOffset else { throw .receiveFailed("zip EOCD missing") }

        let entryCount = Int(u16(bytes, eocd + 10))
        let cdOffset = Int(u32(bytes, eocd + 16))
        guard cdOffset >= 0, cdOffset < bytes.count else { throw .receiveFailed("bad zip CD offset") }

        var cursor = cdOffset
        var result: [Entry] = []

        for _ in 0..<entryCount {
            guard cursor + 46 <= bytes.count,
                  u32(bytes, cursor) == 0x0201_4B50
            else { break }

            let method = u16(bytes, cursor + 10)
            let compressedSize = Int(u32(bytes, cursor + 20))
            let uncompressedSize = Int(u32(bytes, cursor + 24))
            let nameLen = Int(u16(bytes, cursor + 28))
            let extraLen = Int(u16(bytes, cursor + 30))
            let commentLen = Int(u16(bytes, cursor + 32))
            let localOffset = Int(u32(bytes, cursor + 42))

            let nameStart = cursor + 46
            guard nameStart + nameLen <= bytes.count else { break }
            let name = String(decoding: bytes[nameStart..<(nameStart + nameLen)], as: UTF8.self)
            cursor = nameStart + nameLen + extraLen + commentLen

            guard localOffset + 30 <= bytes.count,
                  u32(bytes, localOffset) == 0x0403_4B50
            else { continue }

            let localNameLen = Int(u16(bytes, localOffset + 26))
            let localExtraLen = Int(u16(bytes, localOffset + 28))
            let dataStart = localOffset + 30 + localNameLen + localExtraLen
            let dataEnd = dataStart + compressedSize
            guard dataStart >= 0, dataEnd <= bytes.count else { continue }

            let payloadSlice = bytes[dataStart..<dataEnd]
            switch method {
            case 0:
                result.append(Entry(name: name, data: Data(payloadSlice)))
            case 8:
                guard uncompressedSize >= 0, uncompressedSize <= 16 * 1024 * 1024 else { continue }
                if let inflated = inflateRawDeflate(Array(payloadSlice), expectedSize: uncompressedSize) {
                    result.append(Entry(name: name, data: inflated))
                }
            default:
                continue
            }
        }
        return result
    }

    private static func inflateRawDeflate(_ input: [UInt8], expectedSize: Int) -> Data? {
        guard !input.isEmpty else { return Data() }
        let dstCapacity = max(expectedSize, 4096)
        var dst = [UInt8](repeating: 0, count: dstCapacity)
        let decodedCount = input.withUnsafeBytes { srcPtr in
            dst.withUnsafeMutableBytes { dstPtr in
                compression_decode_buffer(
                    dstPtr.bindMemory(to: UInt8.self).baseAddress!,
                    dstCapacity,
                    srcPtr.bindMemory(to: UInt8.self).baseAddress!,
                    input.count,
                    nil,
                    COMPRESSION_ZLIB
                )
            }
        }
        guard decodedCount > 0 else { return nil }
        return Data(dst.prefix(decodedCount))
    }

    private static func u16(_ b: [UInt8], _ o: Int) -> UInt16 {
        UInt16(b[o]) | (UInt16(b[o + 1]) << 8)
    }

    private static func u32(_ b: [UInt8], _ o: Int) -> UInt32 {
        UInt32(b[o]) | (UInt32(b[o + 1]) << 8) | (UInt32(b[o + 2]) << 16) | (UInt32(b[o + 3]) << 24)
    }
}
