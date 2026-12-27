import SwiftUI

struct ContactsList: View {
    let library: Library
    let compact: Bool
    @Environment(MailNavigation.self) private var nav
    @Environment(Mailbox.self) private var box

    var body: some View {
        @Bindable var nav = nav
        let groups = ContactGroup.groups(library.contacts, account: nav.account, search: nav.contactSearch)
        let ids = groups.flatMap { $0.contacts.map(\.id) }
        VStack(spacing: 0) {
            OrganizerSearch(prompt: "Search contacts", text: $nav.contactSearch)
                .padding(12)
            HStack {
                Text(ids.count == 1 ? "1 contact" : "\(ids.count) contacts")
                Spacer()
                if let account = nav.account { Text(account).lineLimit(1).truncationMode(.middle) }
            }
            .font(.caption).foregroundStyle(.secondary).padding(.horizontal).padding(.bottom, 10)
            Divider()
            List(selection: $nav.contactID) {
                ForEach(groups) { group in
                    Section(group.id) {
                        ForEach(group.contacts) { person in
                            NavigationLink(value: person.id) {
                                HStack(spacing: 10) {
                                    SenderAvatar(name: person.name,
                                        source: AvatarSource(account: person.accountEmail, header: person.emails.first ?? ""))
                                    VStack(alignment: .leading, spacing: 3) {
                                        Text(person.name).font(.headline).lineLimit(1)
                                        if !person.displayName.isEmpty, let org = person.organization,
                                            !org.isEmpty
                                        {
                                            Text(org).foregroundStyle(.secondary).lineLimit(1)
                                        } else if let address = person.emails.first, person.name != address {
                                            Text(address).foregroundStyle(.secondary).lineLimit(1)
                                        }
                                    }
                                }.padding(.vertical, 4)
                            }
                        }
                    }
                }
            }
            .listStyle(.plain)
            .refreshable { await box.refresh() }
            .overlay {
                if ids.isEmpty {
                    if !nav.contactSearch.isEmpty {
                        ContentUnavailableView.search(text: nav.contactSearch)
                    } else {
                        ContentUnavailableView(
                            "No Contacts", systemImage: "person.2",
                            description: Text(emptyMessage))
                    }
                }
            }
            .onChange(of: ids, initial: true) { _, items in
                if let selected = nav.contactID, items.contains(selected) { return }
                nav.contactID = compact ? nil : items.first
            }
        }
    }

    private var emptyMessage: String {
        if let account = box.state.info.accounts.first(where: { $0.email == nav.account }),
            let synced = account.contactsSyncedAt.flatMap(Date.timestamp)
        {
            return "No contacts for \(account.email). Last sync \(synced.formatted())."
        }
        return "Sync Google Contacts in the web app, then refresh this list."
    }
}

struct ContactDetail: View {
    let person: Contact
    @Environment(MailNavigation.self) private var nav

    var body: some View {
        ScrollView {
            VStack(spacing: 22) {
                VStack(spacing: 8) {
                    SenderAvatar(name: person.name, large: true,
                        source: AvatarSource(account: person.accountEmail, header: person.emails.first ?? ""))
                        .padding(7)
                    Text(person.name).font(.title.bold()).multilineTextAlignment(.center)
                    if let company = person.organization, !company.isEmpty, company != person.name {
                        Text(company).font(.title3).foregroundStyle(.secondary)
                    }
                }
                .textSelection(.enabled)
                if !person.emails.isEmpty {
                    fields("Email") {
                        ForEach(person.emails, id: \.self) { address in
                            Button {
                                nav.panel = .compose(OutgoingMail(account: person.accountEmail, to: address))
                            } label: {
                                Label(address, systemImage: "envelope").mailTapTarget()
                            }
                            .accessibilityHint("Compose from \(person.accountEmail)")
                            .contextMenu { CopyContactValue(value: address) }
                        }
                    }
                }
                if !person.phones.isEmpty {
                    fields("Phone") {
                        ForEach(person.phones, id: \.self) { phone in
                            let number = phone.filter { $0.isNumber || "+*#,".contains($0) }
                            if !number.isEmpty,
                                let url = URL(
                                    string: "tel:" + number.replacingOccurrences(of: "#", with: "%23"))
                            {
                                Link(destination: url) {
                                    Label(phone, systemImage: "phone").mailTapTarget()
                                }
                                .contextMenu { CopyContactValue(value: phone) }
                            } else {
                                Text(phone).textSelection(.enabled)
                            }
                        }
                    }
                }
                if person.emails.isEmpty && person.phones.isEmpty {
                    Text("No email address or phone number.").foregroundStyle(.secondary)
                }
                fields("Account") {
                    Text(person.accountEmail).textSelection(.enabled)
                }
            }
            .buttonStyle(.borderless)
            .frame(maxWidth: 520)
            .padding(22)
            .frame(maxWidth: .infinity)
        }
        .navigationTitle("Contact")
    }

    private func fields(_ title: String, @ViewBuilder content: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(title).font(.subheadline.weight(.medium)).foregroundStyle(.secondary)
            content()
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 12))
    }
}

private struct CopyContactValue: View {
    let value: String

    var body: some View {
        Button("Copy", systemImage: "doc.on.doc") {
            #if os(macOS)
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(value, forType: .string)
            #else
                UIPasteboard.general.string = value
            #endif
        }
    }
}
