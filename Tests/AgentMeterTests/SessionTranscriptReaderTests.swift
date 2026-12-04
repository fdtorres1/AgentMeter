import Darwin
import XCTest
@testable import AgentMeter

final class SessionTranscriptReaderTests: XCTestCase {
    func testWaitsForNewlineAcrossPartialUTF8AndCRLFAppends() async throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("first.jsonl")
        let complete = Data(#"{"sample":"🧪"}"#.utf8)
        let split = try XCTUnwrap(complete.firstIndex(of: 0xF0)) + 2
        var initial = Data("1\r\n\n".utf8)
        initial.append(complete.prefix(split))
        try initial.write(to: url)

        let reader = SessionTranscriptReader()
        let first = await reader.read(url: url)
        XCTAssertTrue(first.didReset)
        XCTAssertTrue(first.isAvailable)
        XCTAssertFalse(first.hasMore)
        XCTAssertTrue(first.hasIncompleteRecord)
        XCTAssertEqual(first.lines, [Data("1".utf8)])

        try append(Data(complete.dropFirst(split)), to: url)
        let stillPartial = await reader.read(url: url)
        XCTAssertFalse(stillPartial.didReset)
        XCTAssertFalse(stillPartial.hasMore)
        XCTAssertTrue(stillPartial.hasIncompleteRecord)
        XCTAssertTrue(stillPartial.lines.isEmpty)

        try append(Data("\r".utf8), to: url)
        let beforeNewline = await reader.read(url: url)
        XCTAssertTrue(beforeNewline.lines.isEmpty)
        try append(Data("\n2\n".utf8), to: url)
        let finished = await reader.read(url: url)
        XCTAssertFalse(finished.didReset)
        XCTAssertFalse(finished.historyTruncated)
        XCTAssertFalse(finished.hasIncompleteRecord)
        XCTAssertEqual(finished.lines, [complete, Data("2".utf8)])

        let idle = await reader.read(url: url)
        XCTAssertTrue(idle.lines.isEmpty)
        XCTAssertFalse(idle.hasIncompleteRecord)
    }

    func testAcceptsMaximumLengthAndSkipsOversizedLineThroughItsNewline() async throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("oversized.jsonl")
        let longestLine = Data(repeating: 0x61, count: SessionTranscriptReader.maxLineBytes)
        try longestLine.write(to: url)

        let reader = SessionTranscriptReader()
        let partial = await reader.read(url: url)
        XCTAssertTrue(partial.lines.isEmpty)
        XCTAssertFalse(partial.historyTruncated)
        try append(Data("\n".utf8), to: url)
        let exactLimit = await reader.read(url: url)
        XCTAssertEqual(exactLimit.lines, [longestLine])
        XCTAssertFalse(exactLimit.historyTruncated)

        let oversizedBytes = Data(repeating: 0x62, count: SessionTranscriptReader.maxLineBytes * 2)
        try append(oversizedBytes, to: url)
        let firstHalf = await reader.read(url: url)
        XCTAssertTrue(firstHalf.hasMore)
        XCTAssertTrue(firstHalf.lines.isEmpty)
        let secondHalf = await reader.read(url: url)
        XCTAssertFalse(secondHalf.hasMore)
        XCTAssertTrue(secondHalf.lines.isEmpty)
        XCTAssertTrue(secondHalf.historyTruncated)
        XCTAssertTrue(secondHalf.hasIncompleteRecord)

