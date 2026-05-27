import AppKit
import SwiftUI

struct ChatView: View {
    @ObservedObject var chatService: ChatService
    @ObservedObject var processManager: ProcessManager
    @ObservedObject var configService: ConfigService
    @ObservedObject var targetService: ExplorationTargetService = .shared
    @ObservedObject var slashCommands: SlashCommandService = .shared
    /// 高頻度な progress 更新は `semanticIndex.progress` 側で発火し、こちら本体は
    /// indexing 切り替え (boolean) と targetName のみ。`IndexingBannerView` だけが
    /// progress を購読することで、ChatView 全体が file 毎に再評価されない。
    @ObservedObject var semanticIndex: SemanticIndexService = .shared
    @ObservedObject var gitBranches: GitBranchService = .shared
    /// 承認待ちのインラインパネル表示を駆動するための購読。`pending` が変わると
    /// `inputArea` ↔ `InlineApprovalPanel` が入れ替わる。
    @ObservedObject var approvalService: WriteApprovalService = .shared
    /// ベンチマーク実行中はユーザーの手動入力をロックして、ベンチが回している
    /// `chat.send(...)` ループに手動メッセージが割り込まないようにする。
    @ObservedObject var benchRunner: BenchRunnerService = .shared
    /// Cmd+= / Cmd+- / Cmd+0 でチャットの表示をスケーリング。永続化と
    /// `NSEvent` キー監視の install/remove はサービス内部で
    /// `SettingsWindowState.selectedTab` と `NSWindow.willClose` を購読して
    /// 自律的に駆動するので、view 側は購読 (`@ObservedObject`) のみで済む。
    @ObservedObject var fontScale: ChatFontScaleService = .shared

    @State private var inputText: String = ""
    @State private var showManageTargets: Bool = false
    @State private var slashHighlightIndex: Int = 0
    /// チャットを末尾近くまでスクロールしてるかを `onScrollGeometryChange` で追跡。
    /// ユーザーが上にスクロールしてる間は新メッセージ・ストリーミングトークンで強制
    /// 末尾スクロールしないようにして、巨大履歴での auto-scroll クラッシュ / 応答なし
    /// を防ぐ。
    @State private var isAtBottom: Bool = true
    /// 上にスクロールしてる間に新しいメッセージ / ストリーミング更新が来たら true。
    /// この時だけ「最新へ」ボタンを表示して、ユーザーがクリックすると末尾へ復帰。
    /// `isAtBottom` が true に戻ったら自動的に false に戻る。
    @State private var hasNewBelow: Bool = false
    /// プログラム経由 (「最新へ」ボタン) の scrollTo 実行中は、その動作で発生する
    /// `onScrollGeometryChange` の contentGrew / offsetMoved による追加の scrollTo
    /// を抑止する。ボタン経路 → geometry 経路 → onChange(messages.count) と多重に
    /// scrollTo が積み上がって LazyVStack の中間セルを一気に realize してメイン
    /// スレッドが詰まる「雪だるま」フリーズを防ぐためのフラグ。
    @State private var suppressAutoScroll: Bool = false
    /// ストリーミング中に毎 flush (~30Hz) で `scrollTo("bottom")` を叩くと、
    /// 同時にユーザーがマウスホイールでスクロールしてる時にプログラム scroll と
    /// 競合してメインスレッドが詰まりやすい。`isStreaming` 中だけはこの
    /// timestamp で 100ms throttle して、scroll 競合を起こさないようにする。
    /// 非ストリーミング時 (= 新メッセージ追加で contentGrew) は throttle なしで
    /// 即追従する (頻度が低いのでコスト無視できる)。
    @State private var lastAutoScrollAt: Date = .distantPast
    /// `.autoCommand` モードへ切替えようとしたとき、確認ダイアログを出す
    /// ためのフラグ。承認 UI を間引く強いモードへ移行する前に「LLM が誤って
    /// 安全判定する可能性がある」をユーザーに明示する。
    @State private var pendingAutoCommandConfirmation: Bool = false

    var body: some View {
        // 表示倍率は **semantic zoom** で配る (旧実装の `chatScaled` は
        // `scaleEffect` + `GeometryReader` で AppKit subtree に幾何 transform を
        // 流していたが、`NSTextView` の self-sizing と組み合わせると AppKit の
        // display cycle 整合性チェックで abort する経路があった)。
        // 子 view は `@Environment(\.chatZoom)` で scale を受け取り、`.chatFont`
        // や NSAttributedString 構築時のフォントサイズに直接乗算する。
        // モニタ install / remove は `ChatFontScaleService` が
        // `SettingsWindowState.selectedTab` と `NSWindow.willClose` を購読して
        // 自律管理するので、view 側 lifecycle に依存しない。
        HSplitView {
            sessionListPane
                .frame(minWidth: 200, idealWidth: 240, maxWidth: 320)
                .layoutPriority(0)

            conversationPane
                .frame(minWidth: 400, maxWidth: .infinity, maxHeight: .infinity)
                .layoutPriority(1)
        }
        .environment(\.chatZoom, ChatZoomMetrics(scale: CGFloat(fontScale.scale)))
        .onAppear {
            if chatService.currentSessionID == nil, chatService.sessions.isEmpty {
                _ = chatService.newSession()
            }
            slashCommands.reloadGlobal()
            slashCommands.reloadAllProjects(targets: targetService.targets)
        }
        .onChange(of: targetService.targets) { _, newTargets in
            slashCommands.reloadAllProjects(targets: newTargets)
        }
        .sheet(isPresented: $showManageTargets) {
            ExplorationTargetsManageSheet(service: targetService, isPresented: $showManageTargets)
        }
    }

    // MARK: - Session List

    private var sessionListPane: some View {
        VStack(spacing: 0) {
            List(selection: Binding(
                get: { chatService.currentSessionID },
                set: { chatService.currentSessionID = $0 }
            )) {
                ForEach(chatService.sessions) { session in
                    SessionRow(session: session, chatService: chatService)
                }
            }
            .listStyle(.sidebar)

            Divider()

            HStack {
                Button {
                    _ = chatService.newSession()
                } label: {
                    Label("新規", systemImage: "plus")
                }
                Spacer()
            }
            .padding(8)
        }
    }

    // MARK: - Conversation

    @ViewBuilder
    private var conversationPane: some View {
        if let sessionID = chatService.currentSessionID,
           let session = chatService.session(id: sessionID)
        {
            // `ChatSession` を class 化したので、`session.messages` 等の更新は
            // `chatService.sessions` 配列の publish を発火させなくなった。代わりに
            // この `ObservingSession` 経由で session 自身を購読することで、
            // 変更があったときだけ会話 pane の content closure を再評価する。
            // 結果として親 `ChatView` の body は session list 増減・currentSessionID
            // 変更・isStreaming トグル等の低頻度イベントだけで再評価される。
            ObservingSession(session: session) {
                // body 内で複数箇所に渡って使うので 1 度だけ計算しておく。
                // 旧コードは `currentSlashSuggestions` を 3 箇所から個別に呼んで
                // 同じマージ処理を都度走らせていた。
                let suggestions = currentSlashSuggestions
                VStack(spacing: 0) {
                    serverStatusBar
                    Divider()
                    messagesArea(session: session)
                    // turn 進行状態 (タイマー / 継続バナー) は `ChatTurnState` を
                    // 単独で観測する小さい view にまとめる。`session.turnState.X`
                    // の更新で `ObservingSession` 全体 (= `messagesArea` の
                    // displayMessages 再構築を含む) を再評価しないために分離。
                    TurnChromeView(
                        turnState: session.turnState,
                        isStreaming: chatService.isStreaming,
                        maxToolRounds: chatService.maxToolRounds,
                        onContinue: { continueConversation(session: session) }
                    )
                    Divider()
                    modeBar(session: session)
                    targetBar(session: session)
                    StatsBarView()
                    if !suggestions.isEmpty {
                        Divider()
                        slashSuggestionsView(suggestions: suggestions, session: session)
                    }
                    if semanticIndex.isIndexing {
                        Divider()
                        indexingBanner
                    }
                    // mutating ツール (`git_commit` 等) が承認待ちでこのセッション
                    // 由来のリクエストが立っているときだけ、入力欄を承認パネルに
                    // 差し替える。他セッション由来の pending は何も表示しない。
                    if let pending = approvalService.pending, pending.sessionID == sessionID {
                        InlineApprovalPanel(
                            pending: pending,
                            onApprove: { approvalService.resolveCurrent(approved: true) },
                            onDeny: { message in
                                approvalService.resolveCurrent(approved: false, message: message)
                            }
                        )
                    } else {
                        inputArea(slashActive: !suggestions.isEmpty)
                    }
                }
            }
        } else {
            ContentUnavailableView(
                "チャットを開始",
                systemImage: "bubble.left.and.bubble.right",
                description: Text("「+ 新規」でチャットを開始できます")
            )
        }
    }

