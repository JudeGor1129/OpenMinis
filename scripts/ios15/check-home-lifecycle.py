#!/usr/bin/env python3
"""Source contracts + extracted Swift data tests, NOT UI/framerate tests."""
import argparse, shutil, subprocess, tempfile
from pathlib import Path
ROOT = Path(__file__).resolve().parents[2]
p = argparse.ArgumentParser(); p.add_argument('--require-swift', action='store_true'); args = p.parse_args()
legacy = (ROOT/'src/ios/Views/LegacyContentView.swift').read_text()
app = (ROOT/'src/ios/MinisApp.swift').read_text()
bka = (ROOT/'src/ios/Agent/Background/BackgroundKeepAliveManager.swift').read_text()
def check(ok, label):
    assert ok, label
    print('PASS:', label, flush=True)
def function(text, signature):
    start=text.index(signature); opening=text.index('{',start); depth=0
    for i in range(opening,len(text)):
        if text[i]=='{': depth+=1
        elif text[i]=='}':
            depth-=1
            if depth==0: return text[start:i+1]
    raise AssertionError('Unterminated function: '+signature)
home=legacy.split('private struct LegacyContentView: View {',1)[1].split('\nprivate struct ',1)[0]
observer=app.split('.onChange(of: scenePhase) { newPhase in',1)[1].split('// MARK: - Lifecycle Logging',1)[0]
queued=observer.index('DispatchQueue.main.async {')
check('Button { creatingGroup = true } label:' in home and '.accessibilityLabel(Text("新建分组"))' in home,
      'new group has a visible standalone tap target')
check('.buttonStyle(.plain)' in home and '.sheet(isPresented: $creatingGroup' in home,
      'create control avoids automatic List button routing and reuses the existing sheet')
check('.contextMenu' not in legacy, 'iOS 15 home keeps tap actions without row context menu recognizers')
row = function(legacy, 'private struct LegacySessionRow:')
navigation = function(row, '@ViewBuilder private var navigationControl:')
check('NavigationLink(isActive: $chatLinkActive) {' in navigation and 'else if let onOpen' in navigation and 'if selectionMode' in navigation,
      'primary row keeps separate navigation, sheet opening and explicit selection paths')
check('MinisToolbarMenuTrigger(' not in navigation and 'MinisToolbarMenuTrigger(' in row
      and 'accessibilityTitle: AppLocalized("More")' in row,
      'row actions use a sibling UIKit tap target, not a nested link-label button')
chrome = (ROOT/'src/ios/Shared/MinisNavigationContainer.swift').read_text()
check('contextID: session.id' in row and 'self.contextID == expectedID' in chrome
      and 'context.coordinator.contextID = contextID' in chrome,
      'menu action refuses a reused row with a different session identity')
actions = function(row, 'private var actionItems:')
for label in ('Export','Edit Title & Category','Regenerate Title','Duplicate Session','Move to Group','Select','Report Content','Delete'):
    check(f'AppLocalized("{label}")' in actions, 'tap menu retains '+label)
check('toggleSessionPin(session.id)' in actions and 'session.isPinned ? "Unpin" : "Pin"' in actions,
      'pin toggle uses the original store action')
check('attributes: [.destructive]) { confirmingDelete = true }' in actions and '.alert("Delete Conversation?"' in row
      and 'Button("Cancel", role: .cancel)' in row,
      'delete action still requires the original confirmation')
check(actions.count('guard !busy else { return }') == 2 and actions.count('attributes: busy ? [.disabled] : []') == 2,
      'duplicate and regenerate keep disabled state and recheck busy when invoked')
check('所有会话都已归入分组；展开分组即可查看。' not in home,'redundant all-filed explanation removed')
entries = function(legacy,'private struct LegacySessionListEntry:')
snapshot = function(legacy,'private struct LegacySessionListSnapshot:')
member_rows = function(home,'ForEach(members) { entry in')
check('var id: String { session.id }' in entries and 'if let' not in member_rows
      and member_rows.count('LegacySessionRow(') == 1 and 'entry: entry' in member_rows,
      'grouped List has exactly one row per stable session ID')
