import Lynkoria
import SwiftUI
import UniformTypeIdentifiers

/// One conversation (or one thread of it): history, live events, typing and read receipts.
/// Mirrors `ConversationModel` in the Android sample.
@MainActor
final class ConversationModel: ObservableObject {
    let slug: String
    let threadId: String?
    private let session: Session
    private var client: LynkoriaClient { session.client }

    @Published private(set) var conversation: Conversation?
    @Published private(set) var timeline: Timeline
    @Published private(set) var root: Message?
    @Published private(set) var hasMore = false
    /// Typing user → when their last typing signal arrived; entries expire after 6 s.
    @Published private(set) var typing: [String: Date] = [:]
    @Published var error: String?

    init(slug: String, threadId: String?, session: Session) {
        self.slug = slug
        self.threadId = threadId
        self.session = session
        timeline = Timeline(threadId: threadId)
    }

    var id: String? { conversation?.id }

    /// Runs while the screen is visible (SwiftUI cancels it on disappear).
    func run() async {
        let id: String
        do { id = try await session.backend.openConversation(slug) } catch { self.error = error.localizedDescription; return }
        let events = client.messageEvents()
        let typingEvents = client.typingEvents()
        let readEvents = client.readEvents()
        await withTaskGroup(of: Void.self) { group in
            group.addTask { await self.follow(events, in: id) }
            group.addTask { await self.follow(typingEvents, in: id) }
            group.addTask { await self.expireTyping() }
            group.addTask { await self.follow(readEvents, in: id) }
            group.addTask { await self.load(id) }
        }
    }

    private func follow(_ events: AsyncStream<ConversationEvent>, in id: String) async {
        for await e in events where e.conversationId == id { await apply(e) }
    }

    private func follow(_ events: AsyncStream<TypingUpdate>, in id: String) async {
        for await t in events where t.conversationId == id && t.userId != session.user {
            typing[t.userId] = t.typing ? Date() : nil
        }
    }

    private func follow(_ events: AsyncStream<ReadEvent>, in id: String) async {
        for await r in events where r.conversationId == id { timeline.read(r.userId, upTo: r.seq) }
    }

    /// Typing signals stop arriving when a client disappears; drop entries older than 6 s.
    private func expireTyping() async {
        while !Task.isCancelled {
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            typing = typing.filter { Date().timeIntervalSince($0.value) < 6 }
        }
    }

    private func load(_ id: String) async {
        do {
            conversation = try await client.conversation(id)
            for m in try await client.members(id).items { timeline.read(m.userId, upTo: m.readSeq) }
            if let threadId { root = try await client.message(threadId) }
            let page = try await client.history(id, options: HistoryOptions(threadId: threadId, topLevel: threadId == nil))
            timeline.merge(page.items.map(\.message), lastSeq: page.lastSeq)
            hasMore = page.hasMore
            await markRead()
        } catch {
            self.error = error.localizedDescription
        }
    }

    func loadOlder() async {
        guard let id, let oldest = timeline.oldestSeq else { return }
        do {
            let page = try await client.history(id, options: HistoryOptions(beforeSeq: oldest, threadId: threadId, topLevel: threadId == nil))
            timeline.merge(page.items.map(\.message))
            hasMore = page.hasMore
        } catch { self.error = error.localizedDescription }
    }

    private func apply(_ e: ConversationEvent) async {
        if let parent = timeline.apply(e), let updated = try? await client.message(parent) {
            timeline.replace(updated) // the root's reply count changed
            if root?.id == updated.id { root = updated }
        }
        if e.type == "message.created" { await markRead() }
    }

    private func markRead() async {
        guard let id, timeline.lastSeq > 0 else { return }
        try? await client.markRead(id, seq: timeline.lastSeq)
    }

    /// `@name` mentions of members: the API accepts mentions of members only.
    func mentions(in text: String) -> [String] { Demo.mentions(in: text).filter { timeline.reads[$0] != nil } }

