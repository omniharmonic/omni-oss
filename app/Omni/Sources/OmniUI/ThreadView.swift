import OmniClient
import OmniCore
import SwiftUI
import UniformTypeIdentifiers

/// One thread: its transcript and the composer.
struct ThreadView: View {
    let session: SessionModel
    @Bindable var model: ThreadModel
    @State private var voiceExpanded = false
    /// The conversation screen fills the thread ("Conversation view (new)"); Back returns to the transcript.
    @State private var conversationShown = false
    /// Type on the screen: the composer takes focus when it comes back.
    @State private var focusComposer = false
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// Whether the end of the conversation is kept in view (`TranscriptFollow`).
    @State private var follow = TranscriptFollow()
    @State private var readerScrolls = false
    init(session: SessionModel, model: ThreadModel) {
        self.session = session; self.model = model
        _voiceExpanded = State(initialValue: session.voiceThreadID == model.threadID)
        // A new-thread voice session handed off to this thread opens on the screen.
        _conversationShown = State(initialValue: Self.showsConversationOnOpen(
            conversationView: ConversationDevice.sharedTurnPreferences.conversationView,
            voiceThreadID: session.voiceThreadID, threadID: model.threadID))
    }

    /// While the screen shows, the thread's transcript, banners and composer give it the whole area.
    private var screenShown: Bool { conversationShown && !model.isUnavailable }

    static func showsConversationOnOpen(conversationView: Bool, voiceThreadID: String?, threadID: String) -> Bool {
        conversationView && voiceThreadID == threadID
    }

