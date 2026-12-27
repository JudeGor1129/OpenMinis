// Unofficial Minis adaptation of MicroTerm and TinyARM by xlab (Apache-2.0); not an official release of either project. See licenses/NOTICE.md.
// A computer with no server: Alpine Linux (arm64) in an emulator (TinyARM and
// the workers of MicroTerm, Apache-2.0) inside this computer's browser page
// on the phone. The system is Alpine's own root file system, downloaded from
// Alpine (or from the address the user gives) at the first start; its packages
// come from the same place. The emulator, the kernel and the small program
// that runs the commands are in the folder files/ beside this file.
//
// - Commands run at the same time, each with its own stdout and stderr, and
//   stopping one ends everything it started.
// - The disk is in the browser's storage for this computer, so what is
//   installed stays. When the browser is closed for being idle the running
//   machine is saved as well, and the next command goes on from there.
// - The machine's kernel mounts the phone's folders itself, over 9P: the page
//   hands the messages to the app (minis.files). Network disks, and everything
//   with an older app or older emulator files, come over WebDAV instead.
// - The phone's commands and network, and WebDAV, come through host.phone.connect:
//   the machine has no network card, its connections, datagrams and pings
//   are made by the phone.

const PAGE = "<!doctype html><meta charset=\"utf-8\"><script>\n// The page the machine runs in. The emulator and its disk are workers; this\n// passes bytes between them and the provider (provider.js).\nconst enc = new TextEncoder(), dec = new TextDecoder();\nconst sleep = ms => new Promise(ok => setTimeout(ok, ms));\nconst b64 = u8 => u8.toBase64 ? u8.toBase64() : btoa(Array.from(u8, c => String.fromCharCode(c)).join(''));\nconst un64 = s => Uint8Array.fromBase64 ? Uint8Array.fromBase64(s) : Uint8Array.from(atob(s), c => c.charCodeAt(0));\nfunction join(list) { const r = new Uint8Array(list.reduce((n, u) => n + u.length, 0)); let at = 0; for (const u of list) { r.set(u, at); at += u.length; } return r; }\n\n// ---- the emulator's console pipe: lines \"\\x1eMTMUX1|kind|channel|payload\"\nconst RING = 1 << 20, PORT = 64;\nlet vm = null, ring, ringCtl, consoleTail = '', saved = null, stopped = null;\nconst events = { up: null, mode: null };\nconst once = name => new Promise(ok => { events[name] = ok; });\n\nfunction feed(line) {\n  const p = enc.encode('\\x1eMTMUX1|' + line + '\\n');\n  let w = Atomics.load(ringCtl, 1);\n  for (const b of p) { ring[w] = b; w = (w + 1) % ring.length; }\n  Atomics.store(ringCtl, 1, w);\n  Atomics.notify(ringCtl, 1);\n}\n// Straight into the ring, without strings: one put together byte by byte leaves 32\n// bytes of garbage for each of them, 320 MB for a download of 10 MB.\nconst PORT_HEAD = enc.encode('\\x1eMTMUX1|I|' + PORT + '|'), DIGITS = enc.encode('0123456789abcdef');\nfunction toPort(u8) {\n  const last = ring.length - 1; // its length is a power of two\n  for (let i = 0; i < u8.length; i += 16384) {\n    let w = Atomics.load(ringCtl, 1);\n    for (let k = 0; k < PORT_HEAD.length; k++, w = (w + 1) & last) ring[w] = PORT_HEAD[k];\n    for (let k = i; k < u8.length && k < i + 16384; k++) {\n      ring[w] = DIGITS[u8[k] >> 4];\n      ring[(w + 1) & last] = DIGITS[u8[k] & 15];\n      w = (w + 2) & last;\n    }\n    ring[w] = 10;\n    Atomics.store(ringCtl, 1, (w + 1) & last);\n    Atomics.notify(ringCtl, 1);\n  }\n}\nconst nibble = c => c < 58 ? c - 48 : (c | 32) - 87;\nlet lineParts = [];\nfunction fromVM(u8) {\n  let from = 0;\n  for (;;) {\n    const nl = u8.indexOf(10, from);\n    if (nl < 0) { if (from < u8.length) lineParts.push(u8.subarray(from)); return; }\n    lineParts.push(u8.subarray(from, nl));\n    from = nl + 1;\n    let line = lineParts[0];\n    if (lineParts.length > 1) {\n      line = new Uint8Array(lineParts.reduce((n, p) => n + p.length, 0));\n      let at = 0;\n      for (const p of lineParts) { line.set(p, at); at += p.length; }\n    }\n    lineParts = [];\n    onLine(line);\n  }\n}\nconst HEAD = enc.encode('\\x1eMTMUX1|D|');\nfunction onLine(l) {\n  if (l.length < HEAD.length || HEAD.some((b, i) => l[i] !== b)) return;\n  let i = HEAD.length, ch = 0;\n  while (l[i] !== 124) ch = ch * 10 + l[i++] - 48;\n  i++;\n  const n = (l.length - i) >> 1, out = new Uint8Array(n);\n  for (let k = 0; k < n; k++, i += 2) out[k] = nibble(l[i]) << 4 | nibble(l[i + 1]);\n  if (ch === PORT) return fromPort(out);\n  const text = dec.decode(out);\n  if (ch === 1) { if (text.includes('minis-agent up') && events.up) events.up(); } else consoleTail = (consoleTail + text).slice(-3000);\n}\n\n// ---- streams\nconst OPEN = 1, DATA = 2, ERR = 3, EOF = 4, CLOSE = 5, ACK = 6, RESET = 7, HELLO = 8, SIZE = 9, WINDOW = 256 << 10;\nconst PIPE = 128 << 10; // the emulator keeps no more than 256 KB for the machine to read\nlet streams = new Map(), nextId = 1, pipeRoom = PIPE, sendQueue = [], hello = null, buf = new Uint8Array(0);\n\nfunction pump() {\n  while (sendQueue.length && pipeRoom > 0) { const f = sendQueue.shift(); pipeRoom -= f.length; toPort(f); }\n}\nfunction frame(type, id, payload = new Uint8Array(0)) {\n  const f = new Uint8Array(9 + payload.length), v = new DataView(f.buffer);\n  v.setUint8(0, type); v.setUint32(1, id, true); v.setUint32(5, payload.length, true);\n  f.set(payload, 9);\n  sendQueue.push(f);\n  pump();\n}\nfunction ack(id, n) { const p = new Uint8Array(4); new DataView(p.buffer).setUint32(0, n, true); frame(ACK, id, p); }\nfunction fromPort(u8) {\n  if (buf.length) { const b = new Uint8Array(buf.length + u8.length); b.set(buf); b.set(u8, buf.length); buf = b; } else buf = u8;\n  let at = 0;\n  while (buf.length - at >= 9) {\n    const v = new DataView(buf.buffer, buf.byteOffset + at), n = v.getUint32(5, true);\n    if (buf.length - at < 9 + n) break;\n    onFrame(v.getUint8(0), v.getUint32(1, true), buf.slice(at + 9, at + 9 + n));\n    at += 9 + n;\n  }\n  buf = buf.slice(at);\n}\nfunction onFrame(type, id, p) {\n  if (type === HELLO) { if (hello) hello(JSON.parse(dec.decode(p))); return; }\n  if (type === OPEN) return phoneStream(id);\n  if (type === ACK && id === 0) { pipeRoom += new DataView(p.buffer).getUint32(0, true); return pump(); }\n  const s = streams.get(id);\n  if (!s) return;\n  if (type === ACK) { s.room += new DataView(p.buffer).getUint32(0, true); s.wake.splice(0).forEach(f => f()); }\n  else if (type === CLOSE) { streams.delete(id); s.gone = true; s.wake.splice(0).forEach(f => f()); s.on(CLOSE, p); }\n  else s.on(type, p);\n}\nfunction stream(id, on) { const s = { id, on, room: WINDOW, wake: [], gone: false }; streams.set(id, s); return s; }\n// One after another to the provider, which answers when it has room.\nfunction poster(channel, s) {\n  let last = Promise.resolve();\n  return (value, size) => {\n    last = last.then(async () => {\n      for (let i = 0; !await minis.post(channel, value) && i < 400; i++) await sleep(25); // it listens in a moment\n      if (size && !s.gone) ack(s.id, size);\n    });\n    return last;\n  };\n}\n\n// The machine connects to the phone's entry: the provider does it.\nfunction phoneStream(id) {\n  const s = stream(id, (type, p) => {\n    if (type === DATA) post({ d: b64(p) }, p.length);\n    else if (type === EOF) post({ end: true });\n    else if (type === CLOSE) post({ close: true });\n  });\n  const post = poster('p' + id, s);\n  minis.post('phone', id);\n}\nasync function send(s, u8) {\n  for (let i = 0; i < u8.length;) {\n    while (s.room <= 0 && !s.gone) await new Promise(ok => s.wake.push(ok));\n    if (s.gone) return false;\n    const n = Math.min(u8.length - i, s.room, 16384);\n    s.room -= n;\n    frame(DATA, s.id, u8.subarray(i, i + n));\n    i += n;\n  }\n  return true;\n}\nasync function fromPhone({ s: id, d, end, close }) {\n  const s = streams.get(id);\n  if (!s) return false;\n  if (d && !await send(s, un64(d))) return false;\n  if (end) frame(EOF, id);\n  if (close) { frame(CLOSE, id); streams.delete(id); s.gone = true; }\n  return true;\n}\n\n// ---- the phone's folders: the machine's kernel mounts them itself (9P). The\n// emulator gives us each message, the app answers it, and the answer goes back\n// through shared memory, whenever it is ready.\nconst FILES = 4 << 20, EIO = 5;\nconst FILE_CHANGES = new Set([14, 16, 18, 26, 72, 76, 118]); // create, symlink, mknod, setattr, mkdir, unlink, write\nlet filesOn = false, filesAt, filesRing, answers = [], quietFiles = [], allowed = new Map();\nfunction p9(kind, tag, numbers) { // a message of 32-bit numbers\n  const u = new Uint8Array(7 + 4 * numbers.length), v = new DataView(u.buffer);\n  v.setUint32(0, u.length, true); u[4] = kind; v.setUint16(5, tag, true);\n  numbers.forEach((n, i) => v.setUint32(7 + 4 * i, n, true));\n  return u;\n}\nfunction parts(u8) { // several messages in a row\n  const r = [], v = new DataView(u8.buffer, u8.byteOffset);\n  for (let at = 0; at < u8.length; at += r.at(-1).length) r.push(u8.subarray(at, at + v.getUint32(at, true)));\n  return r;\n}\nfunction sendQuiet() {\n  if (quietFiles.length) minis.files.message(b64(join(quietFiles.splice(0)))).catch(() => {});\n}\nasync function openFiles(state) {\n  if (!minis.files) return null; // an older app\n  try { await minis.files.open(state); } catch (e) { console.warn('phone folders:', e.message); return null; }\n  const sab = new SharedArrayBuffer(8 + FILES), link = new MessageChannel();\n  filesAt = new Int32Array(sab, 0, 2); filesRing = new Uint8Array(sab, 8);\n  // `quiet`: the worker has answered it itself. Those go with the next message.\n  link.port1.onmessage = async ({ data: { message, quiet } }) => {\n    const u8 = new Uint8Array(message), v = new DataView(message);\n    if (quiet) {\n      if (quietFiles.push(u8) === 1) setTimeout(sendQuiet, 5);\n      return;\n    }\n    const before = quietFiles.splice(0), list = [...before, u8];\n    // The machine asks for the attributes of every name it looks up, and again\n    // after a change: ask along.\n    const walk = u8[4] === 110;\n    if (walk ? u8.length > 17 : FILE_CHANGES.has(u8[4])) list.push(p9(24, 0xfffe, [v.getUint32(walk ? 11 : 7, true), 0x7ff, 0]));\n    let answer;\n    try {\n      const r = parts(un64(await minis.files.message(b64(join(list))))).slice(before.length);\n      answer = r[1] && r[1][4] === 25 ? join([r[1], r[0]]) : r[0];\n    } catch (e) { answer = p9(7, v.getUint16(5, true), [EIO]); }\n    answers.push(answer);\n    if (answers.length === 1) deliver();\n  };\n  filesOn = true;\n  return { sab, port: link.port2, kept: !!state };\n}\nfunction deliver() {\n  while (answers.length) {\n    const u8 = answers[0], w = Atomics.load(filesAt, 1), used = (w - Atomics.load(filesAt, 0) + FILES) % FILES;\n    if (used + u8.length >= FILES) return setTimeout(deliver, 1);\n    const first = Math.min(u8.length, FILES - w);\n    filesRing.set(u8.subarray(0, first), w);\n    filesRing.set(u8.subarray(first), 0);\n    Atomics.store(filesAt, 1, (w + u8.length) % FILES);\n    Atomics.notify(filesAt, 1);\n    answers.shift();\n  }\n}\n// Opens a chat's folders to the machine: its token does.\nfunction allowFiles(token) {\n  if (!filesOn || !token) return false;\n  if (!allowed.has(token)) {\n    const p = minis.files.allow(token).then(() => true, e => { console.warn('phone folders:', e.message); allowed.delete(token); return false; });\n    allowed.set(token, p);\n  }\n  return allowed.get(token);\n}\n\n// ---- commands\nconst jobs = new Map();\nasync function run({ id, request }) {\n  const no = nextId; nextId += 2;\n  let exit = null;\n  const s = stream(no, (type, p) => {\n    if (type === DATA) post({ o: b64(p) }, p.length);\n    else if (type === ERR) post({ e: b64(p) }, p.length);\n    else if (type === EOF) exit = JSON.parse(dec.decode(p)).exit;\n    else if (type === CLOSE) { jobs.delete(id); post(exit === null ? { failed: dec.decode(p) || 'the machine stopped' } : { x: exit }); }\n  });\n  const post = poster(id, s);\n  jobs.set(id, s);\n  commands = request.commands || []; // the agent keeps the phone's commands of the last request\n  const direct = await allowFiles(request.filesToken);\n  if (s.gone) return; // stopped meanwhile\n  frame(OPEN, no, enc.encode(JSON.stringify({ k: 'exec', time: Date.now(), ...request, direct })));\n}\n// A terminal: `d` is what was typed, base64. false: it is over.\nasync function input({ id, d }) { const s = jobs.get(id); return s ? send(s, un64(d)) : false; }\nfunction resize({ id, cols, rows }) {\n  const s = jobs.get(id), p = new Uint8Array(4), v = new DataView(p.buffer);\n  v.setUint16(0, cols, true); v.setUint16(2, rows, true);\n  if (s) frame(SIZE, s.id, p);\n}\nfunction stop(id) {\n  const s = jobs.get(id);\n  if (s) { frame(CLOSE, s.id, enc.encode('stopped')); streams.delete(s.id); s.gone = true; jobs.delete(id); }\n}\n\n// ---- how busy the machine is\nlet ticks = null, figures = null, asked = 0, commands = [];\nfunction stats() {\n  if (!jobs.size) return null; // not while it starts or is being saved\n  const since = performance.now() - asked;\n  if (figures && since < 1000) return figures; // two views may ask\n  if (since > 10000) ticks = null;\n  asked = performance.now();\n  const first = ticks ? '' : 'head -n 1 /proc/stat; sleep 0.3; ';\n  return figures = new Promise((ok, no) => {\n    const num = nextId; nextId += 2;\n    let text = '';\n    const s = stream(num, (type, p) => {\n      if (type === DATA) { text += dec.decode(p); ack(s.id, p.length); }\n      else if (type === CLOSE) { try { ok(readStats(text)); } catch (e) { no(e); } }\n    });\n    frame(OPEN, num, enc.encode(JSON.stringify({ k: 'exec', time: Date.now(), chat: 'stats', env: {}, commands, command: first + 'head -n 1 /proc/stat; cat /proc/meminfo; stat -f -c \"disk %S %b %f\" /' })));\n  });\n}\nfunction readStats(text) {\n  const kb = k => 1024 * new RegExp('^' + k + ': +([0-9]+)', 'm').exec(text)[1];\n  // user nice system idle iowait irq softirq steal (guest is part of user)\n  let was;\n  for (const [, line] of text.matchAll(/^cpu +(.*)$/mg)) {\n    const cpu = line.split(' ').map(Number);\n    was = ticks;\n    ticks = { all: cpu.slice(0, 8).reduce((a, b) => a + b, 0), idle: cpu[3] + cpu[4] };\n  }\n  const [size, blocks, free] = /^disk (.*)$/m.exec(text)[1].split(' ').map(Number), total = kb('MemTotal');\n  return {\n    cpu: was && ticks.all > was.all ? 100 * (1 - (ticks.idle - was.idle) / (ticks.all - was.all)) : undefined,\n    memoryUsed: total - kb('MemAvailable'), memoryTotal: total, diskUsed: size * (blocks - free), diskTotal: size * blocks\n  };\n}\n\n// ---- the machine\nasync function greet(ms) {\n  const until = performance.now() + ms;\n  while (performance.now() < until) {\n    const answer = new Promise(ok => { hello = ok; });\n    sendQueue = []; pipeRoom = PIPE; buf = new Uint8Array(0);\n    frame(RESET, 0, enc.encode(JSON.stringify({ time: Date.now() })));\n    const h = await Promise.race([answer, sleep(1500)]);\n    if (h) { hello = null; pipeRoom = PIPE; return h; }\n  }\n  return null;\n}\n\n// A new disk has no system: the root file system goes to the machine, which\n// unpacks it.\nasync function installSystem(repositories, noSystem) {\n  if (noSystem) throw new Error(noSystem);\n  const r = await fetch('system.tar.gz');\n  if (!r.ok) {\n    const why = await r.text();\n    throw new Error('the system could not be downloaded: ' + r.status + (/</.test(why) ? '' : ' ' + why.slice(0, 300)));\n  }\n  const no = nextId; nextId += 2;\n  let done;\n  const over = new Promise((ok, no) => { done = { ok, no }; });\n  over.catch(() => {});\n  let exit = null;\n  const s = stream(no, (type, p) => {\n    if (type === EOF) exit = 0;\n    else if (type === CLOSE) exit === 0 ? done.ok() : done.no(new Error(dec.decode(p) || 'the machine stopped'));\n  });\n  frame(OPEN, no, enc.encode(JSON.stringify({ k: 'system', time: Date.now(), repositories })));\n  // No more bytes than were checked: the answer ends with an error when the sum is wrong.\n  const all = new Uint8Array(await r.arrayBuffer());\n  if (await send(s, all)) frame(EOF, no);\n  await over;\n  return all.length;\n}\n\n// The emulator's cores ask for this. These buffers can grow, which makes them new\n// memory that nobody writes to: older WebKit may fill a plain one with zeros.\nlet collectedAt = 0;\nnew BroadcastChannel('collect').onmessage = () => {\n  if (performance.now() - collectedAt < 1000) return;\n  collectedAt = performance.now();\n  try { for (let i = 0; i < 32; i++) new ArrayBuffer(128 << 20, { maxByteLength: 128 << 20 }).transferToFixedLength(0); } catch {}\n};\n\n// A function whose last act is a call it does not come back from, which the\n// emulator is made of: Safari has it since iOS 18.2.\nconst TAIL_CALL = new Uint8Array([0, 97, 115, 109, 1, 0, 0, 0, 1, 4, 1, 96, 0, 0, 3, 2, 1, 0, 10, 6, 1, 4, 0, 18, 0, 11]);\n// Whether this start goes on from a saved machine.\nconst resumes = !!localStorage.getItem('files') && !localStorage.getItem('starting');\n\n// A command of our own, without output.\nfunction quietly(command) {\n  return new Promise(ok => {\n    const no = nextId; nextId += 2;\n    const s = stream(no, (type, p) => {\n      if (type === DATA || type === ERR) ack(s.id, p.length);\n      else if (type === CLOSE) ok();\n    });\n    frame(OPEN, no, enc.encode(JSON.stringify({ k: 'exec', time: Date.now(), plain: true, chat: 'setup', env: {}, command })));\n  });\n}\n\n// A file the emulator is made of, from the first place that gives it: one that has\n// nothing more to say for a while is left. The app keeps the file, and gives that to\n// whoever asks for it from now on.\nasync function bringFile(name, places) {\n  const why = [];\n  for (let i = 0; i < places; i++) {\n    const silence = new AbortController();\n    let timer;\n    const heard = () => { clearTimeout(timer); timer = setTimeout(() => silence.abort(), i < places - 1 ? 15000 : 60000); };\n    try {\n      heard();\n      const r = await fetch((i ? 'place' + i + '/' : '') + name, { signal: silence.signal });\n      if (r.ok) {\n        for (const reader = r.body.getReader(); !(await reader.read()).done;) heard();\n        return;\n      }\n      why.push(r.status);\n    } catch (e) { why.push(e.message); } finally { clearTimeout(timer); }\n  }\n  throw new Error('the emulator files could not be downloaded: ' + name + ': ' + why.join(', '));\n}\nasync function bringFiles(names, places) {\n  const left = names.slice();\n  await Promise.all([1, 2, 3, 4].map(async () => { while (left.length) await bringFile(left.shift(), places); }));\n}\n\nasync function boot({ manifest, cores, memoryMB, diskMB, repositories, noSystem, bring, places, jit, os }) {\n  const t0 = performance.now(), notes = [];\n  if (!WebAssembly.validate(TAIL_CALL)) throw new Error('this computer needs iOS 18.2 or later' + (os ? ' (this is ' + os + ')' : ''));\n  if (!self.crossOriginIsolated) throw new Error('the page is not isolated: no shared memory');\n  if (navigator.storage.persist) await navigator.storage.persist().catch(() => {});\n  await bringFiles(bring || [], places || 1);\n  const diskCtl = new SharedArrayBuffer(64), diskData = new SharedArrayBuffer(2 << 20), link = new MessageChannel();\n  const disk = new Worker('opfs-disk-worker.js');\n  const ready = await new Promise((ok, no) => {\n    disk.onerror = e => no(new Error('disk worker: ' + e.message));\n    disk.onmessage = e => e.data.type === 'ready' ? ok(e.data) : e.data.type === 'error' && no(new Error('disk: ' + e.data.error));\n    disk.postMessage({ type: 'init', packId: manifest.id, targetBytes: diskMB * 1048576, isIOS: true, ctrlSab: diskCtl, payloadSab: diskData,\n      templateUrl: new URL('microterm-ext4-template.mtsparse.gz', location.href).href, opPort: link.port1 }, [link.port1]);\n  });\n  disk.onmessage = e => { if (e.data.type === 'io-error') { notes.push('disk ' + e.data.op + ' at ' + e.data.offset + ': ' + e.data.error); console.error(notes.at(-1)); } };\n\n  const input = new SharedArrayBuffer(8 + RING);\n  ringCtl = new Int32Array(input, 0, 2); ring = new Uint8Array(input, 8);\n  const up = once('up'), mode = once('mode');\n  let failed;\n  const dead = new Promise((_, no) => { failed = no; });\n  dead.catch(() => {});\n  vm = new Worker('microterm-worker.js');\n  vm.onerror = e => failed(new Error('emulator: ' + e.message));\n  vm.onmessage = ({ data: m }) => {\n    if (m.type === 'stdout') fromVM(new Uint8Array(m.buffer));\n    else if (m.type === 'stderr') notes.push(dec.decode(new Uint8Array(m.buffer)).slice(0, 300));\n    else if (m.type === 'vm-boot-mode') events.mode(m);\n    else if (m.type === 'snapshot-saved') { if (saved) saved(m); }\n    else if (m.type === 'worker-debug' && m.level !== 'info') notes.push(m.event + ' ' + JSON.stringify(m.details).slice(0, 300));\n    else if (m.type === 'status' && (m.status === 'error' || m.status === 'exit')) {\n      stopped = m.detail || m.status;\n      failed(new Error(stopped + '\\n' + notes.slice(-5).join('\\n') + '\\n' + consoleTail.slice(-600)));\n      for (const [id, s] of streams) { streams.delete(id); s.gone = true; s.on(CLOSE, enc.encode('the machine stopped')); }\n    }\n  };\n  // A saved machine that ends the page while it is brought back (iOS does that when\n  // it takes too much memory) would do so at every start: this one is without it.\n  if (localStorage.getItem('starting')) {\n    localStorage.removeItem('files');\n    await navigator.storage.getDirectory().then(d => d.removeEntry('microterm-snapshots', { recursive: true }))\n      .then(() => notes.push('the saved machine did not come back: started anew'), () => {}); // there may be none\n  }\n  localStorage.setItem('starting', '1');\n  const kept = localStorage.getItem('files');\n  localStorage.removeItem('files'); // of the saved machine, for this start only\n  const phoneFiles = await openFiles(kept || '');\n  // The emulator's one memory has the machine's in it and up to 512 MB for its own\n  // use (it takes 170 MB with 4 cores, 300 MB with 8). Not said to be iOS, or the machine would get 384 MB.\n  vm.postMessage({\n    type: 'boot', wasmUrl: 'tinyarm.wasm', packBaseUrl: new URL('.', location.href).href, manifest, env: [], enableNet: false, jitEnabled: jit !== false, isIOS: false, guestRamMiB: memoryMB, maxMemoryPages: (memoryMB + 512) * 16,\n    args: ['-config', '/pack/config', '-console-channel', '1', ...(cores > 1 ? ['-smp', String(cores)] : [])], stdinBuffer: input,\n    dataDisk: { ctrlSab: diskCtl, payloadSab: diskData, sizeBytes: ready.sizeBytes, opPort: link.port2 }, phoneFiles\n  }, phoneFiles ? [link.port2, phoneFiles.port] : [link.port2]);\n  const how = await Promise.race([mode, dead]), t1 = performance.now();\n  let h = how.resumedFromSnapshot ? await Promise.race([greet(6000), dead]) : null;\n  if (!h) {\n    if (!how.resumedFromSnapshot) await Promise.race([up, dead, sleep(120000)]);\n    feed('O|' + PORT + '|minis');\n    h = await Promise.race([greet(20000), dead]);\n  }\n  if (!h) throw new Error('the machine did not start: ' + notes.slice(-5).join('\\n') + '\\n' + consoleTail.slice(-600));\n  localStorage.removeItem('starting');\n  const t2 = performance.now();\n  let system;\n  if (h.system === false) system = { bytes: await Promise.race([installSystem(repositories, noSystem), dead]), ms: Math.round(performance.now() - t2) };\n  // Programs that ask for much more memory than they use (cargo: 512 MB at its\n  // start) would be refused on a small machine.\n  await Promise.race([quietly('echo 1 > /proc/sys/vm/overcommit_memory'), dead, sleep(5000)]);\n  return { version: h.version, system, resumed: how.resumedFromSnapshot, prepare: Math.round(t1 - t0), boot: Math.round(t2 - t1), diskMB: Math.round(ready.sizeBytes / 1048576), safeMode: h.safeMode, notes };\n}\nlet booting = null;\nconst start = arg => booting = booting || boot(arg);\n\n// Closed for being idle: the whole machine is saved, and goes on from there.\n// Should that fail, the disk is still good: the next start boots from it.\nminis.onsuspend = async () => {\n  if (!booting || jobs.size || stopped) return;\n  await booting;\n  const asked = performance.now(), no = nextId; nextId += 2;\n  const synced = await Promise.race([new Promise(ok => { stream(no, t => { if (t === CLOSE) ok(true); }); frame(OPEN, no, enc.encode('{\"k\":\"sync\"}')); }), sleep(3000)]);\n  const t = performance.now(), done = new Promise(ok => { saved = ok; });\n  feed('S|0|/snap/snapshot.bin');\n  // The app waits for 10 s in all. A machine of 0.5 GB took 3 s on an iPhone XS Max, one\n  // of 0.75 GB with other data in every page more than 6 when the phone was short of memory.\n  const r = await Promise.race([done, sleep(Math.max(9000 - (t - asked), 0))]);\n  // The files its kernel holds, by their numbers: it stands still now. Without\n  // them it does not go on: the next start is a new one.\n  if (r && r.ok && filesOn) { await sleep(20); sendQuiet(); localStorage.setItem('files', await minis.files.state()); }\n  return { synced: !!synced, ok: !!(r && r.ok), ms: Math.round(performance.now() - t), bytes: r && r.snapshotBytes };\n};\n</script>\n";
const ENTRY = 'http://127.0.0.1:7080';
const ALPINE = 'https://dl-cdn.alpinelinux.org/alpine/v3.25/releases/aarch64/alpine-minirootfs-3.25.1-aarch64.tar.gz';
// The disk's largest size; it takes what is written. The number of files grows
// with it. 64 GB is the most its file system can grow to. An older, smaller disk is
// enlarged at the next cold start and can never be made smaller again.
const DISK_MB = 65536;
const KEPT = { signal: null }; // the page's, not a command's
// What the emulator's cores load as their JIT host: the real one, which then says
// less about this browser than it found. `without`: 4 is tail calls, 64 an iPhone,
// which gets 2,048 compiled blocks for each core; 256 gets 2,048 for all of them.
// `late`: in iOS 26.2 a core cannot copy to or fill memory that another thread added
// after the core was made (WebKit bug 303387; which release has the correction is not
// said, so 26.3 counts too). There a core is made only when it starts to run: the
// machine has its memory by then.
const jitHost = (without, instead, late) => `importScripts('tinyarm-jit-host.js');
{ const p = TinyArmJitHost.prototype, caps = p.caps; p.caps = function () { const c = caps.call(this); return c & ~${without} | (c & 64 ? ${instead} : 0); }; }` + (late ? `
if (/cpu-worker/.test(self.location)) {
  const p = TinyArmJitHost.prototype, bind = p.bind;
  p.bind = function (instance) { instance.host = this; };
  WebAssembly.instantiate = async (module, imports) => ({ get exports() {
    const made = new WebAssembly.Instance(module, imports);
    Object.defineProperty(this, 'exports', { value: made.exports });
    bind.call(this.host, made);
    return made.exports;
  } });
}` : '');

