import CoreWLAN
import Darwin
import Foundation
import IOKit
import IOKit.ps

// Link readings only. Never request location, scan nearby networks or retain identifiers.
nonisolated enum WiFiLink: Equatable, Sendable {
    case unavailable, off, disconnected
    case connected(channel: Int, signal: Int?, rate: Int?)

    static func read() -> Self {
        guard let device = CWWiFiClient.shared().interface() else { return .unavailable }
        guard device.powerOn() else { return .off }
        guard device.serviceActive(), let channel = device.wlanChannel(), channel.channelNumber > 0
        else { return .disconnected }
        let signal = device.rssiValue()
        let rate = device.transmitRate()
        return .connected(channel: channel.channelNumber, signal: (-127 ... -1).contains(signal) ? signal : nil,
                          rate: (1 ... 100_000).contains(rate) ? Int(rate.rounded()) : nil)
    }

    var weakSignal: Bool {
        if case .connected(_, let signal?, _) = self { return signal < -75 }
        return false
    }
}

// MARK: - Raw counters

nonisolated struct CPUTicks: Equatable, Sendable {
    let user: UInt64
    let system: UInt64
    let idle: UInt64
    let nice: UInt64

    nonisolated init(user: UInt64, system: UInt64, idle: UInt64, nice: UInt64) {
        self.user = user
        self.system = system
        self.idle = idle
        self.nice = nice
    }

    nonisolated var busy: UInt64 { user &+ system &+ nice }
    nonisolated var total: UInt64 { busy &+ idle }
}

nonisolated struct MemoryCounters: Equatable, Sendable {
    let totalBytes: Int64
    let freeBytes: Int64
    let internalBytes: Int64
    let purgeableBytes: Int64
    let wiredBytes: Int64
    let compressedBytes: Int64
    let externalBytes: Int64

    nonisolated init(
        totalBytes: Int64,
        freeBytes: Int64,
        internalBytes: Int64,
        purgeableBytes: Int64,
        wiredBytes: Int64,
        compressedBytes: Int64,
        externalBytes: Int64
    ) {
        self.totalBytes = totalBytes
        self.freeBytes = freeBytes
        self.internalBytes = internalBytes
        self.purgeableBytes = purgeableBytes
        self.wiredBytes = wiredBytes
        self.compressedBytes = compressedBytes
        self.externalBytes = externalBytes
    }
}

nonisolated struct NetworkCounters: Equatable, Sendable {
    let receivedBytes: UInt64
    let sentBytes: UInt64

    nonisolated init(receivedBytes: UInt64, sentBytes: UInt64) {
        self.receivedBytes = receivedBytes
        self.sentBytes = sentBytes
    }
}

nonisolated struct DiskIOCounters: Equatable, Sendable {
    let readBytes: UInt64
    let writtenBytes: UInt64

    nonisolated init(readBytes: UInt64, writtenBytes: UInt64) {
        self.readBytes = readBytes
        self.writtenBytes = writtenBytes
    }
}

nonisolated struct ProcessUsageSample: Equatable, Sendable {
    let pid: Int32
    let name: String
    let residentBytes: UInt64
    let cpuTimeNanos: UInt64

    nonisolated init(pid: Int32, name: String, residentBytes: UInt64, cpuTimeNanos: UInt64) {
        self.pid = pid
        self.name = name
        self.residentBytes = residentBytes
        self.cpuTimeNanos = cpuTimeNanos
    }
}

nonisolated struct BatterySample: Equatable, Sendable {
    let hasBattery: Bool
    let percent: Double
    let isCharging: Bool
    let isOnACPower: Bool
    let timeToEmptyMinutes: Int?

    nonisolated init(hasBattery: Bool, percent: Double, isCharging: Bool, isOnACPower: Bool, timeToEmptyMinutes: Int?) {
        self.hasBattery = hasBattery
        self.percent = percent
        self.isCharging = isCharging
        self.isOnACPower = isOnACPower
        self.timeToEmptyMinutes = timeToEmptyMinutes
    }
}

