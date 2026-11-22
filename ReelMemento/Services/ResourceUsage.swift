import Darwin
import Foundation

/// CPU and memory used by this process, read with public Mach APIs. GPU is not reported: iOS has no
/// public API for GPU usage, and encoding runs on the hardware media engine rather than the GPU.
struct ResourceUsage: Sendable, Equatable {
    /// Share of all CPU cores, 0…1.
    var cpu: Double
    /// Physical footprint: the value Xcode shows and the system memory limit applies to.
    var memoryBytes: UInt64

    /// Share of the device's physical memory, 0…1.
    var memory: Double { Double(memoryBytes) / Double(ProcessInfo.processInfo.physicalMemory) }

    static func current() -> ResourceUsage? {
        guard let cpu = cpuUsage(), let footprint = physicalFootprint() else { return nil }
        return ResourceUsage(cpu: cpu, memoryBytes: footprint)
    }

    /// Per-thread usage (each thread 0…1 of one core), summed and divided by the core count.
    private static func cpuUsage() -> Double? {
        let task = mach_task_self_
        var threads: thread_act_array_t?
        var count: mach_msg_type_number_t = 0
        guard task_threads(task, &threads, &count) == KERN_SUCCESS, let threads else { return nil }
        defer {
            vm_deallocate(task, vm_address_t(UInt(bitPattern: threads)),
                          vm_size_t(Int(count) * MemoryLayout<thread_t>.stride))
        }
        var total = 0.0
        for i in 0..<Int(count) {
            var info = thread_basic_info()
            var size = mach_msg_type_number_t(MemoryLayout<thread_basic_info>.size / MemoryLayout<integer_t>.size)
            let result = withUnsafeMutablePointer(to: &info) {
                $0.withMemoryRebound(to: integer_t.self, capacity: Int(size)) {
                    thread_info(threads[i], thread_flavor_t(THREAD_BASIC_INFO), $0, &size)
                }
            }
            if result == KERN_SUCCESS, info.flags & TH_FLAGS_IDLE == 0 {
                total += Double(info.cpu_usage) / Double(TH_USAGE_SCALE)
            }
            mach_port_deallocate(task, threads[i])   // task_threads returns a send right per thread
        }
        return min(total / Double(ProcessInfo.processInfo.activeProcessorCount), 1)
    }

    private static func physicalFootprint() -> UInt64? {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        return result == KERN_SUCCESS ? info.phys_footprint : nil
    }
}
