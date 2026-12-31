import AppKit
import IOKit

struct ProcessUse {
    let pid: pid_t
    /// Short kernel name, used with `started` to tell a process from a reused PID.
    let command: String
    /// Percent of one core, so it can be above 100.
    let cpu: Double
    /// Percent of GPU time over the sampling interval.
    let gpu: Double
    /// Physical footprint, like Activity Monitor's "Memory".
    let memory: UInt64
    /// Start time in microseconds since 1970.
    let started: UInt64
}

func parseClientPID(_ creator: String) -> pid_t? {
    guard creator.hasPrefix("pid ") else { return nil }
    let rest = creator.dropFirst(4)
    let token = rest.firstIndex(of: ",").map { rest[..<$0] } ?? rest
    guard let pid = pid_t(token.trimmingCharacters(in: .whitespaces)), pid > 0 else { return nil }
    return pid
}

func accumulatedGPUTime(from appUsage: [[String: Any]]) -> UInt64 {
    var total: UInt64 = 0
    for entry in appUsage {
        if let ns = entry["accumulatedGPUTime"] as? UInt64 {
            total &+= ns
        } else if let ns = entry["accumulatedGPUTime"] as? Int64, ns > 0 {
            total &+= UInt64(ns)
        } else if let number = entry["accumulatedGPUTime"] as? NSNumber, number.int64Value > 0 {
            total &+= number.uint64Value
        }
    }
    return total
}

func gpuPercent(deltaNs: UInt64, elapsedNs: UInt64) -> Double {
    guard elapsedNs > 0 else { return 0 }
    return Double(deltaNs) / Double(elapsedNs) * 100
}

/// Reads undocumented IOKit per-client GPU time (nanoseconds) without root.
func sampleGPUTimeByPID() -> [pid_t: UInt64] {
    var totals: [pid_t: UInt64] = [:]
    var iterator: io_iterator_t = 0
    guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOAccelerator"), &iterator) == KERN_SUCCESS else {
        return totals
    }
    defer { IOObjectRelease(iterator) }
    while case let accelerator = IOIteratorNext(iterator), accelerator != 0 {
        defer { IOObjectRelease(accelerator) }
        var children: io_iterator_t = 0
        guard IORegistryEntryGetChildIterator(accelerator, kIOServicePlane, &children) == KERN_SUCCESS else { continue }
        defer { IOObjectRelease(children) }
        while case let child = IOIteratorNext(children), child != 0 {
            defer { IOObjectRelease(child) }
            guard let creator = IORegistryEntryCreateCFProperty(child, "IOUserClientCreator" as CFString, kCFAllocatorDefault, 0)?
                    .takeRetainedValue() as? String,
                  let pid = parseClientPID(creator),
                  let usage = IORegistryEntryCreateCFProperty(child, "AppUsage" as CFString, kCFAllocatorDefault, 0)?
                    .takeRetainedValue() as? [[String: Any]]
            else { continue }
            let sum = accumulatedGPUTime(from: usage)
            if sum > 0 {
                totals[pid, default: 0] &+= sum
            }
        }
    }
    return totals
}

private func cString<T>(_ field: T) -> String {
    withUnsafeBytes(of: field) { bytes in
        guard let base = bytes.bindMemory(to: CChar.self).baseAddress else { return "" }
        return String(cString: base)
    }
}

private func bsdInfo(of pid: pid_t) -> proc_bsdinfo? {
    var info = proc_bsdinfo()
    let size = Int32(MemoryLayout<proc_bsdinfo>.size)
    return proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size ? info : nil
}

private func startedMicros(_ info: proc_bsdinfo) -> UInt64 {
    info.pbi_start_tvsec * 1_000_000 + info.pbi_start_tvusec
}

/// Keeps a recent list of the user's processes. Menus read it without waiting for a scan.
final class ProcessSampler {
    private struct Ticks {
        let cpu: UInt64
        let gpu: UInt64
        let started: UInt64
    }

    private var previous: [pid_t: Ticks] = [:]
    private var previousTime: UInt64 = 0
    private var previousUptimeNs: UInt64 = 0
    private var lastScan: UInt64 = 0
    private(set) var processes: [ProcessUse] = []

    /// Rescans at most every 2 seconds; `force` is for the self-test.
    func refresh(force: Bool = false) {
        let uptime = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
        guard force || lastScan == 0 || uptime >= lastScan + 1_500_000_000 else { return }
        lastScan = uptime
        // proc_pid_rusage CPU times use the same ticks as mach_absolute_time.
        let now = mach_absolute_time()
        let gpuByPID = sampleGPUTimeByPID()
        let own = getpid()
        let count = Int(proc_listallpids(nil, 0))
        guard count > 0 else {
            processes = []
            return
        }
        var capacity = count + 64
        var pids: [pid_t] = []
        while true {
            var buffer = [pid_t](repeating: 0, count: capacity)
            let listed = Int(proc_listallpids(&buffer, Int32(capacity * MemoryLayout<pid_t>.size)))
            guard listed > 0 else {
                processes = []
                return
            }
            if listed < capacity {
                pids = Array(buffer.prefix(listed))
                break
            }
            capacity *= 2
        }

        let elapsed = previousTime > 0 && now > previousTime ? now - previousTime : 0
        let elapsedNs = previousUptimeNs > 0 && uptime > previousUptimeNs ? uptime - previousUptimeNs : 0
        var next: [pid_t: Ticks] = [:]
        var found: [ProcessUse] = []
        found.reserveCapacity(count)
        for pid in pids where pid > 0 && pid != own {
            guard let bsd = bsdInfo(of: pid), bsd.pbi_uid == getuid() else { continue }
            let command = cString(bsd.pbi_comm)
            // Stopping loginwindow logs the user out.
            guard !command.isEmpty, command != "loginwindow" else { continue }
            var usage = rusage_info_v4()
            let result = withUnsafeMutablePointer(to: &usage) {
                $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(pid, RUSAGE_INFO_V4, $0) }
            }
            guard result == 0 else { continue }
            let started = startedMicros(bsd)
            let ticks = usage.ri_user_time + usage.ri_system_time
            let gpuNs = gpuByPID[pid] ?? 0
            let cpu: Double
            let gpu: Double
            if elapsed > 0, let old = previous[pid], old.started == started {
                cpu = ticks >= old.cpu ? Double(ticks - old.cpu) / Double(elapsed) * 100 : 0
                gpu = gpuNs >= old.gpu ? gpuPercent(deltaNs: gpuNs - old.gpu, elapsedNs: elapsedNs) : 0
            } else {
                // A new process: average CPU over its life; wait for a delta before reporting GPU %.
                let life = now > usage.ri_proc_start_abstime ? now - usage.ri_proc_start_abstime : 0
                cpu = life > 0 ? Double(ticks) / Double(life) * 100 : 0
                gpu = 0
            }
            next[pid] = Ticks(cpu: ticks, gpu: gpuNs, started: started)
            found.append(ProcessUse(pid: pid, command: command, cpu: cpu, gpu: gpu, memory: usage.ri_phys_footprint, started: started))
        }
        previous = next
        previousTime = now
        previousUptimeNs = uptime
        processes = found
    }
}

