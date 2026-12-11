import Lynkoria
import SwiftUI

/// Where a conversation screen opens: the timeline, or one thread of it.
enum Route: Hashable {
    case conversation(slug: String)
    case thread(slug: String, rootId: String)
}

struct SignInView: View {
    @EnvironmentObject private var model: AppModel
    @State private var busy = false
    @State private var error: String?

    var body: some View {
        NavigationStack {
            Form {
                Section("Sign in as") {
                    Picker("User", selection: $model.user) {
                        ForEach(Demo.users, id: \.self) { Text($0).tag($0) }
                    }
                    .pickerStyle(.segmented)
                    Picker("Workspace", selection: $model.workspace) {
                        ForEach(Demo.workspaces, id: \.id) { Text($0.name).tag($0.id) }
                    }
                }
                Section {
                    TextField("Backend URL", text: $model.backendURL)
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                } header: {
                    Text("Product backend")
                } footer: {
                    Text("The Next.js example (examples/nextjs) plays your backend: it signs users in and mints Lynkoria tokens with its service key, which never ships in the app.")
                }
                if let error {
                    Section { Text(error).foregroundStyle(.red) }
                }
                Button {
                    busy = true
                    error = nil
                    Task {
                        do { try await model.signIn() } catch { self.error = error.localizedDescription }
                        busy = false
                    }
                } label: {
                    HStack {
                        Spacer()
                        if busy { ProgressView() } else { Text("Continue").bold() }
                        Spacer()
                    }
                }
                .disabled(busy)
            }
            .navigationTitle("Lynkoria")
        }
    }
}

struct HomeView: View {
    @EnvironmentObject private var model: AppModel
    @EnvironmentObject private var session: Session
    @State private var path: [Route] = []
    @State private var creatingGroup = false

    private var groups: [Conversation] {
        session.conversations.filter { $0.productConversationId?.hasPrefix("g-") == true }
    }

    var body: some View {
        NavigationStack(path: $path) {
            List {
                if session.connection != .connected {
                    Label(session.connection == .reconnecting ? "Reconnecting…" : "Connecting…", systemImage: "wifi.exclamationmark")
                        .foregroundStyle(.secondary)
                }
                Section("Channels") {
                    ForEach(Demo.rooms, id: \.self) { room in
                        NavigationLink(value: Route.conversation(slug: room)) {
                            row(title: "#\(room)", slug: room) { Image(systemName: "number").frame(width: 36) }
                        }
                    }
                }
                Section("Direct messages") {
                    ForEach(session.peers, id: \.self) { peer in
                        NavigationLink(value: Route.conversation(slug: "dm-\(peer)")) {
                            row(title: peer, slug: "dm-\(peer)") { Avatar(userId: peer) }
                        }
                    }
                }
                Section("Groups") {
                    ForEach(groups, id: \.id) { group in
                        if let slug = group.productConversationId {
                            NavigationLink(value: Route.conversation(slug: slug)) {
                                row(title: group.title ?? "Group", slug: slug) { Image(systemName: "person.3").frame(width: 36) }
                            }
                        }
                    }
                    Button { creatingGroup = true } label: { Label("New group", systemImage: "plus") }
                }
            }
            .refreshable { session.refresh() }
            .navigationTitle(Demo.workspaces.first { $0.id == session.workspace }?.name ?? session.workspace)
            .navigationDestination(for: Route.self) { route in
                switch route {
                case .conversation(let slug): ConversationView(slug: slug, threadId: nil, session: session, path: $path)
                case .thread(let slug, let rootId): ConversationView(slug: slug, threadId: rootId, session: session, path: $path)
                }
            }
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Menu {
                        Picker("Status", selection: Binding(get: { session.status }, set: { session.setStatus($0) })) {
                            ForEach(Demo.statuses, id: \.self) { Text($0.capitalized).tag($0) }
                        }
                    } label: {
                        Avatar(userId: session.user, size: 30, showPresence: false)
                    }
                    .accessibilityLabel("Status: \(session.status)")
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Menu {
                        Picker("Workspace", selection: Binding(get: { session.workspace }, set: { id in Task { await model.switchWorkspace(id) } })) {
                            ForEach(Demo.workspaces, id: \.id) { Text($0.name).tag($0.id) }
                        }
                        Button { session.goLive() } label: { Label("Go live", systemImage: "dot.radiowaves.left.and.right") }
                        Button("Sign out", role: .destructive) { model.signOut() }
                    } label: {
                        Image(systemName: "ellipsis.circle")
                    }
                    .accessibilityLabel("Workspace and account")
                }
            }
            .sheet(isPresented: $creatingGroup) {
                NewGroupSheet { slug in path.append(.conversation(slug: slug)) }
            }
        }
    }

    private func row<Icon: View>(title: String, slug: String, @ViewBuilder icon: () -> Icon) -> some View {
        let conversation = session.conversation(forSlug: slug)
        let unread = conversation?.unreadCount ?? 0
        let mentions = conversation?.mentionCount ?? 0
        return HStack(spacing: 12) {
            icon()
            Text(title).fontWeight(unread > 0 ? .semibold : .regular)
            Spacer()
            if mentions > 0 {
                Text("@\(mentions)").font(.caption.bold()).padding(.horizontal, 6).padding(.vertical, 2)
                    .background(Capsule().fill(.red)).foregroundStyle(.white)
            } else if unread > 0 {
                Text("\(unread)").font(.caption.bold()).padding(.horizontal, 6).padding(.vertical, 2)
                    .background(Capsule().fill(.blue)).foregroundStyle(.white)
            }
        }
        .accessibilityElement(children: .combine)
    }
}

struct NewGroupSheet: View {
    @EnvironmentObject private var session: Session
    @Environment(\.dismiss) private var dismiss
    let onCreated: (String) -> Void
    @State private var title = ""
    @State private var members = Set<String>()
    @State private var error: String?

    var body: some View {
        NavigationStack {
            Form {
                TextField("Group name", text: $title)
                Section("Members") {
                    ForEach(session.peers, id: \.self) { peer in
                        Toggle(peer, isOn: Binding(get: { members.contains(peer) }, set: { on in
                            if on { members.insert(peer) } else { members.remove(peer) }
                        }))
                    }
                }
                if let error { Text(error).foregroundStyle(.red) }
            }
            .navigationTitle("New group")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Create") {
                        Task {
                            do {
                                let slug = try await session.backend.createGroup(title: title, memberIds: Array(members))
                                session.refresh()
                                dismiss()
                                onCreated(slug)
                            } catch { self.error = error.localizedDescription }
                        }
                    }
                    .disabled(title.trimmingCharacters(in: .whitespaces).isEmpty || members.isEmpty)
                }
            }
        }
    }
}