class MicroTermForMinis extends ComputerProvider {
  static id = 'io.github.xwl2256-commits.microterm-for-minis';
  static name = 'MicroTerm for Minis (unofficial)';
  static version = '1.0.2';
  static api = 1;
  static description = 'Alpine Linux in an emulator on this iPhone. The first start downloads about 14 MB plus Alpine, the first command some tools.';
  static browser = true;
  static prestart = true;   // the default: started when a chat on it opens
  static icon = 'emulator';
  static system = {
    platform: 'linux', arch: 'arm64', shell: '/bin/bash', home: '/root', packageManager: 'apk',
    notes: 'It is an emulated computer with 0.5 to 1 GB of memory (see `free -m`): slower than a real one, so prefer `apk add` over compiling. It starts as a small Alpine with bash and curl; add python3, git and the like with `apk add`. '
      + 'Installed packages and files stay. TCP, UDP and ping (also traceroute) go out through the phone and only while a command is running; there is no QUIC (HTTP/3), no multicast, and nothing can connect to it from outside. '
      + 'It is paused some minutes after the last command, with everything that runs in the background.'
  };
  static fields = [
    { key: 'system', type: 'text', label: 'Alpine System', required: true, default: ALPINE, help: 'A root file system for arm64 (.tar.gz) from Alpine or a mirror. Used once, for a new computer; its packages come from the same place.' },
    { key: 'source', type: 'text', label: 'Emulator Files', required: true, default: 'https://raw.githubusercontent.com/xwl2256-commits/microterm-for-minis/main', help: 'The address of the folder with files.json. Needed for the first start only.' },
    { key: 'cores', type: 'number', label: 'CPU Cores', default: 4 },
    { key: 'memory', type: 'number', label: 'Memory (GB)', placeholder: 'Automatic', help: 'From 0.5 to 1. Empty: 1, or 0.5 on an iPhone with 4 GB of memory. Before iOS 26 it is always 0.5. The emulator needs some more on top. With too much for this phone, iOS ends the computer when it fills its memory.' },
    { key: 'jit', type: 'toggle', label: 'JIT Compilation', default: true, help: 'Programs run several times as fast with it. Leave it on: if iOS ends this computer while it starts, it goes on with less of it by itself.' }
  ];
  static capabilities = {
    phoneFiles: true, phoneCommands: true, phoneNetwork: 'proxy', stop: true, persistentDisk: true,
    background: { reason: 'the machine is paused some minutes after the last command' }
  };
  // Eight downloads at once through the emulated network time out; four work.
  static mcp = {
    stdio: true, http: true, sse: true, libc: 'musl',
    runtimes: { python3: 'install', uvx: 'install', npx: 'install' },
    install: true, daemon: { maxSeconds: 120 },
    limits: { servers: 2, memoryMB: 900, downloads: 4 },
    notes: 'The first use of a server takes about a minute. Packages without musl wheels cannot be installed.'
  };