    func send(_ text: String, attachments: [Attachment]) async {
        guard let id else { return }
        do {
            _ = try await client.send(id, text: text, attachmentIds: attachments.map(\.id), parentMessageId: threadId, mentions: mentions(in: text))
            await client.stopTyping(id)
        } catch { session.notice = "Send failed: \(error.localizedDescription)" }
    }

    func upload(_ url: URL) async throws -> Attachment {
        guard let id else { throw BackendError(message: "The conversation is still loading") }
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let data = try Data(contentsOf: url)
        let type = UTType(filenameExtension: url.pathExtension)?.preferredMIMEType ?? "application/octet-stream"
        return try await client.uploadAttachment(id, fileName: url.lastPathComponent, mediaType: type, data: data)
    }

    /// Runs a message action and reports a failure as a notice.
    func perform(_ label: String, _ action: @escaping @Sendable (LynkoriaClient) async throws -> Void) {
        let client = client
        Task {
            do { try await action(client) } catch { session.notice = "\(label) failed: \(error.localizedDescription)" }
        }
    }
}

struct ConversationView: View {
    @EnvironmentObject private var session: Session
    @StateObject private var model: ConversationModel
    @Binding var path: [Route]
    @State private var sheet: Sheet?
    @State private var editing: Message?
    @State private var editText = ""

    enum Sheet: String, Identifiable { case pins, search, members; var id: String { rawValue } }

    init(slug: String, threadId: String?, session: Session, path: Binding<[Route]>) {
        _model = StateObject(wrappedValue: ConversationModel(slug: slug, threadId: threadId, session: session))
        _path = path
    }

    private var title: String { model.threadId != nil ? "Thread" : Demo.title(for: model.slug) }

    var body: some View {
        VStack(spacing: 0) {
            if let error = model.error {
                Text(error).font(.footnote).foregroundStyle(.white).frame(maxWidth: .infinity).padding(8).background(.red)
            }
            TimelineList(model: model, onOpenThread: { path.append(.thread(slug: model.slug, rootId: $0)) }, onEdit: { m in
                editText = m.body ?? ""
                editing = m
            })
            TypingLine(names: model.typing.keys.sorted())
            Composer(model: model, placeholder: model.threadId != nil ? "Reply in thread" : "Message \(title)")
        }
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if model.threadId == nil {
                ToolbarItemGroup(placement: .topBarTrailing) {
                    Button { session.startCall(slug: model.slug, video: false) } label: { Image(systemName: "phone") }
                        .accessibilityLabel("Audio call")
                    Button { session.startCall(slug: model.slug, video: true) } label: { Image(systemName: "video") }
                        .accessibilityLabel("Video call")
                    Menu {
                        Button { sheet = .pins } label: { Label("Pinned messages", systemImage: "pin") }
                        Button { sheet = .search } label: { Label("Search", systemImage: "magnifyingglass") }
                        Button { sheet = .members } label: { Label("Members & notifications", systemImage: "person.2") }
                    } label: { Image(systemName: "ellipsis.circle") }
                }
            }
        }
        .sheet(item: $sheet) { sheet in
            switch sheet {
            case .pins: PinsSheet(model: model)
            case .search: SearchSheet(model: model)
            case .members: MembersSheet(model: model)
            }
        }
        .alert("Edit message", isPresented: Binding(get: { editing != nil }, set: { if !$0 { editing = nil } })) {
            TextField("Message", text: $editText)
            Button("Save") {
                guard let m = editing else { return }
                let text = editText, mentions = model.mentions(in: editText)
                model.perform("Edit") { try await $0.edit(m.id, text: text, mentions: mentions) }
            }
            Button("Cancel", role: .cancel) {}
        }
        .task { await model.run() }
    }
}