    private var serverStatusBar: some View {
        HStack(spacing: 8) {
            if let model = configService.selectedModel(), processManager.status == .running {
                Image(systemName: "circle.fill")
                    .foregroundColor(.green)
                    .chatFont(.caption)
                Text("\(model.name) · \(serverEndpoint())")
                    .chatFont(.caption)
                    .foregroundColor(.secondary)
            } else {
                Image(systemName: "circle")
                    .foregroundColor(.secondary)
                    .chatFont(.caption)
                Text("サーバー停止中（サーバー管理タブから起動してください）")
                    .chatFont(.caption)
                    .foregroundColor(.secondary)
            }
            Spacer()

            if let error = chatService.lastError {
                Label(error, systemImage: "exclamationmark.triangle.fill")
                    .chatFont(.caption)
                    .foregroundColor(.red)
                    .lineLimit(1)
            }

            // 既定値 (.large = 100%) のときは表示しない。Cmd+/-/0 で変更したときだけ
            // 現在倍率を見せて、設定が反映されてるか即座に確認できるようにする。
            if !fontScale.isAtDefault {
                HStack(spacing: 4) {
                    Image(systemName: "textformat.size")
                        .chatFont(.caption2)
                    Text(fontScale.displayPercent)
                        .chatFont(.caption2, monospacedDigit: true)
                }
                .foregroundColor(.secondary)
                .help("Cmd+= 拡大 / Cmd+- 縮小 / Cmd+0 リセット")
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
    }

    private func continueConversation(session: ChatSession) {
        guard !chatService.isStreaming, !semanticIndex.isIndexing, let url = activeServerURL() else { return }
        let selectedTargets = targetService.targets.filter { session.targetIDs.contains($0.id) }
        chatService.continueConversation(
            baseURL: url,
            modelName: modelIdentifier(),
            targets: selectedTargets
        )
    }

    /// セッション権限モードのセグメント。最初の user msg が入る前だけ変更可能。
    /// ロック後はセグメントを disabled にして、右側に「この mode で新規チャット」
    /// ボタンを置いて切替の動線を出す。
    private func modeBar(session: ChatSession) -> some View {
        let locked = session.isLockedForSettingsChange
        // session.mode を SwiftUI Picker と双方向バインディングする。
        // `.autoCommand` への切替だけは確認ダイアログを挟む: 不可逆ではない
        // が「LLM が誤って安全判定する可能性がある」モードに入る前の最終
        // 確認をユーザーに求める。
        let modeBinding = Binding<SessionMode>(
            get: { session.mode },
            set: { newValue in
                guard !session.isLockedForSettingsChange else { return }
                if newValue == .autoCommand, session.mode != .autoCommand {
                    pendingAutoCommandConfirmation = true
                    return // 確認後に session.mode へ反映する
                }
                session.mode = newValue
            }
        )
        return VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 8) {
                Image(systemName: session.mode.iconSystemName)
                    .foregroundColor(.secondary)
                    .chatFont(.caption)
                Picker("モード", selection: modeBinding) {
                    ForEach(SessionMode.allCases, id: \.self) { mode in
                        Text(mode.label).tag(mode)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .disabled(locked)
                .help(locked
                    ? "モードは最初の発言前にだけ変更できます。プロンプトキャッシュ保護のためロックされます。"
                    : "このセッションで LLM に許可する操作の範囲を選択")
                .fixedSize()

                if locked {
                    // このセッション由来の承認待ちがある状態で session を
                    // 切り替えると、承認パネルが他セッションに隠れて mutating
                    // tool の Task が無期限に suspend する。pending が解決する
                    // までは「新規」ボタンを disable して、ユーザーには既存
                    // パネルでの承認 / 却下を促す。
                    let hasPendingApprovalHere = approvalService.pending?.sessionID == session.id
                    Button {
                        let newID = chatService.newSession(mode: session.mode)
                        chatService.currentSessionID = newID
                    } label: {
                        Label("この mode で新規", systemImage: "plus.bubble")
                            .chatFont(.caption)
                    }
                    .buttonStyle(.borderless)
                    .disabled(hasPendingApprovalHere)
                    .help(hasPendingApprovalHere
                        ? "承認待ちのツール呼び出しがあります。先に承認 / 却下してから新規セッションを開いてください。"
                        : "現在のモードで新しいセッションを開いて切り替えます")
                }

                Spacer()
            }
            if locked {
                Text("発言開始後はモード・対象を変更できません。新規セッションを開いて切り替えてください。")
                    .chatFont(.caption2)
                    .foregroundColor(.secondary)
                    .padding(.leading, 22) // icon 分インデント
            }
            // 自動実行モード時は常設の警告バナーを出す。承認 UI を間引く
            // ぶん、ユーザーが「いまこのセッションは自動実行が走り得る」
            // 状態を一目で把握できるようにする。
            if session.mode == .autoCommand {
                HStack(spacing: 6) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundColor(.orange)
                        .chatFont(.caption2)
                    Text("自動実行モード: **LLM が安全と判断した** コマンドは確認なしで実行されます (LLM の判断は誤る可能性があります)。git_commit / git_create_branch / git_push / gh_pr_create と、コード側 deny-list (sudo / rm -rf 破壊的 / curl|sh / dd / mkfs / system path への chmod -R 等) は引き続き承認 UI を表示します。")
                        .chatFont(.caption2)
                        .foregroundColor(.primary)
                        .lineLimit(nil)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(Color.orange.opacity(0.10))
                .overlay(
                    RoundedRectangle(cornerRadius: 4)
                        .stroke(Color.orange.opacity(0.4), lineWidth: 0.5)
                )
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 4)
        .alert("自動実行モードに切り替えますか?", isPresented: $pendingAutoCommandConfirmation) {
            Button("切り替える", role: .destructive) {
                session.mode = .autoCommand
            }
            Button("キャンセル", role: .cancel) {}
        } message: {
            Text("自動実行モードでは、LLM が「安全」と判断したコマンドは確認ダイアログなしで実行されます。LLM の安全判定は誤る可能性があり、付随的な副作用 (環境改変・ネットワーク通信・パッケージインストール時の postinstall script 等) を見逃すリスクがあります。\n\n破壊的なパターン (sudo / rm -rf / curl|sh / dd / mkfs / system path への chmod -R 等) と remote 操作 (git_commit / git_create_branch / git_push / gh_pr_create) は引き続き承認 UI を表示します。\n\nこのモードは、信頼できる作業ディレクトリで自動化を加速したい場合のみ使ってください。")
        }
    }

    private func targetBar(session: ChatSession) -> some View {
        // ベンチ実行中は target 選択を変えると run 間で `semantic_search` の scope
        // が揺れて再現性が壊れるので、Menu 全体と「対象を管理…」も含めて操作不能に
        // する。bench 完了後 (`benchRunner.isRunning == false`) で復帰。
        // session 開始 (= user msg 1 件以上) 後の target 変更は system prompt の
        // 中身を書き換えて llama.cpp の prompt cache prefix を位置 0 から壊す
        // (実測 200s 級スパイク)。SessionMode と同じ理由で、最初の発話前だけ
        // 変更可能にロックする。
        let lockedByBench = benchRunner.isRunning
        let lockedBySession = session.isLockedForSettingsChange
        let locked = lockedByBench || lockedBySession
        let lockReason: String? = lockedByBench
            ? "ベンチ実行中は変更できません"
            : (lockedBySession ? "対象は最初の発言前にだけ変更できます。新規セッションを作成してください。" : nil)
        return HStack(spacing: 8) {
            Image(systemName: "folder")
                .foregroundColor(.secondary)
                .chatFont(.caption)

            Menu {
                if !session.targetIDs.isEmpty {
                    Button {
                        chatService.clearTargets(sessionID: session.id)
                    } label: {
                        Label("選択をクリア", systemImage: "xmark.circle")
                    }
                    Divider()
                }

                if targetService.targets.isEmpty {
                    Text("対象が登録されていません")
                } else {
                    // top-level 抽出と「親→子配列」のグルーピングを 1 パスで作る。
                    // 旧コードは parent ごとに全 targets を再度 filter していて、
                    // O(M^2) になっていた。
                    let tree = targetTree()
                    ForEach(tree.topLevel) { parent in
                        Button {
                            toggleTargetTree(session: session, parent: parent)
                        } label: {
                            HStack {
                                if session.targetIDs.contains(parent.id) {
                                    Image(systemName: "checkmark")
                                }
                                Text(targetDisplayName(for: parent))
                            }
                        }
                        let children = tree.childrenByParent[parent.id] ?? []
                        ForEach(children) { child in
                            Button {
                                chatService.toggleTarget(sessionID: session.id, targetID: child.id)
                            } label: {
                                HStack {
                                    if session.targetIDs.contains(child.id) {
                                        Image(systemName: "checkmark")
                                    }
                                    // ツリー文字 + インデントで親子関係を視覚化。
                                    // SwiftUI Menu はネイティブのインデントを持たないので unicode で代用。
                                    Text("    └ \(targetDisplayName(for: child))")
                                }
                            }
                        }
                    }
                }

                Divider()

                Button {
                    showManageTargets = true
                } label: {
                    Label("対象を管理…", systemImage: "gearshape")
                }
            } label: {
                HStack(spacing: 4) {
                    Text(targetLabel(session: session))
                        .fontWeight(session.targetIDs.isEmpty ? .regular : .medium)
                        .foregroundColor(session.targetIDs.isEmpty ? .secondary : .primary)
                    Image(systemName: "chevron.down")
                        .chatFont(.caption2)
                        .foregroundColor(.secondary)
                }
                .chatFont(.caption)
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .disabled(locked)
            .help(lockReason ?? "")

            Spacer()

            Button {
                showManageTargets = true
            } label: {
                Image(systemName: "gearshape")
                    .foregroundColor(.secondary)
                    .chatFont(.caption)
            }
            .buttonStyle(.borderless)
            .help(lockReason ?? "対象を管理")
            .disabled(locked)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 4)
    }

    private struct TargetTree {
        let topLevel: [ExplorationTarget]
        let childrenByParent: [UUID: [ExplorationTarget]]
    }

    private func targetTree() -> TargetTree {
        var topLevel: [ExplorationTarget] = []
        var childrenByParent: [UUID: [ExplorationTarget]] = [:]
        for target in targetService.targets {
            if let parentID = target.parentID {
                childrenByParent[parentID, default: []].append(target)
            } else {
                topLevel.append(target)
            }
        }
        return TargetTree(topLevel: topLevel, childrenByParent: childrenByParent)
    }

    private func targetLabel(session: ChatSession) -> String {
        let selected = targetService.targets.filter { session.targetIDs.contains($0.id) }
        if selected.isEmpty {
            return "対象なし"
        } else if selected.count == 1 {
            return targetDisplayName(for: selected[0])
        } else {
            return "\(targetDisplayName(for: selected[0])) 他\(selected.count - 1)件"
        }
    }

    /// 「my-app (main)」の形式で名前 + ブランチを返す。ブランチ未取得時は
    /// 名前のみ。
    private func targetDisplayName(for target: ExplorationTarget) -> String {
        if let branch = gitBranches.branches[target.id] {
            return "\(target.name) (\(branch))"
        }
        return target.name
    }

    /// 親 target をトグルした時に子 (worktree) 達もまとめて同じ状態に揃える。
    /// 「親選択 = ツリー全体」「親解除 = ツリー全体解除」のカスケード挙動。
    /// 個別の子は別ボタンで独立トグル可能なので、これで「親 + 一部子」も実現できる。
    private func toggleTargetTree(session: ChatSession, parent: ExplorationTarget) {
        let willSelect = !session.targetIDs.contains(parent.id)
        chatService.toggleTarget(sessionID: session.id, targetID: parent.id)
        let children = targetService.targets.filter { $0.parentID == parent.id }
        for child in children {
            let childSelected = session.targetIDs.contains(child.id)
            if willSelect != childSelected {
                chatService.toggleTarget(sessionID: session.id, targetID: child.id)
            }
        }
    }

    private func messagesArea(session: ChatSession) -> some View {
        // body は 30Hz 程度で評価されうるので、`filter` + `last(where:)` の二重走査を
        // 1 パスにまとめる。会話履歴が大きいほど効く。
        var displayMessages: [ChatMessage] = []
        displayMessages.reserveCapacity(session.messages.count)
        var lastAssistantID: UUID?
        for message in session.messages {
            switch message.role {
            case .user:
                displayMessages.append(message)
            case .assistant:
                displayMessages.append(message)
                lastAssistantID = message.id
            case .system, .tool:
                continue
            }
        }
        return ScrollViewReader { proxy in
            // 旧実装は `ScrollView + LazyVStack` だったが、この組み合わせは LazyVStack
            // が中間 row を「同期で一気に realize」する性質があり、底から上へ
            // マウスホイールで巻き戻した瞬間に重い `MarkdownText` /
            // `MonospacedTextView` を連続で実体化してメインスレッドが秒単位ブロック
            // していた。`List(.plain)` は macOS 上で `NSTableView` ベースに切り替わり、
            // cell 再利用 + viewport 外の unmount + 増分レイアウトをやってくれる
            // ので、同じ履歴を抱えてもスクロール時の同期 realize 量が大幅に減る。
            //
            // 見た目を旧 `LazyVStack(spacing: 16) + .padding()` に寄せるため、各 row
            // に `listRowInsets` で 8pt 上下 / 16pt 左右、`listRowSeparator(.hidden)`
            // でセパレータ消去、`listRowBackground(Color.clear)` で背景透過、リスト
            // 自体には `scrollContentBackground(.hidden)` を当てている。
            List {
                ForEach(displayMessages) { message in
                    // `MessageRowView` は `@ObservedObject var message` で行単位
                    // の購読範囲を持つ。token append (`message.content += text`)
                    // は session の @Published を発火させないので、変化があった
                    // 行だけが再評価される。
                    MessageRowView(
                        message: message,
                        isStreaming: chatService.isStreaming,
                        isLastAssistant: message.id == lastAssistantID,
                        turnState: session.turnState
                    )
                    .id(message.id)
                    .listRowSeparator(.hidden)
                    .listRowBackground(Color.clear)
                    .listRowInsets(EdgeInsets(top: 8, leading: 16, bottom: 8, trailing: 16))
                }
                // 「合計 X.Xs」フッタは `turnState.lastTurnElapsed` だけを購読する
                // 小さい view に閉じ込める。`session.messages` の append で
                // ObservingSession が再評価されても displayMessages の再構築だけで
                // 済み、フッタ自身の更新は turnState 経由で独立して行われる。
                FinalTurnFooterView(
                    turnState: session.turnState,
                    isStreaming: chatService.isStreaming
                )
                .listRowSeparator(.hidden)
                .listRowBackground(Color.clear)
                .listRowInsets(EdgeInsets(top: 0, leading: 16, bottom: 0, trailing: 16))
                // 末尾追従用の不可視 sentinel。`scrollTo("bottom", anchor: .bottom)` の
                // ターゲット。`displayMessages.last?.id` で代替する手もあったが、
                // streaming 中は最後の assistant 行が高さ可変で「.bottom anchor 付き
                // でその行に scroll」するとフッタを通り過ぎる挙動が読みにくいので、
                // 専用 sentinel を残してフッタの下に置いている。
                Color.clear.frame(height: 1).id("bottom")
                    .listRowSeparator(.hidden)
                    .listRowBackground(Color.clear)
                    .listRowInsets(EdgeInsets())
            }
            .listStyle(.plain)
            .scrollContentBackground(.hidden)
            // ユーザーが末尾近くに居るかを追跡し、上にスクロールしてるときは auto-scroll しない
            // ようにする。Slack / Discord などのチャット UI と同じ振る舞い。
            // これを入れないと、上にスクロールした状態でストリーミングトークンが来るたびに末尾へ
            // 強制スクロールが走り、`List` が中間メッセージの再計測を一気に走らせてカクつく。
            //
            // `ChatMessage` を class 化したので、token append は session の
            // @Published を発火させない (= ConversationView の onChange は走らない)。
            // 代わりに「row が成長 → ScrollView contentHeight が伸びた」を geometry
            // change 経由で検知して auto-scroll / hasNewBelow をトリガする。
            .onScrollGeometryChange(for: ScrollSnapshot.self) { geometry in
                ScrollSnapshot(
                    offsetY: geometry.contentOffset.y,
                    contentHeight: geometry.contentSize.height,
                    containerHeight: geometry.containerSize.height
                )
            } action: { old, new in
                // ボタン経由 scrollTo の実行中は、その動作で発生する geometry 変化で
                // 追加の scrollTo / hasNewBelow 変更を起こさない。isAtBottom の
                // 再計算もスキップ (途中位置で false に落ちると後段の geometry
                // event でさらに scrollTo が走り雪だるま化するため)。
                if suppressAutoScroll { return }

                let contentGrew = (new.contentHeight - old.contentHeight) > 1
                let offsetMoved = abs(new.offsetY - old.offsetY) > 1
                // ユーザーが動かしてないのに content が伸びた = ストリーミング更新 or
                // 新メッセージ追加。末尾追従中なら scrollTo、そうでなければ「最新へ」
                // ボタンを出す。messages.count 単独監視は廃止し、この経路に一本化
                // することで 1 ターン中の連続 append (user / assistant placeholder /
                // tool placeholder...) で scrollTo が連発する問題を防ぐ。
                if contentGrew, !offsetMoved {
                    if isAtBottom {
                        // ストリーミング中だけ 100ms throttle。throttle されたチャンクは
                        // 直後の flush で contentHeight がさらに伸びる時に再度 scrollTo
                        // 経路へ来るので、最終的には末尾に追従する。streaming 終了で
                        // FinalTurnFooterView が出る瞬間にも contentGrew が来るので、
                        // ターン末の落ち着き先も漏れない。
                        let shouldThrottle = chatService.isStreaming
                        let now = Date()
                        if !shouldThrottle || now.timeIntervalSince(lastAutoScrollAt) >= 0.1 {
                            lastAutoScrollAt = now
                            proxy.scrollTo("bottom", anchor: .bottom)
                        }
                    } else if !hasNewBelow {
                        withAnimation(.easeIn(duration: 0.15)) { hasNewBelow = true }
                    }
                    return
                }
                // ユーザー操作 / auto-scroll 起因の offset 変化は isAtBottom を再計算。
                let distance = new.contentHeight - (new.offsetY + new.containerHeight)
                let nowAtBottom = distance < 60
                if nowAtBottom != isAtBottom {
                    isAtBottom = nowAtBottom
                    if nowAtBottom {
                        withAnimation(.easeOut(duration: 0.15)) { hasNewBelow = false }
                    }
                }
            }
            .overlay(alignment: .bottom) {
                if hasNewBelow {
                    scrollToLatestButton(proxy: proxy)
                        .padding(.bottom, 12)
                        .transition(.opacity.combined(with: .move(edge: .bottom)))
                }
            }
        }
    }

    /// `onScrollGeometryChange` が old/new を比較できるよう、必要な値を 1 つの
    /// Equatable 値型にまとめる。「コンテンツが伸びた」と「ユーザーが動いた」を
    /// 区別するために contentHeight と offsetY を両方持つ。
    private struct ScrollSnapshot: Equatable {
        let offsetY: CGFloat
        let contentHeight: CGFloat
        let containerHeight: CGFloat
    }

    private func scrollToLatestButton(proxy: ScrollViewProxy) -> some View {
        Button {
            // 上にスクロールしている状態で末尾へ飛ぶと LazyVStack が中間の全
            // メッセージを realize してメインスレッドが長時間ブロックされる。
            // 加えて、その実行中にストリーミングトークンの geometry change が
            // 来ると、追加の scrollTo が積み上がって雪だるま化する。
            //
            // 対策:
            //  - `suppressAutoScroll` を立てて、scrollTo 中に走る geometry handler
            //    の追加 scrollTo を完全に止める。
            //  - 先に `isAtBottom = true` / `hasNewBelow = false` にして UI 状態を
            //    「末尾」確定にし、ボタンの dismiss アニメを scrollTo より先に
            //    流す。
            //  - scrollTo 自体はアニメ無効で snap させ、次の runloop に逃がす。
            //  - 抑止フラグは複数フレーム後に解除して、SwiftUI が scrollTo の
            //    結果を反映し終えた段階で geometry handler の通常追跡に戻す。
            suppressAutoScroll = true
            isAtBottom = true
            if hasNewBelow {
                withAnimation(.easeOut(duration: 0.15)) { hasNewBelow = false }
            }
            Task { @MainActor in
                var transaction = Transaction()
                transaction.disablesAnimations = true
                withTransaction(transaction) {
                    proxy.scrollTo("bottom", anchor: .bottom)
                }
                // scrollTo 完了後の geometry settle イベントが連続で飛んでくる間は
                // 抑止を維持する。LazyVStack の realize が走り切るまでに数フレーム
                // 必要なので、ここはシビアに切らず 0.25s 程度の余裕を持たせる。
                try? await Task.sleep(nanoseconds: 250_000_000)
                suppressAutoScroll = false
            }
        } label: {
            HStack(spacing: 6) {
                Image(systemName: "arrow.down")
                    .chatFont(.caption, weight: .semibold)
                Text("最新へ")
                    .chatFont(.caption, weight: .medium)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(.regularMaterial)
            .clipShape(Capsule())
            .overlay(Capsule().stroke(Color.secondary.opacity(0.25), lineWidth: 0.5))
            .shadow(color: Color.black.opacity(0.15), radius: 4, y: 2)
        }
        .buttonStyle(.plain)
    }

    private func toolCallView(_ call: ToolInvocation) -> some View {
        ToolCallView(call: call)
    }

    /// preassembly で注入されたチャンクを「context: ...」と小さく表示するチップ。
    private var indexingBanner: some View {
        IndexingBannerView(
            targetName: semanticIndex.indexingTargetName,
            progress: semanticIndex.progress
        )
    }

    private func inputArea(slashActive: Bool) -> some View {
        HStack(alignment: .bottom, spacing: 8) {
            ZStack(alignment: .topLeading) {
                if benchRunner.isRunning {
                    Text("ベンチマーク実行中はメッセージを送信できません")
                        .foregroundColor(Color.secondary.opacity(0.6))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 6)
                        .allowsHitTesting(false)
                } else if inputText.isEmpty {
                    Text("メッセージを入力（Enter で送信、Shift+Enter で改行）")
                        .foregroundColor(Color.secondary.opacity(0.6))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 6)
                        .allowsHitTesting(false)
                }
                ChatTextEditor(
                    text: $inputText,
                    onSend: { sendMessage() },
                    slashActive: slashActive,
                    onSlashMove: { delta in moveSlashHighlight(by: delta) },
                    onSlashCommit: { commitHighlightedSlash() },
                    onSlashTab: { completeHighlightedSlash() }
                )
                .padding(.horizontal, 4)
                .padding(.vertical, 2)
                .disabled(benchRunner.isRunning)
            }
            // 改行数に応じて高さを 1〜maxInputLines 行ぶんの間で動的調整。
            // 上限を超えたら内部スクロール (ChatTextEditor の NSScrollView)。
            // maxHeight を SwiftUI に渡すと flexible 解釈で最大まで広がってしまうので、
            // 計算済みの固定高さを `height:` で指定する必要がある。
            .frame(height: dynamicInputHeight)
            .background(Color.secondary.opacity(0.1))
            .cornerRadius(8)

            Button {
                if chatService.isStreaming {
                    chatService.cancelStreaming()
                } else {
                    sendMessage()
                }
            } label: {
                Image(systemName: chatService.isStreaming ? "stop.fill" : "arrow.up.circle.fill")
                    .chatFont(.title2)
                    .foregroundColor(chatService.isStreaming ? .red : .accentColor)
            }
            .buttonStyle(.borderless)
            .disabled(sendButtonDisabled)
        }
        .padding(12)
    }

    /// チャット入力欄の動的高さ。改行数 (`\n`) を行数とみなして 1〜5 行の間で
    /// 拡縮、それ以上は内部スクロールに任せる。長い 1 行が wrap した場合は
    /// 視覚的に複数行になるが、その時は ChatTextEditor の NSScrollView が
    /// 横スクロール無効 + 縦スクロール有効で吸収する。
    private static let inputLineHeight: CGFloat = 18 // body フォントの行高目安
    private static let inputVerticalPadding: CGFloat = 14 // textContainerInset + frame padding 込み
    private static let maxInputLines: Int = 5

    private var dynamicInputHeight: CGFloat {
        let lines = max(1, inputText.components(separatedBy: "\n").count)
        let capped = min(Self.maxInputLines, lines)
        return CGFloat(capped) * Self.inputLineHeight + Self.inputVerticalPadding
    }

    private var sendButtonDisabled: Bool {
        // ストリーミング中は cancel ボタンとして使うので enable。ただしベンチ
        // 実行中はベンチ自身が driver なのでユーザー側の cancel は無効化する
        // (ユーザーは「ベンチ」ボタン横の「中止」ボタンから止める)。
        if benchRunner.isRunning { return true }
        if chatService.isStreaming { return false }
        // フルインデックス中は埋め込みサーバーが GPU、chat 側 llama-server は
        // 停止してるので送信ブロック
        if semanticIndex.isIndexing { return true }
        return inputText.isEmpty || activeServerURL() == nil
    }

    // MARK: - Actions

    private func sendMessage() {
        guard !inputText.isEmpty,
              !chatService.isStreaming,
              !semanticIndex.isIndexing,
              !benchRunner.isRunning,
              let url = activeServerURL() else { return }
        guard let session = chatService.session(id: chatService.currentSessionID ?? UUID()) else { return }
        let selectedTargets = targetService.targets.filter { session.targetIDs.contains($0.id) }
        let allTargets = targetService.targets

        let captured = inputText
        inputText = ""
        slashHighlightIndex = 0

        if let (cmd, args) = slashMatch(in: captured, targetIDs: session.targetIDs) {
            let displayLabel = args.isEmpty ? "/\(cmd.slashName)" : "/\(cmd.slashName) \(args)"
            Task {
                let argSubstituted = slashCommands.expand(cmd, arguments: args)
                let final = await slashCommands.expandShellSubstitutions(
                    in: argSubstituted,
                    targets: allTargets,
                    scope: cmd.scope
                )
                chatService.send(
                    message: final,
                    displayContent: displayLabel,
                    baseURL: url,
                    modelName: modelIdentifier(),
                    targets: selectedTargets
                )
            }
        } else {
            chatService.send(
                message: captured,
                baseURL: url,
                modelName: modelIdentifier(),
                targets: selectedTargets
            )
        }
    }

    // MARK: - Slash command suggestions

    private func slashQuery(in text: String) -> (name: String, args: String)? {
        guard text.hasPrefix("/"), !text.contains("\n") else { return nil }
        let rest = String(text.dropFirst())
        if let firstSpace = rest.firstIndex(where: { $0.isWhitespace }) {
            let name = String(rest[..<firstSpace])
            let args = String(rest[rest.index(after: firstSpace)...])
            return (name, args)
        }
        return (rest, "")
    }

    private func slashMatch(in text: String, targetIDs: [UUID]) -> (SlashCommand, String)? {
        guard let parsed = slashQuery(in: text) else { return nil }
        let candidates = slashCommands.commands(forTargetIDs: targetIDs)
        if let cmd = candidates.first(where: { $0.slashName == parsed.name }) {
            return (cmd, parsed.args)
        }
        return nil
    }

    /// 現在の入力テキストとチャット session に対するサジェスト一覧。
    /// `/cmd ` のように空白以降が始まっていて、cmd 部分が登録済みコマンド名と
    /// 完全一致する場合は「ユーザーは選び終わって引数入力中」と判定して
    /// サジェストを非表示にする (Tab 補完後の自然な挙動)。
    private var currentSlashSuggestions: [SlashCommand] {
        guard let sid = chatService.currentSessionID,
              let session = chatService.session(id: sid),
              let parsed = slashQuery(in: inputText) else { return [] }
        let allCommands = slashCommands.commands(forTargetIDs: session.targetIDs)
        let hasSpace = inputText.dropFirst().contains(where: { $0.isWhitespace })
        if hasSpace, allCommands.contains(where: { $0.slashName == parsed.name }) {
            return []
        }
        return slashCommands.match(query: parsed.name, targetIDs: session.targetIDs, limit: 200)
    }

    /// 候補数より大きくならないよう clamp した highlight。
    private var clampedSlashHighlight: Int {
        let count = currentSlashSuggestions.count
        guard count > 0 else { return 0 }
        return min(max(slashHighlightIndex, 0), count - 1)
    }

    /// 矢印キー上下で highlight を巻きまわしながら移動する。
    private func moveSlashHighlight(by delta: Int) {
        let count = currentSlashSuggestions.count
        guard count > 0 else { return }
        let base = clampedSlashHighlight
        slashHighlightIndex = ((base + delta) % count + count) % count
    }

    /// Enter で highlight 中の候補を確定して送信する。サジェスト無しの時は false を
    /// 返して呼び出し元 (ChatTextEditor) に通常の送信フローを継続させる。
    private func commitHighlightedSlash() -> Bool {
        let suggestions = currentSlashSuggestions
        guard !suggestions.isEmpty else { return false }
        guard let sid = chatService.currentSessionID,
              let session = chatService.session(id: sid) else { return false }
        let cmd = suggestions[clampedSlashHighlight]
        selectSlashCommand(cmd, session: session)
        return true
    }

    /// Tab で highlight 中のコマンド名を入力欄に補完。送信はせず、引数入力に
    /// 移れるよう末尾に空白を入れる。空白入りの状態では currentSlashSuggestions が
    /// 自動的に空配列を返すのでサジェストも閉じる。
    private func completeHighlightedSlash() -> Bool {
        let suggestions = currentSlashSuggestions
        guard !suggestions.isEmpty else { return false }
        let cmd = suggestions[clampedSlashHighlight]
        inputText = "/\(cmd.slashName) "
        slashHighlightIndex = 0
        return true
    }

    private func slashSuggestionsView(suggestions: [SlashCommand], session: ChatSession) -> some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(Array(suggestions.enumerated()), id: \.element.id) { idx, cmd in
                        Button {
                            selectSlashCommand(cmd, session: session)
                        } label: {
                            HStack(spacing: 8) {
                                Text("/\(cmd.slashName)")
                                    .chatFont(.caption, design: .monospaced, weight: .bold)
                                    .foregroundColor(.primary)
                                if let hint = cmd.argumentHint, !hint.isEmpty {
                                    Text(hint)
                                        .chatFont(.caption2, design: .monospaced)
                                        .foregroundColor(.secondary)
                                }
                                if cmd.scopeLabel == "project" {
                                    Text("project")
                                        .chatFont(.caption2)
                                        .padding(.horizontal, 4)
                                        .padding(.vertical, 1)
                                        .background(Color.accentColor.opacity(0.15))
                                        .foregroundColor(.accentColor)
                                        .cornerRadius(3)
                                }
                                Spacer()
                                if let desc = cmd.description, !desc.isEmpty {
                                    Text(desc)
                                        .chatFont(.caption)
                                        .foregroundColor(.secondary)
                                        .lineLimit(1)
                                        .truncationMode(.tail)
                                }
                            }
                            .padding(.horizontal, 12)
                            .padding(.vertical, 4)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(idx == clampedSlashHighlight ? Color.accentColor.opacity(0.15) : Color.clear)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .onHover { hovering in
                            if hovering { slashHighlightIndex = idx }
                        }
                        .id(cmd.id)
                    }
                }
                .padding(.vertical, 4)
            }
            .frame(maxHeight: 240)
            .background(Color.secondary.opacity(0.05))
            .onChange(of: slashHighlightIndex) { _, _ in
                // 矢印キーで動かしたとき、ハイライト中の項目が常に画面内に
                // 入るよう自動スクロールさせる。
                let clamped = min(max(slashHighlightIndex, 0), suggestions.count - 1)
                guard clamped >= 0, clamped < suggestions.count else { return }
                withAnimation(.easeInOut(duration: 0.1)) {
                    proxy.scrollTo(suggestions[clamped].id, anchor: .center)
                }
            }
            .onChange(of: inputText) {
                // クエリが変わって候補が縮んだら highlight を先頭に戻す。
                slashHighlightIndex = 0
                if let first = suggestions.first {
                    proxy.scrollTo(first.id, anchor: .top)
                }
            }
        }
    }

