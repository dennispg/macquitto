import Darwin
import Foundation

/// One reading of CPU, memory, disk and network use.
struct SystemStats: Equatable {
    /// Percent of CPU time in use across all cores since the previous reading.
    var cpuUsage: Double?
    /// 1-minute load average.
    var loadAverage: Double?
    var memoryUsedBytes: UInt64?
    var memoryTotalBytes: UInt64?
    /// Startup disk.
    var diskFreeBytes: UInt64?
    var diskTotalBytes: UInt64?
    /// Bytes per second since the previous reading, over the wired and Wi-Fi interfaces.
    var networkDownloadRate: Double?
    var networkUploadRate: Double?

    var memoryUsage: Double? {
        SystemStatsSampler.percent(used: memoryUsedBytes, total: memoryTotalBytes)
    }

    var diskUsage: Double? {
        guard let free = diskFreeBytes, let total = diskTotalBytes, total >= free else { return nil }
        return SystemStatsSampler.percent(used: total - free, total: total)
    }
}

/// Reads system statistics. CPU use and network rates are measured between two
/// readings, so an instance remembers the previous one; use one instance per reader.
final class SystemStatsSampler {
    struct CPUTicks: Equatable {
        var user: UInt32
        var system: UInt32
        var idle: UInt32
        var nice: UInt32
    }

    struct NetworkCounters: Equatable {
        var received: UInt64
        var sent: UInt64
    }

    private let lock = NSLock()
    private var previousCPU: CPUTicks?
    private var previousNetwork: (counters: NetworkCounters, time: Date)?

    /// True once a reading has been taken, so the next one can report CPU use and rates.
    var hasBaseline: Bool {
        lock.lock()
        defer { lock.unlock() }
        return previousCPU != nil || previousNetwork != nil
    }

    func sample(now: Date = Date()) -> SystemStats {
        lock.lock()
        defer { lock.unlock() }

        var stats = SystemStats()

        if let ticks = Self.cpuTicks() {
            if let previous = previousCPU {
                stats.cpuUsage = Self.cpuUsage(from: previous, to: ticks)
            }
            previousCPU = ticks
        }
        stats.loadAverage = Self.loadAverage()

        if let memory = Self.memory() {
            stats.memoryUsedBytes = memory.used
            stats.memoryTotalBytes = memory.total
        }

        if let disk = Self.disk() {
            stats.diskFreeBytes = disk.free
            stats.diskTotalBytes = disk.total
        }

        if let counters = Self.networkCounters() {
            if let previous = previousNetwork {
                let seconds = now.timeIntervalSince(previous.time)
                stats.networkDownloadRate = Self.rate(from: previous.counters.received, to: counters.received, seconds: seconds)
                stats.networkUploadRate = Self.rate(from: previous.counters.sent, to: counters.sent, seconds: seconds)
            }
            previousNetwork = (counters, now)
        }

        return stats
    }

    // MARK: - Calculations

    /// Percent of CPU time that was not idle between two readings.
    /// The kernel's tick counters are 32-bit and wrap, hence the wrapping subtraction.
    static func cpuUsage(from previous: CPUTicks, to current: CPUTicks) -> Double? {
        let user = Double(current.user &- previous.user)
        let system = Double(current.system &- previous.system)
        let idle = Double(current.idle &- previous.idle)
        let nice = Double(current.nice &- previous.nice)
        let total = user + system + idle + nice
        guard total > 0 else { return nil }
        return (user + system + nice) / total * 100
    }

    /// Bytes per second between two counter readings. Nil when no time has passed
    /// or the counter went backwards (an interface was reset or removed).
    static func rate(from previous: UInt64, to current: UInt64, seconds: TimeInterval) -> Double? {
        guard seconds > 0, current >= previous else { return nil }
        return Double(current - previous) / seconds
    }

    static func percent(used: UInt64?, total: UInt64?) -> Double? {
        guard let used, let total, total > 0 else { return nil }
        return min(100, Double(used) / Double(total) * 100)
    }

    /// Memory in use, counted as Activity Monitor's "Memory Used" does:
    /// app memory (internal minus purgeable) plus wired plus compressed.
    static func usedMemoryPages(internalPages: UInt64, purgeable: UInt64, wired: UInt64, compressed: UInt64) -> UInt64 {
        let app = internalPages >= purgeable ? internalPages - purgeable : 0
        return app + wired + compressed
    }

    // MARK: - Reading the system

