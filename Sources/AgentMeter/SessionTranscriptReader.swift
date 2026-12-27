import CryptoKit
import Darwin
import Foundation

struct SessionTranscriptReadResult: Sendable {
    let lines: [Data]
    let didReset: Bool
    let hasMore: Bool
    let isAvailable: Bool
    let historyTruncated: Bool
    let didDropRecord: Bool
    let needsRetry: Bool
    let hasIncompleteRecord: Bool

    init(
        lines: [Data], didReset: Bool, hasMore: Bool, isAvailable: Bool, historyTruncated: Bool,
        needsRetry: Bool = false, hasIncompleteRecord: Bool = false, didDropRecord: Bool = false
    ) {
        self.lines = lines
        self.didReset = didReset
        self.hasMore = hasMore
        self.isAvailable = isAvailable
        self.historyTruncated = historyTruncated
        self.needsRetry = needsRetry
        self.hasIncompleteRecord = hasIncompleteRecord
        self.didDropRecord = didDropRecord
    }
}

/// Follows one local JSONL file. Only the unfinished line and cursor metadata
/// survive a read. Use a separate reader for each concurrently tracked source.
actor SessionTranscriptReader {
    static let maxBytesPerPass = 256 * 1024
    static let maxLineBytes = 256 * 1024
    static let initialHistoryBytes = 1024 * 1024

    private static let fingerprintBytes: off_t = 512
    private static let newline: UInt8 = 0x0A
    private let scopeRoot: URL?
    private var cursor: Cursor?

    /// The optional root is a canonical, previously selected profile directory.
    init(scopeRoot: URL? = nil) {
        self.scopeRoot = scopeRoot
    }

    func reset() {
        cursor = nil
    }

    func read(url: URL) -> SessionTranscriptReadResult {
        guard !Task.isCancelled else { return unavailable() }
        guard url.isFileURL, !url.pathComponents.contains("..") else { return unavailable() }
        let path = url.path
        let descriptor = openTranscript(path: path)
        guard descriptor >= 0 else { return unavailable() }
        defer { Darwin.close(descriptor) }
        guard let version = FileVersion(descriptor: descriptor) else { return unavailable() }

        let previous = cursor.flatMap { candidate in
            candidate.canContinue(path: path, version: version, descriptor: descriptor) ? candidate : nil
        }
        if let previous, previous.offset == version.size, previous.version == version {
            return SessionTranscriptReadResult(
                lines: [], didReset: false, hasMore: false, isAvailable: true,
                historyTruncated: previous.historyTruncated, hasIncompleteRecord: previous.hasIncompleteRecord
            )
        }

        let offset = previous?.offset ?? max(0, version.size - off_t(Self.initialHistoryBytes))
        let count = Int(min(version.size - offset, off_t(Self.maxBytesPerPass)))
        let nextOffset = offset + off_t(count)
        let precedingByte = previous == nil && offset > 0
            ? Self.readBytes(descriptor, from: offset - 1, count: 1)?.first
            : Self.newline
        let bytes = Self.readBytes(descriptor, from: offset, count: count)
        let fingerprints = Self.fingerprints(descriptor, size: version.size, offset: nextOffset)

        // Confirm the pathname still refers to the exact opened version. An
        // append during the read also defers the pass so a truncate/rewrite
        // cannot commit a cursor into bytes from two different versions.
        let currentDescriptor = openTranscript(path: path)
        guard currentDescriptor >= 0 else { return unavailable() }
        defer { Darwin.close(currentDescriptor) }
        guard let currentVersion = FileVersion(descriptor: currentDescriptor) else { return unavailable() }
        guard currentVersion == version else {
            return SessionTranscriptReadResult(
                lines: [], didReset: false, hasMore: true, isAvailable: true,
                historyTruncated: previous?.historyTruncated ?? false, needsRetry: true,
                hasIncompleteRecord: previous?.hasIncompleteRecord ?? false
            )
        }
        guard let precedingByte, let bytes, let fingerprints else { return unavailable() }

        var updated = previous ?? Cursor(
            path: path, version: version, offset: offset, fingerprints: [],
            historyTruncated: offset > 0, discardingLine: precedingByte != Self.newline
        )
        let (lines, didDropRecord) = updated.consume(bytes)
        updated.version = version
        updated.offset = nextOffset
        updated.fingerprints = fingerprints
        cursor = updated
        return SessionTranscriptReadResult(
            lines: lines, didReset: previous == nil, hasMore: nextOffset < version.size,
            isAvailable: true, historyTruncated: updated.historyTruncated,
            hasIncompleteRecord: updated.hasIncompleteRecord, didDropRecord: didDropRecord
        )
    }

    private func unavailable() -> SessionTranscriptReadResult {
        let hadCursor = cursor != nil
        reset()
        return SessionTranscriptReadResult(
            lines: [], didReset: hadCursor, hasMore: false, isAvailable: false,
            historyTruncated: false
        )
    }

    private func openTranscript(path: String) -> Int32 {
        guard !path.utf8.contains(0) else { return -1 }
        let fileFlags = O_RDONLY | O_CLOEXEC | O_NONBLOCK | O_NOFOLLOW
        guard let scopeRoot else { return Darwin.open(path, fileFlags) }
        guard scopeRoot.isFileURL else { return -1 }
        let rootPath = scopeRoot.path
        let prefix = rootPath.hasSuffix("/") ? rootPath : rootPath + "/"
        guard !rootPath.isEmpty, !rootPath.utf8.contains(0), path.hasPrefix(prefix) else { return -1 }
        let components = path.dropFirst(prefix.count).split(separator: "/")
        guard let filename = components.last,
              !components.contains("."), !components.contains("..") else { return -1 }

        let directoryFlags = O_RDONLY | O_DIRECTORY | O_CLOEXEC
        var parent = Darwin.open(rootPath, directoryFlags | O_NOFOLLOW_ANY)
        guard parent >= 0 else { return -1 }
        defer { Darwin.close(parent) }
        for component in components.dropLast() {
            let child = Darwin.openat(parent, String(component), directoryFlags | O_NOFOLLOW)
            guard child >= 0 else { return -1 }
            Darwin.close(parent)
            parent = child
        }
        return Darwin.openat(parent, String(filename), fileFlags)
    }

    private static func readBytes(_ descriptor: Int32, from offset: off_t, count: Int) -> Data? {
        guard count > 0 else { return Data() }
        var bytes = Data(count: count)
        let bytesRead = bytes.withUnsafeMutableBytes { buffer in
            var result: Int
            repeat {
                result = Darwin.pread(descriptor, buffer.baseAddress, count, offset)
            } while result < 0 && errno == EINTR
            return result
        }
        return bytesRead == count ? bytes : nil
    }

    private static func fingerprints(_ descriptor: Int32, size: off_t, offset: off_t) -> [Fingerprint]? {
        // Bounded checkpoints detect a rewritten prefix, the consumed
        // boundary, or a changed old tail after a truncate followed by growth.
        let ranges = Set([
            0..<min(size, fingerprintBytes),
            max(0, offset - fingerprintBytes)..<offset,
            max(0, size - fingerprintBytes)..<size,
        ])
        var fingerprints: [Fingerprint] = []
        for range in ranges where !range.isEmpty {
            guard let fingerprint = Fingerprint(descriptor, range: range) else { return nil }
            fingerprints.append(fingerprint)
        }
        return fingerprints
    }

    private struct Cursor {
        let path: String
        var version: FileVersion
        var offset: off_t
        var fingerprints: [Fingerprint]
        var historyTruncated: Bool
        var discardingLine: Bool
        var partial = Data()

        var hasIncompleteRecord: Bool { discardingLine || !partial.isEmpty }

        func canContinue(path: String, version: FileVersion, descriptor: Int32) -> Bool {
            guard path == self.path, version.identity == self.version.identity else { return false }
            if version == self.version { return true }
            // A same-size edit may be anywhere in the consumed region.
            // Rebuild even when it lies outside the fingerprint windows.
            guard version.size > self.version.size else { return false }
            return fingerprints.allSatisfy { $0 == Fingerprint(descriptor, range: $0.range) }
        }

        mutating func consume(_ bytes: Data) -> (lines: [Data], didDropRecord: Bool) {
            var lines: [Data] = []
            var didDropRecord = false
            var start = bytes.startIndex
            while start < bytes.endIndex {
                let newline = bytes[start...].firstIndex(of: SessionTranscriptReader.newline)
                let end = newline ?? bytes.endIndex
                if !discardingLine {
                    if end - start <= SessionTranscriptReader.maxLineBytes - partial.count {
                        partial.append(contentsOf: bytes[start..<end])
                    } else {
                        partial = Data()
                        discardingLine = true
                        historyTruncated = true
                        didDropRecord = true
                    }
                }
                guard let newline else { break }
                if !discardingLine {
                    if partial.last == 0x0D { partial.removeLast() }
                    if !partial.isEmpty { lines.append(partial) }
                }
                partial = Data()
                discardingLine = false
                start = newline + 1
            }
            return (lines, didDropRecord)
        }
    }

    private struct Fingerprint: Equatable {
        let range: Range<off_t>
        let digest: SHA256.Digest

        init?(_ descriptor: Int32, range: Range<off_t>) {
            guard let bytes = SessionTranscriptReader.readBytes(
                descriptor, from: range.lowerBound, count: Int(range.upperBound - range.lowerBound)
            ) else { return nil }
            self.range = range
            digest = SHA256.hash(data: bytes)
        }
    }

    private struct FileVersion: Equatable {
        let identity: SessionSourceFileIdentity
        let size: off_t
        let modifiedSeconds: Int
        let modifiedNanoseconds: Int
        let changedSeconds: Int
        let changedNanoseconds: Int

        init?(descriptor: Int32) {
            var metadata = stat()
            guard Darwin.fstat(descriptor, &metadata) == 0 else { return nil }
            self.init(metadata)
        }

        private init?(_ metadata: stat) {
            guard metadata.st_mode & S_IFMT == S_IFREG, metadata.st_size >= 0 else { return nil }
            identity = SessionSourceFileIdentity(metadata)
            size = metadata.st_size
            modifiedSeconds = metadata.st_mtimespec.tv_sec
            modifiedNanoseconds = metadata.st_mtimespec.tv_nsec
            changedSeconds = metadata.st_ctimespec.tv_sec
            changedNanoseconds = metadata.st_ctimespec.tv_nsec
        }
    }
}

struct SessionSourceFileIdentity: Equatable {
    let device: dev_t
    let inode: ino_t
    let birthSeconds: Int
    let birthNanoseconds: Int

    init(_ metadata: stat) {
        device = metadata.st_dev
        inode = metadata.st_ino
        birthSeconds = metadata.st_birthtimespec.tv_sec
        birthNanoseconds = metadata.st_birthtimespec.tv_nsec
    }
}
