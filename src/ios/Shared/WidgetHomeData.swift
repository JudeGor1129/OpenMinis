import Foundation
import WidgetKit

/// Small, Codable values shared by the app and AgentWidgetExtension.
struct WidgetHomeSession: Codable, Identifiable, Equatable {
    let id: String
    var title: String
    var preview: String
    var updatedAt: Date
}

struct WidgetUsageSnapshot: Codable, Equatable {
    var usedTokens: Int
    var windowTokens: Int
    var modelName: String
    var updatedAt: Date

    var fraction: Double {
        guard windowTokens > 0 else { return 0 }
        return min(1, max(0, Double(usedTokens) / Double(windowTokens)))
    }
}

struct WidgetTodo: Codable, Identifiable, Equatable {
    let id: String
    var title: String
    var sessionId: String?
    var isDone: Bool
    let createdAt: Date
    var completedAt: Date?
}

/// App Group-backed bridge. It deliberately has no AppIntents dependency, so
/// both the iOS 15 widget and the iOS 15 app launch path can use it safely.
enum WidgetHomeDataStore {
    static let appGroupID = "group.com.openminis.app"
    private static let sessionsKey = "widget.home.sessions.v1"
    private static let usageKey = "widget.home.usage.v1"
    private static let todosKey = "widget.home.todos.v1"
    private static let lock = NSRecursiveLock()

    private static var defaults: UserDefaults? { UserDefaults(suiteName: appGroupID) }
    private static var canReadChat: Bool {
        !UserDefaults.standard.bool(forKey: "faceIDAppLockEnabled")
            && !UserDefaults.standard.bool(forKey: "faceIDProtectionEnabled")
    }
    private static var canWriteChat: Bool { canReadChat }
    private static var lockedIDs: Set<String> {
        guard let data = UserDefaults.standard.data(forKey: "faceIDProtectionLockedSessionIds"),
              let values = try? JSONDecoder().decode([String].self, from: data) else { return [] }
        return Set(values)
    }

    static func sessions() -> [WidgetHomeSession] {
        guard canReadChat else { return [] }
        return (read([WidgetHomeSession].self, key: sessionsKey) ?? []).filter { !lockedIDs.contains($0.id) }
    }

    static func saveSessions(_ values: [WidgetHomeSession]) {
        guard canWriteChat else { clearChatSnapshot(); return }
        write(Array(values.filter { !lockedIDs.contains($0.id) }.prefix(8)), key: sessionsKey)
    }

    static func usage() -> WidgetUsageSnapshot? {
        guard canReadChat else { return nil }
        return read(WidgetUsageSnapshot.self, key: usageKey)
    }

    static func saveUsage(usedTokens: Int, windowTokens: Int, modelName: String = "") {
        guard canWriteChat, usedTokens >= 0, windowTokens > 0 else { return }
        write(WidgetUsageSnapshot(usedTokens: usedTokens, windowTokens: windowTokens,
                                  modelName: modelName, updatedAt: Date()), key: usageKey)
    }

    static func todos(includeCompleted: Bool = true) -> [WidgetTodo] {
        let values = read([WidgetTodo].self, key: todosKey) ?? []
        return (includeCompleted ? values : values.filter { !$0.isDone })
            .sorted { $0.createdAt > $1.createdAt }
    }

    @discardableResult
    static func addTodo(title rawTitle: String, sessionId: String? = nil) -> WidgetTodo? {
        let title = rawTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty else { return nil }
        let value = WidgetTodo(id: UUID().uuidString, title: String(title.prefix(240)),
                               sessionId: sessionId,
                               isDone: false, createdAt: Date(), completedAt: nil)
        var added = false
        mutateTodos {
            guard $0.count < 200 else { return }
            $0.insert(value, at: 0)
            added = true
        }
        return added ? value : nil
    }

    @discardableResult
    static func toggleTodo(id: String) -> Bool {
        var changed = false
        mutateTodos { values in
            guard let index = values.firstIndex(where: { $0.id == id }) else { return }
            values[index].isDone.toggle()
            values[index].completedAt = values[index].isDone ? Date() : nil
            changed = true
        }
        return changed
    }

    @discardableResult
    static func completeTodo(id: String) -> Bool {
        var changed = false
        mutateTodos { values in
            guard let index = values.firstIndex(where: { $0.id == id }), !values[index].isDone else { return }
            values[index].isDone = true
            values[index].completedAt = Date()
            changed = true
        }
        return changed
    }

    static func removeCompleted() { mutateTodos { $0.removeAll { $0.isDone } } }

    static func clearChatSnapshot() {
        defaults?.removeObject(forKey: sessionsKey)
        defaults?.removeObject(forKey: usageKey)
        WidgetCenter.shared.reloadAllTimelines()
    }

    static func todoCheckURL(id: String) -> URL {
        var components = URLComponents()
        components.scheme = "minis"
        components.host = "todo"
        components.path = "/check"
        components.queryItems = [URLQueryItem(name: "id", value: id)]
        return components.url ?? URL(string: "minis://todo")!
    }

    private static func mutateTodos(_ mutation: (inout [WidgetTodo]) -> Void) {
        guard canReadChat else { return }
        lock.lock()
        defer { lock.unlock() }
        var values = readUnlocked([WidgetTodo].self, key: todosKey) ?? []
        mutation(&values)
        values.sort { $0.createdAt > $1.createdAt }
        writeUnlocked(Array(values.prefix(200)), key: todosKey)
    }

    private static func read<T: Decodable>(_ type: T.Type, key: String) -> T? {
        lock.lock()
        defer { lock.unlock() }
        return readUnlocked(type, key: key)
    }

    private static func readUnlocked<T: Decodable>(_ type: T.Type, key: String) -> T? {
        guard canReadChat else { return nil }
        guard let data = defaults?.data(forKey: key) else { return nil }
        return try? JSONDecoder().decode(type, from: data)
    }

    private static func write<T: Encodable>(_ value: T, key: String) {
        lock.lock()
        defer { lock.unlock() }
        writeUnlocked(value, key: key)
    }

    private static func writeUnlocked<T: Encodable>(_ value: T, key: String) {
        guard canReadChat else { return }
        guard let data = try? JSONEncoder().encode(value), let defaults else { return }
        defaults.set(data, forKey: key)
        WidgetCenter.shared.reloadAllTimelines()
    }
}