    static func cpuTicks() -> CPUTicks? {
        var info = host_cpu_load_info()
        var count = mach_msg_type_number_t(MemoryLayout<host_cpu_load_info_data_t>.stride / MemoryLayout<integer_t>.stride)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                host_statistics(mach_host_self(), HOST_CPU_LOAD_INFO, $0, &count)
            }
        }
        guard result == KERN_SUCCESS else { return nil }
        // cpu_ticks is ordered user, system, idle, nice.
        return CPUTicks(
            user: info.cpu_ticks.0,
            system: info.cpu_ticks.1,
            idle: info.cpu_ticks.2,
            nice: info.cpu_ticks.3
        )
    }

    static func loadAverage() -> Double? {
        var averages = [Double](repeating: 0, count: 3)
        guard getloadavg(&averages, 3) >= 1 else { return nil }
        return averages[0]
    }

    static func memory() -> (used: UInt64, total: UInt64)? {
        var stats = vm_statistics64()
        var count = mach_msg_type_number_t(MemoryLayout<vm_statistics64_data_t>.stride / MemoryLayout<integer_t>.stride)
        let result = withUnsafeMutablePointer(to: &stats) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                host_statistics64(mach_host_self(), HOST_VM_INFO64, $0, &count)
            }
        }
        guard result == KERN_SUCCESS else { return nil }

        var pageSize: vm_size_t = 0
        guard host_page_size(mach_host_self(), &pageSize) == KERN_SUCCESS, pageSize > 0 else { return nil }

        let pages = usedMemoryPages(
            internalPages: UInt64(stats.internal_page_count),
            purgeable: UInt64(stats.purgeable_count),
            wired: UInt64(stats.wire_count),
            compressed: UInt64(stats.compressor_page_count)
        )
        let total = ProcessInfo.processInfo.physicalMemory
        return (min(pages * UInt64(pageSize), total), total)
    }

    /// Free and total space on the startup disk. "Free" is what Finder reports:
    /// it includes space macOS can reclaim by purging caches.
    static func disk(at path: String = "/") -> (free: UInt64, total: UInt64)? {
        let url = URL(fileURLWithPath: path)
        guard let values = try? url.resourceValues(forKeys: [
            .volumeTotalCapacityKey,
            .volumeAvailableCapacityForImportantUsageKey,
            .volumeAvailableCapacityKey,
        ]), let total = values.volumeTotalCapacity, total > 0 else {
            return nil
        }

        var free = values.volumeAvailableCapacityForImportantUsage ?? 0
        if free <= 0 {
            free = Int64(values.volumeAvailableCapacity ?? 0)
        }
        return (UInt64(max(0, min(free, Int64(total)))), UInt64(total))
    }

    /// Bytes received and sent since boot, summed over the Ethernet and Wi-Fi
    /// interfaces (`en*`). Tunnels, bridges and loopback carry the same traffic
    /// again and would be counted twice.
    static func networkCounters() -> NetworkCounters? {
        var mib: [Int32] = [CTL_NET, PF_ROUTE, 0, 0, NET_RT_IFLIST2, 0]
        var length = 0
        guard sysctl(&mib, UInt32(mib.count), nil, &length, nil, 0) == 0, length > 0 else { return nil }

        var buffer = [UInt8](repeating: 0, count: length)
        guard sysctl(&mib, UInt32(mib.count), &buffer, &length, nil, 0) == 0 else { return nil }

        var counters = NetworkCounters(received: 0, sent: 0)
        buffer.withUnsafeBytes { raw in
            var offset = 0
            while offset + MemoryLayout<if_msghdr>.size <= length {
                let header = raw.loadUnaligned(fromByteOffset: offset, as: if_msghdr.self)
                let messageLength = Int(header.ifm_msglen)
                guard messageLength > 0 else { break }

                if Int32(header.ifm_type) == RTM_IFINFO2, offset + MemoryLayout<if_msghdr2>.size <= length {
                    let info = raw.loadUnaligned(fromByteOffset: offset, as: if_msghdr2.self)
                    if interfaceName(index: UInt32(info.ifm_index))?.hasPrefix("en") == true {
                        counters.received += info.ifm_data.ifi_ibytes
                        counters.sent += info.ifm_data.ifi_obytes
                    }
                }
                offset += messageLength
            }
        }
        return counters
    }

    private static func interfaceName(index: UInt32) -> String? {
        var name = [CChar](repeating: 0, count: Int(IF_NAMESIZE))
        guard if_indextoname(index, &name) != nil else { return nil }
        return String(cString: name)
    }
}
