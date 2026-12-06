import CoreGraphics
import CryptoKit
import Foundation
import Testing
@testable import SmartConnectKit

@Suite("SmartConnect Protocol Wire Tests")
struct ProtocolTests {

    @Test("Nonce ID derivation matches docs/protocol/pairing-and-discovery.md vector")
    func nonceDerivationVector() {
        let realId = "AAECAwQFBgcICQoLDA0ODw==" // 00 01 ... 0f
        let salt: [UInt8] = [0x10, 0x11, 0x12, 0x13, 0x14, 0x15, 0x16, 0x17]
        let nonce = DeviceIdentity.makeNonce(realDeviceId: realId, salt: salt)
        #expect(nonce == "EBESExQVFhcdZK3SpjiDZw==")

        let nonceData = Data(base64Encoded: nonce)!
        #expect(DeviceIdentity.isNonce(nonceData, of: realId))
        #expect(!DeviceIdentity.isNonce(nonceData, of: "AQECAwQFBgcICQoLDA0ODw=="))
    }

    @Test("DiscoveryFrame seals and opens the 54-byte protocol test vector")
    func discoveryFrameVector() throws {
        let key = "AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8="
        let nonce = Data((0xa0...0xaf).map(UInt8.init))
        let iv = Data((0x00...0x0b).map(UInt8.init))
        let plaintext = Data(#"{"cmd":1}"#.utf8)

        let sealed = try DiscoveryFrame.seal(plaintext, senderNonce: nonce, base64Key: key, iv: iv)
        let hex = sealed.map { String(format: "%02x", $0) }.joined()
        let expectedHex =
            "a0a1a2a3a4a5a6a7a8a9aaabacadaeaf" +
            "01" +
            "000102030405060708090a0b" +
            "3c20b576a1c7f82af0" +
            "f7245b9e966e997f676a43dd38cacf53"

        #expect(sealed.count == 54)
        #expect(hex == expectedHex)

        let parsed = try DiscoveryFrame(parsing: sealed)
        #expect(parsed.kind == .sealed)
        #expect(parsed.senderNonce == nonce)
        let opened = try parsed.open(base64Key: key)
        #expect(opened == plaintext)
    }

    @Test("Pairing QR payload matches motorolardpconnection schema")
    func qrPayloadSchema() throws {
        let certData = Data([0x30, 0x82, 0x01, 0x00])
        let fpBase64 = Data(SHA256.hash(data: certData)).base64EncodedString()
        let token = InviteToken.make()
        let payload = PairingQRPayload(
            deviceId: "EBESExQVFhcdZK3SpjiDZw==",
            realDeviceId: "AAECAwQFBgcICQoLDA0ODw==",
            deviceName: "TestMac",
            fingerprintBase64: fpBase64,
            token: token,
            port: 52020,
            lanAddresses: ["192.168.1.20"]
        )
        let qr = try payload.qrString()
        #expect(qr.hasPrefix("motorolardpconnection"))

        let jsonPart = Data(qr.dropFirst("motorolardpconnection".count).utf8)
        let root = try #require(JSONSerialization.jsonObject(with: jsonPart) as? [String: Any])
        #expect(root["version"] as? String == "3.0.0")
        let wsData = try #require(root["wsData"] as? [String: Any])
        #expect(wsData["cmd"] as? Int == 1)
        #expect(wsData["serviceId"] as? Int == 19)
        #expect(wsData["wsPort"] as? Int == 52020)
        #expect((wsData["verCode"] as? NSNumber)?.int64Value == 903_013_000)
    }

    @Test("Service 15 PeerStartData encodes booleans as literal false, not 0")
    func peerStartDataBooleans() throws {
        let start = PeerStartData(pkg: "mirror", instanceId: 1_700_000_000_000)
        let json = String(decoding: try JSONEncoder().encode(start), as: UTF8.self)
        #expect(json.contains(#""supportCustomDisplay":false"#))
        #expect(json.contains(#""vrSupportUnfolded":false"#))
        #expect(json.contains(#""supportWebRTC":1"#))
    }

    @Test("SDP filter strips video-orientation extension and keeps H.264")
    func sdpFiltering() {
        let offer = [
            "v=0",
            "m=video 9 UDP/TLS/RTP/SAVPF 96 98",
            "a=extmap:3 urn:3gpp:video-orientation",
            "a=rtpmap:96 H265/90000",
            "a=rtpmap:98 H264/90000",
            "a=fmtp:98 profile-level-id=42e01f",
        ].joined(separator: "\r\n")

        let filtered = SDPUtils.filterVideoOffer(offer, preferH264Only: true)
        #expect(!filtered.contains("urn:3gpp:video-orientation"))
        #expect(!filtered.contains("H265/90000"))
        #expect(filtered.contains("m=video 9 UDP/TLS/RTP/SAVPF 98"))
        #expect(filtered.contains("a=fmtp:98 profile-level-id=42e01f"))
    }

    @Test("ServiceMultiplexer routes inbound frame to registered handler")
    func multiplexerRouting() async throws {
        let mux = ServiceMultiplexer()
        let recorder = MockHandler()
        await mux.register(recorder)

        let raw = Data(#"{"deviceId":"abc","srcServiceId":9,"serviceId":9,"msgId":1,"data":{"msgId":1,"data":{"version":1}}}"#.utf8)
        let frame = try InboundFrame(raw: raw)
        let link = MockLink()

        let handled = await mux.dispatch(frame, on: link)
        #expect(handled)
        #expect(await recorder.receivedCount == 1)

        let unknownRaw = Data(#"{"deviceId":"abc","srcServiceId":99,"serviceId":99,"msgId":2,"data":{}}"#.utf8)
        let unknownFrame = try InboundFrame(raw: unknownRaw)
        #expect(await mux.dispatch(unknownFrame, on: link) == false)
    }

    @Test("FexFrame parses and formats action/ack messages")
    func fexFrameRoundTrip() throws {
        let raw = #"action:Server1001:versionNegotiation?{"version":1}"#
        let parsed = try #require(FexFrame.parse(raw))
        #expect(parsed.kind == .action)
        #expect(parsed.id == "Server1001")
        #expect(parsed.name == .versionNegotiation)
        #expect(parsed.payload == #"{"version":1}"#)

        let reply = FexFrame(kind: .ack, id: parsed.id, name: .versionNegotiation, payload: parsed.payload)
        #expect(reply.encoded == #"ack:Server1001:versionNegotiation?{"version":1}"#)
    }

    @Test("ZIPReader extracts stored PNG entry")
    func zipReaderStoredEntry() throws {
        let nameBytes = Array("com.example_Main.png".utf8)
        let pngPayload: [UInt8] = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x00, 0x01]

        func le16(_ v: UInt16) -> [UInt8] { [UInt8(v & 0xFF), UInt8(v >> 8)] }
        func le32(_ v: UInt32) -> [UInt8] {
            [UInt8(v & 0xFF), UInt8((v >> 8) & 0xFF), UInt8((v >> 16) & 0xFF), UInt8((v >> 24) & 0xFF)]
        }

        // Local file header (30 bytes + name + payload)
        var local: [UInt8] = [0x50, 0x4B, 0x03, 0x04]
        local += le16(20) + le16(0) + le16(0) + le16(0) + le16(0)
        local += le32(0) + le32(UInt32(pngPayload.count)) + le32(UInt32(pngPayload.count))
        local += le16(UInt16(nameBytes.count)) + le16(0)
        local += nameBytes + pngPayload

        // Central directory header (46 bytes + name)
        let cdOffset = local.count
        var cd: [UInt8] = [0x50, 0x4B, 0x01, 0x02]
        cd += le16(20) + le16(20) + le16(0) + le16(0) + le16(0) + le16(0)
        cd += le32(0) + le32(UInt32(pngPayload.count)) + le32(UInt32(pngPayload.count))
        cd += le16(UInt16(nameBytes.count)) + le16(0) + le16(0) + le16(0) + le16(0)
        cd += le32(0) + le32(0)
        cd += nameBytes

        // End of central directory (22 bytes)
        var eocd: [UInt8] = [0x50, 0x4B, 0x05, 0x06]
        eocd += le16(0) + le16(0) + le16(1) + le16(1)
        eocd += le32(UInt32(cd.count)) + le32(UInt32(cdOffset)) + le16(0)

        let archive = Data(local + cd + eocd)
        let entries = try ZIPReader.entries(in: archive)
        #expect(entries.count == 1)
        #expect(entries[0].name == "com.example_Main.png")
        #expect(entries[0].data == Data(pngPayload))
    }

    @Test("AppIconRenderer renders phone-badged squircles and valid .icns container")
    func appIconRendererOutputs() throws {
        let defaultIcon = try #require(AppIconRenderer.renderDefaultPhoneCGImage(pixelSize: 256))
        #expect(defaultIcon.width == 256)
        #expect(defaultIcon.height == 256)

        let badgedIcon = try #require(AppIconRenderer.renderPhoneBadgedCGImage(base: nil, pixelSize: 256))
        #expect(badgedIcon.width == 256)
        #expect(badgedIcon.height == 256)

        let icns = try #require(AppIconRenderer.phoneBadgedICNSData(base: nil))
        #expect(icns.count > 64)
        #expect(String(decoding: icns.prefix(4), as: UTF8.self) == "icns")

        let declaredLength = icns.dropFirst(4).prefix(4).reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
        #expect(Int(declaredLength) == icns.count)

        var tags: [String] = []
        var offset = 8
        let pngMagic = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])
        while offset + 8 <= icns.count {
            let tag = String(decoding: icns[offset..<(offset + 4)], as: UTF8.self)
            let chunkLen = Int(icns[(offset + 4)..<(offset + 8)].reduce(UInt32(0)) { ($0 << 8) | UInt32($1) })
            #expect(chunkLen > 8)
            #expect(offset + chunkLen <= icns.count)
            #expect(icns[(offset + 8)..<(offset + 16)] == pngMagic)
            tags.append(tag)
            offset += chunkLen
        }
        #expect(offset == icns.count)
        #expect(tags == ["icp4", "icp5", "icp6", "ic07", "ic08", "ic09", "ic10", "ic11", "ic12", "ic13", "ic14"])

        let pngData = try #require(AppIconRenderer.phoneBadgedPNGData(fromIconURL: nil, pixelSize: 128))
        #expect(pngData.prefix(8) == pngMagic)

        let desktopIcns = try #require(AppIconRenderer.desktopPhoneICNSData())
        #expect(String(decoding: desktopIcns.prefix(4), as: UTF8.self) == "icns")
    }

