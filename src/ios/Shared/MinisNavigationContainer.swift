import SwiftUI
import UIKit

/// A navigation Module for modal roots without programmatic path bindings.
///
/// Its Interface intentionally accepts only content: no NavigationPath,
/// navigationDestination registration or externally managed push/pop state.
/// Those flows need a separate iOS 15 Implementation, not a text replacement.
struct MinisNavigationContainer<Content: View>: View {
    private let content: Content

    init(@ViewBuilder content: () -> Content) {
        self.content = content()
    }

    @ViewBuilder
    var body: some View {
        if #available(iOS 16.0, *) {
            NavigationStack {
                content.minisMotionAccessibility()
            }
        } else {
            NavigationView {
                content.minisMotionAccessibility()
            }
            .navigationViewStyle(.stack)
        }
    }
}

// A sheet-height Module whose Interface does not expose PresentationDetent,
// which cannot appear in iOS 15 callers. Only height degrades; callers retain
// ownership of approval, cancellation and interactive-dismissal policy.
extension View {
    @ViewBuilder
    func minisFractionalSheetHeight(_ fraction: CGFloat) -> some View {
        if #available(iOS 16.0, *) {
            self.presentationDetents([.fraction(fraction)])
        } else {
            self
        }
    }
}

extension View {
    /// Medium/large on modern iOS; an ordinary sheet on iOS 15.
    @ViewBuilder
    func minisResizableSheet() -> some View {
        if #available(iOS 16.0, *) {
            self.presentationDetents([.medium, .large])
        } else {
            self
        }
    }

    /// Preserve modern toolbar visibility behavior without exposing Visibility
    /// or ToolbarPlacement in the iOS 15 Interface.
    @ViewBuilder
    func minisNavigationBarHidden(_ hidden: Bool) -> some View {
        if #available(iOS 16.0, *) {
            self.toolbar(hidden ? .hidden : .visible, for: .navigationBar)
        } else {
            self.navigationBarHidden(hidden)
        }
    }
}

/// Sheet configurations used by chat callers. No iOS 16-only types escape
/// this Interface; the iOS 15 Implementation leaves sheet sizing to UIKit.
enum MinisChatSheetSize {
    case large
    case medium
    case tokenUsage
    case attachmentChoice
}

extension View {
    @ViewBuilder
    func minisChatSheetSize(_ size: MinisChatSheetSize) -> some View {
        if #available(iOS 16.0, *) {
            switch size {
            case .large:
                self.presentationDetents([.large])
            case .medium:
                self.presentationDetents([.medium])
            case .tokenUsage:
                self.presentationDetents([.fraction(0.8), .large])
            case .attachmentChoice:
                self.presentationDetents([.height(360), .medium])
            }
        } else {
            self
        }
    }

    @ViewBuilder
    func minisSheetGrabberHidden(_ hidden: Bool) -> some View {
        if #available(iOS 16.0, *) {
            self.presentationDragIndicator(hidden ? .hidden : .visible)
        } else {
            self
        }
    }
}

extension View {
    @ViewBuilder
    func minisFixedSheetHeight(_ height: CGFloat) -> some View {
        if #available(iOS 16.0, *) {
            self.presentationDetents([.height(height)])
        } else {
            self
        }
    }
}

extension View {
    /// Preserve native iOS 15 backgrounds without global appearance mutations.
    @ViewBuilder
    func minisScrollBackgroundHidden() -> some View {
        if #available(iOS 16.0, *) {
            self.scrollContentBackground(.hidden)
        } else {
            self
        }
    }
}

extension View {
    /// Material navigation-bar backdrop for full-screen presentation roots. The
    /// Interface names only the material; iOS 15 callers cannot express
    /// ToolbarBackground visibility or placement types, so their bar simply
    /// keeps its native backdrop.
    @ViewBuilder
    func minisNavigationBarBackdropMaterial() -> some View {
        if #available(iOS 16.0, *) {
            self.toolbarBackground(.ultraThinMaterial, for: .navigationBar)
                .toolbarBackground(.visible, for: .navigationBar)
        } else {
            self
        }
    }

    /// Declares that a presentation root wants a visible navigation-bar
    /// backdrop without choosing its style. A no-op on iOS 15, where the
    /// native bar already draws one.
    @ViewBuilder
    func minisNavigationBarBackdropVisible() -> some View {
        if #available(iOS 16.0, *) {
            self.toolbarBackground(.visible, for: .navigationBar)
        } else {
            self
        }
    }
}

/// Label/value Module for settings rows. Its Interface uses only iOS 15 types;
/// modern systems keep native LabeledContent, while the legacy Implementation
/// aligns values without changing caller-owned buttons or editing behavior.
struct MinisLabeledRow<Content: View>: View {
    private let title: String
    private let content: Content

    init(_ title: String, @ViewBuilder content: () -> Content) {
        self.title = title
        self.content = content()
    }

    @ViewBuilder
    var body: some View {
        if #available(iOS 16.0, *) {
            LabeledContent {
                content
            } label: {
                Text(LocalizedStringKey(title))
            }
        } else {
            HStack {
                Text(LocalizedStringKey(title))
                Spacer(minLength: 12)
                content
                    .multilineTextAlignment(.trailing)
            }
        }
    }
}

