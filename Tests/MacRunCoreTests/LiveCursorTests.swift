import Foundation
import Testing
import UICore
import XCDriverCore

@testable import MacRunCore

/// The hidden copy of a live session, which answers one request with a picture and the cursor in it.
private func answerOneCapture(of scenario: UIScenario, cursor: String?) throws {
    let files = scenario.files.liveCopyFiles
    #expect(mkfifo(files.requestFIFO.path, 0o600) == 0)
    let png = try writePNG(width: 800, height: 600, named: "copy.png", in: scenario.environment.root)
    let pictureBase64 = try Data(contentsOf: png).base64EncodedString()
    // Opened for both, so that a reader is there before the request is written and no open waits.
    let requests = open(files.requestFIFO.path, O_RDWR)
    Thread.detachNewThread {
        defer { close(requests) }
        var line = Data()
        var byte: UInt8 = 0
        while read(requests, &byte, 1) == 1 {
            if byte != UInt8(ascii: "\n") {
                line.append(byte)
                continue
            }
            guard let request = try? DriverJSON.decodeLiveRequest(from: line) else {
                line = Data()
                continue
            }
            var response = DriverResponse(
                id: request.id, window: Frame(x: 0, y: 0, width: 400, height: 300), pngBase64: pictureBase64)
            response.cursor = cursor
            let reply = (try? DriverJSON.encode(response)) ?? Data()
            try? (reply + Data("\n".utf8)).write(to: files.replyFile)
            return
        }
    }
}

struct LiveCursorTests {
    @Test(arguments: ["pointingHand", "hidden", nil])
    func aLiveScreenshotNamesTheCursorThatTheCopyNames(cursor: String?) throws {
        let scenario = try UIScenario(target: .live)
        try answerOneCapture(of: scenario, cursor: cursor)

        let image = try screenshot(of: try scenario.ui("screenshot"))

        #expect(image["cursor"] as? String == cursor)
        #expect(image.keys.contains("cursor") == (cursor != nil))
    }
}
