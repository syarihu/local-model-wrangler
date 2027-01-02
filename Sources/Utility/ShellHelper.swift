import Darwin
import Foundation

/// Helper that incrementally decodes UTF-8 strings from received `Data` chunks.
/// When a Japanese (3-byte) or emoji (4-byte) sequence is split at a 4KB chunk
/// boundary, calling `String(bytes:..., encoding: .utf8)` naively drops the
/// whole chunk, so it carries the trailing incomplete sequence over to the next
/// chunk via a carry buffer.
///
/// Used in `ShellHelper.run`'s per-chunk `onOutput` callback. `runRaw` passes
/// raw bytes through, so it needs no decoder.
///
/// Concurrency: accessed from the `onOutput` callback (=`@Sendable`) invoked by
/// `runRaw`'s reader Task, so this class is `@unchecked Sendable` and protects
/// all mutation with an internal NSLock. In practice it is serial processing by
/// a single reader Task, but the lock is needed to satisfy the type-level
/// sendability contract.
private final class UTF8ChunkDecoder: @unchecked Sendable {
    private let lock = NSLock()
    private var carry: [UInt8] = []

    /// Appends the incoming chunk to carry and returns the stringified decodable
    /// portion excluding the trailing incomplete sequence. On decode failure it
    /// returns a lossy result with U+FFFD substitution, and **always** drops the
    /// prefix portion from carry.
    ///
    /// The old impl returned nil on decode failure without shrinking carry,
    /// causing a regression where:
    ///   - the moment one byte was corrupted, all subsequent stdout was lost
    ///   - carry kept growing on each new chunk, ballooning memory
    /// `String(decoding:as:)` always succeeds, substituting invalid UTF-8 with
    /// U+FFFD, so it can return "decoded text" while reliably draining carry.
    func processChunk(_ chunk: Data) -> String? {
        lock.lock(); defer { lock.unlock() }
        carry.append(contentsOf: chunk)
        let incompleteLen = Self.incompleteUTF8SuffixLength(carry)
        let decodableEnd = carry.count - incompleteLen
        guard decodableEnd > 0 else { return nil }
        let prefix = carry[0 ..< decodableEnd]
        let text = String(decoding: prefix, as: UTF8.self)
        carry = Array(carry[decodableEnd ..< carry.count])
        return text.isEmpty ? nil : text
    }

    /// Called at EOF. Best-effort decodes and returns the bytes remaining in
    /// carry. Incomplete sequences are replaced with U+FFFD
    /// (`String(decoding:as:)` does not fail).
    func flushFinal() -> String? {
        lock.lock(); defer { lock.unlock() }
        guard !carry.isEmpty else { return nil }
        let text = String(decoding: carry, as: UTF8.self)
        carry.removeAll()
        return text.isEmpty ? nil : text
    }

    /// Returns the length of the "incomplete UTF-8 multibyte sequence" at the
    /// tail of the byte array. UTF-8 represents one character in up to 4 bytes:
    /// - `0xxxxxxx`                                : 1 byte
    /// - `110xxxxx 10xxxxxx`                       : 2 bytes
    /// - `1110xxxx 10xxxxxx 10xxxxxx`              : 3 bytes
    /// - `11110xxx 10xxxxxx 10xxxxxx 10xxxxxx`     : 4 bytes
    ///
    /// Walks back up to 3 bytes from the tail to find the lead byte and compares
    /// the expected byte count the lead implies against the distance from the
    /// tail. Shorter than expected means incomplete. Malformed UTF-8 errs on the
    /// safe side and returns 0 (= sends everything to the decode attempt).
    private static func incompleteUTF8SuffixLength(_ bytes: [UInt8]) -> Int {
        let count = bytes.count
        for back in 1 ... 3 {
            guard back <= count else { return 0 }
            let byte = bytes[count - back]
            if byte & 0xC0 == 0x80 { continue }
            let expected: Int
            if byte & 0x80 == 0 {
                expected = 1
            } else if byte & 0xE0 == 0xC0 {
                expected = 2
            } else if byte & 0xF0 == 0xE0 {
                expected = 3
            } else if byte & 0xF8 == 0xF0 {
                expected = 4
            } else {
                return 0
            }
            return back < expected ? back : 0
        }
        return 0
    }
}