extension MinisLabeledRow where Content == Text {
    init(_ title: String, value: String) {
        self.init(title) {
            Text(verbatim: value).foregroundColor(.secondary)
        }
    }
}

/// Multiline input Module. The Interface keeps text and approximate visible
/// line counts; the iOS 15 Adapter uses a scrolling TextEditor rather than
/// exposing the newer TextField axis and range-based line limit to callers.
struct MinisMultilineInput: View {
    let title: String
    @Binding var text: String
    let minimumLines: Int
    let maximumLines: Int

    @ViewBuilder
    var body: some View {
        if #available(iOS 16.0, *) {
            TextField(title, text: $text, axis: .vertical)
                .lineLimit(minimumLines...maximumLines)
        } else {
            ZStack(alignment: .topLeading) {
                TextEditor(text: $text)
                    .font(.body)
                    .frame(height: CGFloat(max(1, minimumLines)) * 24 + 16)
                    .accessibilityLabel(Text(title))
                if text.isEmpty {
                    Text(title)
                        .foregroundColor(.secondary)
                        .padding(.horizontal, 5)
                        .padding(.top, 8)
                        .allowsHitTesting(false)
                }
            }
        }
    }
}

/// Focusable multiline input Module for callers that own keyboard lifecycle:
/// the voice transcript editor drives `@FocusState` and force-resigns the
/// responder on panel dismissal. The Interface keeps text and a Bool focus
/// binding only, because that caller relies on unbounded intrinsic growth — no
/// line range is exposed. The iOS 15 Adapter uses a fixed-height TextEditor that
/// scrolls internally; unbounded growth is the one behaviour it cannot preserve.
struct MinisFocusableMultilineInput: View {
    let title: String
    @Binding var text: String
    let isFocused: FocusState<Bool>.Binding
    /// iOS 15 Adapter only: visible height of the scrolling TextEditor.
    let legacyHeight: CGFloat

    @ViewBuilder
    var body: some View {
        if #available(iOS 16.0, *) {
            TextField(title, text: $text, axis: .vertical)
                .focused(isFocused)
        } else {
            TextEditor(text: $text)
                .focused(isFocused)
                .frame(height: legacyHeight)
                .accessibilityLabel(Text(title))
        }
    }
}

/// Single-value prompt Module shared by backup flows. A sheet avoids SwiftUI
/// alert text fields, which are unsupported on iOS 15. Validation and side
/// effects remain with the caller; confirmation is deliberately always shown.
private struct MinisTextPrompt: View {
    let title: String
    let message: String
    let placeholder: String
    let confirmation: String
    @Binding var text: String
    @Binding var isPresented: Bool
    let onCancel: () -> Void
    let onConfirm: () -> Void
    @FocusState private var focused: Bool

    var body: some View {
        MinisNavigationContainer {
            Form {
                Section {
                    TextField(placeholder, text: $text)
                        .textInputAutocapitalization(.never)
                        .disableAutocorrection(true)
                        .focused($focused)
                } footer: {
                    Text(message)
                }
            }
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") {
                        isPresented = false
                        onCancel()
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(confirmation) {
                        isPresented = false
                        onConfirm()
                    }
                }
            }
            .task {
                try? await Task.sleep(nanoseconds: 200_000_000)
                guard !Task.isCancelled else { return }
                focused = true
            }
        }
        // Require an explicit choice so swipe dismissal cannot skip onCancel.
        .interactiveDismissDisabled(true)
    }
}

extension View {
    func minisTextPrompt(_ title: String, isPresented: Binding<Bool>,
                         text: Binding<String>, placeholder: String,
                         message: String, confirmation: String,
                         onCancel: @escaping () -> Void = {},
                         onConfirm: @escaping () -> Void) -> some View {
        sheet(isPresented: isPresented) {
            MinisTextPrompt(title: title, message: message,
                            placeholder: placeholder, confirmation: confirmation,
                            text: text, isPresented: isPresented,
                            onCancel: onCancel, onConfirm: onConfirm)
        }
    }
}

extension View {
    /// Preserve interactive keyboard dismissal on iOS 16; iOS 15 uses its default.
    @ViewBuilder
    func minisInteractiveKeyboardDismissal() -> some View {
        if #available(iOS 16.0, *) {
            self.scrollDismissesKeyboard(.interactively)
        } else {
            self
        }
    }
}

// MARK: - iOS 15 presentation compatibility

extension View {
    @ViewBuilder
    func minisHideSystemOverlays() -> some View {
        if #available(iOS 16.0, *) {
            self.persistentSystemOverlays(.hidden)
        } else {
            self
        }
    }

    @ViewBuilder
    func minisContextMenu<MenuItems: View, Preview: View>(
        @ViewBuilder menuItems: () -> MenuItems,
        @ViewBuilder preview: () -> Preview
    ) -> some View {
        if #available(iOS 16.0, *) {
            self.contextMenu(menuItems: menuItems, preview: preview)
        } else {
            self.contextMenu(menuItems: menuItems)
        }
    }
}

struct MinisBottomRoundedShape: Shape {
    let radius: CGFloat

    func path(in rect: CGRect) -> Path {
        Path(UIBezierPath(roundedRect: rect,
                          byRoundingCorners: [.bottomLeft, .bottomRight],
                          cornerRadii: CGSize(width: radius, height: radius)).cgPath)
    }
}