nonisolated struct DiskCapacity: Equatable, Sendable {
    let totalBytes: Int64
    let availableBytes: Int64

    nonisolated init(totalBytes: Int64, availableBytes: Int64) {
        self.totalBytes = totalBytes
        self.availableBytes = availableBytes
    }
}

nonisolated struct SystemMonitorRawSample: Sendable {
    var cpuTicks: CPUTicks?
    var memory: MemoryCounters?
    var network: NetworkCounters?
    var diskIO: DiskIOCounters?
    var processes: [ProcessUsageSample]
    var battery: BatterySample?
    var gpuUsage: Double?
    var diskCapacity: DiskCapacity?
    var loadAverage: Double?
    var wifi: WiFiLink = .unavailable
    var sampledAt: Date

    nonisolated init(
        cpuTicks: CPUTicks? = nil,
        memory: MemoryCounters? = nil,
        network: NetworkCounters? = nil,
        diskIO: DiskIOCounters? = nil,
        processes: [ProcessUsageSample] = [],
        battery: BatterySample? = nil,
        gpuUsage: Double? = nil,
        diskCapacity: DiskCapacity? = nil,
        loadAverage: Double? = nil,
        wifi: WiFiLink = .unavailable,
        sampledAt: Date = Date()
    ) {
        self.cpuTicks = cpuTicks
        self.memory = memory
        self.network = network
        self.diskIO = diskIO
        self.processes = processes
        self.battery = battery
        self.gpuUsage = gpuUsage
        self.diskCapacity = diskCapacity
        self.loadAverage = loadAverage
        self.wifi = wifi
        self.sampledAt = sampledAt
    }
}

// MARK: - Presented snapshot

nonisolated struct ProcessUsage: Equatable, Identifiable, Sendable {
    let pid: Int32
    let name: String
    let residentBytes: Int64
    /// CPU percent in Activity Monitor style; can exceed 100 on multi-core use.
    let cpuPercent: Double?

    nonisolated init(pid: Int32, name: String, residentBytes: Int64, cpuPercent: Double?) {
        self.pid = pid
        self.name = name
        self.residentBytes = residentBytes
        self.cpuPercent = cpuPercent
    }

    nonisolated var id: Int32 { pid }
}

nonisolated struct SystemMonitorSnapshot: Sendable {
    var cpuUsage: Double?
    var loadAverage: Double?
    var cpuCoreCount: Int
    var memoryTotal: Int64
    var memoryUsed: Int64
    var memoryCached: Int64
    var gpuUsage: Double?
    var diskTotal: Int64
    var diskAvailable: Int64
    var diskReadRate: Double?
    var diskWriteRate: Double?
    var networkReceivedRate: Double?
    var networkSentRate: Double?
    var battery: BatterySample?
    var topProcesses: [ProcessUsage]
    var wifi: WiFiLink = .unavailable
    var sampledAt: Date

    nonisolated init(
        cpuUsage: Double? = nil,
        loadAverage: Double? = nil,
        cpuCoreCount: Int = 0,
        memoryTotal: Int64 = 0,
        memoryUsed: Int64 = 0,
        memoryCached: Int64 = 0,
        gpuUsage: Double? = nil,
        diskTotal: Int64 = 0,
        diskAvailable: Int64 = 0,
        diskReadRate: Double? = nil,
        diskWriteRate: Double? = nil,
        networkReceivedRate: Double? = nil,
        networkSentRate: Double? = nil,
        battery: BatterySample? = nil,
        topProcesses: [ProcessUsage] = [],
        wifi: WiFiLink = .unavailable,
        sampledAt: Date = Date()
    ) {
        self.cpuUsage = cpuUsage
        self.loadAverage = loadAverage
        self.cpuCoreCount = cpuCoreCount
        self.memoryTotal = memoryTotal
        self.memoryUsed = memoryUsed
        self.memoryCached = memoryCached
        self.gpuUsage = gpuUsage
        self.diskTotal = diskTotal
        self.diskAvailable = diskAvailable
        self.diskReadRate = diskReadRate
        self.diskWriteRate = diskWriteRate
        self.networkReceivedRate = networkReceivedRate
        self.networkSentRate = networkSentRate
        self.battery = battery
        self.topProcesses = topProcesses
        self.wifi = wifi
        self.sampledAt = sampledAt
    }

    // Used already excludes reclaimable caches. Do not add them again.
    var memoryAvailable: Int64? {
        guard memoryTotal > 0 else { return nil }
        return memoryTotal - min(memoryTotal, max(0, memoryUsed))
    }

    nonisolated var memoryUsedFraction: Double {
        guard memoryTotal > 0 else { return 0 }
        return min(max(Double(memoryUsed) / Double(memoryTotal), 0), 1)
    }

    nonisolated var diskUsedFraction: Double {
        guard diskTotal > 0 else { return 0 }
        return min(max(Double(diskTotal - diskAvailable) / Double(diskTotal), 0), 1)
    }
}

