import SwiftUI

struct RepoDetailView: View {
    let repoID: String
    let repo: RepoConfig
    @ObservedObject var repoService: RepoService

    @State private var editName: String = ""
    @State private var editGitURL: String = ""
    @State private var editBranch: String = ""
    @State private var editLocalPath: String = ""
    @State private var editRepoType: RepoType = .other
    @State private var editBuildCommand: String = ""
    @State private var isCloning = false
    @State private var isPulling = false
    @State private var isBuilding = false
    @State private var showDeleteConfirm = false

    var body: some View {
        Form {
            Section("基本情報") {
                LabeledContent("ID") {
                    Text(repoID)
                        .textSelection(.enabled)
                        .foregroundColor(.secondary)
                }
                TextField("表示名", text: $editName)
                TextField("Git URL", text: $editGitURL)
                TextField("ブランチ", text: $editBranch)
                TextField("ローカルパス (省略可)", text: $editLocalPath)
                Picker("タイプ", selection: $editRepoType) {
                    ForEach(RepoType.allCases, id: \.self) { type in
                        Text(type.rawValue).tag(type)
                    }
                }
            }

            Section("状態") {
                LabeledContent("クローン状態") {
                    statusBadge
                }
                LabeledContent("ローカルパス") {
                    let url = repoService.repoLocalURL(for: repo)
                    Text(url.path)
                        .textSelection(.enabled)
                        .font(.system(.body, design: .monospaced))
                        .foregroundColor(.secondary)
                }
            }

            Section("アクション") {
                HStack(spacing: 12) {
                    if repo.cloneStatus == .cloned {
                        Button {
                            isPulling = true
                            Task {
                                await repoService.pullRepo(id: repoID)
                                isPulling = false
                            }
                        } label: {
                            if isPulling {
                                ProgressView().controlSize(.small)
                            } else {
                                Label("Pull", systemImage: "arrow.down")
                            }
                        }
                        .disabled(isPulling)
                    } else {
                        Button {
                            isCloning = true
                            Task {
                                await repoService.cloneRepo(id: repoID)
                                isCloning = false
                            }
                        } label: {
                            if isCloning {
                                ProgressView().controlSize(.small)
                            } else {
                                Label("Clone", systemImage: "arrow.down.circle")
                            }
                        }
                        .disabled(isCloning || repo.cloneStatus == .cloning)
                    }

                    Spacer()

                    Button(role: .destructive) {
                        showDeleteConfirm = true
                    } label: {
                        Label("削除", systemImage: "trash")
                    }
                }
            }

            if editRepoType == .llamaCpp {
                buildSection
            }

            if let log = repoService.buildLog[repoID], !log.isEmpty {
                Section("ログ") {
                    ScrollView {
                        Text(log.joined(separator: "\n"))
                            .font(.system(.caption, design: .monospaced))
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .frame(maxHeight: 200)
                    .background(Color.black.opacity(0.05))
                    .cornerRadius(4)
                }
            }

            Section {
                HStack {
                    Spacer()
                    Button("リセット") { loadRepo() }
                    Button("保存") { saveRepo() }
                        .keyboardShortcut(.defaultAction)
                        .buttonStyle(.borderedProminent)
                }
            }
        }
        .formStyle(.grouped)
        .onAppear { loadRepo() }
        .alert("リポジトリを削除しますか？", isPresented: $showDeleteConfirm) {
            Button("キャンセル", role: .cancel) {}
            Button("設定のみ削除") {
                repoService.deleteRepo(id: repoID)
            }
            Button("ファイルも削除", role: .destructive) {
                repoService.deleteRepo(id: repoID, deleteFiles: true)
            }
        } message: {
            Text("「\(repo.name)」を削除します。ファイルも一緒に削除しますか？")
        }
    }

    // MARK: - Build Section

    private var buildSection: some View {
        Section("ビルド") {
            TextField("ビルドコマンド", text: $editBuildCommand)
                .font(.system(.body, design: .monospaced))

            Button {
                isBuilding = true
                var updated = repo
                updated.buildCommand = editBuildCommand.isEmpty ? nil : editBuildCommand
                repoService.updateRepo(updated)
                Task {
                    await repoService.buildRepo(id: repoID)
                    isBuilding = false
                }
            } label: {
                if isBuilding {
                    HStack {
                        ProgressView().controlSize(.small)
                        Text("ビルド中...")
                    }
                } else {
                    Label("ビルド", systemImage: "hammer")
                }
            }
            .disabled(isBuilding || repo.cloneStatus != .cloned)
        }
    }

    // MARK: - Status Badge

    private var statusBadge: some View {
        HStack(spacing: 4) {
            switch repo.cloneStatus {
            case .cloned:
                Image(systemName: "checkmark.circle.fill").foregroundColor(.green)
                Text("クローン済み")
            case .cloning:
                ProgressView().controlSize(.small)
                Text("クローン中...")
            case .notCloned:
                Image(systemName: "circle").foregroundColor(.secondary)
                Text("未クローン")
            case .error:
                Image(systemName: "exclamationmark.triangle.fill").foregroundColor(.red)
                Text("エラー")
            }
        }
    }

    // MARK: - Load / Save

    private func loadRepo() {
        editName = repo.name
        editGitURL = repo.gitURL
        editBranch = repo.branch ?? ""
        editLocalPath = repo.localPath ?? ""
        editRepoType = repo.repoType
        editBuildCommand = repo.buildCommand ?? ""
    }

    private func saveRepo() {
        var updated = repo
        updated.name = editName
        updated.gitURL = editGitURL
        updated.branch = editBranch.isEmpty ? nil : editBranch
        updated.localPath = editLocalPath.isEmpty ? nil : editLocalPath
        updated.repoType = editRepoType
        updated.buildCommand = editBuildCommand.isEmpty ? nil : editBuildCommand
        repoService.updateRepo(updated)
    }
}
