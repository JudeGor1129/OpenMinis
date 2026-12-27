# MicroTerm for Minis (unofficial)

**Type:** computer provider · **`static id`:** `io.github.xwl2256-commits.microterm-for-minis` · **Maintained at:** https://github.com/xwl2256-commits/microterm-for-minis

Run Alpine Linux (arm64) locally in [Minis](https://github.com/OpenMinis/OpenMinis) on iPhone. This independent computer provider adapts the browser workers from [MicroTerm](https://trylle.com/xlab/microterm) and the [TinyARM](https://trylle.com/xlab/tinyarm) emulator by xlab. It is not an official release of either project. No remote machine is required.

## Install

1. In a compatible iOS build of Minis, open **Settings → Computers → + → Add a Custom Computer Provider**. Review [provider.js](provider.js) and import this address:

   ```text
   https://raw.githubusercontent.com/xwl2256-commits/microterm-for-minis/main/provider.js
   ```

2. Add a computer using **MicroTerm for Minis (unofficial)**. **Enable Phone Network before running the first command.** It is off by default. Initial setup needs it to install bash, curl and networking tools, even if the built-in test passes without it.
3. Select the computer in a chat. Run `uname -m` (expect `aarch64`) and `cat /etc/alpine-release`. To add tools, run `apk add python3 nodejs npm git`.

Use Wi-Fi for setup. The first start fetches about 14 MB from this repo, then the Alpine minirootfs and packages from [Alpine Linux](https://alpinelinux.org/) or your configured mirror. Only use sources you trust: a checksum in a downloaded manifest detects corruption, not a malicious publisher.

## Requirements

- **iOS 18.2 or later.** Older systems lack a WebAssembly feature the emulator is made of; the provider says so before it downloads anything.
- **iOS 26:** builds of Minis up to 1.17 (30) and of Minis Bot up to 1.17 (28) stop with "the page is not isolated: no shared memory". This needs a later build of the app; no setting helps.
- iOS 18.2–18.x and iOS 27: works with these builds.
- **iOS 27.0 to 27.2 on an iPhone 13 or later:** up to version 1.0.1 of this provider the computer ended right after it started, because of a [bug in WebKit](https://bugs.webkit.org/show_bug.cgi?id=325447) that iOS 27.3 has corrected. Since 1.0.2 the provider avoids it, with little loss of speed. If you turned **JIT Compilation** off because of that, turn it on again.
- 1.0.2 was tested on a virtual iPhone (iOS 26.6), its emulator files also on an iPhone XS Max (iOS 18.3), and an earlier version on an iPhone with iOS 27.3. We had no iPhone with iOS 27.0 to 27.2 for a test.

## Update

Open one of its computers in **Settings → Computers**, then **Provider File → Check for Updates** (in builds of Minis without that, import the address again). Each computer then fetches the emulator files of the new version by itself at its next start (about 3 MB). Installed packages and files stay. Programs that ran in the computer when it was paused are not brought back that one time. Without a network, or if the new files do not start, the computer goes on with the files it has.

## What changed from upstream

| Area | Adaptation for Minis |
|---|---|
| Interface | Replaced the standalone web terminal UI with a Minis computer provider and embedded page. A guest agent carries separate command streams, exit codes, cancellation and interactive terminal sessions. |
| Files | Added a virtio 9P bridge to authorized chat folders, with a WebDAV fallback. The persistent ext4 disk uses browser storage. Disk I/O is batched and the disk template allows more inodes. |
| Network | Instead of the upstream WebSocket networking service, active commands use the phone for outbound TCP, UDP and ping. No inbound ports, multicast or QUIC. Phone commands also use the Minis bridge. |
| Startup | A small boot image starts the guest agent. Alpine is installed on a new disk rather than bundled. Linux uses a FUSE-enabled configuration and the `-minis.1` local suffix. |
| Execution | Modified TinyARM scheduling and Wasm code generation, worker buffer reuse, memory allocation and limits, the clock, garbage collection and snapshot handling. This distribution omits the optional precompiled code cache; programs may start more slowly. |

## Limits and data

Guest memory is 0.5–1 GB, and always 0.5 GB before iOS 26. **Memory (GB)** left empty means 1, or 0.5 on an iPhone with 4 GB (app builds that do not tell the phone's memory: 1, so set 0.5 there yourself). On iOS 26 and later a computer made with 1.0.1 or earlier keeps its 1 GB after an update: on an iPhone with 4 GB, clear the field. The emulator and the compiled programs take 0.6 to 0.7 GB more. iOS ends the page above 2 GB since iOS 26, and above 1.5 GB before. Installing and running 52 common commands took 1.2 GB at most, with 0.5 GB on iOS 18.3 as well as with 1 GB on iOS 26.6; there, pausing the idle computer took 1.6 GB for a moment. If iOS still ends the page, reduce memory or CPU cores. Prefer `apk` packages to large builds. The guest pauses after about five idle minutes; do not rely on background jobs. Installed packages and files on the guest disk persist between starts. **Deleting the computer deletes its disk.** Back up important files first.

This provider can run commands, access authorized chat files and invoke phone commands. Review the code and permissions before importing.

## If something goes wrong

- **It ends while it starts.** The same start then goes on with less: first without tail calls between compiled programs, which costs little, and only if that ends too without JIT compilation, several times as slow; the first command says so. Everything is tried again after a week, or as soon as you turn **JIT Compilation** off, save, turn it on and save.
- **The phone gets hot.** Emulating a processor keeps the phone's processor busy: a build of 13 minutes warmed the battery of an iPhone XS Max from 31.5 to 35.8 °C. Prefer packages to builds, and take the phone off the charger and out of its case for long jobs.
- **`SSL certificate problem`.** A proxy app on the phone that decrypts HTTPS also decrypts this computer's connections, and Alpine does not know its certificate. Leave those hosts out of the decryption, or add the certificate: `cat proxy.crt >> /etc/ssl/certs/ca-certificates.crt`.
- **`go build` takes very long the first time**: about 13 minutes for the smallest program on an iPhone XS Max. Later builds are much faster.

## Attribution and source

See [third-party notices and pinned upstream revisions](licenses/NOTICE.md), [source archives and build settings](sources/README.md) and the [Apache 2.0 license](LICENSE). Third-party components retain their respective licenses. Source for the provider, guest agent, image recipe, tests and the patches to the pinned upstream projects is in `src/`, `patches/`, `tests/` and `scripts/`. See [BUILDING.md](BUILDING.md). The release still contains prebuilt emulator and boot artifacts; a fresh build is needed for their changes.
