import AppKit
import Darwin
import IOKit

// MARK: - Power & Battery

struct PowerSnapshot: Equatable {
    let systemWatts: Double?
    let adapterInputWatts: Double?
    let adapterRatedWatts: Int?
    let batteryPercent: Int?
    let healthPercent: Int?
    let cycleCount: Int?
    let isCharging: Bool
    let externalConnected: Bool
    let fullyCharged: Bool
    let timeRemainingMinutes: Int?
}

func batteryHealthPercent(nominalCapacity: Int?, rawMaxCapacity: Int?, designCapacity: Int?) -> Int? {
    guard let design = designCapacity, design > 0 else { return nil }
    let currentMax = nominalCapacity ?? rawMaxCapacity
    guard let currentMax, currentMax > 0 else { return nil }
    return min(100, currentMax * 100 / design)
}

func formatDuration(minutes: Int) -> String {
    guard minutes > 0 else { return "<1m" }
    let hours = minutes / 60
    let mins = minutes % 60
    if hours > 0 && mins > 0 { return "\(hours)h \(mins)m" }
    if hours > 0 { return "\(hours)h" }
    return "\(mins)m"
}

func formatWatts(_ watts: Double, decimals: Int = 0) -> String {
    "\(watts.formatted(.number.precision(.fractionLength(decimals)))) W"
}

func powerMenuTitle(_ power: PowerSnapshot?) -> String {
    guard let power else { return "Power: Unavailable" }
    var parts: [String] = []
    if let sys = power.systemWatts {
        parts.append(formatWatts(sys, decimals: 0))
    }
    if let pct = power.batteryPercent {
        var batteryText = "\(pct)%"
        if power.externalConnected {
            if let rated = power.adapterRatedWatts, rated > 0 {
                batteryText += " (\(rated)W AC)"
            } else {
                batteryText += " (AC)"
            }
        } else if let minutes = power.timeRemainingMinutes {
            batteryText += " (\(formatDuration(minutes: minutes)))"
        }
        parts.append(batteryText)
    } else if power.externalConnected, let rated = power.adapterRatedWatts, rated > 0 {
        parts.append("\(rated)W AC")
    }
    return parts.isEmpty ? "Power: Unavailable" : "Power: " + parts.joined(separator: " · ")
}

func readPowerSnapshot(smc: SMCClient?) -> PowerSnapshot? {
    let rawSystem = smc?.readFloat("PSTR").flatMap { ($0 >= 0 && $0 < 1000) ? Double($0) : nil }
    let rawInput = smc?.readFloat("PDTR").flatMap { ($0 >= 0 && $0 < 1000) ? Double($0) : nil }

    var adapterRatedWatts: Int?
    var batteryPercent: Int?
    var healthPercent: Int?
    var cycleCount: Int?
    var isCharging = false
    var externalConnected = false
    var fullyCharged = false
    var timeRemainingMinutes: Int?

    let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSmartBattery"))
    if service != 0 {
        defer { IOObjectRelease(service) }
        var props: Unmanaged<CFMutableDictionary>?
        if IORegistryEntryCreateCFProperties(service, &props, kCFAllocatorDefault, 0) == KERN_SUCCESS,
           let dict = props?.takeRetainedValue() as? [String: Any] {
            if let current = dict["CurrentCapacity"] as? Int,
               let maxCap = dict["MaxCapacity"] as? Int, maxCap > 0 {
                batteryPercent = min(100, max(0, Int((Double(current) * 100 / Double(maxCap)).rounded())))
            }
            cycleCount = dict["CycleCount"] as? Int
            isCharging = (dict["IsCharging"] as? Bool) ?? false
            externalConnected = (dict["ExternalConnected"] as? Bool) ?? false
            fullyCharged = (dict["FullyCharged"] as? Bool) ?? false
            if let remaining = dict["TimeRemaining"] as? Int, remaining > 0, remaining < 60_000 {
                timeRemainingMinutes = remaining
            }
            if let adapter = dict["AdapterDetails"] as? [String: Any], let watts = adapter["Watts"] as? Int, watts > 0 {
                adapterRatedWatts = watts
            }
            let batteryData = dict["BatteryData"] as? [String: Any]
            let design = (dict["DesignCapacity"] as? Int) ?? (batteryData?["DesignCapacity"] as? Int)
            let nominal = (dict["NominalChargeCapacity"] as? Int) ?? (batteryData?["NominalChargeCapacity"] as? Int)
            let rawMax = (dict["AppleRawMaxCapacity"] as? Int)
                ?? (batteryData?["AppleRawMaxCapacity"] as? Int)
                ?? (batteryData?["FullChargeCapacity"] as? Int)
            healthPercent = batteryHealthPercent(nominalCapacity: nominal, rawMaxCapacity: rawMax, designCapacity: design)
        }
    }

    guard rawSystem != nil || rawInput != nil || batteryPercent != nil else { return nil }
    return PowerSnapshot(
        systemWatts: rawSystem,
        adapterInputWatts: rawInput,
        adapterRatedWatts: adapterRatedWatts,
        batteryPercent: batteryPercent,
        healthPercent: healthPercent,
        cycleCount: cycleCount,
        isCharging: isCharging,
        externalConnected: externalConnected,
        fullyCharged: fullyCharged,
        timeRemainingMinutes: timeRemainingMinutes
    )
}

