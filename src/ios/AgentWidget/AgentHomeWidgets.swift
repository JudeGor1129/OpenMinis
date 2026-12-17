import SwiftUI
import WidgetKit
#if canImport(AppIntents)
import AppIntents
#endif

private struct HomeWidgetEntry: TimelineEntry {
    let date: Date
    let sessions: [WidgetHomeSession]
    let usage: WidgetUsageSnapshot?
    let todos: [WidgetTodo]
}

private struct HomeWidgetProvider: TimelineProvider {
    func placeholder(in context: Context) -> HomeWidgetEntry {
        HomeWidgetEntry(date: Date(), sessions: [], usage: nil, todos: [])
    }

    func getSnapshot(in context: Context, completion: @escaping (HomeWidgetEntry) -> Void) {
        completion(makeEntry())
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<HomeWidgetEntry>) -> Void) {
        completion(Timeline(entries: [makeEntry()], policy: .after(Date().addingTimeInterval(15 * 60))))
    }

    private func makeEntry() -> HomeWidgetEntry {
        HomeWidgetEntry(date: Date(), sessions: WidgetHomeDataStore.sessions(),
                        usage: WidgetHomeDataStore.usage(), todos: WidgetHomeDataStore.todos(includeCompleted: false))
    }
}

struct AgentSessionsHomeWidget: Widget {
    let kind = "AgentSessionsHomeWidget"
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: kind, provider: HomeWidgetProvider()) { entry in
            SessionsHomeView(entry: entry)
        }
        .configurationDisplayName("Minis Sessions")
        .description("Open a recent conversation or start a new one.")
        .supportedFamilies([.systemSmall, .systemMedium, .systemLarge])
    }
}

private struct SessionsHomeView: View {
    let entry: HomeWidgetEntry
    private let blue = Color.accentColor

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Label("Minis", systemImage: "bubble.left.and.bubble.right.fill")
                    .font(.headline)
                Spacer(minLength: 4)
                Link(destination: URL(string: "minis://chat")!) {
                    Image(systemName: "plus.circle.fill").font(.title3).foregroundColor(blue)
                }
                .accessibilityLabel("New chat")
            }
            if entry.sessions.isEmpty {
                Text("Start a conversation")
                    .font(.caption)
                    .foregroundColor(.secondary)
                Spacer(minLength: 0)
            } else {
                ForEach(Array(entry.sessions.prefix(entry.sessions.count > 2 ? 3 : 2))) { session in
                    Link(destination: URL(string: "minis://sessions/\(session.id.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? session.id)")!) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(session.title.isEmpty ? "New chat" : session.title)
                                .font(.subheadline.weight(.semibold))
                                .lineLimit(1)
                                .foregroundColor(.primary)
                            if !session.preview.isEmpty {
                                Text(session.preview).font(.caption2).lineLimit(1).foregroundColor(.secondary)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .buttonStyle(.plain)
                }
                Spacer(minLength: 0)
            }
            if entry.sessions.count < 2 {
                Link(destination: URL(string: "minis://settings/usage")!) {
                    Label("Usage", systemImage: "chart.bar.fill").font(.caption2).foregroundColor(blue)
                }
            }
        }
        .padding()
        .privacySensitive()
        .homeWidgetBackground()
        .widgetURL(URL(string: "minis://chat")!)
    }
}

struct AgentUsageHomeWidget: Widget {
    let kind = "AgentUsageHomeWidget"
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: kind, provider: HomeWidgetProvider()) { entry in
            UsageHomeView(usage: entry.usage)
        }
        .configurationDisplayName("Minis Usage")
        .description("See the latest shared context-window usage.")
        .supportedFamilies([.systemSmall, .systemMedium])
    }
}

