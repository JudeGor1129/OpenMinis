#!/usr/bin/env python3
"""Check user_ask source contracts, run production Swift state tests and type-check the iOS 15 presenter/delegate."""
import argparse
import json
import shutil
import subprocess
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
IOS = ROOT / 'src/ios'


def check(ok, label):
    if not ok:
        raise SystemExit('FAIL: ' + label)
    print('PASS: ' + label, flush=True)


def phase(text, start, end):
    return text.split(start, 1)[1].split(end, 1)[0]


def keyboard_contract_errors(ui):
    """Source-level focus contracts; these do not simulate or device-test UIKit."""
    errors = []

    def require(ok, label):
        if not ok:
            errors.append(label)

    cover = phase(ui, '    func setPrivacyHidden(', '    override func traitCollectionDidChange(')
    suspend = phase(ui, '    private func suspendForPrivacy(', '    private func dismissResolved(')
    publication = phase(ui, 'SessionLockStore.shared.objectWillChange.sink', '}.store(in: &subscriptions)')
    resign = phase(ui, '@objc private func resign()', '@objc private func active()')
    refresh = phase(ui, '    private func refresh()', '    private func perform(')
    render = phase(ui, '    func render(', '    private func applyAppearance()')
    change = phase(ui, '    func textViewDidChange(', '    func textViewDidBeginEditing(')
    layout = phase(ui, '    override func viewDidLayoutSubviews()', '    override func viewDidDisappear(')
    tick = phase(ui, 'timer = Timer(', '        if let timer')
    require(all(x in publication for x in ('setPrivacyHidden(true)', 'DispatchQueue.main.async', 'self?.refresh()'))
            and publication.index('setPrivacyHidden(true)') < publication.index('DispatchQueue.main.async'),
            'lock publications still cover synchronously and recheck landed state')
    require(all(x in cover for x in ('loadViewIfNeeded()', 'privacyCover.isHidden = !hidden',
            'content.accessibilityElementsHidden = hidden', 'footer.accessibilityElementsHidden = hidden',
            'cancelButton.isEnabled = !hidden', 'footer.isUserInteractionEnabled = !hidden')),
            'pending privacy cover still conceals and blocks controls/accessibility')
    require(not any(x in cover + publication for x in ('endEditing(', 'resignFirstResponder(', 'dismiss(')),
            'draft/defaults publications cannot end editing or dismiss the sheet')
    end = 'sheet.view.endEditing(true)'
    transition = 'guard !presenting, !dismissing, sheet.presentingViewController != nil'
    require(all(x in suspend for x in ('sheet.setPrivacyHidden(true)', end, transition)) and
            suspend.index('sheet.setPrivacyHidden(true)') < suspend.index(end) < suspend.index('guard !presenting'),
            'actual privacy suspension ends editing even during presentation/dismissal')
    require('sheet.isSuspendingForPrivacy = true' in suspend and
            'sheet.dismiss(animated: false)' in suspend,
            'actual privacy suspension retains non-cancelling dismissal')
    require('controller?.setPrivacyHidden(true)' in resign and 'suspendForPrivacy()' in resign,
            'willResignActive still conceals and releases the keyboard before snapshotting')
    require('guard canInteract(ask) else { suspendForPrivacy(); return }' in refresh and
            'if sheet.presentingViewController != nil { sheet.setPrivacyHidden(false); return }' in refresh,
            'refresh suspends blocked asks but does not re-present an already visible sheet')
    require(ui.count('endEditing(') == 1 and 'becomeFirstResponder(' not in ui and
            'resignFirstResponder(' not in ui,
            'no refresh/timer/delegate focus churn or automatic focus-regrab loop')
    require('if changedQuestion || (!answerView.isFirstResponder && answerView.text != text)' in render and
            'ask.answers[index] = a' in change and 'onAction?(.answer(index, a))' in change,
            'same-question publications preserve selection/marked text and still persist drafts')
    require('!expandedForContent' in layout and 'expandedForContent = true' in layout and
            'expandedForContent = false' not in layout and 'self?.refresh()' in tick and
            not any(x in tick for x in ('present(', 'selectedDetentIdentifier', 'setPrivacyHidden(')),
            'layout expansion stays one-shot and timer ticks use the existing live refresh gate')
    require('formScroll.keyboardDismissMode = .interactive' in ui,
            'user-driven interactive keyboard dismissal remains enabled')
    return errors


