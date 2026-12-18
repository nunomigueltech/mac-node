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

@Test func carriesADragWithItsEndpointsModifiersAndHoldInTheRequest() throws {
    let drag = DriverDrag(
        pid: 4242, bundleIdentifier: "dev.example.app", appPath: "/Stage/App.app",
        from: .elementIdentifier("dragSource"), to: .windowPoint(Point(x: 120, y: 80)), modifiers: [.option, .shift],
        holdSeconds: 1.5)
    let request = DriverRequest(id: "r3", port: 50123, token: "t", command: .drag(drag))

    let decoded = try decodeRequest(try encodedText(request))

    #expect(decoded == request)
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