private struct TimelineList: View {
    @EnvironmentObject private var session: Session
    @ObservedObject var model: ConversationModel
    let onOpenThread: (String) -> Void
    let onEdit: (Message) -> Void

    var body: some View {
        let seen = model.timeline.seenBy(me: session.user)
        ScrollViewReader { proxy in
            List {
                if let root = model.root {
                    MessageRow(model: model, message: root, onOpenThread: nil, onEdit: onEdit)
                }
                if model.hasMore {
                    Button("Load older messages") { Task { await model.loadOlder() } }.frame(maxWidth: .infinity)
                }
                if model.timeline.messages.isEmpty && model.error == nil {
                    Text(model.conversation == nil ? "Loading…" : "No messages yet. Say hello!")
                        .foregroundStyle(.secondary).frame(maxWidth: .infinity).padding(32)
                }
                ForEach(model.timeline.messages, id: \.id) { m in
                    VStack(alignment: .leading, spacing: 2) {
                        MessageRow(model: model, message: m, onOpenThread: model.threadId == nil ? onOpenThread : nil, onEdit: onEdit)
                        if seen?.messageId == m.id, let users = seen?.users {
                            Text("✓✓ Seen by \(users.joined(separator: ", "))").font(.caption2).foregroundStyle(.secondary).padding(.leading, 48)
                        }
                    }
                    .id(m.id)
                }
            }
            .listStyle(.plain)
            .onChange(of: model.timeline.messages.last?.id) { _, newest in
                if let newest { withAnimation { proxy.scrollTo(newest, anchor: .bottom) } }
            }
        }
    }
}

private struct MessageRow: View {
    @EnvironmentObject private var session: Session
    @Environment(\.openURL) private var openURL
    @ObservedObject var model: ConversationModel
    let message: Message
    let onOpenThread: ((String) -> Void)?
    let onEdit: (Message) -> Void

    private var own: Bool { message.senderId == session.user }

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Avatar(userId: message.senderId)
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Text(message.senderId).font(.subheadline.bold())
                    if message.pinnedAt != nil { Image(systemName: "pin.fill").font(.caption2).foregroundStyle(.orange) }
                    if message.editedAt != nil && message.deletedAt == nil { Text("edited").font(.caption2).foregroundStyle(.secondary) }
                }
                if message.deletedAt != nil {
                    Text("Message deleted").italic().foregroundStyle(.secondary)
                } else {
                    if let text = message.body, !text.isEmpty { Text(highlight(text)) }
                    ForEach(message.attachments, id: \.id) { a in
                        Button {
                            Task {
                                do {
                                    let signed = try await session.client.attachmentUrl(a.id)
                                    if let link = URL(string: signed.url) { openURL(link) }
                                } catch { session.notice = "Download failed: \(error.localizedDescription)" }
                            }
                        } label: {
                            Label("\(a.fileName) · \(Demo.formatBytes(a.size))\(a.status == "ready" ? "" : " · \(a.status)")", systemImage: "paperclip")
                                .font(.footnote)
                        }
                        .buttonStyle(.bordered)
                        .disabled(a.status != "ready")
                    }
                    if !message.reactions.isEmpty { reactions }
                    if let thread = message.thread, thread.replyCount > 0, let onOpenThread {
                        Button("\(thread.replyCount) \(thread.replyCount == 1 ? "reply" : "replies")") { onOpenThread(message.id) }
                            .font(.footnote.bold())
                    }
                }
            }
        }
        .padding(.vertical, 4)
        .contextMenu { if message.deletedAt == nil { menu } }
    }

    private var reactions: some View {
        let grouped = Dictionary(grouping: message.reactions, by: \.emoji)
        return HStack {
            ForEach(grouped.keys.sorted(), id: \.self) { emoji in
                let users = grouped[emoji]?.map(\.userId) ?? []
                let mine = users.contains(session.user)
                Button("\(emoji) \(users.count)") {
                    let id = message.id
                    model.perform("Reaction") { mine ? try await $0.unreact(id, emoji: emoji) : try await $0.react(id, emoji: emoji) }
                }
                .font(.caption)
                .buttonStyle(.bordered)
                .tint(mine ? .accentColor : .secondary)
                .accessibilityLabel("\(emoji) from \(users.joined(separator: ", "))")
            }
        }
    }

    @ViewBuilder private var menu: some View {
        let id = message.id
        ControlGroup {
            ForEach(Demo.reactions, id: \.self) { emoji in
                Button(emoji) { model.perform("Reaction") { try await $0.react(id, emoji: emoji) } }
            }
        }
        if let onOpenThread { Button { onOpenThread(id) } label: { Label("Reply in thread", systemImage: "bubble.left.and.bubble.right") } }
        Button {
            let pinned = message.pinnedAt != nil
            model.perform(pinned ? "Unpin" : "Pin") { pinned ? try await $0.unpin(id) : try await $0.pin(id) }
        } label: { Label(message.pinnedAt != nil ? "Unpin" : "Pin", systemImage: "pin") }
        if own {
            Button { onEdit(message) } label: { Label("Edit", systemImage: "pencil") }
            Button(role: .destructive) { model.perform("Delete") { try await $0.delete(id) } } label: { Label("Delete", systemImage: "trash") }
        }
    }

    /// Bold `@mentions`, tinted when they mention the signed-in user.
    private func highlight(_ text: String) -> AttributedString {
        var out = AttributedString(text)
        for name in Demo.mentions(in: text) {
            var search = out.startIndex..<out.endIndex
            while let r = out[search].range(of: "@\(name)") {
                out[r].swiftUI.font = .body.bold()
                if name == session.user { out[r].swiftUI.foregroundColor = .orange }
                search = r.upperBound..<out.endIndex
            }
        }
        return out
    }
}

