import SwiftUI

struct MCPServerListView: View {
    @ObservedObject var repoService: RepoService
    @ObservedObject var mcpServerManager: MCPServerManager
    @State private var selectedRepoID: String?

    private var serverRepos: [(String, RepoConfig)] {
        repoService.sortedRepos.filter { $0.1.serverConfig != nil }
    }

    var body: some View {
        HSplitView {
            serverListPane
                .frame(minWidth: 260, idealWidth: 300)
                .layoutPriority(0)

            detailPane
                .frame(minWidth: 400, maxWidth: .infinity, maxHeight: .infinity)
                .layoutPriority(1)
        }
    }

    // MARK: - List Pane

    private var serverListPane: some View {
        VStack(spacing: 0) {
            List(serverRepos, id: \.0, selection: $selectedRepoID) { key, repo in
                HStack {
                    statusDot(for: key)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(repo.name)
                            .fontWeight(.medium)
                        if let port = repo.serverConfig?.port {
                            Text(":\(port)")
                                .font(.caption)
                                .foregroundColor(.secondary)
                        }
                    }
                    Spacer()
                    serverToggleButton(repoID: key)
                }
                .tag(key)
            }
            .listStyle(.sidebar)

            Divider()

            HStack {
                Button {
                    for (key, _) in serverRepos {
                        mcpServerManager.startServer(repoID: key)
                    }
                } label: {
                    Label("全起動", systemImage: "play.fill")
                }
                .help("全サーバーを起動")

                Button {
                    mcpServerManager.stopAll()
                } label: {
                    Label("全停止", systemImage: "stop.fill")
                }
                .help("全サーバーを停止")

                Spacer()
            }
            .padding(8)
        }
    }

    // MARK: - Detail Pane

    @ViewBuilder
    private var detailPane: some View {
        if let repoID = selectedRepoID,
           let repo = repoService.reposConfig.repos[repoID],
           repo.serverConfig != nil {
            MCPServerDetailView(
                repoID: repoID,
                repo: repo,
                repoService: repoService,
                mcpServerManager: mcpServerManager
            )
            .id(repoID)
        } else {
            ContentUnavailableView(
                "MCPサーバーを選択",
                systemImage: "server.rack",
                description: Text("サーバー設定のあるリポジトリを選択してください")
            )
        }
    }

    // MARK: - Helpers

    private func statusDot(for repoID: String) -> some View {
        let status = mcpServerManager.status(for: repoID)
        let color: Color = switch status {
        case .running: .green
        case .starting: .orange
        case .error: .red
        case .stopped: .secondary
        }
        return Circle()
            .fill(color)
            .frame(width: 8, height: 8)
    }

    private func serverToggleButton(repoID: String) -> some View {
        let status = mcpServerManager.status(for: repoID)
        let isActive = status == .running || status == .starting || mcpServerManager.isRunning(repoID)

        return Button {
            if isActive {
                mcpServerManager.stopServer(repoID: repoID)
            } else {
                mcpServerManager.startServer(repoID: repoID)
            }
        } label: {
            Image(systemName: isActive ? "stop.fill" : "play.fill")
                .font(.caption)
        }
        .buttonStyle(.borderless)
    }
}