@MainActor
final class PowerMenu: NSObject, NSMenuDelegate {
    let item = NSMenuItem(title: "Power", action: nil, keyEquivalent: "")
    private let smc: SMCClient?
    private var snapshot: PowerSnapshot?
    private var isSubmenuOpen = false

    init(smc: SMCClient?) {
        self.smc = smc
        super.init()
        let submenu = NSMenu(title: "Power")
        submenu.delegate = self
        submenu.autoenablesItems = false
        item.submenu = submenu
        refresh()
    }

    func refresh() {
        snapshot = readPowerSnapshot(smc: smc)
        item.title = powerMenuTitle(snapshot)
        item.isEnabled = snapshot != nil
        if isSubmenuOpen, let submenu = item.submenu {
            rebuildSubmenu(submenu)
        }
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        refresh()
        rebuildSubmenu(menu)
    }

    func menuWillOpen(_ menu: NSMenu) {
        isSubmenuOpen = true
        refresh()
        rebuildSubmenu(menu)
    }

    func menuDidClose(_ menu: NSMenu) {
        isSubmenuOpen = false
    }

    private func rebuildSubmenu(_ menu: NSMenu) {
        menu.removeAllItems()
        guard let power = snapshot else {
            menu.addItem(infoItem("Power data unavailable"))
            return
        }
        if let sys = power.systemWatts {
            menu.addItem(infoItem("System Draw — \(formatWatts(sys, decimals: 1))"))
        }
        if power.externalConnected {
            var charger = "Charger — "
            if let input = power.adapterInputWatts, let rated = power.adapterRatedWatts {
                charger += "\(formatWatts(input, decimals: 1)) / \(rated) W"
            } else if let rated = power.adapterRatedWatts {
                charger += "\(rated) W adapter"
            } else if let input = power.adapterInputWatts {
                charger += formatWatts(input, decimals: 1)
            } else {
                charger += "Connected"
            }
            if power.isCharging, let mins = power.timeRemainingMinutes {
                charger += " · \(formatDuration(minutes: mins)) to full"
            } else if power.fullyCharged {
                charger += " · Charged"
            }
            menu.addItem(infoItem(charger))
        } else if power.batteryPercent != nil {
            let status = power.timeRemainingMinutes.map { "On Battery — \(formatDuration(minutes: $0)) left" } ?? "On Battery"
            menu.addItem(infoItem(status))
        }
        if let pct = power.batteryPercent {
            var parts = ["Battery — \(pct)%"]
            if let health = power.healthPercent { parts.append("Health \(health)%") }
            if let cycles = power.cycleCount { parts.append("\(cycles) cycles") }
            menu.addItem(infoItem(parts.joined(separator: " · ")))
        }
    }
}

// MARK: - Storage & Swap

struct StorageSwapSnapshot: Equatable {
    let freeBytes: Int64
    let totalBytes: Int64
    let purgeableBytes: Int64
    let swapUsedBytes: UInt64
    let swapTotalBytes: UInt64
}

func formatDiskGB(_ bytes: Int64) -> String {
    ByteCountFormatter.string(fromByteCount: max(0, bytes), countStyle: .file)
}

func formatSwapSize(_ bytes: UInt64) -> String {
    if bytes == 0 { return "0 MB" }
    return ByteCountFormatter.string(fromByteCount: Int64(min(bytes, UInt64(Int64.max))), countStyle: .memory)
}

func storageMenuTitle(_ info: StorageSwapSnapshot?) -> String {
    guard let info else { return "Storage: Unavailable" }
    return "Storage: \(formatDiskGB(info.freeBytes)) free · Swap \(formatSwapSize(info.swapUsedBytes))"
}

