#!/usr/bin/env python3
"""Source contracts only; native separators, material and gestures need device testing."""
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2] / 'src/ios'


def read(path):
    return (ROOT / path).read_text()


def span(text, start, end):
    return text.split(start, 1)[1].split(end, 1)[0]


app = read('MinisApp.swift')
home = read('Views/LegacyContentView.swift')
modern = read('Views/ContentView.swift')
chat = read('Views/Chat/AIChatView.swift')
chrome = read('Shared/MinisNavigationContainer.swift')
assert app.count('UITableView.appearance().separatorStyle = .none') == 1
assert 'UITableView.appearance().separatorColor = .clear' in app
assert 'UINavigationBar.appearance()' not in app
home_list = span(home, 'private struct LegacyContentView:', '.listStyle(PlainListStyle())')
for row in ('Label("会话分组"', 'onManage: { managingFolder = folder }',
            'Label("开始新会话"', 'Text("组内暂无会话")', 'showsActivity: true',
            '.padding(.vertical, 36)'):
    next_lines = '\n'.join(home_list.split(row, 1)[1].splitlines()[:6])
    assert '.listRowSeparator(.hidden)' in next_lines, row
assert home_list.count('.listRowSeparator(.hidden)') == 8
create_row = span(home_list, 'HStack(spacing: 12) {', 'if groupsExpanded {\n                        // Every')
assert '.accessibilityLabel(Text("新建分组"))' in create_row and '.listRowSeparator(.hidden)' in create_row
assert '.listSectionSeparator(.hidden)' in home_list
assert modern.count('.listSectionSeparator(.hidden)') >= 2
for screen in (home, modern):
    tools = span(screen, 'MinisToolbarMenuTrigger(', 'return items' if screen is modern else '.frame(width: 44, height: 44)')
    assert 'Divider()' not in tools and all(action in tools for action in (
        'Shell Terminal', 'Rootfs Management', 'Open Browser', 'Browser Settings', 'Keep Screen Awake'))

panel = span(chrome, 'private struct MinisToolbarMenuPanel:', 'struct MinisToolbarMenuTrigger:')
assert 'ScrollView' in panel and 'VStack(spacing: 0)' in panel
assert 'Divider()' not in panel and 'List {' not in panel
assert all(feature in panel for feature in (
    'Material.regular', 'accessibilityReduceTransparency', 'contrast == .increased',
    'secondarySystemBackground', 'max(44, rowHeight)', '.destructive',
    '.disabled(disabled)', '.accessibilityAction(.escape)'))
presentation = span(chrome, '@MainActor enum MinisToolbarMenu', 'private struct MinisToolbarMenuPanel:')
assert '.popover' in presentation and 'popover.backgroundColor = .clear' in presentation
assert 'popover.permittedArrowDirections = [.up, .down]' in presentation
assert 'solidBackground' in presentation
assert 'popover.popoverBackgroundViewClass' not in presentation
assert 'stripSystemPopoverChrome' in presentation
assert 'controller.view.layer.shadowOpacity = 0' in presentation
assert 'accessibleSize ? 288 : 226' in presentation and 'fullHeight' in presentation
assert 'controller.dismiss(animated: true)' in presentation and 'let visibleWindow = source?.window' in presentation

menu = span(chat, 'private struct ChatTrailingMenuButton:', '// MARK: - Move To Session Sheet')
assert 'MinisToolbarMenu.present(from: button, items: items)' in menu
assert '.displayInline' not in menu and 'button.menu =' not in menu
assert 'self.parent.permissionSessionID == sessionID' in menu
assert '!current.attributes.contains(.disabled)' in menu
for action in ('onShareSession', 'onSearchSession', 'onToggleSessionAwake', 'onNewChat', 'onCompact',
               'onClearChat', 'onForceSync', 'onForcePull', 'onOpenTerminal', 'onOpenCompiler',
               'onOpenBrowser', 'onBrowseFiles', 'onSkills', 'onMCPs', 'onMemories',
               'setSpeakEnabled', 'onSessionAccess', 'setEnhancedCache', 'setFastMode', 'onTokenUsage'):
    assert menu.count(action) >= 2, action
