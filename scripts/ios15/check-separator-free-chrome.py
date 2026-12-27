#!/usr/bin/env python3
"""Source contracts only; native separators, material and gestures need device testing."""
from pathlib import Path
import re

ROOT = Path(__file__).resolve().parents[2] / 'src/ios'


def read(path):
    return (ROOT / path).read_text()


def span(text, start, end):
    return text.split(start, 1)[1].split(end, 1)[0]


def code(text):
    # Scoped UI blocks below contain no comment delimiters inside strings.
    # Do not let a comment mentioning the fix satisfy a source contract.
    return re.sub(r'/\*.*?\*/|//[^\n]*', '', text, flags=re.DOTALL)


def block(text, signature):
    text = code(text)
    start = text.index(signature)
    opening = text.index('{', start)
    depth = 0
    for index in range(opening, len(text)):
        if text[index] == '{':
            depth += 1
        elif text[index] == '}':
            depth -= 1
            if depth == 0:
                return text[start:index + 1]
    raise AssertionError(f'Unterminated source block: {signature}')


def check_capsule_alignment_and_more_tint(chrome_source, chat_source):
    group = block(chrome_source, 'struct MinisToolbarCapsule<Content: View>')
    material = block(group, '.background')
    assert material.count('.padding(') == 1
    assert '.padding(.vertical, 4)' in material
    assert '.leading' not in material and '.trailing' not in material
    assert '.allowsHitTesting(false)' in material
    assert not any(operation in group for operation in (
        '.offset(', '.scaleEffect(', '.clipped(', '.clipShape(', '.mask('))
    style = block(chrome_source, 'private struct MinisToolbarCapsuleButtonStyle:')
    assert '.frame(minWidth: 44, minHeight: 44)' in style
    assert '.contentShape(Rectangle())' in style
    slot = block(chrome_source, 'struct MinisToolbarCapsuleIconSlot:')
    assert 'content.frame(width: 44, height: 44)' in slot
    home_slot = block(chrome_source, 'struct MinisToolbarIconHitSlot:')
    assert 'content.frame(width: 44, height: 44).contentShape(Rectangle())' in home_slot
    assert 'content.frame(width: 36, height: 44).contentShape(Rectangle())' in home_slot
    assert '.padding(.horizontal, 4)' in style
    more = block(chat_source, 'struct ChatTrailingMenuButton:')
    for signature in ('func makeUIView(', 'func updateUIView('):
        lifecycle = block(more, signature)
        assert 'button.tintColor = .systemBlue' in lifecycle
        assert 'ChatColors.primaryText' not in lifecycle


app = read('MinisApp.swift')
home = read('Views/LegacyContentView.swift')
modern = read('Views/ContentView.swift')
chat = read('Views/Chat/AIChatView.swift')
chrome = read('Shared/MinisNavigationContainer.swift')
assert app.count('UITableView.appearance().separatorStyle = .none') == 1
assert 'UITableView.appearance().separatorColor = .clear' in app
assert 'UINavigationBar.appearance()' not in app
search_rows = span(home, 'private var searchRows: some View', 'private var homeList: some View')
assert '.listRowSeparator(.hidden)' in search_rows and '.listSectionSeparator(.hidden)' in search_rows
home_search = span(home, 'private var homeList: some View', '.listStyle(PlainListStyle())')
assert 'searchRows' in home_search and 'legacyDefaultRows' in home_search and '.listRowSeparator(.hidden)' in home_search
home_list = span(home, 'private struct LegacyContentView:', 'private var searchRows: some View') + span(home, 'private var legacyDefaultRows: some View', 'private var navigationContent: some View')
for row in ('onManage: { managingFolder = folder }',
            'Label("开始新会话"', 'Text("组内暂无会话")', 'showsActivity: true',
            '.padding(.vertical, 36)'):
    next_lines = '\n'.join(home_list.split(row, 1)[1].splitlines()[:6])
    assert '.listRowSeparator(.hidden)' in next_lines, row