  // Where the emulator's files are. GitHub refuses a network for a while when many
  // people share it (429), and some networks reach only one of the two: a folder in
  // a GitHub repository is also at jsDelivr, and the other way round.
  places(source) {
    const base = source.trim().replace(/\/+$/, '');
    const at = /^https:\/\/raw\.githubusercontent\.com\/([^/]+\/[^/]+)\/(?:refs\/(?:heads|tags)\/)?([^/]+)(\/.*)?$/.exec(base)
      || /^https:\/\/[a-z]+\.jsdelivr\.net\/gh\/([^/]+\/[^/@]+)@([^/]+)(\/.*)?$/.exec(base);
    if (!at) return [base];
    const [, repository, ref, path = ''] = at;
    return [...new Set([base, `https://raw.githubusercontent.com/${repository}/${ref}${path}`,
      `https://cdn.jsdelivr.net/gh/${repository}@${ref}${path}`, `https://fastly.jsdelivr.net/gh/${repository}@${ref}${path}`])];
  }

  // Their list: asked for once, again by a test of the computer, and after an update
  // of this file, which may come with other ones. Without an answer: those it has.
  listing(config, kept, fresh) {
    const places = this.places(config.source), known = kept && places.includes(kept.base) && !fresh;
    if (known && kept.by === this.constructor.version) return kept;
    // For commands that start together, and no more than once while there is no answer.
    if (!known || !this.asked) this.asked = this.ask(places, known ? 5000 : places.length > 1 ? 15000 : 60000).catch(e => { if (kept) return kept; throw e; });
    return this.asked;
  }