        try append(Data("still-oversized\n3\n".utf8), to: url)
        let following = await reader.read(url: url)
        XCTAssertFalse(following.didReset)
        XCTAssertTrue(following.historyTruncated)
        XCTAssertFalse(following.hasIncompleteRecord)
        XCTAssertEqual(following.lines, [Data("3".utf8)])
    }

    func testInitialHistoryKeepsExactBoundaryAndReturnsBoundedBatches() async throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("history.jsonl")
        let width = 1024
        let line = Data(("\"" + String(repeating: "x", count: width - 3) + "\"").utf8)
        let expectedPerPass = SessionTranscriptReader.maxBytesPerPass / width
        let expectedPasses = SessionTranscriptReader.initialHistoryBytes / SessionTranscriptReader.maxBytesPerPass
        var payload = Data("\"old\"\n".utf8)
        for _ in 0..<(expectedPerPass * expectedPasses) {
            payload.append(line)
            payload.append(0x0A)
        }
        try payload.write(to: url)

        let reader = SessionTranscriptReader()
        for pass in 0..<expectedPasses {
            let batch = await reader.read(url: url)
            XCTAssertEqual(batch.didReset, pass == 0)
            XCTAssertTrue(batch.historyTruncated)
            XCTAssertEqual(batch.hasMore, pass < expectedPasses - 1)
            XCTAssertEqual(batch.lines, Array(repeating: line, count: expectedPerPass))
        }
    }

    func testInitialHistorySkipsFirstPartialLineAcrossBatches() async throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("history.jsonl")
        var payload = Data(repeating: 0x61, count: SessionTranscriptReader.initialHistoryBytes)
        payload.append(Data("\n4\n".utf8))
        try payload.write(to: url)

        let reader = SessionTranscriptReader()
        let expectedPasses = SessionTranscriptReader.initialHistoryBytes / SessionTranscriptReader.maxBytesPerPass
        for pass in 0..<expectedPasses {
            let batch = await reader.read(url: url)
            let finalPass = pass == expectedPasses - 1
            XCTAssertTrue(batch.historyTruncated)
            XCTAssertEqual(batch.hasMore, !finalPass)
            XCTAssertEqual(batch.lines, finalPass ? [Data("4".utf8)] : [])
        }
    }

    func testTruncationDiscardsIncompleteLine() async throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("truncated.jsonl")
        try Data("1\nold-incomplete".utf8).write(to: url)

        let reader = SessionTranscriptReader()
        let initial = await reader.read(url: url)
        XCTAssertEqual(initial.lines, [Data("1".utf8)])
        try truncateAndWrite(Data("2\n".utf8), to: url)

        let replaced = await reader.read(url: url)
        XCTAssertTrue(replaced.didReset)
        XCTAssertEqual(replaced.lines, [Data("2".utf8)])
    }

    func testInPlaceTruncateAndRegrowResetsUsingConsumedBoundary() async throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("regrown.jsonl")
        let prefix = Data("1\n".utf8) + Data(repeating: 0x61, count: 1024)
        try (prefix + Data("old-partial".utf8)).write(to: url)

        let reader = SessionTranscriptReader()
        let initial = await reader.read(url: url)
        XCTAssertEqual(initial.lines, [Data("1".utf8)])
        try truncateAndWrite(prefix + Data("different-partial\n2\n".utf8), to: url)

        let replaced = await reader.read(url: url)
        XCTAssertTrue(replaced.didReset)
        XCTAssertEqual(replaced.lines, [
            Data("1".utf8), Data(repeating: 0x61, count: 1024) + Data("different-partial".utf8), Data("2".utf8),
        ])
    }

    func testSameSizeRewriteOutsideFingerprintsResets() async throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("rewritten.jsonl")
        let prefix = Data(("1\n\"" + String(repeating: "a", count: 1024)).utf8)
        let suffix = Data((String(repeating: "b", count: 1024) + "\"\n2\n").utf8)
        try (prefix + Data("x".utf8) + suffix).write(to: url)

        let reader = SessionTranscriptReader()
        let initial = await reader.read(url: url)
        XCTAssertEqual(initial.lines.count, 3)
        let handle = try FileHandle(forWritingTo: url)
        try handle.seek(toOffset: UInt64(prefix.count))
        try handle.write(contentsOf: Data("y".utf8))
        try handle.close()
        try FileManager.default.setAttributes(
            [.modificationDate: Date(timeIntervalSince1970: 1_700_000_000)], ofItemAtPath: url.path
        )

        let replaced = await reader.read(url: url)
        XCTAssertTrue(replaced.didReset)
        let changedLine = try XCTUnwrap(replaced.lines.dropFirst().first)
        XCTAssertEqual(changedLine[prefix.count - 2], 0x79)
    }

    func testAtomicReplacementRotationAndDeletionClearCursor() async throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let original = directory.appendingPathComponent("original.jsonl")
        let rotated = directory.appendingPathComponent("rotated.jsonl")
        let old = Data("1\n".utf8)
        let replacement = Data("2\n".utf8)
        let next = Data("3\n".utf8)
        try old.write(to: original)

        let reader = SessionTranscriptReader()
        let initial = await reader.read(url: original)
        XCTAssertEqual(initial.lines, [Data("1".utf8)])
        try replacement.write(to: original, options: .atomic)
        let replaced = await reader.read(url: original)
        XCTAssertTrue(replaced.didReset)
        XCTAssertEqual(replaced.lines, [Data("2".utf8)])

        try next.write(to: rotated)
        let rotation = await reader.read(url: rotated)
        XCTAssertTrue(rotation.didReset)
        XCTAssertEqual(rotation.lines, [Data("3".utf8)])

        try FileManager.default.removeItem(at: rotated)
        let deleted = await reader.read(url: rotated)
        XCTAssertTrue(deleted.didReset)
        XCTAssertFalse(deleted.isAvailable)
        XCTAssertTrue(deleted.lines.isEmpty)
        let stillMissing = await reader.read(url: rotated)
        XCTAssertFalse(stillMissing.didReset)

        try old.write(to: rotated)
        let restored = await reader.read(url: rotated)
        XCTAssertTrue(restored.didReset)
        XCTAssertEqual(restored.lines, [Data("1".utf8)])
    }

    func testRejectsSymlinkReplacedAtSelectedTranscriptPath() async throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let selected = directory.appendingPathComponent("selected.jsonl")
        let alternate = directory.appendingPathComponent("alternate.jsonl")
        try Data("1\n".utf8).write(to: selected)
        try Data("2\n".utf8).write(to: alternate)
        let reader = SessionTranscriptReader()
        let initial = await reader.read(url: selected)
        XCTAssertEqual(initial.lines, [Data("1".utf8)])

        try FileManager.default.removeItem(at: selected)
        try FileManager.default.createSymbolicLink(at: selected, withDestinationURL: alternate)
        let symlink = await reader.read(url: selected)
        XCTAssertFalse(symlink.isAvailable)
        XCTAssertTrue(symlink.didReset)
        XCTAssertTrue(symlink.lines.isEmpty)
    }

    func testScopedReaderRejectsOutsidePathsAndIntermediateSymlinks() async throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let resolved = try XCTUnwrap(realpath(directory.path, nil))
        defer { free(resolved) }
        let canonicalURL = URL(fileURLWithPath: String(cString: resolved), isDirectory: true)
        let profile = canonicalURL.appendingPathComponent("profile", isDirectory: true)
        let logs = profile.appendingPathComponent("logs", isDirectory: true)
        let outside = canonicalURL.appendingPathComponent("outside", isDirectory: true)
        try FileManager.default.createDirectory(at: logs, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: false)
        let selected = logs.appendingPathComponent("transcript.jsonl")
        let outsideTranscript = outside.appendingPathComponent("transcript.jsonl")
        try Data("1\n".utf8).write(to: selected)
        try Data("2\n".utf8).write(to: outsideTranscript)

        let reader = SessionTranscriptReader(scopeRoot: profile)
        let initial = await reader.read(url: selected)
        XCTAssertEqual(initial.lines, [Data("1".utf8)])
        let outsidePath = await reader.read(url: outsideTranscript)
        XCTAssertFalse(outsidePath.isAvailable)

        let traversalURL = profile.appendingPathComponent("../outside/transcript.jsonl")
        let traversal = await reader.read(url: traversalURL)
        XCTAssertFalse(traversal.isAvailable)

        try FileManager.default.removeItem(at: logs)
        try FileManager.default.createSymbolicLink(at: logs, withDestinationURL: outside)
        let linkedPath = await reader.read(url: selected)
        XCTAssertFalse(linkedPath.isAvailable)
        XCTAssertTrue(linkedPath.lines.isEmpty)
    }

    func testConcurrentReadersKeepProfilesIndependentAndEmitAppendOnce() async throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let firstURL = directory.appendingPathComponent("first-profile.jsonl")
        let secondURL = directory.appendingPathComponent("second-profile.jsonl")
        try Data("\"one".utf8).write(to: firstURL)
        try Data("\"two".utf8).write(to: secondURL)

        let firstReader = SessionTranscriptReader()
        let secondReader = SessionTranscriptReader()
        async let firstPartial = firstReader.read(url: firstURL)
        async let secondPartial = secondReader.read(url: secondURL)
        let partials = await (firstPartial, secondPartial)
        XCTAssertTrue(partials.0.lines.isEmpty)
        XCTAssertTrue(partials.1.lines.isEmpty)
        try append(Data("\"\n".utf8), to: firstURL)
        try append(Data("\"\n".utf8), to: secondURL)

        async let firstComplete = firstReader.read(url: firstURL)
        async let firstDuplicate = firstReader.read(url: firstURL)
        async let secondComplete = secondReader.read(url: secondURL)
        let reads = await (firstComplete, firstDuplicate, secondComplete)
        XCTAssertEqual(reads.0.lines + reads.1.lines, [Data("\"one\"".utf8)])
        XCTAssertEqual(reads.2.lines, [Data("\"two\"".utf8)])
    }

    private func makeDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("agentmeter-reader-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        return directory
    }

    private func append(_ bytes: Data, to url: URL) throws {
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        try handle.seekToEnd()
        try handle.write(contentsOf: bytes)
    }

    private func truncateAndWrite(_ bytes: Data, to url: URL) throws {
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        try handle.truncate(atOffset: 0)
        try handle.write(contentsOf: bytes)
    }
}
