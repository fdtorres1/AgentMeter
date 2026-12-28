import CryptoKit
import Darwin
import Foundation

/// A separate, stable lock inode survives atomic replacements of the data file.
/// All paths below the private directory are single components relative to its FD.
struct ReservationStorage {
    static let maxBytes = 512 * 1024
    static let lockTimeoutSeconds = 3
    let directory: URL
    var openLock: (Int32, String, Int32) -> Int32 = { Darwin.openat($0, $1, $2, 0o600) }

    enum Access { case inspect, observe, reserve, release }

    func withLock<T>(_ access: Access, _ body: (LockedReservations) throws -> T) throws -> T? {
        let create = access == .reserve
        let reader = access == .inspect || access == .observe
        let path = directory.path
        guard directory.isFileURL, path.hasPrefix("/"), !path.utf8.contains(0),
              !directory.pathComponents.contains("..") else { throw ReservationError.unsafeStorage }
        // Foundation can shorten /private/var and /private/tmp even after
        // resolvingSymlinksInPath(). Expand only the two macOS system aliases.
        // Never resolve user-controlled links in the remaining components.
        var parentPath = directory.deletingLastPathComponent().path
        if parentPath.hasPrefix("/var/") || parentPath.hasPrefix("/tmp/") {
            parentPath = "/private" + parentPath
        }
        let parent = Darwin.open(parentPath, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW_ANY)
        guard parent >= 0 else {
            if !create && errno == ENOENT { return nil }
            throw ReservationError.unsafeStorage
        }
        defer { Darwin.close(parent) }
        let name = directory.lastPathComponent
        if create, mkdirat(parent, name, 0o700) != 0, errno != EEXIST { throw ReservationError.storageFailure }
        let dir = Darwin.openat(parent, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard dir >= 0 else {
            if !create && errno == ENOENT { return nil }
            throw ReservationError.unsafeStorage
        }
        defer { Darwin.close(dir) }
        try checkPrivate(dir, directory: true)

        var flags = fileFlags | (reader ? O_RDONLY : O_RDWR)
        // An existing ledger with a missing lock is ambiguous. Do not invent
        // a second lock while a process might still own the original inode.
        if create, try absent(dir, dataName) { flags |= O_CREAT }
        var lock = openLock(dir, lockName, flags)
        if lock < 0, errno == ENOENT, flags & O_CREAT != 0 {
            // On Darwin a competing first creator can win while openat
            // reports ENOENT. Join that inode once, never create a second.
            lock = openLock(dir, lockName, flags & ~O_CREAT)
        }
        guard lock >= 0 else {
            guard !create, errno == ENOENT, try absent(dir, dataName) else { throw ReservationError.unsafeStorage }
            return nil
        }
        defer { Darwin.close(lock) } // also unlocks on process exit
        try checkPrivate(lock)
        let start = DispatchTime.now().uptimeNanoseconds
        func acquire(_ fd: Int32) throws {
            while flock(fd, (reader ? LOCK_SH : LOCK_EX) | LOCK_NB) != 0 {
                guard errno == EWOULDBLOCK || errno == EINTR else { throw ReservationError.storageFailure }
                guard access != .observe,
                      DispatchTime.now().uptimeNanoseconds - start < UInt64(Self.lockTimeoutSeconds) * 1_000_000_000
                else { throw ReservationError.busy }
                usleep(10_000)
            }
        }
        // Queue on the private directory only during lock acquisition. Once
        // a writer is waiting for current readers to drain, new readers
        // cannot keep extending their shared lock. The stable file lock
        // still coordinates with older versions that don't use the gate.
        try acquire(dir)
        try acquire(lock)
        guard flock(dir, LOCK_UN) == 0 else { throw ReservationError.storageFailure }
        let file = LockedReservations(parent: parent, name: name, dir: dir, lock: lock)
        try file.checkLock()
        return try body(file)
    }
}

private let lockName = "reservations.lock"
private let dataName = "reservations.json"
private let pendingName = ".reservations.pending"
private let fileFlags = O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK

private func absent(_ dir: Int32, _ name: String) throws -> Bool {
    var info = stat()
    if fstatat(dir, name, &info, AT_SYMLINK_NOFOLLOW) == 0 { return false }
    guard errno == ENOENT else { throw ReservationError.storageFailure }
    return true
}

@discardableResult
private func checkPrivate(_ fd: Int32, directory: Bool = false) throws -> stat {
    var info = stat()
    guard fstat(fd, &info) == 0, info.st_uid == geteuid(),
          info.st_mode & S_IFMT == (directory ? S_IFDIR : S_IFREG),
          info.st_mode & 0o7777 == (directory ? 0o700 : 0o600),
          directory || info.st_nlink == 1 else { throw ReservationError.unsafeStorage }
    return info
}

private func checkPath(_ parent: Int32, _ name: String, _ expected: stat) throws {
    var found = stat()
    guard fstatat(parent, name, &found, AT_SYMLINK_NOFOLLOW) == 0,
          found.st_dev == expected.st_dev, found.st_ino == expected.st_ino,
          found.st_mode == expected.st_mode, found.st_uid == expected.st_uid,
          found.st_nlink == expected.st_nlink,
          found.st_ctimespec.tv_sec == expected.st_ctimespec.tv_sec,
          found.st_ctimespec.tv_nsec == expected.st_ctimespec.tv_nsec else {
        throw ReservationError.unsafeStorage
    }
}

private struct ReservationFile: Codable {
    let version: Int
    let records: [ReservationRecord]
    let checksum: Data