private struct UsageHomeView: View {
    let usage: WidgetUsageSnapshot?
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Link(destination: URL(string: "minis://settings/usage")!) {
                Label("Context usage", systemImage: "chart.bar.fill")
                    .font(.headline).foregroundColor(.primary)
            }
            if let usage, usage.windowTokens > 0 {
                ProgressView(value: usage.fraction)
                    .tint(usage.fraction >= 0.85 ? .orange : .accentColor)
                HStack(alignment: .firstTextBaseline) {
                    Text("\(usage.usedTokens.formatted()) / \(usage.windowTokens.formatted()) tokens")
                        .font(.caption.monospacedDigit()).lineLimit(1).minimumScaleFactor(0.75)
                    Spacer(minLength: 0)
                }
                if !usage.modelName.isEmpty {
                    Text(usage.modelName).font(.caption2).foregroundColor(.secondary).lineLimit(1)
                }
            } else {
                Text("Open a chat to update usage.")
                    .font(.caption).foregroundColor(.secondary)
            }
            Spacer(minLength: 0)
        }
        .padding()
        .privacySensitive()
        .homeWidgetBackground()
        .widgetURL(URL(string: "minis://settings/usage")!)
    }
}

struct AgentTodosHomeWidget: Widget {
    let kind = "AgentTodosHomeWidget"
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: kind, provider: HomeWidgetProvider()) { entry in
            TodosHomeView(todos: entry.todos)
        }
        .configurationDisplayName("Minis To-dos")
        .description("Check off tasks captured from chat messages.")
        .supportedFamilies([.systemSmall, .systemMedium, .systemLarge])
    }
}

private struct TodosHomeView: View {
    let todos: [WidgetTodo]
    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack {
                Label("To-dos", systemImage: "checklist").font(.headline)
                Spacer()
                Text("\(todos.count)").font(.caption.monospacedDigit()).foregroundColor(.secondary)
            }
            if todos.isEmpty {
                Text("Add a task from a chat message.").font(.caption).foregroundColor(.secondary)
                Spacer(minLength: 0)
            } else {
                ForEach(Array(todos.prefix(3))) { todo in
                    TodoWidgetRow(todo: todo)
                }
                Spacer(minLength: 0)
            }
        }
        .padding()
        .privacySensitive()
        .homeWidgetBackground()
        .widgetURL(URL(string: "minis://todo")!)
    }
}

private struct TodoWidgetRow: View {
    let todo: WidgetTodo
    var body: some View {
        HStack(alignment: .top, spacing: 7) {
            if #available(iOSApplicationExtension 17.0, *), canUseTodoIntent {
                intentButton
            } else {
                Link(destination: WidgetHomeDataStore.todoCheckURL(id: todo.id)) {
                    Image(systemName: "circle").foregroundColor(.accentColor)
                }
                .accessibilityLabel("Complete \(todo.title)")
            }
            Text(todo.title).font(.caption).lineLimit(2).foregroundColor(.primary)
            Spacer(minLength: 0)
        }
    }

    private var canUseTodoIntent: Bool {
        #if canImport(AppIntents)
        true
        #else
        false
        #endif
    }

    @ViewBuilder
    private var intentButton: some View {
        #if canImport(AppIntents)
        if #available(iOSApplicationExtension 17.0, *) {
            Button(intent: WidgetTodoToggleIntent(todoID: todo.id)) {
                Image(systemName: "circle").foregroundColor(.accentColor)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Complete \(todo.title)")
        } else {
            Link(destination: WidgetHomeDataStore.todoCheckURL(id: todo.id)) {
                Image(systemName: "circle").foregroundColor(.accentColor)
            }
        }
        #else
        Link(destination: WidgetHomeDataStore.todoCheckURL(id: todo.id)) {
            Image(systemName: "circle").foregroundColor(.accentColor)
        }
        #endif
    }
}

/// Only the widget extension references AppIntents. The app target and its
/// iOS 15 startup binary do not import or link this type.
#if canImport(AppIntents)
@available(iOSApplicationExtension 17.0, *)
struct WidgetTodoToggleIntent: AppIntent {
    static var title: LocalizedStringResource = "Toggle To-do"
    static var description = IntentDescription("Mark a Minis to-do as complete or active.")
    @Parameter(title: "To-do ID") var todoID: String

    init() { todoID = "" }
    init(todoID: String) { self.todoID = todoID }

    func perform() async throws -> some IntentResult {
        _ = WidgetHomeDataStore.completeTodo(id: todoID)
        return .result()
    }
}
#endif

private extension View {
    @ViewBuilder func homeWidgetBackground() -> some View {
        if #available(iOSApplicationExtension 17.0, *) {
            self.containerBackground(for: .widget) { Color(uiColor: .systemBackground) }
        } else { self }
    }
}