  async ask(places, ms) { // an older app's host.fetch has no time limit
    const why = [];
    for (const base of places) {
      const r = await Promise.race([host.fetch(base + '/files.json', { timeout: ms }), host.sleep(ms).then(() => ({ status: 'nothing' }))]).catch(e => ({ status: e.message }));
      if (r.ok && r.json && r.json.files) return Object.assign({ base, by: this.constructor.version }, r.json);
      why.push(base + '/files.json answered ' + (r.ok ? 'something else' : r.status));
    }
    throw new Error('the emulator files cannot be reached: ' + why.join('; '));
  }

  // The root file system and its packages' addresses. Alpine and its mirrors
  // have the checksum beside each file.
  async system(config) {
    const url = String(config.system || ALPINE).trim();
    if (!/^https?:\/\//.test(url)) throw new Error('Alpine System is not a web address: ' + url);
    const at = /^(.*\/(?:v\d+\.\d+|edge))\/releases\/[^/]+\/[^/]+$/.exec(url);
    const repositories = at ? [at[1] + '/main', at[1] + '/community'] : [];
    const file = { url, keep: false };
    if (host.store.get('installed')) return { file, repositories }; // not downloaded again
    const r = await host.fetch(url + '.sha256').catch(() => null);
    const sum = r && r.ok && /^\s*([0-9a-f]{64})\b/i.exec(r.text);
    if (sum) file.sha256 = sum[1].toLowerCase();
    // Only a new disk needs it, so this is no error yet.
    else if (url === ALPINE) return { file, repositories, problem: 'Alpine cannot be reached: ' + (r ? 'its checksum answered ' + r.status : 'no answer') };
    else console.warn('no checksum beside', url);
    return { file, repositories };
  }

  // How programs are compiled: 0 with everything, 1 without tail calls, 2 not at
  // all. iOS 27.0 to 27.2 ends the page at the first tail call from one compiled
  // block into another (WebKit bug 325447; right again in 27.3). A start that ended
  // the page makes those of the next week go a step down, unless this file, iOS or a
  // setting of the computer is another by then.
  jit(config) {
    const os = String(host.app && host.app.osVersion || '');
    const at = [this.constructor.version, os, config.cores, config.memory].join(' '), kept = host.store.get('jit');
    const step = config.jit === false ? 2 : /^27\.[0-2](\.|$)/.test(os) ? 1 : 0;
    if (kept && kept.at === at && Date.now() - kept.since < 7 * 86400000 && config.jit !== false) return { at, step: Math.max(kept.step, step), told: kept.told };
    if (kept) host.store.delete('jit');
    return { at, step };
  }

  // The page ended with `jit`. Another command that saw it too may have said so already.
  lower(jit, config) {
    if (jit.step < 2 && this.jit(config).step === jit.step) host.store.set('jit', { at: jit.at, step: jit.step + 1, since: Date.now() });
  }

  async machine(config, signal, fresh) {
    if (!host.phone) throw new Error('this version of the app is too old for this file');
    const kept = host.store.get('files'), list = await this.listing(config, kept, fresh);
    const system = await this.system(config);
    // Before the first start with them the page brings the files here, each from the
    // first place that gives it: the app keeps them by their checksums, whatever the
    // address. The machine's own image is needed only for a new disk.
    const names = Object.keys(list.files), image = name => name.startsWith('rootfs-');
    const version = names.map(name => list.files[name].sha256.slice(0, 8)).join('');
    // A list from before an update of this file is of files that this phone has, and
    // perhaps of one that was never used and so is not here.
    const bring = list.by !== this.constructor.version || host.store.get('brought') === version ? [] : names.filter(name => !image(name) || !host.store.get('installed'));
    const places = bring.length ? [list.base, ...this.places(config.source).filter(p => p !== list.base)] : [list.base];
    const cores = Math.min(Math.max(Math.trunc(config.cores || 4), 1), 8);
    // iOS ends the page when it takes too much: above 2 GB since iOS 26, above 1.5 GB
    // before. The machine's memory counts in full once it was used, or saved, and the
    // emulator and the compiled programs take 0.6 to 0.7 GB more, so before iOS 26 there
    // is room for 0.5 GB only. Older apps do not say how much the phone has.
    const app = host.app || {}, older = app.platform !== 'macos' && parseInt(app.osVersion) < 26;
    const set = +config.memory || (app.memoryMB < 5000 ? 0.5 : 1);
    const memoryMB = older ? 512 : Math.round(Math.min(Math.max(set, 0.5), 1) * 1024);
    let page, how;
    for (let left = 5; !how; left--) {
      const jit = this.jit(config), files = {}, os = String(host.app && host.app.osVersion || ''), failed = this.failed;
      const own = jitHost(jit.step ? 4 | 64 : 64, 256, /^26\.[23](\.|$)/.test(os));
      if (!system.problem) files['system.tar.gz'] = system.file;
      const as = name => name === 'tinyarm-jit.js' ? 'tinyarm-jit-host.js' : name;
      for (const name of names) {
        if (jit.step && name.startsWith('jit-lib')) continue; // it is made of tail calls
        places.forEach((base, i) => {
          files[(i ? 'place' + i + '/' : '') + as(name)] = { url: base + '/files/' + name, sha256: list.files[name].sha256, keep: !image(name) || bring.includes(name) };
        });
      }
      files['tinyarm-jit.js'] = own;
      // The app removes every file that the page does not name: those it had are named
      // until the new ones have started, for the way back.
      if (kept) for (const name of Object.keys(kept.files)) {
        const sha256 = kept.files[name].sha256;
        if (!image(name) && !(list.files[name] && list.files[name].sha256 === sha256)) files['before/' + name] = { url: kept.base + '/files/' + name, sha256, keep: true };
      }
      page = await host.browser.open({ html: PAGE, files, idleSeconds: 300, phoneFiles: true });
      let resumed = false, ready;
      if (!page.reused) this.servePhone(page).catch(e => {
        console.warn('phone connections:', e.message);
        // Ended by iOS right after the start, when the programs have only begun. Not when
        // the app has closed it, as it does when the phone is short of memory.
        if (!resumed && Date.now() - ready < 10000 && !e.message.includes('the browser was closed')) this.lower(jit, config);
      });
      try {
        if (!page.reused) this.page = null;
        if (!this.page) resumed = await page.evaluate('resumes', null, { signal });
        how = await page.evaluate('start(arg)', { manifest: list.manifest, cores, memoryMB, diskMB: DISK_MB, repositories: system.repositories, noSystem: system.problem,
          bring: bring.map(as).filter(name => files[name]), places: places.length, jit: jit.step < 2, os: os && 'iOS ' + os }, { timeout: 290000, signal });
        ready = Date.now();
      } catch (e) {
        if (signal && signal.aborted) throw e;
        // Not by the error's words: they are another with each app and language. An older app says a little later that the page is gone.
        await host.sleep(500);
        const alive = await page.alive();
        if (alive || this.failed !== failed) { // or another command that waited for this start has closed it
          this.failed = {};
          if (alive) {
            host.store.delete('brought'); // perhaps iOS has removed some of them
            await page.close().catch(() => {});
            this.failed = {};
          }
          // Other files than before, after an update: with those it had, then.
          if (!kept || fresh || list.by === kept.by || !this.places(config.source).includes(kept.base)) throw e;
          console.warn('the new emulator files did not start:', e.message);
          this.asked = Promise.resolve(kept);
          return this.machine(config, signal);
        }
        // iOS ended it. A saved machine is not brought back a second time (the page
        // sees to that); a new one is started with less.
        console.warn('the page ended while the machine started: ' + (resumed ? 'saved machine' : 'JIT step ' + jit.step));
        if (!left || !resumed && jit.step === 2) throw new Error('The page this computer runs in ended while it started. Lower Memory (GB) or CPU Cores in its settings.');
        if (!resumed) this.lower(jit, config);
      }
    }
    this.page = page;
    this.agent = how.version || 1;
    // For a machine that runs already they are for its next start.
    if (list !== kept && (fresh || !page.reused)) host.store.set('files', list);
    if (bring.length && !page.reused) host.store.set('brought', version);
    if (!page.reused) console.log('machine ready', JSON.stringify(how), 'JIT step', this.jit(config).step);
    if (how.system) host.store.set('installed', system.file.url);
    if (how.safeMode) console.warn('the disk could not be used: nothing written now will stay');
    return page;
  }

  // Starts the machine, or finds it running.
  connect(ctx, fresh) { return this.machine(ctx.config, ctx.signal, fresh); }

  // The machine's connections to the phone's entry, for as long as the page lives.
  async servePhone(page) {
    for await (const id of await page.messages('phone', KEPT)) {
      this.join(page, id).catch(e => page.evaluate('fromPhone(arg)', { s: id, close: true }, KEPT).catch(() => {}));
    }
  }

  async join(page, id) {
    const [out, conn] = await Promise.all([page.messages('p' + id, KEPT), host.phone.connect()]);
    const down = (async () => {
      for await (const d of conn) if (!await page.evaluate('fromPhone(arg)', { s: id, d }, { timeout: 86400000, signal: null })) return;
      await page.evaluate('fromPhone(arg)', { s: id, end: true }, KEPT);
    })();
    // Never left half open: whoever waits for the rest would wait forever.
    down.catch(e => { console.warn('phone connection:', e.message); page.evaluate('fromPhone(arg)', { s: id, close: true }, KEPT).catch(() => {}); conn.close(); });
    try {
      for await (const m of out) {
        if (m.d) await conn.write(m.d);
        else if (m.end) await conn.end();
        else break;
      }
    } finally { await conn.close(); }
  }

  // What a command or a terminal gets, for the program in the machine.
  request(req, ctx) {
    const phone = ctx.phone, env = Object.assign({}, req.env, phone.env(ENTRY));
    const request = {
      env, chat: req.session,
      filesToken: phone.files.allowed ? phone.files.token : '', readOnly: phone.files.allowed ? phone.files.readOnly : [],
      webdavOnly: phone.files.allowed ? phone.files.webdavOnly || [] : [],
      commands: phone.commands.allowed ? phone.commands.names : [],
      networkToken: phone.network.allowed ? new URL(env.MINIS_PHONE_PROXY).password : ''
    };
    delete env.MINIS_PHONE_PROXY; // every connection goes that way by itself
    return request;
  }

  async *exec(req, ctx) {
    const page = await this.connect(ctx);
    if (ctx.signal.aborted) return;
    const jit = this.jit(ctx.config);
    if (ctx.config.jit !== false && jit.step === 2 && !jit.told) {
      host.store.set('jit', Object.assign(host.store.get('jit'), { told: true }));
      yield { stderr: '[This computer now runs without JIT compilation, several times as slow: the page it runs in had ended while it started. JIT is tried again in a week, or as soon as JIT Compilation has been switched off and on in the computer\'s settings.]\n' };
    }
    const request = Object.assign(this.request(req, ctx), { command: req.command });
    const id = host.uuid(), output = await page.messages(id);
    ctx.signal.addEventListener('abort', () => { page.evaluate('stop(arg)', id, KEPT).catch(() => {}); output.return(); });
    await page.evaluate('run(arg)', { id, request });
    for await (const m of output) {
      if (m.o !== undefined) yield { stdout: m.o, base64: true };
      else if (m.e !== undefined) yield { stderr: m.e, base64: true };
      else if (m.failed !== undefined) throw new Error(m.failed);
      else { yield { exit: m.x }; return; }
    }
  }

  // The computer's screen: bash on a terminal, until it is closed.
  async terminal(req, ctx) {
    const page = await this.connect(ctx);
    if (this.agent < 2) throw new Error('the emulator files are of an older version, without a terminal');
    const id = host.uuid(), output = await page.messages(id, { signal: ctx.signal });
    const request = Object.assign(this.request(req, ctx), { terminal: true, cols: req.cols, rows: req.rows });
    await page.evaluate('run(arg)', { id, request }, KEPT);
    return {
      async *[Symbol.asyncIterator]() {
        for await (const m of output) {
          if (m.o !== undefined || m.e !== undefined) yield { stdout: m.o !== undefined ? m.o : m.e, base64: true };
          else if (m.failed !== undefined) throw new Error(m.failed);
          else { yield { exit: m.x }; return; }
        }
      },
      write: d => page.evaluate('input(arg)', { id, d }, { timeout: 86400000, signal: null }),
      resize: (cols, rows) => page.evaluate('resize(arg)', { id, cols, rows }, KEPT),
      close: () => page.evaluate('stop(arg)', id, KEPT)
    };
  }

  // Every few seconds while the app shows a running command.
  async stats(ctx) {
    if (!this.page || !await this.page.alive()) return null;
    return this.page.evaluate('stats()', null, { timeout: 3000, signal: ctx.signal });
  }

  async describe(ctx) {
    const page = await this.connect(ctx, true);
    const id = host.uuid(), output = await page.messages(id);
    await page.evaluate('run(arg)', { id, request: { plain: true, command: '. /etc/os-release; echo "$PRETTY_NAME"; echo "$VERSION_ID"', env: {}, chat: 'setup' } });
    let text = '';
    for await (const m of output) {
      if (m.o !== undefined) text += host.base64.decode(m.o);
      else if (m.failed !== undefined) throw new Error(m.failed);
      else if (m.x !== undefined) break;
    }
    const [os, version] = text.split('\n');
    return { os, version };
  }
}
registerComputerProvider(MicroTermForMinis);
