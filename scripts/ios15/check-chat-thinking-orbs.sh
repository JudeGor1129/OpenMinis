#!/bin/sh
# Source gate for the Thinking Orbs status animation change.
#
# Two visible states moved to ThinkingOrbs: the session transcript's busy
# line and the model-status orb beside the navigation title. The orb renderer
# also gained a still-frame gate so a toolbar or list never runs a 60 Hz
# timeline in the background. These assertions pin the structure and the
# spacing contract that keeps the newest message near the composer.
set -eu

ROOT=$(cd "$(dirname "$0")/../.." && pwd)
ORB="$ROOT/src/ios/Shared/ThinkingOrb.swift"
VIEW="$ROOT/src/ios/Views/Chat/AIChatView.swift"
CONTENT="$ROOT/src/ios/Views/ContentView.swift"
COMPOSER="$ROOT/src/ios/Views/Chat/ChatInputBar.swift"
fail=0

check() {
    if grep -Fq "$2" "$1" 2>/dev/null; then
        printf 'PASS  %s\n' "$3"
    else
        printf 'FAIL  %s\n' "$3"
        fail=$((fail + 1))
    fi
}

forbid() {
    if grep -Fq "$2" "$1" 2>/dev/null; then
        printf 'FAIL  %s\n' "$3"
        fail=$((fail + 1))
    else
        printf 'PASS  %s\n' "$3"
    fi
}

# 1. Renderer lifecycle: no timeline while paused, inactive or disappeared.
check "$ORB" 'minimumInterval: 1.0 / 30.0' 'orb timeline capped at 30 fps'
check "$ORB" 'scenePhase == .active' 'orb runs only in an active scene'
check "$ORB" '@State private var isOnScreen = false' 'orb starts suspended'
check "$ORB" '.onDisappear { isOnScreen = false }' 'orb suspends after disappearing'
check "$ORB" 'if isRunning {' 'orb draws a still frame when not running'
check "$ORB" 'tint: Color? = nil' 'orb accepts an optional semantic tint'
check "$ORB" 'tintDepth' 'tinted ink keeps depth instead of a flat fill'

# Renderer-only source gate. Check the branch, not just the presence of a
# bitmap helper: a vector fallback on iOS 15 would restore per-mark paths.
python3 - "$ORB" <<'PY'
from pathlib import Path
import re, sys
src = re.sub(r'//[^\n]*', '', Path(sys.argv[1]).read_text())
canvas = src.split('Canvas { context, box in', 1)[1].split('static func rasterize', 1)[0]
vector, legacy = canvas.split('#available(iOS 16.0, *)', 1)[1].split('} else {', 1)
raster = src.split('static func rasterize', 1)[1].split('static func paint', 1)[0]
marks = src.split('private static func drawMarks', 1)[1].split('private static func tintDepth', 1)[0]
def require(ok, label):
    if not ok: raise SystemExit('FAIL  ' + label)
    print('PASS  ' + label)
require('!reduceMotion' in src and 'diameter != 0' in src and 'diameter.flatMap' in src and
        all(canvas.index(v) < canvas.index('resolved.frame(') for v in
            ('box.width.isFinite', 'box.height.isFinite', 'scale > 0', 't.isFinite')),
        'invalid dimensions and time guarded before geometry generation')
require('Self.paint(' in vector and 'Self.rasterize(' in legacy and legacy.count('context.draw(') == 1 and
        not re.search(r'\bPath\s*\(', legacy + raster) and
        not any(v in legacy + raster for v in ('Self.paint(', 'context.fill(', 'context.stroke(')) and
        'sprite.shading = .color(tint)' in legacy and 'side * displayScale' in legacy,
        'iOS 15 submits one display-scale sprite with semantic tint; modern Canvas stays vector')
require(raster.index('pixels.isFinite, pixels > 0') < raster.index('Int(min(pixels.rounded(.up), 256))') <
        raster.index('CGContext(data: nil, width: edge, height: edge') and 'bytesPerRow: edge * 4' in raster and
        'bitmap.scaleBy(x: scale, y: -scale)' in raster and 'bitmap.strokePath()' in raster and
        'bitmap.fillEllipse(in: rect)' in raster and 'bitmap.makeImage()' in raster,
        'bounded bitmap precedes single snapshot, retaining dots, edges and y-down orientation')
require(src.count('drawMarks(frame,') == 2 and marks.index('for line in frame.lines') < marks.index('for dot in frame.dots') and
        all('valid(' + v + ')' in marks for v in ('line.x1','line.y1','line.x2','line.y2','line.w','dot.x','dot.y','dot.r')) and
        all(v in marks for v in ('n.isFinite', 'white.isFinite', 'alpha.isFinite', 'alpha > 0', 'min(1, alpha)',
                                 'dot.z.isFinite', 'dot.r > 0', 'line.w > 0', 'ink(line.white, line.a)', 'ink(dot.white, dot.a)')),
        'both renderers validate coordinates, strokes, radii, ink and opacity in edge-first order')
PY

# 2. Navigation title: semantic status orb, driven by real turn state.
check "$VIEW" 'isPaused: !(vm.isProcessing || vm.isCompacting)' 'title orb animates only while a turn runs'
check "$VIEW" 'tint: isAuthed ? Color.green : Color.orange' 'title orb keeps the signed-in colour meaning'
check "$VIEW" 'vm.isCompacting ? .weaving : (vm.isProcessing ? .working : .breathing)' 'title orb design follows the phase'
check "$VIEW" 'isProcessing: vm.isProcessing,' 'title cache key carries turn start'
check "$VIEW" 'isCompacting: vm.isCompacting,' 'title cache key carries compaction'
forbid "$VIEW" '.fill(isAuthed ? Color.green : Color.orange)' 'plain status dot is gone'