    private func selectSlashCommand(_ cmd: SlashCommand, session: ChatSession) {
        guard !chatService.isStreaming, !semanticIndex.isIndexing, let url = activeServerURL() else { return }
        let args = slashQuery(in: inputText)?.args ?? ""
        let displayLabel = args.isEmpty ? "/\(cmd.slashName)" : "/\(cmd.slashName) \(args)"
        inputText = ""
        slashHighlightIndex = 0
        let selectedTargets = targetService.targets.filter { session.targetIDs.contains($0.id) }
        let allTargets = targetService.targets
        Task {
            let argSubstituted = slashCommands.expand(cmd, arguments: args)
            let final = await slashCommands.expandShellSubstitutions(
                in: argSubstituted,
                targets: allTargets,
                scope: cmd.scope
            )
            chatService.send(
                message: final,
                displayContent: displayLabel,
                baseURL: url,
                modelName: modelIdentifier(),
                targets: selectedTargets
            )
        }
    }

    private func activeServerURL() -> URL? {
        guard processManager.status == .running else { return nil }
        return URL(string: "http://127.0.0.1:\(serverPort())/v1/chat/completions")
    }

    /// 在アプリチャットは OpenAI 互換のままバックエンド (llama-server / mlx_lm.server) に直接接続する。
    /// MLX Proxy (8888) は Anthropic 互換 (/v1/messages) なので経由しない。
    private func serverPort() -> Int {
        8080
    }

