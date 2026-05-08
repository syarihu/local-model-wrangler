import Darwin
import Foundation

/// `Data` chunk を受け取って UTF-8 文字列を漸進的にデコードするヘルパ。
/// 4KB chunk 境界で日本語 (3 byte) や絵文字 (4 byte) のシーケンスが切れた時、
/// 単純に `String(bytes:..., encoding: .utf8)` を呼ぶと chunk 全体が落ちるため、
/// 末尾の不完全シーケンスを次 chunk まで持ち越す carry buffer を抱える。
///
/// `ShellHelper.run` の per-chunk `onOutput` callback で使う。`runRaw` は
/// 生バイトをそのまま渡すので decoder 不要。
///
/// 並行性: `runRaw` の reader Task が呼ぶ `onOutput` callback (=`@Sendable`) から
/// アクセスされるため、本クラスも `@unchecked Sendable` にして内部 NSLock で
/// 全 mutation を保護する。実態としては reader Task 1 本のシリアル処理だが、
/// 型レベルの sendability 契約を満たすために lock は必要。
private final class UTF8ChunkDecoder: @unchecked Sendable {
    private let lock = NSLock()
    private var carry: [UInt8] = []

    /// 来た chunk を carry に追加し、末尾の不完全シーケンスを除いた decodable
    /// 部分を文字列化して返す。decode 失敗時は U+FFFD で置換した lossy 結果を
    /// 返し、carry は **必ず** prefix 分を drop する。
    ///
    /// 旧実装は decode 失敗時に nil を返しつつ carry を縮めず、その結果:
    ///   - 1 バイト壊れた瞬間に以後の stdout が丸ごと欠落
    ///   - 次 chunk が来るたびに carry が伸び続けてメモリ膨張
    /// という退行を抱えていた。`String(decoding:as:)` は invalid UTF-8 を
    /// U+FFFD に置換しつつ常に成功するので、carry を確実に drain しながら
    /// 「decoded text」を返せる。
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

    /// EOF 時に呼ぶ。carry に残ったバイトを最善努力で decode して返す。
    /// 不完全シーケンスは U+FFFD に置換される (`String(decoding:as:)` は失敗しない)。
    func flushFinal() -> String? {
        lock.lock(); defer { lock.unlock() }
        guard !carry.isEmpty else { return nil }
        let text = String(decoding: carry, as: UTF8.self)
        carry.removeAll()
        return text.isEmpty ? nil : text
    }

    /// バイト列の末尾にある「不完全な UTF-8 多バイトシーケンス」の長さを返す。
    /// UTF-8 は 1 文字を最大 4 byte で表す:
    /// - `0xxxxxxx`                                : 1 byte
    /// - `110xxxxx 10xxxxxx`                       : 2 bytes
    /// - `1110xxxx 10xxxxxx 10xxxxxx`              : 3 bytes
    /// - `11110xxx 10xxxxxx 10xxxxxx 10xxxxxx`     : 4 bytes
    ///
    /// 末尾から最大 3 byte 戻って lead byte を探し、lead が示す期待 byte 数と
    /// 末尾からの距離を比較。期待数より短ければ不完全。malformed UTF-8 は安全側に
    /// 倒して 0 を返す (= 全部 decode 試行に回す)。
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

/// `pid_t` を nil で初期化して spawn 完了後にだけ書き込めるラッパー。
/// `withTaskCancellationHandler` の `onCancel` クロージャは body より先に
/// 走りうる (= spawn 前にキャンセルが届くケース) ので、pid 未取得状態で
/// killpg を呼んで -1 / 自分自身に SIGTERM を送らないために必要。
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

/// 子プロセスのライフサイクル状態を **1 つのロック** で原子的に管理する
/// state machine。reaped / killing / timedOut の 3 状態を別ロックに分けると
/// 「timeout task が reaped を読む → timedOut を立てる」の間に wait task が
/// reaped を立てる race window が生じ、正常終了を `timedOut: true` と誤報
/// しうる。1 つのロック下にまとめて `tryStartTimeoutKill` /
/// `tryStartCancelKill` / `markReaped` を atomic transition にすることで
/// race を完全に閉じる。
///
/// 状態遷移の許可規則:
/// - `tryStartTimeoutKill`: reaped でも killing でもないときだけ通る
///   (= reap 済みなら timedOut にできない)
/// - `tryStartCancelKill`: reaped でも killing でもないときだけ通る
/// - `markReaped`: いつでも reaped にできる (= waitpid が真であることを
///   呼び出し側が保証している前提)
/// - `isReaped`: SIGKILL escalation で「再利用 PID 誤爆」を防ぐ判定に使う
private final class ProcessLifecycle: @unchecked Sendable {
    private let lock = NSLock()
    private var reaped = false
    private var killing = false
    private var timedOut = false
    /// SIGTERM を送った時刻。`shouldEscalateToSIGKILL` が grace period 経過
    /// 判定に使う。SIGTERM を送ってない (kill 経路に入ってない) ときは nil。
    private var killStartedAt: Date?