check('selectionMode: $selectionMode' in member_rows and 'selectedSessions: $selectedSessions' in member_rows
      and '@State private var selectionMode = false' in home and 'if selectionMode' in navigation
      and 'Button("Done") { selectionMode = false; selectedSessions.removeAll() }' in home,
      'grouped row opens by default; only explicit Select changes it and Done restores navigation')
detail = function(legacy, 'private struct LegacyGroupDetailView:')
selection_toolbar = function(detail, '.toolbar {')
check(selection_toolbar.index('ToolbarItem(') < selection_toolbar.index('if selectionMode'),
      'group selection condition stays inside ToolbarItem for iOS 15')
check('Button("Done") { selectionMode = false; selected.removeAll() }' in selection_toolbar,
      'group detail Done exits selection and clears selected rows')
check('memberCount: sessionRows.grouped[folder.id]?.count ?? 0' in home,'collapsed group counts retained')
badge = legacy.split('private struct LegacySessionActivityBadge:', 1)[1].split('// A two-line list subtitle', 1)[0]
check('LegacySessionActivitySnapshot' not in home and 'showsActivity: true' in home,
      'home does not observe whole activity sets')
check(badge.count('.map { $0.contains(id) }') == 2 and badge.count('.removeDuplicates()') == 3,
      'activity publishes only changed status for the matching badge')
check('LegacySessionActivityBadge(sessionID: session.id' in legacy and 'if status != next { status = next }' in badge,
      'unrelated activity does not write row state')
refresh = function(home, 'private func reloadSessions(')
update_rows = function(refresh, 'if sessionRows != nextRows {')
check('let nextRows = LegacySessionListSnapshot(sessions: allSessions)' in refresh
      and 'sessionRows = nextRows' in update_rows
      and 'refreshWindow(nextRows)' in update_rows,
      'changed previews refresh both grouped and ungrouped rows without republishing no-ops')
session_events = function(home, 'private var sessionPreviewEvents:')
check('.publisher(for: .sessionDidUpdate)' in session_events
      and '.publisher(for: .sessionDidCreate)' in session_events
      and '.throttle(for: .seconds(1), scheduler: RunLoop.main, latest: true)' in session_events
      and 'reloadSessions(.rows)' in session_events
      and 'guard isHomeListVisible else' in refresh
      and 'SessionRefreshScheduler.decide(' in refresh
      and 'guard !sessionReloadInFlight else' in refresh
      and 'reloadSessions(pending)' in refresh,
      'message writes refresh visible home with a bounded trailing refresh')
store = (ROOT/'src/ios/Agent/Chat/ChatStore.swift').read_text()
message_rewrite = function(store, 'func updateMessageParts(')
check(message_rewrite.index('guard changed else')
      < message_rewrite.index('recomputeStoredPreview(sessionId: sid)')
      < message_rewrite.index('.post(name: .sessionDidUpdate, object: sid)'),
      'message rewrites notify home after saving the updated preview')
check('self.preview = legacySessionListPreview(session.lastMessage)' in entries
      and 'if let preview = entry.preview' in legacy,
      'bounded display preview is prepared before composing a row')
chat = (ROOT/'src/ios/Views/Chat/AIChatView.swift').read_text()
back_link = function(chrome, 'struct MinisChatBackLink {')
check('MinisChatBackLink(isActive: $chatLinkActive, routeID: session.id)' in navigation and
      'AIChatView(sessionId: sessionID, legacyBackLink: backLink)' in legacy,
      'row back control deactivates the same navigation link that pushed it')