    private func serverEndpoint() -> String {
        "127.0.0.1:\(serverPort())"
    }

    /// mlx_lm.server は起動時の --model 引数と一致する識別子を要求するため、
    /// hfRepo もしくは modelPath を優先的に使う。
    private func modelIdentifier() -> String {
        guard let model = configService.selectedModel() else { return "default" }
        if let hfRepo = model.hfRepo, !hfRepo.isEmpty {
            return hfRepo
        }
        if let modelPath = model.modelPath, !modelPath.isEmpty {
            return PathResolver.expandTilde(modelPath)
        }
        return model.id
    }
}

/// `ms` / `s` / `m s` の単位で経過時間を表示する。`TurnChromeView` 等の
/// fileprivate サブ view からも使えるように ChatView の外に出してある。
private func formatTurnElapsed(_ seconds: TimeInterval) -> String {
    if seconds < 1.0 {
        return "\(Int((seconds * 1000).rounded()))ms"
    } else if seconds < 60 {
        return String(format: "%.1fs", seconds)
    } else {
        let minutes = Int(seconds) / 60
        let remaining = seconds - Double(minutes * 60)
        return String(format: "%dm %.1fs", minutes, remaining)
    }
}

/// `messagesArea` の下に挟まる「実行中… X.Xs」と「ツール呼び出し上限到達」
/// バナー。両方とも `ChatTurnState` だけを購読し、`ChatSession` 全体や
/// `messages` の変更には反応しない。`session.messages.append` で
/// `ObservingSession` が再評価されるときも、この view の購読は別系統なので
/// 不要な再評価が伝播しない。
private struct TurnChromeView: View {
    @ObservedObject var turnState: ChatTurnState
    let isStreaming: Bool
    let maxToolRounds: Int
    let onContinue: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            if let startedAt = turnState.currentTurnStartedAt {
                Divider()
                LiveTurnTimerView(startedAt: startedAt)
            }
            if turnState.pendingContinuation, !isStreaming {
                Divider()
                continuationBanner
            }
        }
    }

    private var continuationBanner: some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.circle")
                .foregroundColor(.orange)
                .chatFont(.caption)
            Text("ツール呼び出しが上限 (\(maxToolRounds) 回) に達しました")
                .chatFont(.caption)
                .foregroundColor(.secondary)
            Spacer()
            Button {
                onContinue()
            } label: {
                Label("続ける", systemImage: "arrow.right.circle.fill")
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.small)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(Color.orange.opacity(0.08))
    }
}

