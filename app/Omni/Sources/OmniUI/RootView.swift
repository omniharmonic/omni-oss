import OmniCore
import SwiftUI

/// The whole app: which of first-run, can't-reach, sign-in or the main window to show.
public struct RootView: View {
    @Bindable private var app: AppModel
    private let connectsNativeNotifications: Bool
    @Environment(\.scenePhase) private var scenePhase

    public init(app: AppModel) {
        self.init(app: app, connectsNativeNotifications: true)
    }

    /// Sample hosts have no application bundle for UserNotifications.
    init(app: AppModel, connectsNativeNotifications: Bool) {
        self.app = app
        self.connectsNativeNotifications = connectsNativeNotifications
    }

    public var body: some View {
        Group {
            switch app.phase {
            case .needsServer:
                ServerSetupView(app: app)
            case .connecting:
                ConnectingView(app: app)
            case .unreachable(let message):
                StatusScreen(symbol: "wifi.exclamationmark", title: "Can't connect", message: message) {
                    Button("Try Again") { Task { await app.connect() } }
                        .keyboardShortcut(.defaultAction)
                        .prominentButton()
                        .accessibilityHint("Looks for the server again")
                    Button("Change Server…") { Task { await app.changeServer() } }
                        .buttonStyle(.borderless)
                    if let origin = app.origin {
                        Text(origin.value).font(.footnote).foregroundStyle(Color.quietText).textSelection(.enabled)
                            .accessibilityLabel("Server address: \(origin.value)")
                    }
                }
            case .serverProblem(let problem):
                ServerProblemView(app: app, problem: problem)
            case .signedOut(let notice):
                SignInView(app: app, notice: notice)
            case .signingIn:
                StatusScreen(symbol: "safari", title: "Finish signing in in your browser", message: "Approve this device there, then come back. Nothing else is needed here.") {
                    ProgressView().controlSize(.small).accessibilityLabel("Waiting for the browser")
                    Button("Cancel") { app.cancelSignIn() }
                        .keyboardShortcut(.cancelAction)
                        .accessibilityHint("Stops waiting for the browser")
                }
            case .signedIn:
                if let session = app.session {
                    MainView(app: app, session: session)
                }
            }
        }
        .modifier(PrivacyLockCover())
        .modifier(VoiceActivationScene(app: app))
        .tint(Color.omniAccent)
        #if DEBUG
        .modifier(UITestCompactWidth())
        #endif
        .task {
            if connectsNativeNotifications { NativeNotifications.shared.attach(app) }
            await app.start()
            guard connectsNativeNotifications else { return }
            await NativeNotifications.shared.reconnect()
            NativeNotifications.shared.deliverPending()
        }
        // What was typed a moment ago is written before the app can be suspended or quit.
        .onChange(of: scenePhase) { _, phase in if phase != .active { app.saveDrafts() } }
        #if os(macOS)
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification)) { _ in app.saveDrafts() }
        #endif
        .onOpenURL { if connectsNativeNotifications { NativeNotifications.shared.open($0) } }
        .onChange(of: app.phase) { _, phase in
            if connectsNativeNotifications, phase == .signedIn {
                Task { await NativeNotifications.shared.reconnect() }
                NativeNotifications.shared.deliverPending()
            }
        }
        #if os(macOS)
        // Sign-in ends in the browser: bring Omni back to the front when it has worked, so
        // the last thing on screen is the app, signed in — not a browser tab.
        .onChange(of: app.phase) { old, new in
            if new == .signedIn, old == .signingIn || old == .signedOut(notice: nil) { NSApplication.shared.activate() }
        }
        #endif
    }
}

/// Between launch and the first screen, while the server answers. Usually a fraction of a second, so
/// it starts as the launch screen looks — empty — and only says what it is doing when that takes
/// long enough to wonder. A server that does not answer can be changed without waiting for it.
struct ConnectingView: View {
    let app: AppModel
    @State private var explains = false
    @State private var offersChange = false