for active_key, identity_key in [('showingDraft', 'draftID'), ('showingSession', 'openedSessionID')]:
    check(f'isActive: ${active_key}, routeID: {identity_key}, currentID: ${identity_key}' in home and
          f'isActive: ${active_key},\n' in home, f'{active_key} uses its own link and live route identity')
check('if let legacyBackLink { legacyBackLink.close() }' in chat and 'else { dismiss() }' in chat and
      'backLinkRouteID: legacyBackLink?.routeID' in chat, 'route changes refresh the back action; modern stack keeps native dismissal')
wrapper = function(chat,'private final class CachedViewModel:')
visibility = function(wrapper,'func setLegacyViewVisible(')
check('if #available(iOS 16.0, *) { return }' in visibility
      and 'if #available(iOS 16.0, *)' in function(wrapper,'init(sessionId:'),
      'visible-only forwarding is scoped to iOS 15')
check('guard cancellable == nil else { return }' in visibility
      and 'observeModel()' in visibility and 'objectWillChange.send()' in visibility
      and 'cancellable?.cancel()' in visibility and 'cancellable = nil' in visibility,
      'legacy chat cancels its root observer and republishes on re-entry')
def check_chat_visibility(source):
    import re
    for event, visible in [('onAppear', 'true'), ('onDisappear', 'false')]:
        marker = f'cached.setLegacyViewVisible({visible})'
        handlers = [function(source[match.start():], '.' + event + ' {')
                    for match in re.finditer(r'\.' + event + r'\s*\{', source)]
        assert source.count(marker) == 1
        assert sum(marker in handler for handler in handlers) == 1
check_chat_visibility(chat)
for marker in ('cached.setLegacyViewVisible(true)', 'cached.setLegacyViewVisible(false)'):
    try:
        check_chat_visibility(chat.replace(marker, '// removed visibility callback'))
    except AssertionError:
        continue
    raise AssertionError('Missing lifecycle callback was accepted: ' + marker)
check(True, 'legacy chat observation follows the destination lifecycle; both removal regressions rejected')
model = (ROOT/'src/ios/Agent/Chat/AIChatViewModel.swift').read_text()
check('processingRunGeneration &+= 1' in function(model, 'if isProcessing && !oldValue {')
      and 'legacyEntryRunGeneration = vm.processingRunGeneration' in visibility
      and 'legacyEntryRunGeneration = nil' in visibility
      and 'pinsReplyStart: cached.legacyPinsReplyStart' in chat
      and 'replyID: pinsReplyStart && inputs.processing' in chat
      and 'lhs.pinsReplyStart == rhs.pinsReplyStart' in chat,
      'entry captures the run before assistant rows exist and gates the legacy reply pin')
for call in ('showPrivacyScreen = true','clearAllUnlocks()','noteAppBackgrounded()'):
    check(observer.index(call)<queued,'privacy precedes deferred maintenance: '+call)
check('handleScenePhaseChange(newPhase)' in observer[queued:],'maintenance queued outside observer')
check('guard scenePhase == phase else { return }' in app,'stale inactive/background callbacks are discarded')
check(app.count('guard scenePhase == .active else { return }')>=3,'foreground work revalidates after suspension')
active=bka.split('NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)',1)[1].split('.store(in: &cancellables)',1)[0]
check('DispatchQueue.main.async { [weak self] in' in active and 'UIApplication.shared.applicationState == .active' in active,'stale active notification cannot clean up new keep-alive')
check('[LifecycleTiming]' in app and 'elapsed >= 0.1' in app,'conditional slow lifecycle timing exists')

