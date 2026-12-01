//
//  RootfsManager.swift
//  MinisApp
//
//  Manages Alpine Linux rootfs installation and paths
//

import Foundation
import Compression
import SQLite3

class RootfsManager {
    static let shared = RootfsManager()
    private let logger = AppLogger(category: "RootfsManager")

    /// [T-mcp-cli-help-and-readonly-ios] Guest path of the bundled minis-mcp-cli
    /// Python lib. Its files are mounted read-only (see applyDefaultMountOverlay).
    private static let mcpCliLibDir = "/usr/local/lib/minis-mcp-cli"
    private static let mcpCliLibPrefix = "/usr/local/lib/minis-mcp-cli/"

    private let reToolsLifecycle = RootfsREToolsLifecycle()

    /// [T-rootfs-reset-terminal-crash] Set when `reset()` is about to discard
    /// the mounted rootfs directory (including a possible partial deletion). The `ISHKernel` singleton boots exactly once per
    /// process and irreversibly becomes PID 1 via `become_first_process()`, so
    /// after a reset it is still `isBooted == true` but its fakefs is mounted
    /// against a `data/`/`meta.db` tree that no longer exists on disk. Reusing
    /// that stale mount (skipping install+boot because `isBooted` is true)
    /// crashes on the next `executeCommand`. Once this flag is set, the terminal
    /// must refuse to start a shell until the app is relaunched — there is no
    /// in-process way to un-boot or re-mount the kernel. Never cleared within a
    /// process lifetime; it is reset naturally on the next cold launch.
    var didResetWhileBooted: Bool { reToolsLifecycle.didResetWhileBooted }

    private init() {}

    var rootfsPath: URL {
        let documents = ContainerLocator.documentsDirectory
        return documents.appendingPathComponent("alpine-rootfs")
    }

    var dataPath: URL {
        return rootfsPath.appendingPathComponent("data")
    }

    /// Current rootfs architecture tag — change this when switching guest arch
    private let currentArch = "aarch64"

    private var archTagPath: URL {
        return rootfsPath.appendingPathComponent(".arch")
    }

    var isInstalled: Bool {
        guard FileManager.default.fileExists(atPath: dataPath.path) else { return false }
        // Check architecture matches
        guard let tag = try? String(contentsOf: archTagPath, encoding: .utf8) else { return false }
        return tag.trimmingCharacters(in: .whitespacesAndNewlines) == currentArch
    }

    /// Reserve a lease before dispatch. Returns false without starting a read
    /// when another refresh or a rootfs mutation already owns the lease.
    func refreshREToolsStatus(
        includeRuntime: Bool, completion: @escaping (RootfsREToolsStatus) -> Void
    ) -> Bool {
        reToolsLifecycle.refresh(read: { self.reToolsStatus(includeRuntime: includeRuntime) }, publish: completion)
    }

    /// Runs only under the refresh lease, off the main queue. Never boots the
    /// guest, launches REA/JVM, or treats files as proof of connectivity.
    private func reToolsStatus(includeRuntime: Bool) -> RootfsREToolsStatus {
        let installed = isInstalled && !didResetWhileBooted
        var identity: RootfsREToolsStatus.RuntimeIdentity = .notChecked
        if didResetWhileBooted {
            identity = .restartRequired
        } else if reToolsLifecycle.hasUnconfirmedProbeExit {
            identity = .probeNeedsRestart
        } else if includeRuntime && installed {
            if !ISHKernel.shared.isBooted {
                identity = .notBooted
            } else {
                let result = ISHShellExecutor.executeCommandSync(
                    RootfsREToolsProbe.identityCommand, timeout: 5, lineCallback: nil
                )
                if result.error == .timeout || result.error == .cancelled {
                    // The executor may finalize bookkeeping before the guest
                    // has exited. Never delete its fakefs on that assumption.
                    reToolsLifecycle.recordUnconfirmedProbeExit()
                    identity = .probeNeedsRestart
                } else {
                    identity = result.exitCode == 0 && result.error.rawValue == 0
                        ? RootfsREToolsProbe.parseIdentity(result.output) : .unavailable
                }
            }
        }
        return RootfsREToolsProbe.snapshot(
            dataPath: dataPath, rootfsInstalled: installed && isInstalled && !didResetWhileBooted,
            identity: didResetWhileBooted ? .restartRequired : identity
        )
    }

    /// Why `isInstalled` came back false, as a short loggable string.
    ///
    /// [T-rootfs-arch-tag-observability] `isInstalled` collapses several very
    /// different situations into one `false`, and the caller that acts on it
    /// (`installIfNeeded`) then deletes the whole rootfs. When that happened on
    /// a test device on 2026-08-21, the logs could not say WHICH condition had
    /// tripped — the rootfs had booted fine hours earlier, so the arch tag went
    /// missing at some point in between and nothing recorded it. This
    /// distinguishes the cases so the next occurrence is diagnosable rather
    /// than another forensic reconstruction.
    private func archTagDiagnostic() -> String {
        let fm = FileManager.default
        if !fm.fileExists(atPath: dataPath.path) { return "data-dir-missing" }
        if !fm.fileExists(atPath: archTagPath.path) { return "arch-file-missing" }
        do {
            let raw = try String(contentsOf: archTagPath, encoding: .utf8)
            let tag = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if tag.isEmpty { return "arch-file-empty" }
            return tag == currentArch ? "ok(\(tag))" : "arch-mismatch(found=\(tag) want=\(currentArch))"
        } catch {
            // Exists but unreadable — permissions, or a partially written file.
            return "arch-file-unreadable(\(error.localizedDescription))"
        }
    }