func readStorageSwapSnapshot() -> StorageSwapSnapshot? {
    let url = URL(fileURLWithPath: "/System/Volumes/Data")
    guard let values = try? url.resourceValues(forKeys: [
        .volumeTotalCapacityKey,
        .volumeAvailableCapacityKey,
        .volumeAvailableCapacityForImportantUsageKey,
    ]),
          let total = values.volumeTotalCapacity,
          let available = values.volumeAvailableCapacity
    else { return nil }
    let important = values.volumeAvailableCapacityForImportantUsage ?? Int64(available)
    let purgeable = max(0, important - Int64(available))

    var swap = xsw_usage()
    var swapSize = MemoryLayout<xsw_usage>.size
    let hasSwap = sysctlbyname("vm.swapusage", &swap, &swapSize, nil, 0) == 0

    return StorageSwapSnapshot(
        freeBytes: Int64(available),
        totalBytes: Int64(total),
        purgeableBytes: purgeable,
        swapUsedBytes: hasSwap ? swap.xsu_used : 0,
        swapTotalBytes: hasSwap ? swap.xsu_total : 0
    )
}

@MainActor
final class StorageMenu: NSObject, NSMenuDelegate {
    let item = NSMenuItem(title: "Storage", action: nil, keyEquivalent: "")
    private var snapshot: StorageSwapSnapshot?
    private var isSubmenuOpen = false

    override init() {
        super.init()
        let submenu = NSMenu(title: "Storage")
        submenu.delegate = self
        submenu.autoenablesItems = false
        item.submenu = submenu
        refresh()
    }

    func refresh() {
        snapshot = readStorageSwapSnapshot()
        item.title = storageMenuTitle(snapshot)
        item.isEnabled = snapshot != nil
        if isSubmenuOpen, let submenu = item.submenu {
            rebuildSubmenu(submenu)
        }
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        refresh()
        rebuildSubmenu(menu)
    }

    func menuWillOpen(_ menu: NSMenu) {
        isSubmenuOpen = true
        refresh()
        rebuildSubmenu(menu)
    }

    func menuDidClose(_ menu: NSMenu) {
        isSubmenuOpen = false
    }

    private func rebuildSubmenu(_ menu: NSMenu) {
        menu.removeAllItems()
        guard let info = snapshot else {
            menu.addItem(infoItem("Storage data unavailable"))
            return
        }
        menu.addItem(infoItem("Free — \(formatDiskGB(info.freeBytes)) / \(formatDiskGB(info.totalBytes))"))
        menu.addItem(infoItem("Purgeable — \(formatDiskGB(info.purgeableBytes))"))
        let swapLine = info.swapTotalBytes > 0
            ? "Swap Used — \(formatSwapSize(info.swapUsedBytes)) / \(formatSwapSize(info.swapTotalBytes))"
            : "Swap Used — \(formatSwapSize(info.swapUsedBytes))"
        menu.addItem(infoItem(swapLine))
        menu.addItem(.separator())

        let openItem = NSMenuItem(title: "Open Storage Settings…", action: #selector(openStorageSettings), keyEquivalent: "")
        openItem.target = self
        menu.addItem(openItem)
    }

    @objc private func openStorageSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.settings.Storage") {
            NSWorkspace.shared.open(url)
        }
    }
}

// MARK: - Network & Local IP

struct NetworkSnapshot: Equatable {
    let downBytesPerSec: Double
    let upBytesPerSec: Double
    let primaryIP: String?
    let primaryInterface: String?
}

func formatNetworkRate(_ bytesPerSec: Double) -> String {
    let rate = max(0, bytesPerSec)
    if rate < 1_000_000 {
        let kb = rate / 1_000
        if kb < 10 && kb > 0 {
            return "\(kb.formatted(.number.precision(.fractionLength(1)))) KB/s"
        }
        return "\(Int(kb.rounded())) KB/s"
    }
    if rate < 1_000_000_000 {
        return "\((rate / 1_000_000).formatted(.number.precision(.fractionLength(1)))) MB/s"
    }
    return "\((rate / 1_000_000_000).formatted(.number.precision(.fractionLength(2)))) GB/s"
}

func selectPrimaryIP(from candidates: [(interface: String, ip: String)]) -> (interface: String, ip: String)? {
    let usable = candidates.filter { !$0.ip.hasPrefix("169.254.") && !$0.ip.hasPrefix("127.") }
    if let en0 = usable.first(where: { $0.interface == "en0" }) {
        return en0
    }
    return usable.sorted { lhs, rhs in
        lhs.interface.compare(rhs.interface, options: .numeric) == .orderedAscending
    }.first
}

func networkMenuTitle(_ net: NetworkSnapshot) -> String {
    "Network: ↓ \(formatNetworkRate(net.downBytesPerSec)) · ↑ \(formatNetworkRate(net.upBytesPerSec))"
}

final class NetworkSampler {
    private struct Counters {
        let inBytes: UInt32
        let outBytes: UInt32
    }

