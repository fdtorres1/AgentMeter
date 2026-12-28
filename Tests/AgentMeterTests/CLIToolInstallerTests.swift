import AppKit
import SwiftUI
import XCTest
@testable import AgentMeter

final class CLIToolInstallerTests: XCTestCase {
    func testInstallsBothFromAppWithSpacesAndKeepsWorkingLinksOnRetry() throws {
        let fixture = try fixture()
        let installer = fixture.installer(path: fixture.local.path)
        XCTAssertTrue(installer.check().allSatisfy { $0.installation == nil && $0.bundledPath != nil })
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.local.path))

        let installed = installer.install()
        XCTAssertEqual(installed.outcomes, [.cli: .installed, .coordinator: .installed])
        let sites = try installed.statuses.map { status in
            let link = try XCTUnwrap(status.installation)
            XCTAssertEqual(link.path, fixture.local.appendingPathComponent(status.helper.rawValue).path)
            XCTAssertEqual(link.target, fixture.tool(status.helper).path)
            XCTAssertEqual(status.inheritedCommand?.path, link.path)
            XCTAssertEqual(status.directCommand, "'" + fixture.tool(status.helper).path
                .replacingOccurrences(of: "'", with: "'\\''") + "' --help")
            return try inode(of: link.path)
        }
        XCTAssertEqual(installer.install().outcomes, [.cli: .alreadyInstalled, .coordinator: .alreadyInstalled])
        XCTAssertEqual(try installed.statuses.map { try inode(of: XCTUnwrap($0.installation).path) }, sites)
    }

    func testRecognizesExistingHomebrewChainAndIntelLinkWithoutCreatingDuplicates() throws {
        let fixture = try fixture()
        let cask = fixture.root.appendingPathComponent("opt/homebrew/Caskroom/agentmeter/1/AgentMeter.app")
        try fixture.link(cask, to: fixture.app.path)
        let brew = fixture.arm.appendingPathComponent("agentmeter")
        try fixture.link(brew, to: "../Caskroom/agentmeter/1/AgentMeter.app/Contents/Helpers/agentmeter")
        let legacy = fixture.intel.appendingPathComponent("agentmeter-coordinator")
        try fixture.link(legacy, to: fixture.tool(.coordinator).path)

        let report = fixture.installer().install()
        XCTAssertEqual(report.statuses.map { $0.installation?.path }, [brew.path, legacy.path])
        XCTAssertEqual(report.outcomes, [.cli: .alreadyInstalled, .coordinator: .alreadyInstalled])
        XCTAssertTrue(report.statuses.allSatisfy { $0.inheritedCommand == nil })
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.local.path))
        XCTAssertTrue(try target(of: brew).hasPrefix("../Caskroom/"))
    }

    func testReportsPathShadowingAndDoesNotRunOrRemoveCompetingCommands() throws {
        let fixture = try fixture()
        let unrelated = fixture.root.appendingPathComponent("other bin")
        let conflict = unrelated.appendingPathComponent("agentmeter")
        try fixture.executable(conflict)
        let ignored = unrelated.appendingPathComponent("agentmeter-coordinator")
        try FileManager.default.createDirectory(at: ignored, withIntermediateDirectories: true)
        let userBin = fixture.home.appendingPathComponent("bin")
        try fixture.link(userBin.appendingPathComponent("agentmeter"), to: fixture.tool(.cli).path)
        let custom = fixture.root.appendingPathComponent("custom")
        try fixture.link(custom.appendingPathComponent("agentmeter-coordinator"), to: fixture.tool(.coordinator).path)

        let path = ":.:relative/dir:" + unrelated.path + "/:" + userBin.path + ":" + custom.path
        let report = fixture.installer(path: path).install()
        XCTAssertEqual(report.outcomes, [.cli: .alreadyInstalled, .coordinator: .alreadyInstalled])
        XCTAssertEqual(report.statuses[0].installation?.path, userBin.appendingPathComponent("agentmeter").path)
        XCTAssertEqual(report.statuses[0].inheritedCommand?.path, conflict.path)
        XCTAssertEqual(report.statuses[0].inheritedCommand?.kind, .conflict)
        XCTAssertEqual(report.statuses[1].inheritedCommand?.kind, .current)
        XCTAssertFalse(FileManager.default.fileExists(atPath: conflict.path + ".executed"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.local.path))
    }

    func testUsesBundledCommandsWhenTheirDirectoryIsAlreadyOnPath() throws {
        let fixture = try fixture()
        let report = fixture.installer(path: fixture.tool(.cli).deletingLastPathComponent().path).install()
        XCTAssertEqual(report.outcomes, [.cli: .alreadyInstalled, .coordinator: .alreadyInstalled])
        for status in report.statuses {
            XCTAssertEqual(status.inheritedCommand?.path, fixture.tool(status.helper).path)
            XCTAssertEqual(status.installation?.kind, .current)
            XCTAssertNil(status.installation?.target)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.local.path))
    }

    func testRepairsOnlyKnownBrokenUserLinkAfterBundleMove() throws {
        let fixture = try fixture()
        _ = fixture.installer().install()
        let originalCLI = fixture.tool(.cli).path
        let originalCoordinator = fixture.tool(.coordinator).path
        let moved = fixture.root.appendingPathComponent("Moved copy/AgentMeter.app")
        try FileManager.default.createDirectory(at: moved.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.moveItem(at: fixture.app, to: moved)
        let installer = fixture.installer(bundle: moved)
        let activeCoordinator = fixture.local.appendingPathComponent("agentmeter-coordinator")
        try FileManager.default.removeItem(at: activeCoordinator)
        try fixture.link(activeCoordinator, to: moved.path + "/Contents/Helpers/agentmeter-coordinator")
        let coordinatorInode = try inode(of: activeCoordinator.path)
        let system = fixture.intel.appendingPathComponent("agentmeter-coordinator")
        try fixture.link(system, to: originalCoordinator)

        let statuses = installer.check()
        XCTAssertEqual(statuses[0].entries.first?.kind, .stale(repairable: true))
        XCTAssertTrue(statuses[1].entries.contains { $0.path == system.path && $0.kind == .stale(repairable: false) })
        let activeCLI = fixture.local.appendingPathComponent("agentmeter")
        XCTAssertEqual(try target(of: activeCLI), originalCLI)
        XCTAssertEqual(installer.install().outcomes, [.cli: .repaired, .coordinator: .alreadyInstalled])
        XCTAssertEqual(try target(of: activeCLI), moved.path + "/Contents/Helpers/agentmeter")
        XCTAssertEqual(try inode(of: activeCoordinator.path), coordinatorInode)
        XCTAssertEqual(try target(of: system), originalCoordinator)

        let cliInode = try inode(of: activeCLI.path)
        try FileManager.default.removeItem(at: activeCoordinator)
        try fixture.link(activeCoordinator, to: "../../../Test's Apps/AgentMeter.app/Contents/Helpers/agentmeter-coordinator")
        XCTAssertEqual(installer.install().outcomes, [.cli: .alreadyInstalled, .coordinator: .repaired])
        XCTAssertEqual(try inode(of: activeCLI.path), cliInode)
        XCTAssertEqual(try target(of: activeCoordinator), moved.path + "/Contents/Helpers/agentmeter-coordinator")
    }

    func testConflictsArePreservedAndOtherHelperCanInstall() throws {
        let fixture = try fixture()
        let installer = fixture.installer()
        let destination = fixture.local.appendingPathComponent("agentmeter")
        try fixture.executable(destination)
        XCTAssertEqual(installer.install().outcomes, [.cli: .blocked, .coordinator: .installed])
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path + ".executed"))
        XCTAssertEqual(try String(contentsOf: destination, encoding: .utf8), Fixture.executableContent)
        try FileManager.default.removeItem(at: destination)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        XCTAssertEqual(installer.install().outcomes[.cli], .blocked)
        try FileManager.default.removeItem(at: destination)

        let danglingAlias = fixture.root.appendingPathComponent("Alias")
        try fixture.link(danglingAlias, to: "missing")
        let targets = [
            fixture.tool(.coordinator).path,
            fixture.root.path + "/Unknown/agentmeter",
            fixture.root.path + "/Caskroom/agentmeter/1/AgentMeter.app/Contents/Helpers/agentmeter",
            fixture.root.path + "/caskroom/agentmeter/1/AgentMeter.app/Contents/Helpers/agentmeter",
            fixture.root.path + "/CELLAR/agentmeter/1/AgentMeter.app/Contents/Helpers/agentmeter",
            danglingAlias.path + "/AgentMeter.app/Contents/Helpers/agentmeter",
        ]
        for target in targets {
            try fixture.link(destination, to: target)
            XCTAssertEqual(installer.check()[0].entries.first?.kind, .conflict)
            XCTAssertEqual(installer.install().outcomes[.cli], .blocked)
            XCTAssertEqual(try self.target(of: destination), target)
            try FileManager.default.removeItem(at: destination)
        }
        XCTAssertEqual(installer.install().outcomes, [.cli: .installed, .coordinator: .alreadyInstalled])
    }

    func testReportsUnavailableSourceAndRejectsAnUnsafeInstallDirectory() throws {
        let fixture = try fixture()
        let destinationParent = fixture.home.appendingPathComponent(".local")
        let redirected = fixture.root.appendingPathComponent("Redirected")
        try FileManager.default.createDirectory(at: redirected, withIntermediateDirectories: true)
        try fixture.link(destinationParent, to: redirected.path)
        let installer = fixture.installer()
        XCTAssertEqual(installer.install().outcomes, [.cli: .failed, .coordinator: .failed])
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: redirected.path), [])
        XCTAssertEqual(try target(of: destinationParent), redirected.path)
        try FileManager.default.removeItem(at: destinationParent)

        let coordinatorTool = fixture.tool(.coordinator)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: coordinatorTool.path)
        let partial = installer.install()
        XCTAssertEqual(partial.outcomes, [.cli: .installed, .coordinator: .bundleUnavailable])
        XCTAssertNil(partial.statuses[1].directCommand)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: coordinatorTool.path)
        XCTAssertEqual(installer.install().outcomes, [.cli: .alreadyInstalled, .coordinator: .installed])
    }

    func testCancellationKeepsCompletedWorkAndRetryInstallsOnlyMissingTool() throws {
        let fixture = try fixture()
        let installer = fixture.installer()
        XCTAssertEqual(installer.install { _ in true }.outcomes, [.cli: .cancelled, .coordinator: .cancelled])
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.local.path))
        let partial = installer.install { $0 == .coordinator }
        XCTAssertEqual(partial.outcomes, [.cli: .installed, .coordinator: .cancelled])
        XCTAssertNil(partial.statuses[1].installation)
        XCTAssertEqual(installer.install().outcomes, [.cli: .alreadyInstalled, .coordinator: .installed])
    }

    func testRechecksStaleLinkBeforeRepairWhenDestinationChanges() throws {
        let fixture = try fixture()
        let destination = fixture.local.appendingPathComponent("agentmeter")
        try fixture.link(destination, to: fixture.root.path + "/Old/AgentMeter.app/Contents/Helpers/agentmeter")
        let installer = fixture.installer()
        XCTAssertEqual(installer.check()[0].entries.first?.kind, .stale(repairable: true))
        let report = installer.install { helper in
            if helper == .cli {
                do {
                    try FileManager.default.removeItem(at: destination)
                    try fixture.executable(destination)
                } catch {
                    XCTFail("Could not set up a new occupant: \(error)")
                }
            }
            return false
        }
        XCTAssertEqual(report.outcomes, [.cli: .blocked, .coordinator: .installed])
        XCTAssertEqual(report.statuses[0].entries.first?.kind, .conflict)
        XCTAssertEqual(try String(contentsOf: destination, encoding: .utf8), Fixture.executableContent)
    }

    @MainActor
    func testNativeSetupSheetInEnglishAndSpanish() async throws {
        _ = NSApplication.shared
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 510, height: 510),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }

        let bundle = "/Applications/AgentMeter.app/Contents/Helpers"
        let cli = CLIToolInstaller.Entry(path: "/opt/homebrew/bin/agentmeter", target: bundle + "/agentmeter",
                                         kind: .current, isExecutable: true)
        let otherCLI = CLIToolInstaller.Entry(path: "/Users/example/bin/agentmeter", target: nil,
                                              kind: .conflict, isExecutable: true)
        let localCoordinator = "/Users/example/.local/bin/agentmeter-coordinator"
        let coordinator = CLIToolInstaller.Entry(path: localCoordinator, target: bundle + "/agentmeter-coordinator",
                                                 kind: .current, isExecutable: true)
        let stale = CLIToolInstaller.Entry(path: localCoordinator,
                                           target: "/Old Apps/AgentMeter.app/Contents/Helpers/agentmeter-coordinator",
                                           kind: .stale(repairable: true), isExecutable: false)
        let samples: [(String, [CLIToolInstaller.Entry], [CLIToolInstaller.Entry], CLIToolInstaller.Entry?,
                       [CLIToolInstaller.Helper: CLIToolInstaller.Outcome])] = [
            ("ready", [cli], [coordinator], cli, [.cli: .alreadyInstalled, .coordinator: .installed]),
            ("attention", [otherCLI, cli], [stale], otherCLI, [.cli: .alreadyInstalled, .coordinator: .failed]),
            ("missing", [], [], nil, [:]),
        ]
        for language in ["en", "es"] {
            let resource = try XCTUnwrap(Bundle.module.path(forResource: language, ofType: "lproj"))
            let localizedBundle = try XCTUnwrap(Bundle(path: resource))
            let locale = Locale(identifier: language == "en" ? "en_US" : "es_ES")
            XCTAssertEqual(String(localized: "Copy Bundled Command", bundle: localizedBundle),
                           language == "en" ? "Copy Bundled Command" : "Copiar comando incluido")
            for (name, cliEntries, coordinatorEntries, inherited, outcomes) in samples {
                let statuses = [
                    CLIToolInstaller.Status(helper: .cli, bundledPath: cli.target,
                                            entries: cliEntries, inheritedCommand: inherited),
                    CLIToolInstaller.Status(helper: .coordinator, bundledPath: coordinator.target,
                                            entries: coordinatorEntries, inheritedCommand: nil),
                ]
                let sheet = CLIHelperSetupView(statuses: statuses, outcomes: outcomes, checking: false, installing: false,
                                               localize: { String(localized: $0, bundle: localizedBundle) },
                                               check: {}, install: {}, stop: {}, done: {})
                let host = NSHostingView(rootView: sheet.background(Color(nsColor: .windowBackgroundColor))
                    .environment(\.locale, locale))
                window.contentView = host
                for _ in 0..<4 {
                    host.setFrameSize(host.fittingSize)
                    host.layoutSubtreeIfNeeded()
                    try await Task.sleep(for: .milliseconds(20))
                }
                XCTAssertEqual(host.fittingSize.width, 510, accuracy: 1)
                XCTAssertEqual(host.fittingSize.height, 510, accuracy: 1)
                if let path = ProcessInfo.processInfo.environment["AGENTMETER_122_RENDER_DIR"], path.hasPrefix("/") {
                    let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
                    host.cacheDisplay(in: host.bounds, to: bitmap)
                    let data = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
                    try data.write(to: URL(fileURLWithPath: path).appendingPathComponent("cli-setup-\(language)-\(name).png"),
                                   options: .atomic)
                }
            }
        }
    }

    private func fixture() throws -> Fixture {
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("CLIHelperSetup-\(UUID())", isDirectory: true)
        addTeardownBlock {
            if FileManager.default.fileExists(atPath: root.path) { try FileManager.default.removeItem(at: root) }
        }
        let fixture = Fixture(root: root)
        try FileManager.default.createDirectory(at: fixture.home, withIntermediateDirectories: true)
        for helper in CLIToolInstaller.Helper.allCases { try fixture.executable(fixture.tool(helper)) }
        return fixture
    }

    private func target(of url: URL) throws -> String {
        try FileManager.default.destinationOfSymbolicLink(atPath: url.path)
    }

    private func inode(of path: String) throws -> NSNumber {
        try XCTUnwrap(FileManager.default.attributesOfItem(atPath: path)[.systemFileNumber] as? NSNumber)
    }

    private struct Fixture {
        static let executableContent = "#!/bin/sh\ntouch \"$0.executed\"\n"
        let root: URL
        var home: URL { root.appendingPathComponent("Test Home") }
        var app: URL { root.appendingPathComponent("Test's Apps/AgentMeter.app") }
        var local: URL { home.appendingPathComponent(".local/bin") }
        var arm: URL { root.appendingPathComponent("opt/homebrew/bin") }
        var intel: URL { root.appendingPathComponent("usr/local/bin") }

        func installer(path: String? = nil, bundle: URL? = nil) -> CLIToolInstaller {
            CLIToolInstaller(home: home, bundleURL: bundle ?? app, inheritedPATH: path,
                             systemDirectories: [arm.path, intel.path])
        }

        func tool(_ helper: CLIToolInstaller.Helper) -> URL {
            app.appendingPathComponent("Contents/Helpers/" + helper.rawValue)
        }

        func executable(_ path: URL) throws {
            try FileManager.default.createDirectory(at: path.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Self.executableContent.write(to: path, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: path.path)
        }

        func link(_ path: URL, to destination: String) throws {
            try FileManager.default.createDirectory(at: path.deletingLastPathComponent(), withIntermediateDirectories: true)
            try FileManager.default.createSymbolicLink(atPath: path.path, withDestinationPath: destination)
        }
    }
}