/// 「実行中… X.Xs」をターン開始時刻基準で 0.5s ごとに更新する。`startedAt`
/// だけを `let` で受けるので `TimelineView` の周期更新がこの view に閉じる。
private struct LiveTurnTimerView: View {
    let startedAt: Date

    var body: some View {
        TimelineView(.periodic(from: startedAt, by: 0.5)) { context in
            HStack(spacing: 6) {
                ProgressView().controlSize(.mini)
                Text("実行中… \(formatTurnElapsed(context.date.timeIntervalSince(startedAt)))")
                    .chatFont(.caption)
                    .foregroundColor(.secondary)
                Spacer()
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 4)
            .background(Color.accentColor.opacity(0.06))
        }
    }
}

/// `messagesArea` の `LazyVStack` 末尾に表示する「合計 X.Xs」フッタ。
/// `ChatTurnState` を直接購読し、`session.messages` の append で
/// `ObservingSession` 全体が再評価されてもこの view は影響を受けない (逆も同じ)。
private struct FinalTurnFooterView: View {
    @ObservedObject var turnState: ChatTurnState
    let isStreaming: Bool

    var body: some View {
        if !isStreaming, let elapsed = turnState.lastTurnElapsed {
            HStack(spacing: 6) {
                Image(systemName: "checkmark.seal.fill")
                    .foregroundColor(.green)
                    .chatFont(.caption2)
                Text("合計 \(formatTurnElapsed(elapsed))")
                    .chatFont(.caption)
                    .foregroundColor(.secondary)
                Spacer()
            }
            .padding(.top, 4)
        }
    }
}

// MARK: - Chat Text Editor (IME-aware)

struct ChatTextEditor: NSViewRepresentable {
    @Binding var text: String
    var onSend: () -> Void
    /// true の間、矢印キー上下と Enter は親の slash サジェスト操作にハイジャック
    /// される。サジェストが消えてる時は通常のキー挙動 (cursor 移動・送信) に戻る。
    var slashActive: Bool = false
    /// delta = -1 (Up) / +1 (Down)。
    var onSlashMove: (Int) -> Void = { _ in }
    /// Enter で確定。true を返したら親が消費したと見なし、textView を空にする。
    var onSlashCommit: () -> Bool = { false }
    /// Tab で入力欄に補完。true を返したら親が消費したと見なす。textView の中身は
    /// 親側 (binding) で書き換える前提なので、updateNSView の同期に任せる。
    var onSlashTab: () -> Bool = { false }

    func makeCoordinator() -> Coordinator {
        Coordinator(self)
    }

    func makeNSView(context: Context) -> NSScrollView {
        let scrollView = NSTextView.scrollableTextView()
        scrollView.drawsBackground = false
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = false
        scrollView.borderType = .noBorder
        scrollView.autohidesScrollers = true

        guard let textView = scrollView.documentView as? NSTextView else {
            return scrollView
        }
        textView.delegate = context.coordinator
        textView.font = .preferredFont(forTextStyle: .body)
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.isAutomaticSpellingCorrectionEnabled = false
        textView.isAutomaticTextReplacementEnabled = false
        textView.isAutomaticDataDetectionEnabled = false
        textView.isAutomaticLinkDetectionEnabled = false
        textView.isRichText = false
        textView.allowsUndo = true
        textView.drawsBackground = false
        textView.usesFindPanel = false
        textView.textContainerInset = NSSize(width: 0, height: 4)
        return scrollView
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        // SwiftUI は state 変更ごとにこの struct を作り直すが、Coordinator は
        // makeCoordinator() の時の古い参照を保持し続ける。slashActive や
        // onSlashCommit などの最新クロージャを反映させるため毎フレーム
        // 上書きしないと矢印キー / Enter のハイジャックが効かない。
        context.coordinator.parent = self

        guard let textView = scrollView.documentView as? NSTextView else { return }
        // IME変換中は書き戻しを止める（marked text を破壊して文字消失するため）
        if textView.hasMarkedText() { return }
        if textView.string != text {
            textView.string = text
            // 親側 binding からテキストを差し替えた直後は cursor を末尾に置く。
            // デフォルトだと先頭に戻ってしまい、Tab 補完で "/cmd " を入れた直後に
            // 続けて args をタイプすると `args/cmd ` のように前方挿入されて
            // スラッシュコマンドとして認識されなくなる。
            textView.selectedRange = NSRange(location: (text as NSString).length, length: 0)
        }
    }

    class Coordinator: NSObject, NSTextViewDelegate {
        var parent: ChatTextEditor

        init(_ parent: ChatTextEditor) {
            self.parent = parent
        }

        func textDidChange(_ notification: Notification) {
            guard let textView = notification.object as? NSTextView else { return }
            // IME変換中はバインディングへ反映しない
            if textView.hasMarkedText() { return }
            parent.text = textView.string
        }

        func textView(_ textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
            // サジェスト表示中は矢印キー / Enter / Tab を親に流す。
            if parent.slashActive {
                switch commandSelector {
                case #selector(NSResponder.moveUp(_:)):
                    parent.onSlashMove(-1)
                    return true
                case #selector(NSResponder.moveDown(_:)):
                    parent.onSlashMove(1)
                    return true
                case #selector(NSResponder.insertTab(_:)):
                    if parent.onSlashTab() {
                        return true
                    }
                case #selector(NSResponder.insertNewline(_:)):
                    let shiftDown = NSApp.currentEvent?.modifierFlags.contains(.shift) ?? false
                    if shiftDown {
                        textView.insertText("\n", replacementRange: textView.selectedRange())
                        return true
                    }
                    if parent.onSlashCommit() {
                        textView.string = ""
                        parent.text = ""
                        return true
                    }
                default: break
                }
            }
            if commandSelector == #selector(NSResponder.insertNewline(_:)) {
                let shiftDown = NSApp.currentEvent?.modifierFlags.contains(.shift) ?? false
                if shiftDown {
                    textView.insertText("\n", replacementRange: textView.selectedRange())
                    return true
                }
                parent.onSend()
                textView.string = ""
                parent.text = ""
                return true
            }
            return false
        }
    }
}

// MARK: - Exploration Targets Manage Sheet

private struct ExplorationTargetsManageSheet: View {
    @ObservedObject var service: ExplorationTargetService
    @Binding var isPresented: Bool

    @State private var newPath: String = ""

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("探索対象の管理")
                    .chatFont(.title3, weight: .bold)
                Spacer()
                Button("閉じる") { isPresented = false }
                    .keyboardShortcut(.cancelAction)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)

            Divider()

            Form {
                Section("登録済み") {
                    if service.targets.isEmpty {
                        Text("まだ対象がありません")
                            .foregroundColor(.secondary)
                            .chatFont(.caption)
                    } else {
                        ForEach(service.targets) { target in
                            HStack(alignment: .top) {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(target.name)
                                        .fontWeight(.medium)
                                    Text(target.path)
                                        .chatFont(.caption, design: .monospaced)
                                        .foregroundColor(.secondary)
                                        .lineLimit(1)
                                        .truncationMode(.middle)
                                        .textSelection(.enabled)
                                }
                                Spacer()
                                Button(role: .destructive) {
                                    service.delete(id: target.id)
                                } label: {
                                    Image(systemName: "trash")
                                        .foregroundColor(.red)
                                }
                                .buttonStyle(.borderless)
                                .help("削除")
                            }
                        }
                    }
                }

                Section("新規追加") {
                    LabeledContent("パス") {
                        HStack {
                            TextField("", text: $newPath)
                                .textFieldStyle(.roundedBorder)
                                .chatFont(.body, design: .monospaced)
                            Button("選択…") {
                                chooseFolder()
                            }
                        }
                    }
                    if !newPath.isEmpty {
                        LabeledContent("名前") {
                            Text(derivedName(from: newPath))
                                .foregroundColor(.secondary)
                        }
                    }
                    HStack {
                        Spacer()
                        Button("追加") {
                            addTarget()
                        }
                        .keyboardShortcut(.defaultAction)
                        .buttonStyle(.borderedProminent)
                        .disabled(newPath.isEmpty)
                    }
                }

                if let error = service.lastError {
                    Section {
                        Label(error, systemImage: "exclamationmark.triangle.fill")
                            .foregroundColor(.red)
                            .chatFont(.caption)
                    }
                }
            }
            .formStyle(.grouped)
        }
        .frame(width: 600, height: 480)
    }

    private func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = false
        if panel.runModal() == .OK, let url = panel.url {
            newPath = url.path
        }
    }

    private func addTarget() {
        guard !newPath.isEmpty else { return }
        let target = ExplorationTarget(id: UUID(), name: derivedName(from: newPath), path: newPath)
        service.add(target)
        newPath = ""
    }

    private func derivedName(from path: String) -> String {
        let trimmed = path.trimmingCharacters(in: .whitespaces)
        let url = URL(fileURLWithPath: (trimmed as NSString).expandingTildeInPath)
        let last = url.lastPathComponent
        return last.isEmpty ? trimmed : last
    }
}

// MARK: - Tool Calls Block (collapsible summary for multiple calls)

private struct ToolCallsBlockView: View {
    let calls: [ToolInvocation]
    @State private var expanded: Bool = false

    var body: some View {
        if calls.count <= 1 {
            VStack(alignment: .leading, spacing: 6) {
                ForEach(calls) { call in
                    ToolCallView(call: call)
                }
            }
        } else {
            VStack(alignment: .leading, spacing: 6) {
                Button {
                    withAnimation(.easeInOut(duration: 0.15)) {
                        expanded.toggle()
                    }
                } label: {
                    HStack(spacing: 6) {
                        if hasInProgress {
                            ProgressView().controlSize(.mini)
                        } else {
                            Image(systemName: "wrench.and.screwdriver.fill")
                                .foregroundColor(.secondary)
                                .chatFont(.caption)
                        }
                        Text(summaryText)
                            .chatFont(.caption)
                            .foregroundColor(.primary)
                            .lineLimit(1)
                            .truncationMode(.tail)
                        Spacer()
                        Image(systemName: expanded ? "chevron.up" : "chevron.down")
                            .chatFont(.caption2)
                            .foregroundColor(.secondary)
                    }
                    .padding(8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color.secondary.opacity(0.05))
                    .overlay(
                        RoundedRectangle(cornerRadius: 6)
                            .stroke(Color.secondary.opacity(0.2), lineWidth: 1)
                    )
                    .clipShape(RoundedRectangle(cornerRadius: 6))
                }
                .buttonStyle(.plain)

                if expanded {
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(calls) { call in
                            ToolCallView(call: call)
                        }
                    }
                    .padding(.leading, 12)
                }
            }
        }
    }

    private var hasInProgress: Bool {
        calls.contains(where: { $0.resultText == nil })
    }

    private var summaryText: String {
        var counts: [String: Int] = [:]
        for call in calls {
            counts[call.name, default: 0] += 1
        }
        let pairs = counts.sorted { lhs, rhs in
            if lhs.value == rhs.value {
                return lhs.key < rhs.key
            }
            return lhs.value > rhs.value
        }
        var parts: [String] = []
        for (name, count) in pairs {
            parts.append(count > 1 ? "\(name) ×\(count)" : name)
        }
        let body = parts.joined(separator: ", ")
        return "\(body) (\(calls.count)件)"
    }
}

// MARK: - Tool Call View

private struct ToolCallView: View {
    let call: ToolInvocation
    @State private var expanded: Bool
    @Environment(\.chatZoom) private var chatZoom

