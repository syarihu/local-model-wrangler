import SwiftUI

/// ベンチマーク開始前の設定ダイアログ。slug / iterations / プロンプト / warmup を
/// 一括で確認・編集してから「開始」する。slug を切り替えると `defaultPrompt(for:)`
/// を自動で読み込むが、ユーザーが手で書き換えた場合は上書きしない (`promptDirty`
/// フラグで保護)。
struct BenchDialogView: View {
    @Binding var isPresented: Bool
    /// ダイアログを開いた時点で「現在のチャットセッション」が選択している
    /// target ID。デフォルトのチェックを入れる元データとして使う。空なら
    /// 全 target を初期選択する (= ベンチプロンプトが想定する exploration を
    /// すぐ走らせられる状態にする)。
    let initialTargetIDs: Set<UUID>
    let onStart: (BenchConfig) -> Void

    @ObservedObject var targetService: ExplorationTargetService = .shared

    @State private var slug: String = BenchConfig.defaultSlug
    @State private var iterations: Int = 5
    @State private var prompt: String = BenchConfig.defaultPrompt(for: BenchConfig.defaultSlug)
    @State private var warmupPrompt: String = BenchConfig.defaultWarmupPrompt
    @State private var customSlug: String = ""
    @State private var useCustomSlug: Bool = false
    @State private var promptDirty: Bool = false
    /// プログラム更新 (slug 切替時の自動上書き / 「プリセットに戻す」) で `prompt`
    /// を書き換える時に立てるフラグ。`onChange(of: prompt)` から見て「ユーザー編集
    /// 由来かどうか」を区別するために使う。これがないと「プリセットに戻す」直後の
    /// onChange で promptDirty が再度 true に戻ってしまう。
    @State private var suppressPromptDirty: Bool = false
    @State private var selectedTargetIDs: Set<UUID> = []
    @State private var didInitTargets: Bool = false

    private var resolvedSlug: String {
        useCustomSlug ? customSlug.trimmingCharacters(in: .whitespacesAndNewlines) : slug
    }

    /// 現在 `targetService` に実在する target ID 集合。`session.targetIDs` には
    /// 削除済みの孤児 ID が残っていることがある (= `ExplorationTargetService.delete`
    /// は他の場所をクリーンアップしないため)。`canStart` / `BenchConfig.targetIDs`
    /// 両方で必ずこの実在集合と intersect させて、UI 上 0 件選択なのに開始が
    /// 通って `selectedTargets = []` で空打ちになる再発を防ぐ。
    private var liveSelectedTargetIDs: Set<UUID> {
        let existing = Set(targetService.targets.map(\.id))
        return selectedTargetIDs.intersection(existing)
    }

    private var canStart: Bool {
        !resolvedSlug.isEmpty &&
            !prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
            iterations >= 1 &&
            !liveSelectedTargetIDs.isEmpty
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("ベンチマーク開始")
                    .font(.title3.bold())
                Spacer()
                Button("キャンセル") { isPresented = false }
                    .keyboardShortcut(.cancelAction)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)

