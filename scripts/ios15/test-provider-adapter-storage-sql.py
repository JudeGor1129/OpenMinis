#!/usr/bin/env python3
"""Real literal production SQL only; not Swift execution or an App restart."""
from pathlib import Path
import re, sqlite3, tempfile, unittest, uuid
R=Path(__file__).resolve().parents[2]
S=(R/'src/ios/Providers/ProviderAdapterBindingStorage.swift').read_text()
D=(R/'src/ios/Providers/ProviderConfigDB.swift').read_text()
Q={k:a or b for k,a,b in re.findall(r'static let (\w+SQL) = (?:"""(.*?)"""|"([^"\n]*)")',S,re.S)}
P=re.search(r'CREATE TABLE provider_instances \(.*?\n\s*\)',D,re.S).group()
U=re.search(r'INSERT INTO provider_instances\n.*?(?=\n\s*""")',D,re.S).group()
L=U.split('ON CONFLICT(id)',1)[0].replace('INSERT INTO','INSERT OR REPLACE INTO',1)
E=re.search(r'CREATE TABLE provider_model_entries \(.*?\n\s*\)',D,re.S).group()
PARAMS=('i','remote','openAI','apiKey',None,1,None,None,1,0,None,None,None,0,2,None,None,0)
assert len(Q)==10
RAW=b' {"bindingVersion":999,"future":[true,null]}\n'
class SQLTests(unittest.TestCase):
 def setUp(self):
  self.tmp=tempfile.TemporaryDirectory();self.path=Path(self.tmp.name)/'db'
  self.db=sqlite3.connect(self.path,isolation_level=None)
  self.db.execute('PRAGMA foreign_keys=ON');self.db.execute(P);self.db.execute(Q['createSQL'])
  self.db.execute("INSERT INTO provider_instances(id,label,provider_type,created_at,updated_at) VALUES('i','fixture','openAI',0,0)")
 def tearDown(self): self.db.close();self.tmp.cleanup()
 def slot(self,raw=None):
  token=str(uuid.uuid4());self.db.execute(Q['insertSQL'],('i',raw,token,1));return self.row()
 def row(self): return self.db.execute(Q['loadSQL'],('i',)).fetchone()
 def update(self,old,raw=RAW):
  return self.db.execute(Q['updateSQL'],('i',raw,str(uuid.uuid4()),2,old[1],old[0])).rowcount
 def clear(self,old):
  return self.db.execute(Q['clearSQL'],('i',str(uuid.uuid4()),3,old[1],old[0])).rowcount
 def delete(self):
  self.db.execute(Q['beginDeleteSQL'])
  try:
   self.db.execute(Q['deleteInstanceSQL'],('i',));self.db.execute(Q['deleteOrphanSQL'],('i',));self.db.execute(Q['finishDeleteSQL'])
  except sqlite3.Error:
   self.db.execute(Q['rollbackDeleteSQL']);self.db.execute(Q['finishDeleteSQL']);raise
 def test_runtime_join_without_side_effects(self):
  n=self.db.total_changes
  self.assertEqual(self.row(),(None,None,None))
  self.assertIsNone(self.db.execute(Q['loadSQL'],('absent',)).fetchone())
  self.assertEqual(n,self.db.total_changes)
  token=self.slot()[1]
  self.assertEqual(self.row(),(None,token,'i'))
 def test_adapter_parent_and_binding_rollback(self):
  values=list(PARAMS);values[0]='new';values[2]='customAdapter'
  self.db.execute('BEGIN IMMEDIATE');self.db.execute(U,values)
  self.db.execute(Q['insertSQL'],('new',None,str(uuid.uuid4()),0))
  row=self.db.execute(Q['loadSQL'],('new',)).fetchone()
  self.assertEqual(self.db.execute(Q['updateSQL'],('new',RAW,str(uuid.uuid4()),1,row[1],None)).rowcount,1)
  self.db.execute('ROLLBACK')
  self.assertIsNone(self.db.execute(Q['loadSQL'],('new',)).fetchone())
  self.assertEqual(self.db.execute('SELECT count(*) FROM provider_adapter_bindings').fetchone()[0],0)
  self.assertEqual(self.row(),(None,None,None))
 def test_adapter_rejected_sidecar_aborts_parent(self):
  values=list(PARAMS);values[0]='new';values[2]='customAdapter'
  self.db.execute("CREATE TRIGGER reject BEFORE INSERT ON provider_adapter_bindings BEGIN SELECT RAISE(ABORT,'fixture'); END")
  with self.assertRaises(sqlite3.IntegrityError):
   with self.db:
    self.db.execute('BEGIN IMMEDIATE');self.db.execute(U,values)
    self.db.execute(Q['insertSQL'],('new',RAW,str(uuid.uuid4()),0))
  self.assertIsNone(self.db.execute(Q['loadSQL'],('new',)).fetchone())
  self.assertEqual(self.row(),(None,None,None))
 def test_disk_reopen_exact_bytes(self):
  old=self.slot(RAW);self.db.close();self.db=sqlite3.connect(self.path,isolation_level=None)
  self.db.execute(Q['createSQL']);self.assertEqual(self.row(),old)
 def test_stable_empty_observation(self):
  old=self.slot();self.assertIsNone(old[0]);self.assertEqual(self.slot(),old)
 def test_first_save_requires_observed_token(self):
  empty=self.slot();self.assertEqual(self.update(empty),1);self.assertEqual(self.update(empty),0)
 def test_bound_cas_checks_bytes_and_token(self):
  old=self.slot(RAW)
  self.assertEqual(self.update((b'wrong',old[1])),0)
  self.assertEqual(self.update((old[0],str(uuid.uuid4()))),0)
  self.assertEqual(self.update(old),1)
 def test_empty_bound_clear_empty_aba(self):
  empty=self.slot();self.update(empty);bound=self.row();self.assertEqual(self.clear(bound),1)
  cleared=self.row();self.assertIsNone(cleared[0]);self.assertNotEqual(empty[1],cleared[1])
  self.assertEqual(self.update(empty),0);self.assertEqual(self.update(bound),0);self.assertEqual(self.update(cleared),1)
 def test_stale_clear_cannot_remove_new_value(self):
  old=self.slot(RAW);self.update(old);self.assertEqual(self.clear(old),0);self.assertIsNotNone(self.row()[0])
 def test_legacy_production_replace(self):
  old=self.slot(RAW)
  self.db.execute(L,PARAMS)
  self.assertEqual(self.row(),old)
 def test_explicit_delete_removes_both(self):
  self.slot(RAW);self.delete();self.assertIsNone(self.row())
  self.assertEqual(self.db.execute('SELECT count(*) FROM provider_adapter_bindings').fetchone()[0],0)
 def test_missing_parent_cleanup_removes_orphan_binding(self):
  self.slot(RAW)
  self.db.execute("DELETE FROM provider_instances WHERE id='i'")
  self.assertEqual(self.db.execute('SELECT count(*) FROM provider_adapter_bindings').fetchone()[0],1)
  self.delete()
  self.assertEqual(self.db.execute('SELECT count(*) FROM provider_adapter_bindings').fetchone()[0],0)
  self.assertFalse(self.db.in_transaction)
 def test_cleanup_failure_rolls_back_parent(self):
  old=self.slot(RAW)
  self.db.execute("CREATE TRIGGER reject_cleanup BEFORE DELETE ON provider_adapter_bindings BEGIN SELECT RAISE(ABORT,'fixture'); END")
  with self.assertRaises(sqlite3.IntegrityError):self.delete()
  self.assertEqual(self.row(),old);self.assertFalse(self.db.in_transaction)
 def test_nested_savepoint_outer_rollback(self):
  old=self.slot(RAW);self.db.execute('BEGIN IMMEDIATE');self.delete();self.db.execute('ROLLBACK');self.assertEqual(self.row(),old)
 def test_future_damaged_bytes_are_opaque(self):
  for raw in (RAW,b'broken JSON',b'\x00\xff'):
   self.db.execute('DELETE FROM provider_adapter_bindings');self.assertEqual(self.slot(raw)[0],raw)
 def test_constraints_reject_invalid_payloads(self):
  for raw in (b'',b'x'*131073,'text-not-blob'):
   with self.assertRaises(sqlite3.IntegrityError):self.slot(raw)
 def test_missing_parent_does_not_allocate_slot(self):
  self.db.execute(Q['insertSQL'],('absent',None,str(uuid.uuid4()),1))
  self.assertIsNone(self.db.execute(Q['loadSQL'],('absent',)).fetchone())
 def test_unknown_table_not_dropped_or_reset(self):
  self.db.execute('DROP TABLE provider_adapter_bindings')
  self.db.execute('CREATE TABLE provider_adapter_bindings(instance_id TEXT PRIMARY KEY,future_payload BLOB)')
  self.db.execute('INSERT INTO provider_adapter_bindings VALUES(?,?)',('i',RAW));self.db.execute(Q['createSQL'])
  with self.assertRaises(sqlite3.OperationalError):self.row()
  self.assertEqual(self.db.execute('SELECT future_payload FROM provider_adapter_bindings').fetchone()[0],RAW)
 def test_production_upsert_preserves_binding_and_child(self):
  old=self.slot(RAW);self.db.execute(E)
  self.db.execute("INSERT INTO provider_model_entries(id,provider_instance_id,base_model_json,updated_at) VALUES('entry','i','{}',1)")
  self.db.execute(U,PARAMS)
  self.assertEqual(self.row(),old)
  self.assertEqual(self.db.execute('SELECT id FROM provider_model_entries').fetchall(),[('entry',)])
 def test_legacy_replace_negative_control_cascades_child(self):
  self.slot(RAW);self.db.execute(E)
  self.db.execute("INSERT INTO provider_model_entries(id,provider_instance_id,base_model_json,updated_at) VALUES('entry','i','{}',1)")
  self.db.execute(L,PARAMS)
  self.assertEqual(self.db.execute('SELECT count(*) FROM provider_model_entries').fetchone()[0],0)
 def test_abort_does_not_commit_snapshot_cleanup(self):
  old=self.slot(RAW)
  self.db.execute("CREATE TRIGGER reject_update BEFORE UPDATE ON provider_instances BEGIN SELECT RAISE(ABORT,'fixture'); END")
  self.db.execute('BEGIN IMMEDIATE')
  try:
   self.db.execute('DELETE FROM provider_adapter_bindings');self.db.execute(U,PARAMS)
  except sqlite3.IntegrityError:self.db.execute('ROLLBACK')
  else:self.fail('Expected the actual SQLite trigger to reject UPDATE')
  self.assertEqual(self.row(),old)
 def test_ignore_reports_zero_changes_to_writer(self):
  self.slot(RAW)
  self.db.execute("CREATE TRIGGER ignore_update BEFORE UPDATE ON provider_instances BEGIN SELECT RAISE(IGNORE); END")
  self.assertEqual(self.db.execute(U,PARAMS).rowcount,0)
  self.assertEqual(self.db.execute('SELECT label FROM provider_instances').fetchone()[0],'fixture')
 def test_ignore_delete_keeps_parent_and_binding(self):
  old=self.slot(RAW)
  self.db.execute("CREATE TRIGGER ignore_delete BEFORE DELETE ON provider_instances BEGIN SELECT RAISE(IGNORE); END")
  helper=S[S.index('static func deleteInstance(db:'):S.index('private static func validateID')]
  self.assertIn('sqlite3_changes(db) == 1',helper)
  self.assertIn('SELECT 1 FROM provider_instances WHERE id = ?1',helper)
  self.db.execute(Q['beginDeleteSQL'])
  try:
   self.db.execute(Q['deleteInstanceSQL'],('i',))
   changed=self.db.execute('SELECT changes()').fetchone()[0]
   if changed != 1 and self.db.execute('SELECT 1 FROM provider_instances WHERE id=?',('i',)).fetchone():
    raise sqlite3.IntegrityError('parent delete was ignored')
   self.db.execute(Q['deleteOrphanSQL'],('i',))
   self.db.execute(Q['finishDeleteSQL'])
  except Exception:
   self.db.execute(Q['rollbackDeleteSQL']);self.db.execute(Q['finishDeleteSQL'])
  self.assertEqual(self.row(),old)
  self.assertEqual(self.db.execute('SELECT count(*) FROM provider_adapter_bindings').fetchone()[0],1)
  self.assertFalse(self.db.in_transaction)
 def test_busy_begin_does_not_modify_another_transaction(self):
  old=self.slot(RAW)
  other=sqlite3.connect(self.path,isolation_level=None,timeout=0)
  try:
   self.db.execute('BEGIN IMMEDIATE')
   with self.assertRaises(sqlite3.OperationalError):other.execute('BEGIN IMMEDIATE')
   self.assertFalse(other.in_transaction)
   self.assertTrue(self.db.in_transaction)
   self.db.execute('ROLLBACK');self.assertEqual(self.row(),old)
  finally:other.close()
 def test_failed_commit_can_roll_back_whole_snapshot(self):
  old=self.slot(RAW)
  self.db.execute('CREATE TABLE deferred_child(parent TEXT REFERENCES provider_instances(id) DEFERRABLE INITIALLY DEFERRED)')
  self.db.execute('BEGIN IMMEDIATE')
  self.db.execute(U,PARAMS)
  self.db.execute("INSERT INTO deferred_child VALUES('missing')")
  with self.assertRaises(sqlite3.IntegrityError):self.db.execute('COMMIT')
  self.assertTrue(self.db.in_transaction)
  self.db.execute('ROLLBACK');self.assertEqual(self.row(),old)
  self.assertEqual(self.db.execute('SELECT label FROM provider_instances').fetchone()[0],'fixture')
if __name__=='__main__':
 print('Production SQLite '+sqlite3.sqlite_version+'; SQL only, not Swift wrappers',flush=True)
 unittest.main(verbosity=2)
