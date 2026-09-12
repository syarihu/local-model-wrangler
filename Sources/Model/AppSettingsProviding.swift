import Foundation

@MainActor
public protocol AppSettingsProviding: AnyObject {
    var settings: AppSettings { get set }
    var baseDirectoryURL: URL { get }
    var configDirectoryURL: URL { get }
    var reposDirectoryURL: URL { get }
    var modelsDirectoryURL: URL { get }
    var modelsConfigURL: URL { get }
    var reposConfigURL: URL { get }
    var explorationTargetsConfigURL: URL { get }
    var externalMCPConfigURL: URL { get }
    func ensureDirectoryStructure()
    @discardableResult
    func save() -> Bool
}