    /// timeout 起因の kill を開始してよいなら true を返す。reap 済み / 既に
    /// 別経路で kill 中なら false で no-op。`true` を返す瞬間に
    /// `timedOut = true` を atomic に設定する (= 後で観測する race を排除)。
    func tryStartTimeoutKill() -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard !reaped, !killing else { return false }
        killing = true
        timedOut = true
        killStartedAt = Date()
        return true
    }

    /// Task.cancel 起因の kill を開始してよいなら true を返す。reap 済み /
    /// 既に別経路で kill 中なら false で no-op。
    func tryStartCancelKill() -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard !reaped, !killing else { return false }
        killing = true
        killStartedAt = Date()
        return true
    }

    /// waitpid が完了した瞬間に呼ぶ。以降 pid は OS の再利用枠に入りうる
    /// ので、後発の SIGKILL を絶対に発射してはいけない。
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

    /// SIGKILL に escalate すべきか判定する。kill 経路に入ってから
    /// `graceSec` 秒経過していて、まだ reap されてないなら true。
    ///
    /// この関数は wait task の WNOHANG poll loop から呼ばれ、true を返した
    /// 直後の SIGKILL は **同じ wait task の loop 内で** 即時に「子は reap
    /// 前」を保証している (= まだ waitpid が成功してない、= pid は OS の
    /// 再利用枠に入る前)。`asyncAfter` で SIGKILL を予約する旧設計は
    /// `isReaped` 判定と `killpg` 呼び出しが別 critical section になって
    /// PID 再利用 TOCTOU で無関係プロセスを誤爆殺すリスクがあったが、
    /// この設計はその経路を構造的に排除する。
    func shouldEscalateToSIGKILL(graceSec: TimeInterval) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard !reaped, let start = killStartedAt else { return false }
        return Date().timeIntervalSince(start) >= graceSec
    }
}

/// `ShellHelper.run` / `runShell` から throw されるエラー型。「子の起動に
/// 失敗した」と「子は起動したが reaping で失敗した」を呼び出し側で区別
/// できるよう case を分ける。`POSIXError` 単一型で投げると `run_command`
/// 側で launch / wait の両方が「launch failed」と一律エラー文言になり、
/// 原因切り分けが効かない。
///
/// `LocalizedError` を実装して `error.localizedDescription` を意味のある
/// 文字列にする。既存の generic catch 経路 (`BuiltinShellTools` /
/// `RepoService` / `SlashCommandService`) で `error.localizedDescription`
/// を表示する箇所が多く、未実装だと「The operation couldn't be
/// completed.」相当に落ちて UX が後退する。
enum ShellHelperError: Error, LocalizedError {
    /// 起動前のセットアップ失敗 (pipe 作成失敗 / spawnattr 設定失敗 /
    /// posix_spawn 失敗 / fcntl 失敗など)。errno は POSIX 値。
    case launchFailed(code: Int32)
    /// 子は起動したが waitpid が失敗した (例: ECHILD = 既に reap された)。
    /// errno は POSIX 値。
    case waitFailed(code: Int32)