assert home_list.count('.listRowSeparator(.hidden)') == 7
create_row = span(home_list, 'HStack(spacing: 12) {', 'if groupsExpanded {\n                        // Every')
assert 'Label("会话分组"' in create_row and '.accessibilityLabel(Text("新建分组"))' in create_row
assert '.listRowSeparator(.hidden)' in create_row
assert '.listSectionSeparator(.hidden)' in home_list
assert modern.count('.listSectionSeparator(.hidden)') >= 2
legacy_toolbar = span(home, '.toolbar {', '.background(')
modern_toolbar = span(modern, 'private var sidebarToolbarContent', 'private func isSessionHighlighted')
for toolbar in (legacy_toolbar, modern_toolbar):
    assert toolbar.count('MinisToolbarCapsule {') == 2
    assert 'MinisToolbarCapsule(edge:' not in toolbar
    assert 'MinisToolbarCapsuleIconSlot()' in toolbar
    assert 'tintColor: .systemBlue' in toolbar
    assert 'Divider()' not in toolbar
    assert '.contextMenu' not in toolbar
    for action in ('Shell Terminal', 'Rootfs Management', 'Open Browser', 'Browser Settings', 'Keep Screen Awake'):
        assert action in toolbar, action

capsules = span(chrome, '// MARK: - Toolbar capsules', '/// iOS 15 has no toolbarBackground')
assert 'MinisToolbarCapsule<Content: View>' in capsules
assert 'MinisToolbarCapsuleIconSlot' in capsules and 'MinisToolbarCircleSurface' in capsules
assert 'UIBlurEffect(style: .systemMaterial)' in capsules
assert 'UIColor.secondarySystemBackground.withAlphaComponent(0.12)' in capsules
assert 'UIAccessibility.isReduceTransparencyEnabled' in capsules
assert 'traitCollection.accessibilityContrast == .high' in capsules
assert 'UIAccessibility.reduceTransparencyStatusDidChangeNotification' in capsules
assert 'layer.borderWidth = 1' in capsules and 'withAlphaComponent(0.08).cgColor' in capsules
assert 'configuration.isPressed' in capsules
assert 'usesToolbarCapsule ? CGSize(width: 44, height: 44)' in capsules
assert 'point(inside point: CGPoint, with event: UIEvent?)' not in capsules

# Screenshot regression: SwiftUI labels were forced to primary (black), while
# the UIKit Tools trigger kept blue. Apply the same dynamic system color to
# both paths, not a fixed RGB or the user's potentially non-blue accent color.
capsule_group = block(chrome, 'struct MinisToolbarCapsule<Content: View>')
assert '.foregroundStyle(Color(UIColor.systemBlue))' in capsule_group
assert '.tint(Color(UIColor.systemBlue))' in capsule_group
assert '.foregroundStyle(.primary)' not in capsule_group
native_group, legacy_group = span(capsule_group, 'if #available(iOS 26.0, *)', '\n        }\n        .foregroundStyle').split('} else {', 1)
assert '.padding(' not in native_group and '.background(' not in native_group
capsule_material = block(legacy_group, '.background')
assert 'MinisToolbarCapsuleBackdrop()' in capsule_material
assert '.padding(.vertical, 4)' in capsule_material
# Capsule and icon row must share one horizontal coordinate space. Insets only
# on the inner end made the whole icon row appear off-center in both capsules.
assert capsule_material.count('.padding(') == 1
assert '.padding(.horizontal' not in capsule_material
assert '.leading' not in capsule_material and '.trailing' not in capsule_material
assert '.allowsHitTesting(false)' in capsule_material
assert '.padding(' not in legacy_group.replace(capsule_material, '')
assert not any(change in capsule_group for change in ('.offset(', '.scaleEffect(', '.clipped(', '.clipShape(', '.mask('))
style = block(chrome, 'private struct MinisToolbarCapsuleButtonStyle:')
assert '.frame(minWidth: 44, minHeight: 44)' in style and '.contentShape(Rectangle())' in style
slot = block(chrome, 'struct MinisToolbarCapsuleIconSlot:')
assert 'content.frame(width: 44, height: 44)' in slot
trigger = block(chrome, 'struct MinisToolbarMenuTrigger:')
assert 'var tintColor: UIColor? = nil' in trigger  # Bare row anchors keep their inherited tint.
trigger_update = block(trigger, 'func updateUIView(')
assert 'if let tintColor { button.tintColor = tintColor }' in trigger_update
assert 'button.setImage(image, for: .normal)' in trigger_update
assert 'button.accessibilityLabel = accessibilityTitle' in trigger_update
for toolbar in (code(legacy_toolbar), code(modern_toolbar)):
    assert re.search(r'ToolbarItem\(placement: \.(?:navigationBar|topBar)Leading\)\s*\{\s*MinisToolbarCapsule\s*\{', toolbar)
    assert re.search(r'ToolbarItem\(placement: \.(?:navigationBar|topBar)Trailing\)\s*\{\s*MinisToolbarCapsule\s*\{', toolbar)
    assert re.search(r'MinisToolbarMenuTrigger\([\s\S]*?accessibilityTitle: AppLocalized\("Tools"\),\s*tintColor: \.systemBlue', toolbar)
    assert '.foregroundStyle(.primary)' not in toolbar.split('MinisToolbarCapsule {', 1)[1]
