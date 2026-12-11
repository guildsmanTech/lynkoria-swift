import Foundation

/// The demo directory, mirroring `examples/shared/src/demo.ts`, so iOS, Android and web users meet
/// in the same conversations and calls. A real product reads users, workspaces and channels from
/// its own database.
public enum Demo {
    public static let users = ["ada", "bob", "cleo", "dev"]
    /// Each workspace is one Lynkoria tenant. Every demo user belongs to both.
    public static let workspaces: [(id: String, name: String)] = [("acme", "Acme"), ("globex", "Globex")]
    public static let rooms = ["lobby", "random", "design"]
    public static let statuses = ["available", "away", "busy", "dnd", "invisible"]
    public static let reactions = ["👍", "❤️", "😂", "🎉", "👀"]

    public static func isValidSlug(_ slug: String) -> Bool {
        slug.range(of: "^[a-z0-9-]{1,40}$", options: .regularExpression) != nil
    }

    /// A one-to-one call is keyed by both users so caller and callee land in the same room.
    /// `live-<host>`: a livestream only <host> may host; everyone else joins as a viewer.
    public static func liveKey(host: String) -> String { "live-\(host)" }
    public static func isLive(_ key: String) -> Bool { key.hasPrefix("live-") }

    public static func callKey(slug: String, user: String) -> String {
        guard slug.hasPrefix("dm-") else { return slug }
        return "dm-" + [user, String(slug.dropFirst(3))].sorted().joined(separator: ".")
    }

    /// The slug this user opens for an existing conversation.
    public static func slug(for productConversationId: String?, user: String) -> String? {
        guard let id = productConversationId else { return nil }
        if id.hasPrefix("dm-") { return id.dropFirst(3).split(separator: ".").first { $0 != user }.map { "dm-\($0)" } }
        if id.hasPrefix("room-") { return String(id.dropFirst(5)) }
        if id.hasPrefix("g-") { return id }
        return nil
    }

    public static func title(for slug: String) -> String {
        slug.hasPrefix("dm-") ? String(slug.dropFirst(3)) : "#\(slug)"
    }

    /// `@name` mentions of known users in a message, in order, without repeats.
    public static func mentions(in text: String) -> [String] {
        guard let regex = try? NSRegularExpression(pattern: "@([a-z0-9-]+)") else { return [] }
        var seen: [String] = []
        for match in regex.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
            guard let r = Range(match.range(at: 1), in: text) else { continue }
            let name = String(text[r])
            if users.contains(name), !seen.contains(name) { seen.append(name) }
        }
        return seen
    }

    public static func formatBytes(_ n: Int) -> String {
        switch n {
        case ..<1024: "\(n) B"
        case ..<(1024 * 1024): String(format: "%.1f KB", Double(n) / 1024)
        default: String(format: "%.1f MB", Double(n) / 1024 / 1024)
        }
    }
}
