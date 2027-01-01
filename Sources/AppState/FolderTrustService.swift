import Darwin
import Foundation
import Model
import Utility
import Yams

/// What the user has said about running tools in an unregistered folder.
public enum FolderTrustDecision: Equatable, Sendable {
    case trusted
    /// Declined for this very folder. A declined ancestor leaves its subfolders
    /// `undecided`, so they are asked about separately.
    case declined
    case undecided
}

/// Remembers the answers in `<config>/trusted_folders.yaml`. The file is meant
/// to be editable by hand, so it is checked again on every lookup and parsed
/// again only when it changes.
@MainActor
public final class FolderTrustService: ObservableObject {
    public static var shared: FolderTrustService {
        get {
            if let instance = _shared { return instance }
            let instance = FolderTrustService()
            _shared = instance
            return instance
        }
        set {
            _shared = newValue
        }
    }

    private static var _shared: FolderTrustService?

    private struct Entry: Codable {
        var path: String
        var trusted: Bool
    }

    private struct Config: Codable {
        var folders: [Entry]?
    }

    /// An entry as written in the file, with the path it stands for if that
    /// can be resolved. The written form is what gets saved again, so an entry
    /// that cannot be resolved right now (a symlink loop, for one) survives.
    private struct Record {
        var entry: Entry
        var resolved: String?
    }

    /// Identifies one version of the file without reading it.
    private struct Stamp: Equatable {
        var seconds: Int
        var nanoseconds: Int
        var size: Int64
        var inode: UInt64
    }

    private let settingsProvider: any AppSettingsProviding
    private var cache: (stamp: Stamp, records: [Record]?)?

    public init(settingsProvider: any AppSettingsProviding = AppSettingsService.shared) {
        self.settingsProvider = settingsProvider
    }

    private var fileURL: URL {
        settingsProvider.configDirectoryURL.appendingPathComponent("trusted_folders.yaml")
    }

    /// The answer recorded for `path` or its nearest recorded ancestor.
    public func decision(for path: String) -> FolderTrustDecision {
        guard let target = PathScope.canonicalPath(path), let records = records() else { return .undecided }
        let covering = records.compactMap { record -> (path: String, trusted: Bool)? in
            // One that could not be resolved when the file was read may by now.
            guard let resolved = record.resolved ?? Self.resolve(record.entry.path),
                  PathScope.contains(root: resolved, path: target)
            else { return nil }
            return (resolved, record.entry.trusted)
        }
        guard let nearest = covering.map(\.path.utf8.count).max() else { return .undecided }
        let matches = covering.filter { $0.path.utf8.count == nearest }
        // Conflicting duplicates resolve to the refusal.
        if matches.allSatisfy(\.trusted) { return .trusted }
        return matches.contains { PathScope.isSame($0.path, target) } ? .declined : .undecided
    }

    /// Stores the answer. Returns false when nothing was written, which leaves
    /// an unreadable file as it is for the user to repair.
    @discardableResult
    public func record(path: String, trusted: Bool) -> Bool {
        guard let target = PathScope.canonicalPath(path), let records = records() else { return false }
        // Every spelling of this folder is replaced; everything else is kept.
        var entries = records
            .filter { record in
                let resolved = record.resolved ?? Self.resolve(record.entry.path)
                return !(resolved.map { PathScope.isSame($0, target) } ?? false)
            }
            .map(\.entry)
        entries.append(Entry(path: target, trusted: trusted))
        entries.sort { $0.path < $1.path }
        // Write through a symlinked config file instead of replacing the link.
        let destination = PathScope.canonicalPath(fileURL.path).map { URL(fileURLWithPath: $0) } ?? fileURL
        do {
            try ConfigFile.saveYAML(Config(folders: entries), to: destination)
        } catch {
            return false
        }
        cache = nil
        objectWillChange.send()
        return true
    }

    /// Empty when there is no file, nil when there is one that cannot be read
    /// or parsed.
    private func records() -> [Record]? {
        let path = fileURL.path
        var info = stat()
        guard stat(path, &info) == 0 else {
            // A dangling or looping symlink is a broken file, not a missing one.
            var link = stat()
            return lstat(path, &link) != 0 && errno == ENOENT ? [] : nil
        }
        let stamp = Stamp(
            seconds: info.st_mtimespec.tv_sec,
            nanoseconds: info.st_mtimespec.tv_nsec,
            size: info.st_size,
            inode: info.st_ino
        )
        if let cache, cache.stamp == stamp { return cache.records }
        let records = load()
        cache = (stamp, records)
        return records
    }

    private static func resolve(_ path: String) -> String? {
        PathScope.canonicalPath(PathResolver.expandTilde(path))
    }

    private func load() -> [Record]? {
        guard let content = try? String(contentsOf: fileURL, encoding: .utf8) else { return nil }
        if content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return [] }
        guard let config = try? YAMLDecoder().decode(Config.self, from: content) else { return nil }
        return (config.folders ?? []).map { Record(entry: $0, resolved: Self.resolve($0.path)) }
    }
}
