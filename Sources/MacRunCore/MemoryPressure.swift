import Foundation

/// The kernel's memory pressure level, shown to users as green (normal), yellow (warning) and red (critical).
enum MemoryPressure: String, Encodable, Equatable {
    case normal
    case warning
    case critical

    private static let sysctlName = "kern.memorystatus_vm_pressure_level"

    init?(pressureLevel: Int32) {
        switch pressureLevel {
        case 1: self = .normal
        case 2: self = .warning
        case 4: self = .critical
        default: return nil
        }
    }

    /// `nil` when the sysctl cannot be read or reports a level this code does not know.
    static func readFromKernel() -> MemoryPressure? {
        var pressureLevel: Int32 = 0
        var size = MemoryLayout<Int32>.size
        guard sysctlbyname(sysctlName, &pressureLevel, &size, nil, 0) == 0 else { return nil }
        return MemoryPressure(pressureLevel: pressureLevel)
    }
}