assert 'attributes: messagesEmpty ? [.destructive, .disabled] : [.destructive]' in menu
assert 'attributes: sessionAccessAvailable ? [] : [.disabled]' in menu
assert 'if #available(iOS 17.0, *), iCloudSyncEnabled' in menu
assert 'onClearChat: { showClearChatConfirm = true }' in chat
assert 'guard !isReadOnly, let sid = vm.sessionId, OpenMinisPrivilegedHelperPackaged() else { return }' in chat

nav = span(chrome, 'struct MinisLegacyBarBackdrop:', '// Only the home Tools')
assert 'let target = page.navigationItem' in nav and 'target[keyPath: slot] = style' in nav
assert 'item[keyPath: slot] === applied' in nav
assert 'UIBlurEffect(style: .systemUltraThinMaterial)' in nav
assert 'style.backgroundColor = solid ? .secondarySystemBackground' in nav
assert 'solid ? .secondarySystemBackground : .clear' in nav
assert 'surface.alpha = 0.85' in nav and 'surface.backgroundColor = .clear' in nav
assert 'nav.topViewController === page' in nav and 'surface.owner === self' in nav
assert 'host.insertSubview(surface, belowSubview: bar)' in nav
assert 'surface.topAnchor.constraint(equalTo: host.topAnchor)' in nav
assert 'surface.bottomAnchor.constraint(equalTo: bar.bottomAnchor)' in nav
assert 'surface.isUserInteractionEnabled = false' in nav and 'surface.accessibilityElementsHidden = true' in nav
assert 'solid || externalFrost ? nil' in nav
assert 'customBackdrop' not in nav and 'BarBackground' not in nav
assert 'isTranslucent =' not in nav
assert 'queueAppearanceRefresh()' in nav and 'transitionCoordinator?.animate(' in nav
assert 'override func didMove(toParent' in nav and 'guard self.attached else' in nav
layout = span(nav, 'override func viewDidLayoutSubviews()', 'private func reportNavigationBarHeight()')
assert 'applyIfAttached()' in layout
assert not any(f'nav.navigationBar.{slot} =' in nav for slot in (
    'standardAppearance', 'scrollEdgeAppearance', 'compactAppearance', 'compactScrollEdgeAppearance', 'delegate'))
assert 'NavBarStyleModifier(topSafeAreaInset: $topSafeAreaInset,' in chat
assert 'legacyNavigationBarHeight: $legacyNavigationBarHeight' in chat
assert '.systemUltraThinMaterial' in nav
assert 'popover.sourceRect = source.bounds' in presentation
assert 'popover.sourceView = source' in presentation
assert 'view.convert(view.bounds, to: surface)' in presentation
assert 'surface.layer.mask = cardMask' in presentation
assert 'CATransaction.setDisableActions(true)' in presentation
assert 'restoreSurfaceMask()' in presentation
assert not any(mutation in presentation for mutation in (
    'permittedArrowDirections = []', 'source.frame =', 'source.bounds =',
    'container.frame =', 'surface.frame =', 'view.transform ='))
assert 'onNavigationBarHeight' in nav and 'viewDidLayoutSubviews' in nav
assert 'navigationUnderlap: true' in chat and 'navigationUnderlapHeight: legacyNavigationBarHeight' in chat
composer = span(chat, 'private struct ComposerSurface:', '/// [T-ios-context-usage-hint]')
assert all(style in composer for style in ('accessibilityReduceTransparency', 'contrast == .increased',
    'MinisVisualEffectBackdrop', 'systemUltraThinMaterial', 'ChatColors.inputBg', '.glassEffect(.regular, in: shape)'))
assert 'backdropAlpha: 0.85' in composer
input_bar = span(chat, 'private var inputBar: some View {', '/// Single overlay containing whichever input popup')
assert '.background(alignment: .bottom)' in input_bar and '.frame(height: 8)' in input_bar
assert '.init(color: ChatColors.background, location: 0.8)' not in input_bar
assert '.modifier(ComposerSurface())' in input_bar and 'SiriFlowBorder(' in input_bar
assert 'presenter.present(controller, animated: true)' in presentation
assert 'controller.dismiss(animated: true)' in presentation
print('PASS source: native list policy, single frost panel, preserved popover animation, page-scoped nav material and legacy underlap.')
