import Darwin
import Foundation

/// Path comparison for access decisions. Both sides of every comparison go
/// through `canonicalPath`, so symlinks, `..`, `/var` vs `/private/var` and
/// letter case cannot make an outside path look like an inside one.
public enum PathScope {
    private static let maxSymlinkHops = 32

    /// Absolute path with every symlink resolved, including dangling ones, and
    /// the on-disk letter case for the part that exists. The part that does not
    /// exist yet is kept as given, so files about to be created can be checked.
    ///
    /// Returns nil for a relative path, a symlink loop, or a component that
    /// cannot be inspected. Callers must treat nil as "not allowed".
    public static func canonicalPath(_ path: String) -> String? {
        guard isAbsolute(path) else { return nil }
        var pending: [String] = components(path).reversed()
        var resolved: [String] = []
        var existingCount = 0
        var hops = 0

        while let component = pending.popLast() {
            if component == "." { continue }
            if component == ".." {
                _ = resolved.popLast()
                existingCount = min(existingCount, resolved.count)
                continue
            }
            let candidate = "/" + (resolved + [component]).joined(separator: "/")
            var info = stat()
            guard lstat(candidate, &info) == 0 else {
                guard errno == ENOENT || errno == ENOTDIR else { return nil }
                resolved.append(component)
                continue
            }
            if info.st_mode & S_IFMT == S_IFLNK {
                hops += 1
                guard let destination = linkDestination(candidate, hops: hops) else { return nil }
                if isAbsolute(destination) {
                    resolved = []
                    existingCount = 0
                }
                pending.append(contentsOf: components(destination).reversed())
                continue
            }
            resolved.append(component)
            existingCount = resolved.count
        }

        return restoringCase(resolved, existingCount: existingCount)
    }

    // Paths are bytes. `String` works on grapheme clusters, where a "/" followed
    // by a combining mark is not a separator, and treats the NFC and NFD forms
    // of a name as equal, which a file system need not.

    private static func isAbsolute(_ path: String) -> Bool {
        path.utf8.first == UInt8(ascii: "/")
    }

    private static func components(_ path: String) -> [String] {
        path.utf8.split(separator: UInt8(ascii: "/")).map { String(Substring($0)) }
    }

    /// Whether two paths are the same bytes.
    public static func isSame(_ path: String, _ other: String) -> Bool {
        path.utf8.elementsEqual(other.utf8)
    }

    private static func linkDestination(_ path: String, hops: Int) -> String? {
        guard hops <= maxSymlinkHops else { return nil }
        return try? FileManager.default.destinationOfSymbolicLink(atPath: path)
    }

    /// No symlinks are left in `components`, so `realpath` on the part that
    /// exists only restores the on-disk letter case.
    private static func restoringCase(_ components: [String], existingCount: Int) -> String? {
        let existing = "/" + components.prefix(existingCount).joined(separator: "/")
        guard let pointer = realpath(existing, nil) else { return nil }
        defer { free(pointer) }
        var result = String(cString: pointer)
        for component in components.dropFirst(existingCount) {
            result += result.hasSuffix("/") ? component : "/" + component
        }
        return result
    }

    /// Whether a once canonical `path` still resolves to itself, i.e. it has
    /// not been replaced by a symlink to somewhere else since.
    public static func isStillCanonical(_ path: String) -> Bool {
        canonicalPath(path).map { isSame($0, path) } ?? false
    }

    /// Whether `path` is `root` or lies below it. Both must be canonical.
    public static func contains(root: String, path: String) -> Bool {
        let prefix = root.utf8.last == UInt8(ascii: "/") ? root : root + "/"
        return isSame(path, root) || path.utf8.starts(with: prefix.utf8)
    }
}