    /// Get the existing rootfs directory out of the way so a fresh copy can be
    /// installed at `rootfsPath`.
    ///
    /// [T-rootfs-undeletable-blocks-install] Tries a plain recursive delete
    /// first, and if that fails, MOVES the tree aside instead of giving up.
    ///
    /// Why the fallback is necessary: a recursive delete has to traverse every
    /// entry, so one unreachable entry anywhere in the tree fails the whole
    /// operation. Observed on a device on 2026-08-21 — a leftover test tree
    /// under `data/root/` nested ~10 levels of 80-character directory names
    /// deep pushed absolute paths past PATH_MAX (1024), and `removeItem` failed
    /// with POSIX 63 ENAMETOOLONG ("File name too long"), surfaced by
    /// Foundation as the thoroughly misleading "the file name
    /// \"alpine-rootfs\" is invalid". Because the old code let that error
    /// propagate, `installIfNeeded()` aborted BEFORE unzipping, so the rootfs
    /// could never be reinstalled: every launch retried the same delete, hit
    /// the same error, and iSH stayed permanently unbootable. Reinstalling from
    /// the UI did not help either — that button calls this very function.
    ///
    /// `rename(2)` only touches the directory ENTRY, never the contents, so it
    /// is unaffected by anything pathological inside — depth, name length, or
    /// permissions. Moving the tree aside therefore succeeds where deleting it
    /// cannot, and the install can proceed. We then attempt a best-effort
    /// cleanup of the moved-aside tree; if that also fails the tree is left in
    /// place (leaking disk) rather than blocking the user, and is logged so it
    /// can be reclaimed later.
    private func discardOldRootfs() throws {
        let fm = FileManager.default
        do {
            try fm.removeItem(at: rootfsPath)
            return
        } catch {
            let ns = error as NSError
            logger.warning(
                "[Rootfs] delete failed for \(rootfsPath.path) — "
                + "domain=\(ns.domain) code=\(ns.code) "
                + "underlying=\(String(describing: ns.userInfo[NSUnderlyingErrorKey])) "
                + "desc=\(error.localizedDescription). Falling back to move-aside."
            )
        }

        // Same parent directory: rename(2) cannot cross filesystems, and a
        // Documents -> tmp move would risk EXDEV on some configurations.
        let parent = rootfsPath.deletingLastPathComponent()
        let stamp = Int(Date().timeIntervalSince1970)
        let aside = parent.appendingPathComponent(".alpine-rootfs-broken-\(stamp)")
        do {
            try fm.moveItem(at: rootfsPath, to: aside)
            logger.warning("[Rootfs] moved undeletable rootfs aside to \(aside.lastPathComponent); install will continue")
        } catch {
            // Nothing left to try: we can neither delete nor move the old tree,
            // so installing on top of it would produce a mixed-version rootfs.
            // Fail loudly rather than silently corrupting it.
            logger.error("[Rootfs] move-aside ALSO failed for \(rootfsPath.path): \(error.localizedDescription)")
            throw error
        }

        // Best-effort reclaim. Expected to fail for exactly the reason the
        // original delete did; that is acceptable — correctness (a working
        // rootfs) matters more than the disk this leaks.
        //
        // [review] Also retry EVERY previously stranded tree, not just the one
        // we just created. The name is timestamped, so each occurrence makes a
        // new directory; without this sweep a device that hits this repeatedly
        // accumulates one full rootfs copy per occurrence with nothing ever
        // reclaiming them. A retry is worth attempting because the usual reason
        // the delete failed is a path that is too long *from this container's
        // prefix* — after an app container migration the prefix changes, and a
        // tree that was undeletable before can become deletable.
        for name in (try? fm.contentsOfDirectory(atPath: parent.path)) ?? []
        where name.hasPrefix(".alpine-rootfs-broken-") {
            let stranded = parent.appendingPathComponent(name)
            if (try? fm.removeItem(at: stranded)) != nil {
                logger.info("[Rootfs] reclaimed stranded \(name)")
                continue
            }
            let bytes = (try? stranded.resourceValues(forKeys: [.totalFileAllocatedSizeKey]))?
                .totalFileAllocatedSize ?? 0
            logger.warning(
                "[Rootfs] could not reclaim \(name) (~\(bytes) bytes); "
                + "left on disk. Delete it from the guest shell (paths are short there) "
                + "or via Files if space is needed."
            )
        }
    }

    func installIfNeeded() throws {
        try reToolsLifecycle.beginMutation()
        defer { reToolsLifecycle.endMutation() }

        if FileManager.default.fileExists(atPath: rootfsPath.path) && !isInstalled {
            logger.warning("[Rootfs] arch tag missing or mismatched — will delete and reinstall \(currentArch). archTag=\(archTagDiagnostic()) path=\(rootfsPath.path)")
            try discardOldRootfs()
        }

        guard !isInstalled else {
            logger.info("[Rootfs] already installed (\(currentArch)) at \(rootfsPath.path)")
            return
        }

        guard let zipURL = Bundle.main.url(forResource: "alpine-rootfs", withExtension: "zip") else {
            throw NSError(
                domain: "RootfsManager",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: "alpine-rootfs.zip not found in bundle"]
            )
        }

        logger.info("[Rootfs] installing from \(zipURL.path)")

        // Create destination directory
        try FileManager.default.createDirectory(
            at: rootfsPath,
            withIntermediateDirectories: true,
            attributes: nil
        )

        // Unzip using custom ZIP reader
        try unzipFile(at: zipURL, to: rootfsPath)

        // Write architecture tag so we detect mismatches on future launches
        try currentArch.write(to: archTagPath, atomically: true, encoding: .utf8)

        // Pre-create /var/minis/ shared directory structure
        let minisSubdirs = ["var/minis/attachments", "var/minis/offloads", "var/minis/workspace", "var/minis/skills", "var/minis/shared"]
        for subdir in minisSubdirs {
            let dirPath = dataPath.appendingPathComponent(subdir)
            try? FileManager.default.createDirectory(at: dirPath, withIntermediateDirectories: true)
        }

        // Flag fresh install so first-boot tasks (e.g. mirror auto-detect) can trigger.
        UserDefaults.standard.set(true, forKey: "rootfs.freshInstall")