/// Rolling series used by the monitor sparklines.
nonisolated struct MonitorHistory: Sendable {
    let capacity: Int
    private(set) var cpu: [Double] = []
    private(set) var memoryFraction: [Double] = []
    private(set) var networkReceived: [Double] = []
    private(set) var networkSent: [Double] = []

    nonisolated init(capacity: Int) {
        self.capacity = max(1, capacity)
    }

    nonisolated mutating func append(_ snapshot: SystemMonitorSnapshot) {
        cpu = Self.push(snapshot.cpuUsage ?? 0, into: cpu, capacity: capacity)
        memoryFraction = Self.push(snapshot.memoryUsedFraction, into: memoryFraction, capacity: capacity)
        networkReceived = Self.push(snapshot.networkReceivedRate ?? 0, into: networkReceived, capacity: capacity)
        networkSent = Self.push(snapshot.networkSentRate ?? 0, into: networkSent, capacity: capacity)
    }

    private nonisolated static func push(_ value: Double, into series: [Double], capacity: Int) -> [Double] {
        var series = series
        series.append(value)
        if series.count > capacity {
            series.removeFirst(series.count - capacity)
        }
        return series
    }
}

// MARK: - Pure derivations

nonisolated enum SystemMonitorMath {
    nonisolated static func cpuUsage(previous: CPUTicks?, current: CPUTicks?) -> Double? {
        guard let previous, let current else { return nil }
        let busyDelta = Int64(bitPattern: current.busy &- previous.busy)
        let totalDelta = Int64(bitPattern: current.total &- previous.total)
        guard totalDelta > 0, busyDelta >= 0 else { return nil }
        return min(max(Double(busyDelta) / Double(totalDelta), 0), 1)
    }

    /// Activity Monitor style "Memory Used": app memory + wired + compressed.
    nonisolated static func memoryUsed(_ counters: MemoryCounters) -> Int64 {
        let appMemory = max(counters.internalBytes - counters.purgeableBytes, 0)
        return min(appMemory + counters.wiredBytes + counters.compressedBytes, counters.totalBytes)
    }

    nonisolated static func memoryCached(_ counters: MemoryCounters) -> Int64 {
        max(counters.externalBytes + counters.purgeableBytes, 0)
    }

    /// Counter delta tolerating 32-bit wraparound (interface byte counters).
    nonisolated static func counterDelta(previous: UInt64, current: UInt64, is32Bit: Bool) -> UInt64? {
        if current >= previous {
            return current - previous
        }
        guard is32Bit else { return nil }
        return (UInt64(UInt32.max) + 1 - previous) + current
    }

    nonisolated static func rate(delta: UInt64?, elapsed: TimeInterval) -> Double? {
        guard let delta, elapsed > 0 else { return nil }
        return Double(delta) / elapsed
    }

    nonisolated static func processCPUPercent(
        previousTimeNanos: UInt64?,
        currentTimeNanos: UInt64,
        elapsed: TimeInterval
    ) -> Double? {
        guard let previousTimeNanos, elapsed > 0, currentTimeNanos >= previousTimeNanos else { return nil }
        let delta = Double(currentTimeNanos - previousTimeNanos)
        return delta / (elapsed * 1_000_000_000) * 100
    }

    nonisolated static func makeSnapshot(
        raw: SystemMonitorRawSample,
        previous: SystemMonitorRawSample?,
        topProcessLimit: Int = 10
    ) -> SystemMonitorSnapshot {
        let elapsed = previous.map { raw.sampledAt.timeIntervalSince($0.sampledAt) } ?? 0

        var networkReceivedRate: Double?
        var networkSentRate: Double?
        if let network = raw.network, let previousNetwork = previous?.network {
            networkReceivedRate = rate(
                delta: counterDelta(
                    previous: previousNetwork.receivedBytes,
                    current: network.receivedBytes,
                    is32Bit: true
                ),
                elapsed: elapsed
            )
            networkSentRate = rate(
                delta: counterDelta(
                    previous: previousNetwork.sentBytes,
                    current: network.sentBytes,
                    is32Bit: true
                ),
                elapsed: elapsed
            )
        }

        var diskReadRate: Double?
        var diskWriteRate: Double?
        if let diskIO = raw.diskIO, let previousIO = previous?.diskIO {
            diskReadRate = rate(
                delta: counterDelta(previous: previousIO.readBytes, current: diskIO.readBytes, is32Bit: false),
                elapsed: elapsed
            )
            diskWriteRate = rate(
                delta: counterDelta(previous: previousIO.writtenBytes, current: diskIO.writtenBytes, is32Bit: false),
                elapsed: elapsed
            )
        }

        var previousTimes: [Int32: UInt64] = [:]
        if let previous {
            for process in previous.processes {
                previousTimes[process.pid] = process.cpuTimeNanos
            }
        }
        let topProcesses = raw.processes
            .sorted { $0.residentBytes > $1.residentBytes }
            .prefix(topProcessLimit)
            .map { process in
                ProcessUsage(
                    pid: process.pid,
                    name: process.name,
                    residentBytes: Int64(process.residentBytes),
                    cpuPercent: processCPUPercent(
                        previousTimeNanos: previousTimes[process.pid],
                        currentTimeNanos: process.cpuTimeNanos,
                        elapsed: elapsed
                    )
                )
            }

        return SystemMonitorSnapshot(
            cpuUsage: cpuUsage(previous: previous?.cpuTicks, current: raw.cpuTicks),
            loadAverage: raw.loadAverage,
            cpuCoreCount: ProcessInfo.processInfo.activeProcessorCount,
            memoryTotal: raw.memory?.totalBytes ?? 0,
            memoryUsed: raw.memory.map(memoryUsed) ?? 0,
            memoryCached: raw.memory.map(memoryCached) ?? 0,
            gpuUsage: raw.gpuUsage,
            diskTotal: raw.diskCapacity?.totalBytes ?? 0,
            diskAvailable: raw.diskCapacity?.availableBytes ?? 0,
            diskReadRate: diskReadRate,
            diskWriteRate: diskWriteRate,
            networkReceivedRate: networkReceivedRate,
            networkSentRate: networkSentRate,
            battery: raw.battery,
            topProcesses: Array(topProcesses),
            wifi: raw.wifi,
            sampledAt: raw.sampledAt
        )
    }
}