    var body: some View {
        GeometryReader { area in
            // Keep the composer and voice owner stable while the transcript changes
            // from loading to loaded (or an error).
            ZStack { if !screenShown { transcript } }
                .safeAreaInset(edge: .bottom, spacing: 0) {
                    if !model.isUnavailable {
                        VStack(spacing: 0) {
                            if !screenShown {
                                banners
                                Divider()
                            }
                            ConversationVoiceControl(session: session, model: model, expanded: $voiceExpanded,
                                                     maximumHeight: max(120, min(280, area.size.height * 0.42)),
                                                     conversationShown: $conversationShown, screenHeight: area.size.height,
                                                     title: barTitle, offersConversationScreen: true,
                                                     onType: { focusComposer = true })
                            if !screenShown {
                                Composer(
                                    text: $model.draft,
                                    placeholder: "Message Omni…",
                                    canSend: model.canSend,
                                    isRunning: model.isRunning,
                                    isStopping: model.isStopping,
                                    onSend: { Task { await model.send() } },
                                    onStop: { Task { await model.stop() } },
                                    focusOnAppear: focusComposer || Composer<EmptyView>.focusesByDefault,
                                    tray: model.attachments,
                                    attachBlock: model.attachmentBlock
                                ) {
                                    if model.offersModelChoice { ThreadModelPicker(model: model) }
                                }
                                .fixedSize(horizontal: false, vertical: true)
                                .onAppear { focusComposer = false }
                                // The model list is read whenever the box (and its chip) comes into view.
                                .task(id: model.threadID) { await model.loadModels() }
                            }
                        }
                        // Keep scrolling messages from showing through the voice/composer dock.
                        .background(Color.composerSurface)
                    }
                }
        }
        .navigationTitle(barTitle)
        #if os(iOS)
        // A thread's own title, whole, in the bar; its state under it. (A label in the bar
        // was cut down to a sliver on an iPhone.)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .principal) {
                let state = model.thread.map { $0.gone ? "No longer available" : ThreadGrouping.title(for: $0.state) }
                // Voice and New Chat share the bar. The title and its state on one line each when
                // the title fits; a longer title takes both lines instead of being cut (its state
                // is still read out, and shown in the list).
                ViewThatFits(in: .horizontal) {
                    VStack(spacing: 0) {
                        Text(barTitle).font(.headline).lineLimit(1).fixedSize(horizontal: true, vertical: false)
                        if let state {
                            Text(state).font(.caption).foregroundStyle(Color.quietText)
                                .lineLimit(1)
                                .fixedSize(horizontal: true, vertical: false)
                        }
                    }
                    Text(barTitle).font(.subheadline.weight(.semibold))
                        .lineLimit(2)
                        .multilineTextAlignment(.center)
                        .minimumScaleFactor(0.8)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .accessibilityLabel(state.map { "\(barTitle), \($0)" } ?? barTitle)
                // A bar does not grow with the text size (the system shows its items large
                // on a long press instead); held to sizes that fit it.
                .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
                .accessibilityElement(children: .combine)
                .accessibilityAddTraits(.isHeader)
            }
        }
        #else
        .toolbar {
            if let thread = model.thread {
                ToolbarItem {
                    Label(ThreadGrouping.title(for: thread.state), systemImage: StateStyle.symbol(thread.state))
                        .labelStyle(.titleAndIcon)
                        .font(.callout)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 3)
                        .foregroundStyle(Color.quietText)
                        // The glass toolbar also contains Voice. Keep the state's
                        // short label whole while the navigation title can truncate.
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                        .layoutPriority(1)
                        .accessibilityLabel("State: \(ThreadGrouping.title(for: thread.state))")
                }
            }
        }
        #endif
        .toolbar {
            // Voice here talks in this thread; New Chat leaves it for a new one.
            ToolbarItemGroup(placement: .primaryAction) {
                Button("Voice", systemImage: "waveform") {
                    session.showVoice(in: model.threadID); voiceExpanded = true
                    conversationShown = ConversationDevice.sharedTurnPreferences.conversationView
                }
                .labelStyle(.iconOnly)
                .accessibilityLabel("Voice")
                .accessibilityIdentifier("voice.open")
                .disabled(model.isUnavailable)
                NewChatButton(session: session)
            }
        }
        .onAppear {
            model.setSceneActive(scenePhase == .active && !PrivacyLock.shared.locked)
        }
        .onChange(of: scenePhase) {
            model.setSceneActive(scenePhase == .active && !PrivacyLock.shared.locked)
            // Back at the front: a model added or signed in on the server shows without a relaunch.
            if scenePhase == .active { Task { await model.loadModels() } }
        }
        .onChange(of: PrivacyLock.shared.locked) { model.setSceneActive(scenePhase == .active && !PrivacyLock.shared.locked) }
        .task(id: model.threadID) { await session.openThread(model) }
        .onDisappear { model.close() }
    }

    /// The thread's title; the list's, while the thread itself has not loaded (or never will).
    private var barTitle: String {
        model.thread == nil ? session.threads.thread(model.threadID).map(ThreadGrouping.displayTitle) ?? model.title : model.title
    }

    @ViewBuilder private var transcript: some View {
        switch model.phase {
        case .idle, .loading:
            PlaceholderRows(label: "Loading the conversation", count: 3)
                .padding()
                .frame(maxWidth: Metrics.column)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        case .failed where model.isUnavailable:
            // The agent no longer has it: say so once, and offer the way out. Nothing retries.
            ContentUnavailableView {
                Label("This conversation is no longer available", systemImage: "bubble.left.and.exclamationmark.bubble.right")
            } description: {
                Text("The agent no longer has it, so it can't be opened or continued. You can remove it from your list.")
                if let problem = session.threads.removeError {
                    Text(problem).foregroundStyle(Color.failureText)
                }
            } actions: {
                Button("Remove from List") { Task { await session.removeThread(model.threadID) } }
                    .prominentButton()
                    .disabled(session.threads.removingID != nil)
                    .accessibilityHint("Takes this thread out of your list")
                Button("Check Again") { Task { await model.checkAgain() } }
                    .accessibilityHint("Asks the server for this conversation once more")
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        case .failed(let message):
            ContentUnavailableView {
                Label("Couldn't open this thread", systemImage: "exclamationmark.bubble")
            } description: {
                Text(message)
            } actions: {
                Button("Try Again") { Task { await model.checkAgain() } }
                    .prominentButton()
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        case .loaded:
            ScrollViewReader { proxy in
                ScrollView {
                    // Eager, not lazy (owner report 2026-11-17): a LazyVStack places the opening offset
                    // from ESTIMATED row heights, so a long thread could open past its real end on a
                    // blank screen until scrolled up. A thread holds at most 200 stored messages.
                    VStack(alignment: .leading, spacing: 14) {
                        if model.timeline.isEmpty {
                            Text("No messages yet").foregroundStyle(Color.quietText).frame(maxWidth: .infinity)
                        }
                        ForEach(model.timeline) { item in
                            TimelineRow(item: item, model: model, approvals: session.approvals, cards: session.cards)
                        }
                        TranscriptFooter(isWorking: showsWorking, answer: copyableAnswer).id("bottom")
                    }
                    .padding([.horizontal, .top])
                    .padding(.bottom, 4)
                    .frame(maxWidth: Metrics.column, alignment: .leading)
                    .frame(maxWidth: .infinity)
                }
                // A short conversation starts at the top; a long one opens at its end and
                // stays there as the answer grows — unless the reader has scrolled up, when what
                // they are reading stays still.
                .defaultScrollAnchor(.top, for: .alignment)
                .defaultScrollAnchor(.bottom, for: .initialOffset)
                .defaultScrollAnchor(follow.following ? .bottom : .top, for: .sizeChanges)
                .onScrollPhaseChange { _, phase in readerScrolls = phase == .tracking || phase == .interacting || phase == .decelerating }
                .onScrollGeometryChange(for: ScrollSpot.self, of: ScrollSpot.init) { old, new in
                    var next = follow
                    next.moved(from: old, to: new, byReader: readerScrolls)
                    if next != follow { follow = next }
                }
                .accessibilityIdentifier("transcript")
                #if os(iOS)
                // Dragging the conversation puts the keyboard away (there is no other way to on an iPhone).
                .scrollDismissesKeyboard(.interactively)
                #endif
                .refreshable { await model.reload() }
                .onChange(of: model.timeline) { if follow.following { proxy.scrollTo("bottom", anchor: .bottom) } }
                // Your own message is always brought into view.
                .onChange(of: model.pendingText) { old, new in
                    guard old == nil, new != nil else { return }
                    follow.resume()
                    proxy.scrollTo("bottom", anchor: .bottom)
                }
                // The keyboard came up, or the message box grew: the room for the conversation
                // shrank, and its end must not slide under the box.
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { old, new in
                    if new < old, follow.following { proxy.scrollTo("bottom", anchor: .bottom) }
                }
                .overlay(alignment: .bottom) {
                    ScrollToLatestButton(shown: !follow.following) {
                        follow.resume()
                        withAnimation(reduceMotion ? nil : .easeOut(duration: 0.25)) { proxy.scrollTo("bottom", anchor: .bottom) }
                    }
                }
            }
        }
    }

    /// A turn is running and nothing on screen already says so: not a tool with its own spinner, not
    /// an approval that is waiting for the person instead of for Omni.
    private var showsWorking: Bool {
        guard model.isRunning else { return false }
        if case .tool(_, _, _, _, let running) = model.timeline.last, running { return false }
        return !session.approvals.pending.contains { $0.approval.threadId == model.threadID }
    }

    /// The finished answer the conversation ends with, for Copy.
    private var copyableAnswer: String? {
        // Only right under it: below a draft or a card, a Copy would seem to mean that instead.
        guard !model.isRunning, case .message(_, let role, let text, _) = model.timeline.last, role != .user, role != .notice, !text.isEmpty else { return nil }
        return text
    }

    @ViewBuilder private var banners: some View {
        if let problem = model.modelProblem {
            Banner(symbol: "cpu", text: problem)
        }
        if model.connection == .reconnecting {
            Banner(symbol: "arrow.triangle.2.circlepath", text: "Reconnecting… Omni keeps working on the server.")
        }
        if let problem = model.streamProblem {
            Banner(symbol: "exclamationmark.triangle", text: problem) {
                Button("Reload") { Task { await model.reload() } }
            }
        }
        if case .failed(let message) = model.sendState {
            Banner(symbol: "exclamationmark.bubble", text: message) {
                Button("Try Again") { Task { await model.retrySend() } }
                    .accessibilityHint("Sends the same message again; it cannot be delivered twice")
                Button("Edit") { model.discardPending() }
                    .accessibilityHint("Puts the message back in the box without sending it")
            }
        }
    }
}

/// Which model THIS conversation uses, as a chip under the message box: the server's allowlist,
/// models the agent cannot reach greyed out with the reason, and "Default" to go back to the
/// agent's own default. Never changes that default.
struct ThreadModelPicker: View {
    let model: ThreadModel

    var body: some View {
        Menu {
            Section("Model for this conversation") {
                entry("Default", detail: model.modelMenu?.hermesDefault?.model, choice: nil)
                ForEach(model.modelMenu?.models ?? []) { item in
                    entry(item.model, detail: item.menuDetail, choice: item.choice)
                        .disabled(!item.available)
                }
            }
        } label: {
            HStack(spacing: 4) {
                Text(model.modelChipName).lineLimit(1).truncationMode(.middle)
                Image(systemName: "chevron.down").imageScale(.small).accessibilityHidden(true)
            }
            .font(.subheadline)
            .foregroundStyle(Color.quietText)
            .padding(.horizontal, 6)
            .frame(minHeight: Composer<EmptyView>.actionSize)
            .contentShape(Rectangle())
        }
        .menuStyle(.button)
        .buttonStyle(.pressable)
        .menuIndicator(.hidden)
        .disabled(model.isUnavailable)
        .help("Model: \(model.modelLabel)")
        .accessibilityLabel("Model: \(model.modelLabel)")
        .accessibilityHint("Changes the model for this conversation only")
        .accessibilityIdentifier("thread.model")
    }

    /// One menu line: the model's name, who provides it (and why it cannot be chosen) under it,
    /// and a checkmark on the one in use.
    private func entry(_ name: String, detail: String?, choice: ModelChoice?) -> some View {
        Button {
            Task { await model.chooseModel(choice) }
        } label: {
            Text(name)
            if let detail { Text(detail) }
            if model.thread?.modelChoice == choice { Image(systemName: "checkmark") }
        }
    }
}

struct Banner<Actions: View>: View {
    let symbol: String
    let text: String
    @ViewBuilder var actions: Actions

    init(symbol: String, text: String, @ViewBuilder actions: () -> Actions = { EmptyView() }) {
        self.symbol = symbol
        self.text = text
        self.actions = actions()
    }

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: symbol).foregroundStyle(Color.quietText).accessibilityHidden(true)
            Text(text).font(.callout).fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 8)
            actions.controlSize(.small)
        }
        .padding(.horizontal)
        .padding(.vertical, 8)
        .background(.bar)
        .accessibilityElement(children: .contain)
    }
}