        logger.info("[Rootfs] installation complete (\(currentArch)) at \(rootfsPath.path)")
    }

    /// Reset (delete) the rootfs, forcing a fresh install on next launch
    /// - Parameter keepUserData: If true, backs up /root directory before deletion
    /// - Returns: URL of backup directory if keepUserData was true, nil otherwise
    @discardableResult
    func reset(keepUserData: Bool = false) throws -> URL? {
        try reToolsLifecycle.beginMutation()
        defer { reToolsLifecycle.endMutation() }

        logger.warning("[Rootfs] reset requested — deleting \(rootfsPath.path)")

        var backupURL: URL?

        if keepUserData {
            // Backup /root directory
            let userDataPath = dataPath.appendingPathComponent("root")
            if FileManager.default.fileExists(atPath: userDataPath.path) {
                let backupPath = FileManager.default.temporaryDirectory
                    .appendingPathComponent("rootfs-backup-\(Date().timeIntervalSince1970)")
                    .appendingPathComponent("root")

                try FileManager.default.createDirectory(
                    at: backupPath.deletingLastPathComponent(),
                    withIntermediateDirectories: true
                )

                try FileManager.default.copyItem(at: userDataPath, to: backupPath)
                backupURL = backupPath
                logger.info("[Rootfs] user data backed up to \(backupPath.path)")
            }
        }

        // Mark before discard: even an unsuccessful delete may partially
        // invalidate the live fakefs. A failed backup has not touched it.
        if ISHKernel.shared.isBooted {
            reToolsLifecycle.recordResetWhileBooted()
            logger.warning("Rootfs reset while kernel booted; terminal disabled until app relaunch")
        }

        // Delete rootfs. Uses the same move-aside fallback as installIfNeeded:
        // a reset exists precisely to recover from a broken rootfs, so it must
        // not be the one operation that a broken rootfs can block.
        if FileManager.default.fileExists(atPath: rootfsPath.path) {
            try discardOldRootfs()
            logger.warning("[Rootfs] rootfs removed from \(rootfsPath.path)")
        }

        logger.info("[Rootfs] reset complete — installIfNeeded() will reinstall")

        return backupURL
    }

    /// Restore user data from a backup
    /// - Parameter backupURL: URL of backup created by reset(keepUserData: true)
    func restoreUserData(from backupURL: URL) throws {
        try reToolsLifecycle.beginMutation()
        defer { reToolsLifecycle.endMutation() }

        guard isInstalled else {
            throw NSError(
                domain: "RootfsManager",
                code: 3,
                userInfo: [NSLocalizedDescriptionKey: "Rootfs not installed. Run installIfNeeded() first."]
            )
        }

        let userDataPath = dataPath.appendingPathComponent("root")

        // Remove existing /root directory
        if FileManager.default.fileExists(atPath: userDataPath.path) {
            try FileManager.default.removeItem(at: userDataPath)
        }

        // Copy backup to rootfs
        try FileManager.default.copyItem(at: backupURL, to: userDataPath)

        logger.info("[Rootfs] user data restored from \(backupURL.path)")
    }

    /// Overlay default configuration files from the bundle onto the rootfs.
    /// Runs on every boot so app updates with new defaults take effect.
    private let defaultOverlayLock = NSLock()
    private var defaultOverlayApplied = false

    func applyDefaultMountOverlay() {
        defaultOverlayLock.lock()
        defer { defaultOverlayLock.unlock() }
        guard !defaultOverlayApplied else { return }
        var overlayFailed = false
        let totalStart = CFAbsoluteTimeGetCurrent()
        logger.info("[DefaultMount] applyDefaultMountOverlay() called")

        guard let overlayURL = Bundle.main.url(forResource: "default_mount", withExtension: nil) else {
            logger.info("[DefaultMount] No default_mount found in bundle")
            return
        }

        let fm = FileManager.default
        guard let enumerator = fm.enumerator(at: overlayURL, includingPropertiesForKeys: [.isRegularFileKey]) else {
            return
        }

        var fileCount = 0
        var copyTotalMs: Double = 0
        var metaDbTotalMs: Double = 0
        while let fileURL = enumerator.nextObject() as? URL {
            guard let values = try? fileURL.resourceValues(forKeys: [.isRegularFileKey]),
                  values.isRegularFile == true else { continue }

            // relativePath e.g. "/etc/pip/pip.conf"
            let relativePath = fileURL.path.replacingOccurrences(of: overlayURL.path, with: "")
            let destURL = dataPath.appendingPathComponent(relativePath)

            do {
                let copyStart = CFAbsoluteTimeGetCurrent()
                try fm.createDirectory(at: destURL.deletingLastPathComponent(), withIntermediateDirectories: true)
                if fm.fileExists(atPath: destURL.path) {
                    try fm.removeItem(at: destURL)
                }
                try fm.copyItem(at: fileURL, to: destURL)
                copyTotalMs += (CFAbsoluteTimeGetCurrent() - copyStart) * 1000
                fileCount += 1

                // Determine the fakefs mode. iOS strips POSIX execute bits
                // from some bundle resources during install, so reading
                // `attributesOfItem` is unreliable for the +x case. Fall
                // back to a path-based heuristic: anything shipped under
                // a standard *bin directory is forced to 0755 so scripts
                // like /usr/local/bin/minis-open are always executable.
                var posixMode: UInt16 = 0o644
                if let attrs = try? fm.attributesOfItem(atPath: fileURL.path),
                   let num = attrs[.posixPermissions] as? NSNumber {
                    posixMode = num.uint16Value
                }
                let binDirs = ["/bin/", "/sbin/", "/usr/bin/", "/usr/sbin/", "/usr/local/bin/", "/usr/local/sbin/"]
                if binDirs.contains(where: { relativePath.hasPrefix($0) }) {
                    posixMode = 0o755
                }
                // [T-mcp-cli-help-and-readonly-ios] The bundled minis-mcp-cli
                // Python lib is app-managed and shipped read-only so users
                // cannot tamper with it from inside iSH (e.g. `vi`). Register
                // these regular files as 0o444 (read-only) — iSH's access_check
                // then rejects writes in-guest. The host copy is unaffected, so
                // the every-boot overwrite still updates them on app upgrade.
                // Scoped to this lib subtree ONLY; the sh wrapper under
                // /usr/local/bin/ stays 0o755 (handled by binDirs above).
                if relativePath.hasPrefix(Self.mcpCliLibPrefix) {
                    posixMode = 0o444
                }
                let fakefsMode: UInt32 = 0o100000 | UInt32(posixMode)

                // Register in fakefs meta.db so iSH kernel can see the file
                let metaStart = CFAbsoluteTimeGetCurrent()
                ensureParentDirsInMetaDB(for: relativePath)
                ensureFakefsMetadata(for: relativePath, isDirectory: false, mode: fakefsMode)
                metaDbTotalMs += (CFAbsoluteTimeGetCurrent() - metaStart) * 1000
            } catch {
                overlayFailed = true
                logger.error("[DefaultMount] ERROR \(relativePath): \(error)")
            }
        }

        // [T-mcp-cli-help-and-readonly-ios] The per-file loop above stamped the
        // minis-mcp-cli lib FILES read-only (0o444), but ensureParentDirsInMetaDB
        // creates the containing directories with the default writable mode
        // (0o040755) — which would still let the guest create/delete files
        // inside them. Re-register the lib directories as 0o555 (read+execute,
        // no write) so the whole subtree is read-only to the guest. Idempotent:
        // ensureFakefsMetadata updates the stat row in place each boot.
        for dir in [Self.mcpCliLibDir, "\(Self.mcpCliLibDir)/transport", "\(Self.mcpCliLibDir)/utils"] {
            ensureFakefsMetadata(for: dir, isDirectory: true, mode: 0o040555)
        }

        // Remove PEP 668 EXTERNALLY-MANAGED marker so pip install works without
        // --break-system-packages. Safe in this embedded Alpine rootfs.
        let markerStart = CFAbsoluteTimeGetCurrent()
        removeExternallyManagedMarker()
        let markerMs = (CFAbsoluteTimeGetCurrent() - markerStart) * 1000

        // Bundle content is immutable until relaunch after an app update.
        // Retain retry behavior if any file copy failed.
        defaultOverlayApplied = !overlayFailed
        let totalMs = (CFAbsoluteTimeGetCurrent() - totalStart) * 1000
        let avgCopyMs = fileCount > 0 ? copyTotalMs / Double(fileCount) : 0
        let avgMetaMs = fileCount > 0 ? metaDbTotalMs / Double(fileCount) : 0
        logger.info("[DefaultMount] Done. \(fileCount) file(s) overlaid in \(String(format: "%.1f", totalMs))ms — copy: \(String(format: "%.1f", copyTotalMs))ms (avg \(String(format: "%.2f", avgCopyMs))ms/file), metaDB: \(String(format: "%.1f", metaDbTotalMs))ms (avg \(String(format: "%.2f", avgMetaMs))ms/file), marker: \(String(format: "%.1f", markerMs))ms")
    }

    /// [T-aojit-restore] Copy the regular files of a bundle directory into the
    /// rootfs at `linuxDir` and register them in meta.db, the way
    /// applyDefaultMountOverlay does, so the guest can read them. Unlike the
    /// overlay this runs on demand, and the caller removes the files again
    /// from inside the guest (rm keeps meta.db in step).
    func stageFiles(from dir: URL, toLinuxDir linuxDir: String) throws {
        let fm = FileManager.default
        for name in try fm.contentsOfDirectory(atPath: dir.path) {
            let src = dir.appendingPathComponent(name)
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: src.path, isDirectory: &isDir), !isDir.boolValue else { continue }
            let relativePath = "\(linuxDir)/\(name)"
            let dest = dataPath.appendingPathComponent(String(relativePath.dropFirst()))
            try fm.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
            if fm.fileExists(atPath: dest.path) { try fm.removeItem(at: dest) }
            try fm.copyItem(at: src, to: dest)
            ensureParentDirsInMetaDB(for: relativePath)
            ensureFakefsMetadata(for: relativePath, isDirectory: false, mode: 0o100644)
        }
    }

    /// Remove the PEP 668 EXTERNALLY-MANAGED marker file from all Python versions.
    private func removeExternallyManagedMarker() {
        let fm = FileManager.default
        let usrLib = dataPath.appendingPathComponent("usr/lib")
        guard let contents = try? fm.contentsOfDirectory(atPath: usrLib.path) else { return }
        for entry in contents where entry.hasPrefix("python3") {
            let marker = usrLib.appendingPathComponent(entry).appendingPathComponent("EXTERNALLY-MANAGED")
            if fm.fileExists(atPath: marker.path) {
                try? fm.removeItem(at: marker)
                logger.info("[DefaultMount] removed EXTERNALLY-MANAGED from \(entry)")
            }
        }
    }

    // MARK: - Fakefs meta.db helpers

    private static let SQLITE_TRANSIENT = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    private func bindPathBlob(_ stmt: OpaquePointer, index: Int32, path: String) {
        let utf8 = Array(path.utf8)
        sqlite3_bind_blob(stmt, index, utf8, Int32(utf8.count), Self.SQLITE_TRANSIENT)
    }

    func ensureFakefsMetadata(for linuxPath: String, isDirectory: Bool, mode: UInt32? = nil) {
        let metaDBPath = rootfsPath.appendingPathComponent("meta.db").path
        var db: OpaquePointer?
        guard sqlite3_open_v2(metaDBPath, &db, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK,
              let db else { return }
        defer { sqlite3_close(db) }

        let effectiveMode: UInt32 = mode ?? (isDirectory ? 0o040755 : 0o100644)
        var statBytes: [UInt8] = Array(repeating: 0, count: 16)
        let leMode = effectiveMode.littleEndian
        withUnsafeBytes(of: leMode) { src in
            for i in 0..<4 { statBytes[i] = src[i] }
        }

        // If the path already exists, update its stat row in place so we can
        // refresh mode bits (e.g. when a newer app version ships an updated
        // default_mount file with different permissions).
        var checkStmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT inode FROM paths WHERE path = ?", -1, &checkStmt, nil) == SQLITE_OK,
              let checkStmt else { return }
        defer { sqlite3_finalize(checkStmt) }

        bindPathBlob(checkStmt, index: 1, path: linuxPath)
        if sqlite3_step(checkStmt) == SQLITE_ROW {
            let existingInode = sqlite3_column_int64(checkStmt, 0)
            var updateStmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, "UPDATE stats SET stat = ? WHERE inode = ?", -1, &updateStmt, nil) == SQLITE_OK,
                  let updateStmt else { return }
            defer { sqlite3_finalize(updateStmt) }
            sqlite3_bind_blob(updateStmt, 1, statBytes, Int32(statBytes.count), Self.SQLITE_TRANSIENT)
            sqlite3_bind_int64(updateStmt, 2, existingInode)
            sqlite3_step(updateStmt)
            return
        }

        var insertStatStmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "INSERT INTO stats (stat) VALUES (?)", -1, &insertStatStmt, nil) == SQLITE_OK,
              let insertStatStmt else { return }
        defer { sqlite3_finalize(insertStatStmt) }

        sqlite3_bind_blob(insertStatStmt, 1, statBytes, Int32(statBytes.count), Self.SQLITE_TRANSIENT)
        guard sqlite3_step(insertStatStmt) == SQLITE_DONE else { return }

        var insertPathStmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "INSERT OR REPLACE INTO paths (path, inode) VALUES (?, last_insert_rowid())", -1, &insertPathStmt, nil) == SQLITE_OK,
              let insertPathStmt else { return }
        defer { sqlite3_finalize(insertPathStmt) }

        bindPathBlob(insertPathStmt, index: 1, path: linuxPath)
        sqlite3_step(insertPathStmt)
    }

    func ensureParentDirsInMetaDB(for linuxPath: String) {
        var current = (linuxPath as NSString).deletingLastPathComponent
        var dirs: [String] = []
        while current != "/" && !current.isEmpty {
            dirs.append(current)
            current = (current as NSString).deletingLastPathComponent
        }
        for dir in dirs.reversed() {
            ensureFakefsMetadata(for: dir, isDirectory: true)
        }
    }

    /// Remove a path (and, if it's a directory subtree, all of its descendants)
    /// from fakefs `meta.db`. Also drops orphaned `stats` rows. Safe to call on
    /// paths that don't exist in meta.db (it's a no-op in that case).
    func removeFakefsPath(_ linuxPath: String) {
        let metaDBPath = rootfsPath.appendingPathComponent("meta.db").path
        var db: OpaquePointer?
        guard sqlite3_open_v2(metaDBPath, &db, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK,
              let db else { return }
        defer { sqlite3_close(db) }

        // Collect inodes of rows that will be deleted so we can drop their
        // stat rows too (meta.db has no FK cascade).
        var inodes: [Int64] = []
        let prefix = linuxPath.hasSuffix("/") ? linuxPath : linuxPath + "/"
        var selectStmt: OpaquePointer?
        if sqlite3_prepare_v2(db,
            "SELECT inode FROM paths WHERE path = ? OR substr(path, 1, ?) = ?",
            -1, &selectStmt, nil) == SQLITE_OK, let selectStmt {
            bindPathBlob(selectStmt, index: 1, path: linuxPath)
            sqlite3_bind_int(selectStmt, 2, Int32(Array(prefix.utf8).count))
            bindPathBlob(selectStmt, index: 3, path: prefix)
            while sqlite3_step(selectStmt) == SQLITE_ROW {
                inodes.append(sqlite3_column_int64(selectStmt, 0))
            }
            sqlite3_finalize(selectStmt)
        }
        if inodes.isEmpty { return }

        var deletePathsStmt: OpaquePointer?
        if sqlite3_prepare_v2(db,
            "DELETE FROM paths WHERE path = ? OR substr(path, 1, ?) = ?",
            -1, &deletePathsStmt, nil) == SQLITE_OK, let deletePathsStmt {
            bindPathBlob(deletePathsStmt, index: 1, path: linuxPath)
            sqlite3_bind_int(deletePathsStmt, 2, Int32(Array(prefix.utf8).count))
            bindPathBlob(deletePathsStmt, index: 3, path: prefix)
            sqlite3_step(deletePathsStmt)
            sqlite3_finalize(deletePathsStmt)
        }

        var deleteStatsStmt: OpaquePointer?
        if sqlite3_prepare_v2(db, "DELETE FROM stats WHERE inode = ?", -1, &deleteStatsStmt, nil) == SQLITE_OK,
           let deleteStatsStmt {
            for inode in inodes {
                sqlite3_reset(deleteStatsStmt)
                sqlite3_bind_int64(deleteStatsStmt, 1, inode)
                sqlite3_step(deleteStatsStmt)
            }
            sqlite3_finalize(deleteStatsStmt)
        }
    }

    /// Register every existing file/directory under `hostRoot` into `meta.db`,
    /// using Linux paths relative to `dataPath`. Used after copying a directory
    /// subtree from the host filesystem (e.g. FileBrowser import/copy/move)
    /// so that the iSH kernel can see the new entries.
    func registerSubtreeInMetaDB(hostRoot: URL) {
        let fm = FileManager.default
        let dataPrefix = dataPath.standardized.path
        let rootStd = hostRoot.standardized.path
        guard rootStd == dataPrefix || rootStd.hasPrefix(dataPrefix + "/") else { return }

        func linuxPath(for hostPath: String) -> String? {
            if hostPath == dataPrefix { return "/" }
            guard hostPath.hasPrefix(dataPrefix + "/") else { return nil }
            return String(hostPath.dropFirst(dataPrefix.count))
        }

        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: rootStd, isDirectory: &isDir) else { return }
        guard let rootLinux = linuxPath(for: rootStd) else { return }

        ensureParentDirsInMetaDB(for: rootLinux)
        ensureFakefsMetadata(for: rootLinux, isDirectory: isDir.boolValue)
        guard isDir.boolValue else { return }

        var stack: [URL] = [URL(fileURLWithPath: rootStd)]
        while let dir = stack.popLast() {
            guard let children = try? fm.contentsOfDirectory(at: dir,
                                                             includingPropertiesForKeys: [.isDirectoryKey],
                                                             options: []) else { continue }
            for child in children {
                let childStd = child.standardized.path
                guard let childLinux = linuxPath(for: childStd) else { continue }
                var childIsDir: ObjCBool = false
                fm.fileExists(atPath: childStd, isDirectory: &childIsDir)
                ensureFakefsMetadata(for: childLinux, isDirectory: childIsDir.boolValue)
                if childIsDir.boolValue {
                    stack.append(URL(fileURLWithPath: childStd))
                }
            }
        }
    }

    /// Get the size of the rootfs installation
    /// - Returns: Size in bytes
    func getRootfsSize() throws -> Int64 {
        guard FileManager.default.fileExists(atPath: rootfsPath.path) else { return 0 }

        var totalSize: Int64 = 0
        let enumerator = FileManager.default.enumerator(at: rootfsPath, includingPropertiesForKeys: [.fileSizeKey])

        while let fileURL = enumerator?.nextObject() as? URL {
            if let attributes = try? FileManager.default.attributesOfItem(atPath: fileURL.path),
               let fileSize = attributes[.size] as? Int64 {
                totalSize += fileSize
            }
        }

        return totalSize
    }

    private func unzipFile(at sourceURL: URL, to destinationURL: URL) throws {
        let fileManager = FileManager.default

        guard let archive = ZIPArchive(url: sourceURL) else {
            throw NSError(
                domain: "RootfsManager",
                code: 2,
                userInfo: [NSLocalizedDescriptionKey: "Failed to open zip archive"]
            )
        }

        // Find common prefix to strip (e.g., "alpine-rootfs/")
        let prefix = "alpine-rootfs/"

        for entry in archive.entries {
            var relativePath = entry.path

            // Strip the common prefix if present
            if relativePath.hasPrefix(prefix) {
                relativePath = String(relativePath.dropFirst(prefix.count))
            }

            // Skip empty paths (the root directory itself)
            guard !relativePath.isEmpty else { continue }

            let entryPath = destinationURL.appendingPathComponent(relativePath)

            // Create parent directories if needed
            let parentDir = entryPath.deletingLastPathComponent()
            if !fileManager.fileExists(atPath: parentDir.path) {
                try fileManager.createDirectory(at: parentDir, withIntermediateDirectories: true)
            }

            // Extract entry
            if entry.isDirectory {
                try fileManager.createDirectory(at: entryPath, withIntermediateDirectories: true)
            } else {
                if let data = try archive.extractData(for: entry) {
                    try data.write(to: entryPath)
                }
            }
        }
    }
}