    private var previous: [String: Counters] = [:]
    private var previousUptimeNs: UInt64 = 0
    private(set) var snapshot = NetworkSnapshot(downBytesPerSec: 0, upBytesPerSec: 0, primaryIP: nil, primaryInterface: nil)

    func refresh() {
        let now = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0 else { return }
        defer { freeifaddrs(ifaddr) }

        var current: [String: Counters] = [:]
        var ips: [(interface: String, ip: String)] = []

        var cursor = ifaddr
        while let entry = cursor {
            let flags = Int32(entry.pointee.ifa_flags)
            let isActive = (flags & IFF_UP) != 0 && (flags & IFF_RUNNING) != 0 && (flags & IFF_LOOPBACK) == 0
            let name = String(cString: entry.pointee.ifa_name)
            if isActive, name.hasPrefix("en"), let addr = entry.pointee.ifa_addr {
                let family = addr.pointee.sa_family
                if family == UInt8(AF_LINK), let data = entry.pointee.ifa_data?.assumingMemoryBound(to: if_data.self).pointee {
                    current[name] = Counters(inBytes: data.ifi_ibytes, outBytes: data.ifi_obytes)
                } else if family == UInt8(AF_INET) {
                    var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                    if getnameinfo(addr, socklen_t(addr.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 {
                        let ip = String(cString: host)
                        if !ip.isEmpty { ips.append((name, ip)) }
                    }
                }
            }
            cursor = entry.pointee.ifa_next
        }

        let elapsedSec = previousUptimeNs > 0 && now > previousUptimeNs
            ? Double(now - previousUptimeNs) / 1_000_000_000
            : 0
        var down: Double = 0
        var up: Double = 0
        if elapsedSec > 0 {
            for (name, counters) in current {
                guard let old = previous[name] else { continue }
                let dIn = UInt64(counters.inBytes &- old.inBytes)
                let dOut = UInt64(counters.outBytes &- old.outBytes)
                down += Double(dIn) / elapsedSec
                up += Double(dOut) / elapsedSec
            }
        }
        previous = current
        previousUptimeNs = now

        let primary = selectPrimaryIP(from: ips)
        snapshot = NetworkSnapshot(
            downBytesPerSec: down,
            upBytesPerSec: up,
            primaryIP: primary?.ip,
            primaryInterface: primary?.interface
        )
    }
}

@MainActor
final class NetworkMenu: NSObject, NSMenuDelegate {
    let item = NSMenuItem(title: "Network", action: nil, keyEquivalent: "")
    private let sampler = NetworkSampler()
    private var isSubmenuOpen = false

    override init() {
        super.init()
        let submenu = NSMenu(title: "Network")
        submenu.delegate = self
        submenu.autoenablesItems = false
        item.submenu = submenu
        tick(updateMenu: true)
    }

    func tick(updateMenu: Bool) {
        sampler.refresh()
        if updateMenu || isSubmenuOpen {
            updateUI()
        }
    }

    func updateUI() {
        item.title = networkMenuTitle(sampler.snapshot)
        if isSubmenuOpen, let submenu = item.submenu {
            rebuildSubmenu(submenu)
        }
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        updateUI()
        rebuildSubmenu(menu)
    }

    func menuWillOpen(_ menu: NSMenu) {
        isSubmenuOpen = true
        updateUI()
        rebuildSubmenu(menu)
    }

    func menuDidClose(_ menu: NSMenu) {
        isSubmenuOpen = false
    }

    private func rebuildSubmenu(_ menu: NSMenu) {
        menu.removeAllItems()
        let net = sampler.snapshot
        menu.addItem(infoItem("Download — \(formatNetworkRate(net.downBytesPerSec))"))
        menu.addItem(infoItem("Upload — \(formatNetworkRate(net.upBytesPerSec))"))
        menu.addItem(.separator())
        if let ip = net.primaryIP {
            let suffix = net.primaryInterface.map { " (\($0))" } ?? ""
            let copyItem = NSMenuItem(title: "Copy IP: \(ip)\(suffix)", action: #selector(copyIP), keyEquivalent: "")
            copyItem.target = self
            menu.addItem(copyItem)
        } else {
            menu.addItem(infoItem("No local IP address"))
        }
    }

    @objc private func copyIP() {
        guard let ip = sampler.snapshot.primaryIP else { return }
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(ip, forType: .string)
    }
}

private func infoItem(_ title: String) -> NSMenuItem {
    let entry = NSMenuItem(title: title, action: nil, keyEquivalent: "")
    entry.isEnabled = false
    entry.attributedTitle = NSAttributedString(
        string: title,
        attributes: [.font: NSFont.monospacedDigitSystemFont(ofSize: 13, weight: .regular)]
    )
    return entry
}
