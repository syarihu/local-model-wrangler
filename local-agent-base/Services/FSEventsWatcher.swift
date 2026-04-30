import CoreServices
import Foundation

/// 単一ディレクトリ配下のファイル変更を FSEvents で監視する軽量ラッパー。
///
/// `IndexJanitorService` が target ごとに 1 つ作って起動する。コールバックは
/// 専用の DispatchQueue から呼ばれるので、利用側で必要に応じて MainActor へ
/// hop すること。
///
/// 設計上の注意:
/// - `kFSEventStreamCreateFlagFileEvents` を立ててファイル単位イベントを受け取る
///   (デフォルトはディレクトリ単位で、その後 `enumerator` が必要になるので扱いが面倒)
/// - `kFSEventStreamCreateFlagNoDefer` で初回イベントの遅延を縮める
/// - `info` ポインタに self を入れて C コールバックから取り回す
final class FSEventsWatcher {
    typealias ChangeHandler = @Sendable ([URL]) -> Void

    private let path: String
    private let latency: CFTimeInterval
    private let onChange: ChangeHandler
    private let queue: DispatchQueue
    private var stream: FSEventStreamRef?

    /// - Parameters:
    ///   - path: 監視対象のディレクトリパス (絶対パス)
    ///   - latency: イベントの coalescing 間隔 (秒)。この間に発生した複数イベントは
    ///     まとめて 1 度のコールバックで配信される。
    ///   - onChange: 変更が検知されたファイル URL の配列を受け取るハンドラ
    init(path: String, latency: CFTimeInterval = 1.0, onChange: @escaping ChangeHandler) {
        self.path = path
        self.latency = latency
        self.onChange = onChange
        queue = DispatchQueue(label: "fs-events-watcher.\(UUID().uuidString)")
    }

    deinit {
        stopUnsafe()
    }

    func start() {
        guard stream == nil else { return }

        var context = FSEventStreamContext(
            version: 0,
            info: Unmanaged.passUnretained(self).toOpaque(),
            retain: nil,
            release: nil,
            copyDescription: nil
        )

        let callback: FSEventStreamCallback = { _, info, numEvents, eventPaths, _, _ in
            guard let info else { return }
            let watcher = Unmanaged<FSEventsWatcher>.fromOpaque(info).takeUnretainedValue()

            // `kFSEventStreamCreateFlagUseCFTypes` を立ててるので eventPaths は
            // CFArray of CFString として扱える。
            let cfArray = unsafeBitCast(eventPaths, to: CFArray.self)
            var urls: [URL] = []
            urls.reserveCapacity(numEvents)
            for i in 0 ..< CFArrayGetCount(cfArray) {
                guard let raw = CFArrayGetValueAtIndex(cfArray, i) else { continue }
                let cfStr = unsafeBitCast(raw, to: CFString.self)
                let path = cfStr as String
                urls.append(URL(fileURLWithPath: path))
            }
            if !urls.isEmpty {
                watcher.onChange(urls)
            }
        }

        let pathsToWatch = [path] as CFArray
        let flags = UInt32(
            kFSEventStreamCreateFlagUseCFTypes |
                kFSEventStreamCreateFlagFileEvents |
                kFSEventStreamCreateFlagNoDefer
        )

        guard let s = FSEventStreamCreate(
            nil,
            callback,
            &context,
            pathsToWatch,
            FSEventStreamEventId(kFSEventStreamEventIdSinceNow),
            latency,
            flags
        ) else {
            return
        }
        FSEventStreamSetDispatchQueue(s, queue)
        FSEventStreamStart(s)
        stream = s
    }

    func stop() {
        stopUnsafe()
    }

    private func stopUnsafe() {
        guard let s = stream else { return }
        FSEventStreamStop(s)
        FSEventStreamInvalidate(s)
        FSEventStreamRelease(s)
        stream = nil
    }
}