/// Wrapper that initializes `pid_t` to nil and is written only after spawn
/// completes. `withTaskCancellationHandler`'s `onCancel` closure can run before
/// the body (= cancellation arrives before spawn), so this is needed to avoid
/// calling killpg with no pid yet and sending SIGTERM to -1 / ourselves.
private final class AtomicPid: @unchecked Sendable {
    private var value: pid_t?
    private let lock = NSLock()

    init() {
        value = nil
    }

    func get() -> pid_t? {
        lock.lock(); defer { lock.unlock() }
        return value
    }

    func set(_ pid: pid_t) {
        lock.lock(); defer { lock.unlock() }
        value = pid
    }
}

/// State machine that atomically manages the child process lifecycle state
/// under **a single lock**. Splitting the three states reaped / killing /
/// timedOut into separate locks would create a race window where the wait task
/// sets reaped during "the timeout task reads reaped → sets timedOut", which
/// could misreport a normal exit as `timedOut: true`. Grouping
/// `tryStartTimeoutKill` / `tryStartCancelKill` / `markReaped` as atomic
/// transitions under a single lock closes the race completely.
///
/// State-transition rules:
/// - `tryStartTimeoutKill`: passes only when neither reaped nor killing
///   (= cannot become timedOut once reaped)
/// - `tryStartCancelKill`: passes only when neither reaped nor killing
/// - `markReaped`: can become reaped at any time (assumes the caller guarantees
///   waitpid succeeded)
/// - `isReaped`: used in SIGKILL escalation to prevent "reused-PID misfire"
private final class ProcessLifecycle: @unchecked Sendable {
    private let lock = NSLock()
    private var reaped = false
    private var killing = false
    private var timedOut = false
    /// Time SIGTERM was sent. `shouldEscalateToSIGKILL` uses it to judge grace
    /// period elapse. nil when SIGTERM has not been sent (not on the kill path).
    private var killStartedAt: Date?

    /// Returns true if it is OK to start a timeout-driven kill. Returns false
    /// (no-op) if already reaped / already killing via another path. The moment
    /// it returns `true`, it atomically sets `timedOut = true` (= eliminates the
    /// later-observation race).
    func tryStartTimeoutKill() -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard !reaped, !killing else { return false }
        killing = true
        timedOut = true
        killStartedAt = Date()
        return true
    }

    /// Returns true if it is OK to start a Task.cancel-driven kill. Returns
    /// false (no-op) if already reaped / already killing via another path.
    func tryStartCancelKill() -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard !reaped, !killing else { return false }
        killing = true
        killStartedAt = Date()
        return true
    }

    /// Called the moment waitpid completes. After this the pid may enter the
    /// OS's reuse pool, so a later SIGKILL must never be fired.
    func markReaped() {
        lock.lock(); defer { lock.unlock() }
        reaped = true
    }

    var isReaped: Bool {
        lock.lock(); defer { lock.unlock() }
        return reaped
    }

    var didTimeout: Bool {
        lock.lock(); defer { lock.unlock() }
        return timedOut
    }

    /// Judges whether to escalate to SIGKILL. True if `graceSec` seconds have
    /// elapsed since entering the kill path and it is not yet reaped.
    ///
    /// This function is called from the wait task's WNOHANG poll loop, and the
    /// SIGKILL right after it returns true is, **within the same wait task's
    /// loop**, immediately guaranteed to be "before the child is reaped" (=
    /// waitpid has not yet succeeded, = before the pid enters the OS's reuse
    /// pool). The old design that scheduled SIGKILL via `asyncAfter` put the
    /// `isReaped` check and the `killpg` call in separate critical sections,
    /// risking killing an unrelated process via PID-reuse TOCTOU; this design
    /// structurally eliminates that path.
    func shouldEscalateToSIGKILL(graceSec: TimeInterval) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard !reaped, let start = killStartedAt else { return false }
        return Date().timeIntervalSince(start) >= graceSec
    }
}

