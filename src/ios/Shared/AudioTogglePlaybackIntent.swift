import Foundation

#if canImport(AppIntents) && canImport(ActivityKit)
import AppIntents
import ActivityKit

/// [T-ios-live-activity-audio-toggle] Live Activity button intent that toggles
/// play/pause on the app's global audio (TTS reply narration or attachment
/// playback) WITHOUT opening the app. Requires iOS 17+ (`Button(intent:)` in a
/// Live Activity). On iOS 16.x the widget shows status only and never references
/// this type, so gating it behind `@available(iOS 17.0, *)` keeps the 16 path
/// compiling.
@available(iOS 17.0, *)
struct AudioTogglePlaybackIntent: LiveActivityIntent {
    static var title: LocalizedStringResource = "Play or Pause Narration"
    static var description = IntentDescription("Toggles play/pause on Minis audio narration from the Live Activity.")
    /// Never bring the app to the foreground — the whole point is to control
    /// playback from the Lock Screen / Dynamic Island in place.
    static var openAppWhenRun = false

    func perform() async throws -> some IntentResult {
        // Post an App-Group-scoped Darwin notification. The main app process
        // (kept alive by audio playback in the background) observes it and calls
        // VoiceOutputState.shared.togglePause(). We deliberately avoid referencing
        // main-app types here so this compiles inside the widget extension too.
        let center = CFNotificationCenterGetDarwinNotifyCenter()
        CFNotificationCenterPostNotification(
            center,
            CFNotificationName(AudioTogglePlaybackBridge.darwinNotificationName as CFString),
            nil, nil, true
        )
        return .result()
    }
}
#endif
