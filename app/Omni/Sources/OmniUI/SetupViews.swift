import OmniCore
import SwiftUI

/// "I don't have a Prism server yet": what Omni needs, in order, and where to get it.
struct GetServerSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 24) {
                    Text("Omni is the app for an agent that runs on your own Mac. Set these up there first.")
                        .foregroundStyle(Color.quietText)
                        .fixedSize(horizontal: false, vertical: true)
                    step(1, "Prism Server", "On a Mac with Apple silicon and macOS 14 or later. Download it on that Mac and follow the steps.")
                    step(2, "Your agent", "Omni talks to a Hermes agent on the same Mac. Ask Claude Code there to “\(SetupGuide.setUpOmni)”.")
                    step(3, "Back here", "Enter your server's address and sign in as its owner.")
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(24)
            }
            .scrollBounceBehavior(.basedOnSize)
            .safeAreaInset(edge: .bottom) {
                VStack(spacing: 8) {
                    Button { openURL(SetupGuide.downloadURL) } label: {
                        Text("Get Prism Server").frame(maxWidth: .infinity)
                    }
                    .prominentButton()
                    .accessibilityHint("Opens the download page in your browser")
                    ShareLink(item: SetupGuide.downloadURL) {
                        Label("Send Link to My Mac", systemImage: "square.and.arrow.up").frame(maxWidth: .infinity, minHeight: Metrics.control)
                    }
                    .buttonStyle(.borderless)
                    .accessibilityHint("Shares the download page, for example with AirDrop")
                }
                #if os(iOS)
                .controlSize(.large)
                #endif
                .padding(.horizontal, 24)
                .padding(.vertical, 12)
                .background(.bar)
            }
            .navigationTitle("What You Need")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
        }
        #if os(macOS)
        .frame(width: 440, height: 460)
        #endif
        .tint(Color.omniAccent)
    }

    private func step(_ number: Int, _ title: String, _ text: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 14) {
            Image(systemName: "\(number).circle.fill").font(.title2).foregroundStyle(Color.omniAccent).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                Text(title).font(.headline)
                Text(text).foregroundStyle(Color.quietText)
            }
            .fixedSize(horizontal: false, vertical: true)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Step \(number). \(title). \(text)")
    }
}

/// Words to use on the Mac, set apart so they can be read across the room, selected or copied.
struct MacPhrase: View {
    let text: String

    var body: some View {
        HStack(spacing: 4) {
            Text(text).font(.body.monospaced()).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            CopyButton(label: "Copy “\(text)”") { text }
        }
        .padding(.leading, 14)
        .padding(.trailing, 2)
        .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: Metrics.cornerSmall))
    }
}

/// The address answered, but Omni can't be used with it yet: what is wrong and what to do.
struct ServerProblemView: View {
    let app: AppModel
    let problem: ServerProblem

    var body: some View {
        let guide = SetupGuide(problem)
        StatusScreen(symbol: guide.symbol, title: guide.title, message: guide.message) {
            if let phrase = guide.phrase { MacPhrase(text: phrase) }
            if problem == .notPrism {
                Button("Change Server…") { Task { await app.changeServer() } }
                    .keyboardShortcut(.defaultAction)
                    .prominentButton()
                Button("Try Again") { Task { await app.connect() } }
                    .buttonStyle(.borderless)
            } else {
                Button("Try Again") { Task { await app.connect() } }
                    .keyboardShortcut(.defaultAction)
                    .prominentButton()
                    .accessibilityHint("Checks the server again")
                if guide.offersDownload {
                    Link("Open Download Page", destination: SetupGuide.downloadURL)
                        .frame(minHeight: Metrics.control)
                }
                Button("Change Server…") { Task { await app.changeServer() } }
                    .buttonStyle(.borderless)
            }
            if let origin = app.origin {
                Text(origin.value).font(.footnote).foregroundStyle(Color.quietText).textSelection(.enabled)
                    .accessibilityLabel("Server address: \(origin.value)")
            }
        }
    }
}

/// Signed in, but the agent is not there: a whole screen when nothing could work, a banner over
/// the app when it may come back by itself. Nothing at all on a healthy server.
struct AgentNotice: ViewModifier {
    let app: AppModel
    let session: SessionModel
    @Environment(\.scenePhase) private var scenePhase

    func body(content: Content) -> some View {
        Group {
            if let agent = session.agent, agent.state.stopsEverything, let guide = agent.guide {
                StatusScreen(symbol: guide.symbol, title: guide.title, message: guide.message) {
                    if let phrase = guide.phrase { MacPhrase(text: phrase) }
                    if agent.state == .notOwner {
                        signOut.prominentButton()
                        tryAgain(agent).buttonStyle(.borderless)
                    } else {
                        tryAgain(agent).keyboardShortcut(.defaultAction).prominentButton()
                        signOut.buttonStyle(.borderless)
                    }
                }
            } else {
                #if os(macOS)
                content.safeAreaInset(edge: .top, spacing: 0) { bannerIfNeeded }
                #else
                // Above the navigation bar, not over it: Settings and the title stay reachable.
                VStack(spacing: 0) {
                    bannerIfNeeded
                    content
                }
                #endif
            }
        }
        .onChange(of: scenePhase) { old, phase in
            if phase == .active, old != .active { Task { await session.checkAgent() } }
        }
        // While something is wrong, look again now and then, so the notice leaves by itself.
        .task(id: session.agent?.state) {
            guard let agent = session.agent, agent.state != .ready, agent.state != .notOwner else { return }
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(30))
                guard !Task.isCancelled else { return }
                await session.checkAgent()
            }
        }
    }

    @ViewBuilder private var bannerIfNeeded: some View {
        if let agent = session.agent, let guide = agent.guide { banner(agent, guide) }
    }

    private var signOut: some View {
        Button("Sign Out") { Task { await app.signOut() } }
            .accessibilityHint("Goes back to sign-in on the same server")
    }

    private func tryAgain(_ agent: AgentCheck) -> some View {
        Button("Try Again") { Task { await session.checkAgent() } }
            .disabled(agent.isChecking)
            .accessibilityHint("Checks the agent again")
            .accessibilityIdentifier("agent.retry")
    }

    private func banner(_ agent: AgentCheck, _ guide: SetupGuide) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Image(systemName: guide.symbol).foregroundStyle(Color.warningText).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(guide.title).font(.subheadline.weight(.semibold))
                Text("\(guide.message) \(guide.phrase ?? "")").font(.footnote).foregroundStyle(Color.quietText)
                tryAgain(agent).buttonStyle(.borderless).font(.subheadline).frame(minHeight: Metrics.control)
            }
            .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 16)
        .padding(.top, 10)
        .background(.bar)
        .overlay(alignment: .bottom) { Divider() }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("agent.banner")
    }
}
