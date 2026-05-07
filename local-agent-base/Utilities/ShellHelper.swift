import Darwin
import Foundation

final class OutputBuffer: @unchecked Sendable {
    private var buffer = ""
    private let lock = NSLock()

    func append(_ text: String) {
        lock.lock()
        buffer += text
        lock.unlock()
    }

    var value: String {
        lock.lock()
        defer { lock.unlock() }
        return buffer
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

    /// raw Data 出力を蓄積する `OutputBuffer` の Data 版。`@unchecked Sendable`
    /// は内部の NSLock で全 mutation を保護していることで満たす。
    private final class RawDataBuffer: @unchecked Sendable {
        private var buffer = Data()
        private let lock = NSLock()
        func append(_ chunk: Data) {
            lock.lock(); buffer.append(chunk); lock.unlock()
        }

        var value: Data {
            lock.lock(); defer { lock.unlock() }
            return buffer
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
        // SIGPIPE 保護: 子プロセスが死んだ直後に親側 stdin writer が `write`
        // を続けると SIGPIPE が飛んでくる。SwiftUI/Foundation アプリは通常
        // SIG_IGN だが、明示的に保護してプロセス全体クラッシュを防ぐ。
        // idempotent なので毎回呼んでよい。
        signal(SIGPIPE, SIG_IGN)

        let outputBuffer = OutputBuffer()
        // 子プロセスのライフサイクル状態を 1 つのロックで原子的に管理する。
        // reaped / killing / timedOut を別ロックに分けると「reaped を読む →
        // timedOut を立てる」の間に wait task が reaped を立てる race window
        // が生じ、正常終了を `timedOut: true` と誤報しうる。
        // `tryStartTimeoutKill` / `tryStartCancelKill` / `markReaped` を
        // atomic transition にすることで「reap 済みなら timedOut にできない」
        // をコード上で保証する。
        let lifecycle = ProcessLifecycle()
        let pidHolder = AtomicPid()

        // パイプ作成。stdout/stderr は merged (= 同じ pipe write end に dup2)。
        var outFDs: [Int32] = [-1, -1]
        guard outFDs.withUnsafeMutableBufferPointer({ pipe($0.baseAddress) }) == 0 else {
            throw ShellHelperError.launchFailed(code: errno)
        }
        let stdinFDs: [Int32]?
        if standardInput != nil {
            var sp: [Int32] = [-1, -1]
            guard sp.withUnsafeMutableBufferPointer({ pipe($0.baseAddress) }) == 0 else {
                let savedErrno = errno
                close(outFDs[0]); close(outFDs[1])
                throw ShellHelperError.launchFailed(code: savedErrno)
            }
            stdinFDs = sp
        } else {
            stdinFDs = nil
        }

        // posix_spawn 属性: SETPGROUP フラグ + group=0 で「子は新規 PG の
        // リーダー (PGID == child pid) になる」設定。これで親 (このアプリ
        // 自身) の PG を巻き込まずに子孫だけ kill できる。
        // **重要 (High-2 指摘)**: setflags / setpgroup の戻り値を必ずチェック
        // すること。失敗時に SETPGROUP が効かないまま spawn が成功すると、
        // 子は親 (このアプリ) と同じ PG に入り、`killpg(pid, SIG)` が **アプリ
        // 全体を巻き込んで殺す** 致命的な経路になる。失敗を検知したら spawn
        // 前に必ず throw して FD/attr もクリーンアップする。
        var attr: posix_spawnattr_t?
        let attrInitRet = posix_spawnattr_init(&attr)
        guard attrInitRet == 0 else {
            close(outFDs[0]); close(outFDs[1])
            if let sp = stdinFDs { close(sp[0]); close(sp[1]) }
            throw ShellHelperError.launchFailed(code: attrInitRet)
        }
        defer { posix_spawnattr_destroy(&attr) }
        let spawnFlags = Int16(POSIX_SPAWN_SETPGROUP)
        let setflagsRet = posix_spawnattr_setflags(&attr, spawnFlags)
        let setpgroupRet = posix_spawnattr_setpgroup(&attr, 0)
        if setflagsRet != 0 || setpgroupRet != 0 {
            close(outFDs[0]); close(outFDs[1])
            if let sp = stdinFDs { close(sp[0]); close(sp[1]) }
            let code = setflagsRet != 0 ? setflagsRet : setpgroupRet
            throw ShellHelperError.launchFailed(code: code)
        }

        // file_actions: stdout/stderr を outFDs[1] に dup2、stdin が要れば
        // stdinFDs[0] を dup2、それぞれの parent end を child では close する
        // (リーク防止)。
        var fa: posix_spawn_file_actions_t?
        let faInitRet = posix_spawn_file_actions_init(&fa)
        guard faInitRet == 0 else {
            close(outFDs[0]); close(outFDs[1])
            if let sp = stdinFDs { close(sp[0]); close(sp[1]) }
            throw ShellHelperError.launchFailed(code: faInitRet)
        }
        defer { posix_spawn_file_actions_destroy(&fa) }

        // **戻り値を検証**: dup2 / addclose / addchdir_np が失敗すると
        // それぞれ「stdout/stderr が merge されない」「親 end が child に
        // 残って EOF が来ない」「cwd が変わらないまま別ディレクトリで
        // 実行される」といった launch 契約違反を引き起こす。全 add 失敗を
        // `ShellHelperError.launchFailed` で fail-fast する。
        let fileActionResults: [Int32] = [
            posix_spawn_file_actions_adddup2(&fa, outFDs[1], STDOUT_FILENO),
            posix_spawn_file_actions_adddup2(&fa, outFDs[1], STDERR_FILENO),
            posix_spawn_file_actions_addclose(&fa, outFDs[0]),
            posix_spawn_file_actions_addclose(&fa, outFDs[1])
        ]
        var stdinFileActionResults: [Int32] = []
        if let sp = stdinFDs {
            stdinFileActionResults = [
                posix_spawn_file_actions_adddup2(&fa, sp[0], STDIN_FILENO),
                posix_spawn_file_actions_addclose(&fa, sp[0]),
                posix_spawn_file_actions_addclose(&fa, sp[1])
            ]
        }
        var chdirResult: Int32 = 0
        if let wd = workingDirectory {
            // macOS 10.15+ で利用可。Package.swift の deployment target は
            // .macOS(.v15) なので問題なし。SDK 26.0 で deprecated 警告が
            // 付くが当面は使い続けて問題ない。
            chdirResult = posix_spawn_file_actions_addchdir_np(&fa, wd.path)
        }
        let firstFailure = (fileActionResults + stdinFileActionResults + [chdirResult])
            .first { $0 != 0 }
        if let failedCode = firstFailure {
            close(outFDs[0]); close(outFDs[1])
            if let sp = stdinFDs { close(sp[0]); close(sp[1]) }
            throw ShellHelperError.launchFailed(code: failedCode)
        }

        // argv 構築: [executable, arg1, arg2, ..., NULL]。strdup で確保した
        // ポインタは finally の defer で解放する。
        let cArgs: [UnsafeMutablePointer<CChar>?] = ([executable] + arguments).map { strdup($0) }
        defer { for p in cArgs {
            if let p { free(p) }
        } }

        // envp 構築: 既存環境を継承して `environment` で上書きしたものを
        // "KEY=VALUE" 形式の C 文字列配列にする。
        let mergedEnv: [String: String] = {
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
        defer { for p in cEnv {
            if let p { free(p) }
        } }

        // posix_spawn 呼び出し時に argv/envp 配列が解放されないよう、
        // withUnsafeBufferPointer で確保した buffer の有効寿命の中で実行する。
        // `withUnsafeBufferPointer { ... }` の戻り値だけ取って外で参照する
        // パターンは dangling pointer になる。
        let argvArray: [UnsafeMutablePointer<CChar>?] = cArgs + [nil]
        let envpArray: [UnsafeMutablePointer<CChar>?] = cEnv + [nil]
        var pid: pid_t = 0
        let spawnRet = argvArray.withUnsafeBufferPointer { argvBuf in
            envpArray.withUnsafeBufferPointer { envpBuf in
                posix_spawn(
                    &pid, executable, &fa, &attr,
                    UnsafeMutablePointer(mutating: argvBuf.baseAddress),
                    UnsafeMutablePointer(mutating: envpBuf.baseAddress)
                )
            }
        }

        if spawnRet != 0 {
            close(outFDs[0]); close(outFDs[1])
            if let sp = stdinFDs { close(sp[0]); close(sp[1]) }
            throw ShellHelperError.launchFailed(code: spawnRet)
        }
        pidHolder.set(pid)

        // 親側で child end を close。これをやらないと「child の write end
        // が parent にも残ってる」せいで read() が EOF を取れなくなる。
        close(outFDs[1])
        if let sp = stdinFDs { close(sp[0]) }
        let outReadFD = outFDs[0]
        let stdinWriteFD = stdinFDs?[1]

        // **fcntl 検証は stdin writer 起動より「前」にやる**: writer queue が
        // `write/close` する fd を失敗パスで親も同時に close すると「二重
        // close + fd 再利用 race」になる。writer を起動する前に fcntl 成否
        // を確定させ、失敗時は writer を起動しないことで親が単独で fd 所有
        // 権を持つ形にする。
        //
        // `O_NONBLOCK` 化は reader Task の cancellation に必須 (failed→reader
        // が blocking のまま orphan になる)。
        let currentFlags = fcntl(outReadFD, F_GETFL)
        if currentFlags < 0 || fcntl(outReadFD, F_SETFL, currentFlags | O_NONBLOCK) < 0 {
            let savedErrno = errno
            // 子プロセスはまだ生きてるので殺す。pid 設定済みなので killpg 可。
            _ = killpg(pid, SIGKILL)
            close(outReadFD)
            // writer はまだ起動してないので親が直接 close してよい (二重 close
            // race を完全回避)。
            if let writeFD = stdinWriteFD { close(writeFD) }
            // 同期 waitpid で zombie を必ず回収する。signal で中断された
            // ケースに備えて `EINTR` 再試行を入れる。
            var status: Int32 = 0
            while true {
                let r = waitpid(pid, &status, 0)
                if r == -1, errno == EINTR { continue }
                break
            }
            throw ShellHelperError.launchFailed(code: savedErrno)
        }

        // PG 全体に SIGTERM だけを送る。SIGKILL escalation は **wait task の
        // WNOHANG poll loop 内** でやる。
        //
        // `asyncAfter` で 3 秒後の SIGKILL を予約する旧設計は、`isReaped`
        // 判定と実際の `killpg` 呼び出しが別 critical section だったため:
        //   1. asyncAfter 起動 → `isReaped == false` を読む
        //   2. 別スレッドで wait task が `markReaped()`
        //   3. OS が pid を別プロセスへ再利用
        //   4. asyncAfter が `killpg(reused_pid, SIGKILL)` → 誤爆
        // という TOCTOU race を持っていた。
        //
        // 新実装は wait task が WNOHANG poll ループで子の状態を監視しており、
        // grace period 経過 + 未 reap を **同じループ反復内で** 確認してから
        // SIGKILL するので、SIGKILL を撃つ瞬間に「pid はまだ再利用枠に
        // 入ってない」ことが構造的に保証される。
        let killProcessGroup: @Sendable () -> Void = {
            guard let pid = pidHolder.get() else { return }
            // 負の pid → process group への signal 送信。
            _ = killpg(pid, SIGTERM)
        }

        // timeout 監視: 指定秒数経過したら timedOut の atomic transition を
        // 試行し、成功したら kill。`lifecycle.tryStartTimeoutKill` が「reaped
        // でも killing でもない」ときだけ true を返すので、誤検知 race は
        // 完全に塞がれる。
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

        // stdin: pipe write end へ background queue で書き込み + close。
        // **fcntl 検証通過後に起動** することで、失敗パスでの fd 二重 close を
        // 構造的に排除している。パイプバッファ (16〜64KB) を超える payload で
        // 同期 write がブロックしても、親 Task は read/wait に集中できる。
        if let data = standardInput, let writeFD = stdinWriteFD {
            DispatchQueue.global(qos: .utility).async {
                _ = data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) -> Int in
                    guard let base = raw.baseAddress else { return 0 }
                    var remaining = data.count
                    var ptr = base
                    while remaining > 0 {
                        let n = write(writeFD, ptr, remaining)
                        if n < 0 {
                            if errno == EINTR { continue }
                            break
                        }
                        if n == 0 { break }
                        remaining -= n
                        ptr = ptr.advanced(by: n)
                    }
                    return data.count - remaining
                }
                close(writeFD)
            }
        }

        // 出力読み取り: detached Task で read() ループ。EOF (n == 0) になるまで
        // 回す。子プロセスが exit したあと parent end は EOF を返すので、
        // ここがループから抜けたら「全出力取得済み」を意味する。
        //
        // Detached Task は親 Task の cancel が伝播しないので、
        // `Task.isCancelled` だけでは抜けられない。`O_NONBLOCK` で EAGAIN を
        // 返させて短い sleep で poll、cancel に追従できる構造にする。
        let readerTask = Task<Void, Never>.detached {
            let bufSize = 4096
            var buf = [UInt8](repeating: 0, count: bufSize)
            // 前 chunk の末尾で「不完全な UTF-8 sequence」を持ち越すための
            // carry buffer。日本語 (3 byte) や絵文字 (4 byte) は 1 文字が
            // 複数 byte で構成されるため、4KB 境界で sequence が分断される
            // と `String(bytes:..., encoding: .utf8)` が nil を返して chunk
            // 全体が落ちる。各 chunk 末尾で incomplete sequence を切り出し
            // て次 chunk に連結することで欠落を防ぐ。
            var carry: [UInt8] = []
            while true {
                let n = buf.withUnsafeMutableBufferPointer { ptr -> Int in
                    Darwin.read(outReadFD, ptr.baseAddress, bufSize)
                }
                if n > 0 {
                    var combined = carry
                    combined.append(contentsOf: buf[0 ..< n])
                    let incompleteLen = incompleteUTF8SuffixLength(combined)
                    let decodableEnd = combined.count - incompleteLen
                    if decodableEnd > 0,
                       let text = String(bytes: combined[0 ..< decodableEnd], encoding: .utf8) {
                        outputBuffer.append(text)
                        onOutput?(text)
                    }
                    carry = Array(combined[decodableEnd ..< combined.count])
                    continue
                }
                if n == 0 {
                    // EOF (= child の write end が全部 close された) なので脱出。
                    break
                }
                // n < 0
                if errno == EAGAIN || errno == EWOULDBLOCK {
                    // データがまだ無い。Task.cancel された場合に永遠に待ち
                    // 続けないよう、軽い sleep で poll する。50ms × N で
                    // 親 cancel に追従しつつ CPU 100% を避ける妥協値。
                    if Task.isCancelled { break }
                    try? await Task.sleep(nanoseconds: 50_000_000)
                    continue
                }
                if errno == EINTR { continue }
                // それ以外のエラーは諦めて脱出。
                break
            }
            // 残った carry を最後に flush。EOF まで来てるので不完全シーケンス
            // は invalid UTF-8 として扱う (= `String(bytes:)` が nil を返したら
            // 落とす)。pipe で正常終了した子プロセスならここは空のはず。
            if !carry.isEmpty,
               let text = String(bytes: carry, encoding: .utf8) {
                outputBuffer.append(text)
                onOutput?(text)
            }
            close(outReadFD)
        }

        // waitpid を別スレッドに逃がして async コンテキストから await する。
        // waitpid は blocking syscall なので Swift の協調スレッドプールで
        // 直接呼ぶと cooperative starvation を引き起こす。
        // `withTaskCancellationHandler` で囲って、Task.cancel が伝播したら
        // killpg(SIGTERM) → 3 秒猶予 → SIGKILL の経路に流す。timeout と同じ
        // killProcessGroup を共有する。
        // 並行クロージャに `var pid` を直接 capture すると sendable 警告が出る
        // (mutating var を sendable closure に渡すなという警告)。spawn 後の
        // pid は不変なので let に束ね直して closure に渡す。
        let childPid = pid
        // waitpid 結果を表す内部 enum。`success(code)` が正規ルート、
        // `failed(errno)` は EINTR 以外の異常 (ECHILD = 子が既に reap 済み /
        // 手動で reap された等) を表す。失敗を exit 0 として握り潰すと診断
        // 不能になるので、呼び出し側へ伝播させるために明示的に分岐させる。
        enum WaitOutcome {
            case success(Int32)
            case failed(Int32)
        }
        // **WNOHANG poll loop**: 子の reap と SIGKILL 判定を同じループで
        // 実行することで、「reap 後の SIGKILL 誤爆」経路を構造的に排除する。
        // - `WNOHANG` で waitpid を非ブロッキング化、50ms ごとに poll
        // - poll の合間に「kill 開始から grace 秒経過 + 未 reap」を確認、
        //   true なら SIGKILL を **同じ反復内で即** 発射 (= pid 再利用前)
        // - `markReaped()` が成功する瞬間まで loop を抜けないので、SIGKILL を
        //   撃つ時点では pid は確実にまだ再利用枠に入っていない
        // - cooperative cancellation: `Task.isCancelled` を見て、cancelled
        //   なら kill 経路へ
        let waitOutcome: WaitOutcome = await withTaskCancellationHandler {
            await Task<WaitOutcome, Never>.detached(priority: .utility) {
                var status: Int32 = 0
                var failedErrno: Int32 = 0
                while true {
                    let r = waitpid(childPid, &status, WNOHANG)
                    if r == -1 {
                        if errno == EINTR { continue }
                        failedErrno = errno
                        break
                    }
                    if r > 0 {
                        // WIFSTOPPED 判定: 下位 8 bit が 0x7F の形式は SIGSTOP /
                        // SIGTSTP 等で停止しただけ。停止状態では子はまだ生きて
                        // いるので、ループ続行してさらに wait する。
                        if (status & 0xFF) == 0x7F {
                            try? await Task.sleep(nanoseconds: 50_000_000)
                            continue
                        }
                        // 子が exit / signaled で終了。reap 完了。
                        break
                    }
                    // r == 0: まだ子は生きている。
                    // SIGKILL escalation 判定: kill 経路に入ってから grace 秒
                    // 経過していたら SIGKILL を送る。`shouldEscalateToSIGKILL`
                    // は lifecycle lock 下で「kill 中 && 未 reap」を確認する
                    // ので、true を返した直後の killpg は pid 再利用前を保証
                    // する (= 同じループ反復で waitpid に戻るので reap までの
                    // 期間は短く、PID 再利用は構造的に発生しない)。
                    if let pid = pidHolder.get(),
                       lifecycle.shouldEscalateToSIGKILL(graceSec: TimeInterval(killGracePeriodSec)) {
                        _ = killpg(pid, SIGKILL)
                    }
                    try? await Task.sleep(nanoseconds: 50_000_000)
                }
                // waitpid が成功した瞬間に子は OS 上消滅 (zombie 回収済み)。
                // 以後 pid は再利用枠に入るので、kill 経路を即座に封じる。
                // 失敗時も pid は既に有効でない (= 別経路で reap された) ので
                // markReaped() を呼ぶ。
                lifecycle.markReaped()
                if failedErrno != 0 {
                    return .failed(failedErrno)
                }
                let code: Int32
                if (status & 0x7F) == 0 {
                    // WIFEXITED: 通常終了。終了コードは上位 8 bit。
                    code = (status >> 8) & 0xFF
                } else {
                    // 他: signal 終了 (WTERMSIG) など。シェル流儀で 128 + signum。
                    code = 128 + (status & 0x7F)
                }
                return .success(code)
            }.value
        } onCancel: {
            // Task.cancel が伝播した。子プロセス group を綺麗に殺す。
            // `lifecycle.tryStartCancelKill` が「reap 済みでも killing 中でも
            // ない」ときだけ true を返すので、timeout と onCancel が同時発火
            // しても重複 kill は起きない。
            // pid 未取得 (= spawn 前にキャンセル) のときは no-op。
            guard lifecycle.tryStartCancelKill() else { return }
            killProcessGroup()
        }
        // 子終了後は reader が EOF を引いて自然終了するのを待つ。
        // 万一 read が長時間返らないケース (= 何らかの異常) を考慮し、最大 5
        // 秒だけ join を待ってから諦める。これで `await readerTask.value` で
        // 永久にブロックされて関数 return できないリスクを排除する。
        // bufer に取り損ねた末尾が出ても影響は限定的 (子は既に死亡済み)。
        let readerJoinDeadlineNs: UInt64 = 5_000_000_000
        let joinResult = await withTaskGroup(of: Bool.self, returning: Bool.self) { group in
            group.addTask { await readerTask.value; return true }
            group.addTask {
                try? await Task.sleep(nanoseconds: readerJoinDeadlineNs)
                return false
            }
            // 最初に終わったやつを採る。reader が先に終わって true なら正常、
            // タイムアウトが先に来て false なら諦めて group cancel する。
            let first = await group.next() ?? false
            group.cancelAll()
            return first
        }
        if !joinResult {
            // 諦め時: reader Task が読み残しを抱えてるかもしれないが、5 秒
            // 経っても EOF を引けない時点で異常事態 (子は既に reap 済み)。
            // 明示 cancel して FD だけ守る (`close(outReadFD)` は reader の
            // 末尾で実行されるため、cancel しても close は走らない可能性が
            // あるが、ここまで来た時点で OS が reap してくれる FD なので
            // 致命的ではない)。
            readerTask.cancel()
        }

        // どちらの監視 Task も自然終了に巻き込まれて停止する。残り猶予中の
        // sleep が走ってても cancel で即解放できる。
        timeoutTask?.cancel()

        // waitpid 異常を呼び出し側へ伝播。ECHILD 等で握り潰すと「失敗を成功
        // として返す」ので診断不能になる。`waitFailed` 型は run_command 側で
        // 「launch error / wait error」を区別したエラー文言を出すために使う。
        switch waitOutcome {
        case let .success(code):
            return ShellResult(
                exitCode: code,
                output: outputBuffer.value,
                timedOut: lifecycle.didTimeout
            )
        case let .failed(errnoVal):
            throw ShellHelperError.waitFailed(code: errnoVal)
        }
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
        onOutput: (@Sendable (Data) -> Void)? = nil
    ) async throws -> ShellRawResult {
        signal(SIGPIPE, SIG_IGN)

        let outputBuffer = RawDataBuffer()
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
        let readerTask = Task<Void, Never>.detached {
            let bufSize = 4096
            var buf = [UInt8](repeating: 0, count: bufSize)
            while true {
                let bytesRead = buf.withUnsafeMutableBufferPointer { ptr -> Int in
                    Darwin.read(outReadFD, ptr.baseAddress, bufSize)
                }
                if bytesRead > 0 {
                    let chunk = Data(buf[0 ..< bytesRead])
                    outputBuffer.append(chunk)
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

    /// バイト列の末尾にある「不完全な UTF-8 多バイトシーケンス」の長さを返す。
    /// reader が chunk 境界で UTF-8 文字を分断しないために使う。
    ///
    /// UTF-8 は 1 文字を最大 4 byte で表す:
    /// - `0xxxxxxx`                        : 1 byte
    /// - `110xxxxx 10xxxxxx`                : 2 bytes
    /// - `1110xxxx 10xxxxxx 10xxxxxx`       : 3 bytes
    /// - `11110xxx 10xxxxxx 10xxxxxx 10xxxxxx`: 4 bytes
    ///
    /// 末尾から最大 3 byte 戻って lead byte を探し、その lead byte が示す
    /// 「期待 byte 数」と「末尾からの距離」を比べる。期待数より短ければ
    /// 不完全。長くても無効 (バリッドな UTF-8 ならその差は次 byte 以降に
    /// 食い込む)。完成していれば 0 を返す。
    /// 入力が malformed UTF-8 だった場合は安全側に倒して 0 を返す (= 全部
    /// decode 試行に回す)。
    private static func incompleteUTF8SuffixLength(_ bytes: [UInt8]) -> Int {
        let n = bytes.count
        // 最大 3 byte 戻る (= 4 byte 文字の途中で切れたケースをカバー)。
        for back in 1 ... 3 {
            guard back <= n else { return 0 }
            let b = bytes[n - back]
            // continuation byte (10xxxxxx) ならまだ lead を探す。
            if b & 0xC0 == 0x80 { continue }
            // lead byte 候補。期待 byte 数を判定。
            let expected: Int
            if b & 0x80 == 0 {
                expected = 1 // ASCII。後続 continuation 不要。
            } else if b & 0xE0 == 0xC0 {
                expected = 2
            } else if b & 0xF0 == 0xE0 {
                expected = 3
            } else if b & 0xF8 == 0xF0 {
                expected = 4
            } else {
                // invalid lead byte (例: 10xxxxxx 単独 / 11111xxx)
                return 0
            }
            return back < expected ? back : 0
        }
        return 0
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
