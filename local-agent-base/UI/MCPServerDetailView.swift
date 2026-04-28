import SwiftUI

struct MCPServerDetailView: View {
    let repoID: String
    let repo: RepoConfig
    @ObservedObject var repoService: RepoService
    @ObservedObject var mcpServerManager: MCPServerManager

    @State private var editStartCommand: String = ""
    @State private var editWorkingDirectory: String = ""
    @State private var editPort: String = ""
    @State private var editTransportType: TransportType = .stdio
    @State private var editHealthCheckURL: String = ""
    @State private var editAutoStart: Bool = false
    @State private var editEnvVars: [(key: String, value: String)] = []
    @State private var newEnvKey: String = ""
    @State private var newEnvValue: String = ""

    var body: some View {
        Form {
            statusSection
            configSection
            envVarsSection
            logSection
            actionSection
        }
        .formStyle(.grouped)
        .onAppear { loadConfig() }
    }

    // MARK: - Status

    private var statusSection: some View {
        Section("状態") {
            HStack {
                statusBadge
                Spacer()
                startStopButton
            }
        }
    }

    private var statusBadge: some View {
        let status = mcpServerManager.status(for: repoID)
        return HStack(spacing: 6) {
            Circle()
                .fill(statusColor(status))
                .frame(width: 10, height: 10)
            Text(statusLabel(status))
        }
    }

    private var startStopButton: some View {
        let status = mcpServerManager.status(for: repoID)
        let isActive = status == .running || status == .starting || mcpServerManager.isRunning(repoID)

        return Button {
            if isActive {
                mcpServerManager.stopServer(repoID: repoID)
            } else {
                mcpServerManager.startServer(repoID: repoID)
            }
        } label: {
            Label(isActive ? "停止" : "起動", systemImage: isActive ? "stop.fill" : "play.fill")
        }
        .buttonStyle(.borderedProminent)
        .tint(isActive ? .red : .green)
    }

    // MARK: - Config