/// Fit transient panels to their content. Measure the unconstrained child,
/// never the viewport: a previous one-line result must not cap the next one.
struct MinisFittingScroll<Content: View>: View {
    let limit: CGFloat
    let estimate: CGFloat
    @ViewBuilder let content: () -> Content
    @State private var measured: CGFloat? = nil

    var body: some View {
        ScrollView(.vertical) {
            content()
                .frame(maxWidth: .infinity, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true)
                .minisOnGeometryChange(for: CGFloat.self) { proxy in
                    proxy.size.height.rounded(.up)
                } action: { height in
                    guard height.isFinite, height > 0, measured != height else { return }
                    measured = height
                }
        }
        .frame(height: min(limit, measured ?? estimate))
    }
}

private struct MinisGeometryValue<Value: Equatable>: Equatable {
    let value: Value
}

extension View {
    @ViewBuilder
    func minisOnGeometryChange<Value: Equatable>(
        for type: Value.Type,
        of transform: @escaping (GeometryProxy) -> Value,
        action: @escaping (Value) -> Void
    ) -> some View {
        if #available(iOS 16.0, *) {
            self.onGeometryChange(for: type, of: transform, action: action)
        } else {
            self.background {
                GeometryReader { proxy in
                    let measured = MinisGeometryValue(value: transform(proxy))
                    Color.clear
                        .onAppear {
                            DispatchQueue.main.async { action(measured.value) }
                        }
                        .onChange(of: measured) { updated in
                            DispatchQueue.main.async { action(updated.value) }
                        }
                }
                .allowsHitTesting(false)
                .accessibilityHidden(true)
            }
        }
    }

    @ViewBuilder
    func minisVisibleScrollIndicators() -> some View {
        if #available(iOS 16.0, *) {
            self.scrollIndicators(.visible)
        } else {
            // ScrollView shows indicators by default on iOS 15.
            self
        }
    }
}

// Shared, deliberately brief motion vocabulary (HIG motion.md › Providing
// feedback). Apply at the changed control, never at the app root: streaming,
// progress and restored history have no animation. Native navigation/sheets
// keep their system transitions and interactive cancellation.
enum MinisMotion {
    private static let base = Animation.spring(response: 0.30, dampingFraction: 0.86)

    static var feedback: Animation? {
        UIAccessibility.isReduceMotionEnabled ? nil : base.speed(2.1)
    }
    static var transition: Animation? {
        UIAccessibility.isReduceMotionEnabled ? nil : base
    }
    static var layout: Animation? {
        UIAccessibility.isReduceMotionEnabled ? nil : base
    }
}

private struct MinisMotionAccessibility: ViewModifier {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        content.transaction { transaction in
            if reduceMotion {
                transaction.animation = nil
                transaction.disablesAnimations = true
            }
        }
    }
}

extension View {
    func minisMotionAccessibility() -> some View {
        modifier(MinisMotionAccessibility())
    }
}

/// Lightweight feedback for custom plain buttons; native buttons keep their
/// platform press treatment. Geometry only changes while the finger is down.
struct MinisPressFeedbackStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.97 : 1)
            .opacity(configuration.isPressed ? 0.82 : 1)
            .animation(MinisMotion.feedback, value: configuration.isPressed)
    }
}

/// A real UIKit blur host for surfaces presented in a separate popover or
/// overlay window. SwiftUI Material can fall back to an opaque host on iOS 15;
/// this keeps the visual-effect layer explicit while preserving accessibility
/// fallbacks.
struct MinisVisualEffectBackdrop: UIViewRepresentable {
    let style: UIBlurEffect.Style
    let fallbackColor: UIColor
    let solid: Bool
    let tintOpacity: CGFloat
    /// Below 1 the effect itself is more see-through while text stays opaque.
    var backdropAlpha: CGFloat = 1


    func makeUIView(context: Context) -> UIVisualEffectView {
        let view = UIVisualEffectView()
        update(view)
        return view
    }

    func updateUIView(_ view: UIVisualEffectView, context: Context) {
        update(view)
    }

    private func update(_ view: UIVisualEffectView) {
        view.effect = solid ? nil : UIBlurEffect(style: style)
        view.backgroundColor = solid ? fallbackColor : fallbackColor.withAlphaComponent(tintOpacity)
        view.alpha = solid ? 1 : max(0.35, min(1, backdropAlpha))
        view.isOpaque = false
        view.clipsToBounds = true
    }
}

/// The NavigationView link, not the toolbar's presentation environment, owns
/// an iOS 15 push. Reusable home links must not close a replacement destination.
struct MinisChatBackLink {
    let isActive: Binding<Bool>
    let routeID: String
    var currentID: Binding<String>? = nil

    func close() {
        if let currentID, currentID.wrappedValue != routeID { return }
        guard isActive.wrappedValue else { return }
        isActive.wrappedValue = false
    }
}

// MARK: - Toolbar capsules (iOS 15–25)

/// One material per group rather than one blur per home icon. iOS 26 keeps its
/// native toolbar glass so the custom surface never stacks over the system one.
struct MinisToolbarCapsule<Content: View>: View {
    private let content: Content
    init(@ViewBuilder content: () -> Content) {
        self.content = content()
    }

