import Foundation
import Testing
import UICore

@testable import XCDriverCore

private func decodeRequest(_ json: String) throws -> DriverRequest {
    try DriverJSON.decodeRequest(from: Data(json.utf8))
}

private func encodedText(_ request: DriverRequest) throws -> String {
    String(decoding: try DriverJSON.encode(request), as: UTF8.self)
}

private func encodedText(_ response: DriverResponse) throws -> String {
    String(decoding: try DriverJSON.encode(response), as: UTF8.self)
}

@Test func carriesMacuisArgumentListInTheRequest() throws {
    let arguments = ["scroll", "--pid", "4242", "--bundle-id", "dev.example.app", "--app-path", "/Stage/App.app", "--direction", "down"]
    let request = DriverRequest(id: "r1", port: 50123, token: "t", command: .macui(arguments: arguments))

    let text = try encodedText(request)

    #expect(
        text
            == #"{"command":{"macui":{"arguments":["scroll","--pid","4242","--bundle-id","dev.example.app","--app-path","/Stage/App.app","--direction","down"]}},"id":"r1","port":50123,"token":"t"}"#
    )
    #expect(try decodeRequest(text) == request)
}

@Test func carriesTheSystemLookInTheRequest() throws {
    let request = DriverRequest(id: "r4", port: 50123, token: "t", command: .appearance(mode: .dark))

    let text = try encodedText(request)

    #expect(text == #"{"command":{"appearance":{"mode":"dark"}},"id":"r4","port":50123,"token":"t"}"#)
    #expect(try decodeRequest(text) == request)
}

private let sampleDrag = DriverDrag(
    pid: 4242, bundleID: "dev.example.app", appPath: "/Stage/App.app",
    from: .elementIdentifier(identifier: "dragSource"), to: .windowPoint(point: Point(x: 120, y: 80)),
    modifiers: [.option], holdSeconds: 1.5)

@Test func carriesADragInTheRequestAsLabelledJSON() throws {
    let request = DriverRequest(id: "r3", port: 50123, token: "t", command: .drag(drag: sampleDrag))

    let text = try encodedText(request)

    #expect(
        text
            == #"{"command":{"drag":{"drag":{"app_path":"/Stage/App.app","bundle_id":"dev.example.app","from":{"element_identifier":{"identifier":"dragSource"}},"hold_seconds":1.5,"modifiers":["option"],"pid":4242,"to":{"window_point":{"point":{"x":120,"y":80}}}}}},"id":"r3","port":50123,"token":"t"}"#
    )
    #expect(try decodeRequest(text) == request)
}

@Test func readsTheHeaderOfARequestWhoseCommandItDoesNotKnow() throws {
    let json = #"{"id": "r4", "port": 4000, "token": "t4", "command": {"teleport": {"where": "home"}}}"#

    #expect(throws: (any Error).self) { try decodeRequest(json) }
    #expect(try DriverJSON.decodeRequestHeader(from: Data(json.utf8)) == DriverRequestHeader(id: "r4", port: 4000, token: "t4"))
}

@Test func decodesHelloWithoutArguments() throws {
    let request = try decodeRequest(#"{"id": "r2", "port": 1, "token": "t", "command": {"hello": {}}}"#)
    #expect(request.command == .hello)
}

@Test func rejectsAnUnknownCommand() {
    #expect(throws: DecodingError.self) {
        try decodeRequest(#"{"id": "r4", "port": 1, "token": "t", "command": {"explode": {}}}"#)
    }
}

@Test func encodesAResponseWithSnakeCaseKeysAndNoAbsentFields() throws {
    let response = DriverResponse(id: "r1", window: Frame(x: 1, y: 2, width: 3, height: 4), pngBase64: "AAAA")
    let text = try encodedText(response)
    #expect(text == #"{"exit_code":0,"id":"r1","png_base64":"AAAA","window":{"height":4,"width":3,"x":1,"y":2}}"#)
}

@Test func givesAMacUIErrorItsExitCodeAndMessage() {
    let cases: [(MacUIError, Int32)] = [
        (.usage("bad"), 64), (.invalidInput("bad"), 65), (.refused("no"), 77), (.internalFailure("broke"), 70),
    ]
    for (error, exitCode) in cases {
        let response = DriverResponse(id: "r1", error: error)
        #expect(response.exitCode == exitCode)
        #expect(response.message == error.description)
    }
}

@Test func reportsAnyOtherErrorAsAFailureOfTheDriver() {
    struct Broken: Error {}
    let response = DriverResponse(id: "r1", error: Broken())
    #expect(response.exitCode == 70)
    #expect(response.message == "Broken()")
}

@Test func readsAReplyOfAHarnessThatNamesNoCursorAndOneThatDoes() throws {
    let without = try DriverJSON.decodeResponse(from: Data(#"{"exit_code":0,"id":"r1","png_base64":"AA=="}"#.utf8))
    let with = try DriverJSON.decodeResponse(from: Data(#"{"cursor":"iBeam","exit_code":0,"id":"r2"}"#.utf8))

    #expect(without.cursor == nil)
    #expect(with.cursor == "iBeam")
}
