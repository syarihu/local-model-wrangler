import SwiftUI

/// Settings dialog shown before starting a benchmark. Lets you review/edit
/// slug / iterations / prompt / warmup together before hitting "start".
/// Switching the slug auto-loads `defaultPrompt(for:)`, but won't overwrite a
/// prompt the user has hand-edited (guarded by the `promptDirty` flag).
struct BenchDialogView: View {
    @Binding var isPresented: Bool
    /// The target IDs selected by the "current chat session" at the moment the
    /// dialog opens. Used as the source for the default checkmarks. If empty,
    /// all targets are initially selected (= so the exploration the bench
    /// prompt assumes can be run right away).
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
    /// Flag set when `prompt` is rewritten programmatically (auto-overwrite on
    /// slug switch / "reset to preset"). Used by `onChange(of: prompt)` to tell
    /// whether a change came from user editing. Without it, the onChange right
    /// after "reset to preset" would flip promptDirty back to true.
    @State private var suppressPromptDirty: Bool = false
    @State private var selectedTargetIDs: Set<UUID> = []
    @State private var didInitTargets: Bool = false

    private var resolvedSlug: String {
        useCustomSlug ? customSlug.trimmingCharacters(in: .whitespacesAndNewlines) : slug
    }

    /// The set of target IDs that actually exist in `targetService` right now.
    /// `session.targetIDs` can retain orphaned IDs of deleted targets (=
    /// because `ExplorationTargetService.delete` doesn't clean up elsewhere).
    /// Always intersect with this live set in both `canStart` and
    /// `BenchConfig.targetIDs` to prevent the regression where start succeeds
    /// despite 0 selected in the UI and fires empty with `selectedTargets = []`.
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
                    // Intersect with live targets at start time too. Guards the
                    // race that `canStart` can't catch (= a target deleted while
                    // the dialog is shown) as a last resort.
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
            // Only on first appearance, fill via "current session's selection →
            // full check if empty". On subsequent appearances, preserve what the
            // user touched without closing the dialog. `initialTargetIDs` may
            // contain orphaned IDs of deleted targets (because
            // `ExplorationTargetService.delete` doesn't clean up the session
            // side), so always intersect with live IDs before adopting them.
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
                    // Spell out the reason the start button is disabled within
                    // the target section. Just disabling the button without
                    // conveying why is poor UX.
                    Text("⚠ 少なくとも 1 件選択してください (semantic_search / read_file の scope に使われます)")
                        .font(.caption)
                        .foregroundColor(.orange)
                }
                // Checkbox list. Since this is used as the `semantic_search`
                // scope, the start button stays disabled unless at least one is selected.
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
                    // When suppressPromptDirty is set, the change is from a
                    // programmatic update, so don't mark dirty. The flag is
                    // consumed and cleared by this single event.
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

    /// Helper for updating `prompt` programmatically. If the value doesn't
    /// change, `onChange` won't fire, so don't leave `suppressPromptDirty` set —
    /// clear it immediately. Assigning directly without going through this would
    /// leave the flag stuck after a same-value reset, silently ignoring the
    /// next single user edit.
    private func setPromptProgrammatically(_ newValue: String) {
        if prompt == newValue {
            // Same value means onChange won't fire, so no need to set the flag.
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
