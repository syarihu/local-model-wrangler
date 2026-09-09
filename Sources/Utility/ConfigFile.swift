import Foundation
import Yams

/// Generic helper for reading, writing, and parsing configuration files (YAML and JSON).
public enum ConfigFile {
    /// Ensures the directory containing `fileURL` exists, creating parent directories as necessary.
    public static func ensureDirectoryExists(for fileURL: URL) throws {
        let directory = fileURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    /// Loads and decodes a `Decodable` type from a YAML file.
    public static func loadYAML<T: Decodable>(_: T.Type, from fileURL: URL) throws -> T {
        let content = try String(contentsOf: fileURL, encoding: .utf8)
        let decoder = YAMLDecoder()
        return try decoder.decode(T.self, from: content)
    }

    /// Encodes an `Encodable` type to YAML and writes it atomically to `fileURL`.
    public static func saveYAML<T: Encodable>(_ value: T, to fileURL: URL) throws {
        try ensureDirectoryExists(for: fileURL)
        let encoder = YAMLEncoder()
        let yamlString = try encoder.encode(value)
        try yamlString.write(to: fileURL, atomically: true, encoding: .utf8)
    }

    /// Loads a YAML file into an untyped dictionary or array representation (`[String: Any]`, etc.).
    public static func loadYAMLNode(from fileURL: URL) throws -> Any? {
        let content = try String(contentsOf: fileURL, encoding: .utf8)
        return try Yams.load(yaml: content)
    }

    /// Serializes an object or dictionary to a YAML string.
    public static func dumpYAML(_ object: Any) throws -> String {
        try Yams.dump(object: object)
    }
}
