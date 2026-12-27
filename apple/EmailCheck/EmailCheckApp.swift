import SwiftUI
import CoreSpotlight

@main
struct EmailCheckApp: App {
    #if os(macOS)
        @NSApplicationDelegateAdaptor(ApplePushDelegate.self) private var pushDelegate
    #else
        @UIApplicationDelegateAdaptor(ApplePushDelegate.self) private var pushDelegate
    #endif
    @State private var session = AppSession.shared

    var body: some Scene {
        #if os(macOS)
            Window("Email Check", id: "mail") {
                RootView()
                    .environment(session)
                    .frame(minWidth: session.mailbox == nil ? MailWindow.minimumWidth : nil, minHeight: 540)
            }
            .defaultSize(width: 1240, height: 810)
            .commands {
                SidebarCommands()
                MailCommands()
            }
        #else
            WindowGroup {
                RootView().environment(session)
            }
            .backgroundTask(.appRefresh(BackgroundMailRefresh.identifier)) {
                await BackgroundMailRefresh.run()
            }
        #endif
    }
}

#if os(macOS)
    struct NewOrganizerItem {
        let title: String
        let action: (@MainActor () -> Void)?
    }

    extension FocusedValues {
        @Entry var newOrganizerItem: NewOrganizerItem?
    }

    private struct MailCommands: Commands {
        @FocusedValue(MailNavigation.self) private var nav
        @FocusedValue(Mailbox.self) private var box
        @FocusedValue(\.newOrganizerItem) private var newOrganizerItem

        private var unavailable: Bool {
            guard let nav, let box else { return true }
            return nav.panel != nil || nav.schedulePresentation.sheet || box.alert != nil
        }

        var body: some Commands {
            let blocked = unavailable
            let inMail = nav?.folder != nil
            let showSchedule = inMail && nav?.schedulePresentation.sidebar == true
            CommandGroup(replacing: .appSettings) {
                Button("Settings…") { nav?.panel = .settings }
                    .keyboardShortcut(",", modifiers: .command)
                    .disabled(blocked)
            }
            CommandGroup(replacing: .newItem) {
                if let newOrganizerItem {
                    Button(newOrganizerItem.title) { newOrganizerItem.action?() }
                        .keyboardShortcut("n", modifiers: .command)
                        .disabled(blocked || newOrganizerItem.action == nil)
                }
                Button("New Message") {
                    if let box { nav?.compose(in: box) }
                }
                .keyboardShortcut(newOrganizerItem == nil ? KeyboardShortcut("n", modifiers: .command) : nil)
                .disabled(blocked || (box?.state.info.accounts.isEmpty ?? true))
                Button("Drafts & Outbox…") { nav?.panel = .drafts }
                    .disabled(blocked)
            }
            CommandGroup(after: .sidebar) {
                Button(nav?.showChatSidebar == true ? "Hide Chat" : "Show Chat") {
                    if let box { nav?.activateChat(in: box) }
                }
                .keyboardShortcut("\\", modifiers: .control)
                .disabled(blocked)
                Button(showSchedule ? "Hide Schedule" : "Show Schedule") {
                    nav?.schedulePresentation.toggle()
                }
                .disabled(blocked || !inMail)
            }
        }
    }
#endif

struct RootView: View {
    @Environment(AppSession.self) private var session
    @Environment(\.scenePhase) private var scenePhase
    @State private var confirmReset = false
    @State private var sceneID = UUID()
    @State private var networkAvailable = false
    @AppStorage(SavedMailSpotlight.preference) private var indexSavedItems = true

    #if os(iOS)
        private var badgeCount: Int? {
            guard !session.restoring else { return nil }
            guard ApplePush.shared.enabled, let box = session.mailbox else { return 0 }
            return box.unreadUsefulCount
        }
    #endif

