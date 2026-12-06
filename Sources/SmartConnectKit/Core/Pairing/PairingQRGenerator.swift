import CoreImage
import CoreImage.CIFilterBuiltins
import Foundation
import SwiftUI

// MARK: - Payload

/// The pairing QR: literal ASCII `motorolardpconnection` immediately followed by
/// `{"wsData": {...}, "version": "3.0.0"}` (docs/protocol/pairing-and-discovery.md#qr-code).
public struct PairingQRPayload: Encodable, Sendable {
    public struct Device: Encodable, Sendable {
        let deviceId: String
        let realDeviceId: String
        let deviceName: String
        let os = PeerConstants.osWindows
        let type = PeerConstants.typePC
        let verCode = PeerConstants.verCode
        let verName = PeerConstants.verName
        let bleAddress: String
    }

    public struct WSData: Encodable, Sendable {
        /// MUST be 1 ("open the WebSocket now"). 0 sends the phone down a Bluetooth path that
        /// fails with a misleading "turn on Bluetooth" error.
        let cmd = 1
        let ver = 2
        let appVer = PeerConstants.verName
        let i3 = 1
        let deviceId: String
        let realDeviceId: String
        let deviceName: String
        let serviceId = ServiceID.devicePaired.rawValue // 19
        let token: String
        /// Base64 SHA-256 of the certificate DER.
        let fp: String
        let wsPort: UInt16
        /// `[{"wifi": ["192.168.1.20", ...]}]` — only reachable LAN addresses.
        let policies: [[String: [String]]]
        let os = PeerConstants.osWindows
        let type = PeerConstants.typePC
        let verCode = PeerConstants.verCode
        let verName = PeerConstants.verName
        let bleAddress: String
        let device: Device
    }

    public let wsData: WSData
    public let version = PeerConstants.qrVersion

    public init(identity: DeviceIdentity, token: InviteToken, port: UInt16, lanAddresses: [String],
                bleAddress: String = "")
    {
        self.init(
            identity: identity,
            token: token,
            port: port,
            policies: [["wifi": lanAddresses]],
            bleAddress: bleAddress
        )
    }

    public init(identity: DeviceIdentity, token: InviteToken, port: UInt16, policies: [[String: [String]]],
                bleAddress: String = "")
    {
        self.init(
            deviceId: identity.nonceId,
            realDeviceId: identity.realDeviceId,
            deviceName: identity.deviceName,
            fingerprintBase64: identity.tls.fingerprintBase64,
            token: token,
            port: port,
            policies: policies,
            bleAddress: bleAddress
        )
    }

    public init(deviceId: String, realDeviceId: String, deviceName: String, fingerprintBase64: String,
                token: InviteToken, port: UInt16, lanAddresses: [String], bleAddress: String = "")
    {
        self.init(
            deviceId: deviceId,
            realDeviceId: realDeviceId,
            deviceName: deviceName,
            fingerprintBase64: fingerprintBase64,
            token: token,
            port: port,
            policies: [["wifi": lanAddresses]],
            bleAddress: bleAddress
        )
    }

    public init(deviceId: String, realDeviceId: String, deviceName: String, fingerprintBase64: String,
                token: InviteToken, port: UInt16, policies: [[String: [String]]], bleAddress: String = "")
    {
        let device = Device(deviceId: deviceId, realDeviceId: realDeviceId,
                            deviceName: deviceName, bleAddress: bleAddress)
        wsData = WSData(deviceId: deviceId, realDeviceId: realDeviceId,
                        deviceName: deviceName, token: token.value,
                        fp: fingerprintBase64, wsPort: port,
                        policies: policies, bleAddress: bleAddress, device: device)
    }

    /// The exact string to encode in the QR code.
    public func qrString() throws(ProtocolError) -> String {
        do {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.withoutEscapingSlashes]
            let json = try encoder.encode(self)
            return PeerConstants.qrPrefix + String(decoding: json, as: UTF8.self)
        } catch {
            throw .encodingFailed(String(describing: error))
        }
    }
}

// MARK: - Rendering

public enum PairingQRGenerator {
    /// Renders `text` as a crisp QR bitmap (error correction "L", as the reference uses).
    public static func image(for text: String, moduleScale: CGFloat = 8) -> CGImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(text.utf8)
        filter.correctionLevel = "L"
        guard let output = filter.outputImage?
            .transformed(by: CGAffineTransform(scaleX: moduleScale, y: moduleScale))
        else { return nil }
        return CIContext(options: [.useSoftwareRenderer: false]).createCGImage(output, from: output.extent)
    }
}

/// SwiftUI view showing the pairing QR with a quiet zone.
public struct PairingQRView: View {
    private let image: CGImage?

    public init(payload: String) {
        image = PairingQRGenerator.image(for: payload)
    }

    public var body: some View {
        Group {
            if let image {
                Image(decorative: image, scale: 1)
                    .interpolation(.none)
                    .resizable()
                    .scaledToFit()
                    .padding(12)
                    .background(.white, in: .rect(cornerRadius: 12))
                    .accessibilityLabel("Smart Connect pairing code")
            } else {
                ContentUnavailableView("QR unavailable", systemImage: "qrcode")
            }
        }
    }
}
