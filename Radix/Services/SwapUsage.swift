import Darwin

/// Swap currently in use, from `vm.swapusage`.
nonisolated enum SwapUsage {
    /// Bytes of swap in use, or nil when the system does not report it.
    static func usedBytes() -> Int64? {
        var usage = xsw_usage()
        var size = MemoryLayout<xsw_usage>.size
        guard sysctlbyname("vm.swapusage", &usage, &size, nil, 0) == 0 else { return nil }
        return Int64(usage.xsu_used)
    }
}