def check_keyboard_regressions(ui, center, core, lock_store):
    # Trace the *production* chain that caused the bug, not a hypothetical
    # UIKit keyboard notification: key -> answer -> persist -> defaults -> lock.
    change = phase(ui, '    func textViewDidChange(', '    func textViewDidBeginEditing(')
    action = phase(ui, '    private func perform(', '    private func present(')
    update = phase(center, '    func updateAnswer(', '    func noteInteraction(')
    mutate = phase(center, '    private func mutate(', '    // MARK: - Notifications')
    store = phase(core, 'struct UserAskRecordStore', '// MARK: - Prompt text')
    check('onAction?(.answer(index, a))' in change and
          'center.updateAnswer(requestId: requestId, index: index, answer)' in action and
          'mutate(requestId)' in update and 'ask.setAnswer(answer, at: index)' in update and
          all(x in mutate for x in ('asks[requestId] = ask', 'persist(r)', 'store.save(r)')) and
          all(x in store for x in ('UserDefaults = .standard', 'write(map)', 'defaults.set(data, forKey: Self.key)')) and
          'UserDefaults.didChangeNotification' in lock_store and 'object: defaults' in lock_store,
          'draft still persists through the real defaults store')
    observer = phase(lock_store, 'defaultsObserver = NotificationCenter.default.addObserver(', '    deinit')
    steps = ['let next = Preferences(self.defaults)', 'guard next != self.observedPreferences else { return }',
             'self.observedPreferences = next', 'self.objectWillChange.send()']
    check(all(x in observer for x in steps) and list(map(observer.index, steps)) == sorted(map(observer.index, steps)),
          'draft and unrelated defaults writes cannot broadcast a privacy transition')
    check(not keyboard_contract_errors(ui), 'keyboard/privacy source contracts')
    mutants = (
        ('original bug: cover ends editing', '        footer.isUserInteractionEnabled = !hidden',
         '        footer.isUserInteractionEnabled = !hidden\n        if hidden { view.endEditing(true) }'),
        ('privacy cover removed', '        privacyCover.isHidden = !hidden', ''),
        ('privacy suspension no longer releases keyboard', '        sheet.view.endEditing(true)', ''),
        ('privacy release skipped during transitions', '        sheet.view.endEditing(true)',
         '        guard !presenting, !dismissing else { return }\n        sheet.view.endEditing(true)'),
        ('background resignation bypassed', '        suspendForPrivacy()\n    }\n    @objc private func active()',
         '    }\n    @objc private func active()'),
        ('live lock gate bypassed', 'guard canInteract(ask) else { suspendForPrivacy(); return }', ''),
        ('already-presented sheet presented again',
         'if sheet.presentingViewController != nil { sheet.setPrivacyHidden(false); return }', ''),
        ('active IME overwritten on publication',
         'if changedQuestion || (!answerView.isFirstResponder && answerView.text != text)', 'if true'),
        ('timer forcibly reacquires focus', 'Task { @MainActor in self?.refresh() }',
         'Task { @MainActor in self?.refresh(); self?.controller?.view.becomeFirstResponder() }'),
        ('layout re-expands on every pass', 'guard !expandedForContent, view.window != nil',
         'guard view.window != nil'),
        ('reasonable keyboard dismissal disabled', 'formScroll.keyboardDismissMode = .interactive',
         'formScroll.keyboardDismissMode = .none'),
    )
    for label, old, new in mutants:
        check(ui.count(old) == 1 and bool(keyboard_contract_errors(ui.replace(old, new, 1))),
              'keyboard negative fixture rejects ' + label)
    print('NOTE: keyboard regressions above are source contracts/mutation checks, not UIKit runtime tests.')


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--require-swift', action='store_true')
    args = parser.parse_args()
    core = IOS / 'Agent/Chat/UserAskCore.swift'
    settings = IOS / 'Agent/Chat/UserAskSettings.swift'
    presenter = IOS / 'Views/Settings/UserQuestionPresenter.swift'
    ui = presenter.read_text()
    vm = (IOS / 'Agent/Chat/AIChatViewModel+UserAsk.swift').read_text()
    center = (IOS / 'Agent/Chat/UserAskCenter.swift').read_text()
    route = (IOS / 'Agent/Intents/SendPromptIntent.swift').read_text()
    pipe = (IOS / 'Agent/Chat/AIChatViewModel+ConcurrentTools.swift').read_text()
    card = (IOS / 'Views/Chat/AssistantBlockView.swift').read_text()
    project = (IOS / 'Minis.xcodeproj/project.pbxproj').read_text()
    check_keyboard_regressions(ui, center, core.read_text(),
                              (IOS / 'Agent/Session/SessionLockStore.swift').read_text())

    check('case "user_ask":' in pipe and 'await executeUserAsk(' in pipe and
          '"questions": AgentToolParam(type: .array' in vm and
          'sessionId: sessionId, toolCallId: toolUseId' in vm and
          'await UserAskCenter.shared.wait(requestId:' in vm, 'structured tool and originating session')
    driver = (IOS / 'Agent/Chat/AIChatViewModel.swift').read_text()
    run = phase(driver, '    private func runAgentLoopCore(', '// REPRO-DIAG')
    loop = phase(driver, 'loopLabel: while turnCount < turnCap', 'let preparationStarted = PerfProbe.pipelineTick()')
    dispatch = phase(pipe, '        case "user_ask":', '        case "shell_execute":')
    execute = phase(vm, '    func executeUserAsk(', '    private func rejectUserAsk(')
    check(run.count('userAskValidationFailures = 0') == 2 and
          'tools.removeAll { $0.name == UserAskTool.name }' in loop and
          'if userAskValidationExhausted' in loop and
          execute.index('guard !userAskValidationExhausted') < execute.index('UserAskParser.parse(args ?? [:])') <
          execute.index('userAskValidationFailures += 1') < execute.index('let record = UserAskRecord') and
          'argsJson.data(using: .utf8).flatMap' in dispatch and 'await executeUserAsk(args: args,' in dispatch,
          'invalid JSON and invalid questions share a run-local cap; exhausted calls never create pending asks')

    check('withTaskCancellationHandler' in center and 'reason: .stopped' in center and
          'reason: .supersededByUserMessage' in vm, 'stop and new message resolve waiting tools')
    lock = phase(ui, 'private func canInteract', 'private func host')
    check(all(x in lock for x in ('applicationState == .active', '!lock.appIsLocked',
          '!lock.showPrivacyScreen', '!lock.isVisuallyLocked(ask.sessionId)',
          'ask.state == .pending', '!ask.isExpired(at: Date())')), 'app/session lock, foreground and expiry gates')
    for method, next_method in (('perform', 'present'), ('present', 'suspendForPrivacy')):
        check('canInteract(ask)' in phase(ui, 'private func '+method+'(', 'private func '+next_method+'('), method+' checks the live ask gate')
    check(all(x in ui for x in ('UIApplication.willResignActiveNotification', 'setPrivacyHidden(true)',
          'sheet.isSuspendingForPrivacy = true', 'isSuspendingForPrivacy != true')),
          'privacy cover and suspension are not cancellation')
    check('UserAskCenter.shared.' not in phase(card, 'private func userAskCard', 'private var textBlockView'),
          'inline card cannot bypass the answer gate')
    check(all(x in ui for x in ('sheet.detents = [.medium(), .large()]', 'isModalInPresentation = true',
          'questionLabel.numberOfLines = 0', 'questionLabel.textAlignment = .left', 'UITextView()',
          'view.keyboardLayoutGuide.topAnchor', 'formScroll.contentLayoutGuide',
          'adjustsFontForContentSizeCategory = true', '.resolvedColor(with: traitCollection)')),
          'iOS 15 sheet, multiline layout, keyboard and dynamic appearance')
    notice = phase(center, 'private func postNotification', 'static func notificationBody')
    check(all(x in notice for x in ('A user interaction needs your reply. Tap to return to Minis.',
          'applicationState == .background', 'BackgroundKeepAliveManager.shared.backgroundNotificationsEnabled',
          'notificationInFlight.insert', 'try await center.add(request)',
          'removePendingNotificationRequests', 'removeDeliveredNotifications')) and
          not any(x in notice for x in ('content.categoryIdentifier', 'content.badge', 'ask.sessionTitle', 'ask.questions')),
          'neutral reminder, settings gate, deduplication and late delivery cleanup')
    reply = phase(route, 'if let questionId = userInfo', '        if let sessionId = userInfo')
    check(reply.index('guard response.actionIdentifier == UNNotificationDefaultActionIdentifier') <
          reply.index('handleNotificationTap(questionId)') and
          all(x not in center+reply for x in ('handleNotificationResponse', 'UNTextInputNotificationResponse')) and
          all(x in route for x in ('completionHandler([])', 'completionHandler([.banner, .sound])')),
          'tap-only routing and selective foreground suppression')
    check('settings.authorizationStatus == .notDetermined' in ui and
          'guard permissionTask == nil, UIApplication.shared.applicationState == .active' in ui,
          'notification permission requested only from active app')
    for file in (core.name, settings.name, presenter.name, 'UserAskSettingsView.swift'):
        check(project.count(file+' in Sources') == 2, file+' in application target')
    strings = json.loads((IOS / 'Localizable.xcstrings').read_text())['strings']
    for key in ('Your response', 'Send answer', 'Minis is waiting for your answer',
                'A user interaction needs your reply. Tap to return to Minis.'):
        check({'zh-Hans', 'zh-Hant'} <= strings[key].get('localizations', {}).keys(), 'localized '+key)

    swift = shutil.which('swiftc')
    if not swift:
        print('UNAVAILABLE: swiftc; Swift tests and UIKit iOS 15 type-check not executed.')
        return int(args.require_swift)
    with tempfile.TemporaryDirectory(prefix='minis-user-ask-') as temp:
        t = Path(temp)
        tests = IOS / 'MinisTests/Standalone/UserAsk115Cases.swift'
        (t / 'main.swift').write_text(tests.read_text() + '\n' + tests.with_name('UserAskSkip117Cases.swift').read_text())
        subprocess.run([swift, str(core), str(settings), str(t/'main.swift'), '-o', str(t/'test')], check=True, timeout=120)
        subprocess.run([str(t/'test')], check=True, timeout=30)
        xcrun = shutil.which('xcrun')
        if not xcrun:
            print('UNAVAILABLE: xcrun; UIKit iOS 15 type-check not executed.')
            return int(args.require_swift)
        # Run the actual defaults observer and Combine publisher. Only the hardware
        # biometric capability is stubbed; the suite never touches user settings.
        lock_source = (IOS / 'Agent/Session/SessionLockStore.swift').read_text().split('/// Thin LAContext wrapper.', 1)[0]
        (t/'LockProbe.swift').write_text(lock_source + '''
enum BiometricAuth { static let isAvailable = true }
// Never write the real shared widget container from a standalone test.
enum WidgetHomeDataStore { static func clearChatSnapshot() {} }
enum WidgetHomeDataStore { static func clearChatSnapshot() {} }
@main enum LockProbe {
    @MainActor static func main() { SessionLockStore.checkDraftNotifications() }
}
extension SessionLockStore {
    static func checkDraftNotifications() {
        let name = "minis.lock-probe." + UUID().uuidString
        let d = UserDefaults(suiteName: name)!
        defer { d.removePersistentDomain(forName: name) }
        let lock = SessionLockStore(defaults: d)
        var events = 0
        let subscription = lock.objectWillChange.sink { events += 1 }
        func notify() { NotificationCenter.default.post(name: UserDefaults.didChangeNotification, object: d) }
        withExtendedLifetime(subscription) {
            for i in 0..<100 { d.set(i, forKey: "synthetic-answer"); notify() }
            precondition(events == 0, "draft writes must never trigger the sheet cover")
            let prefs: [(String, Any)] = [(SessionLockDefaultsKey.enabled, true), (SessionLockDefaultsKey.idleSeconds, 60),
                                         (SessionLockDefaultsKey.appLockEnabled, true), (SessionLockDefaultsKey.appLockIdleSeconds, 30)]
            for (key, value) in prefs {
                let before = events
                d.set(value, forKey: key); notify(); notify()
                precondition(events == before + 1, "changed preference not delivered exactly once")
            }
            var before = events
            lock.lock("sample"); precondition(events > before && lock.isVisuallyLocked("sample"))
            before = events; lock.noteUnlock("sample"); precondition(events > before && !lock.isVisuallyLocked("sample"))
            before = events; lock.showPrivacyScreen = true; precondition(events > before)
        }
        print("PASS: 100 draft notifications suppressed; real preferences, session lock/unlock and privacy cover still publish")
    }
}
''')
        subprocess.run([swift, '-swift-version', '5', '-parse-as-library', str(t/'LockProbe.swift'), '-o', str(t/'lock-probe')], check=True, timeout=120)
        subprocess.run([str(t/'lock-probe')], check=True, timeout=30)
        support = '''import UIKit
import Combine
import UserNotifications
func AppLocalized(_ key: String.LocalizationValue) -> String { "" }
@MainActor final class SessionLockStore: ObservableObject {
 static let shared = SessionLockStore()
 @Published var appIsLocked = false
 @Published var showPrivacyScreen = false
 func isVisuallyLocked(_ id: String) -> Bool { false }
}
@MainActor final class BackgroundKeepAliveManager {
 static let shared = BackgroundKeepAliveManager()
 var backgroundNotificationsEnabled = true
}
@MainActor final class UserAskCenter: ObservableObject {
 static let shared = UserAskCenter()
 @Published var asks: [String: PendingAsk] = [:]
 func updateAnswer(requestId: String, index: Int, _ answer: UserAskAnswer) {}
 func submitQuestion(requestId: String, index: Int) {}
 func skipQuestion(requestId: String, index: Int) {}
 func confirm(requestId: String, index: Int, choice: UserAskConfirmChoice, note: String?) {}
 func goTo(requestId: String, index: Int) {}
 func dismiss(requestId: String, reason: UserAskDismissReason) {}
}
extension Notification.Name {
 static let openSessionFromIntent = Notification.Name("openSessionFromIntent")
 static let openHelperSheet = Notification.Name("openHelperSheet")
}
'''
        delegate = '@MainActor\nfinal class NotificationNavigationStore'
        (t/'Support.swift').write_text(support + delegate + route.split(delegate, 1)[1])
        sdk = subprocess.check_output([xcrun, '--sdk', 'iphoneos', '--show-sdk-path'], text=True).strip()
        subprocess.run([xcrun, '--sdk', 'iphoneos', 'swiftc', '-typecheck', '-target', 'arm64-apple-ios15.0',
                        '-sdk', sdk, str(core), str(settings), str(presenter), str(t/'Support.swift')], check=True, timeout=120)
        print('PASS: production UIKit presenter/delegate type-check for iOS 15, with app seams stubbed.')
    print('NOTE: notification delivery, keyboard, accessibility and rendering are not device-tested.')
    return 0


if __name__ == '__main__':
    raise SystemExit(main())
