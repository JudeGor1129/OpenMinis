import Foundation

/// [T-ios-live-activity-audio-toggle] Shared constants for the Live Activity
/// audio play/pause control's cross-process handoff. Compiled into BOTH the main
/// app and the AgentWidget extension so the widget can request a toggle and the
/// app can service it.
///
/// The Live Activity button intent (`AudioTogglePlaybackIntent`) does NOT touch
/// the read-aloud engine directly — `VoiceOutputState` lives only in the main app
/// and is invisible to the widget compilation unit. Instead the intent posts a
/// Darwin notification (a lightweight, App-Group-scoped cross-process signal).
/// The main app observes it (in `VoiceOutputState`) and calls
/// `VoiceOutputState.shared.togglePause()`, which routes to the active System
/// TTS controller or the cloud VoiceOutputPlayer.
///
/// A `LiveActivityIntent`'s `perform()` runs in the app's process — iOS launches
/// the app in the background to service it when tapped from the Lock Screen /
/// Dynamic Island — so the Darwin notification is delivered to a live app process
/// and the toggle takes effect immediately without opening the app to foreground.
enum AudioTogglePlaybackBridge {
    /// Darwin notification name the widget posts and the app observes.
    static let darwinNotificationName = "com.openminis.app.liveActivity.audioToggle"
}
