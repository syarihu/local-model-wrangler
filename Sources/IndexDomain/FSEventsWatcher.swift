import CoreServices
import Foundation

/// Lightweight wrapper that watches file changes under a single directory via FSEvents.
///
/// `IndexJanitorService` creates and starts one per target. The callback is
/// invoked from a dedicated DispatchQueue, so callers must hop to the
/// MainActor as needed.
///
/// Design notes:
/// - Sets `kFSEventStreamCreateFlagFileEvents` to receive per-file events
///   (the default is per-directory, which then needs an `enumerator` and is awkward)
/// - `kFSEventStreamCreateFlagNoDefer` shortens the delay of the first event
/// - Stores self in the `info` pointer to thread it through the C callback
public final class FSEventsWatcher: @unchecked Sendable {
    public typealias ChangeHandler = @Sendable ([URL]) -> Void

    private let path: String
    private let latency: CFTimeInterval
    private let onChange: ChangeHandler
    private let queue: DispatchQueue
    private let lock = NSLock()
    private var stream: FSEventStreamRef?

    /// - Parameters:
    ///   - path: the directory path to watch (absolute path)
    ///   - latency: event coalescing interval (seconds). Multiple events
    ///     occurring within this window are delivered together in one callback.
    ///   - onChange: handler receiving the array of changed file URLs
    public init(path: String, latency: CFTimeInterval = 1.0, onChange: @escaping ChangeHandler) {
        self.path = path
        self.latency = latency
        self.onChange = onChange
        queue = DispatchQueue(label: "fs-events-watcher.\(UUID().uuidString)")
    }

    deinit {
        lock.lock()
        defer { lock.unlock() }
        stopLocked()
    }

    public func start() {
        lock.lock()
        defer { lock.unlock() }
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

            // We set `kFSEventStreamCreateFlagUseCFTypes`, so eventPaths can be
            // treated as a CFArray of CFString.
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

    public func stop() {
        lock.lock()
        defer { lock.unlock() }
        stopLocked()
    }

    private func stopLocked() {
        guard let s = stream else { return }
        FSEventStreamStop(s)
        FSEventStreamInvalidate(s)
        FSEventStreamRelease(s)
        stream = nil
    }
}
