import AppKit
import Combine
import SwiftUI

@MainActor
class StatusBarManager: NSObject, ObservableObject {
    let configService = ConfigService.shared
    let processManager = ProcessManager.shared
    let mcpServerManager = MCPServerManager.shared
    let repoService = RepoService.shared
    let appSettingsService = AppSettingsService.shared

    private var statusItem: NSStatusItem?
    private var settingsWindow: SettingsWindow?
    private var menu: NSMenu?
    private var cancellables = Set<AnyCancellable>()

    /// Monochrome base image for the menu bar icon, tinted with the status color in `updateIcon`.
    private lazy var menuIconBase: NSImage? = {
        let img = NSImage(named: "MenuIcon")
        img?.size = NSSize(width: 18, height: 18)
        return img
    }()

    // MARK: - Status bar setup

    func createStatusBar() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusItem = item
        updateIcon()

        menu = createMenu()
        item.menu = menu

        processManager.$status
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.updateIcon()
                self?.updateMenu()
            }
            .store(in: &cancellables)

        configService.$selectedModelID
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.updateIcon()
                self?.updateMenu()
            }
            .store(in: &cancellables)

        appSettingsService.$settings
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.updateIcon()
                // Rebuild the menu so the model submenu reflects a changed
                // `modelListSortOrder` (the submenu is built from
                // `displayOrderedModelIDs()` in populateMenu).
                self?.updateMenu()
            }
            .store(in: &cancellables)
    }

    func stopServer() {
        if processManager.status == .running || processManager.status == .starting || processManager.status == .error {
            processManager.stop()
        }
        mcpServerManager.stopAll()
    }

    /// Synchronous version called at app termination. Reliably terminates child processes without orphaning them.
    func stopServerSync(timeout: TimeInterval = 2.0) {
        let half = timeout / 2
        if processManager.status == .running || processManager.status == .starting || processManager.status == .error {
            processManager.stopSync(timeout: half)
        }
        mcpServerManager.stopAllSync(timeout: half)
    }

    // MARK: - Menu

    private func createMenu() -> NSMenu {
        let m = NSMenu()
        m.autoenablesItems = false
        populateMenu(m)
        return m
    }

    private func populateMenu(_ menu: NSMenu) {
        menu.removeAllItems()

        // Header: current model + status
        let headerTitle = configService.selectedModel()?.alias ?? configService.selectedModel()?.name ?? L10n.modelEmptyTitle
        let statusText: String
        var statusColor: NSColor?
        switch processManager.status {
        case .running:
            statusText = "\u{25CF} " + processManager.status.label
            statusColor = .systemGreen
        case .starting:
            statusText = "\u{25CB} " + processManager.status.label
            statusColor = .systemYellow
        case .stopped:
            statusText = "\u{25CB} " + processManager.status.label
            statusColor = .systemGray
        case .error:
            statusText = "\u{26A0} " + processManager.status.label
            statusColor = .systemRed
        }

        let fullText = "\(headerTitle) \(statusText)"
        let attr = NSMutableAttributedString(string: fullText)
        if let color = statusColor {
            let statusRange = NSRange(location: fullText.count - statusText.count, length: statusText.count)
            attr.addAttribute(.foregroundColor, value: color, range: statusRange)
        }

        let headerItem = NSMenuItem(title: "", action: nil, keyEquivalent: "")
        headerItem.attributedTitle = attr
        headerItem.isEnabled = false
        menu.addItem(headerItem)

        menu.addItem(NSMenuItem.separator())

        // Model selector submenu
        let modelMenu = NSMenu(title: L10n.modelEmptyTitle)
        for id in configService.displayOrderedModelIDs() {
            guard let model = configService.config.models[id] else { continue }
            let item = NSMenuItem(
                title: model.name,
                action: #selector(modelSelected(_:)),
                keyEquivalent: ""
            )
            item.target = self
            item.representedObject = id
            item.state = (id == configService.selectedModelID) ? .on : .off
            modelMenu.addItem(item)
        }

        let modelMenuItem = NSMenuItem(title: L10n.modelEmptyTitle, action: nil, keyEquivalent: "")
        modelMenuItem.submenu = modelMenu
        menu.addItem(modelMenuItem)

        menu.addItem(NSMenuItem.separator())

        // Start/Stop button
        let canStop = processManager.status == .running || processManager.status == .starting || (processManager.status == .error && processManager.hasProcess)
        let toggleItem = NSMenuItem(title: canStop ? L10n.menubarStop : L10n.menubarStart, action: #selector(toggleServer(_:)), keyEquivalent: canStop ? "." : ",")
        toggleItem.target = self
        toggleItem.isEnabled = canStop || configService.selectedModelID != nil
        menu.addItem(toggleItem)

        // MCP Servers submenu
        let serverRepos = repoService.sortedRepos.filter { $0.1.serverConfig != nil }
        if !serverRepos.isEmpty {
            menu.addItem(NSMenuItem.separator())

            let mcpMenu = NSMenu(title: L10n.menubarMCPServers)
            for (key, repo) in serverRepos {
                let status = mcpServerManager.status(for: key)
                let dot = switch status {
                case .running: "\u{25CF}"
                case .starting: "\u{25CB}"
                case .error: "\u{26A0}"
                case .stopped: "\u{25CB}"
                }
                let color: NSColor = switch status {
                case .running: .systemGreen
                case .starting: .systemYellow
                case .error: .systemRed
                case .stopped: .systemGray
                }

                let title = "\(dot) \(repo.name)"
                let item = NSMenuItem(title: title, action: #selector(toggleMCPServer(_:)), keyEquivalent: "")
                item.target = self
                item.representedObject = key

                let attr = NSMutableAttributedString(string: title)
                let dotRange = NSRange(location: 0, length: dot.count)
                attr.addAttribute(.foregroundColor, value: color, range: dotRange)
                item.attributedTitle = attr

                mcpMenu.addItem(item)
            }

            let mcpMenuItem = NSMenuItem(title: L10n.menubarMCPServers, action: nil, keyEquivalent: "")
            mcpMenuItem.submenu = mcpMenu
            menu.addItem(mcpMenuItem)
        }

        menu.addItem(NSMenuItem.separator())

        // Chat button (primary entry point for the in-app chat)
        let chatItem = NSMenuItem(title: L10n.menubarChat, action: #selector(openChat(_:)), keyEquivalent: "c")
        chatItem.target = self
        menu.addItem(chatItem)

        // Settings button
        let settingsItem = NSMenuItem(title: L10n.menubarSettings, action: #selector(openSettings(_:)), keyEquivalent: "")
        settingsItem.target = self
        menu.addItem(settingsItem)

        menu.addItem(NSMenuItem.separator())

        // Quit
        let quitItem = NSMenuItem(title: L10n.menubarQuit, action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        menu.addItem(quitItem)
    }

    private func updateMenu() {
        guard let menu = menu else { return }
        populateMenu(menu)
    }

    // MARK: - Icon update

    private func updateIcon() {
        guard let button = statusItem?.button else { return }

        let dotColor: NSColor
        switch processManager.status {
        case .running:
            dotColor = .systemGreen
        case .starting:
            dotColor = .systemOrange
        case .stopped:
            dotColor = .secondaryLabelColor
        case .error:
            dotColor = .systemRed
        }

        if let icon = menuIcon(tintedWith: dotColor) {
            button.image = icon
        } else {
            // Fallback to an SF Symbol if the bundled menu icon fails to load.
            let symbolConfig = NSImage.SymbolConfiguration(paletteColors: [dotColor])
            let baseImage = NSImage(systemSymbolName: "brain.head.profile", accessibilityDescription: "Local Model Wrangler")
            button.image = baseImage?.withSymbolConfiguration(symbolConfig)
        }
        button.imagePosition = .imageLeading

        switch appSettingsService.settings.statusBarDisplayMode {
        case .iconOnly:
            button.attributedTitle = NSAttributedString(string: "")
        case .iconAndDot:
            button.attributedTitle = NSAttributedString(
                string: " \u{25CF}",
                attributes: [.foregroundColor: dotColor]
            )
        case .iconAndModelName:
            let modelName = configService.selectedModel()?.alias ?? configService.selectedModel()?.name ?? ""
            let title = NSMutableAttributedString(string: " \u{25CF} ", attributes: [.foregroundColor: dotColor])
            if !modelName.isEmpty {
                title.append(NSAttributedString(string: modelName))
            }
            button.attributedTitle = title
        }
    }

    /// Tints the monochrome menu icon with the given status color, preserving its alpha shape.
    private func menuIcon(tintedWith color: NSColor) -> NSImage? {
        guard let base = menuIconBase else { return nil }
        let size = base.size
        let rect = NSRect(origin: .zero, size: size)
        let tinted = NSImage(size: size)
        tinted.lockFocus()
        base.draw(in: rect)
        color.set()
        rect.fill(using: .sourceAtop)
        tinted.unlockFocus()
        tinted.isTemplate = false
        return tinted
    }

    // MARK: - Actions

    @objc
    private func modelSelected(_ sender: NSMenuItem) {
        if let id = sender.representedObject as? String {
            configService.selectModel(id)
            updateIcon()
        }
    }

    @objc
    private func toggleServer(_: NSMenuItem) {
        switch processManager.status {
        case .running, .starting:
            processManager.stop()
        case .error:
            if processManager.hasProcess {
                processManager.stop()
            } else if let model = configService.selectedModel() {
                processManager.start(model: model)
            }
        case .stopped:
            if let model = configService.selectedModel() {
                processManager.start(model: model)
            }
        }
    }

    @objc
    private func toggleMCPServer(_ sender: NSMenuItem) {
        guard let repoID = sender.representedObject as? String else { return }
        let status = mcpServerManager.status(for: repoID)
        if status == .running || status == .starting {
            mcpServerManager.stopServer(repoID: repoID)
        } else {
            mcpServerManager.startServer(repoID: repoID)
        }
        updateMenu()
    }

    @objc
    private func openSettings(_ sender: NSMenuItem) {
        if settingsWindow == nil {
            settingsWindow = SettingsWindow(processManager: processManager)
        }
        settingsWindow?.showWindow(sender)
    }

    @objc
    private func openChat(_ sender: NSMenuItem) {
        SettingsWindowState.shared.selectedTab = .chat
        if settingsWindow == nil {
            settingsWindow = SettingsWindow(processManager: processManager)
        }
        settingsWindow?.showWindow(sender)
    }
}
