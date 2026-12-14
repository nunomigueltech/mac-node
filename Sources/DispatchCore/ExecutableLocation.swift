import Foundation

public enum ExecutableLocation {
    public struct Failure: Error, CustomStringConvertible {
        public let description: String
    }

    /// Directory of this process's executable with symlinks resolved. It deliberately ignores
    /// argv[0], PATH and the environment, which the SSH client can influence.
    public static func currentExecutableDirectory() throws -> URL {
        var bufferSize: UInt32 = 0
        _NSGetExecutablePath(nil, &bufferSize)
        var buffer = [CChar](repeating: 0, count: Int(bufferSize))
        guard _NSGetExecutablePath(&buffer, &bufferSize) == 0 else {
            throw Failure(description: "cannot determine the path of the running executable")
        }
        guard let resolvedPath = realpath(buffer, nil) else {
            throw Failure(description: "cannot resolve the executable path: \(String(cString: strerror(errno)))")
        }
        defer { free(resolvedPath) }
        return URL(filePath: String(cString: resolvedPath)).deletingLastPathComponent()
    }
}
