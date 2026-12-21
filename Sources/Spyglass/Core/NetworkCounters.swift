import Foundation

/// Turns the kernel's per-interface byte counters into "bytes since last time".
///
/// The counters are 32-bit, so they roll over every 4 GB, and interfaces come and go (VPN, Wi-Fi, docks).
/// Comparing one grand total made both look like a negative amount of traffic, so each interface is compared on its own.
struct NetworkCounters {
    typealias Sample = [String: (i: UInt32, o: UInt32)]
    private var last: (sample: Sample, time: Date)?

    /// Bytes per second since the previous call; zero on the first one.
    mutating func rates(_ now: Sample, at time: Date) -> (Double, Double) {
        defer { last = (now, time) }
        guard let last else { return (0, 0) }
        var i: UInt64 = 0, o: UInt64 = 0
        for (name, n) in now {
            guard let l = last.sample[name] else { continue }   // just appeared: nothing to compare with yet
            i += Self.delta(from: l.i, to: n.i); o += Self.delta(from: l.o, to: n.o)
        }
        let dt = max(time.timeIntervalSince(last.time), 0.1)
        return (Double(i) / dt, Double(o) / dt)
    }

    static func delta(from old: UInt32, to new: UInt32) -> UInt64 {
        if new >= old { return UInt64(new - old) }
        // Went down: a rollover goes from near the top to near the bottom. Anything else is an interface that was reset.
        let rolledOver = old > UInt32.max / 4 * 3 && new < UInt32.max / 4
        return rolledOver ? UInt64(new &- old) : 0
    }
}
