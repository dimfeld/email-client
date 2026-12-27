import SwiftUI

// The blue tint uses the web app's accent and paper link colors from the asset catalog.
struct SenderAvatar: View {
    let name: String
    var unread = false
    var large = false
    var source: AvatarSource?
    @Environment(Mailbox.self) private var box
    @State private var photo: Data?
    @ScaledMetric(relativeTo: .body) private var diameter: CGFloat = 35
    @Environment(\.backgroundProminence) private var prominence

    private var font: Font {
        if large { return .title }
        #if os(macOS)
            return .callout
        #else
            return .caption
        #endif
    }

    private var initials: String {
        let display = String(name.prefix { $0 != "@" })
        let words = display.split(whereSeparator: { $0.isWhitespace || $0 == "." })
        return words.prefix(2).compactMap(\.first).map { String($0) }.joined().uppercased()
    }

    private var tint: Color {
        let colors: [Color] = [.accentColor, .teal, .indigo, .purple, .green, .brown]
        let value = name.utf8.reduce(0) { ($0 &* 31) &+ Int($1) }
        return colors[Int(value.magnitude % UInt(colors.count))]
    }

    var body: some View {
        let size = min(diameter, 50) * (large ? 2 : 1)
        let color = prominence == .increased ? Color.primary : tint
        ZStack {
            Text(initials)
                .font(font.weight(.semibold))
                .lineLimit(1).minimumScaleFactor(0.7)
                .foregroundStyle(.primary)
            if let photo, let image = platformImage(photo) {
                image.resizable().scaledToFill().frame(width: size, height: size).clipShape(Circle())
            }
        }
            .frame(width: size, height: size)
            .background(color.opacity(0.18), in: Circle())
            .overlay(alignment: .topTrailing) {
                if unread {
                    Circle().fill(prominence == .increased ? Color.primary : Color.accentColor)
                        .frame(width: 9, height: 9)
                        .overlay { Circle().stroke(.background, lineWidth: 2) }
                }
            }
            .accessibilityHidden(true)
            .task(id: AvatarRequest(source: source, online: !box.offline)) {
                guard let source else { return }
                let data = await box.avatars.image(for: source, service: box.service, online: !box.offline)
                if !Task.isCancelled { photo = data }
            }
            .onChange(of: source) { photo = nil }
    }

    private struct AvatarRequest: Hashable {
        let source: AvatarSource?
        let online: Bool
    }

    private func platformImage(_ data: Data) -> Image? {
        #if os(macOS)
            NSImage(data: data).map { Image(nsImage: $0) }
        #else
            UIImage(data: data).map { Image(uiImage: $0) }
        #endif
    }
}

extension Account {
    func label(in accounts: [Account]) -> String {
        accounts.contains { $0.email != email && $0.name == name } ? email : name
    }
}

struct AccountMenu: View {
    @Environment(MailNavigation.self) private var nav
    @Environment(Mailbox.self) private var box
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        let account = box.state.info.accounts.first(where: { $0.email == nav.account })
        Menu {
            Button {
                nav.account = nil
            } label: {
                if nav.account == nil {
                    Label("All Accounts", systemImage: "checkmark")
                } else {
                    Text("All Accounts")
                }
            }
            .keyboardShortcut("0", modifiers: .control)
            ForEach(Array(box.state.info.accounts.enumerated()), id: \.element.id) { index, item in
                if index < 9 {
                    accountButton(item)
                        .keyboardShortcut(KeyEquivalent(Character(String(index + 1))), modifiers: .control)
                } else {
                    accountButton(item)
                }
            }
        } label: {
            Label(
                account?.label(in: box.state.info.accounts) ?? "All Accounts",
                systemImage: account == nil ? "person.2.circle" : "person.crop.circle"
            )
            .lineLimit(typeSize.isAccessibilitySize ? 2 : 1)
        }
        .accessibilityLabel("Account")
        .accessibilityValue(account?.email ?? "All Accounts")
        .help(account?.email ?? "All Accounts")
        .menuStyle(.borderlessButton)
    }

    private func accountButton(_ item: Account) -> some View {
        Button {
            nav.account = item.email
        } label: {
            let title = item.name == item.email ? item.email : "\(item.name) · \(item.email)"
            if nav.account == item.email {
                Label(title, systemImage: "checkmark")
            } else {
                Text(title)
            }
        }
    }
}

enum QuickFilter: String, CaseIterable {
    case all = "All"
    case unread = "Unread"
    case important = "Important"
    case files = "Files"

    func includes(_ row: ThreadSummary) -> Bool {
        switch self {
        case .all: true
        case .unread: row.unread
        case .important: row.important
        case .files: row.hasAttachments
        }
    }
}

extension View {
    func editorToolTarget() -> some View {
        #if os(macOS)
            frame(minWidth: 24, maxWidth: 32, minHeight: 28).contentShape(Rectangle())
        #else
            mailTapTarget()
        #endif
    }

    func mailTapTarget() -> some View {
        #if os(iOS)
            frame(minWidth: 44, minHeight: 44).contentShape(Rectangle())
        #else
            self
        #endif
    }
}

struct FilterBar: View {
    @Environment(\.dynamicTypeSize) private var typeSize
    @Binding var filter: QuickFilter
    let folder: MailFolder

    private var available: [QuickFilter] {
        switch folder {
        case .important: [.all, .unread, .files]
        case .sent: [.all, .files]
        default: QuickFilter.allCases
        }
    }

    var body: some View {
        if typeSize.isAccessibilitySize {
            Menu {
                ForEach(available, id: \.self) { item in
                    Button {
                        filter = item
                    } label: {
                        if filter == item {
                            Label(item.rawValue, systemImage: "checkmark")
                        } else {
                            Text(item.rawValue)
                        }
                    }
                }
            } label: {
                Label("Filter · \(filter.rawValue)", systemImage: "line.3.horizontal.decrease.circle")
                    .mailTapTarget()
            }
        } else {
            #if os(macOS)
                ViewThatFits(in: .horizontal) {
                    picker.pickerStyle(.segmented).labelsHidden()
                    picker.pickerStyle(.segmented).labelsHidden().controlSize(.small)
                }
            #else
                picker.pickerStyle(.segmented).labelsHidden()
            #endif
        }
    }

    private var picker: some View {
        Picker("Filter saved mail", selection: $filter) {
            ForEach(available, id: \.self) { item in
                Text(item.rawValue).tag(item)
            }
        }
        .accessibilityLabel("Filter saved mail")
        .help("Filter mail saved on this device")
    }
}
