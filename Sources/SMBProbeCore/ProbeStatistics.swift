/// The arithmetic of the measurements.
public enum ProbeStatistics {
    /// The value below which `percent` of the values lie, between two of them in
    /// proportion. `nil` without values.
    public static func percentile(_ percent: Double, of values: [Double]) -> Double? {
        guard !values.isEmpty else { return nil }
        let sorted = values.sorted()
        let position = Double(sorted.count - 1) * min(max(percent, 0), 100) / 100
        let below = Int(position)
        let above = min(below + 1, sorted.count - 1)
        return sorted[below] + (sorted[above] - sorted[below]) * (position - Double(below))
    }

    public static func median(_ values: [Double]) -> Double? { percentile(50, of: values) }
}

/// A random number generator that gives the same numbers for the same seed
/// (SplitMix64), so that two runs read the same places.
public struct ProbeRandom: RandomNumberGenerator, Sendable {
    private var state: UInt64

    public init(seed: UInt64) { state = seed }

    public mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var value = state
        value = (value ^ (value >> 30)) &* 0xBF58_476D_1CE4_E5B9
        value = (value ^ (value >> 27)) &* 0x94D0_49BB_1331_11EB
        return value ^ (value >> 31)
    }

    /// Where to read `length` bytes of a file of `size`: a multiple of
    /// `alignment` from which all of them are inside the file, or 0 when there is
    /// no room to choose.
    public mutating func offset(in size: Int64, length: Int, alignment: Int64 = 4_096) -> Int64 {
        let places = (size - Int64(length)) / alignment + 1
        guard places > 1 else { return 0 }
        // Not `Int64.random(in:using:)`, whose mapping may change with Swift.
        return Int64(next() % UInt64(places)) * alignment
    }
}