for glyph in ('arrow.clockwise', 'gearshape', 'terminal', 'square.and.pencil'):
    assert f'Image(systemName: "{glyph}"' in legacy_toolbar or f'UIImage(systemName: "{glyph}"' in legacy_toolbar
for label in ('Refresh conversations', 'Settings', 'New conversation'):
    assert f'.accessibilityLabel("{label}")' in legacy_toolbar

# UIButton may lazily create/reorder imageView after the material was inserted
# at index zero. Reassert the z-order AFTER super.layoutSubviews on every layout,
# including Reduce Transparency / Increase Contrast (opaque material) states.
capsule_button = block(chrome, 'class MinisToolbarCapsuleButton:')
capsule_layout = block(capsule_button, 'override func layoutSubviews()')
assert 'super.layoutSubviews()' in capsule_layout and 'sendSubviewToBack(capsule)' in capsule_layout
assert capsule_layout.index('super.layoutSubviews()') < capsule_layout.index('sendSubviewToBack(capsule)')
assert 'capsule.frame = bounds.insetBy(dx: 4, dy: 4).offsetBy(dx: capsuleArtworkShift, dy: 0)' in capsule_layout
shift = block(capsule_button, 'private var capsuleArtworkShift:')
assert 'guard usesToolbarCapsule, bounds.width >= 44, let edge = capsuleArtworkEdge else { return 0 }' in shift
assert 'effectiveUserInterfaceLayoutDirection == .leftToRight' in shift
assert '(edge == .leading) == leftToRight' in shift and 'return towardLeft ? -4 : 4' in shift
assert 'super.imageRect(forContentRect: contentRect).offsetBy(dx: capsuleArtworkShift, dy: 0)' in capsule_button
assert 'usesToolbarCapsule ? CGSize(width: 44, height: 44)' in capsule_button
assert 'capsuleArtworkEdge' not in trigger
assert not any(hide in capsule_button for hide in ('setImage(', 'imageView?.isHidden', 'imageView?.alpha', 'bringSubviewToFront(capsule)'))

chat_toolbar = span(chat, '.navigationBarBackButtonHidden(horizontalSizeClass == .compact)', '.modifier(MinisSessionPresentationModifier(')
assert 'chevron.backward' in chat_toolbar and 'MinisToolbarCircleSurface(edge: .leading)' in chat_toolbar
circle = block(chrome, 'struct MinisToolbarCircleSurface:')
assert 'content.frame(width: 36, height: 36)' in circle
assert '.frame(width: 44, height: 44, alignment: edge == .leading ? .leading : .trailing)' in circle
assert '.contentShape(Rectangle())' in circle
circle_native, circle_legacy = circle.split('} else {', 1)
assert 'content.frame(width: 44, height: 44)' in circle_native
assert '.background(' not in circle_native and '.offset(' not in circle
chat_more = block(chat, 'struct ChatTrailingMenuButton:')
assert 'button.capsuleArtworkEdge = .trailing' in chat_more
assert chat.count('button.capsuleArtworkEdge = .trailing') == 1
more_setup = block(chat_more, 'func makeUIView(')
more_native, more_legacy = more_setup.split('} else {\n            button.capsuleArtworkEdge', 1)
assert 'usesToolbarCapsule' not in more_native
assert ' = .trailing\n            button.usesToolbarCapsule = true' in more_legacy
assert 'static let minimumTouchSize: CGFloat = 44' in chat_more
assert 'dismiss()' in chat_toolbar and 'accessibilityLabel(AppLocalized("Back"))' in chat_toolbar
assert 'showsBackButton: horizontalSizeClass == .compact' in chat
assert 'ToolbarItem(placement: .navigationBarLeading) { leading() }' in chat