            Divider()

            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    slugSection
                    iterationsSection
                    targetsSection
                    promptSection
                    warmupSection
                    notesSection
                }
                .padding(16)
            }

            Divider()

            HStack {
                Spacer()
                Button("開始") {
                    // 開始時にも実在 target で intersect。`canStart` で弾けない
                    // race (= ダイアログ表示中に target が削除された) を最後に
                    // ガードする。
                    onStart(BenchConfig(
                        slug: resolvedSlug,
                        iterations: iterations,
                        prompt: prompt,
                        warmupPrompt: warmupPrompt,
                        targetIDs: Array(liveSelectedTargetIDs)
                    ))
                    isPresented = false
                }
                .keyboardShortcut(.defaultAction)
                .buttonStyle(.borderedProminent)
                .disabled(!canStart)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
        }
        .frame(width: 640, height: 700)
        .onAppear {
            // 初回だけ「現在セッションの選択 → 空ならフルチェック」で埋める。
            // 2 回目以降は dialog を閉じずにユーザーが触った状態を保持する。
            // `initialTargetIDs` には削除済みの孤児 ID が混ざりうる
            // (`ExplorationTargetService.delete` がセッション側を掃除しないため)
            // ので、必ず実在 ID と intersect してから採用する。
            guard !didInitTargets else { return }
            didInitTargets = true
            let existing = Set(targetService.targets.map(\.id))
            let normalized = initialTargetIDs.intersection(existing)
            if !normalized.isEmpty {
                selectedTargetIDs = normalized
            } else {
                selectedTargetIDs = existing
            }
        }
    }

    private var slugSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("bench_slug")
                .font(.headline)
            Picker("プリセット", selection: $slug) {
                ForEach(BenchConfig.presetSlugs, id: \.self) { preset in
                    Text(preset).tag(preset)
                }
            }
            .pickerStyle(.menu)
            .disabled(useCustomSlug)
            .onChange(of: slug) { _, newSlug in
                if !promptDirty {
                    setPromptProgrammatically(BenchConfig.defaultPrompt(for: newSlug))
                }
            }

            Toggle("カスタム slug を使う", isOn: $useCustomSlug)
                .toggleStyle(.checkbox)
            if useCustomSlug {
                TextField("custom-slug", text: $customSlug)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(.body, design: .monospaced))
            }
        }
    }

    private var iterationsSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("反復回数")
                .font(.headline)
            HStack {
                Stepper(value: $iterations, in: 1 ... 30) {
                    Text("\(iterations) 回")
                        .frame(minWidth: 60, alignment: .leading)
                }
                .fixedSize()
                Text("(README 推奨: medium = 5、shallow-explore = 5-10)")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
        }
    }

    private var targetsSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("対象 (target)")
                    .font(.headline)
                Spacer()
                Button("全選択") {
                    selectedTargetIDs = Set(targetService.targets.map(\.id))
                }
                .buttonStyle(.borderless)
                .font(.caption)
                .disabled(targetService.targets.isEmpty)
                Button("全解除") {
                    selectedTargetIDs = []
                }
                .buttonStyle(.borderless)
                .font(.caption)
                .disabled(selectedTargetIDs.isEmpty)
            }
            if targetService.targets.isEmpty {
                Text("登録済みの target がありません (チャット画面から追加してください)")
                    .font(.caption)
                    .foregroundColor(.secondary)
            } else {
                if liveSelectedTargetIDs.isEmpty {
                    // 開始ボタンの disable 理由を target セクション内で明示する。
                    // ボタンだけ無効化されても理由が伝わらないと UX が悪い。
                    Text("⚠ 少なくとも 1 件選択してください (semantic_search / read_file の scope に使われます)")
                        .font(.caption)
                        .foregroundColor(.orange)
                }
                // チェックボックス一覧。`semantic_search` のスコープに使うので
                // 1 件以上選ばせないと開始ボタンを disable にしてある。
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(targetService.targets) { target in
                        Toggle(isOn: Binding(
                            get: { selectedTargetIDs.contains(target.id) },
                            set: { isOn in
                                if isOn {
                                    selectedTargetIDs.insert(target.id)
                                } else {
                                    selectedTargetIDs.remove(target.id)
                                }
                            }
                        )) {
                            HStack(spacing: 6) {
                                Text(target.name)
                                Text(target.path)
                                    .font(.caption)
                                    .foregroundColor(.secondary)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                            }
                        }
                        .toggleStyle(.checkbox)
                    }
                }
                .padding(8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.secondary.opacity(0.05))
                .cornerRadius(4)
            }
        }
    }

    private var promptSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("ベンチプロンプト")
                    .font(.headline)
                Spacer()
                Button("プリセットに戻す") {
                    setPromptProgrammatically(BenchConfig.defaultPrompt(for: slug))
                    promptDirty = false
                }
                .buttonStyle(.borderless)
                .font(.caption)
            }
            TextEditor(text: $prompt)
                .font(.system(.body, design: .monospaced))
                .frame(minHeight: 140, maxHeight: 200)
                .border(Color.secondary.opacity(0.3))
                .onChange(of: prompt) { _, _ in
                    // suppressPromptDirty が立っている時はプログラム更新由来なので
                    // dirty 化しない。フラグはこの 1 イベントで使い切って解除する。
                    if suppressPromptDirty {
                        suppressPromptDirty = false
                    } else {
                        promptDirty = true
                    }
                }
        }
    }

    private var warmupSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("ウォームアップ")
                    .font(.headline)
                Spacer()
                Text("空にすると warmup スキップ")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
            TextEditor(text: $warmupPrompt)
                .font(.system(.body, design: .monospaced))
                .frame(minHeight: 80, maxHeight: 120)
                .border(Color.secondary.opacity(0.3))
        }
    }

    /// `prompt` をプログラム経由で更新するときの helper。値が変わらないなら
    /// `onChange` が発火しないので `suppressPromptDirty` を立てっぱなしにせず即降ろす。
    /// これを通さずに直接代入すると、同値リセット時に flag が握り潰された状態で残り、
    /// 次のユーザー編集 1 回ぶんを silently ignore する事故になる。
    private func setPromptProgrammatically(_ newValue: String) {
        if prompt == newValue {
            // 値が同じなら onChange は発火しない。flag を立てる必要も無い。
            suppressPromptDirty = false
            return
        }
        suppressPromptDirty = true
        prompt = newValue
    }

    private var notesSection: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("挙動メモ")
                .font(.caption.bold())
                .foregroundColor(.secondary)
            Text(
                """
                • 各 run で新規セッションを作成 (履歴汚染防止)
                • warmup の bench_slug は自動で空に → 集計対象外
                • 実行中はチャット入力がロックされ、終了後に自動解除
                • 集計結果は ~/.local-model-wrangler/logs/ に保存
                """
            )
            .font(.caption)
            .foregroundColor(.secondary)
        }
    }
}