// MARK: - RE tools lifecycle gate
// Only admission/flags use this lock. No filesystem work or main-queue callback
// runs under it. Mutations reject busy rather than waiting for a probe that
// needs the main queue to complete.
final class RootfsREToolsLifecycle: @unchecked Sendable {
    enum MutationError: LocalizedError, Equatable {
        case busy, probeExitUnconfirmed

        var errorDescription: String? {
            switch self {
            case .busy: return "Rootfs is busy. Wait for the current operation, then retry."
            case .probeExitUnconfirmed: return "Restart the app before changing Rootfs; the status probe timed out."
            }
        }
    }

    private enum Operation { case refresh, mutation }
    private let lock = NSLock()
    private var operation: Operation?
    private var bootedRootfsWasReset = false
    private var probeExitUnconfirmed = false

    var didResetWhileBooted: Bool {
        lock.lock()
        defer { lock.unlock() }
        return bootedRootfsWasReset
    }

    var hasUnconfirmedProbeExit: Bool {
        lock.lock()
        defer { lock.unlock() }
        return probeExitUnconfirmed
    }

    func recordResetWhileBooted() {
        lock.lock()
        defer { lock.unlock() }
        precondition(operation == .mutation)
        bootedRootfsWasReset = true
    }

    func recordUnconfirmedProbeExit() {
        lock.lock()
        defer { lock.unlock() }
        precondition(operation == .refresh)
        probeExitUnconfirmed = true
    }