panel = span(chrome, 'private struct MinisToolbarMenuPanel:', 'struct MinisToolbarMenuTrigger:')
assert 'ScrollView' in panel and 'VStack(spacing: 0)' in panel
assert 'Divider()' not in panel and 'List {' not in panel
assert all(feature in panel for feature in (
    'max(44, rowHeight)', '.destructive', '.disabled(disabled)',
    '.accessibilityAction(.escape)', '.background(Color.clear)', '.ignoresSafeArea(.container)'))
assert not any(fill in panel for fill in ('Material.', '.fill(', 'UIVisualEffectView', '.clipShape('))
presentation = span(chrome, '@MainActor enum MinisToolbarMenu', 'private struct MinisToolbarMenuPanel:')
assert '.popover' in presentation and 'popover.backgroundColor = .clear' in presentation
assert 'popover.permittedArrowDirections = [.up, .down]' in presentation
assert 'popover.popoverBackgroundViewClass = MenuBackdrop.self' in presentation
assert '!(presented is MenuHost)' in presentation and 'controller.view.accessibilityViewIsModal = true' in presentation
background = span(presentation, 'private final class MenuBackdrop:', 'private final class MenuHost:')
host = presentation.split('private final class MenuHost:', 1)[1]
assert presentation.count('UIVisualEffectView(effect: nil)') == 1 and 'addSubview(backdrop)' in background
assert 'UIVisualEffectView' not in host and 'backdrop' not in host
assert 'content.view.backgroundColor = .clear' in host and 'content.didMove(toParent: self)' in host
assert 'backdrop.effect = solid ? nil : UIBlurEffect(style: .systemUltraThinMaterial)' in background
for metric in ('arrowBase', 'arrowHeight'):
    assert f'override class func {metric}() -> CGFloat {{ 0 }}' in background
assert 'override class func contentViewInsets() -> UIEdgeInsets { .zero }' in background
assert 'set { offset = newValue; setNeedsLayout() }' in background
assert 'set { direction = newValue; setNeedsLayout() }' in background
assert 'wantsDefaultContentAppearance' not in presentation  # Deprecated; not a drawing guarantee.
assert 'backdrop.frame = bounds' in background and 'override func layoutSubviews()' in background
assert 'clearOwnShadow()' in background
assert re.search(r'\blayer\.shadowOpacity\s*=\s*0(?:\.0+)?\s*$', background, re.MULTILINE)
assert re.search(r'\blayer\.shadowRadius\s*=\s*0(?:\.0+)?\s*$', background, re.MULTILINE)
assert 'layer.shadowColor = UIColor.clear.cgColor' in background
assert 'backgroundColor = .clear' in background and 'isOpaque = false' in background
assert 'override func didMoveToWindow()' in background
assert 'view.layer.cornerRadius = 16' in host and 'view.clipsToBounds = true' in host
assert 'backdrop.backgroundColor = solid ? .secondarySystemBackground : .clear' in presentation
assert 'UIAccessibility.isReduceTransparencyEnabled' in presentation and 'traitCollection.accessibilityContrast == .high' in presentation
assert 'UIAccessibility.reduceTransparencyStatusDidChangeNotification' in presentation
assert 'backdrop.isUserInteractionEnabled = false' in presentation and 'backdrop.accessibilityElementsHidden = true' in presentation
assert 'backdrop.layer.cornerRadius = 16' in presentation and 'backdrop.clipsToBounds = true' in presentation
assert not re.search(r'(?:\balpha|\blayer\s*\.\s*mask)\s*=', presentation)
for edge in ('leading', 'trailing', 'top', 'bottom'):
    assert f'content.view.{edge}Anchor.constraint(equalTo: view.{edge}Anchor)' in host
assert 'accessibleSize ? 288 : 226' in presentation and 'fullHeight' in presentation
assert 'CGFloat(items.count) * rowHeight + 8' in presentation and '.padding(.vertical, 4)' in panel
assert 'solidBackground' not in chrome
assert 'controller.dismiss(animated: true)' in presentation and 'let visibleWindow = source?.window' in presentation