    /// Write 系のツールは差分プレビューを即見せたいので、デフォルトで開いた
    /// 状態にする。それ以外 (read/grep/git inspection 等) は折りたたみが既定。
    private static let defaultExpandedTools: Set<String> = ["Write", "Edit", "git_commit"]

    /// auto-expand の対象になるツールでも、結果がこのサイズを超える時は
    /// default-collapse にする。ユーザーが履歴を上スクロールで戻ってきた時に
    /// LazyVStack が大量のセルを同時 realize して、各セルの中の MonospacedTextView
    /// (NSTextView 生成 + 初期 layout 走行) がメインスレッドを飽和させて
    /// 「応答なし」になるのを防ぐ。
    /// 結果が小さい時 (1〜数十行のシンプルな edit) は引き続き auto-expand。
    /// ストリーミング中は resultText がまだ無いので length=0 → auto-expand 継続。
    private static let autoExpandResultThreshold = 2000

    init(call: ToolInvocation) {
        self.call = call
        let isAutoExpandTool = Self.defaultExpandedTools.contains(call.name)
        let resultLength = call.resultText?.count ?? 0
        let auto = isAutoExpandTool && resultLength < Self.autoExpandResultThreshold
        _expanded = State(initialValue: auto)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Image(systemName: "wrench.and.screwdriver.fill")
                    .foregroundColor(.secondary)
                    .chatFont(.caption)
                Text(call.name)
                    .chatFont(.caption, weight: .bold)
                if !call.arguments.isEmpty {
                    Text(call.arguments)
                        .chatFont(.caption, design: .monospaced)
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }

            if let result = call.resultText {
                resultView(result)
            } else {
                HStack(spacing: 6) {
                    ProgressView().controlSize(.mini)
                    Text("実行中…")
                        .chatFont(.caption2)
                        .foregroundColor(.secondary)
                }
            }
        }
        .padding(8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.secondary.opacity(0.05))
        .overlay(
            RoundedRectangle(cornerRadius: 6)
                .stroke(Color.secondary.opacity(0.2), lineWidth: 1)
        )
        .clipShape(RoundedRectangle(cornerRadius: 6))
    }

    private func resultView(_ result: String) -> some View {
        // ユーザー判断による拒否 (`[USER_DENIED]`) はツール故障とは区別して
        // 「赤 xmark」ではなく「オレンジ hand.raised」で表示する。LLM への
        // tool_result は `Error: [USER_DENIED]` 始まりなので、isError 自体は
        // true のまま (dedup invalidation / clearReason の分類はそのまま生きる)
        // が、画面上の意味論だけ別レーンに寄せる。
        let isUserDenied = call.isError && WriteApprovalService.isUserDeniedToolResult(result)
        let iconName: String = {
            if isUserDenied { return "hand.raised.fill" }
            return call.isError ? "xmark.circle.fill" : "checkmark.circle.fill"
        }()
        let iconColor: Color = {
            if isUserDenied { return .orange }
            return call.isError ? .red : .green
        }()
        return HStack(alignment: .top, spacing: 6) {
            Image(systemName: iconName)
                .foregroundColor(iconColor)
                .chatFont(.caption2)
                .padding(.top, 2)
            VStack(alignment: .leading, spacing: 4) {
                Button {
                    withAnimation(.easeInOut(duration: 0.15)) {
                        expanded.toggle()
                    }
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: expanded ? "chevron.up" : "chevron.down")
                        if expanded {
                            Text("折りたたむ")
                        } else if result.isEmpty {
                            Text("結果なし")
                        } else {
                            Text("結果を表示 (\(lineCount(result)) 行 / \(result.count) 文字)")
                        }
                    }
                    .chatFont(.caption2)
                    .foregroundColor(.accentColor)
                }
                .buttonStyle(.borderless)
                .disabled(result.isEmpty)

                if expanded, !result.isEmpty {
                    if Self.diffColorizedTools.contains(call.name) {
                        DiffBlockView(text: result)
                            .chatFont(.caption, design: .monospaced)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    } else {
                        // grep / read_file / MCP 結果など長文を返すツールは
                        // 高さ上限つき `BoundedMonospacedTextView` に逃がす。
                        // - 短い結果: テキスト高さで自然に収まる
                        // - 長い結果: 上限 400pt の内側スクロールで読む
                        // この上限が無いと、最下部ジャンプ時に LazyVStack が
                        // セルを realize する過程で TextKit が全文を同期
                        // layout してメインスレッドが固まる。上限を切ることで
                        // 1 セルの layout コストが viewport 周辺だけに留まる。
                        BoundedMonospacedTextView(
                            attributedText: Self.plainResultAttributed(result, scale: chatZoom.scale),
                            maxHeight: 400
                        )
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
            }
        }
    }

    private func lineCount(_ text: String) -> Int {
        text.split(separator: "\n", omittingEmptySubsequences: false).count
    }

    /// 書き込み系ツール (`Write`/`Edit`/`git_commit`) の結果は diff を含むので
    /// `DiffBlockView` で背景色付きに描画する。他のツール (grep / read / MCP 経由)
    /// は markdown のリスト記号 `-` 等を誤って赤背景にしないよう、素のテキストの
    /// ままにする。
    fileprivate static let diffColorizedTools: Set<String> = ["Write", "Edit", "git_commit"]

    /// 非 diff ツール結果用の素のモノスペース属性付き文字列。`MonospacedTextView`
    /// に渡して TextKit 描画に逃がし、grep / read_file / MCP の長文結果を展開
    /// した時にメインスレッドが詰まらないようにする。
    /// `scale` (= `chatZoom.scale`) を NSFont サイズに乗算してフォントスケール
    /// 機能と整合させる。キャッシュキーには scale を含めて、倍率違いを別エントリ
    /// 化する (倍率は 0.7〜2.0 の 14 値程度なのでメモリ膨張は許容範囲)。
    fileprivate static func plainResultAttributed(_ text: String, scale: CGFloat) -> NSAttributedString {
        let key = "\(scale)|\(text)" as NSString
        if let hit = plainResultCache.object(forKey: key) {
            return hit
        }
        let font = NSFont.monospacedSystemFont(ofSize: NSFont.smallSystemFontSize * scale, weight: .regular)
        let attr = NSAttributedString(
            string: text,
            attributes: [
                .font: font,
                .foregroundColor: NSColor.labelColor,
            ]
        )
        plainResultCache.setObject(attr, forKey: key)
        return attr
    }

    private static let plainResultCache: NSCache<NSString, NSAttributedString> = {
        let cache = NSCache<NSString, NSAttributedString>()
        cache.countLimit = 128
        return cache
    }()
}

/// Claude Code 風の diff 表示。TextKit (`MonospacedTextView`) を使って
/// `NSAttributedString` を 1 個渡すだけにすることで、SwiftUI の per-line VStack
/// が招くレイアウト爆発 (4 ファイル連続編集で「応答なし」フリーズ) を回避する。
/// 行末まで広がる背景色は `LineBackgroundLayoutManager` の `drawBackground`
/// オーバーライドで実現していて、Claude Code 風の見た目はそのまま維持。
private struct DiffBlockView: View {
    let text: String
    @Environment(\.chatZoom) private var chatZoom

    private enum LineKind {
        case added, removed, hunkHeader, fileHeader, other
    }

    var body: some View {
        // diff も grep / read 結果と同じく長文になりうるので、`BoundedMonospacedTextView`
        // で高さ上限を切る。tool 結果側 (400pt) より少しだけ大きい 500pt にしたのは、
        // diff は周囲の context 行も同時に見えてた方が読みやすいため。長大な diff は
        // 内側スクロールで読む。
        BoundedMonospacedTextView(
            attributedText: Self.cachedAttributed(text, scale: chatZoom.scale),
            maxHeight: 500
        )
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private static let attributedCache: NSCache<NSString, NSAttributedString> = {
        let cache = NSCache<NSString, NSAttributedString>()
        cache.countLimit = 128
        return cache
    }()

    /// `scale` (= `chatZoom.scale`) を NSFont サイズに乗算。キャッシュキーに含めて
    /// 倍率違いを別エントリ化する。
    private static func cachedAttributed(_ source: String, scale: CGFloat) -> NSAttributedString {
        let key = "\(scale)|\(source)" as NSString
        if let hit = attributedCache.object(forKey: key) {
            return hit
        }
        let built = buildAttributed(source, scale: scale)
        attributedCache.setObject(built, forKey: key)
        return built
    }

    private static func buildAttributed(_ source: String, scale: CGFloat) -> NSAttributedString {
        let font = NSFont.monospacedSystemFont(ofSize: NSFont.smallSystemFontSize * scale, weight: .regular)
        let result = NSMutableAttributedString()
        let lines = source.split(separator: "\n", omittingEmptySubsequences: false)
        for (idx, raw) in lines.enumerated() {
            let str = String(raw)
            let kind = lineKind(of: str)
            var attrs: [NSAttributedString.Key: Any] = [.font: font]
            if let foreground = foregroundNSColor(for: kind) {
                attrs[.foregroundColor] = foreground
            }
            if let background = lineBackgroundNSColor(for: kind) {
                attrs[.lineBackgroundColor] = background
            }
            result.append(NSAttributedString(string: str, attributes: attrs))
            if idx < lines.count - 1 {
                // 改行も同じ属性で append しておくと、空行や改行直前まで背景が
                // ちゃんと伸びてくれる。
                result.append(NSAttributedString(string: "\n", attributes: attrs))
            }
        }
        return result
    }

    private static func lineKind(of str: String) -> LineKind {
        if str.hasPrefix("+++") || str.hasPrefix("---") {
            return .fileHeader
        } else if str.hasPrefix("@@") {
            return .hunkHeader
        } else if str.hasPrefix("+") {
            return .added
        } else if str.hasPrefix("-") {
            return .removed
        }
        return .other
    }

    private static func foregroundNSColor(for kind: LineKind) -> NSColor? {
        switch kind {
        case .added: return NSColor(calibratedRed: 0.10, green: 0.55, blue: 0.10, alpha: 1.0)
        case .removed: return NSColor(calibratedRed: 0.75, green: 0.10, blue: 0.10, alpha: 1.0)
        case .hunkHeader: return NSColor.systemPurple
        case .fileHeader: return NSColor.secondaryLabelColor
        case .other: return NSColor.labelColor
        }
    }

    private static func lineBackgroundNSColor(for kind: LineKind) -> NSColor? {
        switch kind {
        case .added: return NSColor.systemGreen.withAlphaComponent(0.18)
        case .removed: return NSColor.systemRed.withAlphaComponent(0.18)
        case .hunkHeader: return NSColor.systemPurple.withAlphaComponent(0.10)
        case .fileHeader, .other: return nil
        }
    }
}

// MARK: - Message row (per-message observation scope)

/// 1 メッセージ単位の表示。`@ObservedObject var message` を持つことで、token
/// 追加 (`message.content += text`) が来たときにこの row だけが再評価される
/// 構造になる。`session.messages` 配列自体は変わらないので、他の row や
/// `ConversationView` 全体は invalidation されない。
private struct MessageRowView: View {
    @ObservedObject var message: ChatMessage
    let isStreaming: Bool
    let isLastAssistant: Bool
    /// `ThinkingIndicator` に渡すための turnState 参照。`@ObservedObject` では
    /// なく `let` で受けることで、`turnState.awaitingFirstByteSince` 等が変わっても
    /// この row 自身は再評価されない (子の `ThinkingIndicator` だけが observe する)。
    /// クラス参照は同一性で比較されるので SwiftUI 的にも値の差分は出ない。
    let turnState: ChatTurnState

