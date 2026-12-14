import AVFoundation
import CoreGraphics
import CoreVideo
import Foundation
import ImageIO
import Testing

@testable import MacRunCore

/// Writes an mp4 whose frames are red, green and blue, one second apart.
private func writeColoredVideo(to url: URL, width: Int = 128, height: Int = 96) async throws {
    let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
    let input = AVAssetWriterInput(
        mediaType: .video,
        outputSettings: [AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: width, AVVideoHeightKey: height])
    let adaptor = AVAssetWriterInputPixelBufferAdaptor(
        assetWriterInput: input,
        sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: width,
            kCVPixelBufferHeightKey as String: height,
        ])
    writer.add(input)
    #expect(writer.startWriting())
    writer.startSession(atSourceTime: .zero)

    let bgraFrames: [[UInt8]] = [[0, 0, 255, 255], [0, 255, 0, 255], [255, 0, 0, 255]]
    for (index, pixel) in bgraFrames.enumerated() {
        var buffer: CVPixelBuffer?
        CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_32BGRA, nil, &buffer)
        let pixelBuffer = try #require(buffer)
        CVPixelBufferLockBaseAddress(pixelBuffer, [])
        let base = try #require(CVPixelBufferGetBaseAddress(pixelBuffer)).assumingMemoryBound(to: UInt8.self)
        let bytesPerRow = CVPixelBufferGetBytesPerRow(pixelBuffer)
        for row in 0..<height {
            for column in 0..<width {
                for channel in 0..<4 { base[row * bytesPerRow + column * 4 + channel] = pixel[channel] }
            }
        }
        CVPixelBufferUnlockBaseAddress(pixelBuffer, [])

        while !input.isReadyForMoreMediaData { try await Task.sleep(for: .milliseconds(10)) }
        #expect(adaptor.append(pixelBuffer, withPresentationTime: CMTime(seconds: Double(index), preferredTimescale: 600)))
    }
    input.markAsFinished()
    writer.endSession(atSourceTime: CMTime(seconds: 3, preferredTimescale: 600))
    await writer.finishWriting()
    #expect(writer.status == .completed)
}

private func readCenterPixel(ofJPEGAt url: URL) throws -> (red: Int, green: Int, blue: Int) {
    let source = try #require(CGImageSourceCreateWithURL(url as CFURL, nil))
    let image = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
    var pixel = [UInt8](repeating: 0, count: 4)
    let context = try #require(
        CGContext(
            data: &pixel, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
    context.draw(image, in: CGRect(x: -image.width / 2, y: -image.height / 2, width: image.width, height: image.height))
    return (Int(pixel[0]), Int(pixel[1]), Int(pixel[2]))
}

private func makePreviews(of attachments: [String], in directory: URL) -> (paths: [String], skipped: [String]) {
    var skipped: [String] = []
    let paths = FailurePreviews.make(forAttachments: attachments, in: directory) { skipped.append($0) }
    return (paths, skipped)
}

@Test
func previewsAnImageAttachmentWithinLongEdgeLimit() throws {
    let directory = try makeTemporaryDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    try FileManager.default.createDirectory(at: directory.appending(path: "attachments"), withIntermediateDirectories: true)
    _ = try writePNG(width: 3000, height: 1000, named: "attachments/wide.png", in: directory)

    let result = makePreviews(of: ["attachments/wide.png"], in: directory)

    #expect(result.paths == ["attachments/previews/1.jpg"])
    #expect(result.skipped.isEmpty)
    let preview = try Data(contentsOf: directory.appending(path: "attachments/previews/1.jpg"))
    #expect(try readPixelSize(ofJPEG: preview).width == 1024)
}

@Test
func previewsTheLastFrameOfAnMp4() async throws {
    let directory = try makeTemporaryDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    try FileManager.default.createDirectory(at: directory.appending(path: "attachments"), withIntermediateDirectories: true)
    try await writeColoredVideo(to: directory.appending(path: "attachments/run.mp4"))

    let result = makePreviews(of: ["attachments/run.mp4"], in: directory)

    #expect(result.paths == ["attachments/previews/1.jpg"])
    #expect(result.skipped.isEmpty)
    let pixel = try readCenterPixel(ofJPEGAt: directory.appending(path: "attachments/previews/1.jpg"))
    #expect(pixel.blue > 150 && pixel.red < 100)
}

@Test
func createsAtMostFourPreviews() throws {
    let directory = try makeTemporaryDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let names = (1...6).map { "attachments/shot\($0).png" }
    try FileManager.default.createDirectory(at: directory.appending(path: "attachments"), withIntermediateDirectories: true)
    for name in names { _ = try writePNG(width: 50, height: 50, named: name, in: directory) }

    let result = makePreviews(of: names, in: directory)

    #expect(result.paths == (1...4).map { "attachments/previews/\($0).jpg" })
}

@Test
func skipsUnknownExtensionsAndUnreadableFilesWithoutLeavingGaps() throws {
    let directory = try makeTemporaryDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    try FileManager.default.createDirectory(at: directory.appending(path: "attachments"), withIntermediateDirectories: true)
    try Data("text".utf8).write(to: directory.appending(path: "attachments/notes.txt"))
    try Data("broken".utf8).write(to: directory.appending(path: "attachments/broken.png"))
    _ = try writePNG(width: 50, height: 50, named: "attachments/good.png", in: directory)

    let result = makePreviews(
        of: ["attachments/notes.txt", "attachments/broken.png", "attachments/missing.mov", "attachments/good.png"],
        in: directory)

    #expect(result.paths == ["attachments/previews/1.jpg"])
    #expect(result.skipped.count == 3)
}

@Test
func createsNoPreviewsDirectoryWithoutAttachments() throws {
    let directory = try makeTemporaryDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }

    let result = makePreviews(of: [], in: directory)

    #expect(result.paths.isEmpty)
    #expect(!FileManager.default.fileExists(atPath: directory.appending(path: "attachments/previews").path))
}

@Test
func encodesFailurePreviewsKeyOnlyWhenPresent() throws {
    let withPreviews = ResultSummary(failurePreviews: ["attachments/previews/1.jpg"])
    let without = ResultSummary()

    let withObject = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(withPreviews)) as? [String: Any])
    let withoutObject = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(without)) as? [String: Any])

    #expect(withObject["failure_previews"] as? [String] == ["attachments/previews/1.jpg"])
    #expect(withoutObject["failure_previews"] == nil)
}
