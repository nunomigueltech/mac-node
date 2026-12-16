import Foundation
import Testing

@testable import MacRunCore

private let sampleSimulatorList = Data(
    """
    {
      "devices": {
        "com.apple.CoreSimulator.SimRuntime.iOS-27-2": [
          {"udid": "U-17", "name": "iPhone 17", "isAvailable": true, "state": "Shutdown"},
          {"udid": "U-17E", "name": "iPhone 17e", "isAvailable": true, "state": "Shutdown"},
          {"udid": "U-18P", "name": "iPhone 18 Pro", "isAvailable": true, "state": "Shutdown"},
          {"udid": "U-AIR", "name": "iPhone Air", "isAvailable": true, "state": "Shutdown"},
          {"udid": "U-IPAD", "name": "iPad Pro 13-inch", "isAvailable": true, "state": "Shutdown"},
          {"udid": "U-OLD27", "name": "iPhone 16", "isAvailable": false, "state": "Shutdown"}
        ],
        "com.apple.CoreSimulator.SimRuntime.iOS-27-2-iPhone19-4": [
          {"udid": "U-DUO", "name": "iPhone Duo", "isAvailable": true, "state": "Shutdown"}
        ],
        "com.apple.CoreSimulator.SimRuntime.iOS-26-0": [
          {"udid": "U-17-OLD", "name": "iPhone 17", "isAvailable": true, "state": "Shutdown"},
          {"udid": "U-16-OLD", "name": "iPhone 16", "isAvailable": true, "state": "Shutdown"}
        ],
        "com.apple.CoreSimulator.SimRuntime.watchOS-27-2": [
          {"udid": "U-WATCH", "name": "Apple Watch Ultra", "isAvailable": true, "state": "Shutdown"}
        ]
      }
    }
    """.utf8)

@Suite struct SimulatorSelectionTests {
    private func choose(requested: String? = nil, slotIndex: Int = 0, from list: Data = sampleSimulatorList) throws -> Simulator {
        try SimulatorSelection.choose(fromListOutput: list, requested: requested, slotIndex: slotIndex)
    }

    @Test func defaultSlotZeroPicksFirstIPhoneByNameOnNewestGenericRuntime() throws {
        let simulator = try choose(slotIndex: 0)

        #expect(simulator == Simulator(
            udid: "U-17", name: "iPhone 17", runtimeIdentifier: "com.apple.CoreSimulator.SimRuntime.iOS-27-2"))
    }

    @Test func differentSlotsPickDifferentIPhones() throws {
        #expect(try choose(slotIndex: 0).name == "iPhone 17")
        #expect(try choose(slotIndex: 1).name == "iPhone 17e")
        #expect(try choose(slotIndex: 2).name == "iPhone 18 Pro")
    }

    @Test func slotIndexWrapsAroundAvailableIPhones() throws {
        #expect(try choose(slotIndex: 4).name == "iPhone 17")
    }

    @Test func neverPicksDeviceSpecificRuntimeOrUnavailableDevice() throws {
        let names = try (0..<8).map { try choose(slotIndex: $0).name }

        #expect(!names.contains("iPhone Duo"))
        #expect(!names.contains("iPhone 16"))
    }

    @Test func comparesRuntimeVersionsNumerically() throws {
        let list = Data(
            """
            {"devices": {
              "com.apple.CoreSimulator.SimRuntime.iOS-9-3": [{"udid": "N", "name": "iPhone Old", "isAvailable": true}],
              "com.apple.CoreSimulator.SimRuntime.iOS-18-1": [{"udid": "M", "name": "iPhone New", "isAvailable": true}]
            }}
            """.utf8)

        #expect(try choose(from: list).udid == "M")
    }

    @Test func requestedUDIDMatchesExactly() throws {
        #expect(try choose(requested: "U-AIR").name == "iPhone Air")
    }

    @Test func requestedNameOnSeveralRuntimesPicksNewestRuntime() throws {
        #expect(try choose(requested: "iPhone 17").udid == "U-17")
    }

    @Test func requestedNameCanSelectIPad() throws {
        #expect(try choose(requested: "iPad Pro 13-inch").udid == "U-IPAD")
    }

    @Test func unknownRequestedDeviceListsAvailableNames() {
        #expect(throws: SimulatorSelectionError.deviceNotFound(
            requested: "iPhone 99",
            available: ["Apple Watch Ultra", "iPad Pro 13-inch", "iPhone 16", "iPhone 17", "iPhone 17e",
                        "iPhone 18 Pro", "iPhone Air", "iPhone Duo"])
        ) {
            try choose(requested: "iPhone 99")
        }
    }

    @Test func reportsNoIPhoneWhenNewestRuntimeHasOnlyIPads() {
        let list = Data(
            """
            {"devices": {"com.apple.CoreSimulator.SimRuntime.iOS-27-2": [
              {"udid": "P", "name": "iPad Air", "isAvailable": true}
            ]}}
            """.utf8)

        #expect(throws: SimulatorSelectionError.noIPhoneAvailable) {
            try choose(from: list)
        }
    }

    @Test func listArgumentsRequestAvailableDevicesAsJSON() {
        #expect(SimulatorSelection.listArguments == ["simctl", "list", "devices", "available", "-j"])
    }
}