/// The message box. Mac: Return sends, Shift-Return (or Option-Return) starts a new line.
/// iPhone: Return sends; Shift-Return adds a line, and the visible Send button remains available.
///
/// One rounded box holds the text and, under it, a row of controls: `controls` (a thread's
/// model chip) and then Hide Keyboard and Send or Stop, at the trailing end.
struct Composer<Controls: View>: View {
    @Binding var text: String
    let placeholder: String
    let canSend: Bool
    var isRunning = false
    var isStopping = false
    let onSend: () -> Void
    var onStop: () -> Void = {}
    /// Put the cursor in the box when it appears. Always on the Mac (a thread opens ready to
    /// type in). On iPhone and iPad only where typing is the whole point — a new thread —
    /// because there the cursor brings the keyboard up over half the conversation.
    var focusOnAppear = Composer.focusesByDefault
    /// The pictures waiting to be sent, and the "+" that adds one. Nil: this box takes text only.
    var tray: AttachmentTray?
    /// Why a PICTURE cannot be attached here right now (the model reads text only). Files still can.
    var attachBlock: String?
    @ViewBuilder var controls: Controls
    @State private var focused = false
    @State private var dropTargeted = false
    /// Counted for the touch that answers a press (iPhone).
    @State private var sends = 0
    @State private var stops = 0
    @Environment(\.dynamicTypeSize) private var typeSize