# 3. Transcript busy line and waiting-for-model line share the same language.
check "$VIEW" 'ThinkingOrb(status.compacting ? .weaving : .working,' 'busy line uses the orb'
check "$VIEW" 'ThinkingOrb(.working, size: .small, speed: 0.8)' 'waiting-for-model line uses the orb'
check "$VIEW" 'ThinkingOrb(.weaving, size: .small, diameter: 12, speed: 0.8)' 'compaction divider uses the weaving orb'
check "$VIEW" 'LoadingDotsView(dotSize: 8)' 'session entry keeps its loading card'
check "$CONTENT" 'ThinkingOrb(.composing, size: .small, speed: 0.75)' 'AI Suggest uses the composing orb'
[ "$(grep -Fc 'ThinkingOrb(.composing, size: .small, diameter: 32, speed: 0.7)' "$CONTENT")" -eq 2 ] || {
    printf 'FAIL  %s\n' 'both session-title regeneration rows use the composing orb'
    fail=$((fail + 1))
}
check "$CONTENT" 'ThinkingOrb(.working, size: .small, diameter: 36, speed: 0.7)' 'file preview loading uses the working orb'
check "$CONTENT" 'ThinkingOrb(.working, size: .small, diameter: 36, speed: 0.7)' 'delete confirmation loading uses the working orb'
check "$CONTENT" 'exportProgress, p.total > 0' 'export count remains determinate and visible'
check "$COMPOSER" 'ProgressView()' 'input/composer progress remains unchanged'
check "$VIEW" 'ThinkingOrb(.searching, size: .small, diameter: 14, speed: 0.75)' 'file scan uses the small searching orb'
check "$VIEW" 'ThinkingOrb(.searching, size: .small, diameter: 12, speed: 0.75)' 'incremental file scan uses the small searching orb'

check "$VIEW" 'ThinkingOrb(.connecting, size: .small, speed: 0.65, tint: .yellow)' 'suspended task uses the connecting orb'

# No live client, dispatch, tool schema, setting, UI or project entry may
# survive. Retired skill ids and pairing paths are allowed only in migrations.
python3 - "$ROOT" <<'PY'
from pathlib import Path
import sys
root = Path(sys.argv[1])
source = root / 'src/ios'
failures = []
for p in source.rglob('*'):
    if p.suffix not in ('.swift', '.h', '.m', '.mm', '.pbxproj'):
        continue
    text = p.read_text()
    for marker in ('ictrl_call', 'ICTRLClient', 'BundledSkillCatalog'):
        if marker in text:
            failures.append(f'{p.relative_to(root)}: live reference {marker}')
for rel in ('src/ios/Agent/Chat/ICTRLClient.swift',
            'src/ios/Shared/BundledSkillCatalog.swift',
            'scripts/ios15/check-ictrl-client.sh'):
    if (root / rel).exists():
        failures.append(f'{rel}: retired file remains')
skills = (source / 'Agent/Session/SkillStore.swift').read_text()
cleanup = skills.split('private func removeRetiredBundledSkillLocally', 1)[1].split('// MARK:', 1)[0]
if 'importSource == .bundled' not in cleanup or 'dbDeleteSkill(id: skillId)' not in cleanup:
    failures.append('retired skill cleanup must be restricted to bundled skills')
if 'markDirty' in cleanup:
    failures.append('retired bundled skill cleanup must not broadcast a tombstone')
settings = (source / 'Views/Settings/ToolsSettingsView.swift').read_text()
migration = settings.split('static func migrateLegacyIfNeeded()', 1)[1]
if migration.index('retiredPairingFile') > migration.index('guard !d.bool(forKey: migrationKey)'):
    failures.append('retired pairing cleanup would be skipped on already-migrated installs')
if 'removeItem(at: retiredPairingFile)' not in migration:
    failures.append('retired pairing file is not removed')
workflow = (root / '.github/workflows/ios15.yml').read_text()
if 'check-ictrl-client.sh' in workflow:
    failures.append('retired integration gate remains in CI')
if failures:
    raise SystemExit('\n'.join(failures))
print('PASS  no live iCTRL product references; upgrade cleanup preserves user-imported skills')
PY

# 4. Latest-message spacing: one tail spacer, message gaps preserved.
check "$VIEW" 'LazyVStack(alignment: .leading, spacing: 0)' 'legacy stack owns spacing per row'
check "$VIEW" '.padding(.top, (message.id == rows.last?.id && !status.running)' 'newest row drops the tail gap'
check "$VIEW" 'bottomInset: inputBarHeight + floatingBarHeight + 8' 'tail inset is composer plus 8pt'
forbid "$VIEW" 'bottomInset: inputBarHeight + floatingBarHeight + 32' 'old 32pt tail inset is gone'

# 5. ProgressView must not reappear in the two converted busy states.
busy=$(sed -n '/if status.running {/,/^                        }$/p' "$VIEW" | head -20)
if printf '%s' "$busy" | grep -Fq 'ProgressView()'; then
    printf 'FAIL  %s\n' 'transcript busy line has no ProgressView'
    fail=$((fail + 1))
else
    printf 'PASS  %s\n' 'transcript busy line has no ProgressView'
fi

if [ "$fail" -ne 0 ]; then
    printf '\n%d Thinking Orbs gate check(s) failed\n' "$fail"
    exit 1
fi
printf '\nThinking Orbs status animation gate passed\n'
