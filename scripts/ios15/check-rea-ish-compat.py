#!/usr/bin/env python3
"""Hermetic REA compatibility adapter tests; no REA/Ghidra runtime claim."""
import importlib.util, json, pathlib, tempfile, unittest, zipfile, subprocess, shutil
ROOT=pathlib.Path(__file__).resolve().parent
spec=importlib.util.spec_from_file_location('compat',ROOT/'rea-ish-compat.py')
M=importlib.util.module_from_spec(spec);spec.loader.exec_module(M)
PLAIN='dist/ghidra/GhidraJavaSelection.js'
SOURCE=b'const env={_JAVA_OPTIONS: "", JAVA_TOOL_OPTIONS: "", JDK_JAVA_OPTIONS: "", GHIDRA_JAVA_OPTIONS: ""};\n'
class CompatibilityTests(unittest.TestCase):
 def setUp(self):
  self.t=tempfile.TemporaryDirectory()
  # macOS TMPDIR can live below /var -> /private/var. Canonicalize only
  # the fixture root; real overlay paths must still pass production checks.
  self.r=pathlib.Path(self.t.name).resolve(strict=True)
  (self.r/'package.json').write_text(json.dumps({'name':'rea-agents','version':'7.0.0'}))
  p=self.r/PLAIN;p.parent.mkdir(parents=True);p.write_bytes(SOURCE)
  self.hashes={PLAIN:M.sha(SOURCE)}
 def tearDown(self):self.t.cleanup()
 def test_plan_no_mutation(self):
  _,rows=M.plan(self.r,self.hashes);self.assertFalse(rows[0][3]);self.assertEqual((self.r/PLAIN).read_bytes(),SOURCE)
  self.assertIn(b'minisIshJavaOptions(platform, javaHome)',rows[0][2])
  self.assertIn(b'JDK_JAVA_OPTIONS: ""',rows[0][2]);self.assertIn(b'_JAVA_OPTIONS: ""',rows[0][2])
  self.assertIn(b'JAVA_TOOL_OPTIONS: minisIshJavaOptions(platform, javaHome)',rows[0][2])
 def test_wrong_hash_refused(self):
  with self.assertRaisesRegex(ValueError,'SHA-256'):M.plan(self.r,{PLAIN:'0'*64})
  self.assertEqual((self.r/PLAIN).read_bytes(),SOURCE)
 def test_version_refused(self):
  (self.r/'package.json').write_text('{"name":"rea-agents","version":"7.0.1"}')
  with self.assertRaises(ValueError):M.plan(self.r,self.hashes)
 def test_unknown_modified_file_refused(self):
  (self.r/PLAIN).write_bytes(SOURCE+b'changed')
  with self.assertRaises(ValueError):M.plan(self.r,self.hashes)
 def test_idempotent_partial_apply(self):
  backup=self.r/'.minis-ish-originals-v1'/PLAIN;backup.parent.mkdir(parents=True);backup.write_bytes(SOURCE)
  (self.r/PLAIN).write_bytes(M.patched(PLAIN,SOURCE))
  _,rows=M.plan(self.r,self.hashes);self.assertTrue(rows[0][3])
 def test_after_patch_drift_refused(self):
  backup=self.r/'.minis-ish-originals-v1'/PLAIN;backup.parent.mkdir(parents=True);backup.write_bytes(SOURCE)
  (self.r/PLAIN).write_bytes(M.patched(PLAIN,SOURCE)+b'changed')
  with self.assertRaisesRegex(ValueError,'unrecognized'):M.plan(self.r,self.hashes)
 def test_symlink_refused(self):
  (self.r/'other').write_bytes(SOURCE);(self.r/PLAIN).unlink();(self.r/PLAIN).symlink_to(self.r/'other')
  with self.assertRaisesRegex(ValueError,'unsafe'):M.plan(self.r,self.hashes)
 def test_escaping_backup_refused(self):
  with tempfile.TemporaryDirectory() as t:
   (self.r/'.minis-ish-originals-v1').symlink_to(t,target_is_directory=True)
   with self.assertRaisesRegex(ValueError,'unsafe backup'):M.plan(self.r,self.hashes)
 def test_unknown_helper_refused(self):
  (self.r/M.HELPER_PATH).write_text('not ours')
  with self.assertRaisesRegex(ValueError,'helper'):M.plan(self.r,self.hashes)
 def test_ambiguous_and_missing_anchor(self):
  for s in (b'none',SOURCE+SOURCE):
   with self.assertRaisesRegex(ValueError,'anchor'):M.patched(PLAIN,s)
 def test_probe_keeps_owned_command_and_timeout_override(self):
  s=b'await prepareOwnedCommand(); timeoutMs: options.timeoutMs ?? 5000, await runOwnedCommand(); retainOwnedCommandCleanup();'
  out=M.patched('dist/ghidra/GhidraJavaProbe.js',s)
  self.assertIn(b'options.timeoutMs ?? minisIshJavaProbeTimeout()',out)
  for word in (b'prepareOwnedCommand()',b'runOwnedCommand()',b'retainOwnedCommandCleanup()'):self.assertIn(word,out)
 def test_launcher_keeps_windows_flags_and_passes_selected_jdk(self):
  s=b'ghidraHeadlessJavaOptions(paths.homeRoot, paths.tempRoot, platform); const ghidraHeadlessJavaOptions = (homeRoot, tempRoot, platform) => { return { JDK_JAVA_OPTIONS: "", GHIDRA_HEADLESS_JAVA_OPTIONS: "" }; };'
  out=M.patched('dist/ghidra/GhidraLauncher.js',s)
  self.assertIn(b'platform, javaHome)',out);self.assertIn(b'minisIshJavaOptions(platform, javaHome)',out)
 def test_modules_are_direct_arguments_only(self):
  s=b'arguments: [...vmArguments, ...isolatedProperties]; rejectJvmPlatformOverrides(vmArguments);'
  out=M.patched('dist/ghidra/GhidraJavaLaunch.js',s)
  self.assertEqual(out.count(b'...minisIshJavaModuleArguments(options.platform, selectedJavaHome)'),1)
  self.assertIn(b'rejectJvmPlatformOverrides(vmArguments)',out)
  fixed=M.HELPER.split('export const minisIshJavaOptions = ',1)[1].split('\n',1)[0]
  self.assertNotIn('--patch-module',fixed)
  self.assertIn('--patch-module=',M.HELPER)
 def overlay(self):
  j=self.r/'jdk';o=self.r/'overlay';(j/'jmods').mkdir(parents=True)
  for n in M.MODULES:
   (o/n).mkdir(parents=True);(o/n/'Example.class').write_bytes(b'class-bytes')
   with zipfile.ZipFile(j/'jmods'/(n+'.jmod'),'w') as z:z.writestr('classes/Example.class',b'class-bytes');z.writestr('classes/module-info.class',b'descriptor')
  return j,o
 def test_overlay_verified_from_jmod(self):
  j,o=self.overlay();self.assertEqual(len(M.verify_overlay(j,o)),3)
 def test_overlay_corruption_refused(self):
  j,o=self.overlay();(o/M.MODULES[0]/'Example.class').write_bytes(b'corrupt')
  with self.assertRaisesRegex(ValueError,'mismatch'):M.verify_overlay(j,o)
 def test_overlay_missing_file_refused(self):
  j,o=self.overlay();(o/M.MODULES[0]/'Example.class').unlink()
  with self.assertRaisesRegex(ValueError,'incomplete'):M.verify_overlay(j,o)
 def test_overlay_module_symlink_refused(self):
  j,o=self.overlay();module=o/M.MODULES[0];actual=module.with_name('real-module')
  module.rename(actual);module.symlink_to(actual,target_is_directory=True)
  with self.assertRaisesRegex(ValueError,'unsafe/missing overlay'):M.verify_overlay(j,o)
 def test_helper_javascript_syntax_and_non_target_noop(self):
  node=shutil.which('node')
  if not node:self.skipTest('Node unavailable; CI full app still required')
  helper=self.r/'helper.mjs';helper.write_text(M.HELPER)
  subprocess.run([node,'--check',str(helper)],check=True,capture_output=True)
  code='import {minisIshJavaOptions as f} from '+json.dumps(helper.as_uri())+'; if(f("darwin","/missing")!=="" || f("linux",undefined)!=="") throw Error("unexpected injection");'
  subprocess.run([node,'--input-type=module','-e',code],check=True,capture_output=True)
if __name__=='__main__':unittest.main(verbosity=2)
