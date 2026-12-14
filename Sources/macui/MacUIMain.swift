import Foundation
import UICore

enum MacUIMain {
    static func run(arguments: [String]) async -> Int32 {
        do {
            let command = try MacUICommandLine.parse(arguments)
            print(try await execute(command))
            return 0
        } catch let error as MacUIError {
            FileHandle.standardError.write(Data("macui: \(error)\n".utf8))
            return error.exitCode
        } catch {
            FileHandle.standardError.write(Data("macui: \(error)\n".utf8))
            return MacUIError.internalFailure("").exitCode
        }
    }

    private static func execute(_ command: MacUICommand) async throws -> String {
        switch command {
        case .help(let text): return text
        case .version: return try jsonLine(["version": MacUIVersion.current])
        case .permissions(let prompt): return try jsonLine(Permissions.report(prompt: prompt))
        case .launch(let request): return try jsonLine(try AppLifecycle.launch(request))
        case .targetBound(let target, let action):
            return try jsonLine(try await TargetCommandRunner(target: target).run(action))
        }
    }

    private static func jsonLine<Value: Encodable>(_ value: Value) throws -> String {
        String(decoding: try UICoreJSON.encode(value), as: UTF8.self)
    }
}