    var errorDescription: String? {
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

enum ShellHelper {
    struct ShellResult {
        let exitCode: Int32
        let output: String
        /// `true` のとき、`timeoutSeconds` 経過で SIGTERM/SIGKILL を送って
        /// プロセスを強制終了したことを示す。`exitCode` は SIGTERM 受信時の
        /// 値 (= 通常 143 = 128 + 15) になる。timeout なしで終わった場合は false。
        let timedOut: Bool

        init(exitCode: Int32, output: String, timedOut: Bool = false) {
            self.exitCode = exitCode
            self.output = output
            self.timedOut = timedOut
        }
    }

    /// Raw Data 出力を保持する `runRaw` 用の結果型。`web_fetch` のように
    /// 非 UTF-8 (Shift_JIS / EUC-JP) や HTTP wire format / バイナリを正確に
    /// 扱う必要がある呼び出し側で使う。
    struct ShellRawResult {
        let exitCode: Int32
        let stdout: Data
        let timedOut: Bool

        init(exitCode: Int32, stdout: Data, timedOut: Bool = false) {
            self.exitCode = exitCode
            self.stdout = stdout
            self.timedOut = timedOut
        }
    }

    /// SIGTERM 送信後に SIGKILL を送るまでの猶予秒数。`gradlew` (JVM shutdown
    /// hook) や `npm` (post-uninstall) のように SIGTERM を握り潰してから後始末
    /// する系コマンドが綺麗に終われるよう、3 秒待ってから KILL する。
    private static let killGracePeriodSec: UInt64 = 3

    /// 子プロセスを **新しい process group のリーダーとして** spawn する。
    /// `Foundation.Process` は spawn 後に `setpgid` する API を一切公開して
    /// いないため、`gradlew` (JVM が子プロセスを多数 fork) / `npm` (build
    /// script を fork) のようなコマンドで親 zsh を SIGKILL しても子孫が
    /// 孤児化して resource を握り続ける。`posix_spawn` +
    /// `POSIX_SPAWN_SETPGROUP` で新規 PG を作って起動することで、
    /// `killpg(pid, SIG)` で子孫まとめて殺せる。
    ///
    /// `Task.cancel` が伝播した時も同じ TERM→KILL 経路を通る。turn を
    /// cancel した時に shell コマンドが裏で走り続ける挙動を避ける。
    static func run(
        executable: String,
        arguments: [String],
        workingDirectory: URL? = nil,
        environment: [String: String]? = nil,
        standardInput: Data? = nil,
        timeoutSeconds: Int? = nil,
        onOutput: (@Sendable (String) -> Void)? = nil
    ) async throws -> ShellResult {
        // run() は `runRaw` の thin wrapper。spawn / pipe / waitpid /
        // cancellation の繊細な経路は単一実装 (`runRaw`) に集約することで、
        // 将来 ShellHelper の subprocess 管理に手を入れる時に「両方に同じ
        // パッチを当て忘れる」事故を構造的に防ぐ。
        //
        // run() 固有の責務:
        // - chunk callback で UTF-8 を carry buffer 経由で漸進 decode
        //   (4KB 境界で multi-byte 文字を分断しないため)
        // - 既存 caller との互換のため `replaceEnvironment: false` 固定
        //   (= 親 env を継承する元の挙動)
        // - 最終 stdout は decoded chunk を accumulate した String で返す
        //   (= `runRaw` の raw Data を最後にまとめて decode する場合と違い、
        //    invalid UTF-8 sequence を含む chunk をスキップする旧挙動を維持)
        //
        // 実装ノート: `accumulateRawOutput: false` で runRaw 側の raw Data
        // 累積を抑える。run() は decoded String 1 系統で十分なので、長時間
        // ビルドログ (gradlew / npm) で stdout が数十 MB になっても raw +
        // string の **2 重 buffering** が発生しない。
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
        // EOF 後の最終 carry を flush。子が綺麗に EOF を出せていれば空のはずだが、
        // 異常終了 / SIGKILL 経路では不完全シーケンスが残ることがある。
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

    /// `runShell` の default timeout は 30 分。hung コマンド (auth 待ち /
    /// 永遠にロック取得を試みる git / 詰まった gradle wrapper など) を全
    /// caller 共通で打ち切る安全弁。明示的に長く要るケース (= 大規模
    /// リポジトリの clone 等) では呼び出し側で `timeoutSeconds` を上書き
    /// する。`nil` を渡すと完全無制限になるが、極力使わない。
    static let runShellDefaultTimeoutSec = 1800

    /// raw Data 出力 + 完全環境変数置換に対応した subprocess 起動ランチャ。
    /// `run()` のロジックを土台にしつつ以下を変える:
    /// - stdout を `String` ではなく `Data` で蓄積 (非 UTF-8 / バイナリ正対応)
    /// - `replaceEnvironment: true` で `ProcessInfo.processInfo.environment` の
    ///   継承を**完全に断つ** (web_fetch の `--proxy` / netrc 迂回防止に必須)
    /// - `onOutput` が `Data` chunk を受け取る (生バイト数を真に数えるため)
    /// - `accumulateRawOutput: false` で raw Data 累積を抑制できる (run() のように
    ///   chunk callback だけで足りるケースで二重 buffering を避ける)
    /// - `maxStdoutBytes` で蓄積上限 (cap) を指定でき、超過バイトは buffer に
    ///   append しない (chunk callback には引き続き渡す)。`cap == 0` を渡すと
    ///   全 chunk が skip されるが、それは `accumulateRawOutput: false` の方を
    ///   使うべき (意図が明確で hot path も短くなる)。
    ///
    /// 既存の `run()` API は変えない。code duplication は意図的だが、process
    /// group / lifecycle / cancellation / EINTR の繊細な経路を冒さないために
    /// 既存実装を壊さない方針を採っている。
    static func runRaw(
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

        // **環境構築の分岐**: replaceEnvironment=true の場合、親プロセス環境を
        // 一切継承せず `environment` だけを envp として渡す。`web_fetch` のように
        // proxy / SSL_CERT_FILE / HOME などの外部影響をすべて断ちたいときに使う。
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

        // raw Data accumulator: UTF-8 decode を**しない**。chunk callback も
        // Data のまま渡す。生バイト数で size cap 判定する web_fetch の前提。
        //
        // `accumulateRawOutput: false` の場合は outputBuffer への append を
        // 完全に skip し、`maxStdoutBytes` が設定されている場合は cap 到達後の
        // append だけ skip する (chunk callback には引き続き全 chunk を渡すので
        // event-driven cancel は維持される)。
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

    static func runShell(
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
