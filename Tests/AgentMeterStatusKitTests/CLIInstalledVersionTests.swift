import XCTest
@testable import AgentMeterStatusKit

final class CLIInstalledVersionTests: XCTestCase {
    func testUsesAgentMeterBundleInsideAnOuterApp() throws {
        let directory = try temporaryDirectory()
        let outer = directory.appendingPathComponent("Outer.app")
        try writeBundle(outer, identifier: "example.outer", version: "99.0")
        let app = outer.appendingPathComponent("Contents/Resources/Renamed AgentMeter.app")
        let executable = try writeBundle(app, version: "1.23.4")

        XCTAssertEqual(CLIInstalledVersion.version(for: executable), "1.23.4")
    }

    func testResolvesRelativeSymlinkChain() throws {
        let directory = try temporaryDirectory()
        let app = directory.appendingPathComponent("AgentMeter.app")
        try writeBundle(app, version: "1.23.4")
        let bin = directory.appendingPathComponent("bin", isDirectory: true)
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(
            atPath: bin.appendingPathComponent("agentmeter").path, withDestinationPath: "helper"
        )
        try FileManager.default.createSymbolicLink(
            atPath: bin.appendingPathComponent("helper").path,
            withDestinationPath: "../AgentMeter.app/Contents/Helpers/agentmeter"
        )

        XCTAssertEqual(CLIInstalledVersion.version(for: bin.appendingPathComponent("agentmeter")), "1.23.4")
    }

    func testRejectsUnrelatedAppAndBareBuildInsideAgentMeter() throws {
        let directory = try temporaryDirectory()
        let app = directory.appendingPathComponent("AgentMeter.app")
        try writeBundle(app, version: "1.23.4")
        let unrelated = app.appendingPathComponent("Contents/Resources/Unrelated.app")
        let unrelatedHelper = try writeBundle(unrelated, identifier: "example.unrelated", version: "99.0")
        let bareHelper = app.appendingPathComponent("Contents/Resources/build/agentmeter-cli")
        try writeExecutable(at: bareHelper)

        XCTAssertNil(CLIInstalledVersion.version(for: unrelatedHelper))
        XCTAssertNil(CLIInstalledVersion.version(for: bareHelper))
    }

    func testRejectsMissingOrInvalidShortVersion() throws {
        let directory = try temporaryDirectory()
        let cases: [(String, Any?)] = [("Missing", nil), ("Empty", ""), ("Number", 42)]
        for (name, version) in cases {
            let app = directory.appendingPathComponent("\(name).app")
            let executable = try writeBundle(app, version: version)
            XCTAssertNil(CLIInstalledVersion.version(for: executable), name)
        }
    }

    private func temporaryDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try FileManager.default.removeItem(at: directory) }
        return directory
    }

    @discardableResult
    private func writeBundle(
        _ app: URL, identifier: String = StatusPaths.appBundleIdentifier, version: Any?
    ) throws -> URL {
        let contents = app.appendingPathComponent("Contents")
        let executable = contents.appendingPathComponent("Helpers/agentmeter")
        try writeExecutable(at: executable)
        var info: [String: Any] = [
            "CFBundleIdentifier": identifier,
            "CFBundlePackageType": "APPL",
        ]
        info["CFBundleShortVersionString"] = version
        let plist = try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
        try plist.write(to: contents.appendingPathComponent("Info.plist"))
        return executable
    }

    private func writeExecutable(at url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data().write(to: url)
    }
}
