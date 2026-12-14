import Foundation

/// Failures of `macui`, one exit code each.
public enum MacUIError: Error, Equatable, CustomStringConvertible {
    case usage(String)
    case invalidInput(String)
    case permissionMissing(String)
    case internalFailure(String)
    case refused(String)

    public var exitCode: Int32 {
        switch self {
        case .usage: 64
        case .invalidInput: 65
        case .permissionMissing: 69
        case .internalFailure: 70
        case .refused: 77
        }
    }

    public var description: String {
        switch self {
        case .usage(let message), .invalidInput(let message), .permissionMissing(let message),
            .internalFailure(let message), .refused(let message):
            message
        }
    }
}