private struct TypingLine: View {
    let names: [String]

    var body: some View {
        Text(text).font(.caption).foregroundStyle(.secondary).frame(maxWidth: .infinity, minHeight: 18, alignment: .leading).padding(.horizontal)
    }

    private var text: String {
        switch names.count {
        case 0: ""
        case 1: "\(names[0]) is typing…"
        default: "\(names.joined(separator: ", ")) are typing…"
        }
    }
}

private struct Composer: View {
    @EnvironmentObject private var session: Session
    @ObservedObject var model: ConversationModel
    let placeholder: String
    @State private var draft = ""
    @State private var attachments: [Attachment] = []
    @State private var picking = false
    @State private var uploading = false
    @State private var typingSentAt = Date.distantPast

    var body: some View {
        VStack(spacing: 6) {
            if !attachments.isEmpty {
                ScrollView(.horizontal) {
                    HStack {
                        ForEach(attachments, id: \.id) { a in
                            Label(a.fileName, systemImage: "paperclip").font(.caption).padding(6)
                                .background(Capsule().fill(.quaternary))
                                .onTapGesture { attachments.removeAll { $0.id == a.id } }
                                .accessibilityHint("Removes the attachment")
                        }
                    }
                }
            }
            HStack(alignment: .bottom) {
                Button { picking = true } label: { uploading ? AnyView(ProgressView()) : AnyView(Image(systemName: "paperclip")) }
                    .disabled(model.id == nil || uploading)
                    .accessibilityLabel("Attach a file")
                TextField(placeholder, text: $draft, axis: .vertical)
                    .lineLimit(1...5)
                    .textFieldStyle(.roundedBorder)
                    .onChange(of: draft) { _, text in
                        // At most one typing signal every 3 s; the server expires it.
                        guard let id = model.id, !text.isEmpty, Date().timeIntervalSince(typingSentAt) > 3 else { return }
                        typingSentAt = Date()
                        Task { await session.client.startTyping(id) }
                    }
                Button {
                    let text = draft.trimmingCharacters(in: .whitespacesAndNewlines), files = attachments
                    draft = ""
                    attachments = []
                    typingSentAt = .distantPast
                    Task { await model.send(text, attachments: files) }
                } label: { Image(systemName: "arrow.up.circle.fill").font(.title2) }
                    .disabled(model.id == nil || (draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && attachments.isEmpty))
                    .accessibilityLabel("Send")
            }
        }
        .padding(.horizontal)
        .padding(.vertical, 8)
        .background(.bar)
        .fileImporter(isPresented: $picking, allowedContentTypes: [.item]) { result in
            guard case .success(let url) = result else { return }
            uploading = true
            Task {
                do { attachments.append(try await model.upload(url)) } catch { session.notice = "Upload failed: \(error.localizedDescription)" }
                uploading = false
            }
        }
    }
}