    func beginMutation() throws {
        lock.lock()
        defer { lock.unlock() }
        guard operation == nil else { throw MutationError.busy }
        guard !probeExitUnconfirmed else { throw MutationError.probeExitUnconfirmed }
        operation = .mutation
    }

    func endMutation() { end(.mutation) }

    private func beginRefresh() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard operation == nil else { return false }
        operation = .refresh
        return true
    }

    private func end(_ expected: Operation) {
        lock.lock()
        defer { lock.unlock() }
        precondition(operation == expected)
        operation = nil
    }

    @discardableResult
    func refresh<Value>(read: @escaping () -> Value, publish: @escaping (Value) -> Void) -> Bool {
        guard beginRefresh() else { return false }
        DispatchQueue.global(qos: .utility).async {
            let value = read()
            DispatchQueue.main.async {
                // Hold the lease through publication, not just worker return:
                // a reset must not finish and then receive an old snapshot.
                defer { self.end(.refresh) }
                publish(value)
            }
        }
        return true
    }
}
// MARK: - End RE tools lifecycle gate

// MARK: - Read-only RE tools status
// Kept in this already-registered source file; no Xcode project changes needed.
struct RootfsREToolsStatus {
    struct Tool {
        enum Installation: Equatable { case notDetected, filesFound, incomplete, unavailable }
        let installation: Installation
        let version: String?
        let detail: String

        var summary: String {
            switch installation {
            case .notDetected: return "未发现安装"
            case .filesFound: return "已发现安装 · 待验证"
            case .incomplete: return "安装文件不完整"
            case .unavailable: return "暂无法检测"
            }
        }
    }