    init(
        text: Binding<String>,
        placeholder: String,
        canSend: Bool,
        isRunning: Bool = false,
        isStopping: Bool = false,
        onSend: @escaping () -> Void,
        onStop: @escaping () -> Void = {},
        focusOnAppear: Bool = Composer.focusesByDefault,
        tray: AttachmentTray? = nil,
        attachBlock: String? = nil,
        @ViewBuilder controls: () -> Controls = { EmptyView() }
    ) {
        self.focusOnAppear = focusOnAppear
        self.tray = tray
        self.attachBlock = attachBlock
        _text = text
        self.placeholder = placeholder
        self.canSend = canSend
        self.isRunning = isRunning
        self.isStopping = isStopping
        self.onSend = onSend
        self.onStop = onStop
        self.controls = controls()
    }

    var body: some View {
        VStack(spacing: 0) {
            if let tray { AttachmentChips(tray: tray, blocked: attachBlock) }
            // An invisible copy of the text sets the height; the editor fills it.
            Text(text.isEmpty ? placeholder : text + (text.hasSuffix("\n") ? " " : ""))
                .font(.body)
                // Up to eight lines, then the box scrolls. Four at the accessibility text
                // sizes, where eight would fill the screen and push Send under the keyboard.
                .lineLimit(1...(typeSize.isAccessibilitySize ? 4 : 8))
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 5)
                .padding(.vertical, Self.verticalInset)
                .foregroundStyle(text.isEmpty ? AnyShapeStyle(Color.quietText) : AnyShapeStyle(.clear))
                .accessibilityHidden(true)
                .overlay {
                    ReturnSendingTextView(text: $text, focused: $focused, label: placeholder, canSend: canSend, onSend: send, onPasteImage: pasteHandler, onPasteFiles: pasteFilesHandler)
                }
                .padding(.horizontal, 4)
                .padding(.top, 6)
            HStack(spacing: 4) {
                if let tray { AttachButton(tray: tray, blocked: attachBlock) }
                Spacer(minLength: 0)
                controls
                #if os(iOS)
                if focused {
                    Button { focused = false } label: {
                        Image(systemName: "keyboard.chevron.compact.down")
                            .frame(width: 44, height: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.pressable)
                    .foregroundStyle(Color.quietText)
                    .accessibilityLabel("Hide keyboard")
                    .accessibilityIdentifier("composer.hideKeyboard")
                }
                #endif
                if isRunning {
                    Button { stops += 1; onStop() } label: {
                        Image(systemName: "stop.circle.fill").font(Self.actionFont)
                            .frame(width: Self.actionSize, height: Self.actionSize).contentShape(Circle())
                    }
                    .buttonStyle(.pressable)
                    .opacity(isStopping ? 0.4 : 1)
                    .disabled(isStopping)
                    .help("Stop (⌘.)")
                    .accessibilityLabel("Stop")
                    .accessibilityIdentifier("composer.stop")
                    .accessibilityHint("Stops what Omni is doing in this thread")
                } else {
                    Button(action: send) {
                        Image(systemName: "arrow.up.circle.fill").font(Self.actionFont)
                            .frame(width: Self.actionSize, height: Self.actionSize).contentShape(Circle())
                    }
                    .buttonStyle(.pressable)
                    .foregroundStyle(canSend ? AnyShapeStyle(.tint) : AnyShapeStyle(Color.quietText))
                    .opacity(canSend ? 1 : 0.6)
                    .disabled(!canSend)
                    .help("Send (Return)")
                    .accessibilityLabel("Send message")
                    .accessibilityIdentifier("composer.send")
                }
            }
        }
        .padding(.horizontal, 8)
        .padding(.bottom, 4)
        .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: Metrics.cornerBubble))
        .overlay {
            if dropTargeted { RoundedRectangle(cornerRadius: Metrics.cornerBubble).strokeBorder(.tint, lineWidth: 2) }
        }
        .onDrop(of: tray == nil ? [] : [UTType.image, UTType.fileURL], isTargeted: $dropTargeted) { providers in
            guard let tray else { return false }
            return AttachmentIntake.addDropped(providers, to: tray)
        }
        // The tray itself refuses a picture while the model cannot read one (and says why).
        .task(id: attachBlock) { tray?.imageBlock = attachBlock }
        .padding(.horizontal)
        .padding(.vertical, 10)
        .background(Color.composerSurface)
        .onAppear { if focusOnAppear { focused = true } }
        .sensoryFeedback(.impact(weight: .light), trigger: sends)
        .sensoryFeedback(.impact(weight: .medium), trigger: stops)
    }

    private func send() {
        sends += 1
        onSend()
    }

    /// A picture pasted into the box joins the attachments (text is pasted as text, as before).
    private var pasteHandler: ((Data) -> Void)? {
        guard let tray else { return nil }
        return { data in Task { await tray.add(data, name: "Pasted picture") } }
    }

    /// Files copied in Finder and pasted into the box join the attachments.
    private var pasteFilesHandler: (([URL]) -> Void)? {
        guard let tray else { return nil }
        return { urls in Task { await AttachmentIntake.addFiles(urls, to: tray) } }
    }

    static var focusesByDefault: Bool {
        #if os(macOS)
        true
        #else
        false
        #endif
    }

    /// Send and Stop: the one filled control of the box, a step larger than the quiet ones beside it.
    private static var actionFont: Font {
        #if os(macOS)
        .title2
        #else
        .title
        #endif
    }

    static var actionSize: CGFloat {
        #if os(macOS)
        32
        #else
        44
        #endif
    }

    private static var verticalInset: CGFloat {
        #if os(macOS)
        0
        #else
        8
        #endif
    }
}