    @Test("NotificationService formats app labels with Phone prefix")
    func notificationPhoneLabelFormatting() throws {
        let decoder = JSONDecoder()

        let whatsappJSON = Data(#"""
        {"key":"k1","event":0,"type":3,"data":{"package_name":"com.whatsapp","apk_name":"WhatsApp","title":"Anyangku💖","messages":["Halo"]}}
        """#.utf8)
        let whatsappEvent = try decoder.decode(PhoneNotificationEvent.self, from: whatsappJSON)
        let whatsappFmt = NotificationService.formatText(event: whatsappEvent, data: try #require(whatsappEvent.data))
        #expect(whatsappFmt.title == "Anyangku💖")
        #expect(whatsappFmt.subtitle == "Phone - WhatsApp")

        let sameTitleJSON = Data(#"""
        {"key":"k2","event":0,"type":0,"data":{"package_name":"com.whatsapp","apk_name":"WhatsApp","title":"WhatsApp","content":"Checking messages"}}
        """#.utf8)
        let sameTitleEvent = try decoder.decode(PhoneNotificationEvent.self, from: sameTitleJSON)
        let sameTitleFmt = NotificationService.formatText(event: sameTitleEvent, data: try #require(sameTitleEvent.data))
        #expect(sameTitleFmt.title == "Phone - WhatsApp")
        #expect(sameTitleFmt.subtitle.isEmpty)

        let missingAppJSON = Data(#"""
        {"key":"k3","event":0,"type":0,"data":{"title":"Battery low","content":"15% remaining"}}
        """#.utf8)
        let missingAppEvent = try decoder.decode(PhoneNotificationEvent.self, from: missingAppJSON)
        let missingAppFmt = NotificationService.formatText(event: missingAppEvent, data: try #require(missingAppEvent.data))
        #expect(missingAppFmt.title == "Battery low")
        #expect(missingAppFmt.subtitle == "Phone")
    }

    @Test("XDR, ONC-RPC framing and RFC 1813 fattr3 decode cleanly")
    func nfsXDRAndRPCRoundTrip() throws {
        var writer = XDRWriter()
        writer.writeUInt32(42)
        writer.writeUInt64(0x0102_0304_0506_0708)
        writer.writeBool(true)
        writer.writeString("hello") // 5 bytes + 3 padding
        let encoded = writer.data
        #expect(encoded.count == 4 + 8 + 4 + 4 + 8)

        var reader = XDRReader(data: encoded)
        #expect(try reader.readUInt32() == 42)
        #expect(try reader.readUInt64() == 0x0102_0304_0506_0708)
        #expect(try reader.readBool() == true)
        #expect(try reader.readString() == "hello")
        #expect(reader.remaining == 0)

        let callFrame = ONCRPCWire.encodeCall(
            xid: 7,
            program: ONCRPCWire.nfsProgram,
            version: ONCRPCWire.nfsVersion,
            procedure: 1,
            body: Data([0xAA, 0xBB, 0xCC, 0xDD])
        )
        let header = (UInt32(callFrame[0]) << 24) | (UInt32(callFrame[1]) << 16)
            | (UInt32(callFrame[2]) << 8) | UInt32(callFrame[3])
        #expect((header & 0x8000_0000) != 0)
        #expect(Int(header & 0x7FFF_FFFF) == callFrame.count - 4)

        var attrWriter = XDRWriter()
        attrWriter.writeUInt32(2) // NF3DIR
        attrWriter.writeUInt32(0o755)
        attrWriter.writeUInt32(2) // nlink
        attrWriter.writeUInt32(1000) // uid
        attrWriter.writeUInt32(1000) // gid
        attrWriter.writeUInt64(4096) // size
        attrWriter.writeUInt64(4096) // used
        attrWriter.writeUInt32(0) // rdev1
        attrWriter.writeUInt32(0) // rdev2
        attrWriter.writeUInt64(1) // fsid
        attrWriter.writeUInt64(99) // fileid
        attrWriter.writeUInt32(1_700_000_000) // atime sec
        attrWriter.writeUInt32(0) // atime nsec
        attrWriter.writeUInt32(1_700_000_123) // mtime sec
        attrWriter.writeUInt32(0) // mtime nsec
        attrWriter.writeUInt32(1_700_000_456) // ctime sec
        attrWriter.writeUInt32(0) // ctime nsec
        #expect(attrWriter.data.count == 84)

        var attrReader = XDRReader(data: attrWriter.data)
        let attr = try ONCRPCWire.decodeFattr3(&attrReader)
        #expect(attr.type == .directory)
        #expect(attr.size == 4096)
        #expect(attr.fileId == 99)
        #expect(attrReader.remaining == 0)
    }

    @Test("NFSLocalProxyServer rewrites MOUNT exports, patches XIDs, and synthesizes fallback replies")
    func nfsProxyHelpers() async throws {
        struct StubUpstream: NFSRPCUpstream {
            let mountReply: Data
            let nfsReply: Data

            func currentExportPath() async -> String { "/sdcard" }

            func forwardRPC(program: UInt32, version: UInt32, procedure: UInt32, args: Data) async throws -> Data {
                if program == ONCRPCWire.mountProgram && procedure == 1 {
                    var argReader = XDRReader(data: args)
                    let requestedPath = try argReader.readString()
                    #expect(requestedPath == "/sdcard")
                    return mountReply
                }
                if program == ONCRPCWire.nfsProgram {
                    return nfsReply
                }
                return NFSLocalProxyServer.encodeAcceptedReply(xid: 99, acceptStat: 3)
            }
        }

        // Build MNT3_OK reply from phone with empty auth_flavors.
        var mntBody = XDRWriter()
        mntBody.writeUInt32(0) // MNT3_OK
        mntBody.writeOpaque(Data([0x01, 0x02, 0x03, 0x04]))
        mntBody.writeUInt32(0) // 0 flavors
        let upstreamMountReply = NFSLocalProxyServer.encodeAcceptedReply(xid: 777, acceptStat: 0, body: mntBody.data)

        // Build PROC_UNAVAIL reply for FSINFO.
        let upstreamFSInfoUnavail = NFSLocalProxyServer.encodeAcceptedReply(xid: 888, acceptStat: 3)

        let upstream = StubUpstream(mountReply: upstreamMountReply, nfsReply: upstreamFSInfoUnavail)
        let proxy = NFSLocalProxyServer(upstream: upstream, exportAlias: "/Phone - Moto")

        // Strip 4-byte record marker from encodeCall because handleRawCall expects unframed ONC-RPC payload.
        var mntReqArg = XDRWriter()
        mntReqArg.writeString("/Phone - Moto")
        let framedMntCall = ONCRPCWire.encodeCall(
            xid: 1234,
            program: ONCRPCWire.mountProgram,
            version: ONCRPCWire.mountVersion,
            procedure: 1,
            body: mntReqArg.data
        )
        let mntReply = try #require(await proxy.handleRawCall(Data(framedMntCall.dropFirst(4))))
        var r = try ONCRPCWire.parseReplyHeader(from: mntReply, expectedXid: 1234)
        #expect(try r.readUInt32() == 0) // MNT3_OK
        #expect(try r.readOpaque() == Data([0x01, 0x02, 0x03, 0x04]))
        let flavorCount = try r.readUInt32()
        #expect(flavorCount == 2)
        #expect(try r.readUInt32() == 1) // AUTH_SYS
        #expect(try r.readUInt32() == 0) // AUTH_NONE

        // Verify FSINFO fallback synthesis.
        var fsinfoArg = XDRWriter()
        fsinfoArg.writeOpaque(Data([0x01, 0x02, 0x03, 0x04]))
        let framedFSInfo = ONCRPCWire.encodeCall(
            xid: 5678,
            program: ONCRPCWire.nfsProgram,
            version: ONCRPCWire.nfsVersion,
            procedure: 19,
            body: fsinfoArg.data
        )
        let fsinfoReply = try #require(await proxy.handleRawCall(Data(framedFSInfo.dropFirst(4))))
        var fsr = try ONCRPCWire.parseReplyHeader(from: fsinfoReply, expectedXid: 5678)
        #expect(try fsr.readUInt32() == 0) // NFS3_OK
        #expect(try fsr.readBool() == false) // post_op_attr
        #expect(try fsr.readUInt32() == 65_536) // rtmax

        // Verify NetFS nfs:// URL builder.
        let url = try #require(PhoneFilesService.makeNetFSURL(port: 55123, volumeName: "Phone - Moto"))
        #expect(url.absoluteString == "nfs://127.0.0.1/Phone%20-%20Moto?options=vers=3,tcp,port=55123,mountport=55123,nolocks,noresvport,soft,intr,rsize=65536,wsize=65536,noowners")
    }

    @Test("NetworkPolicyAddresses builds wifi, usb and usb_proxy policy entries")
    func networkPolicyLayout() {
        let policies = NetworkPolicyAddresses(
            wifi: ["192.168.1.10"],
            usb: ["172.20.10.2"],
            usbProxy: ["127.0.0.1"]
        )
        #expect(policies.allAddresses == ["192.168.1.10", "172.20.10.2", "127.0.0.1"])
        let array = policies.policiesArray()
        #expect(array.count == 3)
        #expect(array[0]["wifi"] == ["192.168.1.10"])
        #expect(array[1]["usb"] == ["172.20.10.2"])
        #expect(array[2]["usb_proxy"] == ["127.0.0.1"])
    }
}

private actor MockHandler: ServiceHandler {
    nonisolated let services: Set<ServiceID> = [.clipboard]
    var receivedCount = 0

    func handle(_ frame: InboundFrame, on link: any PhoneLink) async {
        receivedCount += 1
    }
}

private struct MockLink: PhoneLink {
    let linkID = UUID()
    let phone = PairedPhone(realDeviceId: "r1", deviceName: "Moto", key: "k1")
    func localAddress() async -> String? { "192.168.1.20" }
    func send<P: Encodable & Sendable>(_ service: ServiceID, _ payload: P) async throws(TransportError) {}
}