    var body: some View {
        Group {
            if #available(iOS 26.0, *) {
                HStack(spacing: 0) { content }
            } else {
                HStack(spacing: 0) { content }
                    .buttonStyle(MinisToolbarCapsuleButtonStyle())
                    .background {
                        // Share the content's full width so both capsule ends
                        // have equal icon insets. Keep the outer toolbar edge
                        // and every 44pt touch slot unchanged.
                        MinisToolbarCapsuleBackdrop()
                            .padding(.vertical, 4)
                            .allowsHitTesting(false)
                    }
            }
        }
        .foregroundStyle(Color(UIColor.systemBlue))
        .tint(Color(UIColor.systemBlue))
    }
}

struct MinisToolbarIconHitSlot: ViewModifier {
    func body(content: Content) -> some View {
        if #available(iOS 26.0, *) {
            content.frame(width: 44, height: 44).contentShape(Rectangle())
        } else {
            // The shared pre-26 capsule ButtonStyle adds 4pt on each side.
            content.frame(width: 36, height: 44).contentShape(Rectangle())
        }
    }
}

struct MinisToolbarCapsuleIconSlot: ViewModifier {
    func body(content: Content) -> some View {
        if #available(iOS 26.0, *) { content }
        else { content.frame(width: 44, height: 44) }
    }
}

// Keep the whole circle and symbol inside the normal toolbar host. Shift
// only the artwork by the 4pt we can reclaim from the 44pt touch slot.
struct MinisToolbarCircleSurface: ViewModifier {
    let edge: HorizontalEdge

    func body(content: Content) -> some View {
        if #available(iOS 26.0, *) {
            content.frame(width: 44, height: 44)
        } else {
            content.frame(width: 36, height: 36)
                .background(MinisToolbarCapsuleBackdrop().allowsHitTesting(false))
                .frame(width: 44, height: 44, alignment: edge == .leading ? .leading : .trailing)
                .contentShape(Rectangle())
        }
    }
}

private struct MinisToolbarCapsuleButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.body.weight(.semibold))
            .padding(.horizontal, 4)
            .frame(minWidth: 44, minHeight: 44)
            .contentShape(Rectangle())
            .opacity(configuration.isPressed ? 0.55 : 1)
    }
}

private struct MinisToolbarCapsuleBackdrop: UIViewRepresentable {
    func makeUIView(context: Context) -> MinisToolbarCapsuleMaterialView {
        MinisToolbarCapsuleMaterialView()
    }
    func updateUIView(_ view: MinisToolbarCapsuleMaterialView, context: Context) {
        view.updateMaterial()
    }
}

/// A dynamic, accessibility-aware glass surface for custom toolbar controls.
final class MinisToolbarCapsuleMaterialView: UIVisualEffectView {
    override init(effect: UIVisualEffect? = nil) {
        super.init(effect: effect)
        isUserInteractionEnabled = false
        isAccessibilityElement = false
        accessibilityElementsHidden = true
        isOpaque = false
        clipsToBounds = true
        layer.cornerCurve = .continuous
        NotificationCenter.default.addObserver(self, selector: #selector(reduceTransparencyChanged(_:)),
            name: UIAccessibility.reduceTransparencyStatusDidChangeNotification, object: nil)
        updateMaterial()
    }
    required init?(coder: NSCoder) { return nil }

    override func layoutSubviews() {
        super.layoutSubviews()
        layer.cornerRadius = min(bounds.width, bounds.height) / 2
    }
    override func didMoveToWindow() {
        super.didMoveToWindow()
        updateMaterial()
    }
    override func traitCollectionDidChange(_ previousTraitCollection: UITraitCollection?) {
        super.traitCollectionDidChange(previousTraitCollection)
        updateMaterial()
    }
    @objc private func reduceTransparencyChanged(_ notification: Notification) {
        updateMaterial()
    }
    func updateMaterial() {
        let solid = UIAccessibility.isReduceTransparencyEnabled || traitCollection.accessibilityContrast == .high
        if solid {
            effect = nil
            backgroundColor = .secondarySystemBackground
            contentView.backgroundColor = .clear
        } else {
            // Match HomeSessionSearchField: regular system blur, a subtle
            // secondary-background wash, and the same restrained outline.
            if effect == nil { effect = UIBlurEffect(style: .systemMaterial) }
            backgroundColor = .clear
            contentView.backgroundColor = UIColor.secondarySystemBackground.withAlphaComponent(0.12)
        }
        layer.borderWidth = 1
        layer.borderColor = UIColor.label.resolvedColor(with: traitCollection)
            .withAlphaComponent(0.08).cgColor
    }
}

