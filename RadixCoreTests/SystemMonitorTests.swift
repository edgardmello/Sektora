import Darwin
import Foundation
import Testing

@testable import RadixCore

struct SystemMonitorMathTests {
    @Test
    func testCPUUsageFromTickDeltas() {
        let previous = CPUTicks(user: 100, system: 50, idle: 800, nice: 50)
        let current = CPUTicks(user: 200, system: 100, idle: 1600, nice: 100)
        // busy delta 200, total delta 1000 -> 20%
        #expect(SystemMonitorMath.cpuUsage(previous: previous, current: current) == 0.2)
    }

    @Test
    func testCPUUsageRequiresPreviousSampleAndProgress() {
        let ticks = CPUTicks(user: 10, system: 10, idle: 10, nice: 0)
        #expect(SystemMonitorMath.cpuUsage(previous: nil, current: ticks) == nil)
        #expect(SystemMonitorMath.cpuUsage(previous: ticks, current: ticks) == nil)
        let reset = CPUTicks(user: 1, system: 1, idle: 1, nice: 0)
        #expect(SystemMonitorMath.cpuUsage(previous: ticks, current: reset) == nil)
    }

    @Test
    func testCPUUsageClampsToUnitInterval() {
        let previous = CPUTicks(user: 0, system: 0, idle: 100, nice: 0)
        let current = CPUTicks(user: 100, system: 100, idle: 100, nice: 0)
        #expect(SystemMonitorMath.cpuUsage(previous: previous, current: current) == 1.0)
    }

    @Test
    func testMemoryUsedMatchesActivityMonitorStyle() {
        let counters = MemoryCounters(
            totalBytes: 16_000_000_000,
            freeBytes: 2_000_000_000,
            internalBytes: 6_000_000_000,
            purgeableBytes: 1_000_000_000,
            wiredBytes: 2_000_000_000,
            compressedBytes: 1_500_000_000,
            externalBytes: 3_000_000_000
        )
        // app (6G - 1G) + wired 2G + compressed 1.5G = 8.5G
        #expect(SystemMonitorMath.memoryUsed(counters) == 8_500_000_000)
        #expect(SystemMonitorMath.memoryCached(counters) == 4_000_000_000)
    }

    @Test
    func testMemoryUsedClampsWhenPurgeableExceedsInternal() {
        let counters = MemoryCounters(
            totalBytes: 1000,
            freeBytes: 100,
            internalBytes: 50,
            purgeableBytes: 200,
            wiredBytes: 100,
            compressedBytes: 100,
            externalBytes: 0
        )
        #expect(SystemMonitorMath.memoryUsed(counters) == 200)
    }

    @Test
    func testCounterDeltaHandles32BitWraparound() {
        let previous = UInt64(UInt32.max) - 100
        let current: UInt64 = 50
        let delta = SystemMonitorMath.counterDelta(previous: previous, current: current, is32Bit: true)
        #expect(delta == 151)
        #expect(SystemMonitorMath.counterDelta(previous: previous, current: current, is32Bit: false) == nil)
        #expect(SystemMonitorMath.counterDelta(previous: 10, current: 60, is32Bit: true) == 50)
    }

    @Test
    func testRateRequiresPositiveElapsed() {
        #expect(SystemMonitorMath.rate(delta: 1000, elapsed: 2) == 500)
        #expect(SystemMonitorMath.rate(delta: 1000, elapsed: 0) == nil)
        #expect(SystemMonitorMath.rate(delta: nil, elapsed: 2) == nil)
    }

