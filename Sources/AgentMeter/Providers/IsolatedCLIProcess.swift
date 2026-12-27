import Darwin
import Foundation

enum IsolatedCLIProcess {
    struct Output: Equatable, Sendable {
        let exitCode: Int32
        let stdout: Data
        let stderr: Data
    }

    enum Failure: Error, Equatable, Sendable {
        case timeout
        case executionFailed
    }

    nonisolated static func run(
        executable: URL,
        arguments: [String],
        environment: [String: String],
        name: String,
        standardInput: Data? = nil,
        retainOutput: Bool = true,
        timeout: TimeInterval
    ) async throws -> Output {
        try Task.checkCancellation()
        guard (standardInput?.count ?? 0) <= 512 else { throw Failure.executionFailed }
        let files = FileManager.default
        let workDir = files.temporaryDirectory.appendingPathComponent("agentmeter-\(name)-\(UUID().uuidString)", isDirectory: true)
        let shimDir = workDir.appendingPathComponent("bin", isDirectory: true)
        let shim = shimDir.appendingPathComponent("open")
        let privatePermissions: [FileAttributeKey: Any] = [.posixPermissions: 0o700]
        do {
            try files.createDirectory(at: workDir, withIntermediateDirectories: false, attributes: privatePermissions)
        } catch {
            throw Failure.executionFailed
        }
        defer { try? files.removeItem(at: workDir) }
        do {
            guard chmod(workDir.path, 0o700) == 0 else { throw Failure.executionFailed }
            try files.createDirectory(at: shimDir, withIntermediateDirectories: false, attributes: privatePermissions)
            try Data("#!/bin/sh\nexit 1\n".utf8).write(to: shim)
            guard chmod(shimDir.path, 0o700) == 0, chmod(shim.path, 0o700) == 0 else {
                throw Failure.executionFailed
            }
        } catch {
            throw Failure.executionFailed
        }

        var childEnvironment = environment
        childEnvironment["BROWSER"] = "/usr/bin/false"
        let path = environment["PATH"].flatMap { $0.isEmpty ? nil : $0 } ?? "/usr/bin:/bin"
        childEnvironment["PATH"] = "\(shimDir.path):\(path)"

        let stdout = try FileDescriptorPipe()
        let stderr: FileDescriptorPipe
        do {
            stderr = try FileDescriptorPipe()
        } catch {
            close(stdout.reader)
            close(stdout.writer)
            throw error
        }

        let pid: pid_t
        do {
            pid = try spawn(
                executable: executable.path, arguments: arguments, environment: childEnvironment,
                workDir: workDir.path, standardInput: standardInput, stdout: stdout.writer, stderr: stderr.writer
            )
        } catch {
            close(stdout.reader)
            close(stdout.writer)
            close(stderr.reader)
            close(stderr.writer)
            throw error
        }
        close(stdout.writer)
        close(stderr.writer)

        let child = ChildProcess(pid: pid)
        let queue = DispatchQueue.global(qos: .utility)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let readers = DispatchGroup()
                queue.async(group: readers) { child.drain(stdout.reader, limit: retainOutput ? 2 * 1024 * 1024 : 0, isStdout: true) }
                queue.async(group: readers) { child.drain(stderr.reader, limit: retainOutput ? 64 * 1024 : 0, isStdout: false) }
                let timer = DispatchSource.makeTimerSource(queue: queue)
                timer.schedule(deadline: .now() + max(0, timeout.isFinite ? timeout : 30))
                timer.setEventHandler { child.terminateGroup(isTimeout: true) }
                timer.resume()
                queue.async {
                    let status = child.reap(readers: readers)
                    readers.wait()
                    timer.cancel()
                    continuation.resume(with: child.result(status: status))
                }
            }
        } onCancel: {
            child.terminateGroup(isTimeout: false)
        }
    }

    private struct FileDescriptorPipe {
        let reader: Int32
        let writer: Int32

        init() throws {
            var descriptors: [Int32] = [-1, -1]
            guard pipe(&descriptors) == 0 else { throw Failure.executionFailed }
            do {
                for index in descriptors.indices {
                    let descriptor = descriptors[index]
                    // Keep the pipe descriptors distinct from the stdio destinations.
                    if descriptor <= STDERR_FILENO {
                        let duplicate = fcntl(descriptor, F_DUPFD_CLOEXEC, STDERR_FILENO + 1)
                        guard duplicate >= 0 else { throw Failure.executionFailed }
                        close(descriptor)
                        descriptors[index] = duplicate
                    } else if fcntl(descriptor, F_SETFD, FD_CLOEXEC) == -1 {
                        throw Failure.executionFailed
                    }
                }
            } catch {
                for descriptor in descriptors { close(descriptor) }
                throw error
            }
            reader = descriptors[0]
            writer = descriptors[1]
        }
    }

    private nonisolated static func spawn(
        executable: String,
        arguments: [String],
        environment: [String: String],
        workDir: String,
        standardInput: Data?,
        stdout: Int32,
        stderr: Int32
    ) throws -> pid_t {
        let inputReader = try prefillStandardInput(standardInput)
        defer { if let inputReader { close(inputReader) } }

        var actions: posix_spawn_file_actions_t?
        guard posix_spawn_file_actions_init(&actions) == 0 else { throw Failure.executionFailed }
        defer { posix_spawn_file_actions_destroy(&actions) }

        var attributes: posix_spawnattr_t?
        guard posix_spawnattr_init(&attributes) == 0 else { throw Failure.executionFailed }
        defer { posix_spawnattr_destroy(&attributes) }

        let stdinAction: Int32
        if let inputReader {
            stdinAction = posix_spawn_file_actions_adddup2(&actions, inputReader, STDIN_FILENO)
        } else {
            stdinAction = posix_spawn_file_actions_addopen(&actions, STDIN_FILENO, "/dev/null", O_RDONLY, 0)
        }
        guard stdinAction == 0,
              posix_spawn_file_actions_adddup2(&actions, stdout, STDOUT_FILENO) == 0,
              posix_spawn_file_actions_adddup2(&actions, stderr, STDERR_FILENO) == 0,
              posix_spawn_file_actions_addchdir_np(&actions, workDir) == 0,
              posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_CLOEXEC_DEFAULT)) == 0,
              posix_spawnattr_setpgroup(&attributes, 0) == 0 else {
            throw Failure.executionFailed
        }

        var argv = ([executable] + arguments).map { strdup($0) }
        var envp = environment.map { strdup("\($0.key)=\($0.value)") }
        defer {
            for pointer in argv { free(pointer) }
            for pointer in envp { free(pointer) }
        }
        guard !argv.contains(nil), !envp.contains(nil) else { throw Failure.executionFailed }
        argv.append(nil)
        envp.append(nil)

        var pid: pid_t = 0
        guard Darwin.posix_spawn(&pid, executable, &actions, &attributes, &argv, &envp) == 0 else {
            throw Failure.executionFailed
        }
        return pid
    }

    private nonisolated static func prefillStandardInput(_ input: Data?) throws -> Int32? {
        guard let input, !input.isEmpty else { return nil }
        let pipe = try FileDescriptorPipe()
        defer { close(pipe.writer) }

        // The caller caps input at the POSIX minimum PIPE_BUF. The empty pipe has
        // room for this write and its reader stays open throughout the write.
        let written = input.withUnsafeBytes { bytes in
            var count: Int
            repeat {
                count = Darwin.write(pipe.writer, bytes.baseAddress, bytes.count)
            } while count < 0 && errno == EINTR
            return count
        }
        guard written == input.count else {
            close(pipe.reader)
            throw Failure.executionFailed
        }
        return pipe.reader
    }

    private final class ChildProcess: @unchecked Sendable {
        private let pid: pid_t
        private let lock = NSLock()
        private var exited = false
        private var reaped = false
        private var timedOut = false
        private var cancelled = false
        private var terminationStarted = false
        private var stdout = Data()
        private var stderr = Data()

        init(pid: pid_t) { self.pid = pid }

        func terminateGroup(isTimeout: Bool) {
            lock.withLock {
                guard !reaped else { return }
                if isTimeout {
                    if !exited { timedOut = true }
                } else {
                    cancelled = true
                }
                guard !terminationStarted else { return }
                terminationStarted = true
                Darwin.kill(-pid, SIGTERM)
                DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + .milliseconds(250)) {
                    self.lock.withLock {
                        if !self.reaped { Darwin.kill(-self.pid, SIGKILL) }
                    }
                }
            }
        }

        func drain(_ fd: Int32, limit: Int, isStdout: Bool) {
            defer { close(fd) }
            var output = Data()
            var buffer = [UInt8](repeating: 0, count: 16 * 1024)
            var descriptor = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            // A helper that leaves the process group can still hold a pipe open.
            // Drain any buffered bytes with a zero-timeout poll after reaping, then stop.
            while true {
                let alreadyReaped = lock.withLock { reaped }
                let ready = poll(&descriptor, 1, alreadyReaped ? 0 : 100)
                if ready < 0 && errno == EINTR { continue }
                if ready == 0 {
                    if alreadyReaped { break }
                    continue
                }
                guard ready > 0 else { break }
                let count = read(fd, &buffer, buffer.count)
                if count < 0 && errno == EINTR { continue }
                guard count > 0 else { break }
                let retained = min(count, limit - output.count)
                if retained > 0 { output.append(contentsOf: buffer.prefix(retained)) }
            }
            lock.withLock {
                if isStdout { stdout = output } else { stderr = output }
            }
        }

        func reap(readers: DispatchGroup) -> Int32? {
            // Keep the leader unreaped so its PID cannot be reused while we
            // signal the group and give the remaining pipe readers time to reach EOF.
            var info = siginfo_t()
            var observed: Int32
            repeat {
                observed = waitid(P_PID, id_t(pid), &info, WEXITED | WNOWAIT)
            } while observed == -1 && errno == EINTR
            guard observed == 0 else {
                lock.withLock { reaped = true }
                return nil
            }
            lock.withLock { exited = true }

            Darwin.kill(-pid, SIGTERM)
            _ = readers.wait(timeout: .now() + .milliseconds(200))
            Darwin.kill(-pid, SIGKILL)

            return lock.withLock {
                var status: Int32 = 0
                var waited: pid_t
                repeat {
                    waited = waitpid(pid, &status, 0)
                } while waited == -1 && errno == EINTR
                reaped = true
                return waited == pid ? status : nil
            }
        }

        func result(status: Int32?) -> Result<Output, Error> {
            lock.withLock {
                if cancelled { return .failure(CancellationError()) }
                if timedOut { return .failure(Failure.timeout) }
                guard let status else { return .failure(Failure.executionFailed) }
                let signal = status & 0x7f
                let exitCode = signal == 0 ? (status >> 8) & 0xff : -signal
                return .success(Output(exitCode: exitCode, stdout: stdout, stderr: stderr))
            }
        }
    }
}
