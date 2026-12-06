import Foundation

/// Minimal DER (ASN.1) encoder: just enough to build one self-signed X.509 certificate with
/// the Security framework (which can sign, but cannot build certificates).
enum DER {
    static func tlv(_ tag: UInt8, _ content: [UInt8]) -> [UInt8] {
        [tag] + length(content.count) + content
    }

    static func length(_ n: Int) -> [UInt8] {
        guard n >= 0x80 else { return [UInt8(n)] }
        var bytes: [UInt8] = []
        var v = n
        while v > 0 {
            bytes.insert(UInt8(v & 0xFF), at: 0)
            v >>= 8
        }
        return [0x80 | UInt8(bytes.count)] + bytes
    }

    static func sequence(_ parts: [UInt8]...) -> [UInt8] { tlv(0x30, parts.flatMap(\.self)) }
    static func set(_ parts: [UInt8]...) -> [UInt8] { tlv(0x31, parts.flatMap(\.self)) }
    static func explicit(_ tagNumber: UInt8, _ content: [UInt8]) -> [UInt8] { tlv(0xA0 | tagNumber, content) }
    static let null: [UInt8] = [0x05, 0x00]

    /// Unsigned big-endian integer, normalised to DER's minimal two's-complement form.
    static func integer(_ magnitude: [UInt8]) -> [UInt8] {
        var bytes = Array(magnitude.drop(while: { $0 == 0 }))
        if bytes.isEmpty { bytes = [0] }
        if bytes[0] & 0x80 != 0 { bytes.insert(0, at: 0) }
        return tlv(0x02, bytes)
    }

    static func integer(_ value: Int) -> [UInt8] {
        integer(withUnsafeBytes(of: UInt64(value).bigEndian, Array.init))
    }

    static func oid(_ components: [UInt64]) -> [UInt8] {
        precondition(components.count >= 2)
        var out: [UInt8] = [UInt8(components[0] * 40 + components[1])]
        for var c in components.dropFirst(2) {
            var chunk: [UInt8] = [UInt8(c & 0x7F)]
            c >>= 7
            while c > 0 {
                chunk.insert(UInt8(c & 0x7F) | 0x80, at: 0)
                c >>= 7
            }
            out += chunk
        }
        return tlv(0x06, out)
    }

    static func utf8String(_ s: String) -> [UInt8] { tlv(0x0C, Array(s.utf8)) }
    /// `YYMMDDHHMMSSZ`, valid for years 1950–2049.
    static func utcTime(_ s: String) -> [UInt8] { tlv(0x17, Array(s.utf8)) }
    static func bitString(_ bytes: [UInt8]) -> [UInt8] { tlv(0x03, [0x00] + bytes) }
}