    @Test
    func testProcessCPUPercent() {
        // 0.5s of CPU over a 2s interval -> 25%
        let percent = SystemMonitorMath.processCPUPercent(
            previousTimeNanos: 1_000_000_000,
            currentTimeNanos: 1_500_000_000,
            elapsed: 2
        )
        #expect(percent == 25)
        #expect(
            SystemMonitorMath.processCPUPercent(previousTimeNanos: nil, currentTimeNanos: 10, elapsed: 1) == nil
        )
        #expect(
            SystemMonitorMath.processCPUPercent(previousTimeNanos: 20, currentTimeNanos: 10, elapsed: 1) == nil
        )
    }

    @Test
    func testMakeSnapshotDerivesRatesAndTopProcesses() {
        let previous = SystemMonitorRawSample(
            cpuTicks: CPUTicks(user: 0, system: 0, idle: 1000, nice: 0),
            memory: MemoryCounters(
                totalBytes: 1000, freeBytes: 100, internalBytes: 400,
                purgeableBytes: 50, wiredBytes: 100, compressedBytes: 50, externalBytes: 200
            ),
            network: NetworkCounters(receivedBytes: 1000, sentBytes: 2000),
            diskIO: DiskIOCounters(readBytes: 5000, writtenBytes: 6000),
            processes: [
                ProcessUsageSample(pid: 1, name: "big", residentBytes: 900, cpuTimeNanos: 0),
                ProcessUsageSample(pid: 2, name: "small", residentBytes: 100, cpuTimeNanos: 0)
            ],
            sampledAt: Date(timeIntervalSinceReferenceDate: 0)
        )
        let current = SystemMonitorRawSample(
            cpuTicks: CPUTicks(user: 100, system: 100, idle: 1800, nice: 0),
            memory: previous.memory,
            network: NetworkCounters(receivedBytes: 3000, sentBytes: 2500),
            diskIO: DiskIOCounters(readBytes: 9000, writtenBytes: 6200),
            processes: [
                ProcessUsageSample(pid: 1, name: "big", residentBytes: 900, cpuTimeNanos: 1_000_000_000),
                ProcessUsageSample(pid: 2, name: "small", residentBytes: 100, cpuTimeNanos: 0)
            ],
            diskCapacity: DiskCapacity(totalBytes: 1000, availableBytes: 250),
            sampledAt: Date(timeIntervalSinceReferenceDate: 2)
        )
        let snapshot = SystemMonitorMath.makeSnapshot(raw: current, previous: previous)
        #expect(snapshot.cpuUsage == 0.2)
        #expect(snapshot.networkReceivedRate == 1000)
        #expect(snapshot.networkSentRate == 250)
        #expect(snapshot.diskReadRate == 2000)
        #expect(snapshot.diskWriteRate == 100)
        #expect(snapshot.memoryUsed == 500)
        #expect(snapshot.diskUsedFraction == 0.75)
        #expect(snapshot.topProcesses.map(\.pid) == [1, 2])
        #expect(snapshot.topProcesses[0].cpuPercent == 50)
        #expect(snapshot.topProcesses[1].cpuPercent == 0)
    }

    @Test
    func testMakeSnapshotWithoutPreviousHasNoRates() {
        let raw = SystemMonitorRawSample(
            cpuTicks: CPUTicks(user: 1, system: 1, idle: 1, nice: 0),
            network: NetworkCounters(receivedBytes: 10, sentBytes: 10),
            sampledAt: Date()
        )
        let snapshot = SystemMonitorMath.makeSnapshot(raw: raw, previous: nil)
        #expect(snapshot.cpuUsage == nil)
        #expect(snapshot.networkReceivedRate == nil)
        #expect(snapshot.diskReadRate == nil)
        #expect(snapshot.topProcesses.allSatisfy { $0.cpuPercent == nil })
    }

    @Test
    func testMakeSnapshotLimitsTopProcesses() {
        let processes = (0..<25).map { index in
            ProcessUsageSample(
                pid: Int32(index),
                name: "p\(index)",
                residentBytes: UInt64(index),
                cpuTimeNanos: 0
            )
        }
        let raw = SystemMonitorRawSample(processes: processes, sampledAt: Date())
        let snapshot = SystemMonitorMath.makeSnapshot(raw: raw, previous: nil, topProcessLimit: 10)
        #expect(snapshot.topProcesses.count == 10)
        #expect(snapshot.topProcesses.first?.pid == 24)
    }

    @Test
    func testMonitorHistoryTrimsToCapacity() {
        var history = MonitorHistory(capacity: 3)
        for index in 0..<6 {
            var snapshot = SystemMonitorSnapshot()
            snapshot.cpuUsage = Double(index) / 10
            history.append(snapshot)
        }
        #expect(history.cpu == [0.3, 0.4, 0.5])
        #expect(history.memoryFraction.count == 3)
        #expect(history.networkReceived.count == 3)
        #expect(history.networkSent.count == 3)
    }
}

struct SystemProcessListLiveTests {
    @Test
    func testAllProcessesIncludesCurrentProcess() {
        let processes = SystemProcessList.allProcesses()
        #expect(!processes.isEmpty)
        let current = processes.first { $0.pid == getpid() }
        #expect(current != nil)
        #expect(!(current?.name.isEmpty ?? true))
    }

    @Test
    func testResourceUsageReportsResidentMemory() {
        let usage = SystemProcessList.resourceUsage(pid: getpid())
        #expect(usage != nil)
        #expect((usage?.residentBytes ?? 0) > 0)
    }

    @Test
    func testListeningTCPPortsDetectsOwnListener() throws {
        // Bind an ephemeral TCP listener in this process, then verify the
        // libproc-based discovery reports exactly that port. This validates
        // the socket_fdinfo layout and the network-byte-order port decoding.
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        try #require(fd >= 0)
        defer { close(fd) }

        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = 0
        address.sin_addr = in_addr(s_addr: UInt32(bigEndian: 0x7F00_0001))
        let bindResult = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { rebound in
                bind(fd, rebound, socklen_t(MemoryLayout<sockaddr_in>.stride))
            }
        }
        try #require(bindResult == 0)
        try #require(listen(fd, 1) == 0)

