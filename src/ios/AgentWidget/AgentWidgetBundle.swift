import SwiftUI
import WidgetKit

@main
struct AgentWidgetBundle: WidgetBundle {
    var body: some Widget {
        AgentSessionsHomeWidget()
        AgentUsageHomeWidget()
        AgentTodosHomeWidget()
        #if canImport(ActivityKit)
        if #available(iOSApplicationExtension 16.2, *) {
            AgentLiveActivityWidget()
        }
        #endif
    }
}