    var body: some View {
        // 旧コードは body 評価ごとに `message.content.trimmingCharacters(...)` で
        // 全文コピーを 2 回作っていた。streaming で content が伸びるたびに
        // O(n) コピーが積み上がるのでカクつき要因になる。代わりに「先頭から
        // 最初の非空白文字を探すだけ」の軽量判定に置換し、トリム済み文字列の
        // 構築は `MarkdownText` / `StreamingMarkdownText` 内部のキャッシュ /
        // インクリメンタル経路に任せる (どちらも内部で text segment ごとに
        // trim する)。
        let hasContent = message.content.contains(where: { !$0.isWhitespace })
        let hasCalls = (message.toolCalls?.isEmpty ?? true) == false
        let isThinking = isStreaming && isLastAssistant && !hasContent && !hasCalls
        HStack(alignment: .top, spacing: 12) {
            if message.role == .user {
                Spacer(minLength: 40)
                Text(message.displayContent ?? message.content)
                    .chatFont(.body, design: message.displayContent != nil ? .monospaced : .default)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .background(Color.accentColor.opacity(0.15))
                    .cornerRadius(10)
                    .frame(maxWidth: 600, alignment: .trailing)
                    .textSelection(.enabled)
            } else {
                VStack(alignment: .leading, spacing: 6) {
                    if let metadata = message.recoveryMetadata {
                        AutoRetryRecoveryChip(metadata: metadata)
                    }
                    if let contexts = message.preassemblyContexts, !contexts.isEmpty {
                        PreassemblyChip(contexts: contexts)
                    }

                    if isThinking {
                        ThinkingIndicator(turnState: turnState)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 8)
                            .background(Color.secondary.opacity(0.1))
                            .cornerRadius(10)
                    } else {
                        if hasContent {
                            // Streaming 中 (`completedAt == nil`) はフル Markdown
                            // パースを避けて、コードフェンスだけ検出する軽量描画に
                            // 倒す。完了後は通常の `MarkdownText` に切替えてリスト
                            // / 見出し / 強調等を解釈する二段階描画。
                            Group {
                                if message.completedAt == nil {
                                    StreamingMarkdownText(content: message.content)
                                } else {
                                    MarkdownText(content: message.content)
                                }
                            }
                            .padding(.horizontal, 12)
                            .padding(.vertical, 8)
                            .background(Color.secondary.opacity(0.1))
                            .cornerRadius(10)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        if let calls = message.toolCalls, !calls.isEmpty {
                            ToolCallsBlockView(calls: calls)
                        }
                    }
                }
                Spacer(minLength: 40)
            }
        }
    }
}

/// 「考え中…」インジケータ。`turnState.awaitingFirstByteSince` を自前で
/// `@ObservedObject` で購読することで、`MessageRowView` 自体は turnState 変化に
/// 反応せず、変わったのが「考え中」状態だけのときに会話リスト全体を
/// 再評価しないようにする (購読範囲をこのインジケータに閉じる)。
///
/// 待ちが閾値 (60s) を超えたら「プロンプト処理中… 〇.〇s」に切り替えて、
/// KV cache 再構築や warm-up で長くなっている局面をユーザーに可視化する。
/// 閾値到達までは静的表示のままにして、その間 `TimelineView` の periodic
/// 駆動を走らせない (見た目が変わらないのに 0.5s 刻みで body 評価する無駄を回避)。
private struct ThinkingIndicator: View {
    @ObservedObject var turnState: ChatTurnState

    static let promptProcessingThreshold: TimeInterval = 60

    var body: some View {
        if let startedAt = turnState.awaitingFirstByteSince {
            ActiveIndicator(startedAt: startedAt)
        } else {
            Self.staticLabel
        }
    }

    fileprivate static var staticLabel: some View {
        HStack(spacing: 8) {
            ProgressView().controlSize(.small)
            Text("考え中…")
                .foregroundColor(.secondary)
        }
    }

    /// 閾値到達後だけ `TimelineView(.periodic)` を起動するサブ view。
    /// `.task(id: startedAt)` で待機開始時刻が変わるたびにスリープをやり直すので、
    /// 同一ターン内で `awaitingFirstByteSince` が変わらない限り wakeup は 1 回だけ。
    private struct ActiveIndicator: View {
        let startedAt: Date
        @State private var thresholdReached: Bool = false

        var body: some View {
            Group {
                if thresholdReached {
                    TimelineView(.periodic(from: startedAt, by: 0.5)) { context in
                        let elapsed = context.date.timeIntervalSince(startedAt)
                        HStack(spacing: 8) {
                            ProgressView().controlSize(.small)
                            Text(String(format: "プロンプト処理中… %.1fs", elapsed))
                                .foregroundColor(.secondary)
                        }
                    }
                } else {
                    ThinkingIndicator.staticLabel
                }
            }
            .task(id: startedAt) {
                thresholdReached = false
                let remaining = ThinkingIndicator.promptProcessingThreshold
                    - Date().timeIntervalSince(startedAt)
                if remaining > 0 {
                    try? await Task.sleep(for: .seconds(remaining))
                }
                if !Task.isCancelled {
                    thresholdReached = true
                }
            }
        }
    }
}

/// preassembly で注入されたチャンクを「context: ...」と小さく表示するチップ。
/// ホバーするとどの CLAUDE.md/AGENTS.md からどの行範囲が使われたか tooltip で
/// 出る。これでローカル LLM が preassembly に支えられて即答できたことが
/// ユーザーに伝わる (Mac アプリの付加価値の見える化)。
/// 「直前ラウンドが空応答だったので自動再開した」ことを assistant の上に
/// 小さい capsule で見せる。データ源は `ChatMessage.recoveryMetadata` で、
/// ChatService が auto-retry 復帰側の最も新しい assistant にだけ projection する。
/// tool call を経由して復帰した場合でも最終可視 assistant に貼り直されるので、
/// ユーザーには「retry が確定的に届いた行」だけがマークされる形になる。
/// help (tooltip) では JSONL の `retry_event_id` と同じ ID を出して、UI 上の
/// この行と JSONL `empty_response_auto_retry_resolved` を 1:1 で突合できる
/// ようにする。
private struct AutoRetryRecoveryChip: View {
    let metadata: RecoveryMetadata

    var body: some View {
        HStack(spacing: 4) {
            Image(systemName: "arrow.clockwise")
                .chatFont(.caption2)
            Text("自動再開")
                .chatFont(.caption2)
        }
        .foregroundColor(.secondary)
        .padding(.horizontal, 6)
        .padding(.vertical, 2)
        .background(Color.secondary.opacity(0.12))
        .clipShape(Capsule())
        .help(tooltipText)
    }

    private var tooltipText: String {
        let prefix = "空応答 (round \(metadata.triggerRound)) を検出して自動的に会話を再開しました"
        let outcomeLabel: String? = metadata.outcome.map { outcome in
            switch outcome {
            case .finalAnswer: return "最終回答に復帰"
            case .emptyAgain: return "再度空応答 (復帰失敗)"
            case .cancelled: return "ターンがキャンセルされました"
            case .error: return "通信エラーで終了"
            case .maxRounds: return "ラウンド上限に到達"
            }
        }
        let idHint = " · event=\(metadata.eventID.uuidString.prefix(8))"
        if let outcomeLabel {
            return "\(prefix)\n結末: \(outcomeLabel)\(idHint)"
        }
        return prefix + idHint
    }
}

private struct PreassemblyChip: View {
    let contexts: [PreassemblyContextRef]

    var body: some View {
        let sources = Array(Set(contexts.map(\.sourceLabel))).sorted()
        let summary = sources.count == 1
            ? sources[0]
            : "\(sources[0]) +\(sources.count - 1)"
        let detail = contexts
            .map { "\($0.sourceLabel) L\($0.startLine)-\($0.endLine) (\(String(format: "%.2f", $0.score)))" }
            .joined(separator: "\n")
        HStack(spacing: 4) {
            Image(systemName: "doc.text.magnifyingglass")
                .chatFont(.caption2)
            Text("Context: \(summary) · \(contexts.count) chunk\(contexts.count > 1 ? "s" : "")")
                .chatFont(.caption2)
        }
        .foregroundColor(.accentColor)
        .padding(.horizontal, 6)
        .padding(.vertical, 2)
        .background(Color.accentColor.opacity(0.10))
        .clipShape(Capsule())
        .help(detail)
    }
}

// MARK: - Session list row (per-session observation scope)

/// セッション 1 行の表示。`@ObservedObject` を行単位で持つことで、`session.title`
/// や他のフィールド更新があった行だけが再評価される。親 `ChatView` の body は
/// `chatService.sessions` 配列の追加・削除・並べ替えで再評価されるので、ここでは
/// それ以外のフィールド更新を狭い範囲で吸収する役割を担う。
private struct SessionRow: View {
    @ObservedObject var session: ChatSession
    let chatService: ChatService
    /// ベンチ実行中はベンチ自身が新規セッションを作っているので、ユーザーが
    /// 任意のセッションを削除できると bench 専用セッションも巻き込まれて
    /// 状態観測が不安定になる。実行中だけ削除メニューを抑止する。
    @ObservedObject var benchRunner: BenchRunnerService = .shared
    /// セッション行 2 行目に「対象プロジェクト / ブランチ」を出すために観測する。
    /// session.targetIDs や branches 更新のたびに該当行だけ再評価される。
    @ObservedObject var targetService: ExplorationTargetService = .shared
    @ObservedObject var gitBranches: GitBranchService = .shared

    /// hover 時だけ「タイトル再生成」ボタンを出すためのフラグ。
    @State private var isHovered: Bool = false

