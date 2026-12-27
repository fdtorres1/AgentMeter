import Foundation
import XCTest
@testable import AgentMeter

final class IsolatedCLIProcessTests: XCTestCase {
    func testUpdateOnlyRequestDiscardsBothOutputStreams() async throws {
        let output = try await IsolatedCLIProcess.run(
            executable: URL(fileURLWithPath: "/bin/sh"),
            arguments: ["-c", "echo synthetic-stdout; echo synthetic-stderr >&2; exit 3"],
            environment: [:], name: "claude", retainOutput: false, timeout: 5
        )
        XCTAssertEqual(output.exitCode, 3)
        XCTAssertTrue(output.stdout.isEmpty)
        XCTAssertTrue(output.stderr.isEmpty)
    }

    func testDeliversControlMessageAndEOF() async throws {
        let controlMessage = Data(#"{"type":"control_request","request":{"subtype":"usage"}}"#.utf8)
            + Data([0x0a])
        let output = try await IsolatedCLIProcess.run(
            executable: URL(fileURLWithPath: "/bin/cat"),
            arguments: [],
            environment: [:],
            name: "claude",
            standardInput: controlMessage,
            timeout: 5
        )

        // cat returns once it sees EOF on stdin.
        XCTAssertEqual(output.exitCode, 0)
        XCTAssertEqual(output.stdout, controlMessage)
        XCTAssertTrue(output.stderr.isEmpty)
    }

    func testReturnsNormallyWhenChildDoesNotReadMaximumSizedInput() async throws {
        let output = try await IsolatedCLIProcess.run(
            executable: URL(fileURLWithPath: "/usr/bin/true"),
            arguments: [],
            environment: [:],
            name: "claude",
            standardInput: Data(repeating: 0x61, count: 512),
            timeout: 5
        )

        XCTAssertEqual(output.exitCode, 0)
    }

    func testRejectsOversizedControlMessageBeforeLaunching() async throws {
        do {
            _ = try await IsolatedCLIProcess.run(
                executable: URL(fileURLWithPath: "/usr/bin/true"),
                arguments: [],
                environment: [:],
                name: "claude",
                standardInput: Data(repeating: 0x61, count: 513),
                timeout: 5
            )
            XCTFail("Expected oversized stdin to fail before launch")
        } catch {
            XCTAssertEqual(error as? IsolatedCLIProcess.Failure, .executionFailed)
        }
    }

    func testKeepsPrivateWorkingDirectoryAndBrowserGuards() async throws {
        let script = """
        [ "$BROWSER" = /usr/bin/false ] || exit 1
        [ "$(stat -f %Lp .)" = 700 ] || exit 2
        [ -z "${AGY_CLI_DISABLE_AUTO_UPDATE+x}" ] || exit 3
        open_dir=$(dirname "$(command -v open)")
        [ "$(pwd -P)/bin" = "$(cd "$open_dir" && pwd -P)" ] || exit 4
        open && exit 5
        pwd -P
        """
        let output = try await IsolatedCLIProcess.run(
            executable: URL(fileURLWithPath: "/bin/sh"),
            arguments: ["-c", script],
            environment: ["PATH": "/usr/bin:/bin", "BROWSER": "/usr/bin/true"],
            name: "claude",
            timeout: 5
        )
        let directory = String(decoding: output.stdout, as: UTF8.self)
            .trimmingCharacters(in: .newlines)

        XCTAssertEqual(output.exitCode, 0)
        XCTAssertTrue(URL(fileURLWithPath: directory).lastPathComponent.hasPrefix("agentmeter-claude-"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory))
    }
}