/// ⌘N, or New Chat in any bar: an empty composer. Sending creates the thread and opens it.
struct NewThreadView: View {
    let session: SessionModel
    @State private var text = ""
    /// Pictures for the first message (uploaded as they are added, sent with the prompt).
    @State private var tray: AttachmentTray?
    /// The model this chat will start on (the chip under the box). Default for every new chat.
    @State private var picker: NewChatModel?
    /// The conversation screen fills this view while a new voice conversation is in conversation view.
    @State private var conversationShown: Bool
    @State private var focusComposer = false

    init(session: SessionModel) {
        self.session = session
        _conversationShown = State(initialValue: Self.showsConversationForNewVoice(
            conversationView: ConversationDevice.sharedTurnPreferences.conversationView, usesVoice: session.newThreadUsesVoice))
    }

    /// Every way of starting voice that is not a thread's own Voice button lands here (the Voice button on a list
    /// or toolbar, Talk to Omni from Shortcuts, the Action button, the Mac hotkey and menu bar, Hey Omni). With
    /// "Conversation view" on, the new conversation opens on the full-screen view, as a thread's does.
    static func showsConversationForNewVoice(conversationView: Bool, usesVoice: Bool) -> Bool { conversationView && usesVoice }
    /// The placeholder, error banner and message box give the screen the whole area.
    static func hidesComposerForScreen(conversationShown: Bool, usesVoice: Bool) -> Bool { conversationShown && usesVoice }
    private var screenShown: Bool { Self.hidesComposerForScreen(conversationShown: conversationShown, usesVoice: session.newThreadUsesVoice) }

