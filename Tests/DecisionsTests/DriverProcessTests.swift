import Darwin
import Foundation
import Testing

@testable import Decisions

struct DriverProcessTests {
    @Test func drainsOutputWhileSendingInputAndPreservesFinalBytes() async throws {
        // More than a pipe can hold in either direction. Sequential write/read would deadlock.
        var input = Data(repeating: 0xA5, count: 512 * 1024)
        input.append(contentsOf: [0, 1, 2, 255])
        let result = try await DriverProcess.run("cat", [], input: input, timeoutMs: 3_000, maxBytes: input.count, environment: ["PATH": "/bin"])
        #expect(result.status == 0)
        #expect(result.stdout == input)
    }

    @Test func nonzeroExitPreservesProtocolOutputButNotDiagnostics() async throws {
        let result = try await DriverProcess.run("/bin/sh", ["-c", "printf 'private diagnostic' >&2; printf 'refused'; exit 17"])
        #expect(result.status == 17)
        #expect(result.stdout == Data("refused".utf8))
    }

    @Test func explicitEnvironmentCannotSmuggleCredentialsIntoChild() async throws {
        let session = ["PATH": "/usr/bin:/bin", "HOME": "/fixture/home", "LANG": "C", "DISPLAY": ":5", "XDG_RUNTIME_DIR": "/fixture/run", "DBUS_SESSION_BUS_ADDRESS": "unix:path=/fixture/bus"]
        var source = session
        for name in ["TYPESAFE_API_KEY", "GEMINI_API_KEY", "SSH_AUTH_SOCK", "NODE_OPTIONS", "OTHER_TOKEN", "AGENT_DESKTOP_SESSION", "AGENT_DESKTOP_AGENT_ID", "JEV_TEST_MODE", "JEV_TEST_INPUT"] {
            source[name] = "private-sentinel"
        }
        #expect(DriverProcess.environment(source) == session)
        let result = try await DriverProcess.run("env", [], environment: source)
        let text = String(decoding: result.stdout, as: UTF8.self)
        #expect(result.status == 0)
        #expect(!text.contains("private-sentinel"))
        for (key, value) in session { #expect(text.split(separator: "\n").contains("\(key)=\(value)")) }
    }

    @Test func missingExecutableUsesOnlySuppliedPathAndRedactsFailure() async throws {
        let error = try await #require(throws: DecisionError.self) { try await DriverProcess.run("cat", ["private-argument"], environment: ["PATH": "/dev/null/private-path"]) }
        #expect(error.code == "driver_unavailable")
        #expect(!String(describing: error).contains("private-"))
    }

    @Test func rejectsExcessOutputWithoutWaitingForExitOrQuotingIt() async throws {
        let error = try await #require(throws: DecisionError.self) { try await DriverProcess.run("/bin/sh", ["-c", "printf private-output; exec /bin/sleep 10"], timeoutMs: 2_000, maxBytes: 4) }
        #expect(error.code == "driver_size_limit")
        #expect(!String(describing: error).contains("private-output"))
    }

    @Test func closedStdinIsAnIOFailureNotASignalToTheCaller() async throws {
        let error = try await #require(throws: DecisionError.self) {
            try await DriverProcess.run("/bin/sh", ["-c", "exec 0<&-; exit 0"], input: Data(repeating: 1, count: 512 * 1024), timeoutMs: 2_000)
        }
        #expect(error.code == "driver_io_error")
    }

    @Test func deadlineInterruptsBlockedInput() async throws {
        let error = try await #require(throws: DecisionError.self) { try await DriverProcess.run("/bin/sleep", ["10"], input: Data(repeating: 1, count: 512 * 1024), timeoutMs: 100) }
        #expect(error.code == "driver_timeout")
    }

    @Test func cancellationReapsTheWrapperAndStopsItsForwardedAction() async throws {
        let fixture = try CLIProcess()
        let directory = fixture.directory
        try fixture.write("effects", "")
        try fixture.write(
            "driver",
            #"""
            printf %s "$$" > pid
            attempts=100
            while [ ! -f release ]; do
                [ "$attempts" -gt 0 ] || exit 1
                attempts=$((attempts - 1))
                /bin/sleep 0.05
            done
            printf 'applied\n' >> effects
            """#)
        let wrapper = #"printf %s "$$" > wrapper; /bin/sh driver; exit $?"#
        let task = Task { try await DriverProcess.run("/bin/sh", ["-c", wrapper], timeoutMs: 5_000, workingDirectory: directory) }
        defer { task.cancel() }
        // Synchronize with the live child, not a presumed launch latency.
        let pidFile = directory.appending(path: "pid")
        let deadline = ContinuousClock.now + .seconds(2)
        var pid: pid_t?
        while pid == nil && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
            if let text = try? String(contentsOf: pidFile, encoding: .utf8) { pid = pid_t(text) }
        }
        let child = try #require(pid)
        let wrapperPID = try #require(pid_t(try String(contentsOf: directory.appending(path: "wrapper"), encoding: .utf8)))
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(kill(wrapperPID, 0) == -1 && errno == ESRCH)
        // Only let a surviving driver perform its action after cancellation has returned.
        try fixture.write("release", "")
        let exitDeadline = ContinuousClock.now + .seconds(2)
        while kill(child, 0) == 0 && ContinuousClock.now < exitDeadline { try await Task.sleep(for: .milliseconds(10)) }
        #expect(kill(child, 0) == -1 && errno == ESRCH)
        #expect(try fixture.lines("effects").isEmpty)
    }
}