    var body: some View {
        VStack(spacing: 12) {
            ProgressView()
                #if os(macOS)
                .controlSize(.small)
                #endif
            Text("Connecting to \(app.origin?.host ?? "your server")").foregroundStyle(Color.quietText).multilineTextAlignment(.center)
            Button("Change Server…") { Task { await app.changeServer() } }
                .buttonStyle(.borderless)
                .frame(minHeight: Metrics.control)
                .opacity(offersChange ? 1 : 0)
                .disabled(!offersChange)
                .accessibilityHidden(!offersChange)
        }
        .padding(32)
        .opacity(explains ? 1 : 0)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityElement(children: .contain)
        .task {
            try? await Task.sleep(for: .milliseconds(600))
            guard !Task.isCancelled else { return }
            withAnimation(.easeOut(duration: 0.25)) { explains = true }
            try? await Task.sleep(for: .seconds(3))
            guard !Task.isCancelled else { return }
            withAnimation(.easeOut(duration: 0.25)) { offersChange = true }
        }
    }
}

/// A centred icon, title, message and a few controls: every not-in-the-app-yet screen.
struct StatusScreen<Actions: View>: View {
    let symbol: String
    let title: String
    let message: String?
    @ViewBuilder var actions: Actions
    @ScaledMetric(relativeTo: .title2) private var symbolSize: CGFloat = 40

    var body: some View {
        // Centred when it fits; scrolls when it cannot (the largest text sizes on a phone).
        GeometryReader { area in
            ScrollView {
                content
                    .frame(maxWidth: .infinity, minHeight: area.size.height)
            }
            .scrollBounceBehavior(.basedOnSize)
        }
    }

    private var content: some View {
        VStack(spacing: 14) {
            Image(systemName: symbol)
                .font(.system(size: min(symbolSize, 72), weight: .regular))
                .foregroundStyle(Color.quietText)
                .accessibilityHidden(true)
            Text(title).font(.title2.weight(.semibold)).multilineTextAlignment(.center)
            if let message {
                Text(message).foregroundStyle(Color.quietText).multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
            }
            actions
        }
        #if os(iOS)
        .controlSize(.large)
        #endif
        .frame(maxWidth: 420)
        .padding(32)
    }
}

/// First run: which server?
struct ServerSetupView: View {
    @Bindable var app: AppModel
    @FocusState private var focused: Bool
    @State private var showingHelp = false

    var body: some View {
        StatusScreen(symbol: "leaf", title: "Welcome to Omni", message: "Enter the address of your Prism Server. Omni talks only to that server.") {
            TextField("https://prism.example.com", text: $app.serverText)
                .textFieldStyle(.roundedBorder)
                .focused($focused)
                .autocorrectionDisabled()
                #if os(iOS)
                .textInputAutocapitalization(.never)
                .keyboardType(.URL)
                .textContentType(.URL)
                #endif
                .onSubmit { Task { await app.submitServer() } }
                .accessibilityLabel("Server address")
            if let error = app.serverError {
                Label(error, systemImage: "exclamationmark.triangle")
                    .font(.callout)
                    .foregroundStyle(Color.failureText)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("server.error")
            }
            Button("Continue") { Task { await app.submitServer() } }
                .keyboardShortcut(.defaultAction)
                .prominentButton()
                .accessibilityHint("Checks the server and goes to sign-in")
            Button("I don't have a Prism server yet") {
                focused = false
                showingHelp = true
            }
            .buttonStyle(.borderless)
            .frame(minHeight: Metrics.control)
            .accessibilityHint("Shows what Omni needs and how to get it")
        }
        .sheet(isPresented: $showingHelp) { GetServerSheet() }
        .onAppear { focused = true }
    }
}

struct SignInView: View {
    let app: AppModel
    let notice: String?

    var body: some View {
        StatusScreen(symbol: "person.badge.key", title: "Sign in to Omni", message: "Your browser opens so you can approve this device with your Prism account. Omni is for the server's owner.") {
            if let notice {
                Text(notice).font(.callout).foregroundStyle(Color.quietText).multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
            }
            Button("Sign In") { app.signIn() }
                .keyboardShortcut(.defaultAction)
                .prominentButton()
                .accessibilityHint("Opens your browser to approve this device")
            if let origin = app.origin {
                Text(origin.value).font(.footnote).foregroundStyle(Color.quietText).textSelection(.enabled)
                    .accessibilityLabel("Server address: \(origin.value)")
            }
            Button("Change Server…") { Task { await app.changeServer() } }
                .buttonStyle(.borderless)
        }
    }
}