# Compare the legacy consumer with the actual request enum / router, not a
# hand-picked subset that could silently fall back for a new target.
def check_settings_links(source):
    import re
    coordinator = (ROOT/'src/ios/Shared/DeepLinkCoordinator.swift').read_text()
    targets = function(coordinator, 'enum SettingsDeepLinkTarget:')
    destination = function(source, 'private func destination(_ route: LegacySettingsRoute)')
    route = function(source, 'private func resumePendingSettings()')
    expected = set(re.findall(r'^\s+case (\w+)', targets, re.M))
    actual = set(re.findall(r'^\s+case \.(\w+)', destination, re.M))
    assert expected == actual
    assert 'case .tools: ToolsSettingsView()' in destination
    assert 'case .permissions: OffloadPermissionSettingsView()' in destination
    assert 'case .environments: EnvironmentVariablesView(acceptsDeepLinkPrefill: false)' in destination
    assert 'NavigationLink(destination: EnvironmentVariablesView(acceptsDeepLinkPrefill: false))' in source
    assert '.onReceive(deepLink.$settingsRequestToken.dropFirst())' in source
    assert 'LegacySettingsSheet(route: $settingsRoute)' in source
    assert '.id(route?.requestToken)' in source and 'self.route = nil' in source
    assert '.onAppear { legacyModalDidAppear(.settings) }' in source
    guards = ('await Task.yield()', 'if lock.appIsLocked', 'guard scenePhase == .active, !lock.showPrivacyScreen',
              'presentedLegacyModal == nil', 'if let target = deepLink.pendingSettingsTarget',
              'requestToken: deepLink.settingsRequestToken', 'deepLink.pendingSettingsTarget = nil', 'showingSettings = true')
    positions = [route.index(part) for part in guards]
    assert positions == sorted(positions)
    assert 'deepLink.pendingEnvVarCreate = nil' in route
    assert source.count('.overlay { LegacySettingsPrivacyCover() }') == 2
    assert '.onReceive(deepLink.$pendingRootfsManagement.removeDuplicates())' in source
    assert 'deepLink.pendingRootfsManagement = false' in route
    assert 'showingRootfs = true' in route

check_settings_links(legacy)
for key, replacement in [('$settingsRequestToken.dropFirst()', '$pendingSettingsTarget.dropFirst()'),
                         ('case .permissions: OffloadPermissionSettingsView()', 'case .permissions: catalogue'),
                         ('case .environments: EnvironmentVariablesView(acceptsDeepLinkPrefill: false)',
                          'case .environments: EnvironmentVariablesView()'),
                         ('.id(route?.requestToken)', '.id(0)')]:
    assert legacy.count(key) == 1, key
    try:
        check_settings_links(legacy.replace(key, replacement))
    except AssertionError:
        continue
    raise AssertionError(f'Legacy settings negative control not caught: {key}')
check(True, 'legacy settings token, explicit destinations, app-lock gating and four regression controls')

swift=shutil.which('swiftc')
if swift is None:
    print('UNAVAILABLE: Swift behavior tests; source checks are NOT runtime evidence.',flush=True)
    raise SystemExit(1 if args.require_swift else 0)
# #410 passed the shared navigation checks but failed in the full app:
# ToolbarContentBuilder.buildIf requires iOS 16. Compile the actual group
# toolbar against iOS 15 before native dependencies, not a hand-copied caller.
xcrun = shutil.which('xcrun')
if xcrun is None:
    if args.require_swift:
        raise SystemExit('iOS SDK required for extracted group toolbar type-check')
    print('UNAVAILABLE: xcrun; extracted iOS 15 group toolbar not type-checked.', flush=True)