/// Error type thrown from `ShellHelper.run` / `runShell`. Splits cases so the
/// caller can distinguish "failed to launch the child" from "child launched but
/// reaping failed". Throwing a single `POSIXError` type would make both launch
/// and wait read as a uniform "launch failed" on the `run_command` side, losing
/// cause discrimination.
///
/// Implements `LocalizedError` to make `error.localizedDescription` a
/// meaningful string. Many existing generic catch paths (`BuiltinShellTools` /
/// `RepoService` / `SlashCommandService`) display `error.localizedDescription`,
/// and without this it would degrade to the equivalent of "The operation
/// couldn't be completed.", regressing UX.
public enum ShellHelperError: Error, LocalizedError {
    /// Pre-launch setup failure (pipe creation / spawnattr setup / posix_spawn /
    /// fcntl failure etc.). errno is a POSIX value.
    case launchFailed(code: Int32)
    /// Child launched but waitpid failed (e.g. ECHILD = already reaped).
    /// errno is a POSIX value.
    case waitFailed(code: Int32)

    public var errorDescription: String? {
        switch self {
        case let .launchFailed(code):
            return "failed to launch shell process (errno \(code): "
                + "\(String(cString: strerror(code))))"
        case let .waitFailed(code):
            return "failed to reap shell process (errno \(code): "
                + "\(String(cString: strerror(code)))). The command may "
                + "or may not have completed."
        }
    }
}

public enum ShellHelper {
    /// Quotes `value` so that zsh reads it as one literal word.
    public static func shellEscape(_ value: String) -> String {
        if value.isEmpty { return "''" }
        let safe = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_./:=-")
        // zsh expands a word that begins with `=`.
        if value.unicodeScalars.first != "=", value.unicodeScalars.allSatisfy({ safe.contains($0) }) {
            return value
        }
        // `.literal`: a quote followed by a combining mark must be escaped too.
        return "'" + value.replacingOccurrences(of: "'", with: "'\\''", options: .literal) + "'"
    }

    public struct ShellResult: Sendable {
        public let exitCode: Int32
        public let output: String
        /// When `true`, indicates the process was force-killed by sending
        /// SIGTERM/SIGKILL after `timeoutSeconds` elapsed. `exitCode` becomes the
        /// value on SIGTERM receipt (= normally 143 = 128 + 15). False if it
        /// finished without a timeout.
        public let timedOut: Bool

        public init(exitCode: Int32, output: String, timedOut: Bool = false) {
            self.exitCode = exitCode
            self.output = output
            self.timedOut = timedOut
        }
    }

    /// Result type for `runRaw` that holds raw Data output. Used by callers like
    /// `web_fetch` that need to handle non-UTF-8 (Shift_JIS / EUC-JP) or HTTP
    /// wire format / binary accurately.
    public struct ShellRawResult: Sendable {
        public let exitCode: Int32
        public let stdout: Data
        public let timedOut: Bool

        public init(exitCode: Int32, stdout: Data, timedOut: Bool = false) {
            self.exitCode = exitCode
            self.stdout = stdout
            self.timedOut = timedOut
        }
    }

    /// Grace seconds between sending SIGTERM and sending SIGKILL. Wait 3 seconds
    /// before KILL so commands that swallow SIGTERM and then clean up — like
    /// `gradlew` (JVM shutdown hook) or `npm` (post-uninstall) — can exit
    /// cleanly.
    private static let killGracePeriodSec: UInt64 = 3

