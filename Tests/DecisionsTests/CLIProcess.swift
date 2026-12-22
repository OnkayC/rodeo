import Darwin
import Dispatch
import Foundation
import Testing

@testable import Decisions

/// One private home, working directory and executable search path per test.
final class CLIProcess {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)

    init() throws { try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700]) }

    deinit { try? FileManager.default.removeItem(at: directory) }

    func write(_ name: String, _ contents: String, executable: Bool = false) throws {
        let url = directory.appendingPathComponent(name)
        try contents.write(to: url, atomically: true, encoding: .utf8)
        if executable { try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path) }
    }

    func lines(_ name: String) throws -> [String] { try String(contentsOf: directory.appendingPathComponent(name), encoding: .utf8).split(separator: "\n").map(String.init) }

    private static var executable: URL {
        // SwiftPM can launch either the macOS test bundle or a standalone test runner.
        let bundle = Bundle(for: CLIProcess.self).bundleURL
        let runner = URL(fileURLWithPath: CommandLine.arguments[0])
        let products = (bundle.pathExtension == "xctest" ? bundle : runner).deletingLastPathComponent()
        return products.appendingPathComponent("computer-decisions")
    }

    struct Output {
        let stdout: String
        let stderr: String
    }

    /// Keep stdin open across MCP exchanges. Anything not consumed by the client
    /// is returned as stdout so extra replies (including after EOF) fail the test.
    func run(_ arguments: [String], status: Int32 = 0, environment: [String: String] = [:], exchange: (FileHandle, FileHandle) throws -> Void = { _, _ in }) throws -> Output {
        let process = Process()
        process.executableURL = Self.executable
        process.arguments = arguments
        process.currentDirectoryURL = directory
        // A nonempty but invalid credential stops resolution before Keychain or HTTP.
        var isolated = ["HOME": directory.path, "PATH": directory.path, "XDG_CONFIG_HOME": directory.path, "TYPESAFE_API_KEY": "invalid private-marker", "GEMINI_API_KEY": "invalid private-marker"]
        isolated.merge(environment) { _, override in override }
        process.environment = isolated
        let input = Pipe()
        let output = Pipe()
        let writer = input.fileHandleForWriting
        let reader = output.fileHandleForReading
        try #require(fcntl(writer.fileDescriptor, F_SETNOSIGPIPE, 1) != -1)
        process.standardInput = input
        process.standardOutput = output
        // A file avoids a second blocking pipe if the child reports a large diagnostic.
        let log = directory.appendingPathComponent("stderr")
        try Data().write(to: log)
        let diagnostics = try FileHandle(forWritingTo: log)
        defer { try? diagnostics.close() }
        process.standardError = diagnostics
        try process.run()
        let timeout = DispatchSource.makeTimerSource()
        timeout.schedule(deadline: .now() + .seconds(10))
        timeout.setEventHandler { if process.isRunning { kill(process.processIdentifier, SIGKILL) } }
        timeout.activate()
        defer {
            timeout.cancel()
            if process.isRunning {
                kill(process.processIdentifier, SIGKILL)
                process.waitUntilExit()
            }
        }
        try exchange(writer, reader)
        try writer.close()
        let stdout = try String(decoding: reader.readToEnd() ?? Data(), as: UTF8.self)
        process.waitUntilExit()
        let stderr = try String(contentsOf: log, encoding: .utf8)
        #expect(!stdout.contains("private-marker"))
        #expect(!stderr.contains("private-marker"))
        try #require(process.terminationReason == .exit)
        #expect(process.terminationStatus == status, "\(arguments): \(stderr)\(stdout)")
        return Output(stdout: stdout, stderr: stderr)
    }
}
