import Foundation
import IOKit

/// Percent values; nil when macOS does not give the data.
struct Stats: Equatable {
    var cpu: Int?
    var ram: Int?
    var disk: Int?
    var gpu: Int?
}

func percent(_ part: UInt64, of total: UInt64) -> Int? {
    guard total > 0, part <= total else { return nil }
    return Int((Double(part) * 100 / Double(total)).rounded())
}

final class Sampler {
    private let host = mach_host_self()
    private var lastTicks: [natural_t]?
    private var accelerator: io_service_t = 0

    func sample() -> Stats {
        Stats(cpu: cpu(), ram: ram(), disk: disk(), gpu: gpu())
    }

    /// Use since the previous call, so the first call returns nil.
    private func cpu() -> Int? {
        var info = host_cpu_load_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout.size(ofValue: info) / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                host_statistics(host, HOST_CPU_LOAD_INFO, $0, &count)
            }
        }
        guard result == KERN_SUCCESS else { return nil }
        // Order: user, system, idle, nice.
        let ticks = [info.cpu_ticks.0, info.cpu_ticks.1, info.cpu_ticks.2, info.cpu_ticks.3]
        defer { lastTicks = ticks }
        guard let lastTicks else { return nil }
        // The kernel counters are 32 bit and wrap around.
        let delta = zip(ticks, lastTicks).map { UInt64($0 &- $1) }
        let total = delta.reduce(0, +)
        return percent(total - delta[Int(CPU_STATE_IDLE)], of: total)
    }

    /// Activity Monitor's "Memory Used": app memory, wired and compressed.
    private func ram() -> Int? {
        var info = vm_statistics64_data_t()
        var count = mach_msg_type_number_t(MemoryLayout.size(ofValue: info) / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                host_statistics64(host, HOST_VM_INFO64, $0, &count)
            }
        }
        guard result == KERN_SUCCESS else { return nil }
        let app = info.internal_page_count > info.purgeable_count ? info.internal_page_count - info.purgeable_count : 0
        let pages = UInt64(app) + UInt64(info.wire_count) + UInt64(info.compressor_page_count)
        return percent(pages * UInt64(getpagesize()), of: ProcessInfo.processInfo.physicalMemory)
    }

    private func disk() -> Int? {
        var fs = statfs()
        guard statfs("/System/Volumes/Data", &fs) == 0, fs.f_bavail <= fs.f_blocks else { return nil }
        return percent(fs.f_blocks - fs.f_bavail, of: fs.f_blocks)
    }

    /// Reads an undocumented IOKit key that needs no root.
    private func gpu() -> Int? {
        if accelerator == 0 {
            accelerator = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOAccelerator"))
        }
        guard accelerator != 0,
              let property = IORegistryEntryCreateCFProperty(accelerator, "PerformanceStatistics" as CFString, kCFAllocatorDefault, 0),
              let statistics = property.takeRetainedValue() as? [String: Any]
        else { return nil }
        return statistics["Device Utilization %"] as? Int
    }
}
