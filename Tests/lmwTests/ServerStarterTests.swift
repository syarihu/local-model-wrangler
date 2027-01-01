import Foundation
@testable import lmw
import LMWProtocol
import Testing

@Suite("Server starter")
struct ServerStarterTests {
    @Test("Only y and n answer the question")
    func answers() {
        #expect(ServerStarter.answer("y") == true)
        #expect(ServerStarter.answer(" YES ") == true)
        #expect(ServerStarter.answer("n") == false)
        #expect(ServerStarter.answer("no") == false)
        #expect(ServerStarter.answer("") == nil)
        #expect(ServerStarter.answer("explain this repo") == nil)
    }

    @Test("Line breaks survive, other control characters do not")
    func printableLines() {
        #expect(ServerStarter.printableLines("a\u{1B}[2J\nb") == "a?[2J\nb")
    }

    @Test("The option is only suggested to apps that support it")
    func hint() {
        let error = CLIServerMessage.ServerError(code: "server_not_running", message: "Not running", fatal: false)
        #expect(ServerStarter.hinted(error, serverStatus: "stopped").contains("--start-server"))
        #expect(ServerStarter.hinted(error, serverStatus: nil) == "Not running")
    }

    @Test("The user's Applications folder wins over the system one")
    func appPath() {
        let home = URL(fileURLWithPath: "/home")
        let user = "/home/Applications/Local Model Wrangler.app"
        let system = "/Applications/Local Model Wrangler.app"
        #expect(AppLauncher.installedAppPath(home: home) { _ in true } == user)
        #expect(AppLauncher.installedAppPath(home: home) { $0 == system } == system)
        #expect(AppLauncher.installedAppPath(home: home) { _ in false } == nil)
    }
}
