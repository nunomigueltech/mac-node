import AVFoundation
import Foundation

/// Small JPEG stand-ins for failure attachments, so a client can look at a failure without
/// downloading screen recordings.
public enum FailurePreviews {
    public static let maximumCount = 4
    public static let longEdgePixels = 1024
    public static let directoryName = "attachments/previews"

    private static let imageExtensions: Set<String> = ["png", "jpg", "jpeg", "heic"]
    private static let videoExtensions: Set<String> = ["mp4", "mov"]
    /// A video's last frame starts before its duration, by less than a frame at any sane frame rate.
    private static let lastFrameSearchWindow = CMTime(seconds: 1, preferredTimescale: 600)

    /// Returns the preview paths relative to `resultsDirectory`. An attachment that cannot be
    /// previewed is reported to `onSkippedAttachment` and skipped.
    public static func make(
        forAttachments attachmentPaths: [String],
        in resultsDirectory: URL,
        onSkippedAttachment: (String) -> Void
    ) -> [String] {
        let previewsDirectory = resultsDirectory.appending(path: directoryName, directoryHint: .isDirectory)
        var previewPaths: [String] = []

        for attachmentPath in attachmentPaths where previewPaths.count < maximumCount {
            let attachment = resultsDirectory.appending(path: attachmentPath)
            guard let kind = previewKind(of: attachment) else {
                onSkippedAttachment("Cannot preview \(attachmentPath): not an image or video extension")
                continue
            }
            let previewPath = "\(directoryName)/\(previewPaths.count + 1).jpg"
            do {
                try FileManager.default.createDirectory(at: previewsDirectory, withIntermediateDirectories: true)
                let preview = try encodePreview(of: attachment, kind: kind)
                try preview.data.write(to: resultsDirectory.appending(path: previewPath))
                previewPaths.append(previewPath)
            } catch {
                onSkippedAttachment("Cannot preview \(attachmentPath): \(describeForUser(error))")
            }
        }
        return previewPaths
    }

    private enum AttachmentKind {
        case image, video
    }

    private static func previewKind(of attachment: URL) -> AttachmentKind? {
        let fileExtension = attachment.pathExtension.lowercased()
        if imageExtensions.contains(fileExtension) { return .image }
        if videoExtensions.contains(fileExtension) { return .video }
        return nil
    }

    private static func encodePreview(of attachment: URL, kind: AttachmentKind) throws -> EncodedJPEG {
        let sizing = JPEGSizing.fitLongEdge(maximumPixels: longEdgePixels)
        switch kind {
        case .image:
            return try JPEGEncoding.encode(imageAt: attachment, sizing: sizing)
        case .video:
            return try JPEGEncoding.encode(try readLastFrame(of: attachment), sizing: sizing)
        }
    }

    /// Blocks until the async AVFoundation API answers; the job runner is synchronous.
    private static func readLastFrame(of video: URL) throws -> CGImage {
        let outcome = BlockingOutcome<CGImage>()
        Task {
            do {
                outcome.complete(.success(try await lastFrame(of: video)))
            } catch {
                outcome.complete(.failure(error))
            }
        }
        return try outcome.wait()
    }

    private static func lastFrame(of video: URL) async throws -> CGImage {
        let asset = AVURLAsset(url: video)
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.requestedTimeToleranceBefore = lastFrameSearchWindow
        generator.requestedTimeToleranceAfter = .positiveInfinity
        let duration = try await asset.load(.duration)
        return try await generator.image(at: duration).image
    }
}

private final class BlockingOutcome<Value: Sendable>: @unchecked Sendable {
    private let finished = DispatchSemaphore(value: 0)
    private var result: Result<Value, Error>?

    func complete(_ outcome: Result<Value, Error>) {
        result = outcome
        finished.signal()
    }

    func wait() throws -> Value {
        finished.wait()
        return try result!.get()
    }
}
