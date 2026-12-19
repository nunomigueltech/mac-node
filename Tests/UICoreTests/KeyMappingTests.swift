import Testing

@testable import UICore

@Test func mapsReturnToMacAndHIDCodes() throws {
    let key = try #require(Key(name: "return"))
    #expect(key.macKeyCode == 36)
    #expect(key.hidUsage == 40)
}

@Test func mapsLettersAndDigits() throws {
    let a = try #require(Key(name: "a"))
    #expect((a.macKeyCode, a.hidUsage) == (0, 4))
    let z = try #require(Key(name: "z"))
    #expect((z.macKeyCode, z.hidUsage) == (6, 29))
    let zero = try #require(Key(name: "0"))
    #expect((zero.macKeyCode, zero.hidUsage) == (29, 39))
    let one = try #require(Key(name: "1"))
    #expect((one.macKeyCode, one.hidUsage) == (18, 30))
}

@Test func mapsModifiers() {
    #expect(Modifier.cmd.hidUsage == 227)
    #expect(Modifier.shift.hidUsage == 225)
    #expect(Modifier.cmd.eventFlagMask == 0x100000)
}

@Test func rejectsUnknownKeys() {
    #expect(Key(name: "F5") == nil)
    #expect(Key(name: "") == nil)
}

@Test func offersEveryNameOfTheKeyEnum() {
    #expect(Key.allNames.count == 16 + 26 + 10)
}

@Test func mapsEqualAndMinusToMacAndHIDCodes() throws {
    let equal = try #require(Key(name: "equal"))
    #expect((equal.macKeyCode, equal.hidUsage) == (24, 46))
    let minus = try #require(Key(name: "minus"))
    #expect((minus.macKeyCode, minus.hidUsage) == (27, 45))
}

@Test func acceptsTheCharactersOfEqualAndMinusAsTheSameKeys() {
    #expect(Key(name: "=") == Key(name: "equal"))
    #expect(Key(name: "-") == Key(name: "minus"))
    #expect(Key(name: "=")?.name == "equal")
}
