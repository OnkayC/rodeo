import Darwin
import Dispatch
import Foundation

struct ProcessResult: Sendable {
    let stdout: Data
    let status: Int32
}

enum DriverProcess {
    // A driver needs access to the login session, not provider keys or runtime options.
    private static let sessionKeys = [
        "PATH", "HOME", "USER", "LOGNAME", "TMPDIR", "LANG", "LC_ALL", "LC_CTYPE", "LC_MESSAGES", "__CF_USER_TEXT_ENCODING", "DISPLAY", "XAUTHORITY", "WAYLAND_DISPLAY", "XDG_RUNTIME_DIR",
        "XDG_SESSION_TYPE", "XDG_CURRENT_DESKTOP", "DBUS_SESSION_BUS_ADDRESS",
    ]

    static func environment(_ source: [String: String] = ProcessInfo.processInfo.environment) -> [String: String] {
        var result: [String: String] = [:]
        for key in sessionKeys { result[key] = source[key] }
        return result
    }

    static func executable(_ program: String, environment: [String: String]) throws -> URL {
        func isExecutable(_ path: String) -> Bool {
            let files = FileManager.default
            var directory: ObjCBool = false
            return files.fileExists(atPath: path, isDirectory: &directory) && !directory.boolValue && files.isExecutableFile(atPath: path)
        }

        guard !program.isEmpty, !program.utf8.contains(0) else { throw launchFailure }
        if program.hasPrefix("/"), isExecutable(program) { return URL(fileURLWithPath: program) }
        guard !program.contains("/") else { throw launchFailure }
        let path = environment["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin"
        // Never resolve a driver relative to the calling client's project.
        for directory in path.split(separator: ":") where directory.hasPrefix("/") {
            let candidate = "\(directory)/\(program)"
            if isExecutable(candidate) { return URL(fileURLWithPath: candidate) }
        }
        throw launchFailure
    }

    static func run(
        _ program: String, _ args: [String], input: Data? = nil, timeoutMs: Int = 15_000, maxBytes: Int = 16_777_216, environment source: [String: String]? = nil, workingDirectory: URL? = nil
    ) async throws -> ProcessResult {
        try Task.checkCancellation()
        guard timeoutMs > 0 else { throw timeout }
        guard (input?.count ?? 0) <= maxBytes else { throw tooLarge }
        let deadline = DispatchTime.now() + .milliseconds(timeoutMs)
        let source = source ?? ProcessInfo.processInfo.environment
        var env = environment(source)
        let url = try executable(program, environment: env)
        switch url.lastPathComponent {
        case "agent-desktop":
            env["AGENT_DESKTOP_SESSION"] = source["AGENT_DESKTOP_SESSION"]
            env["AGENT_DESKTOP_AGENT_ID"] = source["AGENT_DESKTOP_AGENT_ID"]
        case "agent-browser": env["AGENT_BROWSER_NO_VERSION_CHECK"] = "1"
        default: break
        }
        let process = Process()
        process.executableURL = url
        process.arguments = args
        process.environment = env
        process.currentDirectoryURL = workingDirectory ?? URL(fileURLWithPath: "/")
        process.standardError = FileHandle.nullDevice
        return try await Invocation(process).run(input ?? Data(), maxBytes: maxBytes, deadline: deadline)
    }

    private static let launchFailure = DecisionError("driver_unavailable", "Could not start driver.")
    private static let timeout = DecisionError("driver_timeout", "Driver command timed out.")
    private static let tooLarge = DecisionError("driver_size_limit", "Driver data exceeded the size limit.")
    private static let ioFailure = DecisionError("driver_io_error", "Driver communication failed.")

    // All mutable state, including launch and cancellation, is confined to this invocation's queue.
    // Both pipes are nonblocking so neither backpressure nor a stalled child can starve the timer.
    private final class Invocation: @unchecked Sendable {
        private let queue = DispatchQueue(label: "computer-decisions.driver")
        private let process: Process
        private var completion: CheckedContinuation<ProcessResult, any Error>?
        private var failure: (any Error)?
        private var timer: DispatchSourceTimer?
        private var reader: DispatchSourceRead?
        private var writer: DispatchSourceWrite?
        private var stdout = Data()
        private var written = 0

        init(_ process: Process) { self.process = process }

        func run(_ input: Data, maxBytes: Int, deadline: DispatchTime) async throws -> ProcessResult {
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { completion in
                    queue.async {
                        self.completion = completion
                        guard self.failure == nil else { return self.finishIfReady() }
                        guard DispatchTime.now() < deadline else { return self.stop(timeout) }
                        self.start(input, maxBytes: maxBytes, deadline: deadline)
                    }
                }
            } onCancel: {
                self.queue.async { self.stop(CancellationError()) }
            }
        }

        private func start(_ input: Data, maxBytes: Int, deadline: DispatchTime) {
            let output = Pipe()
            process.standardOutput = output
            let readHandle = output.fileHandleForReading
            guard fcntl(readHandle.fileDescriptor, F_SETFL, O_NONBLOCK) != -1 else { return stop(ioFailure) }
            var writeHandle: FileHandle?
            if input.isEmpty {
                process.standardInput = FileHandle.nullDevice
            } else {
                let pipe = Pipe()
                process.standardInput = pipe
                writeHandle = pipe.fileHandleForWriting
                let fd = pipe.fileHandleForWriting.fileDescriptor
                // A driver may close stdin early. Suppress SIGPIPE on this descriptor only.
                guard fcntl(fd, F_SETNOSIGPIPE, 1) != -1, fcntl(fd, F_SETFL, O_NONBLOCK) != -1 else { return stop(ioFailure) }
            }
            process.terminationHandler = { [weak self] _ in
                guard let self else { return }
                self.queue.async { self.finishIfReady() }
            }
            do { try process.run() } catch { return stop(launchFailure) }

            let timer = DispatchSource.makeTimerSource(queue: queue)
            self.timer = timer
            timer.schedule(deadline: deadline)
            timer.setEventHandler { self.stop(timeout) }
            timer.activate()

            let readFD = readHandle.fileDescriptor
            let reader = DispatchSource.makeReadSource(fileDescriptor: readFD, queue: queue)
            self.reader = reader
            reader.setCancelHandler { try? readHandle.close() }
            reader.setEventHandler { self.readOutput(readFD, maxBytes: maxBytes) }
            reader.activate()

            if let writeHandle {
                let writeFD = writeHandle.fileDescriptor
                let writer = DispatchSource.makeWriteSource(fileDescriptor: writeFD, queue: queue)
                self.writer = writer
                writer.setCancelHandler { try? writeHandle.close() }
                writer.setEventHandler { self.writeInput(input, to: writeFD) }
                writer.activate()
            }
        }

        private func readOutput(_ fd: Int32, maxBytes: Int) {
            withUnsafeTemporaryAllocation(of: UInt8.self, capacity: 16_384) { buffer in
                let count = Darwin.read(fd, buffer.baseAddress, buffer.count)
                if count < 0 {
                    if errno != EAGAIN && errno != EINTR { stop(ioFailure) }
                } else if count == 0 {
                    reader?.cancel()
                    reader = nil
                    finishIfReady()
                } else if count > maxBytes - stdout.count {
                    stop(tooLarge)
                } else {
                    stdout.append(buffer.baseAddress!, count: count)
                }
            }
        }

        private func writeInput(_ input: Data, to fd: Int32) {
            let count = input.withUnsafeBytes { bytes in Darwin.write(fd, bytes.baseAddress! + written, min(16_384, bytes.count - written)) }
            if count < 0 {
                if errno != EAGAIN && errno != EINTR { stop(ioFailure) }
                return
            }
            written += count
            if written == input.count {
                writer?.cancel()
                writer = nil
                finishIfReady()
            }
        }

        private func stop(_ error: any Error) {
            guard failure == nil else { return }
            failure = error
            reader?.cancel()
            reader = nil
            writer?.cancel()
            writer = nil
            if process.isRunning {
                let pid = process.processIdentifier
                let group = getpgid(pid)
                // A wrapper may be waiting on a forwarded command. Signal the group only
                // while our child leads it; never target a shared or previously cached group.
                if pid > 1, group > 0, process.isRunning {
                    let isolated = group == pid && group != getpgrp()
                    kill(isolated ? -group : pid, SIGKILL)
                }
            }
            finishIfReady()
        }

        // Exit and EOF may arrive in either order. Never discard the last bytes after exit.
        private func finishIfReady() {
            guard let completion, reader == nil, writer == nil, !process.isRunning else { return }
            self.completion = nil
            timer?.cancel()
            timer = nil
            if let failure { completion.resume(throwing: failure) } else { completion.resume(returning: ProcessResult(stdout: stdout, status: process.terminationStatus)) }
        }
    }
}
