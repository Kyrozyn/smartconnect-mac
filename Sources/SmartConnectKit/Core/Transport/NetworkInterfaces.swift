import Darwin
import Foundation

/// LAN addresses for the QR / invite `policies` list.
/// Only physical Wi-Fi/Ethernet IPv4 addresses are listed: the phone dials every listed address,
/// and VPN (`utun*`), bridge, AWDL and link-local addresses only add timeouts.
public enum NetworkInterfaces {
    public static func lanIPv4Addresses() -> [String] {
        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0, let first = head else { return [] }
        defer { freeifaddrs(head) }

        var result: [String] = []
        for ptr in sequence(first: first, next: { $0.pointee.ifa_next }) {
            let ifa = ptr.pointee
            let flags = Int32(ifa.ifa_flags)
            guard let addr = ifa.ifa_addr, addr.pointee.sa_family == UInt8(AF_INET),
                  flags & IFF_UP != 0, flags & IFF_RUNNING != 0, flags & IFF_LOOPBACK == 0
            else { continue }
            let name = String(cString: ifa.ifa_name)
            guard name.hasPrefix("en") else { continue } // en0 Wi-Fi, en1… Ethernet / Thunderbolt NICs

            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            guard getnameinfo(addr, socklen_t(addr.pointee.sa_len), &host, socklen_t(host.count),
                              nil, 0, NI_NUMERICHOST) == 0
            else { continue }
            let ip = String(decoding: host.prefix(while: { $0 != 0 }).map { UInt8(bitPattern: $0) }, as: UTF8.self)
            if !ip.hasPrefix("169.254."), !result.contains(ip) { result.append(ip) }
        }
        return result
    }
}
