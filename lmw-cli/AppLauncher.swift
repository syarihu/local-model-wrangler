import Foundation
import LMWProtocol

/// Connects to the app's socket, opening the app first if it is not running.
enum AppLauncher {
    private static let appName = "Local Model Wrangler.app"
    private static let connectTimeout: TimeInterval = 30
    /// `open` is repeated: the first one can reach an app that is still quitting.
    private static let reopenInterval: TimeInterval = 5

    /// Looked up by path, not bundle ID, which could pick another build.
    static func installedAppPath(home: URL, exists: (String) -> Bool) -> String? {
        let user = home.appendingPathComponent("Applications/\(appName)").path
        return [user, "/Applications/\(appName)"].first(where: exists)
    }

    static func connect() async -> Result<LMWClient, StartupFailure> {
        let client = LMWClient()
        do {
            try await client.connect()
            return .success(client)
        } catch {
            return await launch()
        }
    }

    private static func launch() async -> Result<LMWClient, StartupFailure> {
        guard let path = installedAppPath(
            home: FileManager.default.homeDirectoryForCurrentUser,
            exists: { FileManager.default.fileExists(atPath: $0) }
        ) else {
            return .failure(.app("\(appName) was not found in ~/Applications or /Applications"))
        }
        fputs("Opening Local Model Wrangler…\n", stderr)
        guard open(path) else {
            return .failure(.app("Could not open \(path)"))
        }
        let start = ProcessInfo.processInfo.systemUptime
        var nextOpen = start + reopenInterval
        while ProcessInfo.processInfo.systemUptime - start < connectTimeout {
            try? await Task.sleep(nanoseconds: 500_000_000)
            // An NWConnection that failed cannot be reused.
            let client = LMWClient()
            if await (try? client.connect()) != nil {
                return .success(client)
            }
            if ProcessInfo.processInfo.systemUptime >= nextOpen {
                _ = open(path)
                nextOpen += reopenInterval
            }
        }
        return .failure(.app("The app did not accept connections within \(Int(connectTimeout)) seconds"))
    }

    private static func open(_ path: String) -> Bool {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        process.arguments = ["-g", path]
        do {
            try process.run()
        } catch {
            return false
        }
        process.waitUntilExit()
        return process.terminationStatus == 0
    }
}
