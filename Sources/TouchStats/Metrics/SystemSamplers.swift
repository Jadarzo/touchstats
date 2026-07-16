import Foundation
import Darwin

/// CPU busy fraction (0...1), derived from the delta between two tick snapshots.
final class CPUSampler {
    private var prevBusy = 0.0
    private var prevTotal = 0.0

    func sample() -> Double {
        var cpuCount = natural_t(0)
        var infoCount = mach_msg_type_number_t(0)
        var info: processor_info_array_t?

        let result = host_processor_info(
            mach_host_self(), PROCESSOR_CPU_LOAD_INFO, &cpuCount, &info, &infoCount
        )
        guard result == KERN_SUCCESS, let info else { return 0 }
        defer {
            vm_deallocate(
                mach_task_self_,
                vm_address_t(UInt(bitPattern: info)),
                vm_size_t(Int(infoCount) * MemoryLayout<integer_t>.stride)
            )
        }

        var busy = 0.0
        var total = 0.0
        for cpu in 0..<Int(cpuCount) {
            let base = cpu * Int(CPU_STATE_MAX)
            let user = Double(info[base + Int(CPU_STATE_USER)])
            let system = Double(info[base + Int(CPU_STATE_SYSTEM)])
            let nice = Double(info[base + Int(CPU_STATE_NICE)])
            let idle = Double(info[base + Int(CPU_STATE_IDLE)])
            busy += user + system + nice
            total += user + system + nice + idle
        }

        let deltaBusy = busy - prevBusy
        let deltaTotal = total - prevTotal
        prevBusy = busy
        prevTotal = total

        guard deltaTotal > 0 else { return 0 }
        return min(1, max(0, deltaBusy / deltaTotal))
    }
}

/// Memory pressure the way Activity Monitor counts "Memory Used":
/// active + wired + compressed pages.
enum MemorySampler {
    static let physical = Double(ProcessInfo.processInfo.physicalMemory)

    static func sample() -> (usedFraction: Double, usedBytes: Double) {
        var stats = vm_statistics64_data_t()
        var count = mach_msg_type_number_t(
            MemoryLayout<vm_statistics64_data_t>.stride / MemoryLayout<integer_t>.stride
        )

        let result = withUnsafeMutablePointer(to: &stats) { ptr in
            ptr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                host_statistics64(mach_host_self(), HOST_VM_INFO64, $0, &count)
            }
        }
        guard result == KERN_SUCCESS else { return (0, 0) }

        let pageSize = Double(vm_kernel_page_size)
        let used = (Double(stats.active_count)
                    + Double(stats.wire_count)
                    + Double(stats.compressor_page_count)) * pageSize
        return (min(1, used / physical), used)
    }
}

/// Aggregate throughput across every non-loopback interface, as bytes/sec.
final class NetworkSampler {
    private var prevIn: UInt64 = 0
    private var prevOut: UInt64 = 0
    private var prevTime = CFAbsoluteTimeGetCurrent()
    private var primed = false

    func sample() -> (down: Double, up: Double) {
        var totalIn: UInt64 = 0
        var totalOut: UInt64 = 0

        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0, let first = head else { return (0, 0) }
        defer { freeifaddrs(head) }

        for ifa in sequence(first: first, next: { $0.pointee.ifa_next }) {
            guard let addr = ifa.pointee.ifa_addr,
                  addr.pointee.sa_family == UInt8(AF_LINK),
                  ifa.pointee.ifa_flags & UInt32(IFF_LOOPBACK) == 0,
                  let dataPtr = ifa.pointee.ifa_data
            else { continue }

            let data = dataPtr.assumingMemoryBound(to: if_data.self).pointee
            totalIn += UInt64(data.ifi_ibytes)
            totalOut += UInt64(data.ifi_obytes)
        }

        let now = CFAbsoluteTimeGetCurrent()
        let elapsed = now - prevTime
        defer {
            prevIn = totalIn
            prevOut = totalOut
            prevTime = now
            primed = true
        }

        // Counters are cumulative since boot: the first read has no baseline to
        // diff against, and interfaces coming and going can make totals shrink.
        guard primed, elapsed > 0, totalIn >= prevIn, totalOut >= prevOut else { return (0, 0) }
        return (Double(totalIn - prevIn) / elapsed, Double(totalOut - prevOut) / elapsed)
    }
}