/// Opt-in so row More anchors retain their existing bare icon and hit target.
class MinisToolbarCapsuleButton: UIButton {
    private var capsule: MinisToolbarCapsuleMaterialView?
    var capsuleArtworkEdge: HorizontalEdge? { didSet { setNeedsLayout() } }
    var usesToolbarCapsule = false {
        didSet {
            guard usesToolbarCapsule != oldValue else { return }
            if usesToolbarCapsule {
                let surface = MinisToolbarCapsuleMaterialView()
                insertSubview(surface, at: 0)
                capsule = surface
            } else {
                capsule?.removeFromSuperview()
                capsule = nil
            }
            invalidateIntrinsicContentSize()
            setNeedsLayout()
        }
    }
    override var intrinsicContentSize: CGSize {
        usesToolbarCapsule ? CGSize(width: 44, height: 44) : super.intrinsicContentSize
    }
    private var capsuleArtworkShift: CGFloat {
        guard usesToolbarCapsule, bounds.width >= 44, let edge = capsuleArtworkEdge else { return 0 }
        let leftToRight = effectiveUserInterfaceLayoutDirection == .leftToRight
        let towardLeft = (edge == .leading) == leftToRight
        return towardLeft ? -4 : 4
    }
    override func imageRect(forContentRect contentRect: CGRect) -> CGRect {
        super.imageRect(forContentRect: contentRect).offsetBy(dx: capsuleArtworkShift, dy: 0)
    }
    override func layoutSubviews() {
        super.layoutSubviews()
        guard let capsule else { return }
        capsule.frame = bounds.insetBy(dx: 4, dy: 4).offsetBy(dx: capsuleArtworkShift, dy: 0)
        // UIButton can lazily insert/reorder its image view during layout.
        // Keep our material behind all button content, including solid a11y
        // fallbacks, rather than relying on the insertion index in didSet.
        sendSubviewToBack(capsule)
    }
    override var isHighlighted: Bool {
        didSet { capsule?.alpha = isHighlighted ? 0.65 : 1 }
    }
}

/// iOS 15 has no toolbarBackground. Style the owning page's item only;
/// never change the shared navigation bar, its delegate, or its buttons.
struct MinisLegacyBarBackdrop: UIViewControllerRepresentable {
    let solid: Bool
    var onNavigationBarHeight: ((CGFloat) -> Void)? = nil

    func makeUIViewController(context: Context) -> BackdropController {
        let controller = BackdropController()
        controller.solid = solid
        controller.onNavigationBarHeight = onNavigationBarHeight
        return controller
    }
    func updateUIViewController(_ controller: BackdropController, context: Context) {
        controller.solid = solid
        controller.onNavigationBarHeight = onNavigationBarHeight
        controller.applyIfAttached()
    }
    static func dismantleUIViewController(_ controller: BackdropController, coordinator: ()) {
        controller.detach()
    }

    final class BackdropController: UIViewController {
        var solid = false
        var onNavigationBarHeight: ((CGFloat) -> Void)?
        private weak var item: UINavigationItem?
        private var lastSolid: Bool?
        private var lastExternalFrost: Bool?
        private weak var frostSurface: FrostSurface?
        // One public, app-owned surface per navigation controller. Ownership
        // transfers to the visible page; a departing page cannot remove it.
        private final class FrostSurface: UIVisualEffectView {
            weak var owner: BackdropController?
        }
        private var lastReportedNavigationBarHeight: CGFloat = -1
        private var refreshQueued = false
        private var attached = false
        private typealias Slot = ReferenceWritableKeyPath<UINavigationItem, UINavigationBarAppearance?>
        private var overrides: [(Slot, UINavigationBarAppearance?, UINavigationBarAppearance)] = []

        override func loadView() {
            let anchor = UIView()
            anchor.isUserInteractionEnabled = false
            anchor.isAccessibilityElement = false
            view = anchor
        }
        override func didMove(toParent parent: UIViewController?) {
            super.didMove(toParent: parent)
            attached = parent != nil
            if attached {
                applyIfAttached()
                queueAppearanceRefresh()
            } else {
                removeOwnedFrost()
                restore()
            }
        }
        override func viewWillAppear(_ animated: Bool) {
            super.viewWillAppear(animated)
            applyIfAttached()
            queueAppearanceRefresh()
            transitionCoordinator?.animate(alongsideTransition: nil) { [weak self] _ in
                self?.applyIfAttached()
                self?.reportNavigationBarHeight()
            }
        }
        override func viewDidAppear(_ animated: Bool) {
            super.viewDidAppear(animated)
            applyIfAttached()
            queueAppearanceRefresh()
        }
        override func viewDidDisappear(_ animated: Bool) {
            super.viewDidDisappear(animated)
            removeOwnedFrost()
        }
        override func viewDidLayoutSubviews() {
            super.viewDidLayoutSubviews()
            applyIfAttached()
            reportNavigationBarHeight()
        }
        private func reportNavigationBarHeight() {
            guard let nav = navigationController else { return }
            let height = nav.navigationBar.bounds.height
            guard height.isFinite, height > 0, abs(height - lastReportedNavigationBarHeight) > 0.5 else { return }
            lastReportedNavigationBarHeight = height
            onNavigationBarHeight?(height)
        }
        func queueAppearanceRefresh() {
            guard attached, !refreshQueued else { return }
            refreshQueued = true
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.refreshQueued = false
                guard self.attached else { return }
                self.applyIfAttached()
                self.reportNavigationBarHeight()
            }
        }

        func detach() {
            attached = false
            removeOwnedFrost()
            restore()
        }
        private func removeOwnedFrost() {
            if let surface = frostSurface, surface.owner === self {
                surface.owner = nil
                surface.removeFromSuperview()
            }
            frostSurface = nil
        }

