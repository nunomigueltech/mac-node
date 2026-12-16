import Testing

@testable import MacRunCore

@Suite struct MemoryPressureTests {
    @Test func mapsKernelLevelsToPressure() {
        #expect(MemoryPressure(pressureLevel: 1) == .normal)
        #expect(MemoryPressure(pressureLevel: 2) == .warning)
        #expect(MemoryPressure(pressureLevel: 4) == .critical)
    }

    @Test func rejectsUnknownKernelLevels() {
        for level: Int32 in [-1, 0, 3, 5, 8] {
            #expect(MemoryPressure(pressureLevel: level) == nil)
        }
    }
}
