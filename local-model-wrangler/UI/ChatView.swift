import AppKit
import SwiftUI

struct ChatView: View {
    @ObservedObject var chatService: ChatService
    @ObservedObject var processManager: ProcessManager
    @ObservedObject var configService: ConfigService
    @ObservedObject var targetService: ExplorationTargetService = .shared
    /// Observed so folder targets appear and disappear with their trust.
    @ObservedObject var folderTrust: FolderTrustService = .shared
    @ObservedObject var slashCommands: SlashCommandService = .shared
    /// High-frequency progress updates fire on `semanticIndex.progress`; this object itself
    /// publishes only the indexing toggle (boolean) and targetName. Because only
    /// `IndexingBannerView` subscribes to progress, the whole ChatView is not re-evaluated per file.
    @ObservedObject var semanticIndex: SemanticIndexService = .shared
    @ObservedObject var gitBranches: GitBranchService = .shared
    /// Subscription that drives the inline approval panel. When `pending` changes,
    /// `inputArea` ↔ `InlineApprovalPanel` swap.
    @ObservedObject var approvalService: WriteApprovalService = .shared
    /// While a benchmark is running, lock the user's manual input so manual messages
    /// do not interrupt the `chat.send(...)` loop the bench is driving.
    @ObservedObject var benchRunner: BenchRunnerService = .shared
    /// Cmd+= / Cmd+- / Cmd+0 scale the chat display. Persistence and install/remove of the
    /// `NSEvent` key monitor are driven autonomously inside the service by subscribing to
    /// `SettingsWindowState.selectedTab` and `NSWindow.willClose`, so the view side only needs
    /// to subscribe (`@ObservedObject`).
    @ObservedObject var fontScale: ChatFontScaleService = .shared

    @State private var inputText: String = ""
    @State private var showManageTargets: Bool = false
    @State private var slashHighlightIndex: Int = 0
    /// Tracks whether the chat is scrolled near the bottom via `onScrollGeometryChange`.
    /// While the user is scrolled up, do not force-scroll to the bottom on new messages or
    /// streaming tokens, to prevent auto-scroll crashes / hangs with huge histories.
    @State private var isAtBottom: Bool = true
    /// Becomes true when a new message / streaming update arrives while scrolled up.
    /// Only then is the "jump to latest" button shown; clicking it returns to the bottom.
    /// Automatically reset to false once `isAtBottom` returns to true.
    @State private var hasNewBelow: Bool = false
    /// While a programmatic scrollTo ("jump to latest" button) is in progress, suppress
    /// additional scrollTo triggered by `onScrollGeometryChange`'s contentGrew / offsetMoved.
    /// Flag to prevent the "snowball" freeze where scrollTo piles up across multiple paths
    /// (button path → geometry path → onChange(messages.count)), realizing the LazyVStack's
    /// intermediate cells all at once and stalling the main thread.
    @State private var suppressAutoScroll: Bool = false
    /// Calling `scrollTo("bottom")` every flush (~30Hz) during streaming tends to stall the
    /// main thread by competing with programmatic scroll while the user is also scrolling with
    /// the mouse wheel. Throttle to 100ms via this timestamp only while `isStreaming`, to avoid
    /// the scroll conflict. When not streaming (= contentGrew from a new message), follow
    /// immediately without throttling (negligible cost since it is infrequent).
    @State private var lastAutoScrollAt: Date = .distantPast
    /// Flag to show a confirmation dialog when switching to `.autoCommand` mode. Before
    /// entering this stronger mode that thins out the approval UI, explicitly warn the user
    /// that "the LLM may misjudge something as safe".
    @State private var pendingAutoCommandConfirmation: Bool = false