    static func encode(_ rows: [ReservationRecord]) throws -> Data {
        try ReservationRecord.checkStored(rows)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let digest = Data(SHA256.hash(data: try encoder.encode(rows)))
        return try encoder.encode(Self(version: 1, records: rows, checksum: digest))
    }
}

final class LockedReservations {
    private let parent: Int32
    private let name: String
    private let dir: Int32
    private let lock: Int32
    private var original: stat?

    fileprivate init(parent: Int32, name: String, dir: Int32, lock: Int32) {
        self.parent = parent
        self.name = name
        self.dir = dir
        self.lock = lock
    }

    fileprivate func checkLock() throws {
        try checkPath(parent, name, checkPrivate(dir, directory: true))
        try checkPath(dir, lockName, checkPrivate(lock))
    }

    func read() throws -> [ReservationRecord] {
        // One durable byte records initialization. Losing an established data
        // file must not turn a later reservation into a fresh ledger.
        var marker: UInt8 = 0
        let size = try checkPrivate(lock).st_size
        guard size == 0 || (size == 1 && pread(lock, &marker, 1, 0) == 1 && marker == 1) else {
            throw ReservationError.corrupt
        }
        let fd = Darwin.openat(dir, dataName, fileFlags | O_RDONLY)
        guard fd >= 0 else {
            guard errno == ENOENT else { throw ReservationError.unsafeStorage }
            guard size == 0 else { throw ReservationError.corrupt }
            return []
        }
        defer { Darwin.close(fd) }
        let info = try checkPrivate(fd)
        guard info.st_size > 0, info.st_size <= ReservationStorage.maxBytes else { throw ReservationError.corrupt }
        original = info
        var data = Data(count: Int(info.st_size))
        let count = data.withUnsafeMutableBytes { buffer in Darwin.read(fd, buffer.baseAddress, buffer.count) }
        // The private format is canonical. Reject unknown/duplicate keys, lossy
        // decodes, invalid rows, version changes and damaged but parseable JSON.
        guard count == data.count,
              let file = try? JSONDecoder().decode(ReservationFile.self, from: data),
              file.version == 1, (try? ReservationFile.encode(file.records)) == data else {
            throw ReservationError.corrupt
        }
        return file.records
    }

    func replace(_ rows: [ReservationRecord], beforeCommit: () throws -> Void) throws {
        guard let bytes = try? ReservationFile.encode(rows), bytes.count <= ReservationStorage.maxBytes else {
            throw ReservationError.invalid
        }
        // An interrupted staging file was never committed. Never promote it.
        if try !absent(dir, pendingName) {
            let stale = Darwin.openat(dir, pendingName, fileFlags | O_RDONLY)
            guard stale >= 0 else { throw ReservationError.unsafeStorage }
            defer { Darwin.close(stale) }
            try checkPath(dir, pendingName, checkPrivate(stale))
            guard unlinkat(dir, pendingName, 0) == 0 else { throw ReservationError.storageFailure }
        }
        let fd = Darwin.openat(dir, pendingName, fileFlags | O_WRONLY | O_CREAT | O_EXCL, 0o600)
        guard fd >= 0 else { throw ReservationError.storageFailure }
        var renamed = false
        defer {
            Darwin.close(fd)
            if !renamed { unlinkat(dir, pendingName, 0) }
        }
        try checkPrivate(fd)
        let count = bytes.withUnsafeBytes { Darwin.write(fd, $0.baseAddress, $0.count) }
        guard count == bytes.count, fsync(fd) == 0 else { throw ReservationError.storageFailure }
        try checkLock()
        try checkPath(dir, pendingName, checkPrivate(fd))
        if let original {
            try checkPath(dir, dataName, original)
        } else if try !absent(dir, dataName) {
            throw ReservationError.unsafeStorage
        }
        try beforeCommit()
        guard renameat(dir, pendingName, dir, dataName) == 0 else { throw ReservationError.storageFailure }
        renamed = true
        var marker: UInt8 = 1
        guard fsync(dir) == 0, pwrite(lock, &marker, 1, 0) == 1, fsync(lock) == 0 else {
            throw ReservationError.commitUnconfirmed
        }
    }
}