/// The app name for apps, the executable name for other processes.
func displayName(for process: ProcessUse) -> String {
    if let name = NSRunningApplication(processIdentifier: process.pid)?.localizedName, !name.isEmpty {
        return name
    }
    var buffer = [CChar](repeating: 0, count: 4096)
    if proc_pidpath(process.pid, &buffer, UInt32(buffer.count)) > 0 {
        let name = URL(fileURLWithPath: String(cString: buffer)).lastPathComponent
        if !name.isEmpty { return name }
    }
    return process.command
}

private func icon(for process: ProcessUse) -> NSImage {
    if let appIcon = NSRunningApplication(processIdentifier: process.pid)?.icon {
        let copy = appIcon.copy() as? NSImage ?? appIcon
        copy.size = NSSize(width: 16, height: 16)
        return copy
    }
    let symbol = NSImage(systemSymbolName: "gearshape", accessibilityDescription: nil) ?? NSImage()
    symbol.isTemplate = true
    return symbol
}

/// True only for the same process, not a new one that got its PID.
func stillRunning(_ process: ProcessUse) -> Bool {
    guard let info = bsdInfo(of: process.pid) else { return false }
    return info.pbi_uid == getuid() && startedMicros(info) == process.started
}

/// Apps get the normal quit, so they can ask to save; other processes get a signal.
func stop(_ process: ProcessUse, force: Bool) -> Bool {
    guard stillRunning(process) else { return false }
    if let app = NSRunningApplication(processIdentifier: process.pid) {
        return force ? app.forceTerminate() : app.terminate()
    }
    return kill(process.pid, force ? SIGKILL : SIGTERM) == 0
}

/// A submenu with the five processes that use the most of one resource. It reads the sampler's snapshot.
@MainActor
final class TopMenu: NSObject, NSMenuDelegate {
    let item: NSMenuItem
    private let sampler: ProcessSampler
    private let filter: (ProcessUse) -> Bool
    private let order: (ProcessUse, ProcessUse) -> Bool
    private let value: (ProcessUse) -> String
    private let emptyTitle: String

    init(
        title: String,
        sampler: ProcessSampler,
        filter: @escaping (ProcessUse) -> Bool = { _ in true },
        order: @escaping (ProcessUse, ProcessUse) -> Bool,
        emptyTitle: String = "No processes",
        value: @escaping (ProcessUse) -> String
    ) {
        item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        self.sampler = sampler
        self.filter = filter
        self.order = order
        self.emptyTitle = emptyTitle
        self.value = value
        super.init()
        item.submenu = NSMenu(title: title)
        item.submenu?.delegate = self
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        sampler.refresh()
        let top = sampler.processes.filter(filter).sorted(by: order).prefix(5)
        guard !top.isEmpty else {
            let empty = NSMenuItem(title: emptyTitle, action: nil, keyEquivalent: "")
            empty.isEnabled = false
            menu.addItem(empty)
            return
        }
        for process in top {
            let title = "\(displayName(for: process)) — \(value(process))"
            let entry = NSMenuItem(title: title, action: #selector(ask(_:)), keyEquivalent: "")
            entry.target = self
            entry.representedObject = process
            entry.image = icon(for: process)
            entry.attributedTitle = NSAttributedString(
                string: title, attributes: [.font: NSFont.monospacedDigitSystemFont(ofSize: 13, weight: .regular)])
            entry.toolTip = "PID \(process.pid). Click to quit."
            menu.addItem(entry)
        }
    }

    @objc private func ask(_ entry: NSMenuItem) {
        guard let process = entry.representedObject as? ProcessUse else { return }
        let name = displayName(for: process)
        let alert = NSAlert()
        alert.messageText = "Quit \(name)?"
        alert.informativeText = "PID \(process.pid). Force Quit loses unsaved changes."
        alert.addButton(withTitle: "Quit")
        alert.addButton(withTitle: "Force Quit").hasDestructiveAction = true
        alert.addButton(withTitle: "Cancel")
        NSApp.activate()
        let answer = alert.runModal()
        guard answer == .alertFirstButtonReturn || answer == .alertSecondButtonReturn else { return }
        if !stop(process, force: answer == .alertSecondButtonReturn), stillRunning(process) {
            let failure = NSAlert()
            failure.messageText = "Could not quit \(name)."
            failure.runModal()
        }
    }
}