// MARK: - Darwin sampling

nonisolated enum SystemMonitorSampler {
    nonisolated static func sampleRaw() -> SystemMonitorRawSample {
        SystemMonitorRawSample(
            cpuTicks: sampleCPUTicks(),
            memory: sampleMemory(),
            network: sampleNetwork(),
            diskIO: sampleDiskIO(),
            processes: sampleProcesses(),
            battery: sampleBattery(),
            gpuUsage: sampleGPUUsage(),
            diskCapacity: sampleDiskCapacity(),
            loadAverage: sampleLoadAverage(),
            wifi: WiFiLink.read(),
            sampledAt: Date()
        )
    }

    nonisolated static func sampleCPUTicks() -> CPUTicks? {
        var info = host_cpu_load_info()
        var count = mach_msg_type_number_t(
            MemoryLayout<host_cpu_load_info_data_t>.stride / MemoryLayout<integer_t>.stride
        )
        let result = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { rebound in
                host_statistics(mach_host_self(), HOST_CPU_LOAD_INFO, rebound, &count)
            }
        }
        guard result == KERN_SUCCESS else { return nil }
        return CPUTicks(
            user: UInt64(info.cpu_ticks.0),
            system: UInt64(info.cpu_ticks.1),
            idle: UInt64(info.cpu_ticks.2),
            nice: UInt64(info.cpu_ticks.3)
        )
    }

    nonisolated static func sampleMemory() -> MemoryCounters? {
        var stats = vm_statistics64()
        var count = mach_msg_type_number_t(
            MemoryLayout<vm_statistics64_data_t>.stride / MemoryLayout<integer_t>.stride
        )
        let result = withUnsafeMutablePointer(to: &stats) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { rebound in
                host_statistics64(mach_host_self(), HOST_VM_INFO64, rebound, &count)
            }
        }
        guard result == KERN_SUCCESS else { return nil }
        var kernelPageSize: vm_size_t = 0
        guard host_page_size(mach_host_self(), &kernelPageSize) == KERN_SUCCESS else { return nil }
        let pageSize = Int64(kernelPageSize)
        return MemoryCounters(
            totalBytes: Int64(ProcessInfo.processInfo.physicalMemory),
            freeBytes: Int64(stats.free_count) * pageSize,
            internalBytes: Int64(stats.internal_page_count) * pageSize,
            purgeableBytes: Int64(stats.purgeable_count) * pageSize,
            wiredBytes: Int64(stats.wire_count) * pageSize,
            compressedBytes: Int64(stats.compressor_page_count) * pageSize,
            externalBytes: Int64(stats.external_page_count) * pageSize
        )
    }

    nonisolated static func sampleNetwork() -> NetworkCounters? {
        var interfacePointer: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&interfacePointer) == 0, let first = interfacePointer else { return nil }
        defer { freeifaddrs(interfacePointer) }

        var received: UInt64 = 0
        var sent: UInt64 = 0
        var cursor: UnsafeMutablePointer<ifaddrs>? = first
        while let address = cursor {
            let interface = address.pointee
            if let socketAddress = interface.ifa_addr,
               socketAddress.pointee.sa_family == UInt8(AF_LINK),
               let data = interface.ifa_data {
                let name = String(cString: interface.ifa_name)
                if !name.hasPrefix("lo") {
                    let counters = data.assumingMemoryBound(to: if_data.self).pointee
                    received &+= UInt64(counters.ifi_ibytes)
                    sent &+= UInt64(counters.ifi_obytes)
                }
            }
            cursor = interface.ifa_next
        }
        return NetworkCounters(receivedBytes: received, sentBytes: sent)
    }

    nonisolated static func sampleDiskIO() -> DiskIOCounters? {
        guard let matching = IOServiceMatching("IOBlockStorageDriver") else { return nil }
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, matching, &iterator) == KERN_SUCCESS else {
            return nil
        }
        defer { IOObjectRelease(iterator) }

        var read: UInt64 = 0
        var written: UInt64 = 0
        var found = false
        var service = IOIteratorNext(iterator)
        while service != 0 {
            if let statistics = IORegistryEntryCreateCFProperty(
                service, "Statistics" as CFString, kCFAllocatorDefault, 0
            )?.takeRetainedValue() as? [String: Any] {
                found = true
                read &+= (statistics["Bytes (Read)"] as? NSNumber)?.uint64Value ?? 0
                written &+= (statistics["Bytes (Write)"] as? NSNumber)?.uint64Value ?? 0
            }
            IOObjectRelease(service)
            service = IOIteratorNext(iterator)
        }
        return found ? DiskIOCounters(readBytes: read, writtenBytes: written) : nil
    }

    nonisolated static func sampleProcesses() -> [ProcessUsageSample] {
        SystemProcessList.allProcesses().compactMap { process in
            guard let usage = SystemProcessList.resourceUsage(pid: process.pid) else { return nil }
            let name = process.name.isEmpty
                ? (process.executablePath as NSString).lastPathComponent
                : process.name
            guard !name.isEmpty else { return nil }
            return ProcessUsageSample(
                pid: process.pid,
                name: name,
                residentBytes: usage.residentBytes,
                cpuTimeNanos: usage.cpuTimeNanos
            )
        }
    }

    nonisolated static func sampleBattery() -> BatterySample? {
        guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue() else { return nil }
        guard let sources = IOPSCopyPowerSourcesList(info)?.takeRetainedValue() as? [CFTypeRef],
              !sources.isEmpty else {
            return BatterySample(hasBattery: false, percent: 0, isCharging: false, isOnACPower: true, timeToEmptyMinutes: nil)
        }
        for source in sources {
            guard let description = IOPSGetPowerSourceDescription(info, source)?.takeUnretainedValue()
                as? [String: Any] else { continue }
            let type = description[kIOPSTypeKey] as? String
            guard type == kIOPSInternalBatteryType else { continue }
            let current = (description[kIOPSCurrentCapacityKey] as? NSNumber)?.doubleValue ?? 0
            let maximum = (description[kIOPSMaxCapacityKey] as? NSNumber)?.doubleValue ?? 100
            let percent = maximum > 0 ? min(current / maximum * 100, 100) : 0
            let isCharging = (description[kIOPSIsChargingKey] as? NSNumber)?.boolValue ?? false
            let state = description[kIOPSPowerSourceStateKey] as? String
            let timeToEmpty = (description[kIOPSTimeToEmptyKey] as? NSNumber)?.intValue
            return BatterySample(
                hasBattery: true,
                percent: percent,
                isCharging: isCharging,
                isOnACPower: state == kIOPSACPowerValue,
                timeToEmptyMinutes: timeToEmpty.flatMap { $0 >= 0 ? $0 : nil }
            )
        }
        return BatterySample(hasBattery: false, percent: 0, isCharging: false, isOnACPower: true, timeToEmptyMinutes: nil)
    }

    nonisolated static func sampleGPUUsage() -> Double? {
        guard let matching = IOServiceMatching("IOAccelerator") else { return nil }
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, matching, &iterator) == KERN_SUCCESS else {
            return nil
        }
        defer { IOObjectRelease(iterator) }

        var utilization: Double?
        var service = IOIteratorNext(iterator)
        while service != 0 {
            if let statistics = IORegistryEntryCreateCFProperty(
                service, "PerformanceStatistics" as CFString, kCFAllocatorDefault, 0
            )?.takeRetainedValue() as? [String: Any] {
                for key in ["Device Utilization %", "GPU Activity(%)", "GPU Core Utilization"] {
                    if let value = (statistics[key] as? NSNumber)?.doubleValue {
                        utilization = max(utilization ?? 0, min(value / 100, 1))
                        break
                    }
                }
            }
            IOObjectRelease(service)
            service = IOIteratorNext(iterator)
        }
        return utilization
    }

    nonisolated static func sampleDiskCapacity() -> DiskCapacity? {
        let url = URL(filePath: "/")
        guard let values = try? url.resourceValues(forKeys: [
            .volumeTotalCapacityKey,
            .volumeAvailableCapacityForImportantUsageKey
        ]), let total = values.volumeTotalCapacity else { return nil }
        let available = values.volumeAvailableCapacityForImportantUsage ?? Int64(values.volumeAvailableCapacity ?? 0)
        return DiskCapacity(totalBytes: Int64(total), availableBytes: available)
    }

    nonisolated static func sampleLoadAverage() -> Double? {
        var average = [Double](repeating: 0, count: 1)
        guard getloadavg(&average, 1) == 1 else { return nil }
        return average[0]
    }
}