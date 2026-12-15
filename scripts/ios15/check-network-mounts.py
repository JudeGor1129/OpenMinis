#!/usr/bin/env python3
"""Focused source/model checks, NOT Swift compilation or iOS runtime tests."""
import copy
import os
from pathlib import Path
import re
import tempfile
import threading
import unittest
import uuid

ROOT = Path(__file__).resolve().parents[2]
SETTINGS = ROOT / 'src/ios/Views/Settings'
STORE = (SETTINGS / 'NetworkMountStore.swift').read_text()
EDITOR = (SETTINGS / 'NetworkMountEditorView.swift').read_text()
FOLDERS = (SETTINGS / 'MountedFoldersSettingsView.swift').read_text()


def section(start, end, text=STORE):
    return text.split(start, 1)[1].split(end, 1)[0]


def ordered(text, *needles):
    positions = [text.index(x) for x in needles]
    return positions == sorted(positions)


class LifecycleModel:
    def __init__(self):
        self.lock = threading.Lock()
        self.state = dict(config=True, credential=True, cache=True, go=True, attached=True)
        self.events = []

    def remove(self, rc):
        with self.lock:
            self.events.append('unmount')
            if rc:
                return False
            for key in ('attached', 'go', 'cache', 'config', 'credential'):
                self.state[key] = False
                self.events.append(key)
            return True

    def activate(self, configured=True):
        with self.lock:
            if not self.state['config'] or not configured:
                return
            self.state['go'] = self.state['attached'] = True


class Checks(unittest.TestCase):
    def test_busy_and_all_unmount_errors_preserve_resources(self):
        for rc in (-16, -5, -19, -22):
            m = LifecycleModel()
            before = copy.deepcopy(m.state)
            self.assertFalse(m.remove(rc))
            self.assertEqual(before, m.state)
            self.assertEqual(m.events, ['unmount'])

    def test_success_and_stale_activate_model(self):
        m = LifecycleModel()
        self.assertTrue(m.remove(0))
        threads = [threading.Thread(target=m.activate) for _ in range(24)]
        for t in threads:
            t.start()
        for t in threads:
            t.join(timeout=2)
            self.assertFalse(t.is_alive())
        self.assertFalse(any(m.state.values()))

    def test_config_failure_never_attaches_model(self):
        m = LifecycleModel()
        m.state['go'] = m.state['attached'] = False
        m.activate(configured=False)
        self.assertFalse(m.state['attached'])

    def test_removal_order_source(self):
        s = section('fileprivate static func deactivateLocked', 'static func isAttached')
        self.assertTrue(ordered(s, 'netfsUnmount(', 'guard err == 0 else', 'MinisNetfsRemove(', 'attached.removeValue', 'removeItem('))
        s = section('func remove(id: String) throws', '// MARK: Parameters')
        self.assertTrue(ordered(s, 'try Self.validate(list)', 'try NetworkMountActivator.deactivateLocked', 'list.remove(at:', 'try setEntries(list)', 'Self.deleteSecret'))

    def test_lock_and_stale_snapshot_source(self):
        self.assertIn('private static let operationLock = NSLock()', STORE)
        for needle in ('withOperation { activateLocked(e) }', 'withOperation { reconfigureLocked(e) }', 'try withOperation { try deactivateLocked(e) }'):
            self.assertIn(needle, STORE)
        for method in ('activateLocked', 'reconfigureLocked', 'deactivateLocked'):
            s = section('fileprivate static func ' + method, '\n    }')
            self.assertIn('NetworkMountStore.shared.snapshot', s)
            self.assertIn('list.contains(e)', s)

    def test_configuration_unlock_and_mount_source(self):
        s = section('fileprivate static func activateLocked', 'static func reconfigure(')
        self.assertTrue(ordered(s, 'guard isConfigured(e) || configureLocked(e) else', 'guard ensurePlaceholder', 'netfsMount(', 'if err == 0 {'))
        self.assertNotIn('err == 0 || err == -16', STORE)
        self.assertIn('activateAll()', section('private static func retryAfterUnlock', 'private static func isConfigured'))
        self.assertIn('return rc == 0', section('private static func configureLocked', 'private static func ensurePlaceholder'))

    def test_decoded_list_validation_source(self):
        s = section('static func decode(', 'static func encode(')
        for needle in ('try validate(list)', 'list.count <= maxCount', 'isValidID(e.id)', 'ids.insert(e.id.lowercased())', 'isValidName(e.name)', 'names.insert(nameKey)'):
            self.assertIn(needle, s)
        for bad in ('../outside', '', 'test-' + str(uuid.uuid4())):
            with self.assertRaises(ValueError):
                uuid.UUID(bad)

    def test_path_guards_source_and_symlink_fixture(self):
        s = section('static func checkedPath', '// MARK: Keychain')
        for needle in ('target.path.hasPrefix(prefix)', 'lstat(current.path', 'errno == ENOENT', 'mode_t(S_IFDIR)', 'NetworkMountParams.isValidID(id)'):
            self.assertIn(needle, s)
        with tempfile.TemporaryDirectory() as directory:
            base = Path(directory)
            (base / 'real').mkdir()
            (base / 'link').symlink_to(base / 'real', target_is_directory=True)
            (base / 'dangling').symlink_to(base / 'missing')
            for name in ('link', 'dangling'):
                self.assertTrue(os.path.islink(base / name))
                self.assertNotEqual(os.lstat(base / name).st_mode & 0o170000, 0o040000)

    def test_placeholder_source(self):
        s = section('private static func ensurePlaceholder', 'private static func removePlaceholder')
        self.assertIn('-> Bool', s)
        self.assertEqual(s.count('contentsOfDirectory(atPath: host.path).isEmpty'), 2)
        self.assertTrue(ordered(s, 'createDirectory(', '} catch {', 'return false\n        }', 'ensureParentDirsInMetaDB', 'ensureFakefsMetadata', 'return true'))

    def test_public_callers_and_import(self):
        self.assertIn('import Combine', STORE)
        self.assertIn('try NetworkMountStore.shared.remove(id: e.id)', EDITOR)
        self.assertIn('try network.remove(id: entry.id)', FOLDERS)
        self.assertIn('try NetworkMountStore.shared.clearCaches(id: e.id)', EDITOR)
        self.assertIn('configJSON(id: UUID().uuidString', EDITOR)
        self.assertIn('errorText = error.localizedDescription', FOLDERS)

    def test_source_delimiter_smoke(self):
        # Lexical smoke check only; interpolation/types/actors require Swift CI.
        for text in (STORE, EDITOR, FOLDERS):
            stripped = re.sub(r'//[^\n]*|/\*.*?\*/|"(?:\\.|[^"\\])*"', '', text, flags=re.S)
            stack = []
            for char in stripped:
                if char in '({[':
                    stack.append(char)
                elif char in ')}]':
                    self.assertTrue(stack)
                    self.assertEqual(stack.pop(), dict(zip(')}]', '({['))[char])
            self.assertFalse(stack)


if __name__ == '__main__':
    unittest.main(verbosity=2)