    var body: some View {
        Group {
            if let box = session.mailbox {
                MailWindow()
                    .id(ObjectIdentifier(box))
                    .environment(box)
                    .privacySensitive()
                    .task(id: scenePhase) {
                        guard scenePhase == .active else { return }
                        await box.refresh()
                        while !Task.isCancelled {
                            let delay = box.offline || box.pendingCount > 0 ? 15 : 60
                            do { try await Task.sleep(for: .seconds(delay)) } catch { return }
                            await box.refresh()
                        }
                    }
                    .task(id: scenePhase) {
                        guard scenePhase == .active else { return }
                        var last: Bool?
                        for await online in Connectivity.changes() {
                            networkAvailable = online
                            if online && last == false { await box.refresh() }
                            last = online
                        }
                    }
                    .onChange(of: scenePhase == .active && networkAvailable && !box.offline, initial: true) {
                        _, enabled in box.setLiveUpdates(enabled, scene: sceneID)
                    }
                    .onDisappear { box.setLiveUpdates(false, scene: sceneID) }
                    .task(id: box.needsFrequentUpdates && scenePhase == .active) {
                        while box.needsFrequentUpdates && scenePhase == .active && !Task.isCancelled {
                            do { try await Task.sleep(for: .seconds(3)) } catch { return }
                            if !box.offline { await box.refresh() }
                        }
                    }
                    .overlay {
                        #if os(iOS)
                            if scenePhase == .background {
                                Rectangle().fill(.background).ignoresSafeArea()
                            }
                        #endif
                    }
            } else if session.restoring {
                ProgressView("Opening saved mail")
            } else if let error = session.restoreError {
                ContentUnavailableView {
                    Label("Cannot Open Saved Mail", systemImage: "externaldrive.badge.xmark")
                } description: {
                    Text(error)
                } actions: {
                    Button("Try Again") { Task { await session.restore() } }
                    Button("Disconnect", role: .destructive) { confirmReset = true }
                }
                .confirmationDialog(
                    "Remove the connection and all local mail, drafts and pending changes?",
                    isPresented: $confirmReset, titleVisibility: .visible
                ) {
                    Button("Disconnect and Remove Data", role: .destructive) {
                        Task {
                            do { try await session.disconnect() } catch { await session.restore() }
                        }
                    }
                }
            } else {
                ConnectView()
            }
        }
        .task { await session.restore() }
        .task(id: session.mailbox?.state.revision) {
            guard let box = session.mailbox else { return }
            do { try await Task.sleep(for: .milliseconds(400)) } catch { return }
            SavedMailSpotlight.shared.update(box.state)
        }
        .onChange(of: indexSavedItems) {
            SavedMailSpotlight.shared.update(session.mailbox?.state)
        }
        .onContinueUserActivity(CSSearchableItemActionType) { activity in
            if let target = SpotlightTarget(activity: activity) {
                session.route = AppRoute(destination: .spotlight(target))
            }
        }
        .onOpenURL { url in
            if let draft = MailtoDraft(url: url) {
                session.route = AppRoute(destination: .compose(draft))
            }
        }
        #if os(iOS)
            .onChange(of: scenePhase) { _, phase in
                if phase == .background, let box = session.mailbox, !box.state.info.workOffline {
                    BackgroundMailRefresh.schedule()
                }
            }
            .onChange(of: badgeCount, initial: true) { _, count in
                if let count { ApplePush.shared.setBadgeCount(count) }
            }
        #endif
    }
}

struct ConnectView: View {
    @Environment(AppSession.self) private var session
    #if os(macOS)
        @State private var address = "http://127.0.0.1:3000"
    #else
        @State private var address = ""
    #endif
    @State private var token = ""
    @State private var connecting = false
    @State private var issue: String?
    @FocusState private var focus: Field?

    private enum Field { case address, token }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 26) {
                VStack(spacing: 12) {
                    Image(.mailLogo)
                        .resizable()
                        .frame(width: 82, height: 82)
                        .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
                        .accessibilityHidden(true)
                    Text("Email Check").font(.largeTitle.bold())
                    Text("Connect to your server to read and search your mail offline.")
                        .foregroundStyle(.secondary).multilineTextAlignment(.center)
                }
                .frame(maxWidth: .infinity)
                VStack(alignment: .leading, spacing: 10) {
                    Text("Server address").font(.headline)
                    TextField("https://mail.example.com", text: $address)
                        .accessibilityIdentifier("serverAddress")
                        .focused($focus, equals: .address)
                        #if os(iOS)
                            .keyboardType(.URL)
                            .textInputAutocapitalization(.never)
                        #endif
                        .onSubmit { focus = .token }
                    Text("Server token").font(.headline).padding(.top, 8)
                    SecureField("Enter the server token", text: $token)
                        .accessibilityIdentifier("serverToken")
                        .focused($focus, equals: .token)
                        .onSubmit(connect)
                    Text(
                        "Use the value of EMAIL_CHECK_CLIENT_TOKEN on your server. This device stores it in Keychain."
                    )
                    .font(.callout).foregroundStyle(.secondary)
                }
                .autocorrectionDisabled()
                .textFieldStyle(.roundedBorder)
                .controlSize(.large)
                if let issue {
                    Label(issue, systemImage: "exclamationmark.triangle").foregroundStyle(.red)
                }
                Button(action: connect) {
                    HStack {
                        if connecting { ProgressView().controlSize(.small) }
                        Text(connecting ? "Connecting…" : "Connect").fontWeight(.semibold)
                    }.frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .keyboardShortcut(.defaultAction)
                .accessibilityIdentifier("connect")
                .disabled(connecting || address.isEmpty || token.isEmpty)
            }
            .frame(maxWidth: 380)
            .padding(28)
        }
        .scrollBounceBehavior(.basedOnSize)
        .defaultScrollAnchor(.center)
    }

    private func connect() {
        guard !connecting, !token.isEmpty, !address.isEmpty else { return }
        focus = nil
        connecting = true
        issue = nil
        Task {
            defer { connecting = false }
            do { try await session.connect(address: address, token: token) } catch {
                issue = error.localizedDescription
            }
        }
    }
}