    enum RuntimeIdentity: Equatable {
        case notChecked, notBooted, restartRequired, probeNeedsRestart, upgradeRequired, available, unavailable

        var summary: String {
            switch self {
            case .notChecked: return "待手动初检"
            case .notBooted: return "环境未启动"
            case .restartRequired: return "需重启 App"
            case .probeNeedsRestart: return "初检未确认退出 · 需重启 App"
            case .upgradeRequired: return "身份接口不完整 · 需更新 runtime"
            case .available: return "身份接口初检通过 · 联通待验证"
            case .unavailable: return "初检失败或超时 · 请重试"
            }
        }

        var detail: String {
            switch self {
            case .notChecked:
                return "进入菜单仅检查安装清单。手动刷新才检查当前客体进程的 procfs 身份接口。"
            case .notBooted:
                return "内置环境尚未启动，未自动启动内核。可打开内置终端后返回刷新。"
            case .restartRequired:
                return "Rootfs 已重置；请重新启动 App 后再检查，不能复用旧内核。"
            case .probeNeedsRestart:
                return "初检已超时或被取消，未能确认客体任务退出。请重启 App 后再刷新或变更 Rootfs。"
            case .upgradeRequired:
                return "当前 procfs 的 status、environ 可读性或 stat starttime 不完整，可能阻断 REA 进程身份校验。请更新 App/runtime 并重启后重验；这不是 Ghidra 联通测试。"
            case .available:
                return "仅确认 status、environ 可读且 stat starttime 非零；未读取 environ 内容，也未启动 REA、JVM 或 Ghidra。需在新 runtime 上另做实际联通验收。"
            case .unavailable:
                return "未获得完整、有效的客体初检结果。请确认内置终端正常，再手动刷新；不会把检测错误当作未安装。"
            }
        }
    }

    let rea: Tool
    let ghidra: Tool
    let javaVersion: String?
    let configuration: String
    let compatibility: String
    let identity: RuntimeIdentity
    let checkedAt: Date
}

// MARK: - RE tools metadata probe
// Foundation-only helpers are extracted by check-re-tools-status.py for tests.
enum RootfsREToolsProbe {
    private enum FileRead { case missing, unavailable, data(Data) }
    private struct PackageManifest: Decodable { let name: String; let version: String }
    private struct CompatibilityRecord: Decodable {
        let schema: Int
        let prepared: Bool
        let runtimeVerified: Bool
        let baseVersion: String
        enum CodingKeys: String, CodingKey {
            case schema
            case prepared = "compatibility_prepared"
            case runtimeVerified = "runtime_verified"
            case baseVersion = "base_version"
        }
    }
    // Decode only provider paths, never client credentials or arbitrary settings.
    private struct PathConfiguration: Decodable {
        let ghidra: String?
        let java: String?
        enum CodingKeys: String, CodingKey {
            case ghidra = "GHIDRA_INSTALL_DIR"
            case java = "JAVA_HOME"
        }
    }