private struct PinsSheet: View {
    @ObservedObject var model: ConversationModel
    @EnvironmentObject private var session: Session
    @State private var pins: [Message]?

    var body: some View {
        NavigationStack {
            List {
                if let pins, pins.isEmpty { Text("Nothing pinned yet").foregroundStyle(.secondary) }
                ForEach(pins ?? [], id: \.id) { m in
                    VStack(alignment: .leading) {
                        Text(m.senderId).font(.caption.bold())
                        Text(m.body ?? "")
                    }
                }
            }
            .overlay { if pins == nil { ProgressView() } }
            .navigationTitle("Pinned")
            .navigationBarTitleDisplayMode(.inline)
        }
        .presentationDetents([.medium, .large])
        .task {
            guard let id = model.id else { return }
            pins = (try? await session.client.pins(id)) ?? []
        }
    }
}

private struct SearchSheet: View {
    @ObservedObject var model: ConversationModel
    @EnvironmentObject private var session: Session
    @State private var query = ""
    @State private var everywhere = false
    @State private var results: [Message] = []
    @State private var searched = false

    var body: some View {
        NavigationStack {
            List {
                Toggle("All conversations", isOn: $everywhere)
                if searched && results.isEmpty { Text("No matches").foregroundStyle(.secondary) }
                ForEach(results, id: \.id) { m in
                    VStack(alignment: .leading) {
                        Text("\(m.senderId) · \(m.createdAt.prefix(10))").font(.caption.bold())
                        Text(m.body ?? "")
                    }
                }
            }
            .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always))
            .onSubmit(of: .search) {
                let q = query, scope = everywhere ? nil : model.id
                Task {
                    results = (try? await session.client.searchMessages(q, conversationId: scope).items) ?? []
                    searched = true
                }
            }
            .navigationTitle("Search")
            .navigationBarTitleDisplayMode(.inline)
        }
    }
}

private struct MembersSheet: View {
    @ObservedObject var model: ConversationModel
    @EnvironmentObject private var session: Session
    @State private var members: [ConversationMember] = []
    @State private var level = "all"

    var body: some View {
        NavigationStack {
            List {
                Section("Notifications") {
                    Picker("Notify me", selection: $level) {
                        Text("All messages").tag("all")
                        Text("Mentions only").tag("mentions")
                        Text("Nothing").tag("none")
                    }
                    .onChange(of: level) { _, value in
                        guard let id = model.id, value != model.conversation?.notificationLevel else { return }
                        model.perform("Notification level") { try await $0.setNotificationLevel(id, level: value) }
                    }
                }
                Section("Members") {
                    ForEach(members, id: \.userId) { m in
                        HStack {
                            Avatar(userId: m.userId)
                            Text(m.userId)
                            Spacer()
                            Text(m.role).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
            }
            .navigationTitle("Members")
            .navigationBarTitleDisplayMode(.inline)
        }
        .presentationDetents([.medium, .large])
        .task {
            level = model.conversation?.notificationLevel ?? "all"
            guard let id = model.id else { return }
            members = (try? await session.client.members(id).items) ?? []
        }
    }
}
