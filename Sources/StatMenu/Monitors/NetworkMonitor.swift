import Darwin
import Foundation
import SystemConfiguration

final class NetworkMonitor {
    private var previous: [String: (UInt64, UInt64)] = [:]
    private var lastTime: TimeInterval = 0
    private var infoCadence = Cadence()
    private var interfacesCadence = Cadence()
    private var dynamicStore: SCDynamicStore?
    private var primary: String?
    private var displayName: String?
    private var localIP: String?
    private var available: [NetworkInterface] = []
    /// Interface chosen in the Network tab; nil follows the system's primary interface.
    var selected: String? { didSet { if selected != oldValue { infoCadence.reset() } } }

    /// `detailed` (the Network tab is open) re-reads the primary interface and address every call instead of
    /// every 20 s. Listing the hardware interfaces is slow, so that only happens every 10 s with the tab open,
    /// or when the primary interface changes.
    func sample(detailed: Bool = false) -> NetworkStats {
        if infoCadence.isDue(every: detailed ? 0 : 20) {
            let current = selected ?? primaryInterface()
            if available.isEmpty || current != primary || (detailed && interfacesCadence.isDue(every: 10)) {
                available = Self.interfaces()
            }
            primary = current
            displayName = primary.flatMap { bsd in available.first { $0.id == bsd }?.name }
            localIP = primary.flatMap(Self.ipv4Address(for:))
        }

        // Ask the kernel for just the measured interface when there is one; listing every interface
        // (tunnels, AWDL, bridges…) each tick is most of the cost.
        let index = primary.map { if_nametoindex($0) } ?? 0
        var counters = index > 0 ? Self.readCounters(index: index) : [:]
        let names: [String]
        if let primary, counters[primary] != nil {
            names = [primary]
        } else {
            counters = Self.readCounters()
            names = counters.keys.filter { $0.hasPrefix("en") }
        }

        let now = ProcessInfo.processInfo.systemUptime
        let dt = now - lastTime
        var stats = NetworkStats()
        for name in names {
            guard let (inBytes, outBytes) = counters[name] else { continue }
            stats.totalIn += inBytes
            stats.totalOut += outBytes
            if let (prevIn, prevOut) = previous[name], dt > 0, lastTime > 0 {
                let dIn = inBytes >= prevIn ? inBytes - prevIn : 0
                let dOut = outBytes >= prevOut ? outBytes - prevOut : 0
                stats.deltaIn += dIn
                stats.deltaOut += dOut
                stats.downRate += Double(dIn) / dt
                stats.upRate += Double(dOut) / dt
            }
        }
        previous = counters
        lastTime = now
        stats.interface = primary
        stats.interfaceName = displayName
        stats.localIP = localIP
        stats.available = available
        stats.isAutomatic = selected == nil
        return stats
    }

    /// Byte counters per interface; `index` limits the listing to one interface (0 lists them all).
    private static func readCounters(index: UInt32 = 0) -> [String: (UInt64, UInt64)] {
        var mib: [Int32] = [CTL_NET, PF_ROUTE, 0, 0, NET_RT_IFLIST2, Int32(bitPattern: index)]
        var length = 0
        guard sysctl(&mib, 6, nil, &length, nil, 0) == 0, length > 0 else { return [:] }
        var buffer = [UInt8](repeating: 0, count: length)
        guard sysctl(&mib, 6, &buffer, &length, nil, 0) == 0 else { return [:] }

        var result: [String: (UInt64, UInt64)] = [:]
        buffer.withUnsafeBytes { raw in
            var offset = 0
            while offset + MemoryLayout<if_msghdr>.size <= length {
                let header = raw.loadUnaligned(fromByteOffset: offset, as: if_msghdr.self)
                guard header.ifm_msglen > 0 else { break }
                if Int32(header.ifm_type) == RTM_IFINFO2, offset + MemoryLayout<if_msghdr2>.size <= length {
                    let h2 = raw.loadUnaligned(fromByteOffset: offset, as: if_msghdr2.self)
                    var nameBuffer = [CChar](repeating: 0, count: Int(IF_NAMESIZE))
                    if if_indextoname(UInt32(h2.ifm_index), &nameBuffer) != nil {
                        let name = String(cString: nameBuffer)
                        if !name.hasPrefix("lo") {
                            result[name] = (h2.ifm_data.ifi_ibytes, h2.ifm_data.ifi_obytes)
                        }
                    }
                }
                offset += Int(header.ifm_msglen)
            }
        }
        return result
    }

    private func primaryInterface() -> String? {
        if dynamicStore == nil { dynamicStore = SCDynamicStoreCreate(nil, "StatMenu" as CFString, nil, nil) }
        guard let store = dynamicStore,
              let value = SCDynamicStoreCopyValue(store, "State:/Network/Global/IPv4" as CFString) as? [String: Any]
        else {
            dynamicStore = nil   // offline, or the session went stale: start a new one next time
            return nil
        }
        return value["PrimaryInterface"] as? String
    }

    /// Hardware network interfaces macOS knows about (Wi-Fi, Ethernet, Thunderbolt, USB adapters…).
    private static func interfaces() -> [NetworkInterface] {
        guard let all = SCNetworkInterfaceCopyAll() as? [SCNetworkInterface] else { return [] }
        return all.compactMap { iface in
            guard let bsd = SCNetworkInterfaceGetBSDName(iface) as String? else { return nil }
            let name = SCNetworkInterfaceGetLocalizedDisplayName(iface) as String? ?? bsd
            return NetworkInterface(id: bsd, name: name)
        }
    }

    private static func ipv4Address(for name: String) -> String? {
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0 else { return nil }
        defer { freeifaddrs(ifaddr) }
        var pointer = ifaddr
        while let current = pointer {
            let entry = current.pointee
            if let addr = entry.ifa_addr, addr.pointee.sa_family == UInt8(AF_INET), String(cString: entry.ifa_name) == name {
                var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                if getnameinfo(addr, socklen_t(addr.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 {
                    return String(cString: host)
                }
            }
            pointer = entry.ifa_next
        }
        return nil
    }
}