menu = span(chat, 'private struct ChatTrailingMenuButton:', '// MARK: - Move To Session Sheet')
menu_make = block(menu, 'func makeUIView(')
assert 'let button = HitPaddedButton(type: .system)' in menu_make
assert 'glyph = "ellipsis"' in menu_make and 'glyph = "ellipsis.circle"' in menu_make
assert 'button.setImage(UIImage(systemName: glyph, withConfiguration: cfg)?.withRenderingMode(.alwaysTemplate), for: .normal)' in menu_make
assert menu_make.index('button.setImage(') < menu_make.index('button.usesToolbarCapsule = true')
assert 'button.accessibilityLabel = AppLocalized("More options")' in menu_make
assert 'button.addTarget(context.coordinator, action: #selector(Coordinator.openMenu(_:)), for: .touchUpInside)' in menu_make
menu_update = block(menu, 'func updateUIView(')
for lifecycle in (menu_make, menu_update):
    assert 'button.tintColor = .systemBlue' in lifecycle
    assert 'ChatColors.primaryText' not in lifecycle
assert 'context.coordinator.parent = self' in menu_update
hit_button = block(menu, 'final class HitPaddedButton:')
assert 'static let minimumTouchSize: CGFloat = 44' in hit_button
for dimension in ('width', 'height'):
    assert f'min(0, (bounds.{dimension} - Self.minimumTouchSize) / 2)' in hit_button
assert 'return bounds.insetBy(dx: dx, dy: dy).contains(point)' in hit_button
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
assert 'onClearChat: { activeRootAlert = .clearChat }' in chat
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
presentation_code = '\n'.join(line.split('//', 1)[0] for line in presentation.splitlines())
assert not re.search(r'\b(?:superview|subviews|containerView)\b', presentation_code)
assert not any(private_chrome in presentation for private_chrome in (
    'stripSystemPopoverChrome', 'clearSystemDecoration', 'ChromeState',
    'restoreSystemDecoration', '.superview', '.subviews', 'containerView',
    'CATransaction', '.isHidden =', 'as? UIVisualEffectView'))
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
check_capsule_alignment_and_more_tint(chrome, chat)
negative_fixtures = []
for edge in ('leading', 'trailing'):
    bad = chrome.replace('MinisToolbarCapsuleBackdrop()\n                            .padding(.vertical, 4)',
        'MinisToolbarCapsuleBackdrop()\n                            .padding(.vertical, 4)\n                            .padding(.' + edge + ', 4)', 1)
    assert bad != chrome
    negative_fixtures.append((f'asymmetric {edge} material', bad, chat))
for old, new in (
    ('.buttonStyle(MinisToolbarCapsuleButtonStyle())', '.buttonStyle(MinisToolbarCapsuleButtonStyle()).offset(x: 2)'),
    ('.frame(minWidth: 44, minHeight: 44)', '.frame(minWidth: 40, minHeight: 40)')):
    bad = chrome.replace(old, new, 1)
    assert bad != chrome
    negative_fixtures.append((old, bad, chat))
for component, width in (('MinisToolbarCapsuleIconSlot', 44), ('MinisToolbarIconHitSlot', 44), ('MinisToolbarIconHitSlot', 36)):
    source = code(chrome)
    original = block(source, f'struct {component}:')
    changed = original.replace(f'content.frame(width: {width}, height: 44)', 'content.frame(width: 32, height: 40)', 1)
    assert changed != original
    negative_fixtures.append((f'{component} width {width}', source.replace(original, changed, 1), chat))
chat_code = code(chat)
more = block(chat_code, 'struct ChatTrailingMenuButton:')
for signature in ('func makeUIView(', 'func updateUIView('):
    lifecycle = block(more, signature)
    bad_lifecycle = lifecycle.replace('button.tintColor = .systemBlue', 'button.tintColor = UIColor(ChatColors.primaryText)', 1)
    assert bad_lifecycle != lifecycle
    bad_chat = chat_code.replace(lifecycle, bad_lifecycle, 1)
    assert bad_chat != chat_code
    negative_fixtures.append((signature + ' primary tint', chrome, bad_chat))
for label, bad_chrome, bad_chat in negative_fixtures:
    try:
        check_capsule_alignment_and_more_tint(bad_chrome, bad_chat)
    except AssertionError:
        continue
    raise AssertionError(f'Regression fixture was not rejected: {label}')
print(f'PASS source: centered capsule material and blue More creation/update; {len(negative_fixtures)} regression mutations rejected. Existing native list policy, arrowless frost, menu anchors/actions, page-scoped nav and 44pt slots preserved. Static contracts only; runtime appearance/animation/hit testing remain unverified.')