    var body: some View {
        GeometryReader { whole in
            content(screenHeight: whole.size.height)
        }
        .onChange(of: session.newThreadUsesVoice) { _, voice in
            // Voice asked for while this view is already up (New Chat was open, or a repeated shortcut press).
            conversationShown = Self.showsConversationForNewVoice(
                conversationView: ConversationDevice.sharedTurnPreferences.conversationView, usesVoice: voice)
        }
    }

    @ViewBuilder private func content(screenHeight: CGFloat) -> some View {
        VStack(spacing: 0) {
            // Centred when there is room; scrolls under the keyboard at the largest text sizes.
            if !screenShown {
            GeometryReader { area in
                ScrollView {
                    ContentUnavailableView {
                        Label(session.newThreadUsesVoice ? "New voice conversation" : "New chat", systemImage: session.newThreadUsesVoice ? "waveform" : "square.and.pencil")
                    } description: {
                        Text("Say what you want done. Omni works on it in its own thread and asks before anything goes out.")
                    }
                    .frame(maxWidth: .infinity, minHeight: area.size.height)
                }
                .scrollBounceBehavior(.basedOnSize)
            }
            }
            if let error = session.threads.createError {
                Banner(symbol: "exclamationmark.triangle", text: error) {
                    Button("Dismiss") { session.threads.clearCreateError() }
                }
            }
            if !screenShown, !session.newThreadUsesVoice {
                // Gone once there are words, but not its room: nothing moves while typing.
                PromptSuggestions { text = $0 }
                    .frame(maxWidth: Metrics.column)
                    .opacity(text.isEmpty ? 1 : 0)
                    .disabled(!text.isEmpty || session.threads.isCreating)
                    .accessibilityHidden(!text.isEmpty)
            }
            if !screenShown { Divider() }
            if session.newThreadUsesVoice {
                ConversationVoiceControl(session: session, draft: $text, expanded: Binding(get: { session.newThreadUsesVoice }, set: { if !$0 { session.closeNewVoice() } }),
                                         conversationShown: $conversationShown, screenHeight: screenHeight,
                                         title: "New conversation", offersConversationScreen: true,
                                         onType: { focusComposer = true })
            }
            if !screenShown {
            Composer(
                text: $text,
                placeholder: "What should Omni do?",
                canSend: canSend,
                onSend: {
                    let prompt = text
                    let pictures = tray?.takeReady() ?? []
                    let model = session.newThreadUsesVoice ? nil : picker?.choice
                    Task {
                        if await session.startThread(prompt: prompt, attachments: pictures, model: model) {
                            text = ""
                            session.newChatDraft = ""
                            picker?.reset()
                        } else {
                            tray?.restore(pictures)
                        }
                    }
                },
                focusOnAppear: !session.newThreadUsesVoice || focusComposer,
                tray: tray,
                attachBlock: imageBlock
            ) {
                // A voice conversation starts on the default: no chip while the voice control is up.
                if let picker, picker.offersModelChoice, !session.newThreadUsesVoice { NewChatModelPicker(model: picker) }
            }
            .onChange(of: session.newThreadUsesVoice) { _, voice in
                if voice { picker?.reset() } else if text.isEmpty { text = session.newChatDraft } else { session.newChatDraft = text }
            }
            // Typed words are there again when New Chat is opened again. A voice conversation starts
            // on an empty box: it never begins over words that were typed for something else.
            .onChange(of: text) { if !session.newThreadUsesVoice { session.newChatDraft = text } }
            .onAppear {
                if text.isEmpty, !session.newThreadUsesVoice { text = session.newChatDraft }
                if tray == nil { tray = session.makeAttachmentTray() }
                if picker == nil { picker = session.makeNewChatModel() }
            }
            // The list is read when the box comes into view (as in a conversation).
            .task { await picker?.load() }
            .disabled(session.threads.isCreating)
            // The box keeps the height its text needs; the words above give way.
            .fixedSize(horizontal: false, vertical: true)
            .layoutPriority(1)
            }
        }
        .navigationTitle("New Chat")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
    }