    private var configSection: some View {
        Section("サーバー設定") {
            TextField("起動コマンド", text: $editStartCommand)
                .font(.system(.body, design: .monospaced))
            TextField("作業ディレクトリ (省略可)", text: $editWorkingDirectory)
            LabeledContent("ポート") {
                TextField("", text: $editPort)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 80)
            }
            Picker("トランスポート", selection: $editTransportType) {
                ForEach(TransportType.allCases, id: \.self) { type in
                    Text(type.displayName).tag(type)
                }
            }
            TextField("ヘルスチェックURL (省略可)", text: $editHealthCheckURL)
            Toggle("自動起動", isOn: $editAutoStart)
        }
    }

    // MARK: - Environment Variables

    private var envVarsSection: some View {
        Section("環境変数") {
            ForEach(Array(editEnvVars.enumerated()), id: \.offset) { index, envVar in
                HStack {
                    Text(envVar.key)
                        .font(.system(.body, design: .monospaced))
                        .frame(width: 160, alignment: .leading)
                    TextField("", text: Binding(
                        get: { editEnvVars[index].value },
                        set: { editEnvVars[index].value = $0 }
                    ))
                    .textFieldStyle(.roundedBorder)
                    .font(.system(.body, design: .monospaced))
                    Button {
                        editEnvVars.remove(at: index)
                    } label: {
                        Image(systemName: "minus.circle.fill")
                            .foregroundColor(.red)
                    }
                    .buttonStyle(.borderless)
                }
            }

            HStack {
                TextField("キー", text: $newEnvKey)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(.body, design: .monospaced))
                    .frame(width: 160)
                TextField("値", text: $newEnvValue)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(.body, design: .monospaced))
                Button {
                    guard !newEnvKey.isEmpty else { return }
                    editEnvVars.append((key: newEnvKey, value: newEnvValue))
                    newEnvKey = ""
                    newEnvValue = ""
                } label: {
                    Image(systemName: "plus.circle.fill")
                        .foregroundColor(.green)
                }
                .buttonStyle(.borderless)
                .disabled(newEnvKey.isEmpty)
            }
        }
    }

    // MARK: - Log

    @ViewBuilder
    private var logSection: some View {
        let logs = mcpServerManager.logs(for: repoID)
        let status = mcpServerManager.status(for: repoID)

        if !logs.isEmpty {
            Section("ログ") {
                ScrollViewReader { proxy in
                    ScrollView {
                        Text(logs.joined(separator: "\n"))
                            .font(.system(.caption, design: .monospaced))
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        Color.clear.frame(height: 0).id("mcpLogBottom")
                    }
                    .onChange(of: logs.count) {
                        withAnimation {
                            proxy.scrollTo("mcpLogBottom", anchor: .bottom)
                        }
                    }
                }
                .frame(maxHeight: 200)
                .background(Color.black.opacity(0.05))
                .cornerRadius(4)
            }
        }

        if status == .error, let error = mcpServerManager.lastError {
            Section {
                Label(error, systemImage: "exclamationmark.triangle.fill")
                    .foregroundColor(.red)
            }

            if error.contains("uv が見つかりません") {
                Section {
                    VStack(alignment: .leading, spacing: 8) {
                        Label("uv がインストールされていません", systemImage: "exclamationmark.triangle.fill")
                            .foregroundColor(.orange)

                        Text("以下のコマンドでインストールしてください：")
                            .font(.callout)

                        Text("curl -LsSf https://astral.sh/uv/install.sh | sh")
                            .font(.system(.caption, design: .monospaced))
                            .textSelection(.enabled)
                            .padding(8)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(Color.black.opacity(0.05))
                            .cornerRadius(4)

                        HStack {
                            Button("コマンドをコピー") {
                                NSPasteboard.general.clearContents()
                                NSPasteboard.general.setString("curl -LsSf https://astral.sh/uv/install.sh | sh", forType: .string)
                            }

                            Text("インストール後、設定画面でuvのパスを確認してください")
                                .font(.caption)
                                .foregroundColor(.secondary)
                        }
                    }
                }
            }
        }
    }

    // MARK: - Actions

    private var actionSection: some View {
        Section {
            HStack {
                Spacer()
                Button("リセット") { loadConfig() }
                Button("保存") { saveConfig() }
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(.borderedProminent)
            }
        }
    }

    // MARK: - Load / Save

    private func loadConfig() {
        guard let config = repo.serverConfig else { return }
        editStartCommand = config.startCommand
        editWorkingDirectory = config.workingDirectory ?? ""
        editPort = config.port.map { String($0) } ?? ""
        editTransportType = config.transportType
        editHealthCheckURL = config.healthCheckURL ?? ""
        editAutoStart = config.autoStart
        editEnvVars = config.environmentVariables.sorted(by: { $0.key < $1.key }).map { (key: $0.key, value: $0.value) }
    }

    private func saveConfig() {
        var envDict: [String: String] = [:]
        for env in editEnvVars {
            envDict[env.key] = env.value
        }

        let config = MCPServerConfig(
            startCommand: editStartCommand,
            workingDirectory: editWorkingDirectory.isEmpty ? nil : editWorkingDirectory,
            environmentVariables: envDict,
            port: Int(editPort),
            transportType: editTransportType,
            healthCheckURL: editHealthCheckURL.isEmpty ? nil : editHealthCheckURL,
            autoStart: editAutoStart
        )

        var updated = repo
        updated.serverConfig = config
        repoService.updateRepo(updated)
    }

    // MARK: - Helpers

    private func statusColor(_ status: ServerStatus) -> Color {
        switch status {
        case .running: return .green
        case .starting: return .orange
        case .error: return .red
        case .stopped: return .secondary
        }
    }

    private func statusLabel(_ status: ServerStatus) -> String {
        switch status {
        case .running: return "実行中"
        case .starting: return "起動中"
        case .error: return "エラー"
        case .stopped: return "停止中"
        }
    }
}