    private static func guestPath(_ path: String) -> String? {
        guard path.hasPrefix("/"), path.utf8.count <= 1024,
              !path.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }),
              !path.split(separator: "/").contains(where: { $0 == ".." || $0 == "." }) else { return nil }
        return path == "/" ? nil : "/" + path.split(separator: "/").joined(separator: "/")
    }

    private static func hostURL(_ path: String, dataPath: URL) -> URL? {
        guard let path = guestPath(path) else { return nil }
        // Same data/<linux-path> bridge as FileTools.resolveHostPath. Metadata
        // reads do not need a shell or session mount; never read host /proc.
        let base = dataPath.resolvingSymlinksInPath().standardizedFileURL
        let target = base.appendingPathComponent(String(path.dropFirst()))
            .resolvingSymlinksInPath().standardizedFileURL
        guard target.path.hasPrefix(base.path + "/") else { return nil }
        return target
    }

    private static func read(_ path: String, dataPath: URL) -> FileRead {
        guard let url = hostURL(path, dataPath: dataPath) else { return .unavailable }
        do {
            let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
            // No FIFO/device reads, unbounded full-file reads, or recursive scans.
            guard attributes[.type] as? FileAttributeType == .typeRegular,
                  let size = attributes[.size] as? NSNumber, size.intValue <= 65_536 else { return .unavailable }
            let handle = try FileHandle(forReadingFrom: url)
            defer { try? handle.close() }
            let data = try handle.read(upToCount: 65_537) ?? Data()
            return data.count <= 65_536 ? .data(data) : .unavailable
        } catch {
            let error = error as NSError
            if error.domain == NSCocoaErrorDomain &&
                (error.code == NSFileReadNoSuchFileError || error.code == NSFileNoSuchFileError) {
                return .missing
            }
            return .unavailable
        }
    }

    private static func present(_ path: String, dataPath: URL) -> Bool {
        guard let url = hostURL(path, dataPath: dataPath),
              let attributes = try? FileManager.default.attributesOfItem(atPath: url.path) else { return false }
        // Guest symlinks are fakefs metadata plus ordinary link-content files.
        // Their existence is evidence only, never proof that a launcher works.
        return attributes[.type] as? FileAttributeType == .typeRegular
    }

    private static func version(_ raw: String?) -> String? {
        guard let raw = raw, raw.range(of: "^[0-9][0-9A-Za-z.+_-]{0,63}$", options: .regularExpression) != nil else { return nil }
        return raw
    }

    private static func property(_ key: String, in data: Data) -> String? {
        guard let text = String(data: data, encoding: .utf8) else { return nil }
        for line in text.split(whereSeparator: \.isNewline) {
            let pair = line.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            if pair.count == 2 && pair[0].trimmingCharacters(in: .whitespaces) == key {
                return version(pair[1].trimmingCharacters(in: .whitespaces).trimmingCharacters(in: CharacterSet(charactersIn: "\"")))
            }
        }
        return nil
    }

    static func snapshot(dataPath: URL, rootfsInstalled: Bool,
                         identity: RootfsREToolsStatus.RuntimeIdentity) -> RootfsREToolsStatus {
        guard rootfsInstalled else {
            let tool = RootfsREToolsStatus.Tool(installation: .unavailable, version: nil,
                detail: "Rootfs 未安装、架构不匹配或已重置，无法检查工具。请先检查上方 Rootfs 状态。")
            return .init(rea: tool, ghidra: tool, javaVersion: nil,
                configuration: "Rootfs 不可用，未读取配置。", compatibility: "未读取兼容准备记录。",
                identity: identity, checkedAt: Date())
        }
        var ghidraPath: String?
        var javaPath: String?
        let configuration: String
        switch read("/root/.config/rea/rea.json", dataPath: dataPath) {
        case .data(let data):
            if let paths = try? JSONDecoder().decode(PathConfiguration.self, from: data),
               (paths.ghidra.map { guestPath($0) != nil } ?? true),
               (paths.java.map { guestPath($0) != nil } ?? true) {
                ghidraPath = paths.ghidra.flatMap(guestPath)
                javaPath = paths.java.flatMap(guestPath)
                configuration = "默认 REA 配置路径字段：Ghidra \(ghidraPath == nil ? "未指定" : "已指定")，JDK \(javaPath == nil ? "未指定" : "已指定")。仅检查这两个白名单字段；未验证其它配置、环境覆盖或 MCP 生效值。"
            } else {
                configuration = "默认 REA 配置格式或路径字段无效。未展示配置内容；可修正后刷新。"
            }
        case .missing:
            configuration = "未发现默认 REA 配置（/root/.config/rea/rea.json）。终端、XDG_CONFIG_HOME 或 MCP 可能另有配置，此处不作未配置判断。"
        case .unavailable:
            configuration = "默认 REA 配置不可读、过大或不是普通文件；未展示配置内容。"
        }
        var javaVersion: String?
        if let javaPath = javaPath, case .data(let data) = read(javaPath + "/release", dataPath: dataPath) {
            javaVersion = property("JAVA_VERSION", in: data)
        }
        let rea = reaStatus(dataPath: dataPath)
        return .init(rea: rea,
            ghidra: ghidraStatus(dataPath: dataPath, configuredPath: ghidraPath),
            javaVersion: javaVersion, configuration: configuration,
            compatibility: compatibilityStatus(dataPath: dataPath, reaVersion: rea.version),
            identity: identity, checkedAt: Date())
    }

    private static func compatibilityStatus(dataPath: URL, reaVersion: String?) -> String {
        for root in ["/usr/local/lib/node_modules/rea-agents", "/usr/lib/node_modules/rea-agents"] {
            switch read(root + "/minis-ish-compat.json", dataPath: dataPath) {
            case .missing: continue
            case .unavailable: return "兼容准备记录不可读；联通仍待验证。"
            case .data(let data):
                guard let record = try? JSONDecoder().decode(CompatibilityRecord.self, from: data),
                      record.schema == 1, let reaVersion = reaVersion,
                      record.baseVersion == reaVersion else {
                    return "兼容准备记录格式或 REA 基础版本不匹配，需重新核验。"
                }
                guard record.prepared else { return "兼容准备记录尚未完成，联通待验证。" }
                return "发现兼容准备记录（REA 清单版本匹配）；未核验适配文件哈希。"
                    + (record.runtimeVerified ? "记录含历史验证声明，当前 runtime 联通仍需重验。" : "记录未做 runtime 验证，联通待验证。")
            }
        }
        return "未发现兼容准备记录；不能据此判断运行时是否兼容，联通待验证。"
    }

    private static func reaStatus(dataPath: URL) -> RootfsREToolsStatus.Tool {
        let roots = ["/usr/local/lib/node_modules/rea-agents", "/usr/lib/node_modules/rea-agents"]
        let launcher = present("/usr/local/bin/rea", dataPath: dataPath) || present("/usr/bin/rea", dataPath: dataPath)
        for root in roots {
            switch read(root + "/package.json", dataPath: dataPath) {
            case .missing: continue
            case .unavailable:
                return .init(installation: .unavailable, version: nil, detail: "REA 安装清单不可读、过大或不是普通文件。未执行 REA。")
            case .data(let data):
                guard let package = try? JSONDecoder().decode(PackageManifest.self, from: data),
                      package.name == "rea-agents", let version = Self.version(package.version) else {
                    return .init(installation: .unavailable, version: nil, detail: "REA 安装清单格式或版本无效。未执行 REA，也未显示原始文件。")
                }
                let complete = launcher && present(root + "/scripts/rea.mjs", dataPath: dataPath)
                return .init(installation: complete ? .filesFound : .incomplete, version: version,
                    detail: complete ? "已发现 npm 清单、REA 入口与启动脚本；未执行 REA/Node，也未验证依赖或 Ghidra 联通。" : "发现 REA 清单，但常用命令入口或启动脚本缺失；不能确认安装完整。")
            }
        }
        return .init(installation: launcher ? .incomplete : .notDetected, version: nil,
            detail: "仅检查 /usr/local 和 /usr 下的常用 npm 安装位置；自定义路径或 guest 符号链接需要在终端另行核验。未执行 REA。")
    }

    private static func ghidraStatus(dataPath: URL, configuredPath: String?) -> RootfsREToolsStatus.Tool {
        var candidates: [String] = []
        var discoveryFailed = false
        if let configuredPath = configuredPath {
            // A broken explicit path must not silently fall back to another install.
            candidates = [configuredPath]
        } else {
            let directory = "/opt/ios-re-tools"
            if let url = hostURL(directory, dataPath: dataPath) {
                do {
                    let names = try FileManager.default.contentsOfDirectory(atPath: url.path)
                    candidates = names.filter { $0.hasPrefix("ghidra_") }
                        .sorted().reversed().prefix(32).map { directory + "/" + $0 }
                } catch {
                    let error = error as NSError
                    discoveryFailed = !(error.domain == NSCocoaErrorDomain &&
                        (error.code == NSFileReadNoSuchFileError || error.code == NSFileNoSuchFileError))
                }
            }
            candidates += ["/opt/ghidra", "/usr/share/ghidra"]
        }
        var partial = false
        for root in candidates {
            switch read(root + "/Ghidra/application.properties", dataPath: dataPath) {
            case .missing:
                partial = partial || present(root + "/support/analyzeHeadless", dataPath: dataPath)
            case .unavailable:
                return .init(installation: .unavailable, version: nil, detail: "Ghidra 清单不可读、过大或不是普通文件。未启动 Ghidra/JVM。")
            case .data(let data):
                guard let version = property("application.version", in: data) else {
                    return .init(installation: .unavailable, version: nil, detail: "Ghidra 清单版本无法解析。未启动 Ghidra/JVM，也未显示原始文件。")
                }
                let complete = present(root + "/support/analyzeHeadless", dataPath: dataPath)
                return .init(installation: complete ? .filesFound : .incomplete, version: version,
                    detail: "\(configuredPath == nil ? "在常用目录发现" : "在默认 REA 配置路径发现") Ghidra 清单。\(complete ? "发现" : "未发现") headless 启动文件；版本来自清单，不代表 JVM、native 依赖或 REA 联通可用。")
            }
        }
        return .init(installation: discoveryFailed ? .unavailable : (partial || configuredPath != nil ? .incomplete : .notDetected), version: nil,
            detail: discoveryFailed ? "常用 Ghidra 目录不可读，无法完成发现。可检查内置终端后刷新。" : "未发现完整 Ghidra 清单；只检查默认配置路径或常用安装位置，自定义环境覆盖需要另行核验。")
    }

    // RE_TOOLS_IDENTITY_COMMAND_BEGIN
    static let identityCommand = #"""
    proc="/proc/$$"
    status=missing
    environ=missing
    starttime=invalid
    [ -r "$proc/status" ] && status=present
    [ -r "$proc/environ" ] && environ=present
    if IFS= read -r stat < "$proc/stat"; then
        case "$stat" in
            *') '*)
                fields=${stat##*) }
                set -f
                set -- $fields
                if [ "$#" -ge 20 ]; then
                    shift 19
                    case "$1" in
                        ''|*[!0-9]*) starttime=invalid ;;
                        *[1-9]*) starttime=nonzero ;;
                        *) starttime=zero ;;
                    esac
                fi
                ;;
        esac
    fi
    printf 'minis_re_tools_probe=1\nstatus=%s\nenviron=%s\nstarttime=%s\n' "$status" "$environ" "$starttime"
    """#
    // RE_TOOLS_IDENTITY_COMMAND_END

    static func parseIdentity(_ output: String) -> RootfsREToolsStatus.RuntimeIdentity {
        guard output.utf8.count <= 512 else { return .unavailable }
        var fields: [String: String] = [:]
        for line in output.split(whereSeparator: \.isNewline) {
            let pair = line.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            guard pair.count == 2, fields[String(pair[0])] == nil else { return .unavailable }
            fields[String(pair[0])] = String(pair[1])
        }
        guard fields.count == 4, fields["minis_re_tools_probe"] == "1",
              ["present", "missing"].contains(fields["status"] ?? ""),
              ["present", "missing"].contains(fields["environ"] ?? ""),
              ["nonzero", "zero", "invalid"].contains(fields["starttime"] ?? "") else { return .unavailable }
        return fields["status"] == "present" && fields["environ"] == "present"
            && fields["starttime"] == "nonzero" ? .available : .upgradeRequired
    }
}
// MARK: - End RE tools status

// Minimal ZIP archive reader with safe unaligned memory access
private class ZIPArchive {
    /// Own logger: this is a separate type from RootfsManager, and its failures
    /// (a corrupt archive, an unsupported compression method) are exactly the
    /// kind that must survive in the daily log file rather than vanishing into
    /// a print() the way the rootfs lifecycle messages used to.
    private let logger = AppLogger(category: "RootfsZIP")

    struct Entry {
        let path: String
        let isDirectory: Bool
        let compressedSize: Int
        let uncompressedSize: Int
        let compressionMethod: UInt16
        let localHeaderOffset: UInt64
    }

    private let fileHandle: FileHandle
    private(set) var entries: [Entry] = []

    init?(url: URL) {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        self.fileHandle = handle

        do {
            try parseZipFile()
        } catch {
            logger.error("[RootfsZIP] parse error: \(error)")
            return nil
        }
    }

    deinit {
        try? fileHandle.close()
    }

    // Safe unaligned read helpers
    private func readUInt16(_ data: Data, at offset: Int) -> UInt16 {
        return UInt16(data[offset]) | (UInt16(data[offset + 1]) << 8)
    }

    private func readUInt32(_ data: Data, at offset: Int) -> UInt32 {
        return UInt32(data[offset]) |
               (UInt32(data[offset + 1]) << 8) |
               (UInt32(data[offset + 2]) << 16) |
               (UInt32(data[offset + 3]) << 24)
    }

    private func parseZipFile() throws {
        fileHandle.seekToEndOfFile()
        let fileSize = fileHandle.offsetInFile

        // Search for End of Central Directory
        let searchSize: UInt64 = Swift.min(fileSize, 65557)
        fileHandle.seek(toFileOffset: fileSize - searchSize)
        let searchData = fileHandle.readDataToEndOfFile()

        guard let eocdOffset = findEOCD(in: searchData) else {
            throw NSError(domain: "ZIPArchive", code: 1, userInfo: [NSLocalizedDescriptionKey: "Invalid ZIP"])
        }

        let eocdStart = Int(fileSize - searchSize) + eocdOffset

        fileHandle.seek(toFileOffset: UInt64(eocdStart))
        let eocdData = fileHandle.readData(ofLength: 22)
        guard eocdData.count == 22 else { throw NSError(domain: "ZIPArchive", code: 2, userInfo: nil) }

        let centralDirOffset = readUInt32(eocdData, at: 16)
        let entryCount = readUInt16(eocdData, at: 10)

        fileHandle.seek(toFileOffset: UInt64(centralDirOffset))

        for _ in 0..<entryCount {
            guard let entry = readCentralDirectoryEntry() else { break }
            entries.append(entry)
        }
    }

    private func findEOCD(in data: Data) -> Int? {
        let signature: [UInt8] = [0x50, 0x4B, 0x05, 0x06]
        for i in stride(from: data.count - 22, through: 0, by: -1) {
            if data[i] == signature[0] && data[i+1] == signature[1] &&
               data[i+2] == signature[2] && data[i+3] == signature[3] {
                return i
            }
        }
        return nil
    }

    private func readCentralDirectoryEntry() -> Entry? {
        let headerData = fileHandle.readData(ofLength: 46)
        guard headerData.count == 46 else { return nil }

        let sig = readUInt32(headerData, at: 0)
        guard sig == 0x02014B50 else { return nil }

        let compressionMethod = readUInt16(headerData, at: 10)
        let compressedSize = readUInt32(headerData, at: 20)
        let uncompressedSize = readUInt32(headerData, at: 24)
        let fileNameLength = readUInt16(headerData, at: 28)
        let extraLength = readUInt16(headerData, at: 30)
        let commentLength = readUInt16(headerData, at: 32)
        let localHeaderOffset = readUInt32(headerData, at: 42)

        let fileNameData = fileHandle.readData(ofLength: Int(fileNameLength))
        let fileName = String(data: fileNameData, encoding: .utf8) ?? ""

        fileHandle.seek(toFileOffset: fileHandle.offsetInFile + UInt64(extraLength + commentLength))

        return Entry(
            path: fileName,
            isDirectory: fileName.hasSuffix("/"),
            compressedSize: Int(compressedSize),
            uncompressedSize: Int(uncompressedSize),
            compressionMethod: compressionMethod,
            localHeaderOffset: UInt64(localHeaderOffset)
        )
    }

    func extractData(for entry: Entry) throws -> Data? {
        fileHandle.seek(toFileOffset: entry.localHeaderOffset)

        let localHeader = fileHandle.readData(ofLength: 30)
        guard localHeader.count == 30 else { return nil }

        let fileNameLen = readUInt16(localHeader, at: 26)
        let extraLen = readUInt16(localHeader, at: 28)

        fileHandle.seek(toFileOffset: fileHandle.offsetInFile + UInt64(fileNameLen + extraLen))

        let compressedData = fileHandle.readData(ofLength: entry.compressedSize)

        if entry.compressionMethod == 0 {
            return compressedData
        } else if entry.compressionMethod == 8 {
            return decompressDeflate(compressedData, expectedSize: entry.uncompressedSize)
        } else {
            logger.error("[RootfsZIP] unsupported compression method: \(entry.compressionMethod)")
            return nil
        }
    }

    private func decompressDeflate(_ data: Data, expectedSize: Int) -> Data? {
        guard expectedSize > 0 else { return Data() }

        var decompressed = Data(count: expectedSize)
        let result = decompressed.withUnsafeMutableBytes { destPtr -> Int in
            data.withUnsafeBytes { srcPtr -> Int in
                let dstSize = expectedSize
                let status = compression_decode_buffer(
                    destPtr.baseAddress!.assumingMemoryBound(to: UInt8.self),
                    dstSize,
                    srcPtr.baseAddress!.assumingMemoryBound(to: UInt8.self),
                    data.count,
                    nil,
                    COMPRESSION_ZLIB
                )
                return status
            }
        }

        if result > 0 {
            decompressed.count = result
            return decompressed
        }
        return nil
    }
}
