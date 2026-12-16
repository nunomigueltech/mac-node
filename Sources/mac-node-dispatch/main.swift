import DispatchCore
import Foundation
import MacRunCore

func writeToStandardError(_ message: String) {
    FileHandle.standardError.write(Data((message + "\n").utf8))
}

func logRequest(originalCommand: String?, decision: DispatchDecision) {
    let line = DispatchLog.formatLine(time: Date(), originalCommand: originalCommand, decision: decision)
    do {
        try DispatchLog.append(line: line, to: DispatchLog.defaultLogFile())
    } catch {
        writeToStandardError("mac-node-dispatch: warning: cannot write log: \(error)")
    }
}

/// Replaces this process; returns only when execv fails.
func execute(path: String, arguments: [String]) {
    var argv: [UnsafeMutablePointer<CChar>?] = arguments.map { strdup($0) }
    argv.append(nil)
    execv(path, argv)
    writeToStandardError("mac-node-dispatch: cannot run \(path): \(String(cString: strerror(errno)))")
}

let refusalExitCode: Int32 = 126

let executableDirectory: URL
do {
    executableDirectory = try ExecutableLocation.currentExecutableDirectory()
} catch {
    writeToStandardError("mac-node-dispatch: \(error)")
    exit(refusalExitCode)
}

let originalCommand = ProcessInfo.processInfo.environment["SSH_ORIGINAL_COMMAND"]
let decision = DispatchPolicy(executableDirectory: executableDirectory).decide(originalCommand: originalCommand)
logRequest(originalCommand: originalCommand, decision: decision)

switch decision {
case .execute(let path, let arguments):
    execute(path: path, arguments: arguments)
case .refuse(let reason):
    writeToStandardError("mac-node-dispatch: refused: \(reason)")
}
exit(refusalExitCode)