        // All constraints use public UIKit anchors, outside the navigation
        // bar's implementation. They track status-area and bar height changes
        // without depending on this zero-sized representable's layout.
        private func prepareFrost(on nav: UINavigationController, page: UIViewController) -> Bool {
            guard nav.topViewController === page else {
                removeOwnedFrost()
                return false
            }
            let bar = nav.navigationBar
            let host = nav.view!
            guard viewIfLoaded?.window != nil, bar.superview === host,
                  !nav.isNavigationBarHidden else {
                removeOwnedFrost()
                return false
            }
            let surfaces = host.subviews.compactMap { $0 as? FrostSurface }
            if solid {
                for surface in surfaces {
                    surface.owner = nil
                    surface.removeFromSuperview()
                }
                frostSurface = nil
                return false
            }
            let surface: FrostSurface
            if let existing = surfaces.first {
                surface = existing
            } else {
                surface = FrostSurface(effect: UIBlurEffect(style: .systemUltraThinMaterial))
                surface.translatesAutoresizingMaskIntoConstraints = false
                surface.isUserInteractionEnabled = false
                surface.isAccessibilityElement = false
                surface.accessibilityElementsHidden = true
                surface.backgroundColor = .clear
                host.insertSubview(surface, belowSubview: bar)
                NSLayoutConstraint.activate([
                    surface.leadingAnchor.constraint(equalTo: host.leadingAnchor),
                    surface.trailingAnchor.constraint(equalTo: host.trailingAnchor),
                    surface.topAnchor.constraint(equalTo: host.topAnchor),
                    surface.bottomAnchor.constraint(equalTo: bar.bottomAnchor),
                ])
            }
            for extra in surfaces where extra !== surface {
                extra.owner = nil
                extra.removeFromSuperview()
            }
            surface.owner = self
            frostSurface = surface
            surface.alpha = 0.85
            // A navigation transition may reorder content. Keep only our own
            // surface immediately behind the bar, never change the bar alpha.
            if let barIndex = host.subviews.firstIndex(of: bar),
               let surfaceIndex = host.subviews.firstIndex(of: surface),
               surfaceIndex != barIndex - 1 {
                host.insertSubview(surface, belowSubview: bar)
            }
            return true
        }

        func restore() {
            if let item = item {
                for (slot, original, applied) in overrides where item[keyPath: slot] === applied {
                    item[keyPath: slot] = original
                }
            }
            overrides.removeAll()
            item = nil
            lastSolid = nil
            lastExternalFrost = nil
        }
        func applyIfAttached() {
            guard attached, let nav = navigationController else { return }
            var owner = parent
            while let candidate = owner, !nav.viewControllers.contains(where: { $0 === candidate }) {
                owner = candidate.parent
            }
            guard let page = owner else { return }
            let target = page.navigationItem
            let externalFrost = prepareFrost(on: nav, page: page)
            if item === target, lastSolid == solid, lastExternalFrost == externalFrost, !overrides.isEmpty,
               overrides.allSatisfy({ target[keyPath: $0.0] === $0.2 }) { return }
            restore()
            item = target
            lastSolid = solid
            lastExternalFrost = externalFrost
            let bar = nav.navigationBar
            let standard = bar.standardAppearance
            let scrollEdge = bar.scrollEdgeAppearance ?? standard
            // Snapshot the four UIKit fallbacks before writing any item slot.
            // The only overrides below are to the background, not title/button styles.
            let fallbacks: [(Slot, UINavigationBarAppearance)] = [
                (\.standardAppearance, standard),
                (\.scrollEdgeAppearance, scrollEdge),
                (\.compactAppearance, bar.compactAppearance ?? target.standardAppearance ?? standard),
                (\.compactScrollEdgeAppearance, bar.compactScrollEdgeAppearance ?? scrollEdge),
            ]
            for (slot, fallback) in fallbacks {
                let original = target[keyPath: slot]
                let base = original ?? fallback
                guard let style = base.copy() as? UINavigationBarAppearance else { continue }
                // Only this page's background changes. The public container
                // surface supplies the tuned frost; use native material only
                // if that host is unavailable, without double-stacking blur.
                style.backgroundEffect = solid || externalFrost ? nil : UIBlurEffect(style: .systemUltraThinMaterial)
                style.backgroundColor = solid ? .secondarySystemBackground : .clear
                style.backgroundImage = nil
                style.shadowColor = .clear
                style.shadowImage = nil
                target[keyPath: slot] = style
                if let installed = target[keyPath: slot] {
                    overrides.append((slot, original, installed))
                }
            }
        }
    }
}

// Shared separator-free panel for Tools, chat More and home row actions.
// UIKit owns anchoring, outside-tap dismissal and rotation; no window or timer is retained.
struct MinisToolbarMenuItem {
    let title: String
    let icon: String
    var attributes: UIMenuElement.Attributes = []
    var checked = false
    var action: () -> Void
}

@MainActor enum MinisToolbarMenu {
    private final class PanelReference {
        weak var controller: UIViewController?
        var choosing = false
    }