else:
    sdk = subprocess.check_output([xcrun, '--sdk', 'iphoneos', '--show-sdk-path'], text=True).strip()
    fixture = ('import SwiftUI\nprivate struct GroupSelectionToolbarCompileProbe: View {\n'
               '    @State private var selectionMode = false\n'
               '    @State private var selected: Set<String> = []\n'
               '    var body: some View { Text("Group")\n' + selection_toolbar + '\n    }\n}\n')
    with tempfile.TemporaryDirectory(prefix='minis-group-toolbar-') as folder:
        probe = Path(folder) / 'GroupSelectionToolbarCompileProbe.swift'
        probe.write_text(fixture)
        subprocess.run([xcrun, '--sdk', 'iphoneos', 'swiftc', '-typecheck', '-swift-version', '5',
                        '-target', 'arm64-apple-ios15.0', '-sdk', sdk, str(probe)], check=True, timeout=90)
    print('PASS: actual group selection toolbar type-checks for arm64 iOS 15.0.', flush=True)
    # Use real SwiftUI bindings without presenting a window. Repeated delivery
    # and a tap from the replaced destination must not pop a second route.
    with tempfile.TemporaryDirectory(prefix='minis-chat-back-') as folder:
        main = Path(folder) / 'main.swift'
        main.write_text('import SwiftUI\n' + back_link + '\n' + '''
var active = true, writes = 0
var owner = "draft-A"
let flag = Binding<Bool>(get: { active }, set: { active = $0; writes += 1 })
let id = Binding<String>(get: { owner }, set: { owner = $0 })
let previous = MinisChatBackLink(isActive: flag, routeID: owner, currentID: id)
owner = "draft-B"
previous.close()
precondition(active && writes == 0)
let current = MinisChatBackLink(isActive: flag, routeID: owner, currentID: id)
current.close(); current.close()
precondition(!active && writes == 1)
active = true
MinisChatBackLink(isActive: flag, routeID: "ordinary-row").close()
precondition(!active && writes == 2)
print("PASS: active row, current/replaced home route and duplicate back actions with SwiftUI bindings")
''')
        subprocess.run([xcrun, '--sdk', 'macosx', 'swift', '-swift-version', '5', str(main)], check=True, timeout=90)