    /// Why a picture cannot go with this chat: the model it would start on reads text only. Follows the chip.
    private var imageBlock: String? { picker?.imageBlock }

    private var canSend: Bool {
        guard !session.threads.isCreating, tray?.isUploading != true else { return false }
        if tray?.ready.isEmpty ?? true { return !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        return imageBlock == nil || tray?.hasReadyImage != true
    }
}

/// Under the last message: Omni at work, or Copy for the finished answer. Always the same height, so
/// a turn that starts or ends moves nothing.
struct TranscriptFooter: View {
    let isWorking: Bool
    let answer: String?

    var body: some View {
        HStack(spacing: 0) {
            if isWorking {
                Image(systemName: "ellipsis")
                    .font(.title2.weight(.semibold))
                    .foregroundStyle(Color.quietText)
                    // A change of brightness, not a movement: it stays with Reduce Motion.
                    .symbolEffect(.variableColor.iterative.dimInactiveLayers, options: .repeating)
                    .accessibilityLabel("Omni is working")
                    .accessibilityIdentifier("transcript.working")
            } else if let answer {
                CopyButton(label: "Copy answer") { answer }
                    // The symbol, not its hit area, lines up with the text above.
                    .padding(.leading, -(Metrics.control - 16) / 2)
                    .accessibilityIdentifier("transcript.copy")
            }
            Spacer(minLength: 0)
        }
        .frame(height: Metrics.control)
    }
}

/// Back to the end of the conversation, while the reader is somewhere above it.
struct ScrollToLatestButton: View {
    let shown: Bool
    let action: () -> Void

