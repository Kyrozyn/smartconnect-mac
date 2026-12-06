import Darwin
import Foundation
import SystemConfiguration

public enum ConnectionTransport: String, Sendable, Equatable {
    case wifi = "Wi-Fi"
    case directWifi = "Direct Wi-Fi"
    case usb = "USB"
}

public struct NetworkPolicyAddresses: Sendable, Equatable {
    public let wifi: [String]
    public let usb: [String]
    public let usbProxy: [String]

    public init(wifi: [String], usb: [String], usbProxy: [String]) {
        self.wifi = wifi
        self.usb = usb
        self.usbProxy = usbProxy
    }

    public var allAddresses: [String] {
        var seen = Set<String>()
        var merged: [String] = []
        for ip in wifi + usb + usbProxy where seen.insert(ip).inserted {
            merged.append(ip)
        }
        return merged
    }

    public var isEmpty: Bool {
        wifi.isEmpty && usb.isEmpty && usbProxy.isEmpty
    }

    public func policiesArray() -> [[String: [String]]] {
        var result: [[String: [String]]] = []
        if !wifi.isEmpty { result.append(["wifi": wifi]) }
        if !usb.isEmpty { result.append(["usb": usb]) }
        if !usbProxy.isEmpty { result.append(["usb_proxy": usbProxy]) }
        return result
    }
}

/// Discovers active Mac IPv4 addresses across Wi-Fi (`en0`/IEEE80211), USB Ethernet/Tethering,
/// and ADB USB reverse (`127.0.0.1`) so the phone can connect automatically over any link.
public enum NetworkInterfaces {
    public static func lanIPv4Addresses() -> [String] {
        policyAddresses().allAddresses
    }

    public static func policyAddresses(includeADBProxy: Bool = false) -> NetworkPolicyAddresses {
        let wifiInterfaces = ieee80211InterfaceNames()

        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0, let first = head else {
            if includeADBProxy {
                return NetworkPolicyAddresses(wifi: [], usb: ["127.0.0.1"], usbProxy: ["127.0.0.1"])
            }
            return NetworkPolicyAddresses(wifi: [], usb: [], usbProxy: [])
        }
        defer { freeifaddrs(head) }

        var wifiIPs: [String] = []
        var usbIPs: [String] = []

        for ptr in sequence(first: first, next: { $0.pointee.ifa_next }) {
            let ifa = ptr.pointee
            let flags = Int32(ifa.ifa_flags)
            guard let addr = ifa.ifa_addr, addr.pointee.sa_family == UInt8(AF_INET),
                  flags & IFF_UP != 0, flags & IFF_RUNNING != 0, flags & IFF_LOOPBACK == 0
            else { continue }

            let name = String(cString: ifa.ifa_name)
            // Keep physical/USB `en*` NICs; ignore `utun*`, `awdl*`, `llw*`, `bridge*`.
            guard name.hasPrefix("en") else { continue }

            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            guard getnameinfo(addr, socklen_t(addr.pointee.sa_len), &host, socklen_t(host.count),
                              nil, 0, NI_NUMERICHOST) == 0
            else { continue }
            let ip = String(decoding: host.prefix(while: { $0 != 0 }).map { UInt8(bitPattern: $0) }, as: UTF8.self)
            guard !ip.isEmpty else { continue }

            let isWiFi = wifiInterfaces.isEmpty ? (name == "en0") : wifiInterfaces.contains(name)
            if isWiFi {
                if !ip.hasPrefix("169.254."), !wifiIPs.contains(ip) {
                    wifiIPs.append(ip)
                }
            } else {
                // USB Ethernet / Android USB tethering interfaces frequently start on `en*` != Wi-Fi.
                if !usbIPs.contains(ip) {
                    usbIPs.append(ip)
                }
            }
        }

        var usbProxy: [String] = []
        if includeADBProxy {
            usbProxy = ["127.0.0.1"]
            if usbIPs.isEmpty {
                usbIPs = ["127.0.0.1"]
            }
        }
        return NetworkPolicyAddresses(wifi: wifiIPs, usb: usbIPs, usbProxy: usbProxy)
    }

    public static func classifyTransport(
        localIP: String?,
        remoteIP: String?,
        hotspotActive: Bool
    ) -> ConnectionTransport {
        if remoteIP == "127.0.0.1" || localIP == "127.0.0.1" {
            return .usb
        }
        if let localIP, policyAddresses().usb.contains(localIP) {
            return .usb
        }
        if hotspotActive {
            return .directWifi
        }
        if let remoteIP,
           remoteIP.hasSuffix(".1"),
           remoteIP.hasPrefix("192.168.43.") || remoteIP.hasPrefix("192.168.49.") || remoteIP.hasPrefix("172.20.10.")
        {
            return .directWifi
        }
        return .wifi
    }

    private static func ieee80211InterfaceNames() -> Set<String> {
        guard let list = SCNetworkInterfaceCopyAll() as? [SCNetworkInterface] else {
            return []
        }
        var names = Set<String>()
        for iface in list {
            guard let type = SCNetworkInterfaceGetInterfaceType(iface),
                  CFEqual(type, kSCNetworkInterfaceTypeIEEE80211),
                  let bsd = SCNetworkInterfaceGetBSDName(iface) as String?
            else { continue }
            names.insert(bsd)
        }
        return names
    }
}
