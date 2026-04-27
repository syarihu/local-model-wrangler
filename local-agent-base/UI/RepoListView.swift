import SwiftUI

struct RepoListView: View {
    @ObservedObject var repoService: RepoService
    @State private var selectedRepoID: String?
    @State private var showAddSheet = false
    @State private var isCloning = false

    var body: some View {
        HSplitView {
            repoListPane
                .frame(minWidth: 260, idealWidth: 300)
                .layoutPriority(0)

            detailPane
                .frame(minWidth: 400, maxWidth: .infinity, maxHeight: .infinity)
                .layoutPriority(1)
        }
    }

    // MARK: - List Pane

    private var repoListPane: some View {
        VStack(spacing: 0) {
            List(repoService.sortedRepos, id: \.0, selection: $selectedRepoID) { key, repo in
                HStack {
                    cloneStatusIcon(repo.cloneStatus)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(repo.name)
                            .fontWeight(.medium)
                        Text(repo.repoType.rawValue)
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                }
                .tag(key)
            }
            .listStyle(.sidebar)

            Divider()

            HStack {
                Button {
                    repoService.initializeDefaults()
                } label: {
                    Label("初期化", systemImage: "arrow.counterclockwise")
                }
                .help("デフォルトリポジトリを登録")

                Button {
                    isCloning = true
                    Task {
                        await repoService.cloneAll()
                        isCloning = false
                    }
                } label: {
                    if isCloning {
                        ProgressView()
                            .controlSize(.small)
                    } else {
                        Label("一括クローン", systemImage: "arrow.down.circle")
                    }
                }
                .disabled(isCloning)
                .help("未クローンのリポジトリを一括クローン")

                Spacer()

                Button {
                    showAddSheet = true
                } label: {
                    Image(systemName: "plus")
                }
                .help("リポジトリを追加")
            }
            .padding(8)
        }
        .sheet(isPresented: $showAddSheet) {
            AddRepoSheet(repoService: repoService, isPresented: $showAddSheet)
        }
    }

    // MARK: - Detail Pane

    @ViewBuilder
    private var detailPane: some View {
        if let repoID = selectedRepoID, let repo = repoService.reposConfig.repos[repoID] {
            RepoDetailView(
                repoID: repoID,
                repo: repo,
                repoService: repoService
            )
            .id(repoID)
        } else {
            ContentUnavailableView(
                "リポジトリを選択",
                systemImage: "folder",
                description: Text("一覧からリポジトリを選択してください")
            )
        }
    }

    private func cloneStatusIcon(_ status: CloneStatus) -> some View {
        switch status {
        case .cloned:
            return AnyView(Image(systemName: "checkmark.circle.fill").foregroundColor(.green))
        case .cloning:
            return AnyView(ProgressView().controlSize(.small))
        case .notCloned:
            return AnyView(Image(systemName: "circle").foregroundColor(.secondary))
        case .error:
            return AnyView(Image(systemName: "exclamationmark.triangle.fill").foregroundColor(.red))
        }
    }
}

// MARK: - Add Repo Sheet

private struct AddRepoSheet: View {
    @ObservedObject var repoService: RepoService
    @Binding var isPresented: Bool

    @State private var id = ""
    @State private var name = ""
    @State private var gitURL = ""
    @State private var branch = ""
    @State private var repoType: RepoType = .other

    var body: some View {
        VStack(spacing: 16) {
            Text("リポジトリを追加")
                .font(.headline)

            Form {
                TextField("ID (一意な識別子)", text: $id)
                TextField("表示名", text: $name)
                TextField("Git URL", text: $gitURL)
                TextField("ブランチ (省略可)", text: $branch)
                Picker("タイプ", selection: $repoType) {
                    ForEach(RepoType.allCases, id: \.self) { type in
                        Text(type.rawValue).tag(type)
                    }
                }
            }

            HStack {
                Button("キャンセル") { isPresented = false }
                    .keyboardShortcut(.cancelAction)
                Spacer()
                Button("追加") {
                    let repo = RepoConfig(
                        id: id,
                        name: name,
                        gitURL: gitURL,
                        branch: branch.isEmpty ? nil : branch,
                        repoType: repoType,
                        isDefault: false,
                        cloneStatus: .notCloned
                    )
                    repoService.addRepo(repo)
                    isPresented = false
                }
                .keyboardShortcut(.defaultAction)
                .buttonStyle(.borderedProminent)
                .disabled(id.isEmpty || name.isEmpty || gitURL.isEmpty)
            }
        }
        .padding()
        .frame(width: 450)
    }
}