    var body: some View {
        HStack(alignment: .center, spacing: 6) {
            VStack(alignment: .leading, spacing: 2) {
                Text(session.title)
                    .lineLimit(1)
                    .truncationMode(.tail)
                // 2 行目には選択中プロジェクト / ブランチを出す。未選択時も同じ
                // 行高を保ちたいので空文字ではなく半角スペースを出して描画する
                // (`Text("")` だと SwiftUI が行高を計算せず行詰めしてしまう)。
                Text(projectSubtitle.isEmpty ? " " : projectSubtitle)
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            RegenerateTitleAffordance(
                session: session,
                chatService: chatService,
                isHovered: isHovered,
                canRegenerate: canRegenerateTitle
            )
        }
        .padding(.vertical, 2)
        .contentShape(Rectangle())
        .onHover { hovering in
            isHovered = hovering
        }
        .tag(session.id as UUID?)
        .contextMenu {
            Button("タイトルを再生成") {
                chatService.regenerateSessionTitle(sessionID: session.id)
            }
            .disabled(!canRegenerateTitle)
            Divider()
            Button("削除", role: .destructive) {
                chatService.deleteSession(id: session.id)
            }
            .disabled(benchRunner.isRunning)
        }
    }

    /// 「タイトル再生成」を有効化できる条件。user message が無い空セッションでは
    /// 要約対象が無いので無効化。inFlight 中も二重起動防止で無効化する。
    /// (補助 LLM 未起動でも有効: 押すと `.queued` に落ちて、起動完了時の backfill
    /// で拾われる経路で実行される。)
    private var canRegenerateTitle: Bool {
        guard session.messages.contains(where: { $0.role == .user }) else { return false }
        return session.titleGenerationState != .inFlight
    }

    /// 「my-app / main」「my-app / main 他2件」のように、
    /// 最初に選ばれている target の name + branch を要約して返す。未選択は空文字。
    private var projectSubtitle: String {
        let selected = targetService.targets.filter { session.targetIDs.contains($0.id) }
        guard let first = selected.first else { return "" }
        let label: String
        if let branch = gitBranches.branches[first.id], !branch.isEmpty {
            label = "\(first.name) / \(branch)"
        } else {
            label = first.name
        }
        if selected.count > 1 {
            return "\(label) 他\(selected.count - 1)件"
        }
        return label
    }
}

// MARK: - Title regeneration affordance (own observation scope)

/// `SessionRow` の右端に出すタイトル再生成アフォーダンスを切り出したもの。
/// `AuxiliaryLLMService.shared.status` の観測をこの小ビューに閉じ込めることで、
/// モデル DL 進捗 (`.downloading(progress:)` が ~100ms 間隔で publish) が
/// サイドバー全行を巻き込んで再評価するのを防ぐ (codex review 2 nd pass: 観測の
/// scope を局所化)。
///
/// `session` は SessionRow 側で `@ObservedObject` 済みのため、ここでは class
/// reference として受け取り、再描画は親 SessionRow の re-evaluation か
/// `auxiliary` の publish のどちらかで駆動される。
private struct RegenerateTitleAffordance: View {
    let session: ChatSession
    let chatService: ChatService
    let isHovered: Bool
    let canRegenerate: Bool
    @ObservedObject var auxiliary: AuxiliaryLLMService = .shared

    var body: some View {
        switch session.titleGenerationState {
        case .inFlight:
            ProgressView()
                .controlSize(.mini)
                .frame(width: 16, height: 16)
        case .queued:
            Image(systemName: "hourglass")
                .font(.caption2)
                .foregroundColor(.orange)
                .frame(width: 16, height: 16)
                .help(queuedHelpText)
        case .failed:
            Button {
                chatService.regenerateSessionTitle(sessionID: session.id)
            } label: {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.caption2)
                    .frame(width: 16, height: 16)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .foregroundColor(.red)
            .help("タイトル生成に失敗。クリックで再試行")
        case .done, .idle:
            if isHovered, canRegenerate {
                Button {
                    chatService.regenerateSessionTitle(sessionID: session.id)
                } label: {
                    Image(systemName: "arrow.clockwise")
                        .font(.caption2)
                        .frame(width: 16, height: 16)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .foregroundColor(.secondary)
                .help(regenerateHelpText)
            } else {
                Color.clear.frame(width: 16, height: 16)
            }
        }
    }

    /// `.queued` バッジの help テキスト。補助 LLM の起動状況に応じて文言を変える。
    private var queuedHelpText: String {
        switch auxiliary.status {
        case .running: "補助 LLM 応答待ち"
        case .starting: "補助 LLM 起動中"
        case .downloading: "補助 LLM モデルをダウンロード中"
        case .disabled: "補助 LLM が未有効化。サーバー管理から有効化してください"
        case .modelMissing: "補助 LLM モデルが未取得。サーバー管理から取得してください"
        case .backoffCoolingDown: "補助 LLM が連続起動失敗で再試行待ち。サーバー管理から再試行できます"
        case .downloadFailed, .error, .stopped: "補助 LLM が起動していません。サーバー管理から起動してください"
        }
    }

    /// 通常時の再生成ボタンの help テキスト。補助 LLM が動いてないときは
    /// 押した結果 `.queued` になることを事前に伝える。
    private var regenerateHelpText: String {
        if case .running = auxiliary.status {
            return "タイトルを再生成"
        }
        return "タイトルを再生成 (補助 LLM 起動待ちで予約)"
    }
}

// MARK: - Session-scoped re-render wrapper

/// 渡された `ChatSession` を `@ObservedObject` で購読しつつ、内側の content
/// クロージャだけを session 更新時に再評価するためのラッパー。`ChatView` 本体は
/// session class インスタンスへの参照を持っているだけで session の `@Published`
/// は購読しないので、ストリーミングトークンによる `session.messages` 更新は
/// この wrapper の body だけを再評価して済む構造になる。
private struct ObservingSession<Content: View>: View {
    @ObservedObject var session: ChatSession
    @ViewBuilder let content: () -> Content

    var body: some View {
        content()
    }
}

// MARK: - Stats Bar (own observation scope)

/// `BackendStatsService` をこの View だけで購読することで、ストリーミング中の
/// stats 更新が `ChatView` 全体の body 再評価を引き起こさないようにする。
private struct StatsBarView: View {
    @ObservedObject var statsService: BackendStatsService = .shared

    var body: some View {
        if shouldShow {
            HStack(spacing: 14) {
                if let maxCtx = statsService.maxContext {
                    let used = statsService.displayedTotalContext
                    let pct = maxCtx > 0 ? Double(used) / Double(maxCtx) * 100 : 0
                    Text("Context: \(used.formatted())/\(maxCtx.formatted()) (\(String(format: "%.1f", pct))%)")
                        .foregroundColor(pct > 85 ? .orange : .secondary)
                } else if statsService.displayedTotalContext > 0 {
                    Text("Context: \(statsService.displayedTotalContext.formatted())/?")
                        .foregroundColor(.secondary)
                }

                Text("Output: \(statsService.turnOutputTokens.formatted())")
                    .foregroundColor(.secondary)

                if let tps = statsService.tokensPerSecond {
                    Text(String(format: "%.1f t/s", tps))
                        .foregroundColor(.secondary)
                }

                Spacer()
            }
            .chatFont(.caption, design: .monospaced)
            .padding(.horizontal, 12)
            .padding(.vertical, 4)
            .background(Color.secondary.opacity(0.05))
        }
    }

    private var shouldShow: Bool {
        statsService.maxContext != nil
            || statsService.turnOutputTokens > 0
            || statsService.displayedTotalContext > 0
    }
}

// MARK: - Indexing Banner (own observation scope)

/// indexing 中の進捗を表示する compact banner。`SemanticIndexProgress` だけを
/// 購読するので、ファイル毎・チャンク毎の更新で `ChatView` 全体が再評価されない。
private struct IndexingBannerView: View {
    let targetName: String?
    @ObservedObject var progress: SemanticIndexProgress

    var body: some View {
        HStack(spacing: 8) {
            ProgressView()
                .controlSize(.small)
            VStack(alignment: .leading, spacing: 2) {
                Text(headline)
                    .chatFont(.caption, weight: .medium)
                if let detail = detail {
                    Text(detail)
                        .chatFont(.caption2)
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                }
            }
            Spacer()
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(Color.orange.opacity(0.10))
    }

    private var headline: String {
        if let name = targetName {
            return "「\(name)」をインデックス中。チャットは一時停止しています"
        }
        return "インデックス処理中。チャットは一時停止しています"
    }

    private var detail: String? {
        let total = progress.filesTotal
        let done = progress.filesDone
        let chunks = progress.chunkCount
        if total > 0 {
            let pct = Int((Double(done) / Double(total)) * 100)
            return "\(done)/\(total) ファイル · \(chunks) チャンク (\(pct)%)"
        }
        return progress.currentFile
    }
}

// MARK: - Inline approval panel

/// 入力欄を置き換える形で表示する承認 UI。Claude Code のようにモーダルでなく
/// チャット下部に常時可視化することで、フォーカスを奪わずに承認待ちが見える。
/// `onDeny` には任意の拒否理由 (`String?`) を渡せるようにしてあり、「理由付き
/// で却下」ボタンを押すと TextField がインライン展開する。理由なしの単純な
/// 却下は `nil` を渡し、Service 側のフォーマッタが「(none)」と差し込む。
///
/// 入力中フォーカスを `@FocusState` で保持するため `pending.id` を View の
/// `id(_:)` に渡して同一承認内では state を保ち、別の承認が来たら state を
/// リセットする (デフォルトでは pending.id が変わると親側で View が再構築
/// されるが、念のため明示しておく)。
private struct InlineApprovalPanel: View {
    let pending: WriteApprovalService.PendingApproval
    let onApprove: () -> Void
    let onDeny: (String?) -> Void

    @State private var reasonMode: Bool = false
    @State private var reasonText: String = ""
    @FocusState private var reasonFocused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: "exclamationmark.shield.fill")
                    .foregroundColor(.orange)
                Text(pending.title)
                    .chatFont(.headline)
                Spacer()
                Text(pending.toolName)
                    .chatFont(.caption, design: .monospaced)
                    .foregroundColor(.secondary)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Color.secondary.opacity(0.12))
                    .cornerRadius(4)
            }

            if !pending.summary.isEmpty {
                Text(pending.summary)
                    .chatFont(.subheadline)
                    .foregroundColor(.primary)
            }

            Text(pending.resolvedCommand)
                .chatFont(.caption, design: .monospaced)
                .foregroundColor(.secondary)
                .padding(8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.secondary.opacity(0.10))
                .cornerRadius(6)
                .textSelection(.enabled)

            if !pending.detail.isEmpty {
                ScrollView {
                    Text(pending.detail)
                        .chatFont(.caption, design: .monospaced)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .textSelection(.enabled)
                        .padding(8)
                }
                .frame(maxHeight: 200)
                .background(Color.secondary.opacity(0.06))
                .cornerRadius(6)
                .overlay(
                    RoundedRectangle(cornerRadius: 6)
                        .stroke(Color.secondary.opacity(0.2), lineWidth: 0.5)
                )
            }

            if reasonMode {
                reasonInputRow
            } else {
                actionButtonsRow
            }
        }
        .padding(12)
        .background(Color.orange.opacity(0.08))
        .overlay(
            Rectangle()
                .frame(height: 1)
                .foregroundColor(Color.orange.opacity(0.4)),
            alignment: .top
        )
        .id(pending.id)
    }

    private var actionButtonsRow: some View {
        HStack(spacing: 8) {
            Spacer()
            Button("却下", role: .cancel) { onDeny(nil) }
                .keyboardShortcut(.cancelAction)
            Button("理由付きで却下") {
                reasonMode = true
                reasonFocused = true
            }
            Button("承認", action: onApprove)
                .keyboardShortcut(.defaultAction)
                .buttonStyle(.borderedProminent)
        }
    }

    private var reasonInputRow: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("拒否理由・次のアクションを LLM に伝える (任意)")
                .chatFont(.caption)
                .foregroundColor(.secondary)
            TextField(
                "例: --amend を使ってください / このコミットは保留",
                text: $reasonText,
                axis: .vertical
            )
            .textFieldStyle(.roundedBorder)
            .lineLimit(2 ... 4)
            .focused($reasonFocused)
            .onSubmit { submitReason() }
            HStack(spacing: 8) {
                Spacer()
                Button("キャンセル", role: .cancel) {
                    reasonMode = false
                    reasonText = ""
                }
                .keyboardShortcut(.cancelAction)
                Button("理由を添えて却下") { submitReason() }
                    .keyboardShortcut(.return, modifiers: .command)
                    .buttonStyle(.borderedProminent)
            }
        }
    }

    private func submitReason() {
        let trimmed = reasonText.trimmingCharacters(in: .whitespacesAndNewlines)
        onDeny(trimmed.isEmpty ? nil : trimmed)
    }
}