    var body: some View {
        ZStack {
            if shown {
                Button(action: action) {
                    Image(systemName: "arrow.down")
                        .font(.body.weight(.semibold))
                        .frame(width: Metrics.control, height: Metrics.control)
                        .contentShape(Circle())
                }
                .buttonStyle(.pressable)
                .glassEffect(.regular.interactive(), in: Circle())
                .help("Scroll to the latest message")
                .accessibilityLabel("Scroll to the latest message")
                .accessibilityIdentifier("transcript.latest")
                .transition(.opacity)
            }
        }
        .padding(.bottom, 12)
        .animation(.easeOut(duration: 0.18), value: shown)
    }
}

/// A few ways to begin, for an empty New Chat. A tap puts the words in the box to finish; nothing is
/// sent by it.
struct PromptSuggestions: View {
    let choose: (String) -> Void
    static let prompts: [(title: String, symbol: String, text: String)] = [
        ("Plan my day", "sun.max", "Look at my calendar and tasks and plan my day."),
        ("Draft a reply", "arrowshape.turn.up.left", "Draft a reply to "),
        ("Look something up", "magnifyingglass", "Find out "),
    ]

    var body: some View {
        // One line, right above the box: the keyboard is up on an iPhone, and there is no room elsewhere.
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) { buttons }.padding(.horizontal)
        }
        .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
        .buttonStyle(.bordered)
        .buttonBorderShape(.capsule)
        .font(.callout)
        .padding(.vertical, 8)
    }

    @ViewBuilder private var buttons: some View {
        ForEach(Self.prompts, id: \.title) { prompt in
            Button { choose(prompt.text) } label: {
                Label(prompt.title, systemImage: prompt.symbol).frame(minHeight: Metrics.buttonLabel).fixedSize()
            }
            .accessibilityHint("Puts this in the message box. Nothing is sent.")
        }
    }
}

private extension Color {
    static var composerSurface: Color {
        #if os(iOS)
        Color(uiColor: .systemBackground)
        #else
        Color(nsColor: .windowBackgroundColor)
        #endif
    }
}
