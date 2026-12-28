import Foundation

/// A file on the build volume was once refused to a process whose user owns it. The likely cause, not proven, is macOS
/// privacy protection, which mac-node cannot prevent. A refused open is therefore tried again, a few times only.
enum RefusedFileAccess {
    static let retryDelaysSeconds: [TimeInterval] = [0.1, 0.4, 1, 2]

    struct LastingRefusal: Error, CustomStringConvertible {
        let file: URL
        let errorCode: Int32
        let attemptCount: Int

        var description: String {
            "macOS refused to open \(file.path(percentEncoded: false)) \(attemptCount) times: "
                + "errno \(errorCode), \(String(cString: strerror(errorCode)))"
        }
    }

    /// Runs `open` again while it fails with a permission error. Any other error is thrown at once.
    static func retrying<Value>(
        _ file: URL,
        pause: (TimeInterval) -> Void = Thread.sleep(forTimeInterval:),
        report: (String) -> Void = { reportOnStandardError("mac-run: \($0)") },
        open: () throws -> Value
    ) throws -> Value {
        var delays = retryDelaysSeconds[...]
        var lastRefusalCode: Int32?
        var attemptCount = 1
        while true {
            do {
                let value = try open()
                if let lastRefusalCode {
                    report(
                        "macOS refused to open \(file.path(percentEncoded: false)) (errno \(lastRefusalCode)); "
                            + "attempt \(attemptCount) opened it")
                }
                return value
            } catch {
                guard let errorCode = permissionErrorCode(of: error) else { throw error }
                guard let delay = delays.popFirst() else {
                    throw LastingRefusal(file: file, errorCode: errorCode, attemptCount: attemptCount)
                }
                lastRefusalCode = errorCode
                attemptCount += 1
                pause(delay)
            }
        }
    }

    /// EPERM or EACCES, also when Foundation wraps it in one of its own errors; nil for every other error.
    private static func permissionErrorCode(of error: any Error) -> Int32? {
        let error = error as NSError
        let posixError =
            error.domain == NSPOSIXErrorDomain ? error : error.userInfo[NSUnderlyingErrorKey] as? NSError
        guard let posixError, posixError.domain == NSPOSIXErrorDomain else { return nil }
        let code = Int32(posixError.code)
        return code == EPERM || code == EACCES ? code : nil
    }
}