    /// Spawns the child process **as the leader of a new process group**.
    /// `Foundation.Process` exposes no API to `setpgid` after spawn, so for
    /// commands like `gradlew` (JVM forks many child processes) / `npm` (forks
    /// build scripts), even SIGKILLing the parent zsh would orphan the
    /// descendants and they keep holding resources. Creating a new PG via
    /// `posix_spawn` + `POSIX_SPAWN_SETPGROUP` lets us kill descendants together
    /// with `killpg(pid, SIG)`.
    ///
    /// `Task.cancel` propagation also goes through the same TERM→KILL path. This
    /// avoids shell commands running on in the background after a turn is
    /// cancelled.
    public static func run(
        executable: String,
        arguments: [String],
        workingDirectory: URL? = nil,
        environment: [String: String]? = nil,
        standardInput: Data? = nil,
        timeoutSeconds: Int? = nil,
        onOutput: (@Sendable (String) -> Void)? = nil
    ) async throws -> ShellResult {
        // run() is a thin wrapper over `runRaw`. Consolidating the delicate
        // spawn / pipe / waitpid / cancellation paths into a single impl
        // (`runRaw`) structurally prevents the accident of "forgetting to apply
        // the same patch to both" when touching ShellHelper's subprocess
        // management in the future.
        //
        // Responsibilities specific to run():
        // - incrementally decode UTF-8 via a carry buffer in the chunk callback
        //   (to avoid splitting multi-byte chars at 4KB boundaries)
        // - fix `replaceEnvironment: false` for compatibility with existing
        //   callers (= original behavior of inheriting the parent env)
        // - return final stdout as a String accumulated from decoded chunks
        //   (= unlike decoding `runRaw`'s raw Data all at once at the end, this
        //    keeps the old behavior of skipping chunks with invalid UTF-8
        //    sequences)
        //
        // Implementation note: `accumulateRawOutput: false` suppresses raw Data
        // accumulation on the runRaw side. run() only needs the single decoded
        // String stream, so even if stdout reaches tens of MB on long build logs
        // (gradlew / npm), there is no **double buffering** of raw + string.
        let utf8Decoder = UTF8ChunkDecoder()
        let stringBuffer = Locked<String>("")
        let raw = try await runRaw(
            executable: executable,
            arguments: arguments,
            workingDirectory: workingDirectory,
            environment: environment,
            replaceEnvironment: false,
            standardInput: standardInput,
            timeoutSeconds: timeoutSeconds,
            accumulateRawOutput: false,
            onOutput: { chunk in
                if let text = utf8Decoder.processChunk(chunk), !text.isEmpty {
                    stringBuffer.mutate { $0 += text }
                    onOutput?(text)
                }
            }
        )
        // Flush the final carry after EOF. It should be empty if the child
        // emitted a clean EOF, but on abnormal exit / SIGKILL paths an
        // incomplete sequence can remain.
        if let text = utf8Decoder.flushFinal(), !text.isEmpty {
            stringBuffer.mutate { $0 += text }
            onOutput?(text)
        }
        return ShellResult(
            exitCode: raw.exitCode,
            output: stringBuffer.value,
            timedOut: raw.timedOut
        )
    }

    /// `runShell`'s default timeout is 30 minutes. A safety valve common to all
    /// callers that cuts off hung commands (waiting on auth / git endlessly
    /// trying to acquire a lock / a stuck gradle wrapper, etc.). For cases that
    /// explicitly need longer (= cloning a large repository, etc.), the caller
    /// overrides `timeoutSeconds`. Passing `nil` makes it fully unbounded, but
    /// avoid it whenever possible.
    public static let runShellDefaultTimeoutSec = 1800

