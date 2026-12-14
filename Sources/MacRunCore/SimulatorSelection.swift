import Foundation

public struct Simulator: Equatable, Sendable {
    public let udid: String
    public let name: String
    public let runtimeIdentifier: String

    public init(udid: String, name: String, runtimeIdentifier: String) {
        self.udid = udid
        self.name = name
        self.runtimeIdentifier = runtimeIdentifier
    }
}

public enum SimulatorSelectionError: Error, Equatable, CustomStringConvertible {
    case deviceNotFound(requested: String, available: [String])
    case noIPhoneAvailable

    public var description: String {
        switch self {
        case .deviceNotFound(let requested, let available):
            return "Simulator \"\(requested)\" not found. Available simulators: \(available.joined(separator: ", "))"
        case .noIPhoneAvailable:
            return "No available iPhone simulator found on the newest iOS runtime"
        }
    }
}

public enum SimulatorSelection {
    /// Arguments for `xcrun`.
    public static let listArguments = ["simctl", "list", "devices", "available", "-j"]

    private static let iOSRuntimePrefix = "com.apple.CoreSimulator.SimRuntime.iOS-"

    private struct DeviceList: Decodable {
        let devices: [String: [Device]]
    }

    private struct Device: Decodable {
        let udid: String
        let name: String
        let isAvailable: Bool
    }

    /// `slotIndex` is 0-based; concurrent jobs use different slots to get different iPhones.
    public static func choose(fromListOutput: Data, requested: String?, slotIndex: Int) throws -> Simulator {
        let simulators = try availableSimulators(in: fromListOutput)

        if let requested {
            return try findRequested(requested, in: simulators)
        }
        return try chooseDefaultIPhone(from: simulators, slotIndex: slotIndex)
    }

    private static func availableSimulators(in listOutput: Data) throws -> [Simulator] {
        let deviceList = try JSONDecoder().decode(DeviceList.self, from: listOutput)
        return deviceList.devices.flatMap { runtimeIdentifier, devices in
            devices.filter(\.isAvailable).map {
                Simulator(udid: $0.udid, name: $0.name, runtimeIdentifier: runtimeIdentifier)
            }
        }
    }

    private static func findRequested(_ requested: String, in simulators: [Simulator]) throws -> Simulator {
        if let simulator = simulators.first(where: { $0.udid == requested }) {
            return simulator
        }
        let namesake = simulators
            .filter { $0.name == requested }
            .max { runtimeVersion(of: $0.runtimeIdentifier).lexicographicallyPrecedes(runtimeVersion(of: $1.runtimeIdentifier)) }
        guard let namesake else {
            let names = Set(simulators.map(\.name)).sorted()
            throw SimulatorSelectionError.deviceNotFound(requested: requested, available: names)
        }
        return namesake
    }

    private static func chooseDefaultIPhone(from simulators: [Simulator], slotIndex: Int) throws -> Simulator {
        let genericIOSSimulators = simulators.filter { !runtimeVersion(of: $0.runtimeIdentifier).isEmpty }
        let newestRuntime = genericIOSSimulators
            .map(\.runtimeIdentifier)
            .max { runtimeVersion(of: $0).lexicographicallyPrecedes(runtimeVersion(of: $1)) }

        let iPhones = genericIOSSimulators
            .filter { $0.runtimeIdentifier == newestRuntime && $0.name.hasPrefix("iPhone") }
            .sorted { $0.name < $1.name }
        guard !iPhones.isEmpty else { throw SimulatorSelectionError.noIPhoneAvailable }

        return iPhones[slotIndex % iPhones.count]
    }

    /// Numeric version of a generic iOS runtime identifier such as `...SimRuntime.iOS-27-2`.
    /// Empty for other platforms and for device-specific runtimes (`...iOS-27-2-iPhone19-4`).
    private static func runtimeVersion(of runtimeIdentifier: String) -> [Int] {
        guard runtimeIdentifier.hasPrefix(iOSRuntimePrefix) else { return [] }
        let components = runtimeIdentifier.dropFirst(iOSRuntimePrefix.count)
            .split(separator: "-", omittingEmptySubsequences: false)
        let numbers = components.compactMap { Int($0) }
        return numbers.count == components.count ? numbers : []
    }
}