preview = function(legacy,'private func legacySessionListPreview(')
session = function(store,'struct ChatSession:')
edge_policy = function(chat,'private func legacyShouldFollowNewest(')
reply_pin_probe = '''private struct ReplyPinProbe {
    struct VM { var processingRunGeneration: UInt }
    var vm: VM
    var legacyEntryRunGeneration: UInt?
''' + function(wrapper, 'var legacyPinsReplyStart: Bool') + '\n}'
source = '\n'.join(('import Foundation', session, preview, entries, snapshot, edge_policy, reply_pin_probe)) + \
    '\n' + r'''
func expect(_ ok: @autoclosure () -> Bool,_ label:String) {
 guard ok() else { fatalError(label) }; print("PASS Swift:",label)
}
private func runHomeLifecycleTests() {
var pin = ReplyPinProbe(vm: .init(processingRunGeneration: 1), legacyEntryRunGeneration: nil)
expect(!pin.legacyPinsReplyStart, "offscreen views never pin an active reply")
pin.legacyEntryRunGeneration = 1
expect(!pin.legacyPinsReplyStart, "entering during a run stays at latest even when the assistant row arrives later")
pin.vm.processingRunGeneration = 2
expect(pin.legacyPinsReplyStart, "a new run starting in the open chat can still pin its reply start")
pin.legacyEntryRunGeneration = 2
expect(!pin.legacyPinsReplyStart, "reopening the same chat while the new run continues stays at latest")
expect(!legacyShouldFollowNewest(atNewest:true,atOldest:true,hasOlderPage:true,draggedTowardHistory:true), "first history pull on short page retains browse state")
expect(legacyShouldFollowNewest(atNewest:true,atOldest:true,hasOlderPage:true,draggedTowardHistory:false), "reverse or cancelled drag returns to newest")
expect(legacyShouldFollowNewest(atNewest:true,atOldest:true,hasOlderPage:false,draggedTowardHistory:true), "short conversation without older pages stays at newest")
expect(!legacyShouldFollowNewest(atNewest:false,atOldest:true,hasOlderPage:true,draggedTowardHistory:true), "ordinary oldest edge still reveals history")
expect(!legacyShouldFollowNewest(atNewest:false,atOldest:false,hasOlderPage:true,draggedTowardHistory:false), "mid-history remains in browse state")
func fixture(_ id: String, _ title: String, folder: String? = nil, parent: String? = nil) -> ChatSession {
 ChatSession(id:id, title:title, modelId:"model", createdAt:Date(timeIntervalSince1970:0),
             updatedAt:Date(timeIntervalSince1970:0), folderId:folder, parentSessionId:parent)
}
var sessions=(0..<400).map { fixture("s\($0)","title\($0)",folder:$0<300 ? "a":"b") }
sessions += [fixture("hidden","child",folder:"a",parent:"s0"),fixture("loose","ungrouped")]
let initial=LegacySessionListSnapshot(sessions:sessions)
let visibleCount=initial.grouped.values.reduce(initial.ungrouped.count) { $0 + $1.count }
expect(initial.grouped["a"]?.map { $0.id } == (0..<300).map { "s\($0)" },"400-session order and membership")
expect(initial.grouped["b"]?.count == 100 && visibleCount == 401,"child excluded; full group count retained")
expect(initial.ungrouped.map { $0.id } == ["loose"],"ungrouped data retained")
expect(initial == LegacySessionListSnapshot(sessions:sessions),"no-op refresh stays unchanged")
sessions[0].lastMessage="new preview"
expect(!initial.isEmpty && initial != LegacySessionListSnapshot(sessions:sessions),"preview change refreshes without timestamp change")
let oldIDs=initial.grouped["a"]?.map { $0.id }
sessions[0].title="renamed"
let renamed=LegacySessionListSnapshot(sessions:sessions)
expect(renamed.grouped["a"]?.map { $0.id } == oldIDs,"rename keeps stable identity and order")
expect(renamed.grouped["a"]?.first?.session.title == "renamed" && renamed.grouped["a"]?.first?.preview == "new preview","fresh data on same ID")
sessions[0].folderId="b"; sessions.removeAll { $0.id == "s1" }
let moved=LegacySessionListSnapshot(sessions:sessions)
expect(moved.grouped["a"]?.count == 298 && moved.grouped["b"]?.first?.id == "s0" && moved.grouped["b"]?.last?.id == "s399","move/delete preserve remaining order")
expect(moved.grouped["b"]?.filter { $0.id == "s0" }.count == 1 && moved.grouped["a"]?.contains { $0.id == "s1" } == false,"moved and deleted rows do not linger")
expect(legacySessionListPreview(nil) == nil && legacySessionListPreview("") == nil,"empty previews absent")
expect(legacySessionListPreview("short") == "short","short preview unchanged")
let large=String(repeating:"中文👩🏽‍💻",count:15000)
expect(legacySessionListPreview(large)?.count == 240,"long preview bounded")
expect(legacySessionListPreview(large) == String(large.prefix(240)),"Unicode graphemes preserved")
expect(large.count == 45000,"full message unchanged")
var longSession=fixture("long","long")
longSession.lastMessage=large
let indexedLong = LegacySessionListSnapshot(sessions:[longSession]).ungrouped.first
expect(indexedLong?.preview == String(large.prefix(240)) && indexedLong?.session.lastMessage == large,"entry caps display only")
expect(LegacySessionListSnapshot(sessions:[fixture("child","hidden",parent:"s0")]).isEmpty,"all-child snapshot is empty")
expect(LegacySessionListSnapshot().isEmpty,"empty refresh clears rows")
}
runHomeLifecycleTests()
'''
with tempfile.TemporaryDirectory(prefix='minis-home-test-') as tmp:
    path=Path(tmp); (path/'main.swift').write_text(source)
    subprocess.run([swift,'-O',str(path/'main.swift'),'-o',str(path/'test')],check=True,timeout=120)
    subprocess.run([str(path/'test')],check=True,timeout=30)
print('PASS: extracted Swift data tests. Device scrolling/watchdog recurrence still unverified.')
