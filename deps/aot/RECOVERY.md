# AOJIT run16 selected-source recovery (historical)

**Not a build input for iSH 8a61cd5.** Use the original run28 recorder ZIP
as described in README.md. The old recovery importer rejects the new lock.
The original lock is preserved in `scripts/ios15/fixtures/aojit-run16.images.lock.json`
only for offline recovery tests. The notes below refer to the old revision.

This is a dependency-only recovery, not a Minis App release or a replacement
claim for the original recorder ZIP.

The original run16 Actions artifact is no longer available. The 25 previously
imported assembly sources were preserved locally, and each still matches the
original `images.lock.json` SHA-256, byte length and header metadata. The
original lock and `tools/import_recorder.py` remain byte-for-byte unchanged.

## Independent archive

- Repository: `JudeGor1129/OpenMinis`
- Dependency prerelease: `aojit-run16-recovery-20261212` (not Latest)
- Asset: `aojit-run16-selected25-recovery-20261212.zip`
- Bytes: `60916225`
- SHA-256: `e35c74c270e079e2cddf8e92f6a98214844baadb0010a5cf3dda9669bdc0708d`
- Contents: exactly the 25 canonical `images[].file` basenames, no directories,
  excluded modules, object files, or executable application artifacts.
- The independent `recovery.lock.json` pins the archive, release/asset IDs,
  tag source commit, and complete original-lock digest.

The original full ZIP, its 3 excluded sources and 28 object files are NOT
reconstructed or reverified. Their original metadata stays intact for provenance
and for the unchanged original importer if the original ZIP becomes available.

## Explicit use

```sh
python3 -B scripts/ios15/fetch-aojit-recorder.py --recovery --output /tmp/recovery.zip
python3 -B deps/aot/tools/import_recovery.py /tmp/recovery.zip
```

Without `--recovery`, the fetcher retains the old recorder-artifact path. There
is no automatic downgrade after a missing artifact or failed validation.
Recovery downloads are public and send no credentials. Metadata, tag identity,
archive size/hash, member set/types/size/hash and original header metadata must
all pass before source installation. Unknown existing destinations are refused.
Installation failures attempt rollback; incomplete rollback preserves backups.
Run in an isolated, non-concurrent checkout, as in CI. Process termination and
cross-process races are not promised to be transactionally recoverable.

Offline tests run real production code with tiny synthetic archives and fake
HTTP transport; no guest code executes. They do not constitute iOS build, JIT
permission, native mapping/execution, crash recovery or performance validation.