    static func present(from source: UIView, items: [MinisToolbarMenuItem]) {
        guard let window = source.window, var presenter = window.rootViewController,
              window.windowScene?.activationState == .foregroundActive, !items.isEmpty else { return }
        while let presented = presenter.presentedViewController {
            guard !presented.isBeingDismissed, !presented.isBeingPresented,
                  !(presented is MenuHost) else { return }
            presenter = presented
        }
        guard presenter.viewIfLoaded?.window === window else { return }
        let reference = PanelReference()
        let panel = MinisToolbarMenuPanel(items: items) { [weak source, weak window] action in
            guard let controller = reference.controller, !controller.isBeingDismissed,
                  !controller.isBeingPresented,
                  !reference.choosing else { return }
            reference.choosing = true
            controller.dismiss(animated: true) { [weak source, weak window] in
                guard let visibleWindow = source?.window, visibleWindow === window,
                      visibleWindow.windowScene?.activationState == .foregroundActive else { return }
                action?()
            }
        }
        let controller = MenuHost(panel: panel)
        reference.controller = controller
        controller.modalPresentationStyle = .popover
        let usableWidth = window.bounds.width - window.safeAreaInsets.left - window.safeAreaInsets.right
        let usableHeight = window.bounds.height - window.safeAreaInsets.top - window.safeAreaInsets.bottom
        let accessibleSize = source.traitCollection.preferredContentSizeCategory.isAccessibilityCategory
        let maximumWidth: CGFloat = accessibleSize ? 288 : 226
        let rowHeight = max(44, UIFontMetrics(forTextStyle: .subheadline).scaledValue(for: 44, compatibleWith: source.traitCollection))
        // Preserve the requested content dimensions. UIKit constrains them to
        // the available screen; the SwiftUI ScrollView handles long menus.
        let fullHeight = CGFloat(items.count) * rowHeight + 8
        let height = min(fullHeight, max(1, usableHeight - 96))
        controller.preferredContentSize = CGSize(width: min(maximumWidth, max(1, usableWidth - 24)), height: height)
        guard let popover = controller.popoverPresentationController else { return }
        popover.delegate = controller
        popover.sourceView = source
        popover.sourceRect = source.bounds
        popover.permittedArrowDirections = [.up, .down]
        // Keep native anchoring and present/dismiss; replace its drawing through
        // the public background class, not by clearing guessed UIKit subviews.
        popover.popoverBackgroundViewClass = MenuBackdrop.self
        popover.backgroundColor = .clear
        controller.view.accessibilityViewIsModal = true
        presenter.present(controller, animated: true)
    }

    /// The public background extension point owns the complete visible surface.
    /// This is a real material background, not the previous empty backdrop.
    private final class MenuBackdrop: UIPopoverBackgroundView {
        private let backdrop = UIVisualEffectView(effect: nil)
        private var offset: CGFloat = 0
        private var direction: UIPopoverArrowDirection = .unknown

        override var arrowOffset: CGFloat {
            get { offset }
            set { offset = newValue; setNeedsLayout() }
        }
        override var arrowDirection: UIPopoverArrowDirection {
            get { direction }
            set { direction = newValue; setNeedsLayout() }
        }
        override class func arrowBase() -> CGFloat { 0 }
        override class func arrowHeight() -> CGFloat { 0 }
        override class func contentViewInsets() -> UIEdgeInsets { .zero }

        override init(frame: CGRect) {
            super.init(frame: frame)
            configure()
        }
        required init?(coder: NSCoder) {
            super.init(coder: coder)
            configure()
        }

        private func configure() {
            backgroundColor = .clear
            isOpaque = false
            backdrop.layer.cornerRadius = 16
            backdrop.layer.cornerCurve = .continuous
            backdrop.clipsToBounds = true
            backdrop.isUserInteractionEnabled = false
            backdrop.isAccessibilityElement = false
            backdrop.accessibilityElementsHidden = true
            backdrop.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            backdrop.frame = bounds
            addSubview(backdrop)
            clearOwnShadow()
            NotificationCenter.default.addObserver(self, selector: #selector(reduceTransparencyChanged(_:)),
                name: UIAccessibility.reduceTransparencyStatusDidChangeNotification, object: nil)
            updateMaterial()
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            // No arrow gutter or content inset: the panel and its content use
            // one rectangle for both upward and downward presentations.
            backdrop.frame = bounds
            clearOwnShadow()
        }

        private func clearOwnShadow() {
            // Clear only our own default shadow, never a UIKit ancestor layer.
            layer.shadowOpacity = 0
            layer.shadowColor = UIColor.clear.cgColor
            layer.shadowRadius = 0
        }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            updateMaterial()
        }

        override func traitCollectionDidChange(_ previousTraitCollection: UITraitCollection?) {
            super.traitCollectionDidChange(previousTraitCollection)
            if previousTraitCollection?.accessibilityContrast != traitCollection.accessibilityContrast {
                updateMaterial()
            }
        }

        @objc private func reduceTransparencyChanged(_ notification: Notification) {
            updateMaterial()
        }