    var body: some View {
        // Distribute the display scale via **semantic zoom** (the old `chatScaled` impl fed a
        // geometric transform into the AppKit subtree via `scaleEffect` + `GeometryReader`, but
        // combined with `NSTextView` self-sizing there was a path that aborted in AppKit's
        // display cycle consistency check).
        // Child views receive the scale via `@Environment(\.chatZoom)` and multiply it directly
        // into `.chatFont` and the font size when building NSAttributedString.
        // The monitor install / remove is managed autonomously by `ChatFontScaleService`
        // subscribing to `SettingsWindowState.selectedTab` and `NSWindow.willClose`, so it does
        // not depend on the view-side lifecycle.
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
                    Label(L10n.chatSessionNew, systemImage: "plus")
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
           let session = chatService.session(id: sessionID) {
            // Since `ChatSession` was made a class, updates to `session.messages` etc. no longer
            // fire a publish on the `chatService.sessions` array. Instead, by subscribing to the
            // session itself via this `ObservingSession`, the conversation pane's content closure
            // is re-evaluated only when there is a change.
            // As a result, the parent `ChatView` body is re-evaluated only on low-frequency
            // events such as session list add/remove, currentSessionID change, isStreaming toggle.
            ObservingSession(session: session) {
                // Compute once since it is used in multiple places in the body.
                // The old code called `currentSlashSuggestions` from 3 separate spots, running
                // the same merge each time.
                let suggestions = currentSlashSuggestions
                VStack(spacing: 0) {
                    serverStatusBar
                    Divider()
                    messagesArea(session: session)
                    // Turn progress state (timer / continuation banner) is grouped into a small
                    // view that observes `ChatTurnState` on its own. Separated so that updates to
                    // `session.turnState.X` do not re-evaluate the whole `ObservingSession`
                    // (which includes rebuilding `messagesArea`'s displayMessages).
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
                    // Replace the input area with the approval panel only when a mutating tool
                    // (e.g. `git_commit`) is awaiting approval and the pending request originated
                    // from this session. Show nothing for pending requests from other sessions.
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
                L10n.chatEmptyTitle,
                systemImage: "bubble.left.and.bubble.right",
                description: Text(L10n.chatEmptyDescription)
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
                Text(processManager.status == .starting ? processManager.status.label : L10n.chatServerStoppedHint)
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

            // Hide at the default value (.large = 100%). Show the current scale only when changed
            // via Cmd+/-/0, so the user can immediately confirm the setting took effect.
            if !fontScale.isAtDefault {
                HStack(spacing: 4) {
                    Image(systemName: "textformat.size")
                        .chatFont(.caption2)
                    Text(fontScale.displayPercent)
                        .chatFont(.caption2, monospacedDigit: true)
                }
                .foregroundColor(.secondary)
                .help(L10n.chatFontScaleHelp)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
    }

    private func continueConversation(session: ChatSession) {
        guard !chatService.isStreaming, !semanticIndex.isIndexing, let url = activeServerURL() else { return }
        let selectedTargets = chatService.targets(for: session)
        chatService.continueConversation(
            baseURL: url,
            modelName: modelIdentifier(),
            targets: selectedTargets
        )
    }

    /// Segmented control for the session permission mode. Changeable only before the first user
    /// message. Once locked, the segments are disabled and a "new chat with this mode" button is
    /// placed on the right to provide a path to switch.
    private func modeBar(session: ChatSession) -> some View {
        let locked = session.isLockedForSettingsChange
        // Two-way bind session.mode to the SwiftUI Picker.
        // Only the switch to `.autoCommand` goes through a confirmation dialog: it is not
        // irreversible, but ask the user for a final confirmation before entering a mode where
        // "the LLM may misjudge something as safe".
        let modeBinding = Binding<SessionMode>(
            get: { session.mode },
            set: { newValue in
                guard !session.isLockedForSettingsChange else { return }
                if newValue == .autoCommand, session.mode != .autoCommand {
                    pendingAutoCommandConfirmation = true
                    return // Apply to session.mode after confirmation
                }
                session.mode = newValue
            }
        )
        return VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 8) {
                Image(systemName: session.mode.iconSystemName)
                    .foregroundColor(.secondary)
                    .chatFont(.caption)
                Picker(L10n.chatModePicker, selection: modeBinding) {
                    ForEach(SessionMode.allCases, id: \.self) { mode in
                        Text(mode.label).tag(mode)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .disabled(locked)
                .help(locked
                    ? L10n.chatModeLockedHelp
                    : L10n.chatModeHelp)
                .fixedSize()

                if locked {
                    // If you switch sessions while a pending approval originating from this
                    // session exists, the approval panel gets hidden behind another session and
                    // the mutating tool's Task suspends indefinitely. Until pending is resolved,
                    // disable the "new" button and prompt the user to approve / deny in the
                    // existing panel.
                    let hasPendingApprovalHere = approvalService.pending?.sessionID == session.id
                    Button {
                        let newID = chatService.newSession(mode: session.mode)
                        chatService.currentSessionID = newID
                    } label: {
                        Label(L10n.chatModeNewWithMode, systemImage: "plus.bubble")
                            .chatFont(.caption)
                    }
                    .buttonStyle(.borderless)
                    .disabled(hasPendingApprovalHere)
                    .help(hasPendingApprovalHere
                        ? L10n.chatModeNewBlockedPendingHelp
                        : L10n.chatModeNewSessionHelp)
                }

                Spacer()
            }
            if locked {
                Text(L10n.chatModeLockedNote)
                    .chatFont(.caption2)
                    .foregroundColor(.secondary)
                    .padding(.leading, 22) // Indent to align past the icon
            }
            // Show a persistent warning banner in auto-command mode. Since the approval UI is
            // thinned out, let the user grasp at a glance that "this session may now run things
            // automatically".
            if session.mode == .autoCommand {
                HStack(spacing: 6) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundColor(.orange)
                        .chatFont(.caption2)
                    // Wrap in LocalizedStringKey so the **bold** markdown still renders
                    // (Text(String) uses the verbatim initializer and would not parse it).
                    Text(LocalizedStringKey(L10n.chatAutoWarningBanner))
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
        .alert(L10n.chatAutoConfirmTitle, isPresented: $pendingAutoCommandConfirmation) {
            Button(L10n.chatAutoConfirmSwitch, role: .destructive) {
                session.mode = .autoCommand
            }
            Button(L10n.commonCancel, role: .cancel) {}
        } message: {
            Text(L10n.chatAutoConfirmMessage)
        }
    }

    private func targetBar(session: ChatSession) -> some View {
        // While a bench is running, changing the target selection makes `semantic_search`'s
        // scope vary between runs and breaks reproducibility, so disable the whole Menu including
        // "Manage targets…". Restored after the bench finishes (`benchRunner.isRunning == false`).
        // Changing the target after a session has started (= 1 or more user msgs) rewrites the
        // system prompt content and breaks llama.cpp's prompt cache prefix from position 0
        // (measured ~200s spikes). For the same reason as SessionMode, lock it so it is only
        // changeable before the first utterance.
        let lockedByBench = benchRunner.isRunning
        let lockedBySession = session.isLockedForSettingsChange
        let locked = lockedByBench || lockedBySession
        let lockReason: String? = lockedByBench
            ? L10n.chatTargetLockedBench
            : (lockedBySession ? L10n.chatTargetLockedSession : nil)
        let selected = chatService.targets(for: session)
        return HStack(spacing: 8) {
            Image(systemName: "folder")
                .foregroundColor(.secondary)
                .chatFont(.caption)

            Menu {
                if !session.targetIDs.isEmpty || session.folderTarget != nil {
                    Button {
                        chatService.clearTargets(sessionID: session.id)
                    } label: {
                        Label(L10n.chatTargetClear, systemImage: "xmark.circle")
                    }
                    Divider()
                }

                if targetService.targets.isEmpty {
                    Text(L10n.chatTargetNoneRegistered)
                } else {
                    // Build the top-level extraction and "parent → children array" grouping in one
                    // pass. The old code re-filtered all targets for each parent, making it O(M^2).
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
                                    // Visualize the parent-child relationship with tree chars +
                                    // indentation. SwiftUI Menu has no native indentation, so
                                    // substitute with unicode.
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
                    Label(L10n.chatTargetManage, systemImage: "gearshape")
                }
            } label: {
                HStack(spacing: 4) {
                    Text(targetLabel(selected))
                        .fontWeight(selected.isEmpty ? .regular : .medium)
                        .foregroundColor(selected.isEmpty ? .secondary : .primary)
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
            .help(lockReason ?? L10n.chatTargetManageHelp)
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

    private func targetLabel(_ selected: [ExplorationTarget]) -> String {
        if selected.isEmpty {
            return L10n.chatTargetNone
        } else if selected.count == 1 {
            return targetDisplayName(for: selected[0])
        } else {
            return L10n.chatTargetMore(targetDisplayName(for: selected[0]), selected.count - 1)
        }
    }

    /// Returns name + branch in the form "my-app (main)". Name only if the branch has
    /// not been fetched.
    private func targetDisplayName(for target: ExplorationTarget) -> String {
        if let branch = gitBranches.branches[target.id] {
            return "\(target.name) (\(branch))"
        }
        return target.name
    }

    /// When a parent target is toggled, bring its children (worktrees) to the same state at once.
    /// Cascade behavior: "select parent = whole tree", "deselect parent = deselect whole tree".
    /// Individual children can be toggled independently via separate buttons, so this also allows
    /// "parent + some children".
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
        // Since the body may be evaluated at ~30Hz, collapse the double traversal of `filter` +
        // `last(where:)` into one pass. The bigger the conversation history, the more it helps.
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
            // The old impl was `ScrollView + LazyVStack`, but that combination has LazyVStack
            // "synchronously realize intermediate rows all at once", so rewinding from the bottom
            // upward with the mouse wheel would instantiate heavy `MarkdownText` /
            // `MonospacedTextView` back to back and block the main thread for seconds.
            // `List(.plain)` switches to an `NSTableView`-based backing on macOS and does cell
            // reuse + unmount outside the viewport + incremental layout, so even with the same
            // history the amount of synchronous realize during scroll is greatly reduced.
            //
            // To match the look of the old `LazyVStack(spacing: 16) + .padding()`, each row gets
            // `listRowInsets` of 8pt vertical / 16pt horizontal, `listRowSeparator(.hidden)` to
            // remove separators, `listRowBackground(Color.clear)` for a transparent background,
            // and the list itself gets `scrollContentBackground(.hidden)`.
            List {
                ForEach(displayMessages) { message in
                    // `MessageRowView` has a per-row subscription scope via `@ObservedObject var
                    // message`. Token append (`message.content += text`) does not fire the
                    // session's @Published, so only the changed row is re-evaluated.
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
                // Confine the "total X.Xs" footer to a small view that subscribes only to
                // `turnState.lastTurnElapsed`. Even when an append to `session.messages`
                // re-evaluates ObservingSession, only displayMessages is rebuilt, and the footer's
                // own update happens independently via turnState.
                FinalTurnFooterView(
                    turnState: session.turnState,
                    isStreaming: chatService.isStreaming
                )
                .listRowSeparator(.hidden)
                .listRowBackground(Color.clear)
                .listRowInsets(EdgeInsets(top: 0, leading: 16, bottom: 0, trailing: 16))
                // Invisible sentinel for following the bottom. Target of
                // `scrollTo("bottom", anchor: .bottom)`. We could have used
                // `displayMessages.last?.id` instead, but during streaming the last assistant row
                // has variable height, and "scroll to that row with .bottom anchor" overshoots
                // past the footer in a hard-to-read way, so keep a dedicated sentinel placed below
                // the footer.
                Color.clear.frame(height: 1).id("bottom")
                    .listRowSeparator(.hidden)
                    .listRowBackground(Color.clear)
                    .listRowInsets(EdgeInsets())
            }
            .listStyle(.plain)
            .scrollContentBackground(.hidden)
            // Track whether the user is near the bottom and do not auto-scroll while scrolled up.
            // Same behavior as chat UIs like Slack / Discord.
            // Without this, every streaming token while scrolled up triggers a force-scroll to the
            // bottom, and `List` re-measures intermediate messages all at once and stutters.
            //
            // Since `ChatMessage` was made a class, token append does not fire the session's
            // @Published (= ConversationView's onChange does not run). Instead, detect "row grew →
            // ScrollView contentHeight increased" via geometry change to trigger auto-scroll /
            // hasNewBelow.
            .onScrollGeometryChange(for: ScrollSnapshot.self) { geometry in
                ScrollSnapshot(
                    offsetY: geometry.contentOffset.y,
                    contentHeight: geometry.contentSize.height,
                    containerHeight: geometry.containerSize.height
                )
            } action: { old, new in
                // While a button-driven scrollTo is in progress, do not cause additional scrollTo
                // / hasNewBelow changes from the geometry change it produces. Also skip
                // recomputing isAtBottom (if it drops to false at an intermediate position, a
                // later geometry event triggers yet another scrollTo and snowballs).
                if suppressAutoScroll { return }

                let contentGrew = (new.contentHeight - old.contentHeight) > 1
                let offsetMoved = abs(new.offsetY - old.offsetY) > 1
                // Content grew without the user moving = streaming update or new message append.
                // If following the bottom, scrollTo; otherwise show the "jump to latest" button.
                // We dropped standalone messages.count observation and unified on this path to
                // prevent repeated scrollTo from the consecutive appends within one turn (user /
                // assistant placeholder / tool placeholder...).
                if contentGrew, !offsetMoved {
                    if isAtBottom {
                        // Throttle to 100ms only during streaming. A throttled chunk comes back to
                        // the scrollTo path again when contentHeight grows further on the next
                        // flush, so it eventually follows the bottom. contentGrew also arrives the
                        // moment FinalTurnFooterView appears at the end of streaming, so the
                        // settle point at turn end is not missed either.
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
                // Recompute isAtBottom for offset changes from user action / auto-scroll.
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

    /// Bundles the values needed so `onScrollGeometryChange` can compare old/new into a single
    /// Equatable value type. Holds both contentHeight and offsetY to distinguish "content grew"
    /// from "the user moved".
    private struct ScrollSnapshot: Equatable {
        let offsetY: CGFloat
        let contentHeight: CGFloat
        let containerHeight: CGFloat
    }

    private func scrollToLatestButton(proxy: ScrollViewProxy) -> some View {
        Button {
            // Jumping to the bottom while scrolled up makes LazyVStack realize all intermediate
            // messages and blocks the main thread for a long time. In addition, if a streaming
            // token's geometry change arrives during that, additional scrollTo piles up and
            // snowballs.
            //
            // Mitigations:
            //  - Set `suppressAutoScroll` to fully stop the additional scrollTo from the geometry
            //    handler that runs during scrollTo.
            //  - Set `isAtBottom = true` / `hasNewBelow = false` first to lock the UI state to
            //    "bottom", flushing the button's dismiss animation before scrollTo.
            //  - Snap scrollTo itself with animation disabled, deferred to the next runloop.
            //  - Release the suppression flag after several frames, returning to the geometry
            //    handler's normal tracking once SwiftUI has finished reflecting the scrollTo
            //    result.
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
                // Keep suppression active while the geometry settle events after scrollTo
                // completion keep arriving. LazyVStack's realize needs a few frames to finish, so
                // do not cut it tight here; allow ~0.25s of slack.
                try? await Task.sleep(nanoseconds: 250_000_000)
                suppressAutoScroll = false
            }
        } label: {
            HStack(spacing: 6) {
                Image(systemName: "arrow.down")
                    .chatFont(.caption, weight: .semibold)
                Text(L10n.chatScrollLatest)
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

    /// A chip that displays chunks injected by preassembly compactly as "context: ...".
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
                    Text(L10n.chatInputBenchDisabled)
                        .foregroundColor(Color.secondary.opacity(0.6))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 6)
                        .allowsHitTesting(false)
                } else if inputText.isEmpty {
                    Text(L10n.chatInputPlaceholder)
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
            // Dynamically adjust height between 1 and maxInputLines lines based on the number of
            // line breaks. Past the cap, scroll internally (ChatTextEditor's NSScrollView).
            // Passing maxHeight to SwiftUI makes it expand to the max under flexible
            // interpretation, so we must specify the precomputed fixed height via `height:`.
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

    /// Dynamic height of the chat input field. Treating the number of line breaks (`\n`) as the
    /// line count, scale between 1 and 5 lines; beyond that, leave it to internal scrolling. A
    /// long single line that wraps becomes visually multi-line, in which case ChatTextEditor's
    /// NSScrollView absorbs it with horizontal scroll disabled + vertical scroll enabled.
    private static let inputLineHeight: CGFloat = 18 // Approximate line height of the body font
    private static let inputVerticalPadding: CGFloat = 14 // Including textContainerInset + frame padding
    private static let maxInputLines: Int = 5

    private var dynamicInputHeight: CGFloat {
        let lines = max(1, inputText.components(separatedBy: "\n").count)
        let capped = min(Self.maxInputLines, lines)
        return CGFloat(capped) * Self.inputLineHeight + Self.inputVerticalPadding
    }

    private var sendButtonDisabled: Bool {
        // During streaming it acts as a cancel button, so enable it. However, while a bench is
        // running the bench itself is the driver, so disable the user-side cancel (the user stops
        // it via the "Abort" button next to the "Bench" button).
        if benchRunner.isRunning { return true }
        if chatService.isStreaming { return false }
        // During full indexing the embedding server uses the GPU and the chat-side llama-server
        // is stopped, so block sending.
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
                // Send to the session the command was typed in, with what it
                // has now: the selection may have moved during the expansion.
                guard chatService.session(id: session.id) != nil else { return }
                chatService.send(
                    message: final,
                    displayContent: displayLabel,
                    baseURL: url,
                    modelName: modelIdentifier(),
                    targets: chatService.targets(for: session),
                    sessionID: session.id
                )
            }
        } else {
            chatService.send(
                message: captured,
                baseURL: url,
                modelName: modelIdentifier(),
                targets: chatService.targets(for: session)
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

    /// Suggestion list for the current input text and chat session.
    /// If whitespace has begun (e.g. `/cmd `) and the cmd part exactly matches a registered
    /// command name, judge it as "the user finished selecting and is typing arguments" and hide
    /// the suggestions (natural behavior after Tab completion).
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

    /// Highlight clamped so it never exceeds the number of candidates.
    private var clampedSlashHighlight: Int {
        let count = currentSlashSuggestions.count
        guard count > 0 else { return 0 }
        return min(max(slashHighlightIndex, 0), count - 1)
    }

    /// Move the highlight up/down with arrow keys, wrapping around.
    private func moveSlashHighlight(by delta: Int) {
        let count = currentSlashSuggestions.count
        guard count > 0 else { return }
        let base = clampedSlashHighlight
        slashHighlightIndex = ((base + delta) % count + count) % count
    }

    /// Commit and send the highlighted candidate on Enter. When there are no suggestions, return
    /// false so the caller (ChatTextEditor) continues the normal send flow.
    private func commitHighlightedSlash() -> Bool {
        let suggestions = currentSlashSuggestions
        guard !suggestions.isEmpty else { return false }
        guard let sid = chatService.currentSessionID,
              let session = chatService.session(id: sid) else { return false }
        let cmd = suggestions[clampedSlashHighlight]
        selectSlashCommand(cmd, session: session)
        return true
    }

    /// Complete the highlighted command name into the input field on Tab. Does not send; appends
    /// a trailing space so you can move on to argument input. With whitespace present,
    /// currentSlashSuggestions automatically returns an empty array, so the suggestions also close.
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
                // Auto-scroll so the highlighted item is always on screen when moved with arrow
                // keys.
                let clamped = min(max(slashHighlightIndex, 0), suggestions.count - 1)
                guard clamped >= 0, clamped < suggestions.count else { return }
                withAnimation(.easeInOut(duration: 0.1)) {
                    proxy.scrollTo(suggestions[clamped].id, anchor: .center)
                }
            }
            .onChange(of: inputText) {
                // Reset the highlight to the top when the query changes and candidates shrink.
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
        let allTargets = targetService.targets
        Task {
            let argSubstituted = slashCommands.expand(cmd, arguments: args)
            let final = await slashCommands.expandShellSubstitutions(
                in: argSubstituted,
                targets: allTargets,
                scope: cmd.scope
            )
            // Send to the session the command was picked in, with what it has
            // now: the selection may have moved during the expansion.
            guard chatService.session(id: session.id) != nil else { return }
            chatService.send(
                message: final,
                displayContent: displayLabel,
                baseURL: url,
                modelName: modelIdentifier(),
                targets: chatService.targets(for: session),
                sessionID: session.id
            )
        }
    }

    /// Endpoint/model resolution lives in ChatBackendEndpoint, shared with the
    /// CLI bridge so both front-ends drive ChatService identically.
    private func activeServerURL() -> URL? {
        ChatBackendEndpoint.activeServerURL()
    }

    private func serverEndpoint() -> String {
        ChatBackendEndpoint.serverEndpoint
    }

    private func modelIdentifier() -> String {
        ChatBackendEndpoint.modelIdentifier()
    }
}

/// Formats elapsed time in `ms` / `s` / `m s` units. Placed outside ChatView so fileprivate sub
/// views such as `TurnChromeView` can use it too.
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

/// The "running… X.Xs" and "tool call limit reached" banners inserted below `messagesArea`. Both
/// subscribe only to `ChatTurnState` and do not react to changes in the whole `ChatSession` or
/// `messages`. Even when `session.messages.append` re-evaluates `ObservingSession`, this view's
/// subscription is on a separate line so unnecessary re-evaluation does not propagate.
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
            Text(L10n.chatTurnToolLimitReached(maxToolRounds))
                .chatFont(.caption)
                .foregroundColor(.secondary)
            Spacer()
            Button {
                onContinue()
            } label: {
                Label(L10n.chatTurnContinue, systemImage: "arrow.right.circle.fill")
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.small)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(Color.orange.opacity(0.08))
    }
}

/// Updates "running… X.Xs" every 0.5s relative to the turn start time. Receives only `startedAt`
/// as a `let`, so `TimelineView`'s periodic updates stay confined to this view.
private struct LiveTurnTimerView: View {
    let startedAt: Date

    var body: some View {
        TimelineView(.periodic(from: startedAt, by: 0.5)) { context in
            HStack(spacing: 6) {
                ProgressView().controlSize(.mini)
                Text(L10n.chatTurnRunning(formatTurnElapsed(context.date.timeIntervalSince(startedAt))))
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

/// The "total X.Xs" footer shown at the end of `messagesArea`'s `LazyVStack`. Subscribes directly
/// to `ChatTurnState`, so this view is unaffected even when an append to `session.messages`
/// re-evaluates the whole `ObservingSession` (and vice versa).
private struct FinalTurnFooterView: View {
    @ObservedObject var turnState: ChatTurnState
    let isStreaming: Bool

    var body: some View {
        if !isStreaming, let elapsed = turnState.lastTurnElapsed {
            HStack(spacing: 6) {
                Image(systemName: "checkmark.seal.fill")
                    .foregroundColor(.green)
                    .chatFont(.caption2)
                Text(L10n.chatTurnTotal(formatTurnElapsed(elapsed)))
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
    /// While true, the up/down arrow keys and Enter are hijacked for the parent's slash suggestion
    /// operations. When the suggestions are gone, normal key behavior (cursor move / send) returns.
    var slashActive: Bool = false
    /// delta = -1 (Up) / +1 (Down).
    var onSlashMove: (Int) -> Void = { _ in }
    /// Commit on Enter. If it returns true, the parent is considered to have consumed it and the
    /// textView is cleared.
    var onSlashCommit: () -> Bool = { false }
    /// Complete into the input field on Tab. If it returns true, the parent is considered to have
    /// consumed it. The textView's content is rewritten on the parent side (binding), so leave it
    /// to updateNSView's sync.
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
        // SwiftUI recreates this struct on every state change, but the Coordinator keeps holding
        // the old reference from makeCoordinator(). Unless we overwrite it every frame to reflect
        // the latest closures such as slashActive and onSlashCommit, the arrow key / Enter hijack
        // does not work.
        context.coordinator.parent = self

        guard let textView = scrollView.documentView as? NSTextView else { return }
        // Stop writing back during IME composition (it would destroy marked text and lose chars).
        if textView.hasMarkedText() { return }
        if textView.string != text {
            textView.string = text
            // Place the cursor at the end right after replacing text from the parent-side binding.
            // By default it returns to the front, so typing args right after Tab-completing
            // "/cmd " would insert them in front like `args/cmd ` and no longer be recognized as a
            // slash command.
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
            // Do not reflect to the binding during IME composition.
            if textView.hasMarkedText() { return }
            parent.text = textView.string
        }

        func textView(_ textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
            // While suggestions are shown, route arrow keys / Enter / Tab to the parent.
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
                Text(L10n.chatTargetsManageTitle)
                    .chatFont(.title3, weight: .bold)
                Spacer()
                Button(L10n.commonClose) { isPresented = false }
                    .keyboardShortcut(.cancelAction)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)

            Divider()

            Form {
                Section(L10n.chatTargetsRegistered) {
                    if service.targets.isEmpty {
                        Text(L10n.chatTargetsEmpty)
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
                                .help(L10n.commonDelete)
                            }
                        }
                    }
                }

                Section(L10n.chatTargetsAddSection) {
                    LabeledContent(L10n.commonPath) {
                        HStack {
                            TextField("", text: $newPath)
                                .textFieldStyle(.roundedBorder)
                                .chatFont(.body, design: .monospaced)
                            Button(L10n.commonChoose) {
                                chooseFolder()
                            }
                        }
                    }
                    if !newPath.isEmpty {
                        LabeledContent(L10n.commonName) {
                            Text(derivedName(from: newPath))
                                .foregroundColor(.secondary)
                        }
                    }
                    HStack {
                        Spacer()
                        Button(L10n.commonAdd) {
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
        return L10n.chatToolCallsCount(body, calls.count)
    }
}

// MARK: - Tool Call View

private struct ToolCallView: View {
    let call: ToolInvocation
    @State private var expanded: Bool
    @Environment(\.chatZoom) private var chatZoom

    /// Write-family tools should show the diff preview immediately, so default to expanded.
    /// Others (read/grep/git inspection, etc.) default to collapsed.
    private static let defaultExpandedTools: Set<String> = ["Write", "Edit", "git_commit"]

    /// Even for auto-expand tools, default to collapsed when the result exceeds this size. This
    /// prevents the "not responding" state where, when the user scrolls back up through history,
    /// LazyVStack realizes a large number of cells simultaneously and the MonospacedTextView
    /// inside each cell (NSTextView creation + initial layout run) saturates the main thread.
    /// When the result is small (a simple edit of 1 to a few dozen lines), keep auto-expanding.
    /// During streaming, resultText does not exist yet, so length=0 → auto-expand continues.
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
                    Text(L10n.chatToolRunning)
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
        // Distinguish user-decided denial (`[USER_DENIED]`) from tool failure and display it with
        // an "orange hand.raised" instead of a "red xmark". The tool_result sent to the LLM begins
        // with `Error: [USER_DENIED]`, so isError itself stays true (dedup invalidation /
        // clearReason classification keep working), but the on-screen semantics move to a separate
        // lane.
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
                            Text(L10n.chatToolCollapse)
                        } else if result.isEmpty {
                            Text(L10n.chatToolNoResult)
                        } else {
                            Text(L10n.chatToolShowResult(lineCount(result), result.count))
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
                        // Tools that return long text such as grep / read_file / MCP results are
                        // offloaded to the height-capped `BoundedMonospacedTextView`.
                        // - Short results: fit naturally at text height
                        // - Long results: read via internal scroll capped at 400pt
                        // Without this cap, on a jump to the bottom, while LazyVStack realizes
                        // cells, TextKit synchronously lays out the full text and the main thread
                        // freezes. Setting a cap keeps a single cell's layout cost limited to
                        // around the viewport.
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

    /// Results of write-family tools (`Write`/`Edit`/`git_commit`) contain a diff, so render them
    /// with background colors via `DiffBlockView`. Other tools (grep / read / via MCP) are kept as
    /// plain text so markdown list markers like `-` are not mistakenly given a red background.
    fileprivate static let diffColorizedTools: Set<String> = ["Write", "Edit", "git_commit"]

    /// Plain monospace attributed string for non-diff tool results. Passed to `MonospacedTextView`
    /// to offload TextKit rendering so the main thread does not stall when expanding long grep /
    /// read_file / MCP results.
    /// Multiplies `scale` (= `chatZoom.scale`) into the NSFont size to stay consistent with the
    /// font-scale feature. Include scale in the cache key to make different scales separate
    /// entries (scale is ~14 values from 0.7 to 2.0, so memory growth is acceptable).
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
                .foregroundColor: NSColor.labelColor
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

/// Claude Code-style diff display. By using TextKit (`MonospacedTextView`) and passing just a
/// single `NSAttributedString`, it avoids the layout explosion caused by SwiftUI's per-line VStack
/// (a "not responding" freeze on 4 consecutive file edits). The background color extending to the
/// end of the line is achieved via `LineBackgroundLayoutManager`'s `drawBackground` override,
/// keeping the Claude Code-style look intact.
private struct DiffBlockView: View {
    let text: String
    @Environment(\.chatZoom) private var chatZoom

    private enum LineKind {
        case added, removed, hunkHeader, fileHeader, other
    }

    var body: some View {
        // A diff can also become long text like grep / read results, so cap the height with
        // `BoundedMonospacedTextView`. 500pt is slightly larger than the tool result side (400pt)
        // because a diff is easier to read when the surrounding context lines are visible at the
        // same time. A huge diff is read via internal scroll.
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

    /// Multiplies `scale` (= `chatZoom.scale`) into the NSFont size. Included in the cache key to
    /// make different scales separate entries.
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
                // Appending the newline with the same attributes makes the background extend
                // properly up to empty lines and just before line breaks.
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

/// Per-message display. By holding `@ObservedObject var message`, only this row is re-evaluated
/// when a token append (`message.content += text`) arrives. The `session.messages` array itself
/// does not change, so other rows and the whole `ConversationView` are not invalidated.
private struct MessageRowView: View {
    @ObservedObject var message: ChatMessage
    let isStreaming: Bool
    let isLastAssistant: Bool
    /// turnState reference to pass to `ThinkingIndicator`. By receiving it as a `let` rather than
    /// `@ObservedObject`, this row itself is not re-evaluated even when
    /// `turnState.awaitingFirstByteSince` etc. change (only the child `ThinkingIndicator`
    /// observes). A class reference is compared by identity, so SwiftUI sees no value diff either.
    let turnState: ChatTurnState

    var body: some View {
        // The old code made two full-text copies per body evaluation via
        // `message.content.trimmingCharacters(...)`. Each time content grows during streaming the
        // O(n) copies pile up and cause stutter. Replaced with a lightweight check that "just
        // scans for the first non-whitespace char from the front", and left building the trimmed
        // string to the cache / incremental paths inside `MarkdownText` / `StreamingMarkdownText`
        // (both trim per text segment internally).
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
                            // During streaming (`completedAt == nil`), avoid full Markdown parsing
                            // and fall back to lightweight rendering that only detects code
                            // fences. After completion, switch to the normal `MarkdownText`: a
                            // two-stage render that interprets lists / headings / emphasis, etc.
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

/// "Thinking…" indicator. By subscribing to `turnState.awaitingFirstByteSince` itself with
/// `@ObservedObject`, `MessageRowView` itself does not react to turnState changes, so the whole
/// conversation list is not re-evaluated when only the "thinking" state changes (the subscription
/// scope is confined to this indicator).
///
/// When the wait exceeds the threshold (60s), switch to a "processing prompt… N.Ns" label to make the
/// situation where KV cache rebuild or warm-up is taking long visible to the user. Stay static
/// until the threshold is reached, and during that time do not run `TimelineView`'s periodic
/// driving (avoiding the waste of evaluating the body every 0.5s when nothing changes visually).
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
            Text(L10n.chatThinking)
                .foregroundColor(.secondary)
        }
    }

    /// Sub view that starts `TimelineView(.periodic)` only after the threshold is reached.
    /// `.task(id: startedAt)` redoes the sleep each time the wait start time changes, so within
    /// the same turn there is only one wakeup as long as `awaitingFirstByteSince` does not change.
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
                            Text(L10n.chatThinkingPromptProcessing(elapsed))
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

/// A chip that displays chunks injected by preassembly compactly as "context: ...". On hover, a
/// tooltip shows which line ranges from which CLAUDE.md/AGENTS.md were used. This conveys to the
/// user that the local LLM could answer immediately backed by preassembly (making the Mac app's
/// added value visible).
/// Shows "auto-resumed because the previous round was an empty response" as a small capsule above
/// the assistant. The data source is `ChatMessage.recoveryMetadata`, which ChatService projects
/// only onto the newest assistant on the auto-retry recovery side. Even when recovery went through
/// a tool call, it is re-attached to the final visible assistant, so the user sees only "the row
/// where the retry definitively landed" marked. The help (tooltip) emits the same ID as the JSONL
/// `retry_event_id`, so this row in the UI can be matched 1:1 with the JSONL
/// `empty_response_auto_retry_resolved`.
private struct AutoRetryRecoveryChip: View {
    let metadata: RecoveryMetadata

    var body: some View {
        HStack(spacing: 4) {
            Image(systemName: "arrow.clockwise")
                .chatFont(.caption2)
            Text(L10n.chatRecoveryLabel)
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
        let prefix = L10n.chatRecoveryPrefix(metadata.triggerRound)
        let outcomeLabel: String? = metadata.outcome.map { outcome in
            switch outcome {
            case .finalAnswer: return L10n.chatRecoveryOutcomeFinalAnswer
            case .emptyAgain: return L10n.chatRecoveryOutcomeEmptyAgain
            case .cancelled: return L10n.chatRecoveryOutcomeCancelled
            case .error: return L10n.chatRecoveryOutcomeError
            case .maxRounds: return L10n.chatRecoveryOutcomeMaxRounds
            }
        }
        let idHint = " · event=\(metadata.eventID.uuidString.prefix(8))"
        if let outcomeLabel {
            return L10n.chatRecoveryOutcomeLine(prefix, outcomeLabel, idHint)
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

/// Single session row display. By holding `@ObservedObject` per row, only the row whose
/// `session.title` or other fields updated is re-evaluated. The parent `ChatView` body is
/// re-evaluated on add/remove/reorder of the `chatService.sessions` array, so here it plays the
/// role of absorbing other field updates within a narrow scope.
private struct SessionRow: View {
    @ObservedObject var session: ChatSession
    let chatService: ChatService
    /// While a bench is running, the bench itself creates new sessions, so if the user could
    /// delete arbitrary sessions, the bench-only session would get caught up and state observation
    /// would become unstable. Suppress the delete menu only while running.
    @ObservedObject var benchRunner: BenchRunnerService = .shared
    /// Observed to show "target project / branch" on the second line of the session row. Only the
    /// relevant row is re-evaluated on each session.targetIDs or branches update.
    @ObservedObject var targetService: ExplorationTargetService = .shared
    @ObservedObject var folderTrust: FolderTrustService = .shared
    @ObservedObject var gitBranches: GitBranchService = .shared

    /// Flag to show the "regenerate title" button only on hover.
    @State private var isHovered: Bool = false

    var body: some View {
        HStack(alignment: .center, spacing: 6) {
            VStack(alignment: .leading, spacing: 2) {
                Text(session.title)
                    .lineLimit(1)
                    .truncationMode(.tail)
                // Show the selected project / branch on the second line. To keep the same line
                // height even when nothing is selected, render a single space instead of an empty
                // string (`Text("")` makes SwiftUI not compute line height and collapse the line).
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
            Button(L10n.chatSessionRegenerateTitle) {
                chatService.regenerateSessionTitle(sessionID: session.id)
            }
            .disabled(!canRegenerateTitle)
            Divider()
            Button(L10n.commonDelete, role: .destructive) {
                chatService.deleteSession(id: session.id)
            }
            .disabled(benchRunner.isRunning)
        }
    }

    /// Condition under which "regenerate title" can be enabled. Disabled for an empty session with
    /// no user message since there is nothing to summarize. Also disabled while inFlight to prevent
    /// double-launch.
    /// (Enabled even if the auxiliary LLM is not running: pressing it drops to `.queued` and is
    /// executed via the path picked up by backfill on launch completion.)
    private var canRegenerateTitle: Bool {
        guard session.messages.contains(where: { $0.role == .user }) else { return false }
        return session.titleGenerationState != .inFlight
    }

    /// Returns a summary of the first selected target's name + branch, like
    /// "my-app / main" (plus a "+N more" suffix when several are selected). Empty string
    /// if nothing is selected.
    private var projectSubtitle: String {
        let selected = chatService.targets(for: session)
        guard let first = selected.first else { return "" }
        let label: String
        if let branch = gitBranches.branches[first.id], !branch.isEmpty {
            label = "\(first.name) / \(branch)"
        } else {
            label = first.name
        }
        if selected.count > 1 {
            return L10n.chatTargetMore(label, selected.count - 1)
        }
        return label
    }
}

// MARK: - Title regeneration affordance (own observation scope)

/// The title regeneration affordance shown at the right edge of `SessionRow`, factored out.
/// By confining the observation of `AuxiliaryLLMService.shared.status` to this small view, it
/// prevents model download progress (`.downloading(progress:)` published at ~100ms intervals) from
/// re-evaluating every row in the sidebar.
///
/// `session` is already `@ObservedObject` on the SessionRow side, so here it is received as a class
/// reference, and redraws are driven by either the parent SessionRow's re-evaluation or
/// `auxiliary`'s publish.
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
            .help(L10n.chatTitleFailedHelp)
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

    /// Help text for the `.queued` badge. Changes wording based on the auxiliary LLM launch status.
    private var queuedHelpText: String {
        switch auxiliary.status {
        case .running: L10n.chatAuxWaiting
        case .starting: L10n.chatAuxStarting
        case .downloading: L10n.chatAuxDownloading
        case .disabled: L10n.chatAuxDisabled
        case .modelMissing: L10n.chatAuxModelMissing
        case .backoffCoolingDown: L10n.chatAuxBackoff
        case .downloadFailed, .error, .stopped: L10n.chatAuxStopped
        }
    }

    /// Help text for the regenerate button in the normal case. When the auxiliary LLM is not
    /// running, tell in advance that pressing it results in `.queued`.
    private var regenerateHelpText: String {
        if case .running = auxiliary.status {
            return L10n.chatTitleRegenerate
        }
        return L10n.chatTitleRegenerateQueued
    }
}

// MARK: - Session-scoped re-render wrapper

/// Wrapper that subscribes to the passed `ChatSession` with `@ObservedObject` while re-evaluating
/// only the inner content closure on session updates. The `ChatView` body only holds a reference
/// to the session class instance and does not subscribe to the session's `@Published`, so a
/// `session.messages` update from a streaming token re-evaluates only this wrapper's body.
private struct ObservingSession<Content: View>: View {
    @ObservedObject var session: ChatSession
    @ViewBuilder let content: () -> Content

    var body: some View {
        content()
    }
}

// MARK: - Stats Bar (own observation scope)

/// By subscribing to `BackendStatsService` only in this View, stats updates during streaming do
/// not cause a body re-evaluation of the whole `ChatView`.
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

/// A compact banner displaying progress during indexing. Since it subscribes only to
/// `SemanticIndexProgress`, per-file / per-chunk updates do not re-evaluate the whole `ChatView`.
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
            return L10n.chatIndexingNamed(name)
        }
        return L10n.chatIndexingGeneric
    }

    private var detail: String? {
        let total = progress.filesTotal
        let done = progress.filesDone
        let chunks = progress.chunkCount
        if total > 0 {
            let pct = Int((Double(done) / Double(total)) * 100)
            return L10n.chatIndexingProgress(done, total, chunks, pct)
        }
        return progress.currentFile
    }
}

// MARK: - Inline approval panel

/// Approval UI displayed by replacing the input field. Rather than being modal like Claude Code,
/// it stays persistently visible at the bottom of the chat so the pending approval is visible
/// without stealing focus. `onDeny` can be passed an optional denial reason (`String?`); pressing
/// the "deny with reason" button expands a TextField inline. A simple denial without a reason
/// passes `nil`, and the Service-side formatter substitutes "(none)".
///
/// To preserve input focus with `@FocusState`, pass `pending.id` to the View's `id(_:)` so state
/// is kept within the same approval and reset when a different approval arrives (by default the
/// View is rebuilt on the parent side when pending.id changes, but make it explicit just in case).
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
            Button(L10n.chatApprovalDeny, role: .cancel) { onDeny(nil) }
                .keyboardShortcut(.cancelAction)
            Button(L10n.chatApprovalDenyWithReason) {
                reasonMode = true
                reasonFocused = true
            }
            Button(L10n.chatApprovalApprove, action: onApprove)
                .keyboardShortcut(.defaultAction)
                .buttonStyle(.borderedProminent)
        }
    }

    private var reasonInputRow: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(L10n.chatApprovalReasonPrompt)
                .chatFont(.caption)
                .foregroundColor(.secondary)
            TextField(
                L10n.chatApprovalReasonPlaceholder,
                text: $reasonText,
                axis: .vertical
            )
            .textFieldStyle(.roundedBorder)
            .lineLimit(2 ... 4)
            .focused($reasonFocused)
            .onSubmit { submitReason() }
            HStack(spacing: 8) {
                Spacer()
                Button(L10n.commonCancel, role: .cancel) {
                    reasonMode = false
                    reasonText = ""
                }
                .keyboardShortcut(.cancelAction)
                Button(L10n.chatApprovalDenySubmit) { submitReason() }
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