        var bound = sockaddr_in()
        var length = socklen_t(MemoryLayout<sockaddr_in>.stride)
        let nameResult = withUnsafeMutablePointer(to: &bound) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { rebound in
                getsockname(fd, rebound, &length)
            }
        }
        try #require(nameResult == 0)
        let expectedPort = Int(UInt16(bigEndian: bound.sin_port))
        #expect(expectedPort > 0)

        let ports = SystemProcessList.listeningTCPPorts(pid: getpid())
        #expect(ports.contains(expectedPort))
    }
}

struct SystemMonitorSamplerLiveTests {
    @Test
    func testRawSamplePopulatesCoreCounters() {
        let raw = SystemMonitorSampler.sampleRaw()
        #expect(raw.cpuTicks != nil)
        #expect((raw.memory?.totalBytes ?? 0) > 0)
        #expect((raw.diskCapacity?.totalBytes ?? 0) > 0)
        #expect(raw.loadAverage != nil)
        #expect(!raw.processes.isEmpty)
    }

    @Test
    func testTwoSamplesProducePlausibleSnapshot() async throws {
        let first = SystemMonitorSampler.sampleRaw()
        try await Task.sleep(for: .milliseconds(300))
        let second = SystemMonitorSampler.sampleRaw()
        let snapshot = SystemMonitorMath.makeSnapshot(raw: second, previous: first)
        if let cpu = snapshot.cpuUsage {
            #expect(cpu >= 0 && cpu <= 1)
        }
        #expect(snapshot.memoryTotal > 0)
        #expect(snapshot.memoryUsed > 0)
        #expect(snapshot.memoryUsed <= snapshot.memoryTotal)
        #expect(snapshot.cpuCoreCount > 0)
        #expect(!snapshot.topProcesses.isEmpty)
        if let received = snapshot.networkReceivedRate {
            #expect(received >= 0)
        }
    }
}
struct MonitorRecommendationTests {
    @Test func availableMemoryDoesNotCountCacheTwice() {
        #expect(SystemMonitorSnapshot().memoryAvailable == nil)
        #expect(SystemMonitorSnapshot(memoryTotal: 16, memoryUsed: 12, memoryCached: 2).memoryAvailable == 4)
        #expect(SystemMonitorSnapshot(memoryTotal: 16, memoryUsed: 17).memoryAvailable == 0)
    }

    @Test func linkIsIndependentOfAggregateTraffic() {
        let link = WiFiLink.connected(channel: 36, signal: -80, rate: 540)
        let snapshot = SystemMonitorMath.makeSnapshot(raw: .init(wifi: link), previous: nil)
        #expect(snapshot.wifi == link)
        #expect(snapshot.wifi.weakSignal)
        #expect(snapshot.networkReceivedRate == nil)
        #expect(!WiFiLink.connected(channel: 36, signal: nil, rate: nil).weakSignal)
        #expect(!WiFiLink.connected(channel: 36, signal: -55, rate: 540).weakSignal)
        #expect(!WiFiLink.disconnected.weakSignal)
    }

    @Test @MainActor func releaseReportsAllocatorResultWithoutChangingSample() async {
        let model = SystemMonitorModel(initial: .init(memoryTotal: 16, memoryUsed: 12), release: { 3 })
        #expect(model.releasedBytes == nil)
        await model.releaseUnusedMemory()
        #expect(model.releasedBytes == 3)
        #expect(model.snapshot?.memoryAvailable == 4)
        #expect(!model.releasing)
    }

    @Test @MainActor func cacheSuggestionNeedsEvidenceAndExcludesPersonalFiles() throws {
        let home = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: home) }
        let url = home.appending(path: "cache")
        try Data([1]).write(to: url)
        var cache = CleanItem(url: url, name: "cache", allocatedSize: 8192, modifiedAt: nil, category: .browserCaches)
        let personal = CleanItem(url: home.appending(path: "film"), name: "film", allocatedSize: 99999,
                                 modifiedAt: nil, category: .oldDownloads)
        let model = CleanModel(codeSignCloneRoot: nil, volumeReadings: { [] }, swapUsedBytes: { nil })
        func apply(_ blocked: Set<CleanCategoryID> = []) {
            model.apply(.init(categories: [.init(id: .browserCaches, items: [cache]),
                                           .init(id: .oldDownloads, items: [personal])],
                              runningBuildTools: [], reclaim: CleanReclaimIndex([
                                url: ItemReclaim(exclusiveBytes: 4096), personal.url: ItemReclaim(exclusiveBytes: 99999)
                              ]), unreadable: blocked))
        }
        apply()
        #expect(model.suggestion == nil)
        cache.preview = CleanupPreview.capture(url)
        apply()
        #expect(model.suggestion?.category == .browserCaches)
        #expect(model.suggestion?.bytes == 4096)
        #expect(model.selectedIDs.isEmpty)
        apply([.browserCaches])
        #expect(model.suggestion == nil)
        cache.verificationFailed = true
        apply()
        #expect(model.suggestion == nil)
    }
}