        private func updateMaterial() {
            let solid = UIAccessibility.isReduceTransparencyEnabled
                || traitCollection.accessibilityContrast == .high
            // Use native material translucency, not reduced alpha or a white fill.
            backdrop.effect = solid ? nil : UIBlurEffect(style: .systemUltraThinMaterial)
            backdrop.backgroundColor = solid ? .secondarySystemBackground : .clear
        }

    }

    private final class MenuHost: UIViewController, UIPopoverPresentationControllerDelegate {
        private let content: UIHostingController<MinisToolbarMenuPanel>

        init(panel: MinisToolbarMenuPanel) {
            content = UIHostingController(rootView: panel)
            super.init(nibName: nil, bundle: nil)
        }
        required init?(coder: NSCoder) { return nil }

        override func viewDidLoad() {
            super.viewDidLoad()
            view.backgroundColor = .clear
            view.isOpaque = false
            view.layer.cornerRadius = 16
            view.layer.cornerCurve = .continuous
            view.clipsToBounds = true
            addChild(content)
            content.view.backgroundColor = .clear
            content.view.isOpaque = false
            content.view.translatesAutoresizingMaskIntoConstraints = false
            view.addSubview(content.view)
            NSLayoutConstraint.activate([
                content.view.leadingAnchor.constraint(equalTo: view.leadingAnchor),
                content.view.trailingAnchor.constraint(equalTo: view.trailingAnchor),
                content.view.topAnchor.constraint(equalTo: view.topAnchor),
                content.view.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            ])
            content.didMove(toParent: self)
        }

        func adaptivePresentationStyle(for controller: UIPresentationController,
                                       traitCollection: UITraitCollection) -> UIModalPresentationStyle { .none }
    }
}

private struct MinisToolbarMenuPanel: View {
    let items: [MinisToolbarMenuItem]
    let choose: ((() -> Void)?) -> Void
    @ScaledMetric(relativeTo: .subheadline) private var rowHeight: CGFloat = 44

    var body: some View {
        ScrollView {
            VStack(spacing: 0) {
                ForEach(items.indices, id: \.self) { index in
                    let item = items[index]
                    let disabled = item.attributes.contains(.disabled)
                    let role: ButtonRole? = item.attributes.contains(.destructive) ? .destructive : nil
                    Button(role: role) { choose(item.action) } label: {
                        HStack(spacing: 12) {
                            Image(systemName: item.icon)
                                .font(.body)
                                .frame(width: 26)
                                .accessibilityHidden(true)
                            Text(verbatim: item.title)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .fixedSize(horizontal: false, vertical: true)
                            if item.checked {
                                Image(systemName: "checkmark")
                                    .font(.footnote.weight(.semibold))
                                    .accessibilityHidden(true)
                            }
                        }
                        .font(.body)
                        .foregroundStyle(disabled ? Color.secondary : (item.attributes.contains(.destructive) ? Color.red : Color.primary))
                        .padding(.horizontal, 14)
                        .padding(.vertical, 6)
                        .frame(minHeight: max(44, rowHeight))
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(MinisPressFeedbackStyle())
                    .disabled(disabled)
                    .accessibilityAddTraits(item.checked ? .isSelected : [])
                }
            }
            .padding(.vertical, 4)
        }
        .background(Color.clear)
        .ignoresSafeArea(.container)
        .accessibilityAction(.escape) { choose(nil) }
    }
}

/// The button itself anchors the popover, including when hosted in an iOS 15 toolbar.
struct MinisToolbarMenuTrigger: UIViewRepresentable {
    let image: UIImage?
    let accessibilityTitle: String
    /// UIKit representables do not use the SwiftUI label foreground style.
    /// Home supplies system blue explicitly; row callers keep inherited tint.
    var tintColor: UIColor? = nil
    /// List rows supply their stable identity; toolbar callers can omit it.
    var contextID: String? = nil
    let items: () -> [MinisToolbarMenuItem]

    @MainActor final class Coordinator: NSObject {
        var items: () -> [MinisToolbarMenuItem]
        var contextID: String?
        init(items: @escaping () -> [MinisToolbarMenuItem]) {
            self.items = items
        }

        @objc func open(_ sender: UIButton) {
            let expectedID = contextID
            let guardedItems = items().map { item -> MinisToolbarMenuItem in
                var guarded = item
                guarded.action = { [weak self] in
                    guard let self, self.contextID == expectedID else { return }
                    item.action()
                }
                return guarded
            }
            MinisToolbarMenu.present(from: sender, items: guardedItems)
        }
    }

    func makeCoordinator() -> Coordinator {
        let coordinator = Coordinator(items: items)
        coordinator.contextID = contextID
        return coordinator
    }

    static func dismantleUIView(_ button: UIButton, coordinator: Coordinator) {
        coordinator.contextID = nil
        button.removeTarget(coordinator, action: #selector(Coordinator.open(_:)), for: .touchUpInside)
    }

    func makeUIView(context: Context) -> UIButton {
        let button = UIButton(type: .system)
        button.addTarget(context.coordinator, action: #selector(Coordinator.open(_:)), for: .touchUpInside)
        return button
    }

    func updateUIView(_ button: UIButton, context: Context) {
        context.coordinator.items = items
        context.coordinator.contextID = contextID
        button.setImage(image, for: .normal)
        if let tintColor { button.tintColor = tintColor }
        button.accessibilityLabel = accessibilityTitle
    }

    @available(iOS 16.0, *)
    func sizeThatFits(_ proposal: ProposedViewSize, uiView: UIButton, context: Context) -> CGSize? {
        uiView.intrinsicContentSize
    }
}