    /// Subprocess launcher supporting raw Data output + full environment-variable
    /// replacement. Built on `run()`'s logic but changing:
    /// - accumulate stdout as `Data` instead of `String` (correct for non-UTF-8
    ///   / binary)
    /// - `replaceEnvironment: true` **fully cuts off** inheritance of
    ///   `ProcessInfo.processInfo.environment` (essential to prevent web_fetch's
    ///   `--proxy` / netrc bypass)
    /// - `onOutput` receives a `Data` chunk (to truly count raw bytes)
    /// - `accumulateRawOutput: false` can suppress raw Data accumulation (avoids
    ///   double buffering for cases like run() that only need the chunk callback)
    /// - `maxStdoutBytes` can specify an accumulation cap; bytes over it are not
    ///   appended to the buffer (still passed to the chunk callback). Passing
    ///   `cap == 0` skips all chunks, but use `accumulateRawOutput: false`
    ///   instead in that case (intent is clearer and the hot path is shorter).
    ///
    /// Does not change the existing `run()` API. The code duplication is
    /// intentional: the policy is to not break the existing impl, to avoid
    /// disturbing the delicate process group / lifecycle / cancellation / EINTR
    /// paths.
    public static func runRaw(
        executable: String,
        arguments: [String],
        workingDirectory: URL? = nil,
        environment: [String: String]? = nil,
        replaceEnvironment: Bool = false,
        standardInput: Data? = nil,
        timeoutSeconds: Int? = nil,
        accumulateRawOutput: Bool = true,
        maxStdoutBytes: Int? = nil,
        onOutput: (@Sendable (Data) -> Void)? = nil
    ) async throws -> ShellRawResult {
        signal(SIGPIPE, SIG_IGN)

        let outputBuffer = Locked<Data>(Data())
        let lifecycle = ProcessLifecycle()
        let pidHolder = AtomicPid()

        var outFDs: [Int32] = [-1, -1]
        guard outFDs.withUnsafeMutableBufferPointer({ pipe($0.baseAddress) }) == 0 else {
            throw ShellHelperError.launchFailed(code: errno)
        }
        let stdinFDs: [Int32]?
        if standardInput != nil {
            var stdinPipe: [Int32] = [-1, -1]
            guard stdinPipe.withUnsafeMutableBufferPointer({ pipe($0.baseAddress) }) == 0 else {
                let savedErrno = errno
                close(outFDs[0]); close(outFDs[1])
                throw ShellHelperError.launchFailed(code: savedErrno)
            }
            stdinFDs = stdinPipe
        } else {
            stdinFDs = nil
        }

        var attr: posix_spawnattr_t?
        let attrInitRet = posix_spawnattr_init(&attr)
        guard attrInitRet == 0 else {
            close(outFDs[0]); close(outFDs[1])
            if let stdinPipe = stdinFDs { close(stdinPipe[0]); close(stdinPipe[1]) }
            throw ShellHelperError.launchFailed(code: attrInitRet)
        }
        defer { posix_spawnattr_destroy(&attr) }
        let spawnFlags = Int16(POSIX_SPAWN_SETPGROUP)
        let setflagsRet = posix_spawnattr_setflags(&attr, spawnFlags)
        let setpgroupRet = posix_spawnattr_setpgroup(&attr, 0)
        if setflagsRet != 0 || setpgroupRet != 0 {
            close(outFDs[0]); close(outFDs[1])
            if let stdinPipe = stdinFDs { close(stdinPipe[0]); close(stdinPipe[1]) }
            let code = setflagsRet != 0 ? setflagsRet : setpgroupRet
            throw ShellHelperError.launchFailed(code: code)
        }

        var faActions: posix_spawn_file_actions_t?
        let faInitRet = posix_spawn_file_actions_init(&faActions)
        guard faInitRet == 0 else {
            close(outFDs[0]); close(outFDs[1])
            if let stdinPipe = stdinFDs { close(stdinPipe[0]); close(stdinPipe[1]) }
            throw ShellHelperError.launchFailed(code: faInitRet)
        }
        defer { posix_spawn_file_actions_destroy(&faActions) }

        let fileActionResults: [Int32] = [
            posix_spawn_file_actions_adddup2(&faActions, outFDs[1], STDOUT_FILENO),
            posix_spawn_file_actions_adddup2(&faActions, outFDs[1], STDERR_FILENO),
            posix_spawn_file_actions_addclose(&faActions, outFDs[0]),
            posix_spawn_file_actions_addclose(&faActions, outFDs[1])
        ]
        var stdinFileActionResults: [Int32] = []
        if let stdinPipe = stdinFDs {
            stdinFileActionResults = [
                posix_spawn_file_actions_adddup2(&faActions, stdinPipe[0], STDIN_FILENO),
                posix_spawn_file_actions_addclose(&faActions, stdinPipe[0]),
                posix_spawn_file_actions_addclose(&faActions, stdinPipe[1])
            ]
        }
        var chdirResult: Int32 = 0
        if let workingDir = workingDirectory {
            chdirResult = posix_spawn_file_actions_addchdir_np(&faActions, workingDir.path)
        }
        let firstFailure = (fileActionResults + stdinFileActionResults + [chdirResult])
            .first { $0 != 0 }
        if let failedCode = firstFailure {
            close(outFDs[0]); close(outFDs[1])
            if let stdinPipe = stdinFDs { close(stdinPipe[0]); close(stdinPipe[1]) }
            throw ShellHelperError.launchFailed(code: failedCode)
        }

        let cArgs: [UnsafeMutablePointer<CChar>?] = ([executable] + arguments).map { strdup($0) }
        defer { for ptr in cArgs {
            if let ptr { free(ptr) }
        } }

        // **Environment-build branch**: when replaceEnvironment=true, inherit
        // nothing from the parent process env and pass only `environment` as
        // envp. Used when wanting to cut off all external influence such as
        // proxy / SSL_CERT_FILE / HOME, like `web_fetch`.
        let mergedEnv: [String: String] = {
            if replaceEnvironment {
                return environment ?? [:]
            }
            if let environment {
                var merged = ProcessInfo.processInfo.environment
                for (key, value) in environment {
                    merged[key] = value
                }
                return merged
            }
            return ProcessInfo.processInfo.environment
        }()
        let cEnv: [UnsafeMutablePointer<CChar>?] = mergedEnv.map { key, value in
            strdup("\(key)=\(value)")
        }
        defer { for ptr in cEnv {
            if let ptr { free(ptr) }
        } }

        let argvArray: [UnsafeMutablePointer<CChar>?] = cArgs + [nil]
        let envpArray: [UnsafeMutablePointer<CChar>?] = cEnv + [nil]
        var pid: pid_t = 0
        let spawnRet = argvArray.withUnsafeBufferPointer { argvBuf in
            envpArray.withUnsafeBufferPointer { envpBuf in
                posix_spawn(
                    &pid, executable, &faActions, &attr,
                    UnsafeMutablePointer(mutating: argvBuf.baseAddress),
                    UnsafeMutablePointer(mutating: envpBuf.baseAddress)
                )
            }
        }
        if spawnRet != 0 {
            close(outFDs[0]); close(outFDs[1])
            if let stdinPipe = stdinFDs { close(stdinPipe[0]); close(stdinPipe[1]) }
            throw ShellHelperError.launchFailed(code: spawnRet)
        }
        pidHolder.set(pid)

        close(outFDs[1])
        if let stdinPipe = stdinFDs { close(stdinPipe[0]) }
        let outReadFD = outFDs[0]
        let stdinWriteFD = stdinFDs?[1]

        let currentFlags = fcntl(outReadFD, F_GETFL)
        if currentFlags < 0 || fcntl(outReadFD, F_SETFL, currentFlags | O_NONBLOCK) < 0 {
            let savedErrno = errno
            _ = killpg(pid, SIGKILL)
            close(outReadFD)
            if let writeFD = stdinWriteFD { close(writeFD) }
            var status: Int32 = 0
            while true {
                let waitResult = waitpid(pid, &status, 0)
                if waitResult == -1, errno == EINTR { continue }
                break
            }
            throw ShellHelperError.launchFailed(code: savedErrno)
        }

        let killProcessGroup: @Sendable () -> Void = {
            guard let pid = pidHolder.get() else { return }
            _ = killpg(pid, SIGTERM)
        }

        let timeoutTask: Task<Void, Never>? = timeoutSeconds.flatMap { secs in
            guard secs > 0 else { return nil }
            let nanos = UInt64(secs) * 1_000_000_000
            return Task<Void, Never>.detached {
                try? await Task.sleep(nanoseconds: nanos)
                if Task.isCancelled { return }
                guard lifecycle.tryStartTimeoutKill() else { return }
                killProcessGroup()
            }
        }

        if let data = standardInput, let writeFD = stdinWriteFD {
            DispatchQueue.global(qos: .utility).async {
                _ = data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) -> Int in
                    guard let base = raw.baseAddress else { return 0 }
                    var remaining = data.count
                    var ptr = base
                    while remaining > 0 {
                        let written = write(writeFD, ptr, remaining)
                        if written < 0 {
                            if errno == EINTR { continue }
                            break
                        }
                        if written == 0 { break }
                        remaining -= written
                        ptr = ptr.advanced(by: written)
                    }
                    return data.count - remaining
                }
                close(writeFD)
            }
        }

        // raw Data accumulator: does **not** UTF-8 decode. Passes chunks to the
        // callback as Data. Premise for web_fetch, which judges the size cap by
        // raw byte count.
        //
        // With `accumulateRawOutput: false`, skip appending to outputBuffer
        // entirely; with `maxStdoutBytes` set, skip only the append after the
        // cap is reached (all chunks are still passed to the chunk callback, so
        // event-driven cancel is preserved).
        let shouldAccumulate = accumulateRawOutput
        let cap = maxStdoutBytes
        let readerTask = Task<Void, Never>.detached {
            let bufSize = 4096
            var buf = [UInt8](repeating: 0, count: bufSize)
            while true {
                let bytesRead = buf.withUnsafeMutableBufferPointer { ptr -> Int in
                    Darwin.read(outReadFD, ptr.baseAddress, bufSize)
                }
                if bytesRead > 0 {
                    let chunk = Data(buf[0 ..< bytesRead])
                    if shouldAccumulate {
                        if let cap {
                            outputBuffer.mutate { current in
                                if current.count >= cap { return }
                                let room = cap - current.count
                                if chunk.count <= room {
                                    current.append(chunk)
                                } else {
                                    current.append(chunk.prefix(room))
                                }
                            }
                        } else {
                            outputBuffer.mutate { $0.append(chunk) }
                        }
                    }
                    onOutput?(chunk)
                    continue
                }
                if bytesRead == 0 { break }
                if errno == EAGAIN || errno == EWOULDBLOCK {
                    if Task.isCancelled { break }
                    try? await Task.sleep(nanoseconds: 50_000_000)
                    continue
                }
                if errno == EINTR { continue }
                break
            }
            close(outReadFD)
        }

        let childPid = pid
        enum WaitOutcome {
            case success(Int32)
            case failed(Int32)
        }
        let waitOutcome: WaitOutcome = await withTaskCancellationHandler {
            await Task<WaitOutcome, Never>.detached(priority: .utility) {
                var status: Int32 = 0
                var failedErrno: Int32 = 0
                while true {
                    let waitResult = waitpid(childPid, &status, WNOHANG)
                    if waitResult == -1 {
                        if errno == EINTR { continue }
                        failedErrno = errno
                        break
                    }
                    if waitResult > 0 {
                        if (status & 0xFF) == 0x7F {
                            try? await Task.sleep(nanoseconds: 50_000_000)
                            continue
                        }
                        break
                    }
                    if let pid = pidHolder.get(),
                       lifecycle.shouldEscalateToSIGKILL(graceSec: TimeInterval(killGracePeriodSec)) {
                        _ = killpg(pid, SIGKILL)
                    }
                    try? await Task.sleep(nanoseconds: 50_000_000)
                }
                lifecycle.markReaped()
                if failedErrno != 0 {
                    return .failed(failedErrno)
                }
                let code: Int32
                if (status & 0x7F) == 0 {
                    code = (status >> 8) & 0xFF
                } else {
                    code = 128 + (status & 0x7F)
                }
                return .success(code)
            }.value
        } onCancel: {
            guard lifecycle.tryStartCancelKill() else { return }
            killProcessGroup()
        }

        let readerJoinDeadlineNs: UInt64 = 5_000_000_000
        let joinResult = await withTaskGroup(of: Bool.self, returning: Bool.self) { group in
            group.addTask { await readerTask.value; return true }
            group.addTask {
                try? await Task.sleep(nanoseconds: readerJoinDeadlineNs)
                return false
            }
            let first = await group.next() ?? false
            group.cancelAll()
            return first
        }
        if !joinResult {
            readerTask.cancel()
        }
        timeoutTask?.cancel()

        switch waitOutcome {
        case let .success(code):
            return ShellRawResult(
                exitCode: code,
                stdout: outputBuffer.value,
                timedOut: lifecycle.didTimeout
            )
        case let .failed(errnoVal):
            throw ShellHelperError.waitFailed(code: errnoVal)
        }
    }

    public static func runShell(
        command: String,
        workingDirectory: URL? = nil,
        environment: [String: String]? = nil,
        timeoutSeconds: Int? = runShellDefaultTimeoutSec,
        onOutput: (@Sendable (String) -> Void)? = nil
    ) async throws -> ShellResult {
        try await run(
            executable: "/bin/zsh",
            arguments: ["-l", "-c", command],
            workingDirectory: workingDirectory,
            environment: environment,
            timeoutSeconds: timeoutSeconds,
            onOutput: onOutput
        )
    }
}
