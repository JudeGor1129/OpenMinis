// An SSH computer with the phone's commands on its PATH.
//
// An ordinary Mac or Linux computer over SSH needs no file at all (Settings > Computers).
// This example shows what a computer provider file can add to an SSH server:
//   - the phone's apple-* and minis-* commands, as small shell stand-ins that call the phone;
//   - a stop that ends the command's process group on the server;
//   - an interactive terminal.
// The server needs `sh` and `curl`; describe() checks for curl.

const q = host.shellQuote;

// One POSIX shell script stands in for every phone command; $0 says which was called.
// The token and API address arrive in the environment, never on the command line.
const PHONE = `#!/bin/sh
n=\${0##*/}
[ -n "$MINIS_PHONE_TOKEN" ] || { echo "$n: only commands run by Minis can use the phone" >&2; exit 126; }
umask 077; d=$(mktemp -d) || exit 1; trap 'rm -rf "$d"' EXIT
for a do set -- "$@" --data-urlencode "arg=$a"; shift; done
if [ -p /dev/stdin ] || [ -f /dev/stdin ]; then cat > "$d/in"; set -- "$@" --data-urlencode "stdin@$d/in"; fi
echo "Authorization: Bearer $MINIS_PHONE_TOKEN" > "$d/auth"
code=$(curl -sS --noproxy '*' -H "@$d/auth" -D "$d/head" -o "$d/out" -w '%{http_code}' \\
  --data-urlencode "cwd=$PWD" "$@" "$MINIS_PHONE_API/v1/commands/$n") || exit 125
[ "$code" = 200 ] || { cat "$d/out" >&2; exit 125; }
cat "$d/out"
value() { tr -d '\\r' < "$d/head" | sed -n "s/^X-Minis-$1: //p"; }
value Stderr | base64 -d >&2
exit "$(value Exit)"
`;

class SshWithPhoneCommands extends ComputerProvider {
  static id = 'com.example.ssh-phone-commands';
  static name = 'SSH Server with Phone Commands';
  static version = '1.0.0';
  static api = 1;
  static system = { platform: 'linux' };   // describe() reports the rest
  static icon = 'server';

  static fields = [
    { key: 'host', type: 'text', label: 'Host', required: true },
    { key: 'port', type: 'number', label: 'Port', default: 22 },
    { key: 'user', type: 'text', label: 'User', default: 'root', required: true },
    { key: 'password', type: 'secret', label: 'Password', help: 'Leave empty when you use a private key.' },
    { key: 'privateKey', type: 'secret', label: 'Private Key', multiline: true, help: 'PEM text of an unencrypted key.' },
  ];

  static capabilities = {
    phoneCommands: true,                                        // apple-* and minis-* are on the PATH there
    phoneFiles: { reason: 'the phone\'s folders are not mounted there' },
    phoneNetwork: 'proxy',
    stop: true,
    persistentDisk: true,
    background: true,
  };

  sshConfig(config) {
    const c = { host: config.host, port: config.port || 22, user: config.user };
    if (config.privateKey && config.privateKey.trim()) c.privateKey = config.privateKey;
    else if (config.password) c.password = config.password;
    else throw new Error('set a password or a private key');
    return c;
  }

  // One connection for all commands and terminals of this computer.
  async connect(ctx) {
    const old = this.c;
    if (old && await old.then(c => c.conn.alive(), () => false)) return old;
    if (this.c === old) this.c = this.open(ctx.config);   // another command may have opened one meanwhile
    return this.c;
  }

  async open(config) {
    const conn = await host.ssh.connect(this.sshConfig(config));
    return { conn, port: await conn.forwardPhone() };
  }

  async setUp(conn, names) {
    const r = await conn.run(
      'set -e; d=$HOME/.cache/minis/bin; mkdir -p "$d"; cat > "$d/.phone"; chmod 755 "$d/.phone"; '
      + 'for n in ' + names.map(q).join(' ') + '; do ln -sf .phone "$d/$n"; done',
      { stdin: PHONE });
    if (r.exit !== 0) throw new Error('setting up the phone\'s commands failed: ' + r.stderr);
  }

  async *exec(req, ctx) {
    const { conn, port } = await this.connect(ctx);
    const env = Object.assign({}, req.env, ctx.phone.env('http://127.0.0.1:' + port));
    const file = '/tmp/minis-' + host.uuid();

    // Closing the connection does not end the command: stop its process group.
    // (A child in a group of its own, as `timeout` and `setsid` make, needs a kill of its own.)
    ctx.signal.addEventListener('abort', () => {
      conn.run('p=$(cat ' + file + '.pid); kill -TERM -- -$p; sleep 1; kill -KILL -- -$p; rm -f ' + file + '*')
        .catch(() => {});
    });

    // The variables hold a token: they go through stdin, not on the command line.
    const script = Object.keys(env).map(k => 'export ' + k + '=' + q(env[k]) + '\n').join('')
      + 'PATH=$HOME/.cache/minis/bin:$PATH\n' + req.command + '\n';
    yield* conn.exec(
      'umask 077; cat > ' + file + '; echo $$ > ' + file + '.pid; cd; sh ' + file
        + ' </dev/null; e=$?; rm -f ' + file + '*; exit $e',
      { stdin: script, signal: ctx.signal });
  }

  async describe(ctx) {
    const { conn } = await this.connect(ctx);
    const r = await conn.run('. /etc/os-release 2>/dev/null; echo "$PRETTY_NAME"; uname -m; echo "$HOME"; command -v curl');
    const [os, arch, home, curl] = r.stdout.split('\n');
    if (!curl) throw new Error('install curl on the computer first: the phone commands are called with it');
    await this.setUp(conn, ctx.phoneCommands || []);
    return { os, arch, home, shell: '/bin/sh' };
  }

  async terminal(req, ctx) {
    const { conn } = await this.connect(ctx);
    return conn.shell({ cols: req.cols, rows: req.rows, signal: ctx.signal });
  }

  async close() {
    if (this.c) await (await this.c).conn.close();
  }
}

registerComputerProvider(SshWithPhoneCommands);
